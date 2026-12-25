#!/usr/bin/env python3
"""self_voice.py: who said a sentence, in terms of the USER'S OWN voice, READ ONLY.

One door: label(utterance_id, start_ms) -> "moi" | "autre" | "incertain" | None.
None means "no fingerprint, or nothing known about this sentence": every surface then behaves exactly as before
(same prompts, same text, same bytes). The label only ever comes from the database through speaker_label() 
; the words of a sentence can never produce or change one. Anything that is not exactly one of the three
words is treated as None, and so is any error (a voice problem must never break Ask, the summaries or the list).

Not to be confused with speaker_label.py, which names other people's voice groups (display only, owner account)."""
import importlib, re, sys
from pathlib import Path

LABELS = ("moi", "autre", "incertain")
_real_fn = None
_resolver = None          # a test (or the server) can install the function; None = look for agent 2's


def use(fn):
    """Install the function label(utterance_id, start_ms) (tests use a fake). use(None) goes back to the real one."""
    global _resolver
    _resolver = fn


def _real():
    """Agent 2's speaker_label, which lives in server/voicestore.py (beside server.py; pipeline/voicestore.py on the server,
    i.e. the parent of agent/). It reads $DATA/bracelet.db of the account, read only. None when not installed."""
    global _real_fn
    if _real_fn is None:
        try:
            parent = str(Path(__file__).resolve().parent.parent)
            if parent not in sys.path:
                sys.path.append(parent)          # appended, never first: nothing already importable gets shadowed
            _real_fn = getattr(importlib.import_module("voicestore"), "speaker_label", None)
        except Exception:
            _real_fn = None
    return _real_fn if callable(_real_fn) else None


def label(utterance_id, start_ms):
    fn = _resolver or _real()
    if fn is None or isinstance(utterance_id, bool) or not isinstance(utterance_id, int):
        return None
    try:
        value = fn(utterance_id, start_ms)
    except Exception:
        return None
    return value if value in LABELS else None


def label_row(db, utterance_id):
    """Same, for a sentence known by id only (the start time that keys the label is read from the journal)."""
    row = db.execute("SELECT start_ms FROM utterances WHERE id=?", (utterance_id,)).fetchone()
    return label(utterance_id, row[0]) if row else None


def annotate_rows(rows, db, key="voice"):
    """Journal tool lines (dicts with "id"): adds key = "moi"|"autre"|"incertain" to the ones that have a label.
    The key is written after the line was built from the database, so no sentence text can set it. Returns True when
    at least one line got a label. In place; nothing is written anywhere."""
    any_label = False
    for r in rows or []:
        if isinstance(r, dict) and isinstance(r.get("id"), int) and key not in r:
            try:
                value = label_row(db, r["id"])
            except Exception:
                value = None
            if value:
                r[key] = value
                any_label = True
    return any_label


def active():
    """True when this account has a way to label (a resolver is installed). Cheap: used to choose the prompt."""
    return (_resolver or _real()) is not None


def in_use(db, sample=300):
    """True when this account's recent sentences carry at least one label (a fingerprint exists and has been applied).
    Decides whether the prompts get the voice rules: with no label at all they stay byte-for-byte what they were."""
    if not active():
        return False
    try:
        rows = db.execute("SELECT id, start_ms FROM utterances ORDER BY id DESC LIMIT ?", (sample,)).fetchall()
    except Exception:
        return False
    return any(label(r[0], r[1]) for r in rows)


_FORGED = re.compile(r"\[\s*(?:moi|autre|incertain)\s*\]", re.I)


def plain(text):
    """A sentence as shown next to a mark: a typed "[moi]" inside it is removed (the mark is only ever the system's)."""
    return _FORGED.sub("", str(text))


def marked_transcript(db, cid, fallback_lines):
    """The conversation text for the summary model. (text, labelled): without any label this is EXACTLY the old text
    (one sentence per line, nothing added); with labels each sentence starts with its mark, "[moi]", « [autre] » or
    "[incertain]" (no mark for a sentence with no label)."""
    rows = db.execute("SELECT id, start_ms, text FROM utterances WHERE conversation_id=? ORDER BY start_ms", (cid,)).fetchall()
    labels = [label(r[0], r[1]) for r in rows]
    if not any(labels):
        return "\n".join(fallback_lines), False
    return "\n".join((f"[{lab}] " if lab else "") + plain(r[2]) for r, lab in zip(rows, labels)), True
