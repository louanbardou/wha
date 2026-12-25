#!/usr/bin/env python3
"""Recap of the current day at noon, 2 pm, 6 pm and 10 pm (Europe/Paris), retried every 5 min until it exists.
Runs `people_run.py brief` only if the current slot has no successful pass yet: brief_state.json (Paris day, `last_ms`)
only advances after a model answer or a slice with no speech. A quota block (Groq, subscription) therefore leaves the
slot open and the timer retries; once done, every trigger stops at once (no call).
Nothing else: no model here, no sending; sending validated proposals stays in people_run/brief."""
import datetime as dt, json, os, sys, time
from pathlib import Path
from zoneinfo import ZoneInfo

PARIS = ZoneInfo("Europe/Paris")
SLOTS = (12, 14, 18, 22)


def current_slot_ms(now):
    """Start (ms) of the last slot of the Paris day that has already begun, or None before noon."""
    t = dt.datetime.fromtimestamp(now, PARIS)
    started = [h for h in SLOTS if t.hour >= h]
    if not started:
        return None
    return int(t.replace(hour=max(started), minute=0, second=0, microsecond=0).timestamp() * 1000)


def slot_done(data, now):
    slot = current_slot_ms(now)
    if slot is None:
        return True
    try:
        state = json.loads((Path(data) / "brief_state.json").read_text())
    except (OSError, ValueError):
        return False
    today = dt.datetime.fromtimestamp(now, PARIS).strftime("%Y-%m-%d")
    return isinstance(state, dict) and state.get("day") == today and int(state.get("last_ms") or 0) >= slot


def main(argv=None, clock=time.time, runner=None):
    data = os.environ.get("DATA", "/var/lib/bracelet")
    now = clock()
    if slot_done(data, now):
        print("recap_slot: slot already done or not begun yet", flush=True)
        return 0
    print("recap_slot: slot open, running brief", flush=True)
    if runner is None:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import people_run as runner_module
        runner = runner_module.main
    return runner(["brief", "--data", data])


if __name__ == "__main__":
    sys.exit(main())
