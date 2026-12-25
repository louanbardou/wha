#!/usr/bin/env python3
"""Active probes of the external services, every few minutes (run it from your own timer). Standard library only.

Why a separate program: the health check runs without network or secrets (PrivateNetwork, keys hidden). Here only
free requests with no content leave, and only the ledger `service_ledger.json` is written (health_a6.note):
    cloudflare  GET $WHA_PUBLIC_URL            (public address end to end; 5xx or no answer = outage; off if unset)
    muse        GET http://127.0.0.1:3019/     (task queue; any HTTP answer = running)
    resend      GET https://api.resend.com/domains (no key: 401 = reachable; key validity is NOT tested)
    groq        GET .../openai/v1/models with the key (200 = ok; 401/403 = key refused; 429 = quota, noted as a block)
    claude      GET https://api.anthropic.com/ (reachable; the subscription token is NOT tested: no free call)
    calendar    sync_status.json of the Mac export: google_calendar source in error, or export older than 26 h
One failure = a "degraded" row; two in a row = "broken" (health_a6.judge). No key or content in the outputs.
Each probe is wrapped: a crashing probe counts as a failure of that service, never as a success."""
import json, os, sys, time, urllib.error, urllib.request
import datetime as dt
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import health_a6

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
LIFE = Path(os.environ.get("LIFE_DIR", "/var/lib/wha-life"))
TIMEOUT = 10
EXPORT_MAX_AGE_S = 26 * 3600
UA = "bracelet-client"
URLS = {"cloudflare": os.environ.get("WHA_PUBLIC_URL", ""), "muse": "http://127.0.0.1:3019/", "resend": "https://api.resend.com/domains",
        "claude": "https://api.anthropic.com/", "groq": "https://api.groq.com/openai/v1/models"}


def fetch(url, headers=None, timeout=TIMEOUT):
    """(HTTP code | None, headers). None: no answer (DNS, connection refused, timeout)."""
    request = urllib.request.Request(url, headers={"User-Agent": UA, **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as r:
            return r.status, r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.headers
    except Exception:
        return None, {}


def up(code):
    return code is not None and code < 500


def probe_http(name, fetcher):
    if not URLS[name]:
        return None  # no public address configured: not probed
    code, _ = fetcher(URLS[name])
    return up(code)


def probe_groq(fetcher, key_path=None):
    """(ok, blocked_until). 429: the quota is speaking; the key and the network are fine."""
    key = (key_path or DATA / "groq_key").read_text().strip()
    code, headers = fetcher(URLS["groq"], {"Authorization": "Bearer " + key})
    if code == 429:
        try:
            wait = min(float(headers.get("retry-after") or 60), 3600)
        except (TypeError, ValueError):
            wait = 60
        return None, time.time() + wait
    return code == 200, None


def probe_calendar(life=None, now=None):
    now = now or time.time()
    status = json.loads(((life or LIFE) / "sync_status.json").read_text())
    source = (status.get("sources") or {}).get("google_calendar") or {}
    finished = dt.datetime.fromisoformat(status["finished_at"]).timestamp()
    return source.get("run") == "ok" and now - finished <= EXPORT_MAX_AGE_S


def run(fetcher=fetch, now=None, data=None, life=None):
    """One pass: one note per probed service. Returns {service: True|False|None} (None: quota, neither success nor failure)."""
    data, now = Path(data or DATA), now or time.time()
    results = {}
    steps = {"cloudflare": lambda: probe_http("cloudflare", fetcher), "muse": lambda: probe_http("muse", fetcher),
             "resend": lambda: probe_http("resend", fetcher), "claude": lambda: probe_http("claude", fetcher),
             "calendar": lambda: probe_calendar(life, now), "groq": lambda: probe_groq(fetcher, data / "groq_key")}
    for name, step in steps.items():
        blocked = None
        try:
            outcome = step()
            if name == "groq":
                outcome, blocked = outcome
        except Exception:                      # missing key, unreadable file...: a failure, not silence
            outcome = False
        results[name] = outcome
        if outcome is None and name == "cloudflare":
            continue
        if outcome is None:
            health_a6.note(name, True, now=now, blocked_until=blocked, data=data, quota=True)
        else:
            health_a6.note(name, bool(outcome), now=now, data=data)
    return results


def main():
    os.umask(0o077)
    results = run()
    print(" ".join(f"{k}={'quota' if v is None else 'ok' if v else 'FAILED'}" for k, v in results.items()), flush=True)


if __name__ == "__main__":
    main()
