"""Proof of synchronisation, in two separate statements:
 (a) server == what this Mac holds: the uploaded snapshot against the copy on the server (fingerprint.py);
 (b) what this Mac holds against its own source databases, and how recent what the Mac has received is.
Nothing here can know what is still only on the phone or in the cloud. Only counts, dates, hashes and names of
sources and error types are produced."""
import datetime as dt, glob, json, os, subprocess, time
from pathlib import Path
import fingerprint

APPLE = 978307200
LIMIT_NOTE = ("(b) only describes what this Mac has received: what is still only on the phone or in the cloud "
              "is invisible to the export.")


# ---- what each source holds on this Mac -------------------------------------------------------------------

def _one(db, sql, args=()):
    return db.execute(sql, args).fetchone()


def _unix_ms(value, offset):
    if value is None:
        return None
    value = float(value)
    if abs(value) > 1e11:  # nanoseconds
        value /= 1e9
    return int((value + offset) * 1000)


def count_newest(db, table, column, where="1", args=(), offset=APPLE, now=None):
    """(rows, newest date that is not in the future, as unix ms)."""
    limit = (now or time.time()) + 60 - offset
    newest = (f"MAX(CASE WHEN (CASE WHEN {column}>1e11 THEN {column}/1e9 ELSE {column} END) <= {limit} "
              f"THEN {column} END)")
    rows, value = _one(db, f"SELECT COUNT(*), {newest} FROM {table} WHERE {where}", args)
    return rows, _unix_ms(value, offset)


def _latest(values):
    values = [v for v in values if v is not None]
    return max(values) if values else None


def probe(label, env):
    """Cheap look at the Mac's own source. env is the export module (paths and ro()). Returns
    {rows, newest_ms (comparable with what the export reads), received_ms (how fresh the Mac is)} or None."""
    simple = {
        "calls": (env.HOME / "Library/Application Support/CallHistoryDB/CallHistory.storedata", "ZCALLRECORD", "ZDATE"),
        "whatsapp": (env.WHATSAPP / "ChatStorage.sqlite", "ZWAMESSAGE", "ZMESSAGEDATE"),
        "whatsapp_calls": (env.WHATSAPP / "CallHistory.sqlite", "ZWACDCALLEVENT", "ZDATE"),
        "imessage": (env.HOME / "Library/Messages/chat.db", "message", "date"),
    }
    if label in simple:
        path, table, column = simple[label]
        rows, newest = count_newest(env.ro(path), table, column)
        return {"rows": rows, "newest_ms": newest, "received_ms": newest}
    if label == "calendar":
        db = env.ro(env.GROUP / "group.com.apple.calendar/Calendar.sqlitedb")
        rows, newest = count_newest(db, "CalendarItem", "start_date", "start_date IS NOT NULL")
        return {"rows": rows, "newest_ms": newest,
                "received_ms": count_newest(db, "CalendarItem", "last_modified")[1]}
    if label == "reminders":
        found = []
        for path in glob.glob(str(env.GROUP / "group.com.apple.reminders/Container_v1/Stores/*.sqlite")):
            db = env.ro(path)
            where = "COALESCE(ZMARKEDFORDELETION,0)=0"
            found.append(count_newest(db, "ZREMCDREMINDER", "COALESCE(ZDUEDATE,ZCREATIONDATE)", where)
                         + (count_newest(db, "ZREMCDREMINDER", "ZLASTMODIFIEDDATE")[1],))
        if not found:
            raise FileNotFoundError("reminders")
        return {"rows": sum(f[0] for f in found), "newest_ms": _latest(f[1] for f in found),
                "received_ms": _latest(f[2] for f in found)}
    if label == "notes":
        db = env.ro(env.GROUP / "group.com.apple.notes/NoteStore.sqlite")
        have = {r[1] for r in db.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
        names = [c for c in ("ZMODIFICATIONDATE3", "ZMODIFICATIONDATE1", "ZMODIFICATIONDATE", "ZMODIFICATIONDATE2") if c in have]
        column = "COALESCE(" + ",".join(f"NULLIF(o.{c},0)" for c in names) + ",NULL)"
        rows, newest = count_newest(
            db, "ZICCLOUDSYNCINGOBJECT o JOIN ZICNOTEDATA d ON d.ZNOTE=o.Z_PK", column,
            "COALESCE(o.ZISPASSWORDPROTECTED,0)=0 AND COALESCE(o.ZMARKEDFORDELETION,0)=0 AND length(d.ZDATA)>0")
        return {"rows": rows, "newest_ms": newest, "received_ms": newest}
    if label == "contacts":
        paths = glob.glob(str(env.HOME / "Library/Application Support/AddressBook/**/*.abcddb"), recursive=True)
        if not paths:
            raise FileNotFoundError("contacts")
        return {"rows": sum(_one(env.ro(p), "SELECT COUNT(*) FROM ZABCDRECORD")[0] for p in paths),
                "newest_ms": None, "received_ms": None}
    if label == "mac_usage":
        db = env.ro(env.HOME / "Library/Application Support/Knowledge/knowledgeC.db")
        marks = ",".join("?" * len(env.USAGE_STREAMS))
        rows, newest = count_newest(db, "ZOBJECT", "ZSTARTDATE", f"ZSTREAMNAME IN ({marks})", env.USAGE_STREAMS)
        return {"rows": rows, "newest_ms": newest, "received_ms": newest}
    if label == "mail":
        return probe_mail(env.HOME / "Library/Mail", env.ro)
    if label in env.FILE_SOURCES:
        files = env.FILE_SOURCES[label]()
        times = []
        for path in files:
            try:
                times.append(int(os.stat(path).st_mtime * 1000))
            except OSError:
                pass
        return {"rows": len(files), "files": set(files), "newest_ms": None, "received_ms": _latest(times)}
    return None  # google_calendar, git, browsers: measured while they are read


def probe_mail(folder, ro):
    """The .emlx files, and Mail's own index: which indexed messages have no file on disk (not downloaded)."""
    files = set(glob.glob(str(folder) + "/V*/**/*.emlx", recursive=True))
    if not files:
        raise FileNotFoundError("mail")
    out = {"rows": len(files), "files": files, "newest_ms": None, "received_ms": None}
    on_disk = {os.path.basename(f).split(".")[0] for f in files}
    indexes = glob.glob(str(folder) + "/V*/MailData/Envelope Index")
    if indexes:
        db = ro(max(indexes, key=os.path.getmtime))
        now = time.time()
        total = newest = absent = recent = 0
        for rowid, when in db.execute("SELECT ROWID,date_received FROM messages WHERE COALESCE(deleted,0)=0"):
            total += 1
            if when and when <= now + 60:
                newest = max(newest, when)
            if str(rowid) not in on_disk:
                absent += 1
                recent += bool(when and when > now - 7 * 86400)
        out.update(index_rows=total, index_without_file=absent, index_without_file_7d=recent,
                   received_ms=int(newest * 1000) or None)
    return out


# ---- verdicts ---------------------------------------------------------------------------------------------

def evaluate(run, before, after, stats, journal_count, journal_missing, unread_files=0):
    """(b) for one source. Returns (problems, warnings). A problem makes the run fail."""
    problems, warnings = [], []
    if run != "ok":
        return ["source_failed" if run == "failed" else "source_not_run"], warnings
    read = stats.get("read", 0)
    counts = [p["rows"] for p in (before, after) if p and "rows" in p]
    expected = min(counts) if counts else stats.get("expected")  # rows deleted meanwhile are not an error
    is_files = bool(before and "files" in before)
    if before is None and stats.get("expected") is None:
        warnings.append("source_not_compared")
    elif not is_files and expected is not None and read < expected:
        problems.append(f"half_read:{read}/{expected}")
    if unread_files:
        problems.append(f"files_not_read:{unread_files}")
    if before and before.get("newest_ms") is not None and (stats.get("newest_ms") or 0) < before["newest_ms"] - 1000:
        # the newest row may have been deleted while reading
        if not (after and (after.get("newest_ms") or 0) < before["newest_ms"]):
            problems.append("newest_source_item_not_read")
    if journal_missing:
        problems.append(f"missing_from_journal:{journal_missing}")
    if stats.get("errors"):
        problems.append(f"unreadable:{stats['errors']}")
    if read == 0 and journal_count > 0:
        problems.append("source_now_empty")
    if before and before.get("index_without_file"):
        warnings.append(f"mail_bodies_not_on_disk:{before['index_without_file']}(7d:{before['index_without_file_7d']})")
    return problems, warnings


BROKEN = ("source_failed", "source_now_empty", "source_not_run")


def level(entry):
    """ok | degraded | broken | not_run for one source of the status. broken: nothing usable came from it this time;
    degraded: it came, but something is missing or unchecked. 'source_not_compared' alone (nothing to compare with) is ok."""
    if entry.get("run") == "not_run":
        return "not_run"
    problems = entry.get("problems") or []
    if entry.get("run") == "failed" or any(p in BROKEN for p in problems):
        return "broken"
    if problems or [w for w in entry.get("warnings") or [] if w != "source_not_compared"]:
        return "degraded"
    return "ok"


def reasons(entry):
    """Short codes (no content) saying why a source is not ok."""
    return list(entry.get("problems") or []) + [w for w in entry.get("warnings") or [] if w != "source_not_compared"] \
        + ([f"error:{entry['error_type']}"] if entry.get("error_type") else [])


def compare(local, remote, ignore_file=False):
    """(a): {source: 'match' | 'mismatch'} between two fingerprints. ignore_file: the server applied batches, so its file
    is not byte for byte the Mac's; every source and the people are still compared by hash."""
    out = {}
    for label in set(local["sources"]) | set(remote["sources"]):
        out[label] = "match" if local["sources"].get(label) == remote["sources"].get(label) else "mismatch"
    out["(people)"] = "match" if local["people"] == remote["people"] else "mismatch"
    same = local["file_sha256"] == remote["file_sha256"] and local["size"] == remote["size"]
    out["(file)"] = "match" if same or ignore_file else "mismatch"
    return out


def remote_fingerprint(path, now_ms, host=None, run=subprocess.run, sleep=time.sleep):
    """Read-only on the server: this module's own source is piped to its python3."""
    host = host or os.environ.get("LIFE_SSH_HOST", "")
    if not host:
        return None, "not_configured"
    code = Path(fingerprint.__file__).read_text()
    error = "unknown"
    for attempt in range(3):
        try:
            done = run(["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", host,
                        f"python3 -I - {path} {int(now_ms)}"], input=code, capture_output=True, text=True, timeout=600)
            if done.returncode == 0:
                return json.loads(done.stdout), None
            error = f"ssh_exit_{done.returncode}"
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            error = type(e).__name__
        if attempt < 2:
            sleep(30)
    return None, error


# ---- report -----------------------------------------------------------------------------------------------

def day(ms):
    return dt.datetime.fromtimestamp(ms / 1000).strftime("%Y-%m-%d %H:%M") if ms else "-"


def table(status):
    head = ("source", "read", "on the Mac", "Mac received up to", "journal", "newest", "server", "Mac check")
    rows = [head]
    for label, s in status["sources"].items():
        verdict = "not run" if s.get("run") == "not_run" else "FAILED" if s["problems"] else "not compared" if "source_not_compared" in s["warnings"] else "ok"
        rows.append((label, str(s.get("read", "-")), str(s["mac_rows"] if s.get("mac_rows") is not None else "-"), day(s.get("mac_received_ms")),
                     str(s.get("journal_count", "-")), day(s.get("journal_newest_ms")), s["server"], verdict))
    width = [max(len(r[i]) for r in rows) for i in range(len(head))]
    lines = ["  ".join(c.ljust(w) for c, w in zip(r, width)).rstrip() for r in rows]
    for label, s in status["sources"].items():
        notes = s["problems"] + s["warnings"] + [f"{k}={s[k]}" for k in ("skipped_no_content", "merged_duplicates", "arrived_since") if s.get(k)]
        if notes:
            lines.append(f"  {label}: {', '.join(notes)}")
    return "\n".join(lines)


def write_status(path, status):
    path = Path(path)
    temporary = path.with_suffix(".tmp")
    with open(os.open(str(temporary), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(status, f, indent=1, sort_keys=False)
    os.chmod(str(temporary), 0o600)
    os.replace(str(temporary), str(path))
