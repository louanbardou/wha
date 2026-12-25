"""Tables written by the FireRedVAD worker, so that read-only views work before its first run."""
import journal


def create():
    db = journal.connect()
    db.executescript("""
CREATE TABLE IF NOT EXISTS segments(
  path TEXT PRIMARY KEY, start_ms INTEGER, audio_s REAL, speech_s REAL,
  status TEXT NOT NULL, vad_version TEXT, error TEXT, processed_at REAL);
CREATE TABLE IF NOT EXISTS listening(session INTEGER PRIMARY KEY, frames INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS speech(
  path TEXT NOT NULL REFERENCES segments(path), a REAL NOT NULL, b REAL NOT NULL,
  start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, mean_prob REAL, PRIMARY KEY(path, a));
""")
    db.close()
