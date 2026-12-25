#!/usr/bin/env python3
"""Deletion asked from the Day screen: what is deleted is no longer taken into account anywhere.

- Sentences, summaries and song-bin lines move to `deleted_*` tables (a bin, so that a mistake can be undone). No
  view, Ask tool or external access reads these tables.
- The conversation row stays as an empty tombstone dated before any day. SQLite would otherwise give its id to the
  next conversation, and what still names that id (overview, Spotify verdicts, the app) would apply to the new one.
- Its time span is remembered: speech of that span is never transcribed (again), even if analysed again or late.
- The overview of the day loses what came from it. No model is called here (this service has no Groq key).
- Files of double-tap tasks that used it are rewritten or withdrawn (markers.py); downloaded copies stay out.
- people.db (profiles, same account only): the facts whose every source was deleted are erased, with the voice labels and
  presence proofs of those sentences (PeopleDB.on_utterance_deleted / on_conversation_deleted). Done again at each call
  that names the conversation, and for the whole bin by `forget-people`, so a failure is repaired, never silent.
- The audio files are NOT touched.
  deletion.py list                 the bin, numbers and dates only
  deletion.py forget-people        apply the bin to people.db again (idempotent; counts only)
  deletion.py restore <batch id>   put one deletion back
"""
import datetime as dt, json, os, re, sqlite3, sys, time
import journal
# chapters, transcribe and tasks are imported inside the functions: transcribe itself imports this module.

MAX_IDS = 500
GONE = -10 ** 15  # start and end of a tombstone: outside every day, period and neighbourhood

# Part of transcribe.SCHEMA. The trigger stops a summary computed before the deletion from being saved after it.
SCHEMA = """
CREATE TABLE IF NOT EXISTS deleted_batches(id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, overview TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS deleted_conversations(id INTEGER PRIMARY KEY, batch INTEGER NOT NULL, start_ms INTEGER NOT NULL,
  end_ms INTEGER NOT NULL, span_end_ms INTEGER NOT NULL, summary TEXT);
CREATE INDEX IF NOT EXISTS deleted_conversations_time ON deleted_conversations(start_ms);
CREATE TABLE IF NOT EXISTS deleted_utterances(conversation_id INTEGER NOT NULL, utterance_id INTEGER NOT NULL,
  start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, lang TEXT, text TEXT NOT NULL, uncertain INTEGER NOT NULL,
  audio_path TEXT, embedding BLOB, song_checked INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS deleted_song_lines(batch INTEGER NOT NULL, line TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS deleted_skipped(path TEXT NOT NULL, a REAL NOT NULL, conversation_id INTEGER NOT NULL,
  PRIMARY KEY(path, a));
CREATE TRIGGER IF NOT EXISTS summaries_not_deleted BEFORE INSERT ON summaries
  WHEN EXISTS(SELECT 1 FROM deleted_conversations WHERE id=new.conversation_id) BEGIN SELECT RAISE(IGNORE); END;
"""

# a speech region `s` that falls in the time of a deleted conversation
IN_DELETED = "EXISTS(SELECT 1 FROM deleted_conversations d WHERE d.start_ms<s.end_ms AND d.span_end_ms>s.start_ms)"


class Changed(Exception):
    """Something was deleted while a longer job was working on it: its result must not be saved."""


def database():
    import transcribe, worker_schema
    worker_schema.create()
    db = transcribe.database()
    import chapters
    db.executescript(chapters.SCHEMA)
    return db


# ---------- what other jobs ask ----------

def revision():
    """Changes with every deletion."""
    try:
        db = journal.connect(readonly=True)
        try:
            return db.execute("SELECT COALESCE(MAX(id),0) FROM deleted_batches").fetchone()[0]
        finally:
            db.close()
    except sqlite3.OperationalError:  # no journal or no deletion yet
        return 0


def any_deleted(db, ids):
    ids = list(ids)
    return any(db.execute(f"SELECT 1 FROM deleted_conversations WHERE id IN ({','.join('?' * len(part))}) LIMIT 1", part).fetchone()
               for part in (ids[i:i + 500] for i in range(0, len(ids), 500)))


def overlaps_deleted(db, start_ms, end_ms):
    return bool(db.execute("SELECT 1 FROM deleted_conversations WHERE start_ms<? AND span_end_ms>?", (end_ms, start_ms)).fetchone())


def skip_deleted(db):
    """Mark as done the waiting speech of a deleted time (late upload, or audio analysed again)."""
    rows = db.execute("SELECT s.path, s.a, s.start_ms, s.end_ms FROM speech s LEFT JOIN sent t ON t.path=s.path AND t.a=s.a "
                      f"WHERE t.path IS NULL AND {IN_DELETED}").fetchall()
    if rows:
        with db:
            for path, a, start, end in rows:
                cid = db.execute("SELECT id FROM deleted_conversations WHERE start_ms<? AND span_end_ms>?", (end, start)).fetchone()
                if cid:
                    mark_skipped(db, path, a, cid[0])


def mark_skipped(db, path, a, cid):
    db.execute("INSERT OR IGNORE INTO deleted_skipped VALUES(?,?,?)", (path, a, cid))
    db.execute("INSERT OR IGNORE INTO sent VALUES(?,?,?)", (path, a, time.time()))


# ---------- the request ----------

def parse(body):
    """The decoded JSON of POST /delete -> ("conversations", [ids]) or ("block", day, start_ms). ValueError otherwise."""
    if not isinstance(body, dict):
        raise ValueError("not an object")
    if set(body) == {"conversation_ids"}:
        ids = body["conversation_ids"]
        if not isinstance(ids, list) or not 1 <= len(ids) <= MAX_IDS or any(type(i) is not int or not 0 < i < 2 ** 63 for i in ids):
            raise ValueError("bad conversation_ids")
        return "conversations", sorted(set(ids))
    if set(body) == {"date", "block_start_ms"}:
        day, start = body["date"], body["block_start_ms"]
        if not isinstance(day, str) or not re.fullmatch(r"20[0-9]{2}-[0-9]{2}-[0-9]{2}", day):
            raise ValueError("bad date")
        dt.date.fromisoformat(day)
        if type(start) is not int or not 0 <= start < 10 ** 14:
            raise ValueError("bad block_start_ms")
        return "block", day, start
    raise ValueError("give conversation_ids, or date and block_start_ms")


# ---------- overview ----------

def block_ids(block):
    return set(block.get("conversation_ids", [])) | set(block.get("fragment_ids", []))


def refers(block, cid, times):
    """Does this block name this very conversation? The times guard against an id that was used twice."""
    if cid not in block_ids(block) or cid not in times:
        return False
    start, end = times[cid]
    return start <= block["end_ms"] and end >= block["start_ms"]


def overview_rows(db):
    return db.execute("SELECT day, signature, blocks, at FROM day_overview").fetchall()


def affected_days(db, kind, day, times):
    return [r for r in overview_rows(db) if (kind == "block" and r[0] == day)
            or any(refers(b, cid, times) for b in json.loads(r[2]) for cid in times)]


def reduce_block(block, gone, alive, tasks_of, starts, exact):
    """Remove from a block what came from the conversations `gone`. Returns (block or None, whether a conversation
    that stays lost something, so that the day is worth rebuilding). `exact`: the block matched the conversations."""
    import chapters
    ids = block_ids(block)
    survivors = (ids - gone) & alive
    if not survivors:
        return None, False
    out = dict(block)
    subjects, sources = block.get("subjects", []), block.get("subject_ids")
    if isinstance(sources, list) and len(sources) == len(subjects):
        keep = [n for n, used in enumerate(sources) if used and not gone & set(used)]
        lost = any(survivors & set(used) for n, used in enumerate(sources) if n not in keep)
    else:  # no record of where the subjects come from: none can be trusted
        keep, sources, lost = [], None, bool(subjects)
    # the tasks are listed conversation by conversation, in time order
    tasks = block.get("tasks", [])
    ordered = sorted(ids, key=lambda i: (starts.get(i, 0), i))
    if exact and sum(tasks_of.get(i, 0) for i in ordered) == len(tasks):
        owner = [i for i in ordered for _ in range(tasks_of.get(i, 0))]
        out["tasks"] = [t for t, i in zip(tasks, owner) if i not in gone]
    else:
        out["tasks"] = []
        lost = lost or bool(tasks)
    out["conversation_ids"] = [i for i in block.get("conversation_ids", []) if i not in gone]
    out["fragment_ids"] = [i for i in block.get("fragment_ids", []) if i not in gone]
    out["subjects"] = [subjects[n] for n in keep]
    if sources is not None:
        out["subject_ids"] = [[i for i in sources[n] if i not in gone] for n in keep]
    else:
        out.pop("subject_ids", None)
    elements = block.get("elements")
    if elements is not None:
        out["elements"] = [elements[n] for n in keep] if len(elements) == len(subjects) else []
    if "people" in block:
        named = {name for names in chapters.callers_of(out) for name in names} if out["subjects"] else set()
        out["people"] = [n for n in block["people"] if n in named]
    # title and recap were written by a model that may have read the deleted words: made again from what stays
    if out["subjects"]:
        elements = chapters.elements_of(out)
        first = out["subjects"][chapters.ranked(elements, range(len(elements)))[0]]
        out["title"] = chapters.cut(first, chapters.TITLE_CHARS)
        out["recap"] = chapters.cut(" · ".join(out["subjects"]), chapters.RECAP_CHARS)
    else:
        out["title"] = "Fragments"
        out.pop("recap", None)
    if "points" in block:
        if len(keep) != len(subjects) or not out["subjects"]:
            out["points"] = []
            if out["subjects"]:
                chapters.add_points(out, lambda *_: None)  # without the model
    return out, lost


def signature_now(db, day, evidence):
    import chapters
    return chapters.signature(chapters.load(db, day), evidence)


def was_current(db, day, stored, evidence):
    """Did the stored overview match the journal just before this deletion?"""
    import chapters
    try:
        return chapters.unchanged(stored.removesuffix("|partiel"), signature_now(db, day, evidence))
    except Exception as e:
        print(f"delete: signature not checked ({type(e).__name__})", flush=True)
        return False


# ---------- the bin ----------

def columns(db, table):
    return [r[1] for r in db.execute(f"PRAGMA table_info({table})")]


def bin_song_lines(db, batch, times):
    """The song filter's own bin could bring these sentences back: they join ours."""
    import transcribe
    names = columns(db, "song_lines")
    if not {"conversation_id", "start_ms"} <= set(names):
        return
    for cid, (start, end) in times.items():
        where = "conversation_id=? AND start_ms>=? AND start_ms<=?"
        args = (cid, start - transcribe.GAP_MS, end + transcribe.GAP_MS)
        for row in db.execute(f"SELECT * FROM song_lines WHERE {where}", args).fetchall():
            db.execute("INSERT INTO deleted_song_lines VALUES(?,?)", (batch, json.dumps(dict(zip(names, row)), ensure_ascii=False)))
        db.execute(f"DELETE FROM song_lines WHERE {where}", args)


def checked_by_song_filter(db, uid, start):
    try:
        return bool(db.execute("SELECT 1 FROM song_checked WHERE utterance_id=? AND start_ms=?", (uid, start)).fetchone())
    except sqlite3.OperationalError:
        return False


def span_end(db, start, end, going, now_ms):
    """A conversation still being transcribed goes on in the speech that waits (gaps up to GAP_MS, recorded before
    now, and before the next conversation that stays): that tail is deleted with it."""
    import transcribe
    marks = ",".join("?" * len(going))
    later = db.execute(f"SELECT MIN(start_ms) FROM conversations WHERE start_ms>? AND id NOT IN ({marks})", (end, *going)).fetchone()[0]
    for a, b in db.execute("SELECT s.start_ms, s.end_ms FROM speech s LEFT JOIN sent t ON t.path=s.path AND t.a=s.a "
                           "WHERE t.path IS NULL AND s.start_ms>=? AND s.start_ms<? ORDER BY s.start_ms", (start, now_ms)):
        if a - end > transcribe.GAP_MS or (later is not None and a >= later):
            break
        end = max(end, b)
    return end


def bin_conversation(db, batch, cid, start, end, last):
    s = db.execute("SELECT title,summary,tasks,lines,at FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
    db.execute("INSERT INTO deleted_conversations VALUES(?,?,?,?,?,?)", (cid, batch, start, end, last, json.dumps(s) if s else None))
    for row in db.execute("SELECT id,start_ms,end_ms,lang,text,uncertain,audio_path,embedding FROM utterances "
                          "WHERE conversation_id=?", (cid,)).fetchall():
        db.execute("INSERT INTO deleted_utterances VALUES(?,?,?,?,?,?,?,?,?,?)",
                   (cid, *row, int(checked_by_song_filter(db, row[0], row[1]))))
    db.execute("DELETE FROM utterances WHERE conversation_id=?", (cid,))  # the trigger empties the keyword index
    db.execute("DELETE FROM summaries WHERE conversation_id=?", (cid,))
    db.execute("UPDATE conversations SET start_ms=?, end_ms=? WHERE id=?", (GONE, GONE, cid))


# ---------- deleting ----------

def live(db, ids):
    out = {}
    for cid in ids:
        row = db.execute("SELECT start_ms,end_ms FROM conversations WHERE id=? AND start_ms>=0", (cid,)).fetchone()
        if row:
            out[cid] = row
    return out


def chosen(db, request):
    """(conversations to delete {id: (start, end)}, the blocks to remove, their conversations that no longer exist)."""
    if request[0] == "conversations":
        return live(db, request[1]), [], {}
    _, day, start = request
    row = db.execute("SELECT blocks FROM day_overview WHERE day=?", (day,)).fetchone()
    blocks = [b for b in json.loads(row[0]) if int(b["start_ms"]) == start] if row else []
    times, ghosts = {}, {}
    for b in blocks:
        found = live(db, block_ids(b))
        times.update({i: t for i, t in found.items() if refers(b, i, found)})
        # emptied by the song filter: only its bin may still hold their words
        ghosts.update({i: (int(b["start_ms"]), int(b["end_ms"])) for i in block_ids(b)
                       if not db.execute("SELECT 1 FROM conversations WHERE id=?", (i,)).fetchone()})
    return times, blocks, ghosts


def delete(request, now_ms=None):
    """`request` comes from parse(). Returns how many conversations were deleted now. Safe to repeat: the files are
    written again from the database, so a call that failed half way is repaired by the next one."""
    import reconcile
    now_ms = now_ms or int(time.time() * 1000)
    day = request[1] if request[0] == "block" else None
    db = database()
    try:
        # the activity journal is read before the write lock: it can be slow
        times = chosen(db, request)[0]
        evidence = {r[0]: reconcile.load(r[0]) for r in affected_days(db, request[0], day, times)}
        with db:
            db.execute("BEGIN IMMEDIATE")
            times, blocks, ghosts = chosen(db, request)
            if times or blocks:
                remove(db, request[0], day, times, blocks, ghosts, evidence, now_ms)
        repair(db, request, set(times))
        return len(times)
    finally:
        db.close()


def remove(db, kind, day, times, blocks, ghosts, evidence, now_ms):
    """Inside the caller's transaction."""
    import reconcile
    rows = affected_days(db, kind, day, times)
    current = {}
    for d, stored, _, _ in rows:
        if d not in evidence:
            evidence[d] = reconcile.load(d)
        current[d] = was_current(db, d, stored, evidence[d])
    starts = {cid: t[0] for cid, t in times.items()}
    tasks_of = {}
    for _, _, text, _ in rows:
        for cid in {i for b in json.loads(text) for i in block_ids(b)}:
            s = db.execute("SELECT tasks FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
            c = db.execute("SELECT start_ms FROM conversations WHERE id=?", (cid,)).fetchone()
            tasks_of[cid] = len(json.loads(s[0])) if s else 0
            if c:
                starts[cid] = c[0]

    batch = db.execute("INSERT INTO deleted_batches(at, overview) VALUES(?, '{}')", (time.time(),)).lastrowid
    ends = {cid: span_end(db, start, end, list(times), now_ms) for cid, (start, end) in times.items()}
    bin_song_lines(db, batch, {**ghosts, **times})
    for cid, (start, end) in times.items():
        bin_conversation(db, batch, cid, start, end, ends[cid])
    waiting = db.execute("SELECT s.path, s.a, s.start_ms, s.end_ms FROM speech s LEFT JOIN sent t ON t.path=s.path "
                         "AND t.a=s.a WHERE t.path IS NULL").fetchall()
    for path, a, start, end in waiting:
        cid = next((c for c, t in times.items() if t[0] < end and ends[c] > start), None)
        if cid is not None:
            mark_skipped(db, path, a, cid)

    alive = {r[0] for r in db.execute("SELECT id FROM conversations WHERE start_ms>=0")}
    history = {}
    for d, stored, text, at in rows:
        kept, lost, changed = [], False, False
        for b in json.loads(text):
            if kind == "block" and d == day and b in blocks:
                changed = True
                continue
            gone = {cid for cid in times if refers(b, cid, times)}
            if not gone:
                kept.append(b)
                continue
            changed = True
            reduced, missing = reduce_block(b, gone, alive, tasks_of, starts, current[d])
            lost = lost or missing
            if reduced:
                kept.append(reduced)
        if not changed:
            continue
        signature = stored
        if lost:
            signature = f"to-rebuild|{batch}"  # matches nothing: the night run redoes the day from what stays
        elif current[d]:  # the other blocks are still right: no reason to redo the day
            try:
                signature = signature_now(db, d, evidence[d]) + ("|partiel" if stored.endswith("|partiel") else "")
            except Exception as e:
                print(f"delete: signature not made ({type(e).__name__})", flush=True)
        after = [signature, json.dumps(kept, ensure_ascii=False)]
        if not kept and not db.execute("SELECT 1 FROM conversations WHERE start_ms>=? AND start_ms<?", journal.day_bounds(d)).fetchone():
            db.execute("DELETE FROM day_overview WHERE day=?", (d,))
            after = None
        else:
            db.execute("UPDATE day_overview SET signature=?, blocks=?, at=? WHERE day=?", (*after, time.time(), d))
        history[d] = {"before": [stored, text, at], "after": after}
    db.execute("UPDATE deleted_batches SET overview=? WHERE id=?", (json.dumps(history, ensure_ascii=False), batch))


def write_files(db, days):
    import chapters, transcribe
    for d in sorted(days):
        transcribe.write_day(db, d)
        chapters.write_overview(db, d)


def repair(db, request, deleted_now):
    """Everything derived from the database that holds text: the day files and the tasks not yet sent."""
    days, past = set(), False
    if request[0] == "block":
        days.add(request[1])
        past = bool(db.execute("SELECT 1 FROM deleted_batches").fetchone())
    for cid in set(deleted_now) | (set(request[1]) if request[0] == "conversations" else set()):
        row = db.execute("SELECT start_ms,end_ms FROM deleted_conversations WHERE id=?", (cid,)).fetchone()
        if row:
            past = True
            days.update(journal.when(ms)[:10] for ms in row)
    write_files(db, days)
    if past:
        drop_task_context()
    drop_marker_files()
    drop_recap()
    forget_people(db, set(deleted_now) | (set(request[1]) if request[0] == "conversations" else set()))
    forget_llm_cache()


def forget_llm_cache():
    """Stored model answers (llm_cache.db, and the table in people.db) may quote or paraphrase what was just deleted and
    carry no pointer to their source: after any deletion they are emptied (rebuilt later at the cost of some quota).
    Never raises."""
    try:
        import llm_cache
        n = sum(llm_cache.purge(p) for p in (journal.DATA / "llm_cache.db", journal.DATA / "people.db"))
        if n:
            print(f"delete: {n} stored model answer(s) removed", flush=True)
        return n
    except Exception as e:
        print(f"delete: ALERTE llm_cache not emptied ({type(e).__name__})", flush=True)
        return None


def forget_voice_labels(path, gone):
    """The voice-name label of a deleted sentence leaves people.db at once (voice_names.Names.on_utterance_deleted). Only when the
    voice-name tables exist (the feature was enabled): this never creates them. A failure is logged (type only), never raised."""
    import sqlite3
    if not gone:
        return 0
    try:
        probe = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
        try:
            has = probe.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='voice_name_labels'").fetchone()
        finally:
            probe.close()
        if not has:
            return 0
        import voice_names
        names = voice_names.Names(path)
        try:
            return sum(names.on_utterance_deleted(uid, start) for uid, start in gone)
        finally:
            names.close()
    except Exception as e:
        print(f"delete: ALERTE voice labels not updated ({type(e).__name__}); run deletion.py forget-people", flush=True)
        return 0


def forget_people(db, cids=None):
    """Propagate deleted conversations to this account's people.db (none, no file: nothing). `cids` None = the whole bin.
    Never raises: the journal deletion has happened and stays; a failure is logged (type only) and repaired by the next call.
    Returns the totals, or None."""
    path = journal.DATA / "people.db"
    if not path.is_file():
        return None
    try:
        if cids is None:
            cids = {r[0] for r in db.execute("SELECT id FROM deleted_conversations")}
        cids = {c for c in cids if db.execute("SELECT 1 FROM deleted_conversations WHERE id=?", (c,)).fetchone()}
        if not cids:
            return None
        import people_db
        total = {"sources": 0, "facts_deleted": 0, "labels": 0, "presence_proofs": 0, "presence": 0}
        people = people_db.PeopleDB(path)
        gone = []
        try:
            for cid in sorted(cids):
                for uid, start in db.execute("SELECT utterance_id, start_ms FROM deleted_utterances WHERE conversation_id=?", (cid,)).fetchall():
                    gone.append((uid, start))
                    for k, v in people.on_utterance_deleted(uid).items():
                        total[k] = total.get(k, 0) + v
                for k, v in people.on_conversation_deleted(cid).items():
                    total[k] = total.get(k, 0) + v
        finally:
            people.close()
        total["voice_labels"] = forget_voice_labels(path, gone)
        if any(total.values()):
            print(f"delete: people.db {total}", flush=True)
        return total
    except Exception as e:  # the journal is already cleaned; say so loudly, once, without content
        print(f"delete: ALERTE people.db not updated ({type(e).__name__}); run deletion.py forget-people", flush=True)
        return None


def drop_marker_files():
    """Tasks made from a double tap carry transcript files: those touched by a deletion are written again
    (not sent yet) or withdrawn from the queue (sent). See markers.py."""
    if not (journal.DATA / "markers.db").is_file():
        return
    import markers
    markers.forget_deleted()


def drop_recap():
    """The daily recap (recap.py) quotes the journal: items whose sources are gone leave at once. Never raises."""
    if not (journal.DATA / "recap.db").is_file():
        return
    try:
        import recap
        recap.forget()
    except Exception as e:  # every read of the recap checks again
        print(f"delete: ALERTE recap not updated ({type(e).__name__})", flush=True)


def drop_task_context():
    """A message for the external agent that has not left yet may quote what was deleted: its context is gathered
    again, from the journal as it is now."""
    if not (journal.DATA / "tasks.db").is_file():
        return
    import tasks
    db = tasks.connect()
    try:
        db.execute("BEGIN IMMEDIATE")
        done = db.execute("UPDATE tasks SET payload=NULL, attempts=0, publish_tries=0, next_try=? "
                          "WHERE state='pending' AND payload IS NOT NULL AND payload<>?", (time.time(), tasks.fallback())).rowcount
        db.execute("COMMIT")
    finally:
        db.close()
    if done:
        print(f"delete: context of {done} waiting task(s) to gather again", flush=True)
        tasks.wake.set()


# ---------- restoring ----------

def restore(batch):
    """Put one deletion back. Returns None if unknown, else (conversations, days whose overview must be rebuilt)."""
    db = database()
    try:
        rebuild, days = [], set()
        with db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT overview FROM deleted_batches WHERE id=?", (batch,)).fetchone()
            if not row:
                return None
            history = json.loads(row[0])
            conversations = db.execute("SELECT id,start_ms,end_ms,summary FROM deleted_conversations WHERE batch=?", (batch,)).fetchall()
            for cid, start, end, summary in conversations:
                if not db.execute("UPDATE conversations SET start_ms=?, end_ms=? WHERE id=?", (start, end, cid)).rowcount:
                    db.execute("INSERT INTO conversations VALUES(?,?,?)", (cid, start, end))
                db.execute("DELETE FROM deleted_conversations WHERE id=?", (cid,))  # before the summary: see the trigger
                for uid, a, b, lang, text, uncertain, audio, embedding, checked in db.execute(
                        "SELECT utterance_id,start_ms,end_ms,lang,text,uncertain,audio_path,embedding,song_checked "
                        "FROM deleted_utterances WHERE conversation_id=? ORDER BY start_ms", (cid,)).fetchall():
                    if db.execute("SELECT 1 FROM utterances WHERE id=?", (uid,)).fetchone():
                        uid = None
                    uid = db.execute("INSERT INTO utterances VALUES(?,?,?,?,?,?,?,?,?)",
                                     (uid, cid, a, b, lang, text, uncertain, audio, embedding)).lastrowid
                    if checked and columns(db, "song_checked"):
                        db.execute("INSERT OR IGNORE INTO song_checked(utterance_id, start_ms) VALUES(?,?)", (uid, a))
                db.execute("DELETE FROM deleted_utterances WHERE conversation_id=?", (cid,))
                if summary:
                    db.execute("INSERT OR REPLACE INTO summaries VALUES(?,?,?,?,?,?)", (cid, *json.loads(summary)))
                db.execute("DELETE FROM sent WHERE EXISTS(SELECT 1 FROM deleted_skipped k WHERE k.path=sent.path "
                           "AND k.a=sent.a AND k.conversation_id=?)", (cid,))  # that speech waits again
                db.execute("DELETE FROM deleted_skipped WHERE conversation_id=?", (cid,))
                days.update(journal.when(ms)[:10] for ms in (start, end))
            names = columns(db, "song_lines")
            for (line,) in db.execute("SELECT line FROM deleted_song_lines WHERE batch=?", (batch,)).fetchall():
                values = {k: v for k, v in json.loads(line).items() if k in names}
                if "id" in values and db.execute("SELECT 1 FROM song_lines WHERE id=?", (values["id"],)).fetchone():
                    del values["id"]
                if values:
                    db.execute(f"INSERT INTO song_lines({','.join(values)}) VALUES({','.join('?' * len(values))})", list(values.values()))
            db.execute("DELETE FROM deleted_song_lines WHERE batch=?", (batch,))
            for d, change in history.items():
                now = db.execute("SELECT signature,blocks FROM day_overview WHERE day=?", (d,)).fetchone()
                days.add(d)
                if (list(now) if now else None) == change["after"]:  # nothing touched it since: put it back as it was
                    db.execute("INSERT OR REPLACE INTO day_overview VALUES(?,?,?,?)", (d, *change["before"]))
                else:
                    db.execute("UPDATE day_overview SET signature=? WHERE day=?", (f"to-rebuild|restore{batch}", d))
                    rebuild.append(d)
            db.execute("DELETE FROM deleted_batches WHERE id=?", (batch,))
        write_files(db, days)
        return len(conversations), sorted(rebuild)
    finally:
        db.close()


def main():
    os.umask(0o077)
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "list":
        db = database()
        for batch, at in db.execute("SELECT id, at FROM deleted_batches ORDER BY id").fetchall():
            found = db.execute("SELECT id,start_ms FROM deleted_conversations WHERE batch=? ORDER BY start_ms", (batch,)).fetchall()
            what = f"{len(found)} conversation(s), first {journal.when(found[0][1])[:16]}" if found else "overview only"
            print(f"batch {batch}: deleted {journal.when(at * 1000)[:16]}, {what}")
    elif command == "forget-people":
        db = database()
        try:
            print(forget_people(db) or "nothing to do")
        finally:
            db.close()
    elif command == "restore" and len(sys.argv) == 3 and sys.argv[2].isdigit():
        result = restore(int(sys.argv[2]))
        if result is None:
            sys.exit("unknown batch")
        print(f"restored: {result[0]} conversation(s)")
        for d in result[1]:
            print(f"overview changed since: rebuild with chapters.py {d} (the night run does it for the last 7 days)")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
