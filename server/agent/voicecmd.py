#!/usr/bin/env python3
"""voicecmd.py: voice commands of the wearer, read from the transcribed journal. SHADOW by default.

"Memo ..." marks a moment; "delete|erase the last|next N minutes", N <= 120;
"resume" stops a running "next" range. Only the wearer's voice ("moi") deletes; a doubtful voice or
transcript never does (a notice asks for confirmation). Shadow mode writes counts to voicecmd.db and changes nothing.
Two separate switches: VOICECMD_MEMO_LIVE=1 writes the marks (a doubtful voice marks too, flagged uncertain, and sends no
task to the agent); deletion needs VOICECMD_LIVE=1 AND the automatic voice gate (voicecal.py).
Nothing said inside a voice-setup reading (voice.db, table enrol) is ever a command; because the app sends that window
after the reading, a sentence is only acted on HOLD_S after it was said.
No sentence text is ever stored or printed here.

  voicecmd.py                         one pass (the timer runs this)
  voicecmd.py status                  what was heard and what it did or would do (counts)
  voicecmd.py cancel <event id>       undo a live deletion (possible for 24 h)
  voicecmd.py backtest                command matches and voice labels over the past journal (counts only)
  voicecmd.py gate                    may a voice deletion act? (computed, nothing to measure by hand)"""
import contextlib, datetime as dt, json, os, re, secrets, sqlite3, sys, time, unicodedata
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voicecal  # noqa: E402

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
PARIS = ZoneInfo("Europe/Paris")
MAX_MIN, BIN_MS, LABEL_WAIT_S, KEEP_DAYS = 120, 24 * 3600_000, 3600, 30
MARKS_DAILY = 200
HOLD_S, READ_PAD_MS = int(os.environ.get("VOICECMD_HOLD_S", 180)), 5000
WINDOW = 5000  # ids are reused after a deletion: look back this far and remember what was read
SCHEMA = """
CREATE TABLE IF NOT EXISTS state(k TEXT PRIMARY KEY, v TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY, uid INTEGER NOT NULL, start_ms INTEGER NOT NULL, kind TEXT NOT NULL,
  a_ms INTEGER, b_ms INTEGER, voice TEXT, outcome TEXT NOT NULL, live INTEGER NOT NULL, batches TEXT NOT NULL DEFAULT '[]',
  at REAL NOT NULL, UNIQUE(start_ms, kind));
CREATE TABLE IF NOT EXISTS seen(uid INTEGER NOT NULL, start_ms INTEGER NOT NULL, PRIMARY KEY(uid, start_ms));
CREATE TABLE IF NOT EXISTS waiting(start_ms INTEGER PRIMARY KEY, since REAL NOT NULL);
"""

# ---------- grammar ----------
def _numbers():
    n = {}
    en = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
    n.update({w: i + 1 for i, w in enumerate(en)})
    n.update({"hundred": 100, "a hundred and twenty": 120, "one hundred and twenty": 120})
    for base, v in (("twenty", 20), ("thirty", 30), ("forty", 40), ("fifty", 50), ("sixty", 60), ("seventy", 70), ("eighty", 80), ("ninety", 90)):
        n[base] = v
        for i in range(1, 10):
            n[f"{base} {en[i - 1]}"] = v + i
    return n


NUMBERS = _numbers()
MEMO = re.compile(r"^memo(\b|$)")
DELETE = [re.compile(p) for p in (
    r"^(?:memo )?(?:delete|erase) (?:the )?(?P<w>last|next) (?:(?P<n>[\w ]+?) )?minutes?(?: please)?$",)]
NEAR = re.compile(r"\b(delete|erase)\b.*\bminutes?\b")
RESUME = re.compile(r"^(?:memo )?resume(?: recording)?$")


def clean(text):
    t = unicodedata.normalize("NFKD", text.lower()).encode("ascii", "ignore").decode()
    return " ".join(re.sub(r"[^a-z0-9]+", " ", t).split())


def parse(text):
    """-> ("memo"|"resume"|"near",) | ("past"|"future", minutes) | None. A deletion must be the whole sentence."""
    t = clean(text)
    for rx in DELETE:
        m = rx.match(t)
        if m:
            g = m.groupdict()
            raw = (g.get("n") or "").strip()
            n = 1 if not raw else int(raw) if raw.isdigit() else NUMBERS.get(raw)
            if n:
                return ("past" if g["w"] == "last" else "future", min(n, MAX_MIN))
            return ("near",)
    if RESUME.match(t):
        return ("resume",)
    if NEAR.search(t):
        return ("near",)
    return ("memo",) if MEMO.match(t) else None


# ---------- databases (the journal and the voice labels are opened read only) ----------
def own():
    db = sqlite3.connect(DATA / "voicecmd.db", timeout=30)
    db.executescript(SCHEMA)
    return db


def ro(name):
    return sqlite3.connect(f"file:{DATA / name}?mode=ro", uri=True, timeout=30)


def get(db, k, d=None):
    r = db.execute("SELECT v FROM state WHERE k=?", (k,)).fetchone()
    return r[0] if r else d


def put(db, k, v):
    db.execute("INSERT OR REPLACE INTO state VALUES(?,?)", (k, str(v)))


def voice_of(uid, start):
    try:
        v = ro("voice.db")
        r = v.execute("SELECT label FROM labels WHERE utterance_id=? AND start_ms=?", (uid, start)).fetchone()
        v.close()
        return r[0] if r and r[0] in ("moi", "autre", "incertain") else None
    except sqlite3.Error:
        return None


def memo_live():
    return os.environ.get("VOICECMD_MEMO_LIVE") == "1"


def in_reading(start, end):
    """Said while reading the voice-setup text: never a command (a request of any status counts)."""
    try:
        v = ro("voice.db")
        try:
            return bool(v.execute("SELECT 1 FROM enrol WHERE start_ms<? AND end_ms>?",
                                  (end + READ_PAD_MS, start - READ_PAD_MS)).fetchone())
        finally:
            v.close()
    except sqlite3.OperationalError:  # no voice.db, or nobody ever read
        return False


def live_allowed():
    return os.environ.get("VOICECMD_LIVE") == "1" and voicecal.gate(DATA)["ok"]


# ---------- one pass ----------
def run_once(now_ms=None, live=None, memo=None):
    now_ms = now_ms or int(time.time() * 1000)
    live = live_allowed() if live is None else live
    memo = memo_live() if memo is None else memo
    db, j = own(), ro("bracelet.db")
    since = get(db, "since")
    top = j.execute("SELECT COALESCE(MAX(id),0) FROM utterances").fetchone()[0]
    if since is None:  # never act on what was said before this was installed
        put(db, "since", now_ms)
        db.executemany("INSERT OR IGNORE INTO seen VALUES(?,?)",
                       j.execute("SELECT id,start_ms FROM utterances WHERE id>?", (top - WINDOW,)).fetchall())
        db.commit()
        return 0
    seen, done = set(db.execute("SELECT uid,start_ms FROM seen")), 0
    rows = j.execute("SELECT id,start_ms,end_ms,text,uncertain FROM utterances WHERE id>? AND start_ms>=? ORDER BY start_ms",
                     (top - WINDOW, int(since) - 3600_000)).fetchall()
    for uid, start, end, text, doubtful in rows:
        if (uid, start) in seen:
            continue
        cmd = parse(text)
        if cmd and now_ms - end < HOLD_S * 1000:
            continue  # not marked as read: looked at again once the reading window, if any, is known
        if cmd and in_reading(start, end):
            cmd = None
        if cmd:
            voice = voice_of(uid, start)
            if voice is None:  # the label comes later: look again, do not mark as read
                db.execute("INSERT OR IGNORE INTO waiting VALUES(?,?)", (start, now_ms / 1000))
                if now_ms / 1000 - db.execute("SELECT since FROM waiting WHERE start_ms=?", (start,)).fetchone()[0] < LABEL_WAIT_S:
                    continue
            said = None
            if cmd[0] == "memo":  # the words marked: this sentence, or the next one when "Memo" was said alone
                said = (uid, start)
                if clean(text) == "memo":
                    after = j.execute("SELECT id,start_ms FROM utterances WHERE start_ms>? AND start_ms<=? ORDER BY start_ms LIMIT 1",
                                      (start, end + 15_000)).fetchone()
                    if after is None and now_ms - end < 120_000:
                        continue  # not transcribed yet: look again
                    said = after or said
            done += record(db, uid, start, end, cmd, voice, bool(doubtful), memo if cmd[0] == "memo" else live, said)
        db.execute("INSERT OR IGNORE INTO seen VALUES(?,?)", (uid, start))
    db.commit()
    j.close()
    if live:
        enforce(db, now_ms)
    db.commit()
    return done


def record(db, uid, start, end, cmd, voice, doubtful, live, said=None):
    kind, a, b = cmd[0], None, None
    if kind == "past":
        a, b = start - cmd[1] * 60_000, end
    elif kind == "future":
        a, b = start, start + cmd[1] * 60_000
    if kind == "near":
        outcome = "not a command"
    elif voice == "autre":
        outcome = "ignored (other voice)"
    elif kind == "memo" and voice in ("moi", "incertain"):
        outcome = "mark" if voice == "moi" and not doubtful else "mark (uncertain)"
    elif voice != "moi" or (doubtful and kind in ("past", "future")):
        outcome = "needs confirmation" if kind in ("past", "future") else "ignored (doubtful voice)"
    else:
        outcome = {"past": "delete", "future": "delete", "resume": "resume"}[kind]
    new = db.execute("INSERT OR IGNORE INTO events(uid,start_ms,kind,a_ms,b_ms,voice,outcome,live,at) VALUES(?,?,?,?,?,?,?,?,?)",
                     (uid, start, kind, a, b, voice, outcome, int(live), time.time())).rowcount
    if new and outcome == "resume":
        db.execute("UPDATE events SET b_ms=MIN(b_ms,?) WHERE kind='future' AND outcome='delete' AND a_ms<=? AND b_ms>?", (start, start, start))
    if new and kind == "memo" and outcome.startswith("mark") and live:
        mark(uid, start, said or (uid, start), outcome != "mark")
    return new


def mark(uid, start, said, uncertain):
    """Same store as the double tap, plus which sentence was meant (ids only, never its words). An uncertain mark is
    recorded with its task already cancelled: it shows in the day's recap, nothing leaves for the agent."""
    ident = f"{start // 1000}-{uid}"
    with contextlib.closing(sqlite3.connect(DATA / "markers.db", timeout=30)) as m, m:
        m.execute("CREATE TABLE IF NOT EXISTS memos(marker_id TEXT PRIMARY KEY, time_ms INTEGER NOT NULL, "
                  "utterance_id INTEGER NOT NULL, start_ms INTEGER NOT NULL, uncertain INTEGER NOT NULL)")
        m.execute("INSERT OR IGNORE INTO memos VALUES(?,?,?,?,?)", (ident, start, *said, int(uncertain)))
        if uncertain:  # before the marker itself, so that the Ask service never sees one without the other
            m.execute("CREATE TABLE IF NOT EXISTS jobs(marker_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, time_ms INTEGER NOT NULL, "
                      "received REAL NOT NULL, state TEXT NOT NULL, payload TEXT, refs TEXT, rev INTEGER, attempts INTEGER NOT NULL "
                      "DEFAULT 0, publish_tries INTEGER NOT NULL DEFAULT 0, next_try REAL NOT NULL, ready_at REAL, done_at REAL)")
            m.execute("INSERT OR IGNORE INTO jobs(marker_id,task_id,time_ms,received,state,next_try) VALUES(?,?,?,?,'cancelled',?)",
                      (ident, "t_" + secrets.token_hex(16), start, time.time(), time.time()))
        # the same row server.store_marker writes (written here: server.py needs the whole web service to be imported)
        m.execute("CREATE TABLE IF NOT EXISTS markers(marker_id TEXT PRIMARY KEY, time_ms INTEGER NOT NULL, received REAL NOT NULL)")
        if m.execute("SELECT COUNT(*) FROM markers WHERE received>?", (time.time() - 86400,)).fetchone()[0] < MARKS_DAILY:
            m.execute("INSERT OR IGNORE INTO markers VALUES(?,?,?)", (ident, start, time.time()))


def enforce(db, now_ms):
    """Live only: bin what lies in every deletion range (late uploads and "prochaines" included), erase after 24 h."""
    rows = db.execute("SELECT id,a_ms,b_ms,batches,at FROM events WHERE live=1 AND outcome='delete' AND at>?",
                      (now_ms / 1000 - KEEP_DAYS * 86400,)).fetchall()
    for eid, a, b, batches, at in rows:
        batches = json.loads(batches)
        new = bin_range(a, b)
        if new:
            batches += new
            db.execute("UPDATE events SET batches=? WHERE id=?", (json.dumps(batches), eid))
            db.commit()
        if now_ms - at * 1000 > BIN_MS:
            purge(a, b, batches)


def bin_range(a, b):
    """Move the sentences said in [a, b] to deletion.py's bin. A conversation that goes past the range is split first,
    so that the normal deletion (summaries, day screen, files, people) handles the part to delete."""
    import deletion
    db = deletion.database()
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            cids = [r[0] for r in db.execute("SELECT DISTINCT conversation_id FROM utterances WHERE start_ms<=? AND end_ms>=?", (b, a))]
            for cid in cids:
                for side, bound in (("end_ms<?", a), ("start_ms>?", b)):
                    ids = db.execute(f"SELECT id,start_ms,end_ms FROM utterances WHERE conversation_id=? AND {side}", (cid, bound)).fetchall()
                    if ids:
                        new = db.execute("INSERT INTO conversations(start_ms,end_ms) VALUES(?,?)",
                                         (min(r[1] for r in ids), max(r[2] for r in ids))).lastrowid
                        db.executemany("UPDATE utterances SET conversation_id=? WHERE id=?", [(new, r[0]) for r in ids])
                        db.execute("DELETE FROM summaries WHERE conversation_id=?", (cid,))
                lo, hi = db.execute("SELECT MIN(start_ms),MAX(end_ms) FROM utterances WHERE conversation_id=?", (cid,)).fetchone()
                db.execute("UPDATE conversations SET start_ms=?, end_ms=? WHERE id=?", (lo, hi, cid))
        if not cids:
            return []
        before = db.execute("SELECT COALESCE(MAX(id),0) FROM deleted_batches").fetchone()[0]
    finally:
        db.close()
    deletion.delete(("conversations", cids), now_ms=b)
    db = deletion.database()
    try:
        marks = ",".join("?" * len(cids))
        return [r[0] for r in db.execute(f"SELECT DISTINCT batch FROM deleted_conversations WHERE batch>? AND id IN ({marks})", (before, *cids))]
    finally:
        db.close()


def purge(a, b, batches):
    """Definitive: binned words, and every audio segment that touches the range (up to about 1 minute at each edge)."""
    j = sqlite3.connect(DATA / "bracelet.db", timeout=30)
    try:
        j.execute("PRAGMA secure_delete=ON")
        with j:
            for n in batches:
                j.execute("DELETE FROM deleted_utterances WHERE conversation_id IN (SELECT id FROM deleted_conversations WHERE batch=?)", (n,))
                j.execute("UPDATE deleted_conversations SET summary=NULL WHERE batch=?", (n,))
                j.execute("DELETE FROM deleted_song_lines WHERE batch=?", (n,))
                j.execute("UPDATE deleted_batches SET overview='{}' WHERE id=?", (n,))
        paths = [r[0] for r in j.execute("SELECT path FROM segments WHERE start_ms<=? AND start_ms+audio_s*1000>=?", (b, a))]
        with j:  # nothing may stay queued for transcription once its audio is gone
            j.executemany("DELETE FROM speech WHERE path=?", [(p,) for p in paths])
    finally:
        j.close()
    root = (DATA / "segments").resolve()
    for p in paths:
        f = (root / p).resolve()
        if root in f.parents:
            for x in (f, f.with_suffix(".ogg")):
                x.unlink(missing_ok=True)


def cancel(eid, now_ms=None):
    import deletion
    now_ms = now_ms or int(time.time() * 1000)
    db = own()
    r = db.execute("SELECT batches,at FROM events WHERE id=? AND outcome='delete'", (eid,)).fetchone()
    if not r or now_ms - r[1] * 1000 > BIN_MS:
        return False
    for n in reversed(json.loads(r[0])):
        deletion.restore(n)
    db.execute("UPDATE events SET outcome='cancelled' WHERE id=?", (eid,))
    db.commit()
    return True


def backtest():
    j, v = ro("bracelet.db"), ro("voice.db")
    labels = {(u, s): l for u, s, l in v.execute("SELECT utterance_id,start_ms,label FROM labels")}
    hits, sizes = {}, {}
    for uid, a, b, text in j.execute("SELECT id,start_ms,end_ms,text FROM utterances"):
        l = labels.get((uid, a), "none")
        d = "<1s" if b - a < 1000 else "1-2s" if b - a < 2000 else "2-4s" if b - a < 4000 else ">=4s"
        sizes.setdefault(d, {}).setdefault(l, 0)
        sizes[d][l] += 1
        c = parse(text)
        if c:
            hits.setdefault(c[0], {}).setdefault(l, 0)
            hits[c[0]][l] += 1
    print("command matches by voice:", json.dumps(hits))
    print("voice label by sentence length:", json.dumps(sizes))


def status():
    db, j = own(), ro("bracelet.db")
    print("marks:", "LIVE" if memo_live() else "shadow", "| deletion:", "LIVE" if live_allowed() else "shadow (nothing is deleted)")
    for eid, kind, a, b, voice, outcome, live, at in db.execute("SELECT id,kind,a_ms,b_ms,voice,outcome,live,at FROM events ORDER BY id DESC LIMIT 40"):
        line = f"{eid}: {dt.datetime.fromtimestamp(at, PARIS):%d/%m %H:%M} {kind} voice={voice} -> {outcome}{'' if live else ' (shadow)'}"
        if a is not None:
            n = j.execute("SELECT COUNT(*),COUNT(DISTINCT conversation_id) FROM utterances WHERE start_ms<=? AND end_ms>=?", (b, a)).fetchone()
            f = j.execute("SELECT COUNT(*) FROM segments WHERE start_ms<=? AND start_ms+audio_s*1000>=?", (b, a)).fetchone()[0]
            line += f"; {round((b - a) / 60000)} min, {n[0]} sentences, {n[1]} conversations, {f} audio files"
        print(line)


def main(argv):
    os.umask(0o077)
    if not argv:
        n = run_once()
        if n:
            print(f"{n} command(s) heard")
    elif argv == ["status"]:
        status()
    elif argv == ["backtest"]:
        backtest()
    elif argv[0] == "cancel" and len(argv) == 2 and argv[1].isdigit():
        print("restored" if cancel(int(argv[1])) else "unknown, or older than 24 h")
    elif argv == ["gate"]:
        print(json.dumps(voicecal.gate(DATA)))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
