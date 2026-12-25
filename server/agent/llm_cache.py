#!/usr/bin/env python3
"""Cache of model answers (step C). A run that stops and restarts asks nothing twice.

Key = SHA-256(model, prompt version, normalised input). The table lives in the account's people.db (same DDL as
people_db.py); this module also works on its own file. Errors and empty answers are never stored.
"""
import hashlib, os, sqlite3, time, unicodedata

SCHEMA = """
CREATE TABLE IF NOT EXISTS llm_cache(key TEXT PRIMARY KEY, response TEXT NOT NULL, tokens INTEGER NOT NULL DEFAULT 0,
  created_at REAL NOT NULL);
"""

RETENTION_S = 14 * 86400  # a stored answer may paraphrase a sentence the owner later erases: it does not outlive this


def purge(db_path, older_than_s=None, now=time.time):
    """Delete stored answers (all of them, or those older than `older_than_s`), forget the freed pages (secure_delete)
    and truncate the WAL. Returns the number of rows removed; 0 when the file or table does not exist."""
    if not os.path.isfile(str(db_path)):
        return 0
    conn = sqlite3.connect(str(db_path), timeout=30)
    try:
        if not conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='llm_cache'").fetchone():
            return 0
        conn.execute("PRAGMA secure_delete=ON")
        with conn:
            if older_than_s is None:
                n = conn.execute("DELETE FROM llm_cache").rowcount
            else:
                n = conn.execute("DELETE FROM llm_cache WHERE created_at<?", (now() - older_than_s,)).rowcount
        if n:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return n
    finally:
        conn.close()


def _norm(text):
    return " ".join(unicodedata.normalize("NFC", str(text)).split())

def cache_key(model, prompt_version, text) -> str:
    raw = "\x00".join([str(model), str(prompt_version), _norm(text)])
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()

class CachedLLM:
    def __init__(self, db_path, call, model, prompt_version, now=time.time):
        self.db_path, self.call, self.model, self.prompt_version, self.now = str(db_path), call, model, prompt_version, now
        self.hits = self.misses = 0
        conn = self._conn()
        try:
            conn.executescript(SCHEMA)
        finally:
            conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass
        purge(self.db_path, RETENTION_S, now)  # short retention, whoever opens the cache

    def _conn(self):
        conn = sqlite3.connect(self.db_path, timeout=30)
        conn.execute("PRAGMA journal_mode=WAL")
        return conn

    def key(self, prompt):
        return cache_key(self.model, self.prompt_version, prompt)

    def peek(self, prompt):
        """The cached answer, or None. Never calls."""
        conn = self._conn()
        try:
            row = conn.execute("SELECT response FROM llm_cache WHERE key=?", (self.key(prompt),)).fetchone()
            return row[0] if row else None
        finally:
            conn.close()

    def __call__(self, prompt) -> str:
        key = self.key(prompt)
        conn = self._conn()
        try:
            row = conn.execute("SELECT response FROM llm_cache WHERE key=?", (key,)).fetchone()
            if row:
                self.hits += 1
                return row[0]
            answer = self.call(prompt)  # an exception propagates and nothing is stored
            self.misses += 1
            if isinstance(answer, str) and answer.strip():
                with conn:
                    conn.execute("INSERT OR REPLACE INTO llm_cache(key, response, tokens, created_at) VALUES(?,?,?,?)",
                                 (key, answer, (len(prompt) + len(answer)) // 4, self.now()))
            return answer
        finally:
            conn.close()
