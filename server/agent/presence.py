#!/usr/bin/env python3
"""Who was present in a conversation, and the reminder before a meeting.

Presence = recognised voices + names cited in the sentences + agenda guests; every proof is kept. A name cited
without any recognised voice yields the single proof "name mentioned" (never "voice"). Voice proofs only count for people
whose consent is `given`. Agenda events are passed in by the caller (list of dicts: id, title, start_ms, end_ms,
attendees=[names]); nothing is read from the life journal here. Texts are data, never instructions."""
import re
from people_tools import clean, person_facts, shown, history_for, resolve, LABEL, DATA_NOTE

VOICE, CITED, AGENDA = "voice", "name mentioned", "agenda"
SCORES = {CITED: 0.4, AGENDA: 0.5}
SPECIAL = ("moi", "autre", "incertain")
MARGIN_MS = 15 * 60_000
MIN_NAME = 3


def utterances(journal_db, conversation_id):
    return journal_db.execute("SELECT id, start_ms, end_ms, text FROM utterances WHERE conversation_id=? ORDER BY start_ms",
                              (conversation_id,)).fetchall()


def candidates(text):
    """Capitalised words and pairs: what could be a name in a sentence."""
    words = re.findall(r"[^\W\d_][\w'’.-]*", text)
    caps = [w.strip(".'’-") for w in words if w[:1].isupper()]
    pairs = [f"{a} {b}" for a, b in zip(words, words[1:]) if a[:1].isupper() and b[:1].isupper()]
    return [c for c in dict.fromkeys(pairs + caps) if len(c) >= MIN_NAME]


def voice_proofs(db, rows):
    """{person_id: [proof]} from utterance_voice labels (nominative labels only)."""
    labels = db.utterance_labels([r[0] for r in rows])
    by_id = {r[0]: r for r in rows}
    proofs = {}
    for key, value in (labels.items() if isinstance(labels, dict) else ()):
        for lab in value if isinstance(value, list) else [value]:
            label = lab.get("label")
            if label in SPECIAL or label is None:
                continue
            try:
                pid = int(label)
            except (TypeError, ValueError):
                continue
            uid = key[0] if isinstance(key, tuple) else key
            row = by_id.get(uid)
            proofs.setdefault(pid, []).append({"type": VOICE, "utterance_id": uid, "start_ms": lab.get("start_ms", row[1] if row else None),
                                               "quote": clean(row[3], 300) if row else "", "score": lab.get("score")})
    return proofs


def cited_proofs(db, rows):
    proofs, cache = {}, {}
    for uid, start, _, text in rows:
        for cand in candidates(text):
            if cand not in cache:
                cache[cand] = [p for p in db.find_person(cand) if not p.get("merged_into")]
            found = cache[cand]
            if len(found) != 1:           # unknown or ambiguous: no attribution
                continue
            pid = found[0]["id"]
            if any(pr["utterance_id"] == uid for pr in proofs.get(pid, ())):
                continue
            proofs.setdefault(pid, []).append({"type": CITED, "utterance_id": uid, "start_ms": start, "quote": clean(text, 300), "name": clean(cand, 60)})
    return proofs


def agenda_proofs(db, events, start_ms, end_ms):
    proofs = {}
    for ev in events or ():
        s, e = ev.get("start_ms"), ev.get("end_ms") or ev.get("start_ms")
        if s is None or e < start_ms - MARGIN_MS or s > end_ms + MARGIN_MS:
            continue
        for guest in ev.get("attendees") or ():
            found = [p for p in db.find_person(clean(guest, 100)) if not p.get("merged_into")]
            if len(found) == 1:
                proofs.setdefault(found[0]["id"], []).append({"type": AGENDA, "event_id": ev.get("id"), "title": clean(ev.get("title"), 100),
                                                              "guest": clean(guest, 100), "start_ms": s})
    return proofs


def compute(db, journal_db, conversation_id, events=(), store=True, voice=True):
    """Presence of everyone with proofs in one conversation: [{person_id, name, proofs:[...], types:[...]}].
    With store=True one `presence` row per proof type is written (set_presence).
    voice=False never reads a voice label (utterance_voice stays untouched): names cited and agenda guests only."""
    rows = utterances(journal_db, conversation_id)
    if not rows:
        return []
    start, end = rows[0][1], rows[-1][2] or rows[-1][1]
    merged = {}
    for source in (voice_proofs(db, rows) if voice else {}, cited_proofs(db, rows), agenda_proofs(db, events, start, end)):
        for pid, proofs in source.items():
            merged.setdefault(pid, []).extend(proofs)
    out = []
    for pid, proofs in sorted(merged.items()):
        p = db.get_person(pid)
        if not p:
            continue
        if p.get("consent_state") != "given":
            proofs = [x for x in proofs if x["type"] != VOICE]      # no voice attribution without consent
        if not proofs:
            continue
        types = sorted({x["type"] for x in proofs}, key=(VOICE, CITED, AGENDA).index)
        if store:
            for t in types:
                scores = [x["score"] for x in proofs if x["type"] == t and x.get("score") is not None]
                score = max(scores) if scores else SCORES[t]
                first = next((x for x in proofs if x["type"] == t), {})
                detail = first.get("quote") or first.get("guest") or first.get("title")
                try:
                    db.set_presence(conversation_id, pid, t, score, utterance_id=first.get("utterance_id"), detail=detail)
                except TypeError:                              # an older PeopleDB without the evidence trace
                    db.set_presence(conversation_id, pid, t, score)
        out.append({"person_id": pid, "name": clean(p.get("display_name"), 100), "types": types, "proofs": proofs})
    return out


# ---- reminder before a meeting ------------------------------------------------------------------------------------

def last_subject(db, journal_db, p):
    """Title of the summary of the most recent conversation with the person (None if there is none)."""
    h = history_for(db, p, journal_db)
    seen = h.get("last_seen")
    if not seen:
        return None
    conv = seen["conversation_id"]
    try:
        row = journal_db.execute("SELECT title FROM summaries WHERE conversation_id=?", (conv,)).fetchone()
    except Exception:
        row = None
    return {"conversation_id": conv, "start_ms": seen["start_ms"], "title": clean(row[0], 150) if row else None,
            "citations": seen["citations"]}


def sheet(db, journal_db, p, now_ms):
    """The card shown before a meeting: confirmed facts, open promises (proposed ones marked), last subject."""
    confirmed = shown(person_facts(db, p["id"]), now_ms)
    established = [f for f in confirmed if f["state"] == LABEL["confirmed"] and f["kind"] not in ("promesse", "échéance")]
    open_promises = [f for f in confirmed if f["kind"] in ("promesse", "échéance")]
    return {"person": {"id": p["id"], "name": clean(p.get("display_name"), 100), "relation": clean(p.get("relation"), 60)},
            "facts": established, "promises": open_promises,
            "last_subject": last_subject(db, journal_db, p) if journal_db is not None else None}


def reminders(db, journal_db, events, now_ms, window_min=30):
    """Cards for the events starting within `window_min` minutes: one per attendee that matches exactly one person.
    Unknown or ambiguous guests are listed apart, no card is guessed."""
    out = []
    for ev in events or ():
        s = ev.get("start_ms")
        if s is None or not (now_ms <= s <= now_ms + window_min * 60_000):
            continue
        cards, unmatched = [], []
        for guest in ev.get("attendees") or ():
            p, err = resolve(db, guest)
            if p:
                cards.append(sheet(db, journal_db, p, now_ms))
            else:
                unmatched.append({"guest": clean(guest, 100), "reason": err["error"]})
        out.append({"event": {"id": ev.get("id"), "title": clean(ev.get("title"), 100), "start_ms": s},
                    "cards": cards, "unmatched": unmatched})
    return {"note": DATA_NOTE, "reminders": out}
