#!/usr/bin/env python3
"""people.db: people, facts with mandatory sources, voice prints, presence, proposals. One database per account space.

API:
  - PeopleDB.add_eval_run(suite, metric, value, code_version=None) / last_eval(suite, metric)   (table eval_runs)
  - PeopleDB.get_project(pid), PeopleDB.add_project_alias(pid, alias), PeopleDB.close()
  - facts carry text_norm, extra (JSON), reject_reason, decided_at; get_person() adds "aliases"
  - utterance labels: one row per utterance_id; labels returned as 'moi'/'autre'/'incertain' or an int person id
  - set_voice_profile is also allowed without consent for the owner's own person (relation == 'moi')
  - set_utterance_label raises ValueError for a nominative label (person id) unless that person's consent is 'given'
  - decide_proposal(prid, 'sent') raises ValueError unless the proposal is already 'validated'
  - add_fact returns None when the same text was rejected (not re-proposed); add_fact(state='confirmed') revives it
  - set_consent to anything other than 'given' also drops the voice print (a print cannot outlive consent)
Migration 2 (by user_version, existing databases keep their data):
  - table presence_evidence(conversation_id, person_id, evidence, utterance_id, detail): trace of the proofs of presence;
    set_presence(..., utterance_id=None, detail=None) fills it when one of the two is given; presence_evidence(conv)
  - list_people(states=None), subjects_with_kind(kind), conversations_of(pid): public readers (no private _q needed)
Migration 3 (by user_version, additive):
  - PRAGMA secure_delete=ON on every writer connection, and a WAL checkpoint (TRUNCATE) after each erasure, so that a deleted
    fact, source or quote does not stay readable in free pages or in the WAL
  - delete_project(pid) (facts, sources, aliases, merged projects, proposals naming it); on_conversation_deleted(cid)
  - on_utterance_deleted also removes the presence proofs that came from that sentence (and a presence left without proof)
  - promise state: facts.promise_state ('tenue' | 'close' | NULL = open) and promise_at; the fact `state` and `kind` are
    untouched. set_promise_state(fid, state) (kind must be 'promesse'; None reopens), facts carry "promise_state"
Normalisation (norm): accents removed, case folded, punctuation -> spaces, spaces collapsed.
"""
import contextlib, json, os, sqlite3, threading, time, unicodedata
from llm_cache import SCHEMA as LLM_CACHE_SCHEMA

SUBJECTS = ("person", "project")
KINDS = ("attribut", "promesse", "échéance", "préférence", "événement", "décision")
FACT_STATES = ("proposed", "confirmed", "rejected")
CONSENTS = ("none", "asked", "given", "withdrawn")
PROPOSAL_STATES = ("proposed", "validated", "sent", "dismissed")
SELF_LABELS = ("moi", "autre", "incertain")
RANK = {"confirmed": 3, "rejected": 2, "proposed": 1}

def norm(text):
    text = unicodedata.normalize("NFKD", str(text or ""))
    text = "".join(c for c in text if not unicodedata.combining(c)).casefold()
    return " ".join("".join(c if c.isalnum() else " " for c in text).split())

SCHEMA_V1 = """
CREATE TABLE people(id INTEGER PRIMARY KEY AUTOINCREMENT, display_name TEXT NOT NULL, relation TEXT,
  consent_state TEXT NOT NULL DEFAULT 'none', consent_at REAL, merged_into INTEGER, created_at REAL NOT NULL);
CREATE TABLE aliases(person_id INTEGER NOT NULL, alias TEXT NOT NULL, alias_norm TEXT NOT NULL, source TEXT NOT NULL DEFAULT 'manual',
  PRIMARY KEY(person_id, alias_norm));
CREATE INDEX aliases_norm ON aliases(alias_norm);
CREATE TABLE projects(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, name_norm TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'active', merged_into INTEGER, created_at REAL NOT NULL);
CREATE TABLE project_aliases(project_id INTEGER NOT NULL, alias TEXT NOT NULL, alias_norm TEXT NOT NULL,
  PRIMARY KEY(project_id, alias_norm));
CREATE TABLE facts(id INTEGER PRIMARY KEY AUTOINCREMENT, subject_type TEXT NOT NULL, subject_id INTEGER NOT NULL,
  kind TEXT NOT NULL, text TEXT NOT NULL, text_norm TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'proposed',
  confidence REAL NOT NULL DEFAULT 0.5, valid_from TEXT, valid_to TEXT, created_at REAL NOT NULL, decided_at REAL,
  reject_reason TEXT, model TEXT, prompt_version TEXT, extra TEXT);
CREATE INDEX facts_subject ON facts(subject_type, subject_id, kind);
CREATE TABLE fact_sources(fact_id INTEGER NOT NULL, utterance_id INTEGER NOT NULL, start_ms INTEGER, quote TEXT);
CREATE INDEX fact_sources_fact ON fact_sources(fact_id);
CREATE INDEX fact_sources_utt ON fact_sources(utterance_id);
CREATE TABLE voice_profiles(person_id INTEGER NOT NULL, model TEXT NOT NULL, vector BLOB NOT NULL, n_samples INTEGER NOT NULL,
  created_at REAL NOT NULL, PRIMARY KEY(person_id, model));
CREATE TABLE utterance_voice(utterance_id INTEGER PRIMARY KEY, start_ms INTEGER, label TEXT NOT NULL, score REAL, model TEXT);
CREATE TABLE presence(conversation_id INTEGER NOT NULL, person_id INTEGER NOT NULL, evidence TEXT NOT NULL, score REAL,
  PRIMARY KEY(conversation_id, person_id, evidence));
CREATE TABLE proposals(id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'proposed', created_at REAL NOT NULL, decided_at REAL);
CREATE TABLE eval_runs(run_id INTEGER PRIMARY KEY AUTOINCREMENT, suite TEXT NOT NULL, metric TEXT NOT NULL, value REAL NOT NULL,
  code_version TEXT, at REAL NOT NULL);
""" + LLM_CACHE_SCHEMA
SCHEMA_V2 = """
CREATE TABLE presence_evidence(conversation_id INTEGER NOT NULL, person_id INTEGER NOT NULL, evidence TEXT NOT NULL,
  utterance_id INTEGER, detail TEXT);
CREATE UNIQUE INDEX presence_evidence_key ON presence_evidence(conversation_id, person_id, evidence, COALESCE(utterance_id, -1));
CREATE INDEX presence_evidence_person ON presence_evidence(person_id)
"""
SCHEMA_V3 = """
ALTER TABLE facts ADD COLUMN promise_state TEXT;
ALTER TABLE facts ADD COLUMN promise_at REAL
"""
PROMISE_STATES = ("tenue", "close")
MIGRATIONS = [SCHEMA_V1, SCHEMA_V2, SCHEMA_V3]  # index i brings user_version i to i+1; only ever append

def _json(text):
    try:
        return json.loads(text) if text else {}
    except ValueError:
        return {}

class PeopleDB:
    def __init__(self, path, now=time.time):
        self.path, self.now, self.readonly = str(path), now, False
        fresh = not os.path.exists(self.path)
        self._open(sqlite3.connect(self.path, timeout=30, isolation_level=None, check_same_thread=False))
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA secure_delete=ON")
        version = self.db.execute("PRAGMA user_version").fetchone()[0]
        for i in range(version, len(MIGRATIONS)):
            self.db.execute("BEGIN IMMEDIATE")
            try:
                for stmt in MIGRATIONS[i].split(";\n"):
                    if stmt.strip():
                        self.db.execute(stmt)
                self.db.execute(f"PRAGMA user_version={i + 1}")
                self.db.execute("COMMIT")
            except Exception:
                self.db.execute("ROLLBACK")
                raise
        for suffix in ("", "-wal", "-shm"):
            with contextlib.suppress(OSError):
                os.chmod(self.path + suffix, 0o600)

    @classmethod
    def open_ro(cls, path):
        self = cls.__new__(cls)
        self.path, self.now, self.readonly = str(path), time.time, True
        self._open(sqlite3.connect(f"file:{self.path}?mode=ro", uri=True, timeout=30, isolation_level=None, check_same_thread=False))
        return self

    def _open(self, db):
        db.row_factory = sqlite3.Row
        self.db, self._lock, self._depth = db, threading.RLock(), 0

    def close(self):
        self.db.close()

    def _scrub(self):
        """After an erasure: empty the WAL into the main file (free pages are already zeroed by secure_delete)."""
        with contextlib.suppress(sqlite3.Error):
            self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")

    @contextlib.contextmanager
    def _tx(self):
        with self._lock:
            if self._depth:
                self._depth += 1
                try:
                    yield
                finally:
                    self._depth -= 1
                return
            self.db.execute("BEGIN IMMEDIATE")
            self._depth = 1
            try:
                yield
                self.db.execute("COMMIT")
            except BaseException:
                self.db.execute("ROLLBACK")
                raise
            finally:
                self._depth = 0

    def _q(self, sql, args=()):
        with self._lock:
            return self.db.execute(sql, args).fetchall()

    def _one(self, sql, args=()):
        rows = self._q(sql, args)
        return rows[0] if rows else None

    # ---------- people ----------
    def _root(self, pid):
        seen = set()
        while pid is not None and pid not in seen:
            seen.add(pid)
            row = self._one("SELECT merged_into FROM people WHERE id=?", (pid,))
            if row is None or row[0] is None:
                break
            pid = row[0]
        return pid

    def _need_person(self, pid):
        pid = self._root(int(pid))
        if self._one("SELECT 1 FROM people WHERE id=?", (pid,)) is None:
            raise ValueError(f"unknown person {pid}")
        return pid

    def add_person(self, display_name, relation=None, aliases=()) -> int:
        if not norm(display_name):
            raise ValueError("empty name")
        with self._tx():
            pid = self.db.execute("INSERT INTO people(display_name, relation, created_at) VALUES(?,?,?)",
                                  (display_name.strip(), relation, self.now())).lastrowid
            for alias in (display_name, *aliases):
                self.add_alias(pid, alias, "name" if alias == display_name else "manual")
        return pid

    def add_alias(self, pid, alias, source="manual"):
        n = norm(alias)
        if not n:
            raise ValueError("empty alias")
        with self._tx():
            pid = self._need_person(pid)
            self.db.execute("INSERT OR IGNORE INTO aliases(person_id, alias, alias_norm, source) VALUES(?,?,?,?)",
                            (pid, str(alias).strip(), n, source))

    def get_person(self, pid) -> dict | None:
        row = self._one("SELECT * FROM people WHERE id=?", (int(pid),))
        if row is None:
            return None
        out = dict(row)
        out["aliases"] = [r[0] for r in self._q("SELECT alias FROM aliases WHERE person_id=? ORDER BY rowid", (out["id"],))]
        return out

    def find_person(self, name) -> list[dict]:
        n = norm(name)
        if not n:
            return []
        ids = {r[0] for r in self._q("SELECT person_id FROM aliases WHERE alias_norm=?", (n,))}
        roots = sorted({self._root(i) for i in ids})
        return [self.get_person(i) for i in roots]

    def merge_people(self, keep_id, drop_id) -> dict:
        with self._tx():
            keep, drop = self._need_person(keep_id), self._need_person(drop_id)
            if keep == drop:
                raise ValueError("cannot merge a person with itself")
            moved = {"aliases": 0, "facts_moved": 0, "facts_deduplicated": 0}
            drop_row = self.get_person(drop)
            for r in self._q("SELECT alias, alias_norm, source FROM aliases WHERE person_id=?", (drop,)):
                cur = self.db.execute("INSERT OR IGNORE INTO aliases VALUES(?,?,?,?)", (keep, r[0], r[1], r[2]))
                moved["aliases"] += cur.rowcount
            self.db.execute("DELETE FROM aliases WHERE person_id=?", (drop,))
            self.add_alias(keep, drop_row["display_name"], "merge")
            m = self._merge_facts("person", keep, drop)
            moved["facts_moved"], moved["facts_deduplicated"] = m
            self.db.execute("UPDATE people SET merged_into=? WHERE merged_into=?", (keep, drop))
            self.db.execute("UPDATE people SET merged_into=? WHERE id=?", (keep, drop))
            # voice prints: keep's own wins, otherwise inherit drop's
            for r in self._q("SELECT model FROM voice_profiles WHERE person_id=?", (drop,)):
                if self._one("SELECT 1 FROM voice_profiles WHERE person_id=? AND model=?", (keep, r[0])):
                    self.db.execute("DELETE FROM voice_profiles WHERE person_id=? AND model=?", (drop, r[0]))
            self.db.execute("UPDATE voice_profiles SET person_id=? WHERE person_id=?", (keep, drop))
            self.db.execute("UPDATE utterance_voice SET label=? WHERE label=?", (str(keep), str(drop)))
            for r in self._q("SELECT * FROM presence WHERE person_id=?", (drop,)):
                self.db.execute("INSERT INTO presence VALUES(?,?,?,?) ON CONFLICT(conversation_id, person_id, evidence) "
                                "DO UPDATE SET score=MAX(COALESCE(score,0), COALESCE(excluded.score,0))",
                                (r["conversation_id"], keep, r["evidence"], r["score"]))
            self.db.execute("DELETE FROM presence WHERE person_id=?", (drop,))
            self.db.execute("INSERT OR IGNORE INTO presence_evidence SELECT conversation_id, ?, evidence, utterance_id, detail "
                            "FROM presence_evidence WHERE person_id=?", (keep, drop))
            self.db.execute("DELETE FROM presence_evidence WHERE person_id=?", (drop,))
            kept, gone = self.get_person(keep), drop_row
            if kept["consent_state"] != "given" and gone["consent_state"] == "given" and \
               self._one("SELECT 1 FROM voice_profiles WHERE person_id=?", (keep,)):
                pass  # cannot happen: keep has a print only if it was given
            if kept["consent_state"] in ("none", "asked") and gone["consent_state"] != "none":
                self.db.execute("UPDATE people SET consent_state=?, consent_at=? WHERE id=?",
                                (gone["consent_state"], gone["consent_at"], keep))
            if not kept["relation"] and gone["relation"]:
                self.db.execute("UPDATE people SET relation=? WHERE id=?", (gone["relation"], keep))
            # the print inherited from drop needs consent given on keep
            if self.get_person(keep)["consent_state"] != "given" and not self._is_self(keep):
                self.db.execute("DELETE FROM voice_profiles WHERE person_id=?", (keep,))
                self.db.execute("UPDATE utterance_voice SET label='incertain' WHERE label=?", (str(keep),))
            moved["kept"], moved["dropped"] = keep, drop
        return moved

    def _merge_facts(self, stype, keep, drop):
        moved = dedup = 0
        for f in self._q("SELECT * FROM facts WHERE subject_type=? AND subject_id=?", (stype, drop)):
            twin = self._one("SELECT * FROM facts WHERE subject_type=? AND subject_id=? AND kind=? AND text_norm=?",
                             (stype, keep, f["kind"], f["text_norm"]))
            if twin is None:
                self.db.execute("UPDATE facts SET subject_id=? WHERE id=?", (keep, f["id"]))
                moved += 1
                continue
            self._copy_sources(f["id"], twin["id"])
            state = f["state"] if RANK[f["state"]] > RANK[twin["state"]] else twin["state"]
            self.db.execute("UPDATE facts SET state=?, confidence=MAX(confidence, ?) WHERE id=?", (state, f["confidence"], twin["id"]))
            if f["promise_state"] and not twin["promise_state"]:
                self.db.execute("UPDATE facts SET promise_state=?, promise_at=? WHERE id=?", (f["promise_state"], f["promise_at"], twin["id"]))
            self._del_fact(f["id"])
            dedup += 1
        return moved, dedup

    def _copy_sources(self, src, dst):
        for s in self._q("SELECT utterance_id, start_ms, quote FROM fact_sources WHERE fact_id=?", (src,)):
            self._add_source(dst, s["utterance_id"], s["start_ms"], s["quote"])

    def _add_source(self, fid, uid, start_ms, quote):
        if self._one("SELECT 1 FROM fact_sources WHERE fact_id=? AND utterance_id=? AND start_ms IS ?", (fid, uid, start_ms)):
            return 0
        self.db.execute("INSERT INTO fact_sources VALUES(?,?,?,?)", (fid, uid, start_ms, quote))
        return 1

    def _is_self(self, pid):
        row = self._one("SELECT relation FROM people WHERE id=?", (pid,))
        return bool(row and norm(row[0]) == "moi")

    def set_consent(self, pid, state, at=None):
        if state not in CONSENTS:
            raise ValueError(f"unknown consent state {state!r}")
        with self._tx():
            pid = self._need_person(pid)
            self.db.execute("UPDATE people SET consent_state=?, consent_at=? WHERE id=?", (state, at if at is not None else self.now(), pid))
            if state != "given" and not self._is_self(pid):
                self.db.execute("DELETE FROM voice_profiles WHERE person_id=?", (pid,))
                self.db.execute("UPDATE utterance_voice SET label='incertain' WHERE label=?", (str(pid),))

    def delete_person(self, pid) -> dict:
        with self._tx():
            pid = int(pid)
            ids = [pid] + [r[0] for r in self._q("SELECT id FROM people WHERE merged_into=?", (pid,))]
            ids += [r[0] for r in self._q("SELECT id FROM people WHERE merged_into IN (%s)" % ",".join("?" * len(ids)), ids)]
            ids = sorted(set(ids))
            if self._one("SELECT 1 FROM people WHERE id=?", (pid,)) is None:
                return {"people": 0}
            marks = ",".join("?" * len(ids))
            counts = {}
            fact_ids = [r[0] for r in self._q(f"SELECT id FROM facts WHERE subject_type='person' AND subject_id IN ({marks})", ids)]
            for fid in fact_ids:
                counts["sources"] = counts.get("sources", 0) + self.db.execute("DELETE FROM fact_sources WHERE fact_id=?", (fid,)).rowcount
                self.db.execute("DELETE FROM facts WHERE id=?", (fid,))
            counts["facts"] = len(fact_ids)
            counts["aliases"] = self.db.execute(f"DELETE FROM aliases WHERE person_id IN ({marks})", ids).rowcount
            counts["voice_profiles"] = self.db.execute(f"DELETE FROM voice_profiles WHERE person_id IN ({marks})", ids).rowcount
            counts["labels"] = self.db.execute(f"DELETE FROM utterance_voice WHERE label IN ({','.join('?' * len(ids))})", [str(i) for i in ids]).rowcount
            counts["presence"] = self.db.execute(f"DELETE FROM presence WHERE person_id IN ({marks})", ids).rowcount
            self.db.execute(f"DELETE FROM presence_evidence WHERE person_id IN ({marks})", ids)
            gone = 0
            for r in self._q("SELECT id, payload FROM proposals"):
                p = _json(r["payload"])
                if p.get("person_id") in ids or p.get("pid") in ids:
                    self.db.execute("DELETE FROM proposals WHERE id=?", (r["id"],))
                    gone += 1
            counts["proposals"] = gone
            counts["people"] = self.db.execute(f"DELETE FROM people WHERE id IN ({marks})", ids).rowcount
        self._scrub()
        return counts

    def delete_project(self, pid) -> dict:
        """Erases a project (and the projects merged into it): facts, their sources, aliases, proposals naming it."""
        with self._tx():
            pid = int(pid)
            if self._one("SELECT 1 FROM projects WHERE id=?", (pid,)) is None:
                return {"projects": 0}
            ids = [pid] + [r[0] for r in self._q("SELECT id FROM projects WHERE merged_into=?", (pid,))]
            ids += [r[0] for r in self._q("SELECT id FROM projects WHERE merged_into IN (%s)" % ",".join("?" * len(ids)), ids)]
            ids = sorted(set(ids))
            marks = ",".join("?" * len(ids))
            counts = {}
            fact_ids = [r[0] for r in self._q(f"SELECT id FROM facts WHERE subject_type='project' AND subject_id IN ({marks})", ids)]
            counts["sources"] = 0
            for fid in fact_ids:
                counts["sources"] += self.db.execute("DELETE FROM fact_sources WHERE fact_id=?", (fid,)).rowcount
                self.db.execute("DELETE FROM facts WHERE id=?", (fid,))
            counts["facts"] = len(fact_ids)
            counts["aliases"] = self.db.execute(f"DELETE FROM project_aliases WHERE project_id IN ({marks})", ids).rowcount
            gone = 0
            for r in self._q("SELECT id, payload FROM proposals"):
                p = _json(r["payload"])
                if p.get("project_id") in ids or p.get("prid") in ids:
                    self.db.execute("DELETE FROM proposals WHERE id=?", (r["id"],))
                    gone += 1
            counts["proposals"] = gone
            counts["projects"] = self.db.execute(f"DELETE FROM projects WHERE id IN ({marks})", ids).rowcount
        self._scrub()
        return counts

    # ---------- projects ----------
    def _proot(self, pid):
        seen = set()
        while pid is not None and pid not in seen:
            seen.add(pid)
            row = self._one("SELECT merged_into FROM projects WHERE id=?", (pid,))
            if row is None or row[0] is None:
                break
            pid = row[0]
        return pid

    def add_project(self, name, status="active") -> int:
        if not norm(name):
            raise ValueError("empty name")
        with self._tx():
            pid = self.db.execute("INSERT INTO projects(name, name_norm, status, created_at) VALUES(?,?,?,?)",
                                  (name.strip(), norm(name), status, self.now())).lastrowid
            self.add_project_alias(pid, name)
        return pid

    def add_project_alias(self, pid, alias):
        pid = self._proot(int(pid))
        self.db.execute("INSERT OR IGNORE INTO project_aliases VALUES(?,?,?)", (pid, str(alias).strip(), norm(alias)))

    def get_project(self, pid) -> dict | None:
        row = self._one("SELECT * FROM projects WHERE id=?", (int(pid),))
        return dict(row) if row else None

    def find_project(self, name) -> list[dict]:
        n = norm(name)
        ids = {r[0] for r in self._q("SELECT project_id FROM project_aliases WHERE alias_norm=?", (n,))} if n else set()
        return [self.get_project(i) for i in sorted({self._proot(i) for i in ids})]

    def merge_projects(self, keep_id, drop_id):
        with self._tx():
            keep, drop = self._proot(int(keep_id)), self._proot(int(drop_id))
            if keep == drop:
                raise ValueError("cannot merge a project with itself")
            for pid in (keep, drop):
                if self.get_project(pid) is None:
                    raise ValueError(f"unknown project {pid}")
            dropped = self.get_project(drop)
            self.db.execute("INSERT OR IGNORE INTO project_aliases SELECT ?, alias, alias_norm FROM project_aliases WHERE project_id=?", (keep, drop))
            self.db.execute("DELETE FROM project_aliases WHERE project_id=?", (drop,))
            self.add_project_alias(keep, dropped["name"])
            moved, dedup = self._merge_facts("project", keep, drop)
            self.db.execute("UPDATE projects SET merged_into=? WHERE merged_into=? OR id=?", (keep, drop, drop))
            return {"kept": keep, "dropped": drop, "facts_moved": moved, "facts_deduplicated": dedup}

    # ---------- facts ----------
    def _need_subject(self, stype, sid):
        if stype == "person":
            return self._need_person(sid)
        if stype == "project":
            sid = self._proot(int(sid))
            if self.get_project(sid) is None:
                raise ValueError(f"unknown project {sid}")
            return sid
        raise ValueError(f"unknown subject type {stype!r}")

    def add_fact(self, subject_type, subject_id, kind, text, sources, confidence=0.5, state="proposed",
                 valid_from=None, valid_to=None, model=None, prompt_version=None, extra=None):
        if kind not in KINDS:
            raise ValueError(f"unknown kind {kind!r}")
        if state not in FACT_STATES:
            raise ValueError(f"unknown state {state!r}")
        if not norm(text):
            raise ValueError("empty fact")
        sources = list(sources or [])
        if not sources:
            raise ValueError("a fact needs at least one source")
        for s in sources:
            if not isinstance(s, dict) or s.get("utterance_id") is None:
                raise ValueError("each source needs an utterance_id")
        with self._tx():
            sid = self._need_subject(subject_type, subject_id)
            tn = norm(text)
            twin = self._one("SELECT * FROM facts WHERE subject_type=? AND subject_id=? AND kind=? AND text_norm=? "
                             "ORDER BY (state='rejected'), id", (subject_type, sid, kind, tn))
            if twin is not None and twin["state"] == "rejected":
                if state != "confirmed":
                    return None
                self.db.execute("UPDATE facts SET state='confirmed', reject_reason=NULL, decided_at=? WHERE id=?", (self.now(), twin["id"]))
            if twin is not None:
                fid = twin["id"]
                self.db.execute("UPDATE facts SET confidence=MAX(confidence, ?) WHERE id=?", (confidence, fid))
                if state == "confirmed" and twin["state"] == "proposed":
                    self.db.execute("UPDATE facts SET state='confirmed', decided_at=? WHERE id=?", (self.now(), fid))
            else:
                fid = self.db.execute(
                    "INSERT INTO facts(subject_type, subject_id, kind, text, text_norm, state, confidence, valid_from, valid_to,"
                    " created_at, decided_at, model, prompt_version, extra) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                    (subject_type, sid, kind, str(text).strip(), tn, state, confidence, valid_from, valid_to, self.now(),
                     self.now() if state != "proposed" else None, model, prompt_version,
                     json.dumps(extra, ensure_ascii=False) if extra is not None else None)).lastrowid
            for s in sources:
                self._add_source(fid, int(s["utterance_id"]), s.get("start_ms"), s.get("quote"))
        return fid

    def _need_fact(self, fid):
        row = self._one("SELECT * FROM facts WHERE id=?", (int(fid),))
        if row is None:
            raise ValueError(f"unknown fact {fid}")
        return row

    def confirm_fact(self, fid):
        with self._tx():
            self._need_fact(fid)
            self.db.execute("UPDATE facts SET state='confirmed', reject_reason=NULL, decided_at=? WHERE id=?", (self.now(), int(fid)))

    def reject_fact(self, fid, reason=None):
        with self._tx():
            self._need_fact(fid)
            self.db.execute("UPDATE facts SET state='rejected', reject_reason=?, decided_at=? WHERE id=?", (reason, self.now(), int(fid)))

    def correct_fact(self, fid, new_text):
        """The owner's correction: new text, state confirmed. If it equals another fact of the subject, the two are merged."""
        if not norm(new_text):
            raise ValueError("empty fact")
        with self._tx():
            f = self._need_fact(fid)
            twin = self._one("SELECT id FROM facts WHERE subject_type=? AND subject_id=? AND kind=? AND text_norm=? AND id<>?",
                             (f["subject_type"], f["subject_id"], f["kind"], norm(new_text), f["id"]))
            if twin:
                self._copy_sources(f["id"], twin[0])
                self.db.execute("UPDATE facts SET state='confirmed', decided_at=? WHERE id=?", (self.now(), twin[0]))
                self._del_fact(f["id"])
                return
            self.db.execute("UPDATE facts SET text=?, text_norm=?, state='confirmed', decided_at=? WHERE id=?",
                            (str(new_text).strip(), norm(new_text), self.now(), f["id"]))

    def _del_fact(self, fid):
        self.db.execute("DELETE FROM fact_sources WHERE fact_id=?", (fid,))
        self.db.execute("DELETE FROM facts WHERE id=?", (fid,))

    def delete_fact(self, fid):
        with self._tx():
            self._del_fact(int(fid))
        self._scrub()

    def _fact_dict(self, row):
        out = dict(row)
        out["extra"] = _json(out.get("extra"))
        out["sources"] = [dict(s) for s in self._q(
            "SELECT utterance_id, start_ms, quote FROM fact_sources WHERE fact_id=? ORDER BY rowid", (out["id"],))]
        return out

    def facts(self, subject_type, subject_id, kind=None, states=("confirmed", "proposed")) -> list[dict]:
        try:
            sid = self._need_subject(subject_type, subject_id)
        except ValueError:
            return []
        states = tuple(states)
        sql = f"SELECT * FROM facts WHERE subject_type=? AND subject_id=? AND state IN ({','.join('?' * len(states))})"
        args = [subject_type, sid, *states]
        if kind:
            sql += " AND kind=?"
            args.append(kind)
        return [self._fact_dict(r) for r in self._q(sql + " ORDER BY id", args)]

    def pending_facts(self, limit=100) -> list[dict]:
        out = []
        for r in self._q("SELECT * FROM facts WHERE state='proposed' ORDER BY id LIMIT ?", (int(limit),)):
            d = self._fact_dict(r)
            if d["subject_type"] == "person":
                p = self.get_person(d["subject_id"])
                d["subject_name"] = p["display_name"] if p else None
            else:
                p = self.get_project(d["subject_id"])
                d["subject_name"] = p["name"] if p else None
            out.append(d)
        return out

    def rejected_texts(self, subject_type, subject_id) -> set[str]:
        try:
            sid = self._need_subject(subject_type, subject_id)
        except ValueError:
            return set()
        return {r[0] for r in self._q("SELECT text_norm FROM facts WHERE subject_type=? AND subject_id=? AND state='rejected'",
                                       (subject_type, sid))}

    def on_utterance_deleted(self, utterance_id, start_ms=None) -> dict:
        with self._tx():
            uid = int(utterance_id)
            if start_ms is None:
                rows = self._q("SELECT DISTINCT fact_id FROM fact_sources WHERE utterance_id=?", (uid,))
                n = self.db.execute("DELETE FROM fact_sources WHERE utterance_id=?", (uid,)).rowcount
            else:
                rows = self._q("SELECT DISTINCT fact_id FROM fact_sources WHERE utterance_id=? AND start_ms=?", (uid, int(start_ms)))
                n = self.db.execute("DELETE FROM fact_sources WHERE utterance_id=? AND start_ms=?", (uid, int(start_ms))).rowcount
            removed = 0
            for (fid,) in rows:
                if self._one("SELECT 1 FROM fact_sources WHERE fact_id=?", (fid,)) is None:
                    self.db.execute("DELETE FROM facts WHERE id=?", (fid,))
                    removed += 1
            labels = self.db.execute("DELETE FROM utterance_voice WHERE utterance_id=?", (uid,)).rowcount
            # presence proofs that came from this sentence; a presence left with no proof at all goes too
            seen = [tuple(r) for r in self._q("SELECT DISTINCT conversation_id, person_id, evidence FROM presence_evidence WHERE utterance_id=?", (uid,))]
            proofs = self.db.execute("DELETE FROM presence_evidence WHERE utterance_id=?", (uid,)).rowcount
            presence = 0
            for conv, pid, ev in seen:
                if self._one("SELECT 1 FROM presence_evidence WHERE conversation_id=? AND person_id=? AND evidence=?", (conv, pid, ev)) is None:
                    presence += self.db.execute("DELETE FROM presence WHERE conversation_id=? AND person_id=? AND evidence=?", (conv, pid, ev)).rowcount
        self._scrub()
        return {"sources": n, "facts_deleted": removed, "labels": labels, "presence_proofs": proofs, "presence": presence}

    def on_conversation_deleted(self, conversation_id) -> dict:
        """The whole conversation is gone: nobody is 'present' in it any more (its sentences go through on_utterance_deleted)."""
        with self._tx():
            cid = int(conversation_id)
            presence = self.db.execute("DELETE FROM presence WHERE conversation_id=?", (cid,)).rowcount
            proofs = self.db.execute("DELETE FROM presence_evidence WHERE conversation_id=?", (cid,)).rowcount
        self._scrub()
        return {"presence": presence, "presence_proofs": proofs}

    # ---------- promise state ----------
    def set_promise_state(self, fid, state):
        """'tenue' or 'close' on a fact of kind 'promesse'; None reopens it. Kind and fact state are not touched."""
        if state is not None and state not in PROMISE_STATES:
            raise ValueError(f"unknown promise state {state!r}")
        with self._tx():
            f = self._need_fact(fid)
            if f["kind"] != "promesse":
                raise ValueError("only a promise has a promise state")
            self.db.execute("UPDATE facts SET promise_state=?, promise_at=? WHERE id=?",
                            (state, self.now() if state else None, f["id"]))

    # ---------- voice ----------
    def set_voice_profile(self, pid, model, vector: bytes, n_samples):
        with self._tx():
            pid = self._need_person(pid)
            row = self.get_person(pid)
            if row["consent_state"] != "given" and not self._is_self(pid):
                raise ValueError("voice print refused: consent not given")
            self.db.execute("INSERT OR REPLACE INTO voice_profiles VALUES(?,?,?,?,?)", (pid, model, bytes(vector), int(n_samples), self.now()))

    def voice_profiles(self) -> list[dict]:
        return [dict(r) for r in self._q("SELECT * FROM voice_profiles ORDER BY person_id, model")]

    def set_utterance_label(self, utterance_id, start_ms, label, score, model):
        label = str(label)
        if label not in SELF_LABELS:
            if not label.isdigit():
                raise ValueError(f"unknown label {label!r}")
            row = self.get_person(int(label))
            if row is None or self._root(row["id"]) != row["id"] or (row["consent_state"] != "given" and not self._is_self(row["id"])):
                raise ValueError("nominative label refused: no person or consent not given")
        with self._tx():
            self.db.execute("INSERT OR REPLACE INTO utterance_voice VALUES(?,?,?,?,?)", (int(utterance_id), start_ms, label, score, model))

    def utterance_labels(self, utterance_ids) -> dict:
        ids = [int(i) for i in utterance_ids]
        out = {}
        for i in range(0, len(ids), 500):
            chunk = ids[i:i + 500]
            for r in self._q(f"SELECT * FROM utterance_voice WHERE utterance_id IN ({','.join('?' * len(chunk))})", chunk):
                out[r["utterance_id"]] = {"start_ms": r["start_ms"], "label": int(r["label"]) if r["label"].isdigit() else r["label"],
                                          "score": r["score"], "model": r["model"]}
        return out

    # ---------- presence ----------
    def set_presence(self, conversation_id, pid, evidence, score, utterance_id=None, detail=None):
        with self._tx():
            pid = self._need_person(pid)
            self.db.execute("INSERT OR REPLACE INTO presence VALUES(?,?,?,?)", (int(conversation_id), pid, evidence, score))
            if utterance_id is not None or detail is not None:
                self.db.execute("INSERT OR REPLACE INTO presence_evidence VALUES(?,?,?,?,?)",
                                (int(conversation_id), pid, evidence, utterance_id, None if detail is None else str(detail)))

    def presence_evidence(self, conversation_id, pid=None) -> list[dict]:
        sql, args = "SELECT * FROM presence_evidence WHERE conversation_id=?", [int(conversation_id)]
        if pid is not None:
            sql, args = sql + " AND person_id=?", args + [self._root(pid)]
        return [dict(r) for r in self._q(sql + " ORDER BY person_id, evidence, utterance_id", args)]

    def list_people(self, states=None) -> list[dict]:
        """People not merged into another, optionally filtered on consent_state (a string or an iterable)."""
        if isinstance(states, str):
            states = (states,)
        rows = self._q("SELECT id FROM people WHERE merged_into IS NULL ORDER BY id")
        out = [self.get_person(r[0]) for r in rows]
        return [p for p in out if p and (states is None or p["consent_state"] in states)]

    def subjects_with_kind(self, kind) -> list[tuple]:
        """Distinct (subject_type, subject_id) holding at least one fact of `kind` (a string or an iterable)."""
        kinds = (kind,) if isinstance(kind, str) else tuple(kind)
        if not kinds:
            return []
        rows = self._q(f"SELECT DISTINCT subject_type, subject_id FROM facts WHERE kind IN ({','.join('?' * len(kinds))}) "
                       "ORDER BY 1, 2", kinds)
        return [(r[0], r[1]) for r in rows]

    def conversations_of(self, pid) -> list[int]:
        """Ids of the conversations where the person has a presence row (follows merges), ascending."""
        return [r[0] for r in self._q("SELECT DISTINCT conversation_id FROM presence WHERE person_id=? ORDER BY 1",
                                      (self._root(pid),))]

    def presence(self, conversation_id) -> list[dict]:
        return [dict(r) for r in self._q("SELECT * FROM presence WHERE conversation_id=? ORDER BY person_id, evidence", (int(conversation_id),))]

    # ---------- proposals ----------
    def add_proposal(self, kind, payload: dict) -> int:
        with self._tx():
            return self.db.execute("INSERT INTO proposals(kind, payload, created_at) VALUES(?,?,?)",
                                   (kind, json.dumps(payload, ensure_ascii=False), self.now())).lastrowid

    def decide_proposal(self, prid, state):
        if state not in ("validated", "dismissed", "sent"):
            raise ValueError(f"unknown decision {state!r}")
        with self._tx():
            row = self._one("SELECT state FROM proposals WHERE id=?", (int(prid),))
            if row is None:
                raise ValueError(f"unknown proposal {prid}")
            if state == "sent" and row[0] != "validated":
                raise ValueError("a proposal is sent only after validation")
            self.db.execute("UPDATE proposals SET state=?, decided_at=? WHERE id=?", (state, self.now(), int(prid)))

    def proposals(self, states=("proposed",)) -> list[dict]:
        states = tuple(states)
        out = []
        for r in self._q(f"SELECT * FROM proposals WHERE state IN ({','.join('?' * len(states))}) ORDER BY id", states):
            d = dict(r)
            d["payload"] = _json(d["payload"])
            out.append(d)
        return out

    # ---------- eval ----------
    def add_eval_run(self, suite, metric, value, code_version=None) -> int:
        with self._tx():
            return self.db.execute("INSERT INTO eval_runs(suite, metric, value, code_version, at) VALUES(?,?,?,?,?)",
                                   (suite, metric, float(value), code_version, self.now())).lastrowid

    def last_eval(self, suite, metric) -> dict | None:
        row = self._one("SELECT * FROM eval_runs WHERE suite=? AND metric=? ORDER BY run_id DESC LIMIT 1", (suite, metric))
        return dict(row) if row else None

    # ---------- export / control ----------
    def export_markdown(self, pid) -> str:
        p = self.get_person(pid)
        if p is None:
            raise ValueError(f"unknown person {pid}")
        if p["merged_into"] is not None:
            p = self.get_person(self._root(p["id"]))
        lines = [f"# {p['display_name']}", ""]
        if p["relation"]:
            lines.append(f"Relation : {p['relation']}")
        lines.append(f"Consent: {p['consent_state']}")
        others = [a for a in p["aliases"] if norm(a) != norm(p["display_name"])]
        if others:
            lines.append("Other names: " + ", ".join(others))
        lines.append("")
        for kind in KINDS:
            fs = self.facts("person", p["id"], kind=kind)
            if not fs:
                continue
            lines += [f"## {kind}", ""]
            for f in fs:
                tag = "" if f["state"] == "confirmed" else " (to confirm)"
                lines.append(f"- {f['text']}{tag}")
                for s in f["sources"]:
                    quote = f": \"{s['quote']}\"" if s.get("quote") else ""
                    lines.append(f"  - source sentence {s['utterance_id']} at {s['start_ms']} ms{quote}")
            lines.append("")
        return "\n".join(lines).rstrip() + "\n"

    def orphans(self) -> dict:
        q = lambda sql: [tuple(r) for r in self._q(sql)]
        return {
            "facts_without_source": q("SELECT id FROM facts WHERE id NOT IN (SELECT fact_id FROM fact_sources)"),
            "sources_without_fact": q("SELECT rowid FROM fact_sources WHERE fact_id NOT IN (SELECT id FROM facts)"),
            "facts_without_subject": q("SELECT id FROM facts WHERE (subject_type='person' AND subject_id NOT IN (SELECT id FROM people))"
                                        " OR (subject_type='project' AND subject_id NOT IN (SELECT id FROM projects))"),
            "facts_on_merged_subject": q("SELECT id FROM facts WHERE (subject_type='person' AND subject_id IN (SELECT id FROM people WHERE merged_into IS NOT NULL))"
                                          " OR (subject_type='project' AND subject_id IN (SELECT id FROM projects WHERE merged_into IS NOT NULL))"),
            "aliases_without_person": q("SELECT person_id, alias FROM aliases WHERE person_id NOT IN (SELECT id FROM people)"),
            "aliases_on_merged_person": q("SELECT person_id, alias FROM aliases WHERE person_id IN (SELECT id FROM people WHERE merged_into IS NOT NULL)"),
            "project_aliases_without_project": q("SELECT project_id FROM project_aliases WHERE project_id NOT IN (SELECT id FROM projects)"),
            "voice_without_person": q("SELECT person_id FROM voice_profiles WHERE person_id NOT IN (SELECT id FROM people)"),
            "voice_without_consent": q("SELECT v.person_id FROM voice_profiles v JOIN people p ON p.id=v.person_id "
                                        "WHERE p.consent_state<>'given' AND lower(COALESCE(p.relation,''))<>'moi'"),
            "labels_without_person": q("SELECT utterance_id FROM utterance_voice WHERE label NOT IN ('moi','autre','incertain') "
                                        "AND CAST(label AS INTEGER) NOT IN (SELECT id FROM people)"),
            "labels_without_consent": q("SELECT u.utterance_id FROM utterance_voice u JOIN people p ON CAST(u.label AS INTEGER)=p.id "
                                         "WHERE u.label NOT IN ('moi','autre','incertain') AND p.consent_state<>'given' "
                                         "AND lower(COALESCE(p.relation,''))<>'moi'"),
            "presence_without_person": q("SELECT conversation_id, person_id FROM presence WHERE person_id NOT IN (SELECT id FROM people)"),
            "dangling_merge": q("SELECT id FROM people WHERE merged_into IS NOT NULL AND merged_into NOT IN (SELECT id FROM people)"),
        }
