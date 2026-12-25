"""Which conversations are worth showing in the app. Computed when read: nothing is written, nothing is deleted
(the text stays in the database and in Ask). The thresholds and patterns below are the only parameters."""
import re

MIN_WORDS = 8          # words in the conversation's sentences
MIN_SPEECH_S = 4.0     # seconds of speech (sum of the sentences' durations)
THIN_BELOW_WORDS = 40  # the THIN patterns only count on a transcript this short
NO_CONTENT_TITLE = "No usable content"   # the title the summary prompt asks for when there is nothing to say

# Titles / summaries written by the summary model when the transcript had nothing usable (case-insensitive).
# STRONG: the summary itself admits it found nothing usable; trusted whatever the length of the transcript.
STRONG_PATTERNS = [
    r"\bno usable content\b",
    r"\b(insufficient|inadequate|not enough|too little|no meaningful|lack of|lacking)\b.{0,20}\b(transcript|content|information|context|data|text|speech|input|audio)\b",
    r"\bconversation snippet\b",
    r"\bthe (provided|given|supplied) (content|transcript|text|input|audio|conversation)\b.{0,40}\b(too|insufficient|does not|doesn't|lacks|unclear|short|brief|contains? (only|no|nothing))\b",
    r"\b(too short|too brief|too unclear|too fragmentary|too limited|too little)\b",
    r"\b(not (enough|clear|understandable|intelligible)|nothing (meaningful|usable|clear))\b",
]
# THIN: wordings that also appear in summaries of real but messy conversations ("fragmented", "brief"...);
# only trusted on a transcript under THIN_BELOW_WORDS words.
THIN_PATTERNS = [
    r"\b(cannot|can't|unable to|impossible to|not possible to|difficult to) (determine|understand|summari[sz]e|make out|extract|identify)\b",
    r"\b(unclear|unintelligible|inaudible|incomprehensible|indistinct)\b.{0,30}\b(input|conversation|speech|audio|utterance|transcript|content|text|exchange|statement|message|snippet|fragment|recording)\b",
    r"\b(input|conversation|speech|audio|utterance|transcript|content|text|exchange|statement|message|snippet|fragment|recording)\b.{0,20}\b(unclear|unintelligible|inaudible|incomprehensible)\b",
    r"^\W*(brief|short|minimal|fragmentary|incomplete|partial|isolated|single|very short|limited)\b.{0,15}\b(utterance|exchange|exclamation|interruption|interjection|remark|comment|statement|phrase|fragment|snippet|input|speech|conversation|audio|reaction|mention|response|reply|message|word|words|sound|sounds)\b",
    r"^\W*(conversation|audio|speech|transcript|text|content)\s+(snippet|fragment|excerpt)\b",
    r"\bthe (transcript|content|text|input|audio|conversation|recording) (contains|consists of|has|includes|is|was|only)\b.{0,30}\b(only|no |nothing|too|insufficient|unclear|unintelligible|empty|silence|noise|short|brief|fragment|a few|single)\b",
    r"\b(no|without)\b.{0,12}\b(meaningful|discernible|usable|clear|substantive|identifiable|actionable|relevant|coherent)\b.{0,15}\b(content|conversation|speech|information|topic|subject|discussion|text|audio)\b",
    r"\b(only|just) (a |an |one )?(few |single |brief |short |isolated )?(words?|sounds?|noise|silence|filler|interjections?|exclamations?|greetings?|fragments?)\b",
    r"\b(background|ambient) (noise|sounds?|speech|audio|chatter)\b",
    r"^\W*(unclear|unknown|untitled|no title|n/a|none|nothing|silence|noise|empty)\W*$",
]
STRONG = [re.compile(p, re.I) for p in STRONG_PATTERNS]
THIN = [re.compile(p, re.I) for p in THIN_PATTERNS]


def words(text):
    return len(re.findall(r"\w+", text or "", re.U))


def failure_text(title, summary, n_words=0):
    """True when the model said it found nothing usable (summary or title; see STRONG and THIN above)."""
    texts = [t for t in (title or "", summary or "") if t]
    if any(p.search(t) for t in texts for p in STRONG):
        return True
    return n_words < THIN_BELOW_WORDS and any(p.search(t) for t in texts for p in THIN)


def verdict(title, summary, n_words, speech_s):
    """None when the conversation is usable, else why it is hidden: "failure" (the summary says nothing usable),
    "no_summary" (no summary and too little text) or "short" (fewer than MIN_WORDS words or MIN_SPEECH_S seconds)."""
    if failure_text(title, summary, n_words):
        return "failure"
    if n_words < MIN_WORDS or speech_s < MIN_SPEECH_S:
        return "no_summary" if not (summary or "").strip() and not (title or "").strip() else "short"
    return None  # enough text and no admission of failure; no summary yet is shown as "Summary on its way"


def stats(db, ids):
    """{conversation id: [title, summary, words, speech seconds]} straight from the tables (read only)."""
    out = {}
    for cid in ids:
        row = db.execute("SELECT title, summary FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
        n, speech = 0, 0.0
        for text, a, b in db.execute("SELECT text, start_ms, end_ms FROM utterances WHERE conversation_id=?", (cid,)):
            n += words(text)
            speech += max(0, b - a) / 1000
        out[cid] = [row[0] if row else None, row[1] if row else None, n, speech]
    return out


def hidden(db, ids):
    """{conversation id: reason} for the conversations (among ids) that must not be shown."""
    return {cid: v for cid, (t, s, w, sp) in stats(db, ids).items() if (v := verdict(t, s, w, sp))}


def trim_block(block, hide, tally=None):
    """The block of a day overview without the conversations in `hide` (a dict or set of ids), or None when nothing
    visible is left. Subjects (and their elements and points) that only come from hidden conversations go away.
    The input is not modified. `tally`, if given, counts what was removed."""
    tally = tally if tally is not None else {}
    own = list(block.get("conversation_ids", [])) + list(block.get("fragment_ids", []))
    if own and all(i in hide for i in own):
        tally["blocks"] = tally.get("blocks", 0) + 1
        tally["subjects_in_dropped_blocks"] = tally.get("subjects_in_dropped_blocks", 0) + len(block.get("subjects", []))
        tally["points_in_dropped_blocks"] = tally.get("points_in_dropped_blocks", 0) + len(block.get("points", []))
        return None
    out = dict(block)
    out["conversation_ids"] = [i for i in block.get("conversation_ids", []) if i not in hide]
    out["fragment_ids"] = [i for i in block.get("fragment_ids", []) if i not in hide]
    subjects, ids = block.get("subjects", []), block.get("subject_ids")
    if not ids or len(ids) != len(subjects) or not any(i in hide for k in ids for i in k):
        return out
    keep = [k for k, owners in enumerate(ids) if not owners or any(i not in hide for i in owners)]
    remap = {old: new for new, old in enumerate(keep)}
    tally["subjects"] = tally.get("subjects", 0) + len(subjects) - len(keep)
    out["subjects"] = [subjects[k] for k in keep]
    out["subject_ids"] = [ids[k] for k in keep]
    elements = block.get("elements")
    if elements and len(elements) == len(subjects):
        out["elements"] = [elements[k] for k in keep]
    points = []
    for p in block.get("points", []):
        left = [remap[i] for i in p.get("element_indexes", []) if i in remap]
        if not left:
            tally["points"] = tally.get("points", 0) + 1
            continue
        q = dict(p, element_indexes=sorted(left))
        if len(left) != len(p.get("element_indexes", [])):  # its text may name a dropped subject: say the first kept one
            first = out["subjects"][min(left)]
            q["text"] = first[:120] + (f" (+{len(left) - 1} autre{'s' if len(left) > 2 else ''})" if len(left) > 1 else "")
            tally["points_rewritten"] = tally.get("points_rewritten", 0) + 1
        points.append(q)
    if "points" in block:
        out["points"] = points
    return out
