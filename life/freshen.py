"""Before exporting: open the apps that sync, hidden and without taking focus, then wait (bounded) until their
databases stop changing. Apps are never closed. A quiet database does not prove that a sync is complete.
Uses only /usr/bin/open and /usr/bin/pgrep: no AppleScript, no extra permission."""
import glob, os, subprocess, time
from pathlib import Path

APPS = ("Mail", "Messages", "WhatsApp", "Calendar", "Notes", "Reminders")


def databases(home=None):
    home = Path(home or Path.home())
    group = home / "Library/Group Containers"
    wa = group / "group.net.whatsapp.WhatsApp.shared"
    return {
        "mail": glob.glob(str(home / "Library/Mail/V*/MailData/Envelope Index")),
        "imessage": [str(home / "Library/Messages/chat.db")],
        "whatsapp": [str(wa / "ChatStorage.sqlite"), str(wa / "CallHistory.sqlite")],
        "calendar": [str(group / "group.com.apple.calendar/Calendar.sqlitedb")],
        "notes": [str(group / "group.com.apple.notes/NoteStore.sqlite")],
        "reminders": glob.glob(str(group / "group.com.apple.reminders/Container_v1/Stores/*.sqlite")),
    }


def open_apps(apps=APPS, run=subprocess.run):
    """{app: 'already running' | 'opened' | 'not opened'}. Never raises. A running app is left alone."""
    result = {}
    for app in apps:
        try:
            if run(["/usr/bin/pgrep", "-x", app], capture_output=True, timeout=20).returncode == 0:
                result[app] = "already running"
            else:
                ok = run(["/usr/bin/open", "-g", "-j", "-a", app], capture_output=True, timeout=60).returncode == 0
                result[app] = "opened" if ok else "not opened"
        except (OSError, subprocess.SubprocessError):
            result[app] = "not opened"
    return result


def signature(paths):
    """Size and time of each database and its write-ahead log (-shm is left out: mere readers touch it)."""
    state = []
    for path in paths:
        for name in (path, path + "-wal"):
            try:
                s = os.stat(name)
                state.append((name, s.st_size, s.st_mtime_ns))
            except OSError:
                state.append((name, None, None))
    return tuple(state)


def wait_quiet(groups=None, min_wait=60, quiet=45, max_wait=240, step=5, clock=time.monotonic, sleep=time.sleep,
               read=signature):
    """Wait at least min_wait, until nothing has changed for `quiet` seconds, and never longer than max_wait."""
    groups = databases() if groups is None else groups
    start = clock()
    last = {k: read(v) for k, v in groups.items()}
    moved = {k: start for k in groups}
    changed = set()
    while True:
        sleep(step)
        now = clock()
        for key, paths in groups.items():
            state = read(paths)
            if state != last[key]:
                last[key], moved[key] = state, now
                changed.add(key)
        busy = sorted(k for k in groups if now - moved[k] < quiet)
        settled = now - start >= min_wait and not busy
        if settled or now - start >= max_wait:
            return {"waited_s": int(now - start), "settled": settled, "changed": sorted(changed),
                    "still_changing": [] if settled else busy}
