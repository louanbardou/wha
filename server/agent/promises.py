"""Promises and deadlines (stage Q): who commits to what, for whom, by when.
A promise or a deadline is a fact of kind `promesse` / `échéance` whose `extra` holds:
  porteur       who commits: "moi", a person's name, or "inconnu"
  destinataire  for whom: "moi", a name, or "inconnu"
  date          ISO date or None
  date_kind     "citée" (the sentence itself carries a date expression) or "déduite" (the model worked it out)
Rules, decided by the code and never by the model:
  - a task said by someone else is never given to "moi": "moi" as carrier needs a reliable `moi` voice label on
    every cited sentence; otherwise the carrier is "inconnu". A first-person promise from a sentence labelled with a
    named person goes to that person; any other label gives "inconnu".
  - a date counts as "citée" only if the quote contains a date expression; otherwise it is marked "déduite".
Everything the model returns is untrusted data."""
import os, datetime as dt, re, unicodedata

KINDS = ("promesse", "échéance")
UNKNOWN = "inconnu"
ME = ("moi", "i", "me", "myself",
      *os.environ.get("WHA_USER_NAME", "").lower().split())      # the owner, as the model may name them
FIRST_PERSON = ("moi", "i", "me", "myself")
_MAX_NAME = 60

_DATE_WORDS = re.compile(
    r"(?i)\b(today|tomorrow|day after tomorrow|tonight|this (?:morning|afternoon|evening)|next week|next month|"
    r"end of (?:the )?(?:week|month|year)|monday|tuesday|wednesday|thursday|friday|saturday|sunday|"
    r"january|february|march|april|june|july|august|september|october|november|december|may \d{1,2}|\d{1,2}(?:st|nd|rd|th)? (?:of )?may|"
    r"in \d+ (?:days?|weeks?|months?|hours?)|\d{1,2} ?(?:am|pm)|\d{1,2}:\d{2}|\d{1,2}[/.-]\d{1,2}(?:[/.-]\d{2,4})?)\b")


def fold(text):
    """Lower case, no accents, no punctuation, single spaces."""
    text = unicodedata.normalize("NFKD", str(text)).casefold()
    text = "".join(c for c in text if not unicodedata.combining(c))
    return re.sub(r"[^\w]+", " ", text.replace("'", " ").replace("’", " ")).strip()


def _plain(text):
    text = unicodedata.normalize("NFKD", str(text)).casefold()
    return "".join(c for c in text if not unicodedata.combining(c)).replace("’", "'")


def _clean_name(value):
    if value is None:
        return UNKNOWN
    if not isinstance(value, str):
        return UNKNOWN
    name = " ".join(value.split())
    if not name or len(name) > _MAX_NAME or fold(name) in ("", "inconnu", "unknown", "person", "someone", "somebody", "we", "us", "you", "he", "she", "they", "him", "her", "them", "other", "autre"):
        return UNKNOWN
    return name


def _speaker_labels(labels, utterance_ids):
    """The label of each cited sentence: 'moi', 'autre', 'incertain', a person id, or None when absent."""
    out = []
    for uid in utterance_ids:
        entry = (labels or {}).get(uid)
        if isinstance(entry, dict):
            entry = entry.get("label")
        out.append(entry)
    return out


def resolve_party(raw, utterance_ids, labels, person_name=None):
    """The carrier or recipient as stored. `person_name(pid)` turns a person id label into a name."""
    name = _clean_name(raw)
    if name == UNKNOWN or fold(name) not in [fold(m) for m in ME]:
        return name                                   # a named third party, or unknown
    speakers = _speaker_labels(labels, utterance_ids)
    if speakers and all(s == "moi" for s in speakers):
        return "moi"
    if fold(name) in FIRST_PERSON and speakers and len(set(map(str, speakers))) == 1 and isinstance(speakers[0], int) and person_name:
        return _clean_name(person_name(speakers[0]))  # "I will do it", said by a named person: it is theirs
    return UNKNOWN                                     # said by someone else, or no reliable label


def resolve_carrier(raw, utterance_ids, labels, person_name=None):
    return resolve_party(raw, utterance_ids, labels, person_name)


def resolve_recipient(raw, utterance_ids, labels, person_name=None):
    """Recipient: the speaker's "moi" is not asserted without a label either, but is less harmful; same rule."""
    return resolve_party(raw, utterance_ids, labels, person_name)


def parse_date(value):
    if not isinstance(value, str):
        return None
    try:
        return dt.date.fromisoformat(value.strip()[:10])
    except ValueError:
        return None


def date_kind(quote, wanted):
    """'citée' only when the quote has a date expression; the model's word is not enough."""
    if wanted == "citée" and _DATE_WORDS.search(_plain(quote)):
        return "citée"
    return "déduite"


def build_extra(item, quote, utterance_ids, labels, person_name=None):
    """Extra fields of a promise/deadline from an already-validated model item. Returns a dict (never raises)."""
    when = parse_date(item.get("date"))
    return {
        "porteur": resolve_carrier(item.get("porteur"), utterance_ids, labels, person_name),
        "destinataire": resolve_recipient(item.get("destinataire"), utterance_ids, labels, person_name),
        "date": when.isoformat() if when else None,
        "date_kind": date_kind(quote, item.get("date_kind")) if when else None,
    }


def _entry(fact, subject):
    extra = fact.get("extra") or {}
    if isinstance(extra, str):
        try:
            import json
            extra = json.loads(extra)
        except ValueError:
            extra = {}
    return {"id": fact.get("id"), "subject": subject, "kind": fact.get("kind"), "text": fact.get("text"),
            "state": fact.get("state"), "porteur": extra.get("porteur", UNKNOWN),
            "destinataire": extra.get("destinataire", UNKNOWN), "date": extra.get("date"),
            "date_kind": extra.get("date_kind"), "sources": fact.get("sources", [])}


def all_subjects(people_db):
    """Every (type, id) holding a promise or a deadline (public PeopleDB method when present, else the read helper)."""
    if hasattr(people_db, "subjects_with_kind"):
        return list(people_db.subjects_with_kind(KINDS))
    rows = people_db._q("SELECT DISTINCT subject_type, subject_id FROM facts WHERE kind IN (?,?) ORDER BY 1, 2", KINDS)
    return [(r[0], r[1]) for r in rows]


def collect(people_db, subjects=None, states=("confirmed", "proposed")):
    """All promises and deadlines of the given subjects [(type, id)] (default: all), as entries."""
    if subjects is None:
        subjects = all_subjects(people_db)
    entries = []
    for subject_type, subject_id in subjects:
        for kind in KINDS:
            for fact in people_db.facts(subject_type, subject_id, kind=kind, states=states):
                entries.append(_entry(fact, (subject_type, subject_id)))
    return entries


def classify(entries, today):
    """{'en_retard': [...], 'a_venir': [...], 'sans_date': [...]}; sorted by date. `today` is a date."""
    late, coming, undated = [], [], []
    for entry in entries:
        when = parse_date(entry.get("date"))
        if when is None:
            undated.append(entry)
        elif when < today:
            late.append(entry)
        else:
            coming.append(entry)
    key = lambda e: (e["date"], e["id"] or 0)
    return {"en_retard": sorted(late, key=key), "a_venir": sorted(coming, key=key), "sans_date": undated}


def lists(people_db, today, subjects=None, states=("confirmed", "proposed")):
    return classify(collect(people_db, subjects, states), today)


def upcoming(people_db, today, days=None, subjects=None):
    items = lists(people_db, today, subjects)["a_venir"]
    if days is not None:
        limit = (today + dt.timedelta(days=days)).isoformat()
        items = [e for e in items if e["date"] <= limit]
    return items


def overdue(people_db, today, subjects=None):
    return lists(people_db, today, subjects)["en_retard"]
