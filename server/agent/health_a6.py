#!/usr/bin/env python3
"""Outages and quotas table. One row per external service and per processing stage.

Each row: state (ok / degraded / broken), last success, remaining quota, next attempt, since when.
Standard library only. No network call: the collectors read state files, databases opened read only and
`systemctl`. health.py calls `check()`.
    health_a6.py             collect, judge, write $DATA/health_a6.json
    health_a6.py --dry-run   write nothing

What the services write: `note(service, ok, ...)` updates the ledger $DATA/service_ledger.json
(last success, last failure, consecutive failures, quota, resume time). Spotify has its own state file
($LIFE_DIR/spotify_state.json); without it the journal is read back over 24 h using the date of each line,
never only the last 30 minutes.

A block is remembered until its resume time: it stays visible even if the journal is quiet (few requests
during a block mean few log lines). Silence is not an outage: no speech, no music and no task are normal.
Only states, counters, dates and service names leave here, never any content."""
import datetime as dt, json, os, re, sqlite3, subprocess, sys, time
from pathlib import Path
from zoneinfo import ZoneInfo

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
LIFE = Path(os.environ.get("LIFE_DIR", "/var/lib/wha-life"))
PARIS = ZoneInfo("Europe/Paris")
STATUS, MEMORY, LEDGER = "health_a6.json", "health_a6_memory.json", "service_ledger.json"
SPOTIFY_STATE = "spotify_state.json"
MINUTE, HOUR = 60, 3600

OK, DEGRADED, BROKEN = "ok", "degraded", "broken"
SERVICES = {"spotify": "Spotify", "groq": "Groq", "claude": "Claude", "calendar": "Agenda Google",
            "cloudflare": "Cloudflare", "muse": "Muse", "resend": "Resend"}
STAGES = {"voice": "Voice", "enrich": "Enrichment", "brief": "Brief", "overview": "Day summaries"}
LABELS = {**SERVICES, **STAGES}

SPOTIFY_EVERY_S = 15 * MINUTE   # the collector polls every 10 s: a quarter hour without success, outside a block, is an outage
FAILURES_BROKEN = 2             # consecutive failures (ledger) before "broken"; one = "degraded"
LOW_QUOTA = 0.05                # under 5 % of quota: degraded (when the ceiling is known)
JOURNAL_WINDOW = "-24h"
BLOCK_LINE = "Spotify blocked (quota), next attempt around"


def iso(t):
    return None if t is None else dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def when(t):
    return dt.datetime.fromtimestamp(t, PARIS).strftime("%m/%d at %H:%M")


# ---- fichiers ----------------------------------------------------------------------------------------------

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


def note(service, ok, *, now=None, quota_remaining=None, quota_limit=None, quota_reset=None,
         blocked_until=None, data=None, quota=False):
    """Called by a service after each attempt. Keeps no error message and no content.
    quota=True: the attempt did not happen (provider quota or shared margin): only the block is noted, neither success
    nor failure, so the row is "degraded" until the resume time and never "broken" by repeated blocks."""
    data, now = data or DATA, now or time.time()
    path = data / LEDGER
    ledger = read_json(path)
    entry = ledger.get(service, {})
    if quota:
        entry["last_attempt"] = now
    elif ok:
        entry.update(last_success=now, failures_in_row=0)
        entry.pop("blocked_until", None)
    else:
        entry.update(last_failure=now, failures_in_row=int(entry.get("failures_in_row") or 0) + 1)
    for key, value in (("quota_remaining", quota_remaining), ("quota_limit", quota_limit), ("quota_reset", quota_reset)):
        if value is not None:
            entry[key] = value
    if blocked_until is not None:
        entry["blocked_until"] = blocked_until
    ledger[service] = entry
    write_json(path, ledger)


# ---- collection (everything that touches the machine) --------------------------------------------------------------

def run(command):
    done = subprocess.run(command, capture_output=True, text=True, timeout=60, env={**os.environ, "TZ": "UTC", "LC_ALL": "C.UTF-8"})
    if done.returncode:
        raise RuntimeError(f"{command[0]} exit {done.returncode}")
    return done.stdout


def open_ro(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=20)


def block_end(logged_at, hhmm):
    """Resume time announced by "next attempt around HH:MM": the first HH:MM (Paris) after the line."""
    hour, minute = map(int, hhmm.split(":"))
    start = dt.datetime.fromtimestamp(logged_at, PARIS)
    end = start.replace(hour=hour, minute=minute, second=0, microsecond=0)
    if end < start - dt.timedelta(minutes=2):  # that time has passed today: it is tomorrow (midnight crossed)
        end += dt.timedelta(days=1)
    return end.timestamp()


def spotify_block_from_journal(lines):
    """lines: output of `journalctl -o short-iso`; the last block announcement, or None."""
    last = None
    for line in lines:
        if BLOCK_LINE in line:
            m = re.match(r"(\S+)\s.*around (\d{1,2}:\d{2})\s*$", line)
            if m:
                try:
                    logged = dt.datetime.fromisoformat(m.group(1)).timestamp()
                except ValueError:
                    continue
                last = block_end(logged, m.group(2))
    return last


def spotify_journal(runner=run):
    return runner(["journalctl", "-u", "wha-spotify", "--since", JOURNAL_WINDOW, "-o", "short-iso", "--no-pager", "-q"]).splitlines()


def collect_spotify(now=None, life=None, lines=None, runner=run):
    """Persistent state first (spotify_state.json), 24 h journal as a fallback. Never only the recent lines."""
    now, life = now or time.time(), life or LIFE
    config = life / "spotify.json"
    connected = config.is_file() and "refresh_token" in config.read_text()  # only its presence is looked at
    state = read_json(life / SPOTIFY_STATE)
    blocked = state.get("blocked_until")
    if blocked is None:
        try:
            lines = spotify_journal(runner) if lines is None else lines
            blocked = spotify_block_from_journal(lines)
        except Exception:
            blocked = None
    refused = int(state.get("refused") or 0)
    return {"probe_ok": connected, "refused": refused, "blocked_until": blocked,
            "last_success": state.get("last_ok"), "last_failure": state.get("last_error_at"),
            "failures_in_row": int(state.get("failures") or 0), "expected_every_s": SPOTIFY_EVERY_S,
            "never_connected": not connected}


def collect_usage(provider, data=None):
    """Last logged call for this provider (usage.db, read only). A logged call is a success."""
    path = (data or DATA) / "usage.db"
    if not path.is_file():
        return {"last_success": None}
    db = open_ro(path)
    try:
        last = db.execute("SELECT MAX(at) FROM calls WHERE provider=?", (provider,)).fetchone()[0]
    finally:
        db.close()
    return {"last_success": last}


def collect_unit(name, runner=run):
    out = runner(["systemctl", "show", name, "-p", "LoadState", "-p", "ActiveState"])
    values = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    return {"probe_ok": values.get("LoadState") == "loaded" and values.get("ActiveState") == "active"}


def collect_ledger(service, data=None):
    entry = read_json((data or DATA) / LEDGER).get(service) or {}
    return {key: entry.get(key) for key in ("last_success", "last_failure", "failures_in_row", "quota_remaining",
                                           "quota_limit", "quota_reset", "blocked_until")}


def merge(*facts):
    out = {}
    for fact in facts:
        for key, value in fact.items():
            if value is not None or key not in out:
                out[key] = value
    # the latest of the two dates: a success logged elsewhere counts too
    return out


def collect_muse(data=None):
    path = (data or DATA) / "tasks.db"
    fact = collect_ledger("muse", data)
    if path.is_file():
        db = open_ro(path)
        try:
            row = db.execute("SELECT MAX(created) FROM tasks WHERE state='published'").fetchone()
        finally:
            db.close()
        if row and row[0] and row[0] > (fact.get("last_success") or 0):
            fact["last_success"] = row[0]
    return fact


def default_collectors(data=None, life=None, runner=run):
    """service -> function with no argument. Each may raise: the row then becomes "broken"."""
    return {
        "spotify": lambda: collect_spotify(life=life, runner=runner),
        "groq": lambda: merge(collect_usage("groq", data), collect_ledger("groq", data)),
        "claude": lambda: merge(collect_usage("claude", data), collect_ledger("claude", data)),
        "calendar": lambda: collect_ledger("calendar", data),
        "cloudflare": lambda: merge(collect_unit("cloudflared.service", runner), collect_ledger("cloudflare", data)),
        "muse": lambda: collect_muse(data),
        "resend": lambda: collect_ledger("resend", data),
        "voice": lambda: merge(collect_unit("bracelet-voice.service", runner), collect_ledger("voice", data)),
        "enrich": lambda: collect_ledger("enrich", data),
        "brief": lambda: collect_ledger("brief", data),
        # chapters.py: note("overview", not late, blocked_until=...). More than 24 h late or a quota block
        # is "degraded": the retry timer runs every 10 min, consecutive failures would say nothing more.
        "overview": lambda: {**collect_ledger("overview", data), "degraded_only": True},
    }


def collect(collectors=None):
    """A probe that cannot run is reported, never taken as good news."""
    facts = {}
    for name, function in (collectors or default_collectors()).items():
        try:
            facts[name] = function()
        except Exception as e:  # the message could quote a path or a log line: only the type is kept
            facts[name] = {"check_error": type(e).__name__}
    return facts


# ---- jugement (pur) ----------------------------------------------------------------------------------------

def judge(name, fact, memory, now):
    """(state, detail, next attempt). `memory`: this service's persistent entry, modified in place."""
    last = max(filter(None, [fact.get("last_success"), memory.get("last_success")]), default=None)
    if last:
        memory["last_success"] = last
    # an announced block stays visible until its resume time, even with no new log line
    blocked = max(filter(None, [fact.get("blocked_until"), memory.get("blocked_until")]), default=None)
    if blocked and blocked > now:
        memory["blocked_until"] = blocked
    else:
        memory.pop("blocked_until", None)
        blocked = None

    if "check_error" in fact:
        return BROKEN, "Check impossible", blocked
    if fact.get("never_connected") or (name == "spotify" and fact.get("probe_ok") is False):
        return BROKEN, "Not connected", None
    if fact.get("refused"):
        return BROKEN, "Connection refused (token to renew)", None
    if fact.get("probe_ok") is False:
        return BROKEN, "Service stopped", None
    failures = int(fact.get("failures_in_row") or 0)
    if fact.get("degraded_only") and failures and (fact.get("last_failure") or 0) >= (fact.get("last_success") or 0):
        later = f"; Groq quota until about {when(blocked)}" if blocked else ""
        return DEGRADED, f"Summary more than 24 h late{later}", blocked
    if blocked:
        return DEGRADED, f"Blocked (quota) until about {when(blocked)}", blocked
    remaining, limit, reset = fact.get("quota_remaining"), fact.get("quota_limit"), fact.get("quota_reset")
    if remaining is not None and remaining <= 0:
        return DEGRADED, "Quota used up", reset
    if fact.get("last_failure") and fact["last_failure"] >= (fact.get("last_success") or 0) and failures:
        if failures >= FAILURES_BROKEN:
            return BROKEN, f"{failures} failures in a row", None
        return DEGRADED, "Last call failed", None
    every = fact.get("expected_every_s")
    if every and last and now - last > every:
        return BROKEN, f"No success since {when(last)}", None
    if every and not last:
        if name == "spotify" and fact.get("probe_ok") and not failures and not fact.get("refused"):
            return OK, "", None  # connected, no error, no block: having no last success is not an outage
        return DEGRADED, "No known success", None
    if remaining is not None and limit and remaining / limit < LOW_QUOTA:
        return DEGRADED, "Quota almost used up", reset
    return OK, "", None


def evaluate(facts, memory, now):
    """(rows, new memory). One row per service and per stage, in a fixed order, even without a measure."""
    memory = json.loads(json.dumps(memory or {}))
    rows = []
    for name, label in LABELS.items():
        fact = facts.get(name)
        entry = memory.setdefault(name, {})
        if fact is None:
            state, detail, next_try = DEGRADED, "No measure", None  # not wired yet: visible, never "ok"
            fact = {}
        else:
            state, detail, next_try = judge(name, fact, entry, now)
        if entry.get("state") != state:
            entry["state"], entry["since"] = state, now
        rows.append({"id": name, "label": label, "kind": "service" if name in SERVICES else "etape", "state": state,
                     "detail": detail, "since": iso(entry["since"]),
                     "last_success_at": iso(entry.get("last_success")),
                     "quota_remaining": fact.get("quota_remaining"), "quota_limit": fact.get("quota_limit"),
                     "next_try_at": iso(next_try)})
    return rows, memory


def problems(rows):
    """In health.py format: [{code, message, since}], to merge into the existing report (rows not "ok")."""
    return [{"code": f"a6_{r['id']}_{'broken' if r['state'] == BROKEN else 'degraded'}",
             "message": f"{r['label']} : {r['state']}" + (f" ({r['detail']})" if r["detail"] else ""), "since": r["since"]}
            for r in rows if r["state"] != OK]


def check(data=None, now=None, collectors=None, write=True):
    data, now = data or DATA, now or time.time()
    facts = collect(collectors if collectors is not None else default_collectors(data))
    rows, memory = evaluate(facts, read_json(data / MEMORY), now)
    result = {"checked_at": iso(now), "rows": rows,
              "state": BROKEN if any(r["state"] == BROKEN for r in rows) else DEGRADED if any(r["state"] == DEGRADED for r in rows) else OK}
    if write:
        write_json(data / MEMORY, memory)
        write_json(data / STATUS, result)
    return result, facts


def main():
    os.umask(0o077)
    dry = "--dry-run" in sys.argv
    result, _ = check(write=not dry)
    if dry:
        print(json.dumps(result, ensure_ascii=False, indent=1))
    else:  # only codes in the log
        print(f"{result['state']} {' '.join(p['code'] for p in problems(result['rows']))}".strip(), flush=True)


if __name__ == "__main__":
    main()
