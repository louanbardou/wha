#!/usr/bin/env python3
"""speaker_label.py: adds "who said it" to the sentences a surface shows (Ask citations, reminders, brief), READ ONLY.

A cited sentence (a dict with utterance_id, start_ms, quote) gets a "speaker" field when it belongs to a voice group
(voice_clusters.db, beside the people.db that is open): the text comes from voice_names.display_label(cluster_id)
("the florist", "probably Alice", "Alice (inferred)", else "someone"). A sentence that belongs to no group (the
owner's own voice, or no voice data) gets no field. Never "unknown", never a group number or id. DISPLAY ONLY: nothing
here is read to decide an access or a sending (the field is a label; voice_names has no such function).
Only the owner's folder has a voice_clusters.db, so another account never sees a name or a group."""
import os, re, sqlite3
from pathlib import Path

FALLBACK = "someone"
KEY = "speaker"


_OUTSIDE = re.compile(r"[^\w \-'’().«»]", re.UNICODE)
MAX_CHARS, MAX_WORDS = 80, 10


def _safe(text, cid):
    """The last gate before a label reaches the model (Ask) or a screen. A name or an agenda title is outside text: only letters,
    digits-free words and a few marks pass, a label longer than a short name or role is refused (no sentence can travel as a
    label, so no instruction and no markup)."""
    text = " ".join(str(text or "").split())
    if not text or "unknown" in text.casefold() or "#" in text or re.search(r"(?<!\d)%d(?!\d)" % int(cid), text):
        return FALLBACK
    if len(text) > MAX_CHARS or len(text.split()) > MAX_WORDS or _OUTSIDE.search(text):
        return FALLBACK
    return text


class Speakers:
    """One per call: opens voice_clusters.db and people.db read-only, closes them in close()."""

    def __init__(self, people_path):
        self.people_path = str(people_path)
        self.clusters = None
        self.labels = {}                                    # cluster id -> text, for this call only
        path = Path(self.people_path).parent / "voice_clusters.db"
        try:
            if path.is_file() and Path(self.people_path).is_file():
                self.clusters = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        except sqlite3.Error:
            self.clusters = None

    def close(self):
        if self.clusters is not None:
            self.clusters.close()
            self.clusters = None

    def of(self, utterance_id, start_ms):
        """The label of the voice that said this sentence, or None when it is in no group."""
        if self.clusters is None or not isinstance(utterance_id, int) or isinstance(utterance_id, bool):
            return None
        try:
            row = self.clusters.execute("SELECT cluster_id FROM members WHERE utterance_id=? AND start_ms IS ?", (utterance_id, start_ms)).fetchone()
        except sqlite3.Error:
            return None
        if not row or row[0] is None:
            return None
        if row[0] not in self.labels:
            try:
                import voice_names
                self.labels[row[0]] = _safe(voice_names.display_label(row[0], self.people_path), row[0])
            except Exception:                               # module absent or failing: the neutral label, never an error
                self.labels[row[0]] = FALLBACK
        return self.labels[row[0]]


def annotate(value, people_path):
    """Returns `value` with a "speaker" on every cited sentence found in it (dict with utterance_id + quote). In place."""
    if not people_path or not Path(str(people_path)).parent.joinpath("voice_clusters.db").is_file():
        return value
    sp = Speakers(people_path)
    try:
        if sp.clusters is not None:
            _walk(value, sp)
    finally:
        sp.close()
    return value


def _walk(value, sp):
    if isinstance(value, dict):
        if "utterance_id" in value and "quote" in value and KEY not in value:
            label = sp.of(value.get("utterance_id"), value.get("start_ms"))
            if label:
                value[KEY] = label
        for v in list(value.values()):
            _walk(v, sp)
    elif isinstance(value, list):
        for v in value:
            _walk(v, sp)


def annotate_rows(rows, people_path, db):
    """The raw journal tools (search, get_conversation): `rows` are dicts {id, conversation_id, text, ...}. Adds "speaker" to the
    ones in a voice group, like annotate() does for cited sentences. `db` is the journal connection (read only): the start time
    that keys a sentence in the voice groups is read from it. In place; nothing is written anywhere."""
    if not people_path or not rows or not Path(str(people_path)).parent.joinpath("voice_clusters.db").is_file():
        return rows
    todo = [r for r in rows if isinstance(r, dict) and KEY not in r and isinstance(r.get("id"), int) and not isinstance(r.get("id"), bool)]
    if not todo:
        return rows
    ids = [r["id"] for r in todo]
    starts = dict(db.execute("SELECT id, start_ms FROM utterances WHERE id IN (%s)" % ",".join("?" * len(ids)), ids).fetchall())
    sp = Speakers(people_path)
    try:
        if sp.clusters is not None:
            for r in todo:
                label = sp.of(r["id"], starts.get(r["id"]))
                if label:
                    r[KEY] = label
    finally:
        sp.close()
    return rows
