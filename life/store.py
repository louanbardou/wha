"""The activity journal: one SQLite file, separate from the Wha transcripts. It only accumulates:
something that disappears from the Mac stays here."""
import json, sqlite3

SCHEMA = """
CREATE TABLE IF NOT EXISTS items(
  id INTEGER PRIMARY KEY, source TEXT NOT NULL, uid TEXT NOT NULL, kind TEXT NOT NULL,
  start_ms INTEGER, end_ms INTEGER, thread TEXT, person TEXT, handle TEXT, direction TEXT,
  title TEXT, text TEXT, extra TEXT, UNIQUE(source, uid));
CREATE INDEX IF NOT EXISTS items_time ON items(start_ms);
CREATE INDEX IF NOT EXISTS items_thread ON items(source, thread, start_ms);
CREATE INDEX IF NOT EXISTS items_handle ON items(handle, start_ms);
CREATE TABLE IF NOT EXISTS people(handle TEXT NOT NULL, name TEXT NOT NULL, origin TEXT NOT NULL, PRIMARY KEY(handle, name));
CREATE TABLE IF NOT EXISTS runs(source TEXT PRIMARY KEY, at REAL, ok INTEGER, seen INTEGER, error TEXT, last_ok REAL);
CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, mtime REAL, size INTEGER);
CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
  title, text, person, thread, content='items', content_rowid='id', tokenize="unicode61 remove_diacritics 2");
CREATE TRIGGER IF NOT EXISTS i_ai AFTER INSERT ON items BEGIN
  INSERT INTO items_fts(rowid,title,text,person,thread) VALUES(new.id,new.title,new.text,new.person,new.thread); END;
CREATE TRIGGER IF NOT EXISTS i_ad AFTER DELETE ON items BEGIN
  INSERT INTO items_fts(items_fts,rowid,title,text,person,thread) VALUES('delete',old.id,old.title,old.text,old.person,old.thread); END;
CREATE TRIGGER IF NOT EXISTS i_au AFTER UPDATE ON items BEGIN
  INSERT INTO items_fts(items_fts,rowid,title,text,person,thread) VALUES('delete',old.id,old.title,old.text,old.person,old.thread);
  INSERT INTO items_fts(rowid,title,text,person,thread) VALUES(new.id,new.title,new.text,new.person,new.thread); END;
"""
FIELDS = ("source", "uid", "kind", "start_ms", "end_ms", "thread", "person", "handle", "direction", "title", "text", "extra")
UPSERT = (f"INSERT INTO items({','.join(FIELDS)}) VALUES({','.join('?' * len(FIELDS))}) ON CONFLICT(source,uid) DO UPDATE SET "
          + ",".join(f"{f}=excluded.{f}" for f in FIELDS[2:])
          + " WHERE " + " OR ".join(f"items.{f} IS NOT excluded.{f}" for f in FIELDS[2:]))


def connect(path):
    db = sqlite3.connect(str(path), timeout=60)
    db.executescript(SCHEMA)
    return db


def put(db, item):
    if isinstance(item.get("extra"), dict):
        item["extra"] = json.dumps(item["extra"], ensure_ascii=False, sort_keys=True)
    db.execute(UPSERT, [item.get(f) for f in FIELDS])
