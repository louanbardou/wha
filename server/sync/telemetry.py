"""Bracelet diagnostics sent by the phone, kept per account for /admin. Numbers and fixed words only: no sound, no text.
Only the fields listed here are stored; anything else is dropped."""
import json, re, time

MAX_BATCH = 200
MAX_PER_ACCOUNT = 60_000        # about six months at one record every five minutes
KEEP_DAYS = 180
UUID = re.compile(r"^[0-9A-Fa-f-]{36}$")
WORDS = {"why": {"tick", "change", "launch"},
         "link": {"ready", "away", "bluetooth_off"},
         "state": {"listening", "still", "paused", "off", "unknown"},
         "cut": {"bluetooth_off", "link_lost", "app_restarted", "phone_restarted"},
         "upload": {"ok", "unreachable", "refused_key", "disk_full", "refused"}}
FLAGS = {"usb", "charging", "full", "flash_error"}
NUMBERS = {"battery": (0, 100), "backlog_s": (0, 10**6), "speed": (0, 1000), "away_s": (0, 10**8),
           "session": (0, 2**32), "margin_db": (0, 80), "min_tenths": (0, 600),
           "saved": (0, 2**40), "silent": (0, 2**40), "mic_off": (0, 2**40), "missing": (0, 2**40), "dropped": (0, 2**40)}


def setup(c):
    c.execute("""create table if not exists telemetry(user integer not null references users(id) on delete cascade,
      id text not null, at integer not null, device text, app text, data text not null, primary key(user, id))""")
    c.execute("create index if not exists telemetry_at on telemetry(user, at)")
    c.commit()


def clean(r, now):
    """The record as it may be stored, or None."""
    if not isinstance(r, dict) or not UUID.match(str(r.get("id", ""))):
        return None
    at = r.get("at")
    if type(at) is not int or not now - KEEP_DAYS * 86400 <= at <= now + 3600:
        return None
    data = {}
    for k, allowed in WORDS.items():
        if isinstance(r.get(k), str) and r[k] in allowed:
            data[k] = r[k]
    for k in FLAGS:
        if type(r.get(k)) is bool:
            data[k] = r[k]
    for k, (lo, hi) in NUMBERS.items():
        v = r.get(k)
        if type(v) in (int, float) and lo <= v <= hi:
            data[k] = v
    return (r["id"].lower(), at, data)


def store(c, user, body, now=None):
    """- Returns: how many records of the batch are now settled (kept, or unusable and not worth sending again)."""
    now = int(now or time.time())
    records = body.get("records") if isinstance(body, dict) else None
    if not isinstance(records, list) or not 0 < len(records) <= MAX_BATCH:
        return None
    device, app = str(body.get("device", ""))[:60], str(body.get("app", ""))[:30]
    for r in records:
        row = clean(r, now)
        if row:
            c.execute("insert or ignore into telemetry values(?,?,?,?,?,?)",
                      (user, row[0], row[1], device, app, json.dumps(row[2], separators=(",", ":"))))
    c.execute("delete from telemetry where user=? and at<?", (user, now - KEEP_DAYS * 86400))
    c.execute("""delete from telemetry where user=? and id in
      (select id from telemetry where user=? order by at desc limit -1 offset ?)""", (user, user, MAX_PER_ACCOUNT))
    c.commit()
    return len(records)
