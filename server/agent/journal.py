"""Journal database: conversations, utterances, keyword + meaning search. Used by the
transcription step (writes) and by the agent tools (read only)."""
import contextlib, datetime as dt, fcntl, os, re, sqlite3
from pathlib import Path
from zoneinfo import ZoneInfo
import numpy as np

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
EMBED_DIR = Path(os.environ.get("EMBED_DIR", str(Path(__file__).resolve().parent.parent / "models/bge-m3")))
PARIS = ZoneInfo("Europe/Paris")
# Function words (en, de, es) would dominate the keyword ranking.
STOPWORDS = set("""the and for with what when where which who how why did does was were are our your his her its this that these those
from about have has had not but you they them there their then than been being will would can could should into over some any all
der die das und ist ich was wann wie wer mit ein eine einen den dem soll muss los las del una por para con que qué cuando cuándo
como cómo donde dónde cual cuál es son mi mis tu su sus""".split())

SCHEMA = """
CREATE TABLE IF NOT EXISTS conversations(id INTEGER PRIMARY KEY, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS utterances(
  id INTEGER PRIMARY KEY, conversation_id INTEGER NOT NULL REFERENCES conversations(id),
  start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, lang TEXT, text TEXT NOT NULL,
  uncertain INTEGER NOT NULL DEFAULT 0, audio_path TEXT, embedding BLOB);
CREATE INDEX IF NOT EXISTS utterances_time ON utterances(start_ms);
CREATE INDEX IF NOT EXISTS utterances_conv ON utterances(conversation_id, start_ms);
CREATE VIRTUAL TABLE IF NOT EXISTS utterances_fts USING fts5(
  text, content='utterances', content_rowid='id', tokenize="unicode61 remove_diacritics 2");
CREATE TRIGGER IF NOT EXISTS u_ai AFTER INSERT ON utterances BEGIN
  INSERT INTO utterances_fts(rowid, text) VALUES (new.id, new.text); END;
CREATE TRIGGER IF NOT EXISTS u_ad AFTER DELETE ON utterances BEGIN
  INSERT INTO utterances_fts(utterances_fts, rowid, text) VALUES('delete', old.id, old.text); END;
CREATE TRIGGER IF NOT EXISTS u_au AFTER UPDATE OF text ON utterances BEGIN
  INSERT INTO utterances_fts(utterances_fts, rowid, text) VALUES('delete', old.id, old.text);
  INSERT INTO utterances_fts(rowid, text) VALUES (new.id, new.text); END;
"""


@contextlib.contextmanager
def files_lock():
    """One writer of the day files at a time, across services: what is read under the lock is what gets written,
    so that an older text (since deleted) can never be written last."""
    folder = DATA / "journal"
    folder.mkdir(parents=True, exist_ok=True)
    with open(folder / ".lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def connect(readonly=False):
    path = DATA / "bracelet.db"
    if readonly:
        return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
    db = sqlite3.connect(path, timeout=30)
    db.executescript("PRAGMA journal_mode=WAL;" + SCHEMA)
    return db


_model = None


def embed(texts, kind):
    """BAAI/bge-m3 dense vectors, local (CLS pooling, no prefix; kind is unused). Unit vectors."""
    global _model
    import torch
    from transformers import AutoModel, AutoTokenizer
    if _model is None:
        _model = (AutoTokenizer.from_pretrained(EMBED_DIR), AutoModel.from_pretrained(EMBED_DIR).eval())
    tok, model = _model
    batch = tok(list(texts), padding=True, truncation=True, max_length=512, return_tensors="pt")
    with torch.no_grad():
        out = model(**batch).last_hidden_state
    vectors = torch.nn.functional.normalize(out[:, 0], dim=1)
    return vectors.numpy().astype(np.float32)


def index_missing(db, batch=32):
    while True:
        rows = db.execute("SELECT id, text FROM utterances WHERE embedding IS NULL LIMIT ?", (batch,)).fetchall()
        if not rows:
            return
        vectors = embed([r[1] for r in rows], "passage")
        with db:
            db.executemany("UPDATE utterances SET embedding=? WHERE id=? AND text=?",  # the id may be another line's by now
                           [(v.tobytes(), r[0], r[1]) for r, v in zip(rows, vectors)])


def add_conversation(db, utterances):
    """utterances: dicts with start_ms, end_ms, text, lang, uncertain?, audio_path?"""
    with db:
        cid = db.execute("INSERT INTO conversations(start_ms, end_ms) VALUES(?,?)",
                         (min(u["start_ms"] for u in utterances), max(u["end_ms"] for u in utterances))).lastrowid
        db.executemany("INSERT INTO utterances(conversation_id,start_ms,end_ms,lang,text,uncertain,audio_path) VALUES(?,?,?,?,?,?,?)",
                       [(cid, u["start_ms"], u["end_ms"], u.get("lang"), u["text"], int(u.get("uncertain", 0)), u.get("audio_path")) for u in utterances])
    return cid


def day_bounds(day):
    start = dt.datetime.fromisoformat(day).replace(hour=0, minute=0, second=0, microsecond=0, tzinfo=PARIS)
    end = (start.replace(tzinfo=None) + dt.timedelta(days=1)).replace(tzinfo=PARIS)  # 23 h / 25 h days included
    return int(start.timestamp() * 1000), int(end.timestamp() * 1000)


def when(ms):
    return dt.datetime.fromtimestamp(ms / 1000, PARIS).strftime("%Y-%m-%d %H:%M:%S")


def row(r):
    uid, cid, start, lang, text, uncertain = r
    return {"id": uid, "conversation_id": cid, "time_paris": when(start), "lang": lang, "text": text,
            **({"uncertain_transcription": True} if uncertain else {})}


COLUMNS = "id, conversation_id, start_ms, lang, text, uncertain"


def search(db, query, date_from=None, date_to=None, lang=None, limit=12, semantic=True, offset=0, depth=50):
    """Keyword (FTS5) and meaning (embeddings) rankings merged by reciprocal rank fusion."""
    where, args = ["1=1"], []
    if date_from:
        where.append("start_ms >= ?"); args.append(day_bounds(date_from)[0])
    if date_to:
        where.append("start_ms < ?"); args.append(day_bounds(date_to)[1])
    if lang:
        where.append("lang = ?"); args.append(lang)
    cond = " AND ".join(where)
    scores = {}
    words = [w for w in re.findall(r"\w+", query, re.UNICODE) if len(w) > 2 and w.lower() not in STOPWORDS][:20]
    if words:
        match = " OR ".join(f'"{w}"*' for w in words)  # quoted: no FTS operator injection
        hits = db.execute(f"SELECT u.id FROM utterances_fts f JOIN utterances u ON u.id=f.rowid "
                          f"WHERE utterances_fts MATCH ? AND {cond} ORDER BY bm25(utterances_fts) LIMIT ?", [match, *args, depth]).fetchall()
        for rank, (uid,) in enumerate(hits):
            scores[uid] = scores.get(uid, 0) + 1 / (20 + rank)
    if semantic and query.strip():
        rows = db.execute(f"SELECT id, embedding FROM utterances WHERE embedding IS NOT NULL AND {cond}", args).fetchall()
        if rows:
            matrix = np.frombuffer(b"".join(r[1] for r in rows), np.float32).reshape(len(rows), -1)
            sims = matrix @ embed([query], "query")[0]
            for rank, i in enumerate(np.argsort(-sims)[:depth]):
                scores[rows[i][0]] = scores.get(rows[i][0], 0) + 1 / (20 + rank)
    best = sorted(scores, key=lambda k: -scores[k])[offset:offset + max(1, min(limit, 25))]
    return [row(db.execute(f"SELECT {COLUMNS} FROM utterances WHERE id=?", (i,)).fetchone()) for i in best]


def get_conversation(db, conversation_id, around_id=None, max_lines=120):
    rows = db.execute(f"SELECT {COLUMNS} FROM utterances WHERE conversation_id=? ORDER BY start_ms", (conversation_id,)).fetchall()
    total = len(rows)
    if total > max_lines:
        at = next((i for i, r in enumerate(rows) if r[0] == around_id), 0)
        first = max(0, min(at - max_lines // 2, total - max_lines))
        rows = rows[first:first + max_lines]
    return {"conversation_id": conversation_id, "total_lines": total, "lines": [row(r) for r in rows]}


def list_day(db, day):
    lo, hi = day_bounds(day)
    out = []
    for cid, start, end in db.execute("SELECT id,start_ms,end_ms FROM conversations WHERE start_ms>=? AND start_ms<? ORDER BY start_ms LIMIT 200", (lo, hi)):
        first = db.execute("SELECT text FROM utterances WHERE conversation_id=? ORDER BY start_ms LIMIT 2", (cid,)).fetchall()
        langs = [r[0] for r in db.execute("SELECT DISTINCT lang FROM utterances WHERE conversation_id=? AND lang IS NOT NULL", (cid,))]
        out.append({"conversation_id": cid, "start_paris": when(start), "minutes": round((end - start) / 60000, 1),
                    "languages": langs, "begins_with": " ".join(r[0] for r in first)[:200]})
    return {"day": day, "conversations": out}
