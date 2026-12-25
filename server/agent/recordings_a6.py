"""Volume and recordings. A check of what really reached the server, day by day.

summary(data, now) -> dict for health.json (info.recordings), read by the existing health screen; no new route.
For each of the last `days` days (Paris date): segments received, audio (min), speech (min), bytes (.bseg + .ogg),
segments waiting for analysis or in error, gaps. A gap = time with no sound received between the end of a segment and
the start of the next, longer than GAP_MIN_S (10 min); it is information, not an outage (band charging, out of range,
night). `since_last_s`: time since the last segment. `waking_gaps`: gaps longer than WAKING_GAP_S between 08:00 and 23:00.
Only numbers and times leave here, never content. Read only (database opened `mode=ro`, files only stat-ed)."""
import datetime as dt, os, re, sqlite3, time
from pathlib import Path
from zoneinfo import ZoneInfo

PARIS = ZoneInfo("Europe/Paris")
DAYS = 7
GAP_MIN_S = 10 * 60          # below this: an ordinary break between two segments
WAKING_GAP_S = 3 * 3600      # a daytime gap over 3 h is worth a look
WAKING = (8, 23)
LISTED_GAPS = 5              # the longest, per day
NAME = re.compile(r"^rec_\d{8}_\d{6}_\d{3}(_\d+)?\.(bseg|ogg)$")


def _hhmm(t):
    return dt.datetime.fromtimestamp(t, PARIS).strftime("%H:%M")


def _day_bounds(day):
    start = dt.datetime.combine(day, dt.time(0), PARIS)
    return start.timestamp(), (start + dt.timedelta(days=1)).timestamp()


def _bytes_of(directory):
    total = 0
    try:
        entries = list(os.scandir(directory))
    except OSError:
        return 0
    for e in entries:
        if NAME.match(e.name):
            try:
                total += e.stat().st_size
            except OSError:
                pass
    return total


def gaps_of(intervals, lo, hi):
    """intervals: sorted [(start_s, end_s)]. Gaps > GAP_MIN_S between `lo` and `hi` (day bounds, or up to now)."""
    out, cursor = [], None
    for a, b in intervals:
        if cursor is not None and a - cursor > GAP_MIN_S:
            out.append((cursor, a))
        cursor = b if cursor is None else max(cursor, b)
    return out


def _waking_overlap(a, b):
    """Seconds of the gap [a, b] between 08:00 and 23:00 (Paris time), for the day of `a`."""
    day = dt.datetime.fromtimestamp(a, PARIS).date()
    lo = dt.datetime.combine(day, dt.time(WAKING[0]), PARIS).timestamp()
    hi = dt.datetime.combine(day, dt.time(WAKING[1]), PARIS).timestamp()
    return max(0.0, min(b, hi) - max(a, lo))


def summary(data, now=None, days=DAYS):
    data, now = Path(data), now or time.time()
    today = dt.datetime.fromtimestamp(now, PARIS).date()
    first = today - dt.timedelta(days=days - 1)
    lo, hi = _day_bounds(first)[0], _day_bounds(today)[1]
    db = sqlite3.connect(f"file:{data / 'bracelet.db'}?mode=ro", uri=True, timeout=20)
    try:
        rows = db.execute("SELECT start_ms, audio_s, speech_s, status FROM segments WHERE start_ms>=? AND start_ms<? ORDER BY start_ms",
                          (int(lo * 1000), int(hi * 1000))).fetchall()
    finally:
        db.close()
    per_day = {first + dt.timedelta(days=i): [] for i in range(days)}
    for start_ms, audio_s, speech_s, status in rows:
        per_day[dt.datetime.fromtimestamp(start_ms / 1000, PARIS).date()].append((start_ms / 1000, audio_s or 0.0, speech_s or 0.0, status))
    out_days, flags = [], []
    for day, items in per_day.items():
        d_lo, d_hi = _day_bounds(day)
        end = min(d_hi, now)
        # segments are laid one after the other: the end of one counts for the audio received, never past the day
        intervals = [(a, min(a + s, d_hi)) for a, s, _, _ in items]
        gaps = gaps_of(intervals, d_lo, end)
        longest = sorted(gaps, key=lambda g: g[0] - g[1])[:LISTED_GAPS]
        waking = [g for g in gaps if _waking_overlap(*g) > WAKING_GAP_S]
        entry = {"day": day.isoformat(), "segments": len(items),
                 "audio_min": round(sum(i[1] for i in items) / 60, 1), "speech_min": round(sum(i[2] for i in items) / 60, 1),
                 "bytes": _bytes_of(data / "segments" / day.strftime("%Y%m%d")),
                 "errors": sum(1 for i in items if i[3] == "error"),
                 "gaps": len(gaps), "gap_total_min": round(sum(b - a for a, b in gaps) / 60),
                 "longest_gaps": [{"from": _hhmm(a), "to": _hhmm(b), "min": round((b - a) / 60)} for a, b in sorted(longest)],
                 "first_at": _hhmm(items[0][0]) if items else None,
                 "last_at": _hhmm(intervals[-1][1]) if items else None}
        out_days.append(entry)
        if waking:
            flags.append({"day": day.isoformat(), "code": "waking_gap",
                          "gaps": [{"from": _hhmm(a), "to": _hhmm(b), "min": round((b - a) / 60)} for a, b in waking[:LISTED_GAPS]]})
    last = max((a + s for a, s, _, _ in per_day[today]), default=None)
    if last is None:
        previous = [x for x in rows]
        last = (previous[-1][0] / 1000 + (previous[-1][1] or 0)) if previous else None
    return {"days": out_days, "since_last_s": None if last is None else max(0, round(now - last)),
            "flags": flags, "gap_threshold_min": GAP_MIN_S // 60, "waking_gap_threshold_h": WAKING_GAP_S // 3600}
