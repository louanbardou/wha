"""Read-only search in the activity journal exported from the Mac (messages, calls, mail, calendar, notes, web...).
Every answer is small on purpose: the model searches, then opens only what it needs."""
import collections, datetime as dt, json, os, re, sqlite3
from pathlib import Path
import journal

PATH = Path(os.environ.get("LIFE_DB", "/var/lib/wha-life/life.db"))
SOURCES = ("calls", "whatsapp", "whatsapp_calls", "imessage", "mail", "calendar", "reminders", "notes", "contacts", "safari",
           "chrome", "mac_usage", "claude_code", "git", "obsidian", "zoom")
MAX_RESULTS, SNIPPET, FULL, OUTPUT = 20, 300, 5000, 9000


def available():
    return PATH.is_file()


def connect():
    db = sqlite3.connect(f"file:{PATH}?mode=ro", uri=True, timeout=30)
    db.row_factory = sqlite3.Row
    return db


def when(ms):
    return journal.when(ms)[:16] if ms and ms > -2_000_000_000_000 else None


def short(text, n=SNIPPET):
    text = " ".join((text or "").split())
    return text if len(text) <= n else text[:n] + "…"


def item(r, text=None):
    out = {"id": f"L{r['id']}", "source": r["source"], "time_paris": when(r["start_ms"])}
    for key in ("person", "thread", "direction", "title"):
        if r[key]:
            out[key] = short(str(r[key]), 120)
    body = short(r["text"] if text is None else text)
    if body:
        out["text"] = body
    return out


def sources(db):
    """What the journal holds and how fresh it is."""
    ran = {r["source"]: r for r in db.execute("SELECT * FROM runs")}
    return [{"source": r[0], "items": r[1], "from": when(r[2]), "to": when(r[3]),
             "last_export": when(int(ran[r[0]]["last_ok"] * 1000)) if r[0] in ran and ran[r[0]]["last_ok"] else None}
            for r in db.execute("SELECT source,COUNT(*),MIN(start_ms),MAX(CASE WHEN start_ms<=? THEN start_ms END) FROM items GROUP BY source",
                                (int(dt.datetime.now().timestamp() * 1000),))]


def people(db, name, limit=10):
    """Names matching `name`, with their numbers or addresses and how much was exchanged."""
    like = f"%{name.strip()}%"
    found = collections.OrderedDict()
    for r in db.execute("SELECT name,handle,origin FROM people WHERE name LIKE ? OR handle LIKE ? ORDER BY origin<>'contacts', length(name) LIMIT 60",
                        (like, like)):
        found.setdefault(r["name"], set()).add(r["handle"])
    out = []
    for who, handles in list(found.items())[:limit]:
        marks = ",".join("?" * len(handles))
        stats = [{"source": r[0], "items": r[1], "last": when(r[2])} for r in db.execute(
            f"SELECT source,COUNT(*),MAX(start_ms) FROM items WHERE handle IN ({marks}) AND source<>'contacts' GROUP BY source", list(handles))]
        out.append({"name": who, "handles": sorted(handles), "activity": stats})
    return out


def filters(db, date_from, date_to, source, person):
    where, args = ["1=1"], []
    if date_from:
        where.append("i.start_ms>=?"); args.append(journal.day_bounds(date_from)[0])
    if date_to:
        where.append("i.start_ms<?"); args.append(journal.day_bounds(date_to)[1])
    if source:
        chosen = [s.strip() for s in source.split(",") if s.strip() in SOURCES]
        if not chosen:
            raise ValueError(f"source must be among {', '.join(SOURCES)}")
        where.append(f"i.source IN ({','.join('?' * len(chosen))})"); args += chosen
    if person:
        like = f"%{person.strip()}%"
        handles = [r[0] for r in db.execute("SELECT DISTINCT handle FROM people WHERE name LIKE ? LIMIT 40", (like,))]
        clause = "i.person LIKE ? OR i.thread LIKE ?"
        args += [like, like]
        if handles:
            clause += f" OR i.handle IN ({','.join('?' * len(handles))})"
            args += handles
        where.append(f"({clause})")
    return " AND ".join(where), args


def search(db, query="", date_from=None, date_to=None, source=None, person=None, limit=12, newest=False):
    """Keyword search. All words first; any word if that finds nothing. No words: latest items matching the filters."""
    cond, args = filters(db, date_from, date_to, source, person)
    limit = max(1, min(limit, MAX_RESULTS))
    words = [w for w in re.findall(r"\w+", query or "", re.UNICODE) if len(w) > 1 and w.lower() not in journal.STOPWORDS][:12]
    if not words:
        rows = db.execute(f"SELECT * FROM items i WHERE {cond} AND i.start_ms IS NOT NULL ORDER BY i.start_ms DESC LIMIT ?",
                          [*args, limit]).fetchall()
        return [item(r) for r in rows]
    for joiner in (" AND ", " OR "):
        match = joiner.join(f'"{w}"*' for w in words)  # quoted: no FTS operator injection
        order = "i.start_ms DESC" if newest else "bm25(items_fts, 4.0, 1.0, 3.0, 2.0)"
        rows = db.execute(f"SELECT i.*, snippet(items_fts, 1, '', '', '…', 40) AS hit FROM items_fts JOIN items i ON i.id=items_fts.rowid "
                          f"WHERE items_fts MATCH ? AND {cond} ORDER BY {order} LIMIT ?", [match, *args, limit]).fetchall()
        if rows:
            return [item(r, r["hit"]) for r in rows]
    return []


def number(value):
    return int(str(value).lstrip("Ll"))


def read(db, item_id):
    """One item in full."""
    r = db.execute("SELECT * FROM items WHERE id=?", (number(item_id),)).fetchone()
    if not r:
        return None
    out = item(r)
    out["text"] = (r["text"] or "")[:FULL]
    if r["extra"]:
        out["details"] = json.loads(r["extra"])
    return out


def around(db, item_id, before=10, after=10):
    """The messages (or turns) just before and after one item, in the same conversation."""
    r = db.execute("SELECT * FROM items WHERE id=?", (number(item_id),)).fetchone()
    if not r or r["thread"] is None or r["start_ms"] is None:
        return []
    before, after = max(0, min(before, 30)), max(0, min(after, 30))
    base = "SELECT * FROM items WHERE source=? AND thread=? AND "
    older = db.execute(base + "(start_ms<? OR (start_ms=? AND id<?)) ORDER BY start_ms DESC,id DESC LIMIT ?",
                       (r["source"], r["thread"], r["start_ms"], r["start_ms"], r["id"], before)).fetchall()
    newer = db.execute(base + "(start_ms>? OR (start_ms=? AND id>?)) ORDER BY start_ms,id LIMIT ?",
                       (r["source"], r["thread"], r["start_ms"], r["start_ms"], r["id"], after)).fetchall()
    return fit([item(x) for x in [*reversed(older), r, *newer]])


def fit(items, budget=OUTPUT):
    out, size = [], 0
    for i in items:
        size += len(json.dumps(i, ensure_ascii=False))
        if size > budget:
            break
        out.append(i)
    return out


def music(lo, hi, limit=25):
    """What Spotify played in that window, and on which device (recorded live on the server)."""
    path = PATH.parent / "spotify.db"
    if not path.is_file():
        return []
    try:
        rows = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10).execute(
            "SELECT start_ms,track,artists,device FROM plays WHERE start_ms<? AND end_ms>? ORDER BY start_ms LIMIT ?", (hi, lo, limit))
        return [{"time_paris": when(a), "track": t, "artists": r, "device": d} for a, t, r, d in rows]
    except sqlite3.Error:
        return []


def timeline(db, date, time_from="00:00", time_to="23:59"):
    """What happened on a day (or part of it): calls and events one by one, messages, web and apps grouped."""
    lo, hi = journal.day_bounds(date)

    def at(text, end=False):
        h, m = map(int, text.split(":"))
        return int(dt.datetime.fromisoformat(date).replace(hour=h, minute=m, tzinfo=journal.PARIS).timestamp() * 1000) + (59_999 if end else 0)
    lo, hi = max(lo, at(time_from)), min(hi, at(time_to, True) + 1)
    rows = db.execute("SELECT * FROM items WHERE start_ms>=? AND start_ms<? ORDER BY start_ms", (lo, hi)).fetchall()
    single, groups, apps = [], collections.OrderedDict(), collections.Counter()
    for r in rows:
        if r["source"] in ("calls", "whatsapp_calls", "calendar", "reminders", "notes", "git", "zoom"):
            single.append(item(r, short(r["text"], 100)))
        elif r["source"] == "mac_usage":
            if r["kind"] == "app_usage" and r["end_ms"]:
                apps[r["thread"]] += max(0, r["end_ms"] - r["start_ms"]) / 60000
        else:
            group = groups.setdefault((r["source"], r["thread"]), {"source": r["source"], "thread": short(str(r["thread"]), 80),
                                                                 "count": 0, "first": when(r["start_ms"]), "open_with": f"L{r['id']}", "examples": []})
            group["count"] += 1
            group["last"] = when(r["start_ms"])
            label = short(r["title"] if r["source"] in ("mail", "safari", "chrome") else r["text"], 80)
            if label and len(group["examples"]) < 2 and r["source"] != "claude_code":
                group["examples"].append(label)
    order = {"whatsapp": 0, "imessage": 0, "obsidian": 1, "claude_code": 2, "mail": 3, "safari": 4, "chrome": 4}
    ranked = sorted(groups.values(), key=lambda g: (order.get(g["source"], 5), -g["count"]))
    result = {"date": date, "events": fit(single, 4000), "groups": fit(ranked, 5000),
              "mac_apps_minutes": {a: round(m) for a, m in apps.most_common(8) if m >= 1}}
    result["music_spotify"] = music(lo, hi)
    result["truncated"] = len(result["events"]) < len(single) or len(result["groups"]) < len(ranked)
    return result
