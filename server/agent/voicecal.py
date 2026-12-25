#!/usr/bin/env python3
"""voicecal.py: what makes one minute of enrolment safe to build on. No user action, no network, no other user's data.

- cohort: voice vectors of PUBLIC speech corpora (impostors). Built once: `voicecal.py build OUT.npz DIR [DIR...]`,
  one folder per speaker under each DIR.
- calibrate(): raises the account's "moi" (me) threshold until the cohort is almost never taken for the wearer.
- admit() / adapted(): learning from long, very confident sentences only, the enrolment staying the anchor.
- asks: an occasional one-tap "was it you?" on a doubtful sentence.
- gate(): may a voice command delete? (stdlib only, read by voicecmd.py)

What the gate can say: how often PUBLIC speakers, degraded to sound like the bracelet, pass for the wearer. It cannot say
anything measured about the people actually around the wearer (family, similar voices, a recording, a TV).
"""
import json, math, sqlite3, sys, time
from pathlib import Path

MIN_LONG_S, SURE, ANCHOR_SURE = 4.0, 0.10, 0.05     # admission of a sentence into the adaptation
NEED_SAMPLES, MAX_SAMPLES, PER_DAY, MIN_ANCHOR_COS = 20, 200, 20, 0.90
TARGET_FA, MARGIN, MAX_RAISE = 0.005, 0.02, 0.15
MIN_TRIALS, MIN_SPEAKERS, NO_DAYS = 1000, 60, 30
ASK_EVERY_S, ASK_TTL_S = 86400, 72 * 3600
SCHEMA = """
CREATE TABLE IF NOT EXISTS cal(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS asks(id INTEGER PRIMARY KEY, utterance_id INTEGER NOT NULL, start_ms INTEGER NOT NULL,
  score REAL NOT NULL, at REAL NOT NULL, answer INTEGER, answered_at REAL, applied INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS consent(granted INTEGER NOT NULL, text_version TEXT NOT NULL, at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS enrol(id TEXT PRIMARY KEY, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
  requested REAL NOT NULL, status TEXT NOT NULL, reason TEXT);
"""
TEXT_VERSION = "2026-12-06"                  # the app's VoiceReading.textVersion
TABLES = ("cal", "asks")


def ensure(db):
    for statement in SCHEMA.split(";"):
        if statement.strip():
            db.execute(statement)


def get(db, key, default=None):
    row = db.execute("SELECT value FROM cal WHERE key=?", (key,)).fetchone()
    return json.loads(row[0]) if row else default


def put(db, key, value):
    db.execute("INSERT OR REPLACE INTO cal VALUES(?,?)", (key, json.dumps(value)))


# ---------- the cohort ----------
def cohort_file(model):
    return Path(__file__).resolve().parent.parent / "models/voice" / f"cohort-{model}.npz"


def load_cohort(model, path=None):
    """(vectors[n, variants, dim], speaker of each row) or None."""
    import numpy as np
    path = Path(path or cohort_file(model))
    if not path.is_file():
        return None
    data = np.load(path)
    return data["vectors"], data["speakers"]


def scores_of(cohort, vector):
    """Worst case over the clean and the bracelet-like version of each public sentence."""
    return (cohort[0] @ vector).max(axis=1)


def calibrate(db, vector, base, model, cohort, now=None):
    """Threshold for this print: never under `base`, raised (at most MAX_RAISE) until TARGET_FA on the cohort."""
    import numpy as np
    scores, speakers = scores_of(cohort, vector), cohort[1]
    wanted = float(np.quantile(scores, 1 - TARGET_FA)) + MARGIN
    thr = round(min(max(base, wanted), base + MAX_RAISE), 4)
    passed = scores >= thr
    put(db, "cohort", {"model": model, "thr": thr, "trials": int(len(scores)), "speakers": int(len(set(speakers.tolist()))),
                       "fa_trials": int(passed.sum()), "fa_speakers": int(len(set(speakers[passed].tolist()))),
                       "at": now or time.time()})
    return thr


# ---------- adaptation ----------
def admit(score, anchor_score, seconds, doubtful, thr):
    return bool(seconds >= MIN_LONG_S and not doubtful and score >= thr + SURE and anchor_score >= thr + ANCHOR_SURE)


def adapted(anchor, samples, thr, cohort=None):
    """Half enrolment, half recent confident sentences; never further than MIN_ANCHOR_COS from the enrolment, and the
    enrolment alone if the mix lets more public speakers through."""
    import numpy as np
    def unit(v):
        return np.asarray(v, np.float32) / (np.linalg.norm(v) or 1.0)
    if len(samples) < NEED_SAMPLES:
        return anchor
    mean = unit(np.mean(samples, 0))
    for share in (0.5, 0.4, 0.3, 0.2, 0.1):
        v = unit((1 - share) * anchor + share * mean)
        if float(v @ anchor) >= MIN_ANCHOR_COS and (
                cohort is None or (scores_of(cohort, v) >= thr).sum() <= (scores_of(cohort, anchor) >= thr).sum()):
            return v
    return anchor


# ---------- "was it you?" ----------
def offer(db, candidates, thr, band, now=None):
    """candidates: (utterance_id, start_ms, score, seconds) of recent sentences. At most one question a day."""
    now = now or time.time()
    last = db.execute("SELECT MAX(at) FROM asks").fetchone()[0]
    if last and now - last < ASK_EVERY_S:
        return False
    asked = {r[0] for r in db.execute("SELECT start_ms FROM asks")}
    near = [c for c in candidates if c[3] >= MIN_LONG_S and thr - band <= c[2] <= thr + 0.05 and c[1] not in asked]
    if not near:
        return False
    uid, start, score, _ = min(near, key=lambda c: abs(c[2] - thr))
    db.execute("INSERT INTO asks(utterance_id,start_ms,score,at) VALUES(?,?,?,?)", (uid, start, score, now))
    return True


def _voice_db(data, mode="ro"):
    return sqlite3.connect(f"file:{Path(data) / 'voice.db'}?mode={mode}", uri=True, timeout=30)


def pending(data, now=None):
    """The question waiting, with its sentence read from the account's journal (never stored twice), or None."""
    now = now or time.time()
    try:
        db = _voice_db(data)
        try:
            row = db.execute("SELECT id,utterance_id,start_ms FROM asks WHERE answered_at IS NULL AND at>? ORDER BY at DESC",
                             (now - ASK_TTL_S,)).fetchone()
        finally:
            db.close()
        if not row:
            return None
        j = sqlite3.connect(f"file:{Path(data) / 'bracelet.db'}?mode=ro", uri=True, timeout=10)
        try:
            u = j.execute("SELECT end_ms,text FROM utterances WHERE id=? AND start_ms=?", row[1:]).fetchone()
        finally:
            j.close()
    except sqlite3.Error:
        return None
    return {"id": row[0], "start_ms": row[2], "end_ms": u[0], "text": u[1]} if u else None


def answer(data, ask_id, me, now=None):
    """me: True, False, or None ("I don't know"). False when unknown or already answered. The voice service applies it."""
    try:
        db = _voice_db(data, "rw")
        try:
            with db:
                return db.execute("UPDATE asks SET answer=?, answered_at=? WHERE id=? AND answered_at IS NULL",
                                  (None if me is None else int(me), now or time.time(), ask_id)).rowcount == 1
        finally:
            db.close()
    except sqlite3.Error:
        return False


# ---------- the automatic gate (stdlib only) ----------
def upper95(k, n):
    """95 % upper bound of a proportion seen k times in n (Clopper-Pearson, one side)."""
    if n <= 0 or k >= n:
        return 1.0
    lo, hi = k / n, 1.0
    for _ in range(50):
        p = (lo + hi) / 2
        cdf = sum(math.comb(n, i) * p ** i * (1 - p) ** (n - i) for i in range(k + 1))
        lo, hi = (p, hi) if cdf > 0.05 else (lo, p)
    return hi


def gate(data, now=None):
    """{"ok": bool, "why": [...], numbers}. Anything missing or unreadable means no."""
    now = now or time.time()
    out = {"ok": False, "why": []}
    try:
        db = _voice_db(data)
        try:
            profile = db.execute("SELECT thr_me,confirmed_at,model FROM profiles").fetchone()
            stats = get(db, "cohort")
            said_no = db.execute("SELECT COUNT(*) FROM asks WHERE answer=0 AND answered_at>? AND score>=?",
                                 (now - NO_DAYS * 86400, profile[0] if profile else 0)).fetchone()[0]
            answers = dict(db.execute("SELECT answer,COUNT(*) FROM asks WHERE answer IS NOT NULL GROUP BY answer"))
        finally:
            db.close()
    except sqlite3.Error:
        out["why"] = ["no calibration yet"]
        return out
    if not profile or not profile[1]:
        out["why"].append("no confirmed voice print")
    if not stats or not profile or stats["model"] != profile[2] or abs(stats["thr"] - profile[0]) > 1e-6:
        out["why"].append("public cohort not measured for this print")
    else:
        out.update(threshold=profile[0], trials=stats["trials"], speakers=stats["speakers"],
                   public_false_accept=stats["fa_trials"] / max(stats["trials"], 1), public_speakers_passing=stats["fa_speakers"],
                   speakers_passing_upper95=round(upper95(stats["fa_speakers"], stats["speakers"]), 3))
        if stats["trials"] < MIN_TRIALS or stats["speakers"] < MIN_SPEAKERS:
            out["why"].append("public cohort too small")
        if out["public_false_accept"] > TARGET_FA:
            out["why"].append("too many public voices pass for yours")
    if said_no:
        out["why"].append("you said 'not me' to a sentence taken for yours")
    out.update(answered_me=answers.get(1, 0), answered_not_me=answers.get(0, 0), ok=not out["why"])
    return out


# ---------- what the app's voice routes do (stdlib only; contract: VoiceServerState in the app) ----------
def _write(data):
    path = Path(data) / "voice.db"
    new = not path.exists()
    db = sqlite3.connect(path, timeout=30)
    if new:
        path.chmod(0o600)
    db.execute("PRAGMA secure_delete=ON")
    ensure(db)
    return db


def _has(db, table):
    return bool(db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone())


def voice_state(data):
    """{state: none|waiting|ready|failed, reason?, text_version, enrolled_at?, sentences_labelled?}"""
    out = {"state": "none", "text_version": TEXT_VERSION}
    if not (Path(data) / "voice.db").exists():
        return out
    db = _voice_db(data)
    try:
        profile = db.execute("SELECT created_at,confirmed_at FROM profiles").fetchone() if _has(db, "profiles") else None
        last = db.execute("SELECT status,reason FROM enrol ORDER BY requested DESC, rowid DESC LIMIT 1").fetchone() \
            if _has(db, "enrol") else None
        if profile and profile[1]:
            out.update(state="ready", enrolled_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(profile[0])),
                       sentences_labelled=db.execute("SELECT COUNT(*) FROM labels").fetchone()[0])
        if last and last[0] == "pending":
            out["state"] = "waiting"
        elif last and last[0] == "failed" and out["state"] != "ready":
            out.update(state="failed", reason=last[1])
    finally:
        db.close()
    return out


def consented(db):
    row = db.execute("SELECT granted FROM consent ORDER BY rowid DESC LIMIT 1").fetchone()
    return bool(row and row[0])


def set_consent(data, granted, now=None):
    if not granted:
        return erase(data, now)
    db = _write(data)
    with db:
        db.execute("INSERT INTO consent VALUES(1,?,?)", (TEXT_VERSION, now or time.time()))
    db.close()


def request_enrol(data, ident, start_ms, end_ms, now=None):
    """"ok", "consent" (409) or "bad" (400). Idempotent on the id."""
    now = now or time.time()
    if (not isinstance(ident, str) or not 0 < len(ident) <= 64 or type(start_ms) is not int or type(end_ms) is not int
            or not 25_000 <= end_ms - start_ms <= 90_000 or not (now - 86400) * 1000 <= start_ms
            or end_ms > (now + 120) * 1000):
        return "bad"
    db = _write(data)
    try:
        with db:
            if not consented(db):
                return "consent"
            if not db.execute("SELECT 1 FROM enrol WHERE id=?", (ident,)).fetchone():
                db.execute("UPDATE enrol SET status='superseded' WHERE status='pending'")
                db.execute("INSERT INTO enrol VALUES(?,?,?,?,'pending',NULL)", (ident, start_ms, end_ms, now))
        return "ok"
    finally:
        db.close()


def erase(data, now=None):
    """Withdrawal or "delete my voice print": print, vectors, labels, questions and requests, in one transaction. Automatic
    discovery stays off afterwards; the consent trace (a yes or no and a date) is all that remains."""
    if not (Path(data) / "voice.db").exists():
        return
    db = _write(data)
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            for table in ("profiles", "labels", "samples", "sources", "state", "enrol", *TABLES):
                if _has(db, table):
                    db.execute(f"DELETE FROM {table}")
            if _has(db, "state"):
                db.execute("INSERT INTO state SELECT DISTINCT '1','opt_out',1")
            db.execute("INSERT INTO consent VALUES(0,?,?)", (TEXT_VERSION, now or time.time()))
    finally:
        db.close()


# ---------- building the cohort (once, on public audio) ----------
def build(out, folders, per_speaker=10):
    import os, random, subprocess, tempfile
    import numpy as np
    import voice

    def decode(args, data=None):
        raw = subprocess.run(["ffmpeg", "-v", "error", *args, "-ar", "16000", "-ac", "1", "-f", "s16le", "-"],
                             input=data, check=True, capture_output=True, timeout=120).stdout
        return np.frombuffer(raw, np.int16).astype(np.float32) / 32768

    def bracelet_like(x, rng):
        noise = rng.standard_normal(len(x)).astype(np.float32)
        noisy = x + noise * float(np.sqrt(np.mean(x ** 2))) * 10 ** (-rng.uniform(10, 20) / 20)
        pcm = (np.clip(noisy, -1, 1) * 32767).astype(np.int16).tobytes()
        with tempfile.TemporaryDirectory() as tmp:
            ogg = os.path.join(tmp, "a.ogg")
            subprocess.run(["ffmpeg", "-v", "error", "-f", "s16le", "-ar", "16000", "-ac", "1", "-i", "-",
                            "-c:a", "libopus", "-b:a", "24k", ogg], input=pcm, check=True, timeout=120)
            return decode(["-i", ogg])

    rng, vectors, speakers, n = np.random.default_rng(0), [], [], 0
    random.seed(0)
    for folder in folders:
        for speaker in sorted(p for p in Path(folder).iterdir() if p.is_dir()):
            files = sorted(f for f in speaker.rglob("*") if f.suffix in (".flac", ".wav", ".opus", ".ogg"))
            random.shuffle(files)
            kept = 0
            for f in files:
                x = decode(["-i", str(f)])[:7 * 16000]
                if len(x) < 2 * 16000:
                    continue
                vectors.append([voice.embed(x), voice.embed(bracelet_like(x, rng))])
                speakers.append(n)
                kept += 1
                if kept == per_speaker:
                    break
            n += 1
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(out, vectors=np.asarray(vectors, np.float32), speakers=np.asarray(speakers, np.int32))
    print(f"{len(speakers)} sentences of {n} public speakers")


if __name__ == "__main__":
    if len(sys.argv) >= 4 and sys.argv[1] == "build":
        build(sys.argv[2], sys.argv[3:])
    elif sys.argv[1:] == ["model"]:
        import voice
        print(voice.model_id())
    else:
        sys.exit(__doc__)
