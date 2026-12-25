"""The one-screen app's server side (APP_CONTRACT.md), for ONE account (journal.DATA): agent connection, last commands
with undo, "erase the last N minutes", the evening recap. Erasing goes to the bin for 24 h (undo), then for good,
audio included. A tombstone over the whole range also stops speech uploaded late from ever being transcribed."""
import contextlib, json, sqlite3, threading, time

import deletion, ia, journal

MAX_MIN, DEFAULT_MIN, BIN_MS, KEEP_MS = 120, 15, 24 * 3600_000, 7 * 86_400_000
_lock = threading.Lock()


def _db(name="app.db"):
    db = sqlite3.connect(journal.DATA / name, timeout=30)
    if name == "app.db":
        db.execute("CREATE TABLE IF NOT EXISTS erases(id INTEGER PRIMARY KEY AUTOINCREMENT, at_ms INTEGER NOT NULL, a_ms INTEGER NOT NULL, "
                   "b_ms INTEGER NOT NULL, tomb_cid INTEGER, tomb_batch INTEGER, batches TEXT NOT NULL, state TEXT NOT NULL)")
    return db


def _rows(name, sql, args=()):
    if not (journal.DATA / name).is_file():
        return []
    try:
        with contextlib.closing(sqlite3.connect(f"file:{journal.DATA / name}?mode=ro", uri=True, timeout=30)) as db:
            return db.execute(sql, args).fetchall()
    except sqlite3.OperationalError:  # table not there yet
        return []


# ---------- erase ----------
def erase(minutes=DEFAULT_MIN, now_ms=None):
    import voicecmd
    now_ms = now_ms or int(time.time() * 1000)
    a, b = now_ms - minutes * 60_000, now_ms
    with _lock:
        # the tombstone first: from here on nothing of that time gets transcribed, whatever happens next
        j = deletion.database()
        try:
            with j:
                j.execute("BEGIN IMMEDIATE")
                spoken = j.execute("SELECT COUNT(DISTINCT conversation_id) FROM utterances WHERE start_ms<=? AND end_ms>=?", (b, a)).fetchone()[0]
        finally:
            j.close()
        batches = voicecmd.bin_range(a, b)
        j = deletion.database()
        try:
            with j:
                j.execute("BEGIN IMMEDIATE")
                cid = j.execute("INSERT INTO conversations(start_ms,end_ms) VALUES(?,?)", (deletion.GONE, deletion.GONE)).lastrowid
                batch = j.execute("INSERT INTO deleted_batches(at, overview) VALUES(?, '{}')", (time.time(),)).lastrowid
                j.execute("INSERT INTO deleted_conversations VALUES(?,?,?,?,?,NULL)", (cid, batch, a, b, b))
            deletion.skip_deleted(j)
        finally:
            j.close()
        with contextlib.closing(_db()) as db, db:
            ident = db.execute("INSERT INTO erases(at_ms,a_ms,b_ms,tomb_cid,tomb_batch,batches,state) VALUES(?,?,?,?,?,?,'bin')",
                               (now_ms, a, b, cid, batch, json.dumps(batches))).lastrowid
    print(f"erase: {minutes} min, {spoken} conversation(s)", flush=True)  # counts only
    return {"id": f"e{ident}", "from_ms": a, "to_ms": b, "conversations": spoken, "undo_until_ms": now_ms + BIN_MS}


def _undo_erase(ident, now_ms):
    with _lock, contextlib.closing(_db()) as db:
        row = db.execute("SELECT at_ms,tomb_cid,tomb_batch,batches FROM erases WHERE id=? AND state='bin'", (ident,)).fetchone()
        if not row or now_ms - row[0] > BIN_MS:
            return False
        _, cid, batch, batches = row
        j = deletion.database()
        try:
            with j:  # lift the tombstone: the speech it held back waits for transcription again
                j.execute("BEGIN IMMEDIATE")
                j.execute("DELETE FROM sent WHERE EXISTS(SELECT 1 FROM deleted_skipped k WHERE k.path=sent.path AND k.a=sent.a "
                          "AND k.conversation_id=?)", (cid,))
                j.execute("DELETE FROM deleted_skipped WHERE conversation_id=?", (cid,))
                j.execute("DELETE FROM deleted_conversations WHERE id=? AND batch=?", (cid, batch))
                j.execute("DELETE FROM conversations WHERE id=? AND start_ms=?", (cid, deletion.GONE))
                j.execute("DELETE FROM deleted_batches WHERE id=?", (batch,))
        finally:
            j.close()
        for n in reversed(json.loads(batches)):
            deletion.restore(n)
        with db:
            db.execute("UPDATE erases SET state='undone' WHERE id=?", (ident,))
    return True


def enforce(now_ms=None):
    """Erase for good what has spent 24 h in the bin, and again for a week for audio that arrives late."""
    now_ms = now_ms or int(time.time() * 1000)
    if not (journal.DATA / "app.db").is_file():
        return
    with _lock, contextlib.closing(_db()) as db:
        for ident, a, b, batches in db.execute("SELECT id,a_ms,b_ms,batches FROM erases WHERE state IN ('bin','purged') "
                                               "AND at_ms<? AND at_ms>?", (now_ms - BIN_MS, now_ms - KEEP_MS)).fetchall():
            import voicecmd
            voicecmd.purge(a, b, json.loads(batches))
            with db:
                db.execute("UPDATE erases SET state='purged' WHERE id=?", (ident,))


def start(every=300):
    def loop():
        while True:
            try:
                enforce()
            except Exception as e:  # tried again at the next pass
                print("erase: purge failed:", type(e).__name__, flush=True)
            time.sleep(every)
    threading.Thread(target=loop, daemon=True).start()


# ---------- commands ----------
def _voice_commands(now_ms):
    out = []
    for ident, at, kind, a, b, outcome, live in _rows("voicecmd.db", "SELECT id,at,kind,a_ms,b_ms,outcome,live FROM events "
                                                      "WHERE at>? ORDER BY id DESC LIMIT 40", ((now_ms - KEEP_MS) / 1000,)):
        if outcome == "cancelled":
            state = "undone"
        elif outcome == "needs confirmation":
            state = "needs_confirmation"
        elif outcome in ("delete", "resume") or outcome.startswith("mark"):
            state = "done" if live else "test"
        else:  # another voice, not a command
            continue
        at_ms = int(at * 1000)
        kind = "delete" if kind == "past" else kind
        undo = at_ms + BIN_MS if state == "done" and kind != "resume" else None
        if undo and undo < now_ms:
            undo, state = None, "gone" if kind != "memo" else "done"
        out.append({"id": f"v{ident}", "kind": kind, "at_ms": at_ms, "from_ms": a, "to_ms": b, "state": state, "undo_until_ms": undo})
    return out


def commands(now_ms=None):
    now_ms = now_ms or int(time.time() * 1000)
    out = []
    for ident, at, a, b, state in _rows("app.db", "SELECT id,at_ms,a_ms,b_ms,state FROM erases WHERE at_ms>? ORDER BY id DESC LIMIT 10",
                                        (now_ms - KEEP_MS,)):
        undo = at + BIN_MS if state == "bin" and at + BIN_MS >= now_ms else None
        shown = "undone" if state == "undone" else "done" if undo else "gone"
        out.append({"id": f"e{ident}", "kind": "erase", "at_ms": at, "from_ms": a, "to_ms": b, "state": shown, "undo_until_ms": undo})
    return sorted(out + _voice_commands(now_ms), key=lambda c: -c["at_ms"])[:10]


def _unmark(ident):
    """A spoken Memo taken back: its marker goes, and its task if not sent yet."""
    rows = _rows("voicecmd.db", "SELECT uid,start_ms FROM events WHERE id=?", (ident,))
    if not rows:
        return False
    marker = f"{rows[0][1] // 1000}-{rows[0][0]}"
    with contextlib.closing(_db("markers.db")) as m:
        have = {r[0] for r in m.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        with m:
            for table in ("markers", "memos"):
                if table in have:
                    m.execute(f"DELETE FROM {table} WHERE marker_id=?", (marker,))
            if "jobs" in have:
                m.execute("UPDATE jobs SET state='cancelled' WHERE marker_id=? AND done_at IS NULL", (marker,))
    with contextlib.closing(_db("voicecmd.db")) as v, v:
        v.execute("UPDATE events SET outcome='cancelled' WHERE id=?", (ident,))
    return True


def undo(ident, now_ms=None):
    now_ms = now_ms or int(time.time() * 1000)
    target = next((c for c in commands(now_ms) if c["id"] == ident), None)
    if not target or not target["undo_until_ms"]:
        return False
    number = int(ident[1:])
    if ident[0] == "e":
        return _undo_erase(number, now_ms)
    if target["kind"] == "memo":
        return _unmark(number)
    import voicecmd
    return bool(voicecmd.cancel(number, now_ms))


# ---------- the screen ----------
def muse(now_ms):
    path = journal.DATA / "ia_password"
    connected = bool(ia.settings()[0] and path.is_file() and len(path.read_text().strip()) >= 16)
    last = _rows("bracelet.db", "SELECT at,tool FROM mcp_log WHERE status<>401 AND tool<>'auth' ORDER BY at DESC LIMIT 1")
    calls = _rows("bracelet.db", "SELECT COUNT(*) FROM mcp_log WHERE status<>401 AND tool<>'auth' AND at>?", (now_ms / 1000 - 86400,))
    return {"connected": connected, "last_access_ms": int(last[0][0] * 1000) if last else None,
            "last_tool": last[0][1] if last else None, "calls_24h": calls[0][0] if calls else 0}


def recap_note():
    try:
        import daynote
        import datetime
        note = daynote.note(datetime.datetime.now(journal.PARIS).date().isoformat())  # "Today": never yesterday's recap
        note.pop("html", None)
        return note
    except Exception as e:  # the rest of the screen does not depend on it
        print("screen: recap unavailable:", type(e).__name__, flush=True)
        return None


def screen(now_ms=None):
    now_ms = now_ms or int(time.time() * 1000)
    return {"now_ms": now_ms, "muse": muse(now_ms), "commands": commands(now_ms), "recap": recap_note()}


def parse_erase(body):
    minutes = body.get("minutes", DEFAULT_MIN)
    if type(minutes) is not int or not 1 <= minutes <= MAX_MIN:
        raise ValueError("bad minutes")
    return minutes
