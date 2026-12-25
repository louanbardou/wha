#!/usr/bin/env python3
"""Unknown voices: groups the sentences labelled "autre / incertain" (other / uncertain) by voice.py into groups (the screen only shows display labels from voice_names.display_label).
OBSERVATION MODE: clusters are written to voice_clusters.db and shown only in the admin (onglet Personnes). No network, no API.

What is stored (nothing else): one centroid per cluster (a unit vector), the ids of the sentences that belong to it
(utterance_id, start_ms, cosine to the centroid), a consent flag per cluster. NEVER stored: audio, or a vector per sentence
(they are recomputed on the fly with the same ONNX model as voice.py and dropped). voice.py, voice.db are only read.

Two layers:
  ClusterStore  pure Python (sqlite3 + array): what the admin (system python, no numpy) needs: list, name, merge, ignore, delete.
  Clusterer     numpy: assignment, agglomeration of the new sentences, merge of near clusters, rebuild after a deletion.

Rules : no nominative label without a name given by the owner; the consent is set to "given" in people.db
only when the owner names a cluster (action "name"); below the thresholds a sentence stays unknown; withdrawing the consent or
deleting the person erases the cluster; a sentence deleted from the journal leaves no member and no trace in a centroid.

  voice_clusters.py [loop|once|status|list|purge|forget-all]   (env DATA, VOICE_MODULE_DIR, VOICE_MODEL as voice.py)
"""
import array, math, os, sqlite3, sys, time
from pathlib import Path

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
USER = os.environ.get("VOICE_USER", "1")
# thresholds (cosine, ERes2Net). Chosen on a test bench.
T_ASSIGN = float(os.environ.get("VC_T_ASSIGN", "0.55"))     # a sentence joins an unknown cluster above this
T_NAMED = float(os.environ.get("VC_T_NAMED", "0.65"))       # ... a named one (nominative label): stricter
MARGIN_NAMED = float(os.environ.get("VC_MARGIN", "0.06"))   # and clearly better than the second cluster
T_NEW = float(os.environ.get("VC_T_NEW", "0.55"))           # average link to group still-unassigned sentences
T_MERGE = float(os.environ.get("VC_T_MERGE", "0.72"))       # two unknown clusters this close are one
MIN_CLUSTER = int(os.environ.get("VC_MIN_CLUSTER", "4"))    # a new cluster needs this many sentences
MAX_CLUSTERS = 200
MIN_S, MAX_S = 1.5, 20.0
CAP = 200                       # weight of a centroid never grows beyond this: it follows slow changes of the voice
REBUILD_N = 40                  # after a deletion the centroid is recomputed from at most this many members
BATCH = 300
MAX_ATTEMPTS = 3
RETENTION_DAYS = 30            # an unnamed centroid with no new sentence for this long is erased
OWNER_DATA = os.environ.get("VC_OWNER_DATA", "/var/lib/bracelet")   # the owner's account only for now
RETRY_S = 86400
OFFPEAK = os.environ.get("VC_HOURS", "0-6")     # Paris hours when the loop works ("0-24" = always)
STATES = ("active", "named", "ignored")

SCHEMA = """
CREATE TABLE IF NOT EXISTS clusters(id INTEGER PRIMARY KEY AUTOINCREMENT, centroid BLOB NOT NULL, n INTEGER NOT NULL,
  state TEXT NOT NULL DEFAULT 'active', person_id INTEGER, consent TEXT NOT NULL DEFAULT 'none', model TEXT NOT NULL,
  first_ms INTEGER, last_ms INTEGER, created_at REAL NOT NULL, updated_at REAL NOT NULL,
  name_source TEXT, evidence TEXT, named_at REAL, not_person TEXT NOT NULL DEFAULT '', last_seen_at REAL, confirmed_at REAL);
CREATE TABLE IF NOT EXISTS members(utterance_id INTEGER NOT NULL, start_ms INTEGER NOT NULL, cluster_id INTEGER,
  score REAL, attempts INTEGER NOT NULL DEFAULT 0, at REAL NOT NULL, PRIMARY KEY(utterance_id, start_ms));
CREATE INDEX IF NOT EXISTS members_cluster ON members(cluster_id);
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
"""


class Refused(Exception):
    pass


# ---------- tiny pure-python vector helpers (admin has no numpy) ----------
def _vec(b):
    a = array.array("f")
    a.frombytes(bytes(b))
    return a


def _unit(values):
    n = math.sqrt(sum(x * x for x in values)) or 1.0
    return array.array("f", (x / n for x in values))


def _blob(v):
    return array.array("f", v).tobytes()


def _mix(b1, n1, b2, n2):
    """Weighted mean of two unit centroids, as a unit vector."""
    a, b = _vec(b1), _vec(b2)
    if len(a) != len(b):
        raise Refused("different models")
    return _blob(_unit([x * n1 + y * n2 for x, y in zip(a, b)]))


def connect(path, write=True):
    if write:
        db = sqlite3.connect(str(path), timeout=30)
        # no WAL and secure_delete: a deleted centroid must not stay in a side file or in free pages
        db.executescript("PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON;" + SCHEMA)
        have = {r[1] for r in db.execute("PRAGMA table_info(clusters)")}
        for col, ddl in (("name_source", "TEXT"), ("evidence", "TEXT"), ("named_at", "REAL"), ("not_person", "TEXT NOT NULL DEFAULT ''"),
                          ("last_seen_at", "REAL"), ("confirmed_at", "REAL")):
            if col not in have:                       # a database made by an earlier version
                db.execute(f"ALTER TABLE clusters ADD COLUMN {col} {ddl}")
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    else:
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
    db.row_factory = sqlite3.Row
    return db


class ClusterStore:
    def __init__(self, path, now=time.time):
        self.path, self.now = str(path), now
        self.db = connect(path)

    @classmethod
    def open_ro(cls, path):
        """Read-only view (the admin lists voices with it)."""
        self = cls.__new__(cls)
        self.path, self.now, self.db = str(path), time.time, connect(path, write=False)
        return self

    def close(self):
        self.db.close()

    # ----- reads -----
    def clusters(self, states=STATES):
        marks = ",".join("?" * len(states))
        return [dict(r) for r in self.db.execute(
            f"SELECT id,n,state,person_id,consent,model,first_ms,last_ms,created_at,updated_at,name_source,evidence,named_at,not_person,last_seen_at,confirmed_at FROM clusters WHERE state IN ({marks}) ORDER BY id", states)]

    def centroids(self):
        return [(r["id"], r["state"], r["person_id"], r["n"], bytes(r["centroid"])) for r in
                self.db.execute("SELECT id,state,person_id,n,centroid FROM clusters ORDER BY id")]

    def get(self, cid):
        r = self.db.execute("SELECT * FROM clusters WHERE id=?", (int(cid),)).fetchone()
        return dict(r) if r else None

    def members(self, cid, limit=None):
        sql = "SELECT utterance_id,start_ms,score FROM members WHERE cluster_id=? ORDER BY start_ms DESC"
        return [dict(r) for r in self.db.execute(sql + (f" LIMIT {int(limit)}" if limit else ""), (int(cid),))]

    def meta(self, key, default=None):
        r = self.db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return r[0] if r else default

    def set_meta(self, key, value):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO meta VALUES(?,?)", (key, str(value)))

    # ----- writes -----
    def create(self, centroid, n, model, members, state="active"):
        """members = [(utterance_id, start_ms, score)]. Returns the cluster id."""
        if len(self.clusters()) >= MAX_CLUSTERS:
            return None
        t = self.now()
        starts = [m[1] for m in members]
        with self.db:
            cid = self.db.execute("INSERT INTO clusters(centroid,n,state,model,first_ms,last_ms,created_at,updated_at,last_seen_at) VALUES(?,?,?,?,?,?,?,?,?)",
                                  (_blob(centroid), int(n), state, model, min(starts) if starts else None, max(starts) if starts else None, t, t, t)).lastrowid
            self.db.executemany("INSERT OR REPLACE INTO members VALUES(?,?,?,?,0,?)", [(u, s, cid, sc, t) for u, s, sc in members])
        return cid

    def update_centroid(self, cid, centroid, n, last_ms=None):
        with self.db:
            self.db.execute("UPDATE clusters SET centroid=?, n=?, updated_at=?, last_ms=MAX(COALESCE(last_ms,0),?) WHERE id=?",
                            (_blob(centroid), int(n), self.now(), last_ms or 0, int(cid)))

    def add_members(self, cid, members):
        t = self.now()
        with self.db:
            self.db.execute("UPDATE clusters SET last_seen_at=? WHERE id=?", (t, int(cid)))
            self.db.executemany("INSERT OR REPLACE INTO members VALUES(?,?,?,?,0,?)", [(u, s, cid, sc, t) for u, s, sc in members])

    def note_unassigned(self, utterance_id, start_ms):
        """A sentence that fit nowhere: remembered (so it is not recomputed every night), retried a few times."""
        with self.db:
            self.db.execute("INSERT INTO members VALUES(?,?,NULL,NULL,1,?) ON CONFLICT(utterance_id,start_ms) DO UPDATE SET "
                            "attempts=attempts+1, at=excluded.at WHERE cluster_id IS NULL", (int(utterance_id), int(start_ms), self.now()))

    def known(self):
        """(utterance_id, start_ms) already handled: assigned, or tried too often, or tried less than a day ago."""
        t = self.now()
        return {(r[0], r[1]) for r in self.db.execute(
            "SELECT utterance_id,start_ms FROM members WHERE cluster_id IS NOT NULL OR attempts>=? OR at>?", (MAX_ATTEMPTS, t - RETRY_S))}

    def set_state(self, cid, state, person_id=None, consent=None):
        if state not in STATES:
            raise Refused("unknown state")
        with self.db:
            self.db.execute("UPDATE clusters SET state=?, person_id=?, consent=COALESCE(?,consent), updated_at=? WHERE id=?",
                            (state, person_id, consent, self.now(), int(cid)))

    def delete(self, cid):
        """The voice is erased: centroid and member list. Returns the number of members dropped."""
        with self.db:
            k = self.db.execute("DELETE FROM members WHERE cluster_id=?", (int(cid),)).rowcount
            self.db.execute("DELETE FROM clusters WHERE id=?", (int(cid),))
        return k

    def merge(self, keep, drop):
        a, b = self.get(keep), self.get(drop)
        if a is None or b is None or keep == drop:
            raise Refused("voix introuvable")
        if a["model"] != b["model"]:
            raise Refused("different models")
        if b["state"] == "named" and not (a["state"] == "named" and a["person_id"] == b["person_id"]):
            raise Refused("the merged voice is already named: keep it as the destination")
        n1, n2 = min(a["n"], CAP), min(b["n"], CAP)
        c = _mix(a["centroid"], n1, b["centroid"], n2)
        with self.db:
            self.db.execute("UPDATE members SET cluster_id=? WHERE cluster_id=?", (int(keep), int(drop)))
            self.db.execute("DELETE FROM clusters WHERE id=?", (int(drop),))
            self.db.execute("UPDATE clusters SET not_person=? WHERE id=?",
                            (",".join(sorted(set(filter(None, (a["not_person"] + "," + b["not_person"]).split(","))))), int(keep)))
            self.db.execute("UPDATE clusters SET centroid=?, n=?, first_ms=MIN(COALESCE(first_ms,?),?), last_ms=MAX(COALESCE(last_ms,0),?), updated_at=? WHERE id=?",
                            (c, a["n"] + b["n"], b["first_ms"] or 0, b["first_ms"] or 0, b["last_ms"] or 0, self.now(), int(keep)))
        return {"members": self.db.execute("SELECT COUNT(*) FROM members WHERE cluster_id=?", (int(keep),)).fetchone()[0]}

    def forget_all(self):
        with self.db:
            for t in ("members", "clusters", "meta"):
                self.db.execute(f"DELETE FROM {t}")
        self.db.execute("VACUUM")

    def orphans(self):
        q = lambda sql: [tuple(r) for r in self.db.execute(sql)]
        return {
            "members_without_cluster": q("SELECT utterance_id FROM members WHERE cluster_id IS NOT NULL AND cluster_id NOT IN (SELECT id FROM clusters)"),
            "named_without_person": q("SELECT id FROM clusters WHERE state='named' AND person_id IS NULL"),
            "consent_without_name": q("SELECT id FROM clusters WHERE consent='given' AND state<>'named'"),
            "person_on_unnamed": q("SELECT id FROM clusters WHERE state<>'named' AND person_id IS NOT NULL"),
            "name_without_source": q("SELECT id FROM clusters WHERE state='named' AND (name_source IS NULL OR evidence IS NULL OR evidence=''"
                                     " ) AND name_source<>'owner'"),
        }

    # ----- people.db side (people_db API only) -----
    def _apply_name(self, c, pid, people, source, evidence):
        """The print goes to people.db, the members become nominative labels. Consent must already be "given"."""
        cid = c["id"]
        old = [v for v in people.voice_profiles() if v["person_id"] == pid and v["model"] == c["model"]]
        if old:                                     # a second voice of the same person: mean of both prints
            vector = _mix(old[0]["vector"], max(old[0]["n_samples"], 1), c["centroid"], max(c["n"], 1))
            people.set_voice_profile(pid, c["model"], vector, old[0]["n_samples"] + c["n"])
        else:
            people.set_voice_profile(pid, c["model"], bytes(c["centroid"]), c["n"])
        for m in self.members(cid):                  # only the sentences clearly in the voice get the name
            if (m["score"] or 0) >= T_NAMED:
                people.set_utterance_label(m["utterance_id"], m["start_ms"], str(pid), m["score"], c["model"])
        with self.db:
            self.db.execute("UPDATE clusters SET state='named', person_id=?, consent='given', name_source=?, evidence=?, named_at=?, updated_at=?, confirmed_at=? WHERE id=?",
                            (pid, source, str(evidence)[:500], self.now(), self.now(), self.now() if source == "owner" else None, cid))
        return {"person_id": pid, "labels": sum((m["score"] or 0) >= T_NAMED for m in self.members(cid))}

    # ----- interface for the name inference (voice_names.py) -----
    def groups(self, j, states=("active", "named"), per_cluster=200):
        """[(cluster_id, [(utterance_id, start_ms, end_ms, conversation_id)])] : the sentences of each voice, newest first.
        `j` is a read-only connection to bracelet.db. Sentences gone from the journal are skipped. No vector, no audio."""
        out = []
        for c in self.clusters(states):
            items = []
            for m in self.members(c["id"], per_cluster):
                r = j.execute("SELECT end_ms,conversation_id FROM utterances WHERE id=? AND start_ms=?", (m["utterance_id"], m["start_ms"])).fetchone()
                if r:
                    items.append((m["utterance_id"], m["start_ms"], r[0], r[1]))
            out.append((c["id"], items))
        return out

    def set_cluster_name(self, cluster_id, person_id, evidence_ref, people):
        """The inference found who this voice is. Refused unless the person exists and her consent is already "given"
        (this call never gives it) and the evidence is not empty. A voice the owner said "that is not them" for stays refused."""
        c = self.get(cluster_id)
        if c is None or c["state"] == "ignored":
            raise Refused("voix introuvable")
        if not str(evidence_ref or "").strip():
            raise Refused("indices obligatoires")
        p = people.get_person(int(person_id))
        if p is None or p["merged_into"] is not None:
            raise Refused("fiche introuvable")
        if p["consent_state"] != "given":
            raise Refused("consent not given")
        if str(p["id"]) in c["not_person"].split(","):
            raise Refused("ruled out by the owner")
        if c["state"] == "named" and c["person_id"] != p["id"]:
            self.clear_cluster_name(cluster_id, people)
            c = self.get(cluster_id)
        return self._apply_name(c, p["id"], people, "inferred", evidence_ref)

    def clear_cluster_name(self, cluster_id, people=None):
        """The voice becomes unknown again: nominative labels of its members go; the person's print goes too unless another
        of her voices is still named."""
        c = self.get(cluster_id)
        if c is None or c["state"] != "named":
            return {"cleared": 0}
        if people is not None:
            self.unname_labels(people, cluster_id)
            others = self.db.execute("SELECT COUNT(*) FROM clusters WHERE state='named' AND person_id=? AND id<>?", (c["person_id"], c["id"])).fetchone()[0]
            if not others:
                with people._tx():
                    people.db.execute("DELETE FROM voice_profiles WHERE person_id=? AND model=?", (c["person_id"], c["model"]))
        with self.db:
            self.db.execute("UPDATE clusters SET state='active', person_id=NULL, consent='none', name_source=NULL, evidence=NULL, named_at=NULL, confirmed_at=NULL, updated_at=? WHERE id=?",
                            (self.now(), c["id"]))
        return {"cleared": 1}

    def reject_name(self, cluster_id, people=None):
        """"that is not them": the name is removed and never proposed again for this voice."""
        c = self.get(cluster_id)
        if c is None:
            raise Refused("voix introuvable")
        pid = c["person_id"]
        self.clear_cluster_name(cluster_id, people)
        if pid is not None:
            with self.db:
                self.db.execute("UPDATE clusters SET not_person=? WHERE id=?", (",".join(sorted(set(filter(None, c["not_person"].split(","))) | {str(pid)})), c["id"]))
        return {"rejected": pid}

    def name(self, cid, people, person_id=None, new_name=None, relation=None, consent_at=None):
        """Optional manual path (the owner is never required to use it): consent is recorded, then as set_cluster_name."""
        c = self.get(cid)
        if c is None or c["state"] == "ignored":
            raise Refused("voix introuvable")
        if (person_id is None) == (not new_name):
            raise Refused("an existing profile OR a new name")
        if person_id is not None:
            p = people.get_person(int(person_id))
            if p is None or p["merged_into"] is not None:
                raise Refused("fiche introuvable")
            pid = p["id"]
        else:
            pid = people.add_person(str(new_name).strip()[:200], relation=relation)
        people.set_consent(pid, "given", consent_at)
        return self._apply_name(c, pid, people, "owner", "named by the owner")

    def confirm_name(self, cluster_id):
        """Passive, optional check by the owner: "probable" becomes confirmed."""
        c = self.get(cluster_id)
        if c is None or c["state"] != "named":
            raise Refused("voice not named")
        with self.db:
            self.db.execute("UPDATE clusters SET confirmed_at=? WHERE id=?", (self.now(), int(cluster_id)))

    @staticmethod
    def probable(c):
        """An inferred name stays "probable" until the owner has looked at it."""
        return c["state"] == "named" and c["name_source"] == "inferred" and not c["confirmed_at"]

    @staticmethod
    def may_decide(c):
        """An inferred name is NEVER a basis to decide an access or a sending (sending stays under the owner's explicit validation)."""
        return False

    def purge_stale(self, days=RETENTION_DAYS):
        """Retention: an unnamed centroid with no new sentence for `days` days is erased with its members; so are old
        sentences that fitted nowhere. Named voices are kept (they end with the person or the consent)."""
        limit = self.now() - days * 86400
        gone = [r[0] for r in self.db.execute("SELECT id FROM clusters WHERE state<>'named' AND COALESCE(last_seen_at, created_at)<?", (limit,))]
        for cid in gone:
            self.delete(cid)
        with self.db:
            k = self.db.execute("DELETE FROM members WHERE cluster_id IS NULL AND at<?", (limit,)).rowcount
        return {"clusters": len(gone), "unassigned": k}

    def erase_person(self, person_id, people):
        """One action: every voice named for this person (centroid, name, evidence, labels), her print, then her record
        in people.db (people_db.delete_person: facts, aliases, presences...)."""
        n = 0
        for c in self.clusters(("named",)):
            if c["person_id"] == int(person_id):
                self.unname_labels(people, c["id"])
                self.delete(c["id"])
                n += 1
        return {"voices": n, "person": people.delete_person(int(person_id))}

    def sync_consent(self, people):
        """A person deleted or whose consent is not "given" any more: the cluster (centroid, members) is erased."""
        gone = []
        for c in self.clusters(("named",)):
            p = people.get_person(c["person_id"]) if c["person_id"] is not None else None
            if p is None or p["merged_into"] is not None or p["consent_state"] != "given":
                self.delete(c["id"])
                gone.append(c["id"])
        return gone

    def unname_labels(self, people, cid):
        """Delete the nominative labels of this cluster's members (used when the voice is deleted)."""
        with people._tx():
            for m in self.members(cid):
                people.db.execute("DELETE FROM utterance_voice WHERE utterance_id=? AND start_ms IS ? AND label NOT IN ('moi','autre','incertain')",
                                  (m["utterance_id"], m["start_ms"]))

    def delete_voice(self, cid, people=None):
        """"delete the voice": centroid, members, and (if named) the person's nominative labels from this cluster.
        The person's own voice print in people.db stays: it is removed by withdrawing consent or deleting the person."""
        c = self.get(cid)
        if c is None:
            raise Refused("voix introuvable")
        if people is not None and c["state"] == "named":
            self.unname_labels(people, cid)
        return {"members": self.delete(cid)}


# ======================= numpy layer =======================
def _np():
    import numpy as np
    return np


def agglomerate(V, t_link, min_size):
    """Average-linkage on cosine for unit rows of V. Returns lists of row indices (size >= min_size), the others are dropped."""
    np = _np()
    n = len(V)
    if n == 0:
        return []
    groups = [[i] for i in range(n)]
    sums = [V[i].astype(np.float64).copy() for i in range(n)]
    S = V @ V.T
    link = S.astype(np.float64).copy()          # average similarity between groups (kept in sync)
    np.fill_diagonal(link, -1)
    alive = np.ones(n, bool)
    while True:
        masked = np.where(alive[:, None] & alive[None, :], link, -1)
        k = int(np.argmax(masked))
        i, j = divmod(k, n)
        if masked[i, j] < t_link:
            break
        gi, gj = len(groups[i]), len(groups[j])
        # Lance-Williams for the average link
        link[i, :] = (link[i, :] * gi + link[j, :] * gj) / (gi + gj)
        link[:, i] = link[i, :]
        link[i, i] = -1
        groups[i] += groups[j]
        groups[j] = []
        alive[j] = False
    return [g for g, a in zip(groups, alive) if a and len(g) >= min_size]


class Clusterer:
    """One pass. `embed(utterance) -> unit vector | None` is injected (voice.audio_of + voice.embed in production)."""

    def __init__(self, store, model, embed, now=time.time):
        self.store, self.model, self.embed, self.now = store, model, embed, now

    def _matrix(self):
        np = _np()
        rows = self.store.centroids()
        if not rows:
            return [], np.zeros((0, 1), np.float32)
        return rows, np.stack([np.asarray(_vec(r[4]), np.float32) for r in rows])

    def process(self, todo, people=None):
        """todo = [{id, start_ms, end_ms, label, score}]. Returns counts."""
        np = _np()
        rows, C = self._matrix()
        info = {"assigned": 0, "named": 0, "new_clusters": 0, "unassigned": 0, "skipped": 0, "merged": 0}
        pool, pool_items = [], []
        changed = {}                              # cid -> (centroid ndarray, n)
        added = {}                                # cid -> [(u, s, score)]
        for u in todo:
            v = self.embed(u)
            if v is None or not np.isfinite(v).all():
                info["skipped"] += 1
                continue
            best = None
            if len(rows):
                sims = C @ v
                order = np.argsort(sims)[::-1]
                i = int(order[0])
                second = float(sims[order[1]]) if len(order) > 1 else -1.0
                best = (i, float(sims[i]), second)
            if best:
                cid, state, pid, n, _ = rows[best[0]]
                ok = best[1] >= (T_NAMED if state == "named" else T_ASSIGN)
                if state == "named":
                    ok = ok and best[1] - best[2] >= MARGIN_NAMED and people is not None
                if ok:
                    if state == "named":
                        try:
                            people.set_utterance_label(u["id"], u["start_ms"], str(pid), best[1], self.model)
                            info["named"] += 1
                        except ValueError:                  # consent withdrawn meanwhile: the sentence stays unknown
                            info["unassigned"] += 1
                            self.store.note_unassigned(u["id"], u["start_ms"])
                            continue
                    cen, cn = changed.get(cid, (C[best[0]].copy(), n))
                    cen = cen * min(cn, CAP) + v
                    cen = cen / (np.linalg.norm(cen) or 1.0)
                    changed[cid] = (cen.astype(np.float32), cn + 1)
                    C[best[0]] = changed[cid][0]
                    added.setdefault(cid, []).append((u["id"], u["start_ms"], best[1]))
                    info["assigned"] += 1
                    continue
            if u.get("label") == "autre":
                pool.append(v)
                pool_items.append(u)
            else:                                           # "incertain": may join a cluster, never seeds one
                info["unassigned"] += 1
                self.store.note_unassigned(u["id"], u["start_ms"])
        for cid, (cen, n) in changed.items():
            self.store.update_centroid(cid, cen, n, last_ms=max(s for _, s, _ in added[cid]))
            self.store.add_members(cid, added[cid])
        if pool:
            P = np.stack(pool)
            used = set()
            for g in agglomerate(P, T_NEW, MIN_CLUSTER):
                cen = P[g].mean(0)
                cen = (cen / (np.linalg.norm(cen) or 1.0)).astype(np.float32)
                mem = [(pool_items[i]["id"], pool_items[i]["start_ms"], float(P[i] @ cen)) for i in g]
                if self.store.create(cen, len(g), self.model, mem) is not None:
                    info["new_clusters"] += 1
                    used.update(g)
            for i, u in enumerate(pool_items):
                if i not in used:
                    info["unassigned"] += 1
                    self.store.note_unassigned(u["id"], u["start_ms"])
        info["merged"] = self.merge_close()
        return info

    def merge_close(self):
        """Unknown clusters whose centroids are closer than T_MERGE are one voice."""
        np = _np()
        done = 0
        while True:
            act = [(r[0], np.asarray(_vec(r[4]), np.float32)) for r in self.store.centroids() if r[1] == "active"]
            if len(act) < 2:
                return done
            M = np.stack([v for _, v in act])
            S = M @ M.T
            np.fill_diagonal(S, -1)
            i, j = divmod(int(np.argmax(S)), len(act))
            if S[i, j] < T_MERGE:
                return done
            a, b = act[i][0], act[j][0]
            keep, drop = (a, b) if self.store.get(a)["n"] >= self.store.get(b)["n"] else (b, a)
            self.store.merge(keep, drop)
            done += 1

    def rebuild_after_deletion(self, alive, embed_member):
        """alive = set of (utterance_id, start_ms) still in the journal. Members gone are dropped; a cluster that lost
        members gets its centroid recomputed from at most REBUILD_N remaining ones (re-embedded, not stored); empty = erased."""
        np = _np()
        out = {"members": 0, "rebuilt": 0, "erased": 0}
        for c in self.store.clusters():
            ms = self.store.members(c["id"])
            gone = [m for m in ms if (m["utterance_id"], m["start_ms"]) not in alive]
            if not gone:
                continue
            with self.store.db:
                self.store.db.executemany("DELETE FROM members WHERE utterance_id=? AND start_ms=?", [(m["utterance_id"], m["start_ms"]) for m in gone])
            out["members"] += len(gone)
            left = [m for m in ms if (m["utterance_id"], m["start_ms"]) in alive]
            vs = []
            for m in sorted(left, key=lambda m: -(m["score"] or 0))[:REBUILD_N]:
                v = embed_member(m)
                if v is not None and np.isfinite(v).all():
                    vs.append(v)
            if not vs:
                self.store.delete(c["id"])
                out["erased"] += 1
                continue
            cen = np.mean(vs, 0)
            cen = (cen / (np.linalg.norm(cen) or 1.0)).astype(np.float32)
            self.store.update_centroid(c["id"], cen, len(left))
            out["rebuilt"] += 1
        with self.store.db:                      # sentences never assigned and gone from the journal
            self.store.db.executemany("DELETE FROM members WHERE cluster_id IS NULL AND utterance_id=? AND start_ms=?",
                                      [(u, s) for u, s in self.store.db.execute("SELECT utterance_id,start_ms FROM members WHERE cluster_id IS NULL").fetchall() if (u, s) not in alive])
        return out


# ======================= production wiring =======================
def _voice():
    d = os.environ.get("VOICE_MODULE_DIR", str(Path(__file__).resolve().parent))
    if d not in sys.path:
        sys.path.insert(0, d)
    import voice
    return voice


def in_window(now=None):
    from zoneinfo import ZoneInfo
    import datetime as dt
    a, b = (int(x) for x in OFFPEAK.split("-"))
    h = dt.datetime.fromtimestamp(now or time.time(), ZoneInfo("Europe/Paris")).hour
    return a <= h < b


def open_ro(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)


def run_once(store, people_path=None, limit=BATCH):
    """Reads voice.db and bracelet.db read-only. Returns the counts, or None if the voice model changed."""
    owner_only()
    voice = _voice()
    vdb = open_ro(DATA / "voice.db")
    j = voice.journal()
    try:
        prof = vdb.execute("SELECT model,thr_me,confirmed_at FROM profiles WHERE user=?", (USER,)).fetchone()
        if prof is None or prof[2] is None:
            return {"waiting": "no confirmed voice print"}
        model = voice.model_id()
        if prof[0] != model:
            return None
        people = None
        if people_path and Path(people_path).exists():
            from people_db import PeopleDB
            people = PeopleDB(people_path)
        try:
            store.purge_stale()
            if people is not None:
                store.sync_consent(people)
            alive = set(j.execute("SELECT id,start_ms FROM utterances"))
            cl = Clusterer(store, model, None)
            cache = {}

            def embed_member(m):
                row = j.execute("SELECT start_ms,end_ms FROM utterances WHERE id=? AND start_ms=?", (m["utterance_id"], m["start_ms"])).fetchone()
                return _embed_span(voice, j, row, cache) if row else None
            purged = cl.rebuild_after_deletion(alive, embed_member)
            if people is not None:
                purge_labels(people, alive)
            known = store.known()
            rows = vdb.execute("SELECT utterance_id,start_ms,label,score FROM labels WHERE user=? AND label IN ('autre','incertain') "
                               "ORDER BY start_ms DESC", (USER,)).fetchall()
            todo = []
            for uid, sm, label, score in rows:
                if (uid, sm) in known or (uid, sm) not in alive:
                    continue
                e = j.execute("SELECT end_ms FROM utterances WHERE id=? AND start_ms=?", (uid, sm)).fetchone()
                if e and (e[0] - sm) / 1000 >= MIN_S:
                    todo.append({"id": uid, "start_ms": sm, "end_ms": e[0], "label": label, "score": score})
                if len(todo) >= limit:
                    break
            cl.embed = lambda u: _embed_span(voice, j, (u["start_ms"], u["end_ms"]), cache)
            info = cl.process(todo, people)
            info["purged"] = purged
            info["todo"] = len(todo)
            return info
        finally:
            if people is not None:
                people.close()
    finally:
        j.close()
        vdb.close()


def purge_labels(people, alive):
    """Labels (nominative or not) of sentences no longer in the journal leave people.db."""
    with people._tx():
        for uid, sm in people.db.execute("SELECT utterance_id,start_ms FROM utterance_voice").fetchall():
            if (uid, sm) not in alive:
                people.db.execute("DELETE FROM utterance_voice WHERE utterance_id=? AND start_ms IS ?", (uid, sm))


def _embed_span(voice, j, row, cache):
    x = voice.audio_of(j, row[0], row[1], cache)
    if len(x) < MIN_S * voice.RATE:
        return None
    try:
        return voice.embed(x)
    except (ValueError, RuntimeError):
        return None


def owner_only():
    """Test phase: the owner's space only. Another account's data folder is refused."""
    if os.path.realpath(str(DATA)) != os.path.realpath(OWNER_DATA) and os.environ.get("VC_ALLOW_ANY_SPACE") != "1":
        raise Refused(f"space {DATA} refused: owner account only")


def store_path():
    return Path(os.environ.get("VC_DB", str(DATA / "voice_clusters.db")))


def main():
    os.umask(0o077)
    owner_only()
    cmd = sys.argv[1] if len(sys.argv) > 1 else "loop"
    store = ClusterStore(store_path())
    people_path = os.environ.get("PEOPLE_DB", str(DATA / "people.db"))
    if cmd == "status":
        cs = store.clusters()
        print(f"{len(cs)} voix: " + ", ".join(f"#{c['id']} {c['state']} n={c['n']}" for c in cs), store.orphans())
    elif cmd == "list":
        for c in store.clusters():
            print(c["id"], c["state"], c["n"], c["consent"])
    elif cmd == "once":
        print(run_once(store, people_path))
    elif cmd == "forget-all":
        store.forget_all()
    else:
        while True:
            try:
                if in_window():
                    info = run_once(store, people_path)
                    if info and info.get("todo"):
                        print(f"voice groups: {info}", flush=True)        # counts only, never a text
                    time.sleep(5 if info and info.get("todo") == BATCH else 900)
                else:
                    time.sleep(900)
            except Exception as e:
                print(f"voice groups: error, retrying in 15 min: {type(e).__name__}: {str(e)[:200]}", flush=True)
                time.sleep(900)


if __name__ == "__main__":
    main()
