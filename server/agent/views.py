"""Read-only data for the app's Day screen."""
import datetime as dt, json, sqlite3
import journal, songfilter, usable


FRAME_MS = 320 / (32_000_000 / 31 / 64) * 1000
SLACK_MS = 3000  # session ids are whole seconds


def intervals(db, lo, hi):
    """Listening intervals (ms) overlapping [lo, hi)."""
    out = []
    for session, frames in db.execute("SELECT session, frames FROM listening WHERE session*1000 < ?", (hi,)):
        a, b = session * 1000, session * 1000 + frames * FRAME_MS
        if b > lo:
            out.append((a, b))
    return out


def merged(spans):
    out = []
    for a, b in sorted(spans):
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def listened_seconds(spans, lo, hi):
    return sum(max(0, min(b, hi) - max(a, lo)) for a, b in spans) / 1000


def logged_audio(db, spans, lo, hi):
    """(sent_s, kept_s) of the files that belong to a logged listening interval, so that step 1 and
    step 2 compare the same audio (earlier files have no listening time)."""
    sent = kept = 0.0
    for path, start, audio in db.execute("SELECT path, start_ms, audio_s FROM segments WHERE status='vad_done' AND start_ms>=? AND start_ms<?", (lo, hi)).fetchall():
        if any(a - SLACK_MS <= start <= b + SLACK_MS for a, b in spans):
            sent += audio
            kept += db.execute("SELECT COALESCE(SUM(b-a),0) FROM speech WHERE path=?", (path,)).fetchone()[0]
    return sent, kept


def funnel(db, spans, lo, hi):
    sent, kept = logged_audio(db, spans, lo, hi)
    listened = listened_seconds(spans, lo, hi)
    return {"listened_s": round(listened, 1), "sent_logged_s": round(min(sent, listened) if listened else sent, 1),
            "kept_logged_s": round(min(kept, sent), 1)}


def hour_of(ms):
    return dt.datetime.fromtimestamp(ms / 1000, journal.PARIS).hour


def day(db, date, now_ms=None, show_all=False):
    lo, hi = journal.day_bounds(date)
    now_ms = now_ms or int(dt.datetime.now(journal.PARIS).timestamp() * 1000)
    hours = [{"hour": h, "transcribed_s": 0.0, "waiting_s": 0.0, "received_s": 0.0, "elapsed_s": 0.0} for h in range(24)]
    # Clock time already past in each Paris hour (a 23 or 25 hour day is handled by walking real time).
    t = lo
    while t < min(hi, now_ms):
        step = min(60_000, min(hi, now_ms) - t)
        hours[hour_of(t)]["elapsed_s"] += step / 1000
        t += step
    # Audio the bracelet sent (after its sound gate), as analysed by the server.
    for start, audio in db.execute("SELECT start_ms, audio_s FROM segments WHERE status='vad_done' AND start_ms>=? AND start_ms<?", (lo, hi)):
        hours[hour_of(start)]["received_s"] += audio
    waiting = 0.0
    for start, end, done in db.execute(
            "SELECT s.start_ms, s.end_ms, t.path IS NOT NULL FROM speech s LEFT JOIN sent t ON t.path=s.path AND t.a=s.a "
            "WHERE s.start_ms>=? AND s.start_ms<?", (lo, hi)):
        seconds = max(end - start, 0) / 1000
        hours[hour_of(start)]["transcribed_s" if done else "waiting_s"] += seconds
        waiting += 0 if done else seconds
    for h in hours:
        for key in ("transcribed_s", "waiting_s", "received_s", "elapsed_s"):
            h[key] = round(h[key], 1)
    spans = merged(intervals(db, lo, hi))
    bounds = {}
    t = lo
    while t < hi:  # real one-hour steps (a 25 h day merges its repeated hour)
        h = hour_of(t)
        a, b = bounds.get(h, (t, t))
        bounds[h] = (a, min(t + 3_600_000, hi))
        t += 3_600_000
    for h in hours:
        a, b = bounds.get(h["hour"], (0, 0))
        h.update(funnel(db, spans, a, b))
    conversations = []
    waiting_check = songfilter.held_back(db, now_ms)  # shown once Spotify has been checked
    for cid, start, end in db.execute("SELECT id,start_ms,end_ms FROM conversations WHERE start_ms>=? AND start_ms<? ORDER BY start_ms", (lo, hi)).fetchall():
        if cid in waiting_check:
            continue
        s = db.execute("SELECT title,summary FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
        first = db.execute("SELECT text FROM utterances WHERE conversation_id=? ORDER BY start_ms LIMIT 1", (cid,)).fetchone()
        langs = [r[0] for r in db.execute("SELECT DISTINCT lang FROM utterances WHERE conversation_id=? AND lang IS NOT NULL", (cid,))]
        conversations.append({"id": cid, "start_ms": start, "minutes": max(1, round((end - start) / 60000)),
                              "languages": [x.upper() for x in langs],
                              "title": s[0] if s else (first[0][:40] if first else "Conversation"),
                              "summary": s[1] if s else "Summary on its way…"})
    hide = {} if show_all else usable.hidden(db, [c["id"] for c in conversations])  # shown or not, never written
    if show_all:  # diagnostic: everything, each entry says why it would be hidden
        why = usable.hidden(db, [c["id"] for c in conversations])
        for c in conversations:
            c["hidden_reason"] = why.get(c["id"])
    else:
        conversations = [c for c in conversations if c["id"] not in hide]
    last = db.execute("SELECT MAX(end_ms) FROM utterances WHERE start_ms>=? AND start_ms<?", (lo, hi)).fetchone()[0]
    received = db.execute("SELECT COUNT(*) FROM segments WHERE start_ms>=? AND start_ms<?", (lo, hi)).fetchone()[0]
    return {"date": date, "hours": hours, "conversations": conversations, "waiting_s": round(waiting, 1),
            "transcribed_until_ms": last, "files_received": received,
            "overview": overview(db, date, hide)}


def overview(db, date, hide=None):
    """Blocks written by the night run (chapters.py), in time order; empty until then.
    `hide`: ids of conversations with nothing usable; they and the subjects only they gave are left out."""
    try:
        row = db.execute("SELECT blocks FROM day_overview WHERE day=?", (date,)).fetchone()
    except sqlite3.OperationalError:  # the night run has never run
        return []
    blocks = json.loads(row[0]) if row else []
    if hide is None:
        hide = usable.hidden(db, {i for b in blocks for i in b.get("conversation_ids", []) + b.get("fragment_ids", [])})
    blocks = [t for t in (usable.trim_block(b, hide) for b in blocks) if t]
    for b in blocks:  # the app reads start_ms as an integer and sends it back to delete a block
        b.update({k: int(b[k]) for k in ("start_ms", "end_ms") if k in b})
    return blocks


def history(db, days=90, now_ms=None):
    """One row per calendar day (Paris), oldest first, from the first day with data (days without data included)."""
    now_ms = now_ms or int(dt.datetime.now(journal.PARIS).timestamp() * 1000)
    today = dt.datetime.fromtimestamp(now_ms / 1000, journal.PARIS).date()
    first = db.execute("SELECT MIN(start_ms) FROM segments WHERE status='vad_done'").fetchone()[0]
    spans = merged(intervals(db, 0, now_ms + 86_400_000))
    start = dt.datetime.fromtimestamp(first / 1000, journal.PARIS).date() if first else today
    start = max(start, today - dt.timedelta(days=max(1, min(days, 366)) - 1))
    out = []
    for n in range((today - start).days + 1):
        date = (start + dt.timedelta(days=n)).isoformat()
        lo, hi = journal.day_bounds(date)
        received = db.execute("SELECT COALESCE(SUM(audio_s),0) FROM segments WHERE status='vad_done' AND start_ms>=? AND start_ms<?", (lo, hi)).fetchone()[0]
        speech = db.execute("SELECT COALESCE(SUM(end_ms-start_ms),0)/1000.0 FROM speech WHERE start_ms>=? AND start_ms<?", (lo, hi)).fetchone()[0]
        out.append({"date": date, "received_s": round(received, 1), "speech_s": round(speech, 1),
                    "elapsed_s": round(max(0, min(hi, now_ms) - lo) / 1000, 1), **funnel(db, spans, lo, hi)})
    return {"days": out}


def conversation(db, cid):
    if not db.execute("SELECT 1 FROM conversations WHERE id=? AND start_ms>=0", (cid,)).fetchone():
        return None
    s = db.execute("SELECT summary,tasks FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
    lines = [{"time_ms": ms, "text": text, "lang": lang, "uncertain": bool(u)} for ms, text, lang, u in db.execute(
        "SELECT start_ms,text,lang,uncertain FROM utterances WHERE conversation_id=? ORDER BY start_ms LIMIT 500", (cid,))]
    return {"id": cid, "summary": s[0] if s else "", "tasks": json.loads(s[1]) if s else [], "lines": lines}
