#!/usr/bin/env python3
"""Step A: run FireRedVAD on every received segment. OBSERVATION MODE: nothing is deleted.

Results go to SQLite: one row per segment, one row per speech region, with the
real (capture) time of each region, taken from the .bseg frame offsets.
  worker.py          loop, every 30 s
  worker.py once     process what is pending and exit
  worker.py report   summary
"""
import contextlib, json, os, sqlite3, subprocess, sys, tempfile, time, wave, datetime as dt
from pathlib import Path
from zoneinfo import ZoneInfo
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
os.environ.setdefault("DATA", "/var/lib/bracelet")
import server  # parse_segment

DATA = Path(os.environ["DATA"])
MODELS = Path(os.environ.get("MODELS", str(Path(__file__).parent / "models/FireRedVAD")))
PARIS = ZoneInfo("Europe/Paris")
THRESHOLD, PAD = 0.4, 0.3  # to be tuned on real recordings
MIN_FRAMES = 1600  # 0.1 s at 16 kHz: below this the VAD has nothing to work with (observed: segments cut very short by the music filter)
VERSION = f"firered-vad thr={THRESHOLD} pad={PAD}"

SCHEMA = """
CREATE TABLE IF NOT EXISTS segments(
  path TEXT PRIMARY KEY, start_ms INTEGER, audio_s REAL, speech_s REAL,
  status TEXT NOT NULL, vad_version TEXT, error TEXT, processed_at REAL);
CREATE TABLE IF NOT EXISTS speech(
  path TEXT NOT NULL REFERENCES segments(path), a REAL NOT NULL, b REAL NOT NULL,
  start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, mean_prob REAL, PRIMARY KEY(path, a));
CREATE INDEX IF NOT EXISTS speech_time ON speech(start_ms);
"""


def database():
    db = sqlite3.connect(DATA / "bracelet.db", timeout=30)
    db.executescript("PRAGMA journal_mode=WAL;" + SCHEMA)
    return db


def frame_times(blob):
    """Capture time (ms after segment start) of every Opus frame kept in the .ogg."""
    import struct
    times, i = [], 16
    while i + 7 <= len(blob):
        kind, length, offset = struct.unpack_from("<BHI", blob, i)
        if i + 7 + length > len(blob):
            break
        if kind == 1 and 0 < length <= 400:
            times.append(offset)
        i += 7 + length
    return times


def padded(regions, duration):
    out = []
    for a, b in regions:
        a, b = max(a - PAD, 0.0), min(b + PAD, duration)
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def analyse(vad, path):
    blob = path.read_bytes()
    info, _ = server.parse_segment(blob)
    times = frame_times(blob)
    with tempfile.NamedTemporaryFile(suffix=".wav") as wav:
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(path.with_suffix(".ogg")),
                        "-ar", "16000", "-ac", "1", "-acodec", "pcm_s16le", wav.name], check=True, timeout=300)
        with contextlib.closing(wave.open(wav.name, "rb")) as w:
            frames, rate = w.getnframes(), max(w.getframerate(), 1)
        if frames < MIN_FRAMES:  # too short for the VAD (likely cut very short by the music filter): nothing to detect, not an error
            return info["start_ms"], frames / rate, []
        result, probs = vad.detect(wav.name)
    probs = probs.tolist()
    regions = []
    for a, b in padded(result["timestamps"], result["dur"]):
        first = min(int(a / 0.02), len(times) - 1)
        last = min(int(b / 0.02), len(times) - 1)
        part = probs[int(a * 100):max(int(b * 100), int(a * 100) + 1)]
        regions.append((round(a, 3), round(b, 3), info["start_ms"] + times[first], info["start_ms"] + times[last] + 20,
                        round(sum(part) / max(len(part), 1), 3)))
    return info["start_ms"], result["dur"], regions


def pending(db):
    done = {r[0] for r in db.execute("SELECT path FROM segments WHERE status='vad_done' AND vad_version=?", (VERSION,))}
    failed = {r[0] for r in db.execute("SELECT path FROM segments WHERE status='error' AND processed_at>?", (time.time() - 3600,))}
    for p in sorted((DATA / "segments").glob("*/*.bseg"), reverse=True):  # newest first
        key = f"{p.parent.name}/{p.name}"
        if key not in done | failed and p.with_suffix(".ogg").exists():
            yield key, p


def run_once(db, vad):
    for key, path in list(pending(db)):
        try:
            start, duration, regions = analyse(vad, path)
            with db:  # one transaction: restarting never duplicates
                db.execute("DELETE FROM speech WHERE path=?", (key,))
                db.execute("INSERT OR REPLACE INTO segments VALUES(?,?,?,?,?,?,NULL,?)",
                           (key, start, duration, sum(r[1] - r[0] for r in regions), "vad_done", VERSION, time.time()))
                db.executemany("INSERT INTO speech VALUES(?,?,?,?,?,?)", [(key, *r) for r in regions])
            print(f"{key}: {duration:.1f} s, parole {sum(r[1] - r[0] for r in regions):.1f} s, {len(regions)} passages", flush=True)
        except Exception as e:  # one bad file must not stop the others; retried in an hour
            with db:
                db.execute("INSERT OR REPLACE INTO segments VALUES(?,NULL,NULL,NULL,'error',?,?,?)",
                           (key, VERSION, repr(e)[:500], time.time()))
            print(f"{key}: ERREUR {e!r}", flush=True)


def report(db):
    n, audio, speech = db.execute("SELECT COUNT(*), COALESCE(SUM(audio_s),0), COALESCE(SUM(speech_s),0) FROM segments WHERE status='vad_done'").fetchone()
    errors = db.execute("SELECT COUNT(*) FROM segments WHERE status='error'").fetchone()[0]
    print(f"fichiers analyses {n}, erreurs {errors}, audio {audio:.0f} s, parole {speech:.0f} s ({100 * speech / audio if audio else 0:.0f} %)")
    for start, end, prob in db.execute("SELECT start_ms, end_ms, mean_prob FROM speech ORDER BY start_ms DESC LIMIT 12"):
        t = dt.datetime.fromtimestamp(start / 1000, PARIS)
        print(f"  {t:%Y-%m-%d %H:%M:%S} Paris  {(end - start) / 1000:5.1f} s  p={prob}")


def main():
    os.umask(0o077)
    db = database()
    mode = sys.argv[1] if len(sys.argv) > 1 else "loop"
    if mode == "report":
        return report(db)
    from fireredvad import FireRedVad, FireRedVadConfig
    vad = FireRedVad.from_pretrained(str(MODELS / "VAD"), FireRedVadConfig(use_gpu=False, speech_threshold=THRESHOLD))
    while True:
        run_once(db, vad)
        if mode == "once":
            return
        wait_for_file(30)


def wait_for_file(seconds):
    """Sleeps, but returns as soon as a file arrives (a day folder changes)."""
    def stamp():
        return max((d.stat().st_mtime_ns for d in (DATA / "segments").glob("*")), default=0)
    seen, end = stamp(), time.time() + seconds
    while time.time() < end:
        time.sleep(1)
        if stamp() != seen:
            return


if __name__ == "__main__":
    main()
