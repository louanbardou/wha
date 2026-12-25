#!/usr/bin/python3
"""Run every 30 minutes by com.example.wha-health, independently of the export: read the server's health over ssh,
and the Mac's own last export status, and notify new problems (once per problem per day).
  health_watch.py             check and notify
  health_watch.py --dry-run   print the problem codes, notify and write nothing
Only codes and dates are printed."""
import datetime as dt, json, os, subprocess, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import notify

OUT = Path(os.environ.get("LIFE_DIR", Path.home() / "Library/Application Support/WhaLife"))
REMOTE = "/var/lib/bracelet/health.json"
STALE_S, FUTURE_S = 20 * 60, 5 * 60   # as in health.py
LATE_CONFIRM_S = 20 * 60              # a Mac that just woke runs its missed export first
CONTINUITY_S = 75 * 60                # a longer hole between two checks means the Mac slept: start counting again
UNREACHABLE_TRIES, UNREACHABLE_S = 6, 3 * 3600
LATE_S = 21 * 3600


def parse_iso(text):
    try:
        return dt.datetime.fromisoformat(str(text).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def fetch(run=subprocess.run):
    """The server's status dict ({} if there is none yet), or None if the server cannot be reached."""
    try:
        done = run(["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", os.environ.get("LIFE_SSH_HOST", ""),
                    f"cat {REMOTE} 2>/dev/null || echo '{{}}'"], capture_output=True, text=True, timeout=90)
        if done.returncode != 0:
            return None
        value = json.loads(done.stdout)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def server_problems(status, now):
    if not status:
        return [("health_stale", "No health status on the server: the check is not installed or has never run")]
    checked = parse_iso(status.get("checked_at"))
    if checked is None or not -FUTURE_S <= now - checked <= STALE_S or not isinstance(status.get("problems"), list):
        return [("health_stale", "The server check no longer runs")]
    return [(str(p["code"]), str(p["message"])[:160]) for p in status["problems"]
            if isinstance(p, dict) and p.get("code") and p.get("message")]


def sustained(memory, name, active, now):
    """(number of checks, seconds) over which `active` has been true without a long hole."""
    old = memory.get(name)
    if not active:
        memory.pop(name, None)
        return 0, 0
    if not old or now - old["last"] > CONTINUITY_S:
        old = {"first": now, "last": now, "count": 0}
    memory[name] = {"first": old["first"], "last": now, "count": old["count"] + 1}
    return old["count"] + 1, now - old["first"]


def judge(remote, local, exporting, memory, now):
    """[(code, message)] worth announcing. remote: fetch(); local: the Mac's sync_status.json or {}."""
    found = {}
    if local.get("ok") is False:  # known here even when the server never heard of it
        found.update(notify.export_failures(local))
    tries, span = sustained(memory, "unreachable", remote is None, now)
    if tries >= UNREACHABLE_TRIES and span >= UNREACHABLE_S:
        found["server_unreachable"] = "The server has been unreachable for more than 3 h"
    if remote is not None:
        server = dict(server_problems(remote, now))
        finished = parse_iso(local.get("finished_at"))
        just_done = (local.get("ok") is True and finished is not None and now - finished < LATE_S
                     and (local.get("server_equals_mac") or {}).get("ok") is True)
        late = server.pop("export_late", None)
        count, held = sustained(memory, "late", late is not None and not exporting and not just_done, now)
        if count >= 2 and held >= LATE_CONFIRM_S:
            found["export_late"] = late
        found.update(server)
    return list(found.items())


def export_running(run=subprocess.run):
    """Seen from the process list: taking the exporter's lock here could make a starting export give up."""
    try:
        return run(["/usr/bin/pgrep", "-f", "WhaLife/app/export[.]py"], capture_output=True, timeout=20).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def read_json(path):
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def main():
    os.umask(0o077)
    notify.load_config(OUT)
    if not os.environ.get("LIFE_SSH_HOST"):
        print("LIFE_SSH_HOST is not set: no server to watch")
        return
    dry = "--dry-run" in sys.argv
    memory = read_json(OUT / "health_watch.json")
    remote = fetch()
    # taken after the answer: the export lock is held for a moment only, so a starting export is not turned away
    problems = judge(remote, read_json(OUT / "sync_status.json"), export_running(), memory, time.time())
    sent = []
    if not dry:
        sent = notify.notify_once(OUT, problems)
        temporary = OUT / "health_watch.tmp"
        temporary.write_text(json.dumps(memory))
        os.replace(temporary, OUT / "health_watch.json")
    print(f"{dt.datetime.now():%Y-%m-%d %H:%M} serveur {'injoignable' if remote is None else 'lu'} ; "
          f"problems: {', '.join(c for c, _ in problems) or 'none'}; notified: {', '.join(sent) or 'none'}", flush=True)


if __name__ == "__main__":
    main()
