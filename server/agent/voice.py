#!/usr/bin/env python3
"""Step C: "me / not me" for every transcribed sentence, on this server. OBSERVATION MODE: labels are
written to voice.db and shown nowhere. No network, no API.

- One voice print per user. Only the user's own voice is ever stored: the print, and the vectors of the
  sentences recognised with a high confidence (to adapt it). Other voices are compared, then dropped.
- A print comes from a reading (voice.py enroll FROM_MS TO_MS). For tests only (VOICE_AUTO=1), after MIN_DAYS days the voice that
  comes back on the most days becomes a candidate. Until the user says it is theirs (clips, then confirm or
  reject), nothing is labelled and no other vector is kept.
- reject and forget stop automatic detection until `voice.py enable` or a reading.
- The first print is the anchor: adaptation never moves further from it than half of the way.
- Never makes transcription wait: it only reads bracelet.db.
  voice.py [loop|once|status|enroll FROM TO|clips DIR|confirm|reject|forget|enable]
"""
import datetime as dt, hashlib, os, sqlite3, subprocess, sys, time, wave
from pathlib import Path
from zoneinfo import ZoneInfo
import numpy as np
import voicecal

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
MODEL_FILE = Path(os.environ.get("VOICE_MODEL", str(Path(__file__).resolve().parent.parent / "models/voice/model.onnx")))
USER = os.environ.get("VOICE_USER", "1")      # one space today; one database per user once accounts are separated
THR_ME = float(os.environ.get("VOICE_THR_ME", "0.5"))
UNCERTAIN_BAND = float(os.environ.get("VOICE_BAND", "0.15"))
PARIS = ZoneInfo("Europe/Paris")
RATE = 16000
MIN_S, MAX_S = 1.5, 20.0        # shorter sentences stay uncertain
MIN_DAYS, MIN_PER_DAY = 3, 3
MODE_T, DISCOVERY_MAX, SEEDS = 0.45, 1500, 300
BATCH = 200
ENROLL_MIN_S, ENROLL_SHARE = 18.0, 0.8       # a reading: enough speech, and almost all of it in one voice
AUTO = os.environ.get("VOICE_AUTO") == "1"    # automatic detection: a test on the developer's account only
CLIPS = 3
ENROLL_PIECE_MS = 8000          # a reading without pauses is still compared piece by piece
DISCOVER_EVERY_S = 86400

SCHEMA = """
CREATE TABLE IF NOT EXISTS profiles(user TEXT PRIMARY KEY, model TEXT NOT NULL, anchor BLOB NOT NULL, vector BLOB NOT NULL,
  thr_me REAL NOT NULL, source TEXT NOT NULL, confirmed_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS labels(user TEXT NOT NULL, utterance_id INTEGER NOT NULL, start_ms INTEGER NOT NULL,
  label TEXT NOT NULL, score REAL, model TEXT NOT NULL, at REAL NOT NULL, PRIMARY KEY(user, utterance_id, start_ms));
CREATE TABLE IF NOT EXISTS samples(user TEXT NOT NULL, start_ms INTEGER NOT NULL, vector BLOB NOT NULL, PRIMARY KEY(user, start_ms));
CREATE TABLE IF NOT EXISTS sources(user TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, PRIMARY KEY(user, start_ms));
CREATE TABLE IF NOT EXISTS state(user TEXT NOT NULL, key TEXT NOT NULL, value REAL NOT NULL, PRIMARY KEY(user, key));
"""


def database():
    db = sqlite3.connect(DATA / "voice.db", timeout=30)
    # no WAL: a deleted vector must not stay in a side file
    db.executescript("PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON;" + SCHEMA + voicecal.SCHEMA)
    return db


def journal():
    return sqlite3.connect(f"file:{DATA / 'bracelet.db'}?mode=ro", uri=True, timeout=30)


def unit(v):
    v = np.asarray(v, np.float32)
    return v / (np.linalg.norm(v) or 1.0)


def blob(v):
    return np.asarray(v, np.float32).tobytes()


def vec(b):
    return np.frombuffer(b, np.float32)


_extractor = None


def embed(samples):
    global _extractor
    import sherpa_onnx
    if _extractor is None:
        _extractor = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(MODEL_FILE), num_threads=2))
    stream = _extractor.create_stream()
    stream.accept_waveform(RATE, samples)
    stream.input_finished()
    return unit(_extractor.compute(stream))


def model_id():
    try:
        return MODEL_FILE.stem + "-" + hashlib.sha256(MODEL_FILE.read_bytes()).hexdigest()[:12]
    except FileNotFoundError:
        return MODEL_FILE.stem


def flag(db, key):
    row = db.execute("SELECT value FROM state WHERE user=? AND key=?", (USER, key)).fetchone()
    return row[0] if row else 0


def set_flag(db, key, value):
    db.execute("INSERT OR REPLACE INTO state VALUES(?,?,?)", (USER, key, value))


def decode(path):
    ogg = (DATA / "segments" / path).with_suffix(".ogg")
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(ogg), "-ar", str(RATE), "-ac", "1", "-f", "s16le", "-"],
                         check=True, capture_output=True, timeout=300).stdout
    return np.frombuffer(raw, np.int16).astype(np.float32) / 32768


def audio_of(j, start_ms, end_ms, cache):
    """The speech captured between two instants, from the regions the detector found."""
    parts = []
    for path, a, b, rs, re_ in j.execute(
            "SELECT path,a,b,start_ms,end_ms FROM speech WHERE start_ms<? AND end_ms>? ORDER BY start_ms", (end_ms, start_ms)):
        if path not in cache:
            if len(cache) > 8:
                cache.clear()
            if (DATA / "segments" / path).with_suffix(".ogg").exists():
                cache[path] = decode(path)          # any other failure is retried, never turned into a label
            else:                                   # deleted meanwhile
                cache[path] = np.zeros(0, np.float32)
        t0, t1 = a + max(start_ms - rs, 0) / 1000, min(b, a + (end_ms - rs) / 1000)
        if t1 > t0:
            parts.append(cache[path][int(t0 * RATE):int(t1 * RATE)])
    x = np.concatenate(parts) if parts else np.zeros(0, np.float32)
    return x[:int(MAX_S * RATE)]


def label_of(score, thr):
    if score is None:
        return "incertain"
    return "moi" if score >= thr else "autre" if score < thr - UNCERTAIN_BAND else "incertain"


def dominant_voice(vectors, days):
    """The voice that comes back on the most days (then the most often): its centre, or None."""
    vectors = np.asarray(vectors, np.float32)
    days = np.asarray(days)
    names = sorted(set(days))
    if len(names) < MIN_DAYS:
        return None
    rng = np.random.default_rng(0)
    seeds = rng.choice(len(vectors), min(SEEDS, len(vectors)), replace=False)
    near = vectors @ vectors[seeds].T > MODE_T
    covered = sum((near[days == d].sum(0) >= MIN_PER_DAY).astype(int) for d in names)
    centre = vectors[seeds[int(np.argmax(covered * 100_000 + near.sum(0)))]]
    for _ in range(15):
        members = vectors @ centre > MODE_T
        if not members.any():
            return None
        centre = unit(vectors[members].mean(0))
    members = vectors @ centre > MODE_T
    if sum((days[members] == d).sum() >= MIN_PER_DAY for d in names) < MIN_DAYS:
        return None
    return centre


def create(db, centre, source, confirmed, sources, now):
    """Inside a transaction: replace everything known about this user's voice."""
    for table in ("profiles", "labels", "samples", "sources"):
        db.execute(f"DELETE FROM {table} WHERE user=?", (USER,))
    for table in voicecal.TABLES:
        db.execute(f"DELETE FROM {table}")
    db.execute("INSERT INTO profiles VALUES(?,?,?,?,?,?,?,?,?)",
               (USER, model_id(), blob(centre), blob(centre), THR_ME, source, now if confirmed else None, now, now))
    db.executemany("INSERT OR IGNORE INTO sources VALUES(?,?,?)", [(USER, a, b) for a, b in sources])


def discover(db, j, now=None):
    """A candidate print from the sentences still in the journal. Tried once a day at most."""
    now = now or time.time()
    if not AUTO or flag(db, "opt_out") or now - flag(db, "tried") < DISCOVER_EVERY_S:
        return False
    rows = j.execute("SELECT start_ms,end_ms FROM utterances WHERE uncertain=0 AND end_ms-start_ms>=3000 "
                     "ORDER BY start_ms DESC LIMIT 20000").fetchall()
    days = [dt.datetime.fromtimestamp(s / 1000, PARIS).strftime("%Y-%m-%d") for s, _ in rows]
    if len(set(days)) < MIN_DAYS:
        return False
    with db:
        set_flag(db, "tried", now)
    pick = np.random.default_rng(1).choice(len(rows), min(DISCOVERY_MAX, len(rows)), replace=False)
    cache, vectors, used, spans = {}, [], [], []
    for i in sorted(pick):
        x = audio_of(j, *rows[i], cache)
        if len(x) >= MIN_S * RATE:
            v = embed(x)
            if np.isfinite(v).all():
                vectors.append(v)
                used.append(days[i])
                spans.append(rows[i])
    centre = dominant_voice(vectors, used) if vectors else None
    if centre is None:
        return False
    # the examples to listen to: the closest sentence of each of several days
    order = np.argsort(np.asarray(vectors) @ centre)[::-1]
    chosen, seen = [], set()
    for i in order:
        if used[i] not in seen and len(chosen) < CLIPS:
            seen.add(used[i])
            chosen.append(spans[i])
    with db:
        db.execute("BEGIN IMMEDIATE")
        if flag(db, "opt_out") or profile(db):
            return False
        create(db, centre, "auto", False, chosen, now)
    return True


def enroll(db, j, from_ms, to_ms, now=None):
    """The reading: the user asked for it and read it, so the print is confirmed."""
    cache, vectors, spans, seconds = {}, [], [], 0.0
    regions = j.execute("SELECT start_ms,end_ms FROM speech WHERE start_ms<? AND end_ms>? ORDER BY start_ms", (to_ms, from_ms)).fetchall()
    pieces = [(t, min(t + ENROLL_PIECE_MS, end)) for start, stop in regions
              for end in [min(stop, to_ms)] for t in range(max(start, from_ms), end, ENROLL_PIECE_MS)]
    for a, b in pieces:
        x = audio_of(j, a, b, cache)
        if len(x) >= MIN_S * RATE:
            vectors.append(embed(x))
            spans.append((a, b))
            seconds += len(x) / RATE
    if seconds < ENROLL_MIN_S:
        raise ValueError(f"not enough speech: {seconds:.0f} s, {ENROLL_MIN_S:.0f} needed")
    vectors = np.asarray(vectors)
    main_voice = np.argmax((vectors @ vectors.T > MODE_T).sum(0))
    members = vectors @ vectors[main_voice] > MODE_T
    share = float(members.mean())
    if share < ENROLL_SHARE:
        raise ValueError(f"more than one voice, or too much noise (main voice in {share:.0%} of the speech)")
    centre = unit(vectors[members].mean(0))
    spans = [x for x, keep in zip(spans, members) if keep]
    with db:
        db.execute("BEGIN IMMEDIATE")
        create(db, centre, "read", True, spans, now or time.time())
        db.execute("DELETE FROM state WHERE user=? AND key='opt_out'", (USER,))
    return seconds, share


def export_clips(db, j, folder):
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    cache, out = {}, []
    for n, (a, b) in enumerate(db.execute("SELECT start_ms,end_ms FROM sources WHERE user=? ORDER BY start_ms LIMIT ?", (USER, CLIPS)), 1):
        target = folder / f"clip{n}.wav"
        with wave.open(str(target), "wb") as w:
            w.setnchannels(1), w.setsampwidth(2), w.setframerate(RATE)
            w.writeframes((audio_of(j, a, b, cache) * 32767).astype(np.int16).tobytes())
        out.append(str(target))
    return out


def profile(db):
    return db.execute("SELECT anchor,vector,thr_me,confirmed_at,updated_at,model,source FROM profiles WHERE user=?", (USER,)).fetchone()


_cohort = {}


def cohort():
    model = model_id()
    if _cohort.get(model) is None:
        _cohort[model] = voicecal.load_cohort(model)
    return _cohort[model]


def recompute(db, p):
    """The enrolment (anchor) plus the recent confident sentences, within the limits of voicecal.adapted."""
    anchor = vec(p[0])
    found = [] if flag(db, "adapt_off") else [vec(b) for (b,) in db.execute(
        "SELECT vector FROM samples WHERE user=? ORDER BY start_ms DESC LIMIT ?", (USER, voicecal.MAX_SAMPLES))]
    vector = voicecal.adapted(anchor, found, p[2], cohort())
    db.execute("UPDATE profiles SET vector=? WHERE user=?", (blob(vector), USER))


def label_new(db, j, limit=BATCH):
    """Newest sentences first, only once the user has confirmed the print. Returns how many were labelled."""
    p = profile(db)
    if p is None or p[3] is None:
        return 0
    if p[5] != model_id():
        raise RuntimeError("the model changed: the voice print must be made again")
    anchor, vector, thr = vec(p[0]), vec(p[1]), p[2]
    done = set(db.execute("SELECT utterance_id,start_ms FROM labels WHERE user=?", (USER,)))
    day = time.strftime("%Y-%m-%d")
    used = db.execute("SELECT COUNT(*) FROM samples WHERE user=? AND start_ms>=?",
                      (USER, int((time.time() - 86400) * 1000))).fetchone()[0]
    todo = [r for r in j.execute("SELECT id,start_ms,end_ms,uncertain FROM utterances ORDER BY start_ms DESC")
            if (r[0], r[1]) not in done][:limit]
    cache = {}
    for uid, start, end, doubtful in todo:
        x = audio_of(j, start, end, cache)
        score, v = None, None
        if len(x) >= MIN_S * RATE:
            try:
                v = embed(x)
                score = float(v @ vector)
            except (ValueError, RuntimeError) as e:      # one bad sentence must not block the others
                print(f"voix: phrase {uid} illisible: {type(e).__name__}", flush=True)
            if score is not None and not np.isfinite(score):
                score, v = None, None
        with db:
            db.execute("BEGIN IMMEDIATE")
            if profile(db) is None:                      # forgotten meanwhile
                return 0
            db.execute("INSERT OR REPLACE INTO labels VALUES(?,?,?,?,?,?,?)",
                       (USER, uid, start, label_of(score, thr), score, p[5], time.time()))
            if (v is not None and used < voicecal.PER_DAY and not flag(db, "adapt_off")
                    and voicecal.admit(score, float(v @ anchor), (end - start) / 1000, doubtful, thr)):
                db.execute("INSERT OR REPLACE INTO samples VALUES(?,?,?)", (USER, start, blob(v)))
                used += 1
    return len(todo)


def purge(db, j):
    """What was deleted from the journal leaves no label and no vector. A print made mostly of deleted speech goes too."""
    alive = set(j.execute("SELECT id,start_ms FROM utterances"))
    starts = {s for _, s in alive}
    gone = [r for r in db.execute("SELECT utterance_id,start_ms FROM labels WHERE user=?", (USER,)) if r not in alive]
    old = [s for (s,) in db.execute("SELECT start_ms FROM samples WHERE user=?", (USER,)) if s not in starts]
    p = profile(db)
    lost = 0
    if p is not None and p[6] == "auto":
        spans = db.execute("SELECT start_ms,end_ms FROM sources WHERE user=?", (USER,)).fetchall()
        lost = sum(not any(a <= s < b for s in starts) for a, b in spans)
        lost = lost if 2 * lost > len(spans) else 0
    with db:
        db.executemany("DELETE FROM labels WHERE user=? AND utterance_id=? AND start_ms=?", [(USER, *r) for r in gone])
        db.executemany("DELETE FROM samples WHERE user=? AND start_ms=?", [(USER, s) for s in old])
        db.executemany("DELETE FROM asks WHERE utterance_id=? AND start_ms=? AND answered_at IS NULL", gone)
        if lost:
            for table in voicecal.TABLES:
                db.execute(f"DELETE FROM {table}")
            for table in ("profiles", "labels", "samples", "sources"):
                db.execute(f"DELETE FROM {table} WHERE user=?", (USER,))
        elif old and p is not None:
            recompute(db, p)
    return len(gone), len(old)


def adapt(db, now=None):
    """Once a day, and only for a print the user confirmed."""
    now = now or time.time()
    p = profile(db)
    if p is None or p[3] is None or now - p[4] < 86400:
        return False
    with db:
        db.execute("DELETE FROM samples WHERE user=? AND start_ms NOT IN "
                   "(SELECT start_ms FROM samples WHERE user=? ORDER BY start_ms DESC LIMIT ?)", (USER, USER, voicecal.MAX_SAMPLES))
        recompute(db, p)
        db.execute("UPDATE profiles SET updated_at=? WHERE user=?", (now, USER))
    return True


def calibrate(db, now=None):
    """Threshold from the public cohort, again when the print changed; the kept scores are relabelled, no audio needed."""
    p = profile(db)
    public = cohort()
    if p is None or p[3] is None or public is None:
        return False
    mark = hashlib.sha256(p[1]).hexdigest()[:16]
    base = voicecal.get(db, "base", p[2])
    if voicecal.get(db, "mark") == [mark, base]:
        return False
    with db:
        db.execute("BEGIN IMMEDIATE")
        thr = voicecal.calibrate(db, vec(p[1]), base, p[5], public, now)
        voicecal.put(db, "base", base)
        voicecal.put(db, "mark", [mark, base])
        db.execute("UPDATE profiles SET thr_me=? WHERE user=?", (thr, USER))
        db.execute("UPDATE labels SET label=CASE WHEN score IS NULL THEN 'incertain' WHEN score>=? THEN 'moi' WHEN score<? "
                   "THEN 'autre' ELSE 'incertain' END WHERE user=?", (thr, thr - UNCERTAIN_BAND, USER))
    return True


def apply_answers(db, j):
    """"It was me": learnt if the enrolment agrees. "Not me": relabelled, forgotten, and the threshold goes above it."""
    p = profile(db)
    if p is None:
        return
    for ask, uid, start, score, me in db.execute(
            "SELECT id,utterance_id,start_ms,score,answer FROM asks WHERE applied=0 AND answered_at IS NOT NULL").fetchall():
        v = None
        if me == 1:
            row = j.execute("SELECT end_ms FROM utterances WHERE id=? AND start_ms=?", (uid, start)).fetchone()
            x = audio_of(j, start, row[0], {}) if row else ()
            if len(x) >= voicecal.MIN_LONG_S * RATE:
                v = embed(x)
        with db:
            db.execute("BEGIN IMMEDIATE")
            if me is not None:
                db.execute("UPDATE labels SET label=? WHERE user=? AND utterance_id=? AND start_ms=?",
                           ("moi" if me else "autre", USER, uid, start))
            if v is not None and float(v @ vec(p[0])) >= p[2] - 0.05 and not flag(db, "adapt_off"):
                db.execute("INSERT OR REPLACE INTO samples VALUES(?,?,?)", (USER, start, blob(v)))
            if me == 0:
                db.execute("DELETE FROM samples WHERE user=? AND start_ms=?", (USER, start))
                base = voicecal.get(db, "base", p[2])
                if score >= p[2]:
                    voicecal.put(db, "base", round(min(score + voicecal.MARGIN, base + voicecal.MAX_RAISE), 4))
            db.execute("UPDATE asks SET applied=1 WHERE id=?", (ask,))
        if me == 0:
            with db:
                recompute(db, p)


def ask_maybe(db, j):
    p = profile(db)
    if p is None or p[3] is None:
        return
    recent = db.execute("SELECT utterance_id,start_ms,score FROM labels WHERE user=? AND score IS NOT NULL AND start_ms>?",
                        (USER, int((time.time() - 48 * 3600) * 1000))).fetchall()
    ends = dict(((u, s), e) for u, s, e in j.execute("SELECT id,start_ms,end_ms FROM utterances WHERE start_ms>?",
                                                     (int((time.time() - 48 * 3600) * 1000),)))
    with db:
        voicecal.offer(db, [(u, s, c, (ends[(u, s)] - s) / 1000) for u, s, c in recent if (u, s) in ends], p[2], UNCERTAIN_BAND)


def process_enrolment(db, j, now=None):
    """The reading asked for by the app: once its audio has been through speech detection, make the print from it."""
    now = now or time.time()
    row = db.execute("SELECT id,start_ms,end_ms,requested FROM enrol WHERE status='pending'").fetchone()
    if row is None or not voicecal.consented(db):
        return
    ident, start, end, requested = row
    later = j.execute("SELECT 1 FROM segments WHERE status='vad_done' AND start_ms>=? LIMIT 1", (end,)).fetchone()
    heard = j.execute("SELECT 1 FROM speech WHERE start_ms<? AND end_ms>? LIMIT 1", (end, start)).fetchone()
    waiting = j.execute("SELECT 1 FROM segments WHERE status NOT IN ('vad_done','error') AND start_ms<? AND "
                        "start_ms+audio_s*1000>?", (end, start)).fetchone()
    if waiting or not (later or now - requested >= 300):
        return
    reason = None
    if not heard:
        if now - requested < 24 * 3600:
            return
        reason = "too_short"
    else:
        try:
            enroll(db, j, start, end, now)
        except ValueError as e:
            reason = "too_short" if "not enough speech" in str(e) else "several_voices"
    with db:
        db.execute("UPDATE enrol SET status=?, reason=? WHERE id=? AND status='pending'",
                   ("failed" if reason else "done", reason, ident))


def run_once(db):
    j = journal()
    try:
        purge(db, j)
        process_enrolment(db, j)
        if profile(db) is None and not discover(db, j):
            return 0
        apply_answers(db, j)
        adapt(db)
        calibrate(db)
        n = label_new(db, j)
        ask_maybe(db, j)
        return n
    finally:
        j.close()


def forget(db):
    """Erase the voice and stop looking for it."""
    with db:
        db.execute("BEGIN IMMEDIATE")
        for table in ("profiles", "labels", "samples", "sources", "state"):
            db.execute(f"DELETE FROM {table} WHERE user=?", (USER,))
        for table in voicecal.TABLES:
            db.execute(f"DELETE FROM {table}")
        set_flag(db, "opt_out", 1)
    db.execute("VACUUM")


def status(db):
    p = profile(db)
    if p is None:
        return "no voice print yet"
    counts = dict(db.execute("SELECT label,COUNT(*) FROM labels WHERE user=? GROUP BY label", (USER,)))
    samples = db.execute("SELECT COUNT(*) FROM samples WHERE user=?", (USER,)).fetchone()[0]
    adaptation = "off" if flag(db, "adapt_off") else "on"
    return (f"model {p[5]}, threshold {p[2]:.2f}, {'confirmed' if p[3] else 'UNCONFIRMED'}, labels {counts}, samples {samples}, "
            f"adaptation {adaptation}, drift cos {float(vec(p[0]) @ vec(p[1])):.3f}")

def main():
    os.umask(0o077)
    command = sys.argv[1] if len(sys.argv) > 1 else "loop"
    db = database()
    if command == "once":
        print(run_once(db))
    elif command == "status":
        print(status(db))
    elif command == "enroll":
        print("%.0f s, main voice %.2f" % enroll(db, journal(), int(sys.argv[2]), int(sys.argv[3])))
    elif command == "clips":
        print("\n".join(export_clips(db, journal(), sys.argv[2])))
    elif command in ("unadapt", "adapt"):             # back to the enrolment alone, or learn again
        with db:
            set_flag(db, "adapt_off", 1 if command == "unadapt" else 0)
            recompute(db, profile(db))
        calibrate(db)
        print(status(db))
    elif command == "gate":
        print(voicecal.gate(DATA))
    elif command in ("reject", "forget"):
        forget(db)
    elif command == "enable":
        with db:
            db.execute("DELETE FROM state WHERE user=? AND key IN ('opt_out','tried')", (USER,))
    elif command == "confirm":
        with db:
            db.execute("UPDATE profiles SET confirmed_at=? WHERE user=?", (time.time(), USER))
        print(status(db))
    else:
        while True:
            try:
                n = run_once(db)
                if n:
                    print(f"voix: {n} phrases etiquetees", flush=True)  # never a text
                time.sleep(1 if n == BATCH else 60)
            except Exception as e:
                print(f"voice: error, retrying in 5 min: {type(e).__name__}: {str(e)[:200]}", flush=True)
                time.sleep(300)


if __name__ == "__main__":
    main()
