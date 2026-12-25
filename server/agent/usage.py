"""Counts of model calls, for /admin: numbers only, never a question, an answer or any text.
Recording must never break the call it counts."""
import json, os, sqlite3, sys, time
from pathlib import Path


def record(provider, tokens_in=0, tokens_out=0, usd=0.0, seconds=0.0, what=None):
    try:
        data = Path(os.environ.get("DATA", "/var/lib/bracelet"))
        db = sqlite3.connect(data / "usage.db", timeout=5)
        try:
            with db:
                db.execute("CREATE TABLE IF NOT EXISTS calls(at REAL NOT NULL, provider TEXT NOT NULL, what TEXT NOT NULL,"
                           " tokens_in INTEGER NOT NULL, tokens_out INTEGER NOT NULL, usd REAL NOT NULL, seconds REAL NOT NULL)")
                db.execute("INSERT INTO calls VALUES(?,?,?,?,?,?,?)",
                           (time.time(), provider, (what or Path(sys.argv[0]).stem or "?")[:30], int(tokens_in), int(tokens_out),
                            float(usd), float(seconds)))
        finally:
            db.close()
        os.chmod(data / "usage.db", 0o600)
    except Exception as e:
        print("usage:", type(e).__name__, flush=True)


def claude(result, what=None):
    """result: the final JSON object printed by `claude -p`."""
    try:
        u = result.get("usage") or {}
        read = sum(u.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
        record("claude", read, u.get("output_tokens") or 0, result.get("total_cost_usd") or 0,
               (result.get("duration_ms") or 0) / 1000, what)
    except Exception as e:
        print("usage:", type(e).__name__, flush=True)


def claude_stream(output, what=None):
    for line in reversed(str(output).splitlines()):
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("type") == "result":
            return claude(event, what)


def groq(reply):
    """reply: a Groq answer; only the chat ones carry a token count (audio is counted in groq_usage)."""
    u = reply.get("usage") if isinstance(reply, dict) else None
    if isinstance(u, dict) and "prompt_tokens" in u:
        record("groq", u.get("prompt_tokens") or 0, u.get("completion_tokens") or 0, seconds=u.get("total_time") or 0)
