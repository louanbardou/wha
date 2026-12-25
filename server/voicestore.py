#!/usr/bin/env python3
"""voicestore.py: the voice profile of ONE account (stdlib only, no numpy, no network).

Shared by three processes, always on the folder of the account concerned ($DATA of the account):
  - server.py   routes /bracelet/api/voice* : consent, request of a reading, state, erasure
  - agent/voice.py (service wha-voice@<account>)   computes the print and the labels
  - Ask / summaries / tasks   only call speaker_label() (read only, bracelet.db of the account)

Where things live:
  voice.db (600, in the account folder, never shared)   profiles, consent, enrolments, state
  bracelet.db of the account                            utterance_voice(utterance_id, start_ms, label, score, model)
  No clip, no audio extract, no vector of anyone else is written anywhere: the other voices are compared in memory, then dropped.

Erasure (erase): profile, enrolment requests, every label, the three old WAV files, in ONE transaction that also raises
`generation`. A computation that started before (voice.py) compares the generation inside its own write transaction and
writes nothing. The consent trace stays (a date and a version, no voice data).
"""
import os, re, sqlite3, time
from pathlib import Path

TEXT_VERSION = "2026-12-06"            # version of the text read aloud for the voice setup
SCOPE = "enrol"
LABELS = ("moi", "autre", "incertain")
WINDOW_MIN_MS, WINDOW_MAX_MS = 25_000, 90_000      # contract: a reading of 30 to 60 s; some slack
FUTURE_MS, PAST_MS = 120_000, 24 * 3600_000        # not in the future (2 min), not older than 24 h
ENROL_ID = re.compile(r"[A-Za-z0-9_-]{1,64}")

SCHEMA = """
CREATE TABLE IF NOT EXISTS profiles(model TEXT NOT NULL, vector BLOB NOT NULL, created_at TEXT NOT NULL,
  text_version TEXT NOT NULL, generation INTEGER NOT NULL);
CREATE UNIQUE INDEX IF NOT EXISTS profiles_one ON profiles((1));
CREATE TABLE IF NOT EXISTS consent(scope TEXT NOT NULL, text_version TEXT NOT NULL, granted INTEGER NOT NULL, at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS enrolments(id TEXT PRIMARY KEY, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
  requested_at REAL NOT NULL, status TEXT NOT NULL, reason TEXT, generation INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
INSERT OR IGNORE INTO state VALUES('generation','0');
"""
LABEL_SCHEMA = """
CREATE TABLE IF NOT EXISTS utterance_voice(utterance_id INTEGER NOT NULL, start_ms INTEGER NOT NULL,
  label TEXT NOT NULL CHECK(label IN ('moi','autre','incertain')), score REAL, model TEXT,
  PRIMARY KEY(utterance_id, start_ms));
"""
# a deleted sentence takes its label with it, in the same transaction, whoever deletes it (deletion.py, tests, repairs)
LABEL_TRIGGER = """
CREATE TRIGGER IF NOT EXISTS utterance_voice_gc AFTER DELETE ON utterances BEGIN
  DELETE FROM utterance_voice WHERE utterance_id=old.id AND start_ms=old.start_ms; END;
"""


class Refused(Exception):
    """A request the account may not make (reason: a short code)."""

    def __init__(self, code, reason=None):
        super().__init__(code)
        self.code, self.reason = code, reason


class LegacyVoiceDb(RuntimeError):
    """voice.db of the first observation service (table profiles(user, ...)): run the migration of the deployment script."""


def iso(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t if t is not None else time.time()))


def connect(data, timeout=30):
    """voice.db of the account, created 600 if absent. No WAL: nothing of an erased print can stay in a side file."""
    data = Path(data)
    path = data / "voice.db"
    new = not path.exists()
    db = sqlite3.connect(path, timeout=timeout, isolation_level=None)      # explicit transactions below
    if new:
        os.chmod(path, 0o600)
    cols = [r[1] for r in db.execute("PRAGMA table_info(profiles)")]
    if cols and "user" in cols:
        db.close()
        raise LegacyVoiceDb(str(path))
    db.executescript("PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON;" + SCHEMA)
    return db


def ensure_labels(data):
    """utterance_voice and its trigger in the account's bracelet.db (only if the journal exists: never creates it)."""
    path = Path(data) / "bracelet.db"
    if not path.is_file():
        return False
    j = sqlite3.connect(path, timeout=30, isolation_level=None)
    try:
        j.executescript(LABEL_SCHEMA)
        if j.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='utterances'").fetchone():
            j.executescript(LABEL_TRIGGER)
        return True
    finally:
        j.close()


def attach_journal(db, data):
    """Attach the account's bracelet.db as `j` to a voice.db connection (outside any transaction). False if there is none."""
    path = Path(data) / "bracelet.db"
    if not path.is_file():
        return False
    db.execute("ATTACH DATABASE ? AS j", (str(path),))
    db.execute("PRAGMA j.secure_delete=ON")
    return True


def has_labels_table(db):
    return bool(db.execute("SELECT 1 FROM j.sqlite_master WHERE type='table' AND name='utterance_voice'").fetchone())


def generation(db):
    return int(db.execute("SELECT value FROM state WHERE key='generation'").fetchone()[0])


def bump(db):
    db.execute("UPDATE state SET value=CAST(value AS INTEGER)+1 WHERE key='generation'")


def consent_ok(db):
    """The last answer for `enrol` is a yes, given for the text that is on screen now."""
    row = db.execute("SELECT granted,text_version FROM consent WHERE scope=? ORDER BY rowid DESC LIMIT 1", (SCOPE,)).fetchone()
    return bool(row and row[0] and row[1] == TEXT_VERSION)


def state_get(db, key, default=None):
    row = db.execute("SELECT value FROM state WHERE key=?", (key,)).fetchone()
    return row[0] if row else default


def state_set(db, key, value):
    if value is None:
        db.execute("DELETE FROM state WHERE key=?", (key,))
    else:
        db.execute("INSERT OR REPLACE INTO state VALUES(?,?)", (key, str(value)))


# ---------- what the routes do ----------

def state(data, now=None):
    """GET /voice: {state: none|waiting|ready|failed, reason?, text_version, enrolled_at?, sentences_labelled?}. No score, no vector."""
    if not (Path(data) / "voice.db").exists():            # reading the state creates nothing
        return {"state": "none", "text_version": TEXT_VERSION}
    db = connect(data)
    try:
        out = {"state": "none", "text_version": TEXT_VERSION}
        profile = db.execute("SELECT created_at FROM profiles").fetchone()
        last = db.execute("SELECT status,reason FROM enrolments ORDER BY requested_at DESC, rowid DESC LIMIT 1").fetchone()
        broken = state_get(db, "failed_reason")
        if profile:
            out["enrolled_at"] = profile[0]
            out["state"] = "ready"
            if broken:                                 # e.g. the model changed: the print can no longer be used
                out.update(state="failed", reason=broken)
        if last and last[0] in ("pending", "processing"):
            out["state"] = "waiting"
        elif last and last[0] == "failed" and not profile:
            out.update(state="failed", reason=last[1] or "failed")
        if profile:
            out["sentences_labelled"] = count_labels(data)
        return out
    finally:
        db.close()


def count_labels(data):
    path = Path(data) / "bracelet.db"
    if not path.is_file():
        return 0
    j = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
    try:
        return j.execute("SELECT COUNT(*) FROM utterance_voice").fetchone()[0]
    except sqlite3.Error:
        return 0
    finally:
        j.close()


def set_consent(data, text_version, granted):
    """POST /consent. Withdrawing erases everything (print, labels, requests). Returns nothing."""
    if granted is not True and granted is not False:
        raise Refused("bad_request", "granted")
    if granted:
        if text_version != TEXT_VERSION:
            raise Refused("bad_request", "text_version")
        db = connect(data)
        try:
            db.execute("BEGIN IMMEDIATE")
            db.execute("INSERT INTO consent VALUES(?,?,1,?)", (SCOPE, TEXT_VERSION, iso()))
            db.execute("COMMIT")
        finally:
            db.close()
    else:
        erase(data, withdraw=True)


def request_enrol(data, enrol_id, start_ms, end_ms, now=None):
    """POST /enrol: a reading window. 409 without consent; idempotent on the id."""
    now = time.time() if now is None else now
    if isinstance(enrol_id, int) and not isinstance(enrol_id, bool):
        enrol_id = str(enrol_id)
    if not isinstance(enrol_id, str) or not ENROL_ID.fullmatch(enrol_id):
        raise Refused("bad_request", "id")
    for v in (start_ms, end_ms):
        if type(v) is not int or not 0 < v < 10 ** 14:
            raise Refused("bad_request", "window")
    db = connect(data)
    try:
        db.execute("BEGIN IMMEDIATE")
        try:
            if not consent_ok(db):
                raise Refused("consent_required")
            if db.execute("SELECT 1 FROM enrolments WHERE id=?", (enrol_id,)).fetchone():
                db.execute("COMMIT")
                return
            if not WINDOW_MIN_MS <= end_ms - start_ms <= WINDOW_MAX_MS:
                raise Refused("bad_request", "window_length")
            if end_ms > now * 1000 + FUTURE_MS or start_ms < now * 1000 - PAST_MS:
                raise Refused("bad_request", "window_time")
            db.execute("UPDATE enrolments SET status='superseded' WHERE status IN ('pending','processing')")
            db.execute("INSERT INTO enrolments VALUES(?,?,?,?, 'pending', NULL, ?)", (enrol_id, start_ms, end_ms, now, generation(db)))
            db.execute("COMMIT")
        except BaseException:
            if db.in_transaction:
                db.execute("ROLLBACK")
            raise
    finally:
        db.close()


def erase(data, withdraw=True):
    """POST /delete, withdrawal of consent, deletion of the account's voice. Profile, requests, labels and the old WAV files go
    together; generation rises so that no computation in progress writes afterwards. Raises on failure: nothing is half erased
    in voice.db (one transaction), and the caller answers 503 so that the app tries again."""
    data = Path(data)
    db = connect(data)
    try:
        joined = attach_journal(db, data)
        db.execute("BEGIN IMMEDIATE")
        try:
            bump(db)
            db.execute("DELETE FROM profiles")
            db.execute("DELETE FROM enrolments")
            db.execute("DELETE FROM state WHERE key<>'generation'")
            if withdraw:
                db.execute("INSERT INTO consent VALUES(?,?,0,?)", (SCOPE, TEXT_VERSION, iso()))
            if joined and has_labels_table(db):
                db.execute("DELETE FROM j.utterance_voice")
            db.execute("COMMIT")
        except BaseException:
            if db.in_transaction:
                db.execute("ROLLBACK")
            raise
        if joined:
            db.execute("DETACH DATABASE j")
        db.execute("VACUUM")
    finally:
        db.close()
    for n in (1, 2, 3):
        (data / "voice" / f"phrase{n}.wav").unlink(missing_ok=True)
    checkpoint(data)


def checkpoint(data):
    """Rows deleted from a WAL database stay in the -wal file until it is folded back: do it now (best effort, a busy
    journal is folded by its next checkpoint)."""
    path = Path(data) / "bracelet.db"
    if not path.is_file():
        return None
    try:
        j = sqlite3.connect(path, timeout=10, isolation_level=None)
        try:
            return j.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
        finally:
            j.close()
    except sqlite3.Error:
        return None


# ---------- what Ask, summaries and tasks read ----------

def _journal_path():
    return Path(os.environ.get("DATA", "/var/lib/bracelet")) / "bracelet.db"


def speaker_labels(db, pairs):
    """{(utterance_id, start_ms): 'moi'|'autre'|'incertain'} for the sentences that have a label. `db`: a connection to the
    account's bracelet.db (read only is enough). Empty when the user has no print, or the table does not exist."""
    out = {}
    pairs = [(u, s) for u, s in pairs if type(u) is int and type(s) is int]
    try:
        for i in range(0, len(pairs), 400):
            part = pairs[i:i + 400]
            marks = ",".join("(?,?)" for _ in part)
            flat = [x for p in part for x in p]
            for u, s, label in db.execute(f"SELECT utterance_id,start_ms,label FROM utterance_voice WHERE (utterance_id,start_ms) IN (VALUES {marks})", flat):
                if label in LABELS:
                    out[(u, s)] = label
    except sqlite3.Error:
        return {}
    return out


def speaker_label(utterance_id, start_ms, db=None):
    """'moi' | 'autre' | 'incertain' | None. None: no print for this account (or no label for this sentence yet): the caller
    behaves exactly as before. `db` (optional): an open connection to the account's bracelet.db; else it is opened read only
    from $DATA, the folder of the account whose service is calling. Never raises."""
    if type(utterance_id) is not int or type(start_ms) is not int:
        return None
    own = db is None
    try:
        if own:
            path = _journal_path()
            if not path.is_file():
                return None
            db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        return speaker_labels(db, [(utterance_id, start_ms)]).get((utterance_id, start_ms))
    except sqlite3.Error:
        return None
    finally:
        if own and db is not None:
            db.close()
