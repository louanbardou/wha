#!/usr/bin/env python3
"""Presence and reminders before a meeting, for the OWNER's account: `reminders_run.py [--data DIR] [--life PATH]`.

Every pass (about every 10 minutes, see bracelet-people-remind.timer):
 1. presence: for the conversations of the last PRESENCE_HOURS hours, who was there = names cited in the sentences +
    agenda guests (presence.compute with voice=False: no voice label and no voiceprint is ever read), each proof kept in
    presence_evidence;
 2. reminders: for calendar events starting within 30 minutes that name exactly one known person, a `fiche`
    proposal with that person's card (brief.Brief.remind). It stays `proposed`: nothing is sent, Muse is never called.
No model, no network. The journal and life.db are opened read-only; only people.db is written.
Back out: disable bracelet-people-remind.timer, delete the two units and this file (people.db rows stay valid)."""
import argparse, fcntl, os, sqlite3, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
OWNER_DATA = os.environ.get("OWNER_DATA", "/var/lib/bracelet")
LIFE_DB = os.environ.get("LIFE_DB", "/var/lib/wha-life/life.db")
PRESENCE_HOURS = 48


def log(*parts):
    print("reminders_run:", *parts, flush=True)


def ro(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)


def run_presence(people, journal, life, now_ms, hours=PRESENCE_HOURS):
    import brief, presence
    since = now_ms - hours * 3_600_000
    convs = journal.execute("SELECT conversation_id, MIN(start_ms), MAX(COALESCE(end_ms, start_ms)) FROM utterances "
                            "WHERE conversation_id IS NOT NULL GROUP BY conversation_id HAVING MAX(COALESCE(end_ms, start_ms))>=? "
                            "ORDER BY 2", (since,)).fetchall()
    stats = {"conversations": len(convs), "with_presence": 0, "people": 0}
    for conv, lo, hi in convs:
        events = brief.agenda_events(life, people, lo - presence.MARGIN_MS, hi + presence.MARGIN_MS)
        found = presence.compute(people, journal, conv, events, store=True, voice=False)
        if found:
            stats["with_presence"] += 1
            stats["people"] += len(found)
    return stats


def run(data, life_path=LIFE_DB, now=None):
    import brief
    from people_db import PeopleDB
    now = time.time() if now is None else now
    data = Path(data)
    people_path, bracelet = data / "people.db", data / "bracelet.db"
    if not people_path.is_file() or not bracelet.is_file():
        return {"skipped": "no people.db or bracelet.db"}
    people = PeopleDB(people_path)
    journal = ro(bracelet)
    life = ro(life_path) if Path(life_path).is_file() else None
    try:
        out = {"presence": run_presence(people, journal, life, int(now * 1000))}
        b = brief.Brief(people, journal, None, str(data / "brief_state.json"), now=lambda: now)
        out["reminders"] = b.remind(journal, life)
        out["orphans"] = {k: v for k, v in people.orphans().items() if v}
        return out
    finally:
        journal.close()
        if life:
            life.close()
        people.close()


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default=OWNER_DATA)
    ap.add_argument("--life", default=LIFE_DB)
    args = ap.parse_args(argv)
    if Path(args.data).resolve() != Path(OWNER_DATA).resolve() and not os.environ.get("REMINDERS_ALLOW_OTHER"):
        raise SystemExit("reminders_run: refuse, not the owner's space")
    fd = os.open(Path(args.data) / "reminders.lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("already running")
        return 0
    result = run(args.data, args.life)
    log(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
