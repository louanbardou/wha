#!/usr/bin/env python3
"""Health of the synchronisations, checked every few minutes by bracelet-health.timer. Stdlib only.

  health.py             collect, judge, write $DATA/health.json
  health.py --dry-run   collect and judge, write nothing, print states only
  health.py --print     what GET /bracelet/api/health answers

report() is what the Ask service serves: a status that is missing or older than 20 minutes is itself a problem.
Only states, counts, dates, unit names and source names are produced: never content, never a log line.
Silence is not a failure: no audio, no music and no task are all fine."""
import datetime as dt, json, os, re, shutil, sqlite3, subprocess, sys, time
from pathlib import Path
from zoneinfo import ZoneInfo

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
LIFE = Path(os.environ.get("LIFE_DIR", "/var/lib/wha-life"))
STATUS, MEMORY = "health.json", "health_memory.json"
PARIS = ZoneInfo("Europe/Paris")

SERVICES = ("bracelet-web", "bracelet-worker", "bracelet-transcribe", "bracelet-ask", "wha-spotify", "wha-tasks")
OPTIONAL = ("wha-songfilter",)      # watched only if its unit exists
MINUTE, HOUR = 60, 3600
STALE_S = 20 * MINUTE                 # older status: the check itself no longer runs
EXPORT_LATE_S = 21 * HOUR             # 22:00 to 18:00 is 20 h when the 03:00 run is missed, plus the run itself
SERVICE_GRACE_S = 4 * MINUTE          # two checks in a row: a restart during a deploy is not an outage
RESTARTS, RESTART_WINDOW_S = 3, HOUR  # crash loop that looks "active" most of the time
VOICE_STALL_S = 30 * MINUTE           # audio waits this long and nothing moved meanwhile
VOICE_LATE_S = 6 * HOUR               # audio waits this long, even if something moves
ERROR_WINDOW_S, ERROR_LINES = 30 * MINUTE, 3
OVERVIEW_MISSED_S = 16 * HOUR         # longest planned gap: 04:00 to 18:45
MUSE_STUCK_S = 30 * MINUTE            # three context attempts normally take far less
MIN_FREE = 5 * 1024 ** 3              # server.py refuses uploads below this
STALE_MESSAGE = "The check no longer runs"


def iso(t):
    return None if t is None else dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def when(t):
    return dt.datetime.fromtimestamp(t, PARIS).strftime("%m/%d at %H:%M")


def parse_iso(text):
    try:
        return dt.datetime.fromisoformat(str(text).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


# ---- collection (everything that touches the machine) ------------------------------------------------------

def run(command):
    done = subprocess.run(command, capture_output=True, text=True, timeout=60, env={**os.environ, "TZ": "UTC", "LC_ALL": "C.UTF-8"})
    if done.returncode:
        raise RuntimeError(f"{command[0]} exit {done.returncode}")
    return done.stdout


def unit(name, runner=run):
    out = runner(["systemctl", "show", name, "-p", "LoadState", "-p", "ActiveState", "-p", "SubState", "-p", "Result",
                  "-p", "NRestarts", "-p", "LastTriggerUSec"])
    values = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    last = None
    found = re.search(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) UTC", values.get("LastTriggerUSec", ""))
    if found:
        last = dt.datetime.fromisoformat(found.group(1) + "+00:00").timestamp()
    return {"load": values.get("LoadState"), "active": values.get("ActiveState"), "sub": values.get("SubState"),
            "result": values.get("Result"), "restarts": int(values.get("NRestarts") or 0), "last_trigger": last}


def journal_lines(name, runner=run):
    """Messages the service itself printed lately. They are only counted here, never kept or shown."""
    return runner(["journalctl", "-u", name, "--since", f"-{ERROR_WINDOW_S}s", "-o", "cat", "--no-pager", "-q"]).splitlines()


def collect_services():
    return {name: unit(name + ".service") for name in SERVICES + OPTIONAL}


def collect_overview():
    return {"timer": unit("bracelet-overview.timer"), "service": unit("bracelet-overview.service")}


def collect_export(path=None):
    status = json.loads((path or LIFE / "sync_status.json").read_text())
    if not isinstance(status, dict):
        raise ValueError("bad status")
    return status


def open_ro(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=20)


def collect_voice(data=None, now=None, lines=None):
    data, now = data or DATA, now or time.time()
    db = open_ro(data / "bracelet.db")
    try:
        rows = {p: (status, at) for p, status, at in db.execute("SELECT path,status,processed_at FROM segments")}
        try:
            since = int(json.loads((data / "transcribe.json").read_text())["enabled_since_ms"])
        except FileNotFoundError:
            since = None
        waiting, oldest, last_sent = 0, None, None
        if since is not None:
            # the same selection as transcribe.waiting_regions
            waiting, oldest = db.execute(
                "SELECT COUNT(*), MIN(g.processed_at) FROM speech s JOIN segments g ON g.path=s.path LEFT JOIN sent t "
                "ON t.path=s.path AND t.a=s.a WHERE t.path IS NULL AND g.status='vad_done' AND g.start_ms>=?", (since,)).fetchone()
            last_sent = db.execute("SELECT MAX(sent_at) FROM sent").fetchone()[0]
    finally:
        db.close()
    new, errors, last_segment = [], 0, None
    for p in (data / "segments").glob("*/*.bseg"):
        try:
            received = p.stat().st_mtime
        except FileNotFoundError:  # deleted meanwhile
            continue
        last_segment = max(last_segment or received, received)
        status = rows.get(f"{p.parent.name}/{p.name}", (None, None))[0]
        if status == "error" and now - received > VOICE_STALL_S:  # still failing after its first tries
            errors += 1
        elif status is None:
            new.append(received)
    done = [at for status, at in rows.values() if status == "vad_done" and at]
    lines = journal_lines("bracelet-transcribe") if lines is None else lines
    return {"last_segment_at": last_segment, "vad_waiting": len(new), "vad_oldest": min(new, default=None),
            "vad_last_done": max(done, default=None), "vad_errors": errors,
            "transcription_enabled": since is not None, "stt_waiting": waiting, "stt_oldest": oldest,
            "stt_last_sent": last_sent,
            "stt_error_lines": sum(line.startswith("error, retrying") for line in lines),
            "quota_wait": any(line.startswith("waiting ") and "daily quota" in line for line in lines)}


def collect_spotify(path=None, lines=None):
    path = path or LIFE / "spotify.json"
    connected = path.is_file() and "refresh_token" in path.read_text()  # only its presence is looked at
    lines = journal_lines("wha-spotify") if lines is None else lines
    errors = [line for line in lines if re.match(r"(Spotify \d{3}:|error )", line)]
    refused = [line for line in errors if line.startswith("Spotify 401:") or "invalid_grant" in line or "invalid_client" in line]
    blocked = next((line for line in reversed(lines) if "Spotify blocked (quota)" in line), None)  # few requests during a block means few log lines in the window too
    until = blocked.rsplit(" ", 1)[-1] if blocked else None
    try:  # persistent block (state file, then 24 h journal with dates): the 30 min journal window lost it mid-block
        sys.path.insert(0, str(Path(__file__).resolve().parent)); import health_a6
        epoch = health_a6.collect_spotify(life=path.parent)["blocked_until"]
        if epoch and epoch > time.time():
            until = health_a6.when(epoch)
        elif epoch is not None and not blocked:
            until = None
    except Exception:
        pass
    return {"connected": connected, "errors": len(errors), "refused": len(refused), "blocked_until": until}


def collect_muse(data=None, now=None):
    data, now = data or DATA, now or time.time()
    path = data / "tasks.db"
    if not path.is_file():
        return {"pending": 0, "stuck": 0, "oldest": None}
    db = open_ro(path)
    try:
        created = [r[0] for r in db.execute("SELECT created FROM tasks WHERE state='pending'")]
    finally:
        db.close()
    return {"pending": len(created), "stuck": sum(now - c > MUSE_STUCK_S for c in created), "oldest": min(created, default=None)}


def collect_disk():
    return {"free": shutil.disk_usage(DATA).free}


COLLECTORS = {"services": collect_services, "overview": collect_overview, "export": collect_export,
              "voice": collect_voice, "spotify": collect_spotify, "muse": collect_muse, "disk": collect_disk}


def collect(collectors=None):
    """A check that cannot run is reported, never taken for good news."""
    facts = {}
    for name, function in (collectors or COLLECTORS).items():
        try:
            facts[name] = function()
        except Exception as e:  # the message could quote a log or a path: only its type is kept
            facts[name] = {"check_error": type(e).__name__}
    return facts


# ---- judgement (pure) --------------------------------------------------------------------------------------

def export_failures(status):
    """[(code, message)] for a run that did not end well."""
    out = []
    if status.get("crashed"):
        out.append(("export_crashed", f"The Mac export crashed ({str(status['crashed'])[:40]})"))
    same = status.get("server_equals_mac") or {}
    if same.get("ok") is False:
        if not same.get("uploaded"):
            out.append(("export_upload", "The Mac export could not be sent to the server"))
        elif same.get("error"):
            out.append(("export_unverified", "The copy sent to the server could not be verified"))
        else:
            out.append(("export_mismatch", "The server copy differs from the Mac's"))
    bad = [re.sub(r"[^a-z_]", "", str(s))[:30] for s in status.get("failed_sources") or []]
    if bad:
        out.append(("export_sources", "Incomplete export: " + ", ".join(bad)))
    return out or [("export_failed", "The last Mac export failed")]


def judge_export(status, memory, now, found, info):
    if "check_error" not in status:
        finished = parse_iso(status.get("finished_at"))
        full = not status.get("partial_run")
        if status.get("ok") is True:
            if full and finished:
                memory["export_last_ok"] = max(memory.get("export_last_ok") or 0, finished)
                memory.pop("export_failure", None)
        else:
            memory["export_failure"] = export_failures(status)
        info["export"] = {"last_run_at": iso(finished), "last_run_ok": status.get("ok") is True,
                          # information only: a quiet source is normal, no alarm is raised from these dates
                          "sources": {name: iso(s["mac_received_ms"] / 1000)
                                      for name, s in (status.get("sources") or {}).items() if s.get("mac_received_ms")}}
    for code, message in memory.get("export_failure") or []:
        found[code] = (message, 0)
    last = memory.get("export_last_ok")
    info.setdefault("export", {})["last_success_at"] = iso(last)
    if now - (last or memory["first_check"]) > EXPORT_LATE_S:
        since = f"since {when(last)}" if last else "on record"
        found["export_late"] = (f"Mac export late: no success {since}", 0)


def judge_services(services, memory, now, found, info):
    restarts = memory.setdefault("restarts", {})
    for name, s in services.items():
        if s["load"] == "not-found" and name in OPTIONAL:
            continue
        if s["active"] != "active":
            found["service_down:" + name] = (f"Service stopped: {name}", SERVICE_GRACE_S)
        seen = [x for x in restarts.get(name, []) if now - x[0] <= RESTART_WINDOW_S] + [[now, s["restarts"]]]
        restarts[name] = seen
        if s["restarts"] - min(x[1] for x in seen) >= RESTARTS:
            found["service_restarting:" + name] = (f"Service in a restart loop: {name}", 0)


def judge_voice(v, now, found, info):
    info["voice"] = {"last_segment_at": iso(v["last_segment_at"]), "last_transcribed_at": iso(v["stt_last_sent"]),
                     "segments_waiting": v["vad_waiting"], "regions_waiting": v["stt_waiting"]}
    idle = lambda moved: moved is None or now - moved > VOICE_STALL_S
    if v["vad_oldest"] is not None:
        age = now - v["vad_oldest"]
        if age > VOICE_LATE_S or (age > VOICE_STALL_S and idle(v["vad_last_done"])):
            found["vad_stalled"] = (f"Audio received but not analysed ({v['vad_waiting']} segments)", 0)
    if v["transcription_enabled"] and v["stt_oldest"] is not None:
        age = now - v["stt_oldest"]
        if age > VOICE_LATE_S or (age > VOICE_STALL_S and idle(v["stt_last_sent"])):
            reason = ": daily quota reached" if v["quota_wait"] else ""
            found["transcription_stalled"] = (f"Audio received but not transcribed since {when(v['stt_oldest'])}{reason}", 0)
    if v["stt_error_lines"] >= ERROR_LINES:
        found["transcription_errors"] = ("Repeated transcription errors", 0)


def judge_overview(o, memory, now, found, info):
    timer, service = o["timer"], o["service"]
    info["overview"] = {"last_trigger_at": iso(timer["last_trigger"])}
    if timer["load"] != "loaded" or timer["active"] != "active":
        found["overview_timer_down"] = ("The summary timer is stopped", SERVICE_GRACE_S)
    elif now - (timer["last_trigger"] or memory["first_check"]) > OVERVIEW_MISSED_S:
        found["overview_missed"] = ("Summaries of past days did not start on time", 0)
    # one failure is retried 20 minutes later by systemd: report from the second one, until a run succeeds
    if service["active"] == "failed" or (service["sub"] == "auto-restart" and service["restarts"] >= 2):
        memory["overview_failed"] = True
    elif service["active"] == "inactive" and service["result"] == "success":
        memory.pop("overview_failed", None)
    if memory.get("overview_failed"):
        found["overview_failed"] = ("The last summary update failed", 0)


def judge_spotify(s, found, info):
    info["spotify"] = {"connected": s["connected"], "errors_30_min": s["errors"], "blocked_until": s.get("blocked_until")}
    if not s["connected"]:
        found["spotify_token"] = ("Spotify is no longer connected", 0)
    elif s["refused"] >= 2:
        found["spotify_token"] = ("Spotify refuses the connection (token to renew)", 0)
    elif s.get("blocked_until"):
        found["spotify_blocked"] = (f"Spotify blocked (quota) until about {s['blocked_until']}", 0)
    elif s["errors"] >= ERROR_LINES:
        found["spotify_errors"] = ("Repeated Spotify errors", 0)


def judge_muse(m, now, found, info):
    info["muse"] = {"pending": m["pending"]}
    if m["stuck"]:
        found["muse_stuck"] = (f"Agent requests accepted but not forwarded: {m['stuck']}", 0)


def judge_disk(d, found, info):
    if d["free"] < MIN_FREE:
        found["disk_full"] = ("Server disk almost full: audio is refused", 0)


CHECK_NAMES = {"services": "services", "overview": "summaries", "export": "Mac export", "voice": "voice",
               "spotify": "Spotify", "muse": "Muse", "disk": "disque"}


def evaluate(facts, memory, now, previous_info=None):
    """(report, new memory). `found` holds code -> (message, grace in seconds before it is shown)."""
    memory = json.loads(json.dumps(memory or {}))
    memory.setdefault("first_check", now)
    found, info = {}, {}
    judges = {"services": lambda f: judge_services(f, memory, now, found, info),
              "overview": lambda f: judge_overview(f, memory, now, found, info),
              "voice": lambda f: judge_voice(f, now, found, info),
              "spotify": lambda f: judge_spotify(f, found, info),
              "muse": lambda f: judge_muse(f, now, found, info),
              "disk": lambda f: judge_disk(f, found, info)}
    for name, fact in facts.items():
        failed = isinstance(fact, dict) and "check_error" in fact
        if failed:
            found["check_failed:" + name] = (f"Check impossible: {CHECK_NAMES.get(name, name)}", SERVICE_GRACE_S)
            if previous_info and name in previous_info:
                info[name] = previous_info[name]
        if name == "export":
            judge_export(fact, memory, now, found, info)  # lateness is judged even if the file cannot be read
        elif not failed:
            judges[name](fact)
    # a problem that a failed check can no longer see stays open: it has not been shown to be over
    seen = memory.get("seen", {})
    prefixes = {"services": ("service_",), "overview": ("overview_",), "voice": ("vad_", "transcription_"),
                "spotify": ("spotify_",), "muse": ("muse_",), "disk": ("disk_",)}
    for name, fact in facts.items():
        if "check_error" in fact:
            for code, entry in seen.items():
                if code.startswith(prefixes.get(name, ())) and code not in found:
                    found[code] = (entry["message"], entry["grace"])
    problems, memory["seen"] = [], {}
    for code, (message, grace) in sorted(found.items()):
        since = seen.get(code, {}).get("since", now)
        memory["seen"][code] = {"since": since, "message": message, "grace": grace}
        if now - since >= grace:
            problems.append({"code": code, "message": message, "since": iso(since)})
    report_ = {"state": "problem" if problems else "ok", "checked_at": iso(now), "problems": problems, "info": info}
    return report_, memory


# ---- files -------------------------------------------------------------------------------------------------

def read_json(path):
    try:
        value = json.loads(Path(path).read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path, value):
    temporary = Path(f"{path}.{os.getpid()}.tmp")
    with open(os.open(str(temporary), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(value, f, ensure_ascii=False, indent=1)
    os.replace(temporary, path)


def report(path=None, now=None):
    """What GET /bracelet/api/health answers. Never raises."""
    now = now or time.time()
    status = read_json(path or DATA / STATUS)
    checked = parse_iso(status.get("checked_at"))
    if checked is not None and isinstance(status.get("problems"), list) and -5 * MINUTE <= now - checked <= STALE_S:
        return status
    since = iso(checked + STALE_S) if checked is not None else None
    return {"state": "problem", "checked_at": iso(checked),
            "problems": [{"code": "health_stale", "message": STALE_MESSAGE, "since": since}],
            "info": status.get("info") or {}}


def check(data=None, now=None, collectors=None, write=True):
    data, now = data or DATA, now or time.time()
    facts = collect(collectors)
    result, memory = evaluate(facts, read_json(data / MEMORY), now, read_json(data / STATUS).get("info"))
    try:  # one row per outside service and new stage, information only (no alert)
        sys.path.insert(0, str(Path(__file__).resolve().parent)); import health_a6
        a6, _ = health_a6.check(data, now, write=write)
        result.setdefault("info", {})["services_a6"] = a6["rows"]
    except Exception as e:
        result.setdefault("info", {})["services_a6"] = f"unavailable: {e!r}"[:200]
    try:  # volume received per day, segments, gaps (information only, same screen)
        import recordings_a6
        result.setdefault("info", {})["recordings"] = recordings_a6.summary(data, now)
    except Exception as e:
        result.setdefault("info", {})["recordings"] = f"unavailable: {type(e).__name__}"
    if write:
        write_json(data / MEMORY, memory)
        write_json(data / STATUS, result)
    return result, facts


def main():
    os.umask(0o077)
    if "--print" in sys.argv:
        return print(json.dumps(report(), ensure_ascii=False, indent=1))
    dry = "--dry-run" in sys.argv
    result, facts = check(write=not dry)
    if dry:
        print(json.dumps(result, ensure_ascii=False, indent=1))
        print("checks impossible:", {k: v["check_error"] for k, v in facts.items() if "check_error" in v} or "none")
        if "services" in facts and "check_error" not in facts["services"]:
            print("units:", {k: v["active"] if v["load"] != "not-found" else "absent" for k, v in facts["services"].items()})
    else:  # codes only in the journal
        print(f"{result['state']} {' '.join(p['code'] for p in result['problems'])}".strip(), flush=True)


if __name__ == "__main__":
    main()
