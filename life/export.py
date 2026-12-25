#!/usr/bin/python3
"""Export what this Mac knows about its user into the activity journal, then send it to your server.
Photos, passwords, cookies and keys are never read. Source databases are opened read only.
  export.py                 export and upload
  export.py --no-upload
  export.py --only calls,whatsapp
  export.py --no-open                      do not open the syncing apps first
After the upload, the server copy is checked against this Mac and each source against the journal (verify.py);
the result goes to sync_status.json, here and on the server. A run that fails is announced by a Mac notification
(notify.py), except with --no-upload.
Nothing is sent unless LIFE_SSH_HOST is set. Settings come from the environment or LIFE_DIR/config.env (KEY=VALUE):
LIFE_SSH_HOST (ssh name of the server), LIFE_URL (incremental HTTPS upload), LIFE_OBSIDIAN_VAULT (notes folder),
LIFE_GIT_AUTHORS (regular expression of extra git author names or addresses that are yours).
"""
import datetime as dt, email, fcntl, glob, gzip, hashlib, html, json, os, plistlib, re, shutil, sqlite3, subprocess, sys, tempfile, time, traceback
from email import policy
from pathlib import Path
import fingerprint, freshen, notify, outbox, store, verify
from redact import redact

HOME = Path.home()
OUT = Path(os.environ.get("LIFE_DIR", HOME / "Library/Application Support/WhaLife"))
GROUP = HOME / "Library/Group Containers"
WHATSAPP = GROUP / "group.net.whatsapp.WhatsApp.shared"
notify.load_config(OUT)
VAULT = Path(os.environ["LIFE_OBSIDIAN_VAULT"]).expanduser() if os.environ.get("LIFE_OBSIDIAN_VAULT") else None
SSH_HOST = os.environ.get("LIFE_SSH_HOST", "")
GIT = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
REMOTE = "/var/lib/wha-life"
APPLE = 978307200          # seconds between 1970 and 2001
MAX_TEXT = 20000
PENDING = {}
STATS = {}                 # per source, what was really read during this run
USAGE_STREAMS = ("/app/usage", "/app/webUsage", "/app/mediaUsage", "/media/nowPlaying", "/display/isBacklit", "/notification/usage")


def stats(label):
    return STATS.setdefault(label, {"read": 0, "puts": 0, "skipped": 0, "errors": 0, "newest_ms": None, "keys": set()})


def saw(label, when_ms=None):
    """One item of the source was read (whether or not it is kept)."""
    s = stats(label)
    s["read"] += 1
    if when_ms is not None and when_ms <= time.time() * 1000 + 60000:
        s["newest_ms"] = max(s["newest_ms"] or when_ms, when_ms)


def put(db, item, label=None):
    store.put(db, item)
    s = stats(label or item["source"])
    s["puts"] += 1
    s["keys"].add(str(item["uid"]))


def apple_ms(v):
    if v is None:
        return None
    v = float(v)
    if abs(v) > 1e11:      # nanoseconds
        v /= 1e9
    return int((v + APPLE) * 1000)


def ro(path):
    if not Path(path).exists():
        raise FileNotFoundError(str(path))
    db = sqlite3.connect("file:" + str(path).replace("%", "%25").replace("?", "%3f").replace("#", "%23") + "?mode=ro", uri=True, timeout=30)
    db.row_factory = sqlite3.Row
    db.text_factory = lambda b: b.decode("utf-8", "replace")
    return db


def clip(text, limit=MAX_TEXT):
    return redact(text.strip())[:limit] if text else None


def digits(handle):
    """Comparable form of a phone number or address."""
    if not handle:
        return None
    handle = str(handle).strip()
    if "@" in handle and not handle.endswith(("@s.whatsapp.net", "@lid", "@g.us")):
        return handle.lower()
    only = re.sub(r"\D", "", handle.split("@")[0])
    return only[-9:] if len(only) >= 9 else (only or handle.lower())


class Names:
    """Phone number or address -> name, from Contacts first, then WhatsApp."""

    def __init__(self, db):
        self.db, self.known = db, {}

    def add(self, handle, name, origin):
        key = digits(handle)
        if key and name and name.strip():
            self.known.setdefault(key, name.strip())
            self.db.execute("INSERT OR IGNORE INTO people VALUES(?,?,?)", (key, name.strip(), origin))

    def of(self, handle):
        return self.known.get(digits(handle))


def contacts(db, names):
    count = 0
    for path in glob.glob(str(HOME / "Library/Application Support/AddressBook/**/*.abcddb"), recursive=True):
        src = ro(path)
        for r in src.execute("SELECT Z_PK,ZFIRSTNAME,ZLASTNAME,ZNICKNAME,ZORGANIZATION,ZJOBTITLE,ZUNIQUEID,ZBIRTHDAY FROM ZABCDRECORD"):
            saw("contacts")
            name = " ".join(x for x in (r["ZFIRSTNAME"], r["ZLASTNAME"]) if x) or r["ZORGANIZATION"]
            if not name:
                stats("contacts")["skipped"] += 1
                continue
            phones = [x[0] for x in src.execute("SELECT ZFULLNUMBER FROM ZABCDPHONENUMBER WHERE ZOWNER=?", (r["Z_PK"],)) if x[0]]
            mails = [x[0] for x in src.execute("SELECT ZADDRESS FROM ZABCDEMAILADDRESS WHERE ZOWNER=?", (r["Z_PK"],)) if x[0]]
            for h in phones + mails:
                names.add(h, name, "contacts")
            lines = [*phones, *mails, r["ZORGANIZATION"] or "", r["ZJOBTITLE"] or "", r["ZNICKNAME"] or ""]
            put(db, {"source": "contacts", "uid": r["ZUNIQUEID"] or f"{path}:{r['Z_PK']}", "kind": "contact",
                           "person": name, "title": name, "text": " · ".join(x for x in lines if x)})
            count += 1
    path = WHATSAPP / "ContactsV2.sqlite"
    if path.exists():
        for r in ro(path).execute("SELECT ZFULLNAME,ZGIVENNAME,ZBUSINESSNAME,ZPHONENUMBER,ZWHATSAPPID,ZLID FROM ZWAADDRESSBOOKCONTACT"):
            for h in (r["ZPHONENUMBER"], r["ZWHATSAPPID"], r["ZLID"]):
                names.add(h, r["ZFULLNAME"] or r["ZGIVENNAME"] or r["ZBUSINESSNAME"], "whatsapp contacts")
    return count


def lids(names):
    """WhatsApp's anonymous ids -> the contact's name."""
    pairs = {}
    path = WHATSAPP / "LID.sqlite"
    if path.exists():
        for r in ro(path).execute("SELECT ZLID,ZPHONENUMBER FROM ZWAPHONENUMBERLIDPAIR"):
            if r[0] and r[1]:
                pairs[digits(str(r[0]))] = str(r[1])
    return pairs


def wa_person(jid, names, pairs, push=None):
    """(name, handle) for a WhatsApp id."""
    if not jid:
        return push, None
    phone = pairs.get(digits(jid), jid) if jid.endswith("@lid") else jid
    return names.of(phone) or names.of(jid) or push or ("+" + phone.split("@")[0] if phone.endswith("@s.whatsapp.net") else None), digits(phone)


def calls(db, names):
    src, count = ro(HOME / "Library/Application Support/CallHistoryDB/CallHistory.storedata"), 0
    for r in src.execute("SELECT * FROM ZCALLRECORD"):
        address = r["ZADDRESS"]
        if isinstance(address, bytes):
            address = address.decode("utf-8", "replace")
        start = apple_ms(r["ZDATE"])
        saw("calls", start)
        seconds = int(r["ZDURATION"] or 0)
        direction = "sortant" if r["ZORIGINATED"] else "entrant"
        service = "FaceTime" if "FaceTime" in str(r["ZSERVICE_PROVIDER"]) else "Phone"
        who = names.of(address) or address or "inconnu"
        status = "" if seconds else " no duration" if r["ZORIGINATED"] or r["ZANSWERED"] else " missed"
        put(db, {"source": "calls", "uid": r["ZUNIQUE_ID"] or str(r["Z_PK"]), "kind": "call", "start_ms": start,
                       "end_ms": start + seconds * 1000, "person": who, "handle": digits(address), "direction": direction,
                       "title": f"{service} call {direction}{status} with {who} ({seconds // 60} min {seconds % 60} s)",
                       "text": address, "extra": {"seconds": seconds, "service": service}})
        count += 1
    return count


def whatsapp(db, names):
    src, count = ro(WHATSAPP / "ChatStorage.sqlite"), 0
    pairs = lids(names)
    push = {r[0]: r[1] for r in src.execute("SELECT ZJID,ZPUSHNAME FROM ZWAPROFILEPUSHNAME") if r[0]}
    chats = {r["Z_PK"]: r for r in src.execute("SELECT Z_PK,ZCONTACTJID,ZPARTNERNAME FROM ZWACHATSESSION")}
    members = {r["Z_PK"]: r for r in src.execute("SELECT Z_PK,ZMEMBERJID,ZCONTACTNAME,ZFIRSTNAME FROM ZWAGROUPMEMBER")}
    query = ("SELECT m.Z_PK pk,m.ZSTANZAID sid,m.ZCHATSESSION chat,m.ZGROUPMEMBER member,m.ZISFROMME mine,m.ZMESSAGEDATE date,"
             "m.ZTEXT body,m.ZMESSAGETYPE type,i.ZTITLE caption,i.ZLATITUDE lat,i.ZLONGITUDE lon,i.ZVCARDNAME card,i.ZMEDIALOCALPATH media "
             "FROM ZWAMESSAGE m LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK=m.ZMEDIAITEM")
    for r in src.execute(query):
        saw("whatsapp", apple_ms(r["date"]))
        chat = chats.get(r["chat"])
        jid = chat["ZCONTACTJID"] if chat else None
        group = bool(jid and jid.endswith("@g.us"))
        thread = (chat["ZPARTNERNAME"] if chat else None) or jid
        if r["mine"]:
            who, handle = "moi", None if group else wa_person(jid, names, pairs)[1]
        else:
            member = members.get(r["member"]) if group else None
            sender = member["ZMEMBERJID"] if member else jid
            who, handle = wa_person(sender, names, pairs, (member["ZCONTACTNAME"] or member["ZFIRSTNAME"] if member else None) or push.get(sender))
            if not group:
                who = (chat["ZPARTNERNAME"] if chat else None) or who
        parts = [r["body"], r["caption"]]  # text only: written text and captions
        text = clip("\n".join(str(p) for p in parts if p))
        if not text:
            stats("whatsapp")["skipped"] += 1
            continue
        put(db, {"source": "whatsapp", "uid": f"{jid}:{r['sid'] or r['pk']}:{r['mine']}:{int(r['date'] or 0)}", "kind": "message",
                       "start_ms": apple_ms(r["date"]), "thread": thread, "person": who, "handle": handle,
                       "direction": "sortant" if r["mine"] else "entrant", "text": text, "extra": {"group": group}})
        count += 1
    return count


def whatsapp_calls(db, names):
    src, count, pairs = ro(WHATSAPP / "CallHistory.sqlite"), 0, lids(names)
    for r in src.execute("SELECT * FROM ZWACDCALLEVENT"):
        people = []
        for p in src.execute("SELECT ZJIDSTRING FROM ZWACDCALLEVENTPARTICIPANT WHERE Z1PARTICIPANTS=?", (r["Z_PK"],)):
            who = wa_person(p[0], names, pairs)
            if who[0]:
                people.append(who)
        if not people and r["ZGROUPCALLCREATORUSERJIDSTRING"]:
            people = [wa_person(r["ZGROUPCALLCREATORUSERJIDSTRING"], names, pairs)]
        start, seconds = apple_ms(r["ZDATE"]), int(r["ZDURATION"] or 0)
        saw("whatsapp_calls", start)
        label = ", ".join(p[0] for p in people if p[0]) or "participant inconnu"
        put(db, {"source": "whatsapp_calls", "uid": r["ZCALLIDSTRING"] or str(r["Z_PK"]), "kind": "call", "start_ms": start,
                       "end_ms": start + seconds * 1000, "person": label, "handle": people[0][1] if len(people) == 1 else None,
                       "title": f"WhatsApp call with {label} ({seconds // 60} min {seconds % 60} s)",
                       "extra": {"seconds": seconds, "outcome": r["ZOUTCOME"]}})
        count += 1
    return count


def typedstream_text(blob):
    """The plain string inside an iMessage attributedBody."""
    if not blob:
        return None
    at = blob.find(b"NSString")
    if at < 0:
        return None
    at = blob.find(b"+", at)
    if at < 0 or at + 2 > len(blob):
        return None
    at += 1
    length, at = blob[at], at + 1
    if length == 0x81:
        length, at = int.from_bytes(blob[at:at + 2], "little"), at + 2
    elif length == 0x82:
        length, at = int.from_bytes(blob[at:at + 4], "little"), at + 4
    return blob[at:at + length].decode("utf-8", "replace")


def imessage(db, names):
    src, count = ro(HOME / "Library/Messages/chat.db"), 0
    query = ("SELECT m.ROWID pk,m.guid,m.text body,m.attributedBody rich,m.date,m.is_from_me mine,m.service,h.id handle,"
             "c.display_name,c.chat_identifier,c.room_name FROM message m LEFT JOIN handle h ON h.ROWID=m.handle_id "
             "LEFT JOIN chat_message_join j ON j.message_id=m.ROWID LEFT JOIN chat c ON c.ROWID=j.chat_id")
    rows_read = set()
    for r in src.execute(query):
        first = r["pk"] not in rows_read
        if first:
            rows_read.add(r["pk"])
            saw("imessage", apple_ms(r["date"]))
        text = clip(r["body"] or typedstream_text(r["rich"]))
        if not text:
            stats("imessage")["skipped"] += first
            continue
        other = r["handle"] or r["chat_identifier"]
        thread = r["display_name"] or names.of(r["chat_identifier"]) or r["chat_identifier"]
        put(db, {"source": "imessage", "uid": r["guid"], "kind": "message", "start_ms": apple_ms(r["date"]), "thread": thread,
                       "person": "moi" if r["mine"] else names.of(r["handle"]) or r["handle"], "handle": digits(other),
                       "direction": "sortant" if r["mine"] else "entrant", "text": text,
                       "extra": {"service": r["service"], "group": bool(r["room_name"])}})
        count += 1
    return count


def calendar(db, names):
    src, count = ro(GROUP / "group.com.apple.calendar/Calendar.sqlitedb"), 0
    query = ("SELECT i.ROWID pk,i.summary,i.description,i.start_date,i.end_date,i.all_day,i.url,i.conference_url,i.UUID uuid,"
             "i.unique_identifier uid,l.title place,l.address,c.title calendar FROM CalendarItem i "
             "LEFT JOIN Location l ON l.ROWID=i.location_id LEFT JOIN Calendar c ON c.ROWID=i.calendar_id")
    for r in src.execute(query):
        if r["start_date"] is None:
            continue
        saw("calendar", apple_ms(r["start_date"]))
        people = [x[0] for x in src.execute(
            "SELECT COALESCE(i.display_name,p.email,p.phone_number) FROM Participant p LEFT JOIN Identity i ON i.ROWID=p.identity_id "
            "WHERE p.owner_id=?", (r["pk"],)) if x[0]]
        body = [r["description"], r["place"], r["address"], r["conference_url"], r["url"],
                "Participants: " + ", ".join(people) if people else None]
        put(db, {"source": "calendar", "uid": f"{r['uuid'] or r['uid'] or r['pk']}:{int(r['start_date'])}", "kind": "event",
                       "start_ms": apple_ms(r["start_date"]), "end_ms": apple_ms(r["end_date"]), "thread": r["calendar"],
                       "person": ", ".join(people)[:500] or None, "title": clip(r["summary"], 500),
                       "text": clip("\n".join(x for x in body if x)), "extra": {"all_day": bool(r["all_day"])}})
        count += 1
    return count


def ics_time(value, params):
    zone = re.search(r'TZID="?([^;:"]+)', params)
    if len(value) == 8:
        return int(dt.datetime.strptime(value, "%Y%m%d").timestamp() * 1000), True
    moment = dt.datetime.strptime(value.rstrip("Z"), "%Y%m%dT%H%M%S")
    if value.endswith("Z"):
        moment = moment.replace(tzinfo=dt.timezone.utc)
    elif zone:
        from zoneinfo import ZoneInfo
        try:
            moment = moment.replace(tzinfo=ZoneInfo(zone.group(1)))
        except Exception:  # a zone name this Mac does not know: Paris
            moment = moment.replace(tzinfo=ZoneInfo("Europe/Paris"))
    return int(moment.timestamp() * 1000), False


def ics_text(value):
    return re.sub(r"\\([\\;,nN])", lambda m: "\n" if m.group(1) in "nN" else m.group(1), value)


def ics_events(text):
    """[{NAME: (parameters, value)}] for each VEVENT."""
    text = re.sub(r"\r?\n[ \t]", "", text)  # unfold long lines
    events, current, depth = [], None, 0
    for line in text.splitlines():
        if line == "BEGIN:VEVENT":
            current, depth = {}, 0
        elif line == "END:VEVENT" and current is not None:
            events.append(current)
            current = None
        elif current is not None:
            if line.startswith("BEGIN:"):
                depth += 1
            elif line.startswith("END:"):
                depth -= 1
            elif not depth and ":" in line:
                parsed = re.match(r'((?:"[^"]*"|[^:"])*):(.*)', line)
                if not parsed:
                    continue
                head, value = parsed.groups()
                name, _, params = head.partition(";")
                if name == "ATTENDEE":
                    cn = re.search(r'CN=("[^"]*"|[^;]*)', params)
                    current.setdefault("PEOPLE", []).append((cn.group(1).strip('"') if cn else value.replace("mailto:", "")))
                else:
                    current[name] = (params, value)
    return events


def google_calendar(db, names):
    """Google calendars read straight from Google with their secret iCal addresses (one per line in gcal_urls.txt)."""
    path = OUT / "gcal_urls.txt"
    if not path.exists():
        return 0
    count = 0
    for url in path.read_text().split():
        if not url.startswith("https://calendar.google.com/"):
            raise ValueError("not a Google Calendar address")
        run = subprocess.run(["/usr/bin/curl", "-q", "-sS", "--fail", "--max-time", "120", "-K", "-"], input=f'url = "{url}"',
                             capture_output=True, text=True)  # the address is a secret: kept off the command line
        if run.returncode:
            raise RuntimeError(f"Google Agenda : curl {run.returncode}")
        if "BEGIN:VCALENDAR" not in run.stdout:
            raise RuntimeError("Google Calendar: the answer is not a calendar")
        name = re.search(r"X-WR-CALNAME:(.*)", run.stdout)
        g = stats("google_calendar")
        g["expected"] = g.get("expected", 0) + len(re.findall(r"(?m)^BEGIN:VEVENT\r?$", run.stdout))
        g["received_ms"] = int(time.time() * 1000)  # read straight from Google just now
        for e in ics_events(run.stdout):
            saw("google_calendar")
            if "DTSTART" not in e:
                g["skipped"] += 1
                continue
            value = lambda k: ics_text(e.get(k, ("", ""))[1])
            start, all_day = ics_time(e["DTSTART"][1], e["DTSTART"][0])
            end = ics_time(e["DTEND"][1], e["DTEND"][0])[0] if "DTEND" in e else None
            people = e.get("PEOPLE", [])
            body = [value("DESCRIPTION"), value("LOCATION"), "Participants: " + ", ".join(people) if people else "",
                    "Repeats: " + value("RRULE") if "RRULE" in e else "", "Cancelled" if value("STATUS") == "CANCELLED" else ""]
            put(db, label="google_calendar", item={"source": "calendar", "uid": f"google:{value('UID')}:{e.get('RECURRENCE-ID', ('', ''))[1]}", "kind": "event",
                           "start_ms": start, "end_ms": end, "thread": name.group(1).strip() if name else "Google",
                           "person": ", ".join(people)[:500] or None, "title": clip(value("SUMMARY"), 500),
                           "text": clip("\n".join(x for x in body if x)), "extra": {"all_day": all_day, "origin": "google"}})
            count += 1
    return count


def reminders(db, names):
    count = 0
    os.listdir(GROUP / "group.com.apple.reminders/Container_v1/Stores")
    for path in glob.glob(str(GROUP / "group.com.apple.reminders/Container_v1/Stores/*.sqlite")):
        for r in ro(path).execute("SELECT * FROM ZREMCDREMINDER WHERE COALESCE(ZMARKEDFORDELETION,0)=0"):
            state = "done" if r["ZCOMPLETED"] else "to do"
            when = r["ZDUEDATE"] or r["ZCREATIONDATE"]
            saw("reminders", apple_ms(when))
            put(db, {"source": "reminders", "uid": r["ZCKIDENTIFIER"] or f"{path}:{r['Z_PK']}", "kind": "reminder",
                           "start_ms": apple_ms(when), "end_ms": apple_ms(r["ZCOMPLETIONDATE"]), "title": clip(r["ZTITLE"], 500),
                           "text": clip(r["ZNOTES"]), "extra": {"state": state}})
            count += 1
    return count


def protobuf(data):
    """{field: [values]} of one protobuf message (varints and length-delimited fields)."""
    out, i = {}, 0

    def varint():
        nonlocal i
        shift = value = 0
        while True:
            b = data[i]
            i += 1
            value |= (b & 0x7F) << shift
            if b < 128:
                return value
            shift += 7

    while i < len(data):
        key = varint()
        field, wire = key >> 3, key & 7
        if wire == 0:
            value = varint()
        elif wire == 2:
            n = varint()
            value, i = data[i:i + n], i + n
        elif wire in (1, 5):
            n = 8 if wire == 1 else 4
            value, i = data[i:i + n], i + n
        else:
            raise ValueError("protobuf")
        out.setdefault(field, []).append(value)
    return out


def notes(db, names):
    src, count = ro(GROUP / "group.com.apple.notes/NoteStore.sqlite"), 0
    cols = {r[1] for r in src.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
    for r in src.execute("SELECT o.*, d.ZDATA body FROM ZICCLOUDSYNCINGOBJECT o JOIN ZICNOTEDATA d ON d.ZNOTE=o.Z_PK"):
        if r["ZISPASSWORDPROTECTED"] or r["ZMARKEDFORDELETION"] or not r["body"]:
            continue
        pick = lambda prefix: next((r[c] for c in (prefix + "3", prefix + "1", prefix, prefix + "2") if c in cols and r[c]), None)
        saw("notes", apple_ms(pick("ZMODIFICATIONDATE")))
        try:
            text = protobuf(protobuf(protobuf(gzip.decompress(r["body"]))[2][0])[3][0])[2][0].decode("utf-8", "replace")
        except Exception:
            stats("notes")["errors"] += 1
            continue
        put(db, {"source": "notes", "uid": r["ZIDENTIFIER"] or str(r["Z_PK"]), "kind": "note",
                       "start_ms": apple_ms(pick("ZMODIFICATIONDATE")), "title": clip(pick("ZTITLE") or text.split("\n")[0], 300),
                       "text": clip(text, 100000), "extra": {"created_ms": apple_ms(pick("ZCREATIONDATE"))}})
        count += 1
    return count


def strip_html(s):
    s = re.sub(r"(?is)<(script|style|head)[^>]*>.*?</\1>", " ", s)
    s = re.sub(r"(?i)<(br|/p|/div|/tr|/li|/h\d)[^>]*>", "\n", s)
    return re.sub(r"[ \t\xa0‌͏]+", " ", html.unescape(re.sub(r"<[^>]+>", " ", s)))


def read_mail(path):
    with open(path, "rb") as f:
        size = int(f.readline().strip())
        raw = f.read(size)
        tail = f.read()
    message = email.message_from_bytes(raw, policy=policy.default)

    def header(name):
        try:
            return str(message.get(name, "") or "")
        except Exception:
            return ""
    plain, rich, attached = [], [], []
    for part in message.walk():
        if part.is_multipart():
            continue
        try:
            if part.get_filename():
                attached.append(str(part.get_filename()))
            elif part.get_content_type() == "text/plain":
                plain.append(part.get_content())
            elif part.get_content_type() == "text/html":
                rich.append(part.get_content())
        except Exception:
            pass
    body = "\n".join(plain).strip() or strip_html("\n".join(rich))
    body = re.sub(r"\n\s*\n+", "\n\n", body)
    try:
        date = int(email.utils.parsedate_to_datetime(header("Date")).timestamp() * 1000)
    except Exception:
        try:
            date = int(plistlib.loads(tail.strip())["date-received"] * 1000)
        except Exception:
            date = None
    if attached:
        body += "\n[attachments: " + ", ".join(attached[:20]) + "]"
    return header, body, date


def mail(db, names):
    count = 0
    os.listdir(HOME / "Library/Mail")
    for path in glob.iglob(str(HOME / "Library/Mail/V*/**/*.emlx"), recursive=True):
        try:
            stat = os.stat(path)
            if db.execute("SELECT 1 FROM files WHERE path=? AND mtime=? AND size=?", (path, stat.st_mtime, stat.st_size)).fetchone():
                saw("mail")
                count += 1
                continue
            header, body, date = read_mail(path)
            box = "/".join(p[:-5] for p in path.split("/") if p.endswith(".mbox"))
            sender, to = header("From"), header("To")
            full = clip(f"To: {to}\nCc: {header('Cc')}\n\n{body}")
            kept = db.execute("SELECT length(text) FROM items WHERE source='mail' AND uid=?", (header("Message-ID") or path,)).fetchone()
            if kept and (kept[0] or 0) > len(full):
                db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?)", (path, stat.st_mtime, stat.st_size))
                saw("mail")
                count += 1
                continue
            put(db, {"source": "mail", "uid": header("Message-ID") or path, "kind": "email", "start_ms": date, "thread": box,
                           "person": clip(sender, 300), "handle": digits(email.utils.parseaddr(sender)[1]),
                           "title": clip(header("Subject"), 500), "text": full})
            db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?)", (path, stat.st_mtime, stat.st_size))
            saw("mail", date)
            count += 1
        except Exception:
            if os.path.exists(path):  # Mail moves files while it syncs: a vanished one is not an error
                stats("mail")["errors"] += 1
    return count


def browser(db, source, path, query, to_ms, visits):
    count = 0
    with tempfile.TemporaryDirectory() as tmp:  # a running browser keeps its database locked
        copy = Path(tmp) / "h.db"
        for suffix in ("", "-wal"):
            if os.path.exists(str(path) + suffix):
                shutil.copyfile(str(path) + suffix, str(copy) + suffix)
        src = sqlite3.connect(str(copy))
        s = stats(source)
        s["expected"] = s.get("expected", 0) + src.execute(f"SELECT COUNT(*) FROM {visits}").fetchone()[0]
        for vid, when, url, title in src.execute(query):
            url = redact(url or "")[:2000]
            start = to_ms(when)
            saw(source, start)
            s["received_ms"] = s["newest_ms"]
            put(db, {"source": source, "uid": f"{path.parent.name}:{vid}:{start}", "kind": "visit", "start_ms": start,
                           "thread": re.sub(r"^\w+://(www\.)?", "", url).split("/")[0], "title": clip(title, 500), "text": url})
            count += 1
        src.close()
    return count


def safari(db, names):
    return browser(db, "safari", HOME / "Library/Safari/History.db",
                   "SELECT v.id,v.visit_time,i.url,v.title FROM history_visits v JOIN history_items i ON i.id=v.history_item", apple_ms,
                   "history_visits")


def chrome(db, names):
    return sum(browser(db, "chrome", Path(p),
                       "SELECT v.id,v.visit_time,u.url,u.title FROM visits v JOIN urls u ON u.id=v.url",
                       lambda t: int(t / 1000 - 11644473600 * 1000), "visits")
               for p in glob.glob(str(HOME / "Library/Application Support/Google/Chrome/*/History")))


def mac_usage(db, names):
    src, count = ro(HOME / "Library/Application Support/Knowledge/knowledgeC.db"), 0
    streams = USAGE_STREAMS
    keys = ["Z_DKDIGITALHEALTHMETADATAKEY__WEBDOMAIN", "Z_DKDIGITALHEALTHMETADATAKEY__WEBPAGEURL", "Z_DKAPPMEDIAUSAGEMETADATAKEY__URL",
            "Z_DKNOWPLAYINGMETADATAKEY__TITLE", "Z_DKNOWPLAYINGMETADATAKEY__ARTIST", "Z_DKNOWPLAYINGMETADATAKEY__ALBUM",
            "Z_DKAPPLICATIONACTIVITYMETADATAKEY__TITLE", "Z_DKNOTIFICATIONUSAGEMETADATAKEY__BUNDLEID"]
    have = {r[1] for r in src.execute("PRAGMA table_info(ZSTRUCTUREDMETADATA)")}
    keys = [k for k in keys if k in have]
    query = (f"SELECT o.ZUUID u,o.Z_PK pk,o.ZSTREAMNAME stream,o.ZSTARTDATE a,o.ZENDDATE b,o.ZVALUESTRING value,o.ZVALUEINTEGER number"
             f"{''.join(',m.' + k for k in keys)} FROM ZOBJECT o LEFT JOIN ZSTRUCTUREDMETADATA m ON m.Z_PK=o.ZSTRUCTUREDMETADATA "
             f"WHERE o.ZSTREAMNAME IN ({','.join('?' * len(streams))})")
    for r in src.execute(query, streams):
        saw("mac_usage", apple_ms(r["a"]))
        details = [redact(str(r[k])) for k in keys if r[k]]
        app = r["value"] or (str(r["number"]) if r["number"] is not None else None)
        put(db, {"source": "mac_usage", "uid": str(r["u"] or r["pk"]), "kind": r["stream"].strip("/").replace("/", "_"),
                       "start_ms": apple_ms(r["a"]), "end_ms": apple_ms(r["b"]), "thread": app,
                       "title": f"{r['stream']} {app or ''}".strip(), "text": " · ".join(details) or None})
        count += 1
    return count


def changed(db, path):
    """True if the file must be read again. Its state is noted now, so lines added while reading are not lost."""
    stat = os.stat(path)
    PENDING[str(path)] = (stat.st_mtime, stat.st_size)
    return not db.execute("SELECT 1 FROM files WHERE path=? AND mtime=? AND size=?", (str(path), stat.st_mtime, stat.st_size)).fetchone()


def done(db, path):
    db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?)", (str(path), *PENDING.pop(str(path))))


def iso_ms(s):
    return int(dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() * 1000)


def claude_files():
    return glob.glob(str(HOME / ".claude/projects/**/*.jsonl"), recursive=True)


def claude_code(db, names):
    """What was asked and answered. Tool outputs are left out: they are huge and often hold secrets."""
    count = 0
    for path in claude_files():
        saw("claude_code")
        if not changed(db, path):
            continue
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    o = json.loads(line)
                    # sub-agent exchanges are written by Claude, not by the user
                    if o.get("type") not in ("user", "assistant") or o.get("isMeta") or o.get("isSidechain"):
                        continue
                    content = o["message"]["content"]
                    blocks = [{"type": "text", "text": content}] if isinstance(content, str) else content
                    text = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                    text = re.sub(r"(?s)<system-reminder>.*?</system-reminder>", "", text)
                    text = clip(text)
                    if not text:
                        continue
                    put(db, {"source": "claude_code", "uid": o["uuid"], "kind": "claude", "start_ms": iso_ms(o["timestamp"]),
                                   "thread": o.get("sessionId"), "person": "moi" if o["type"] == "user" else "Claude",
                                   "title": o.get("cwd"), "text": text})
                    count += 1
                except (ValueError, KeyError, TypeError, AttributeError):
                    continue
        done(db, path)
    return count


def git(db, names):
    count = 0
    skip = {"Library", "node_modules", "ncs", "third_party", ".Trash", "fsl", ".cache", "venv", ".venv"}
    repos = []
    for root, dirs, _ in os.walk(HOME):
        if ".git" in dirs:
            repos.append(root)
        depth = len(Path(root).relative_to(HOME).parts)
        dirs[:] = [d for d in dirs if d not in skip and not d.startswith(".") and depth < 4]
    for repo in repos:
        safe = [GIT, "-c", "log.showSignature=false", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", repo]
        run = subprocess.run([*safe, "log", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--all", "--name-only", "--date=unix",
                              "--format=%x01%H%x02%ad%x02%an%x02%ae%x02%B%x02"], capture_output=True, timeout=120)
        if run.returncode:
            stats("git")["errors"] += 1
        mine = subprocess.run([*safe, "config", "user.email"], capture_output=True, text=True).stdout.strip()
        for block in run.stdout.decode("utf-8", "replace").split("\x01")[1:]:
            try:
                sha, when, author, address, message, files = block.split("\x02", 5)
            except ValueError:
                continue
            # Only the user's own work: cloned projects hold other people's whole history.
            authors = os.environ.get("LIFE_GIT_AUTHORS", "")
            if not (address == mine or (authors and re.search(authors, author + " " + address, re.I))):
                continue
            listed = ", ".join(files.split()[:60])
            saw("git", int(when) * 1000)
            s = stats("git")
            s["received_ms"] = s["newest_ms"]
            put(db, {"source": "git", "uid": sha, "kind": "commit", "start_ms": int(when) * 1000, "thread": os.path.basename(repo),
                           "person": author, "title": clip(message.split("\n")[0], 300), "text": clip(f"{message}\nFichiers : {listed}")})
            count += 1
    return count


def listed_files(folder, patterns):
    if folder.exists():
        os.listdir(folder)  # raises if macOS refuses access, instead of looking empty
    return [p for pattern in patterns for p in glob.glob(glob.escape(str(folder)) + "/**/" + pattern, recursive=True)]


def text_files(db, source, folder, patterns):
    count = 0
    for path in listed_files(folder, patterns):
        saw(source)
        count += 1
        if not changed(db, path):
            continue
        raw = Path(path).read_text(errors="replace")
        relative = os.path.relpath(path, folder)
        day = re.search(r"20\d\d-\d\d-\d\d", relative)
        start = iso_ms(day.group(0) + "T12:00:00+01:00") if day else int(os.stat(path).st_mtime * 1000)
        for n, at in enumerate(range(0, len(raw), 15000)):  # long files stay searchable in full
            put(db, {"source": source, "uid": f"{relative}#{n}", "kind": "document", "start_ms": start,
                           "thread": os.path.dirname(relative) or None, "title": relative, "text": clip(raw[at:at + 15000])})
        done(db, path)
    return count


ZOOM = HOME / "Documents/Zoom"
FILE_SOURCES = {"claude_code": claude_files, "obsidian": lambda: listed_files(VAULT, ["*.md"]) if VAULT else [],
                "zoom": lambda: listed_files(ZOOM, ["*.txt", "*.vtt"])}


def obsidian(db, names):
    return text_files(db, "obsidian", VAULT, ["*.md"]) if VAULT else 0


def zoom(db, names):
    return text_files(db, "zoom", ZOOM, ["*.txt", "*.vtt"])


# contacts first: the other sources use its names
SOURCES = [contacts, calls, whatsapp, whatsapp_calls, imessage, calendar, google_calendar, reminders, notes, mail, safari, chrome,
           mac_usage, claude_code, git, obsidian, zoom]


def look(label):
    """The Mac's own source, or the type of the error that prevented looking at it."""
    try:
        return verify.probe(label, sys.modules[__name__]), None
    except Exception as e:
        return None, type(e).__name__


def unread(db, before):
    """Files that existed before the export, still exist, and were never taken into the journal."""
    if not before or "files" not in before:
        return 0
    known = {r[0] for r in db.execute("SELECT path FROM files")}
    return sum(1 for p in before["files"] - known if os.path.exists(p))


def export(db, only=None, report=None):
    names = Names(db)
    for handle, name in db.execute("SELECT handle,name FROM people ORDER BY origin<>'contacts'"):
        names.known.setdefault(handle, name)
    failed = []
    report = {} if report is None else report
    STATS.clear()
    for source in SOURCES:
        label = source.__name__
        if only and label not in only:
            continue
        started = time.time()
        stats(label)
        before, probe_error = look(label)
        r = report[label] = {"run": "ok", "before": before, "probe_error": probe_error}
        try:
            seen = source(db, names)
            db.execute("INSERT OR REPLACE INTO runs VALUES(?,?,1,?,NULL,?)", (label, time.time(), seen, time.time()))
            db.commit()
            r["after"] = look(label)[0]
            r["unread_files"] = unread(db, before)
            print(f"{label}: {seen} ({time.time() - started:.0f} s)", flush=True)
        except Exception as e:  # one unreadable source must not stop the others
            db.rollback()
            failed.append(label)
            r.update(run="failed", error=type(e).__name__)
            db.execute("INSERT INTO runs VALUES(?,?,0,0,?,NULL) ON CONFLICT(source) DO UPDATE SET at=excluded.at, ok=0, error=excluded.error",
                       (label, time.time(), f"{type(e).__name__}: {e}"[:300]))
            db.commit()
            print(f"{label}: ECHEC {type(e).__name__}", flush=True)  # the message could quote content: kept out of the log
    return failed


def source_status(db, report):
    """(b) for every source: what was read against the Mac's source, and against the journal."""
    result = {}
    for source in SOURCES:
        label = source.__name__
        r = report.get(label, {"run": "not_run"})
        s = STATS.get(label, {})
        where = "source='calendar' AND uid LIKE 'google:%'" if label == "google_calendar" else \
                "source=? AND uid NOT LIKE 'google:%'" if label == "calendar" else "source=?"
        known = {str(x[0]) for x in db.execute(f"SELECT uid FROM items WHERE {where}", (label,) if "?" in where else ())}
        keys = s.get("keys", set())
        before = r.get("before")
        problems, warnings = verify.evaluate(r["run"], before, r.get("after"), s, len(known), len(keys - known),
                                             r.get("unread_files", 0))
        if r.get("probe_error"):
            warnings.append(f"probe_failed:{r['probe_error']}")
        entry = {"run": r["run"], "error_type": r.get("error"), "problems": problems, "warnings": warnings,
                 "read": s.get("read"), "skipped_no_content": s.get("skipped"),
                 "merged_duplicates": s.get("puts", 0) - len(keys),
                 "mac_rows": before["rows"] if before else s.get("expected"),
                 "mac_newest_ms": before.get("newest_ms") if before else None,
                 "mac_received_ms": before.get("received_ms") if before else s.get("received_ms"),
                 "read_newest_ms": s.get("newest_ms")}
        for key in ("index_rows", "index_without_file", "index_without_file_7d"):
            if before and key in before:
                entry["mail_" + key] = before[key]
        result[label] = entry
    return result


def arrivals(result, report):
    """What reached the Mac's sources after their export began: it goes with the next run."""
    for label, entry in result.items():
        before = report.get(label, {}).get("before")
        if before and entry["run"] == "ok":
            now = look(label)[0]
            if now and now["rows"] > before["rows"]:
                entry["arrived_since"] = now["rows"] - before["rows"]


def snapshot_of(db):
    db.commit()  # a transaction left open would make the copy below wait forever
    snapshot = OUT / "upload.db"
    copy = sqlite3.connect(str(snapshot))
    db.backup(copy)
    copy.execute("PRAGMA journal_mode=DELETE")
    copy.close()
    return snapshot


def rsync(path, name, attempts=3):
    """rsync only transfers what changed and swaps the file in one step."""
    ssh = "ssh -o BatchMode=yes -o ConnectTimeout=20"
    for attempt in range(attempts):
        try:
            run = subprocess.run(["/usr/bin/rsync", "-az", "--partial", "--chmod=u=rw,go=", "-e", ssh, str(path), f"{SSH_HOST}:{REMOTE}/{name}"],
                                 capture_output=True, text=True, timeout=3600)
            if run.returncode == 0:
                return True
            print(f"sending {name} failed ({run.returncode}): {run.stderr[-300:]}", flush=True)
        except subprocess.TimeoutExpired:
            print(f"sending {name}: timed out", flush=True)
        if attempt + 1 < attempts:
            time.sleep(60)
    return False


def push(db, ob):
    """Cut what changed since the last send and send it over HTTPS. True when the server has applied all of it."""
    outbox.enqueue(ob, db)
    result = outbox.flush(ob)
    n, items = result["pending"]
    print(f"HTTPS upload: {result['sent']} batch(es) acknowledged, {n} pending" + (f", error {result['error']}" if result["error"] else ""), flush=True)
    if result["error"] or n:
        return False, result["error"] or "pending"
    if not outbox.wait_applied(ob, outbox.last_seq(ob)):
        return False, "not_applied"
    return True, None


def sync(db, status, send=True):
    """Snapshot, upload, then prove (a) by computing the same fingerprint on both sides.
    Upload: incremental over HTTPS (outbox.py); the full rsync copy is only the first time (to start from a server that is
    proven identical) and the fallback when the incremental way fails or the hashes still differ."""
    snapshot = snapshot_of(db)
    ob = outbox.connect(OUT)
    try:
        now_ms = int(time.time() * 1000)
        local = fingerprint.fingerprint(snapshot, now_ms)
        remote, error, sent, via, why = None, None, False, None, None
        if send:
            if outbox.is_seeded(ob):
                sent, why = push(db, ob)
                via = "https"
                if sent:
                    remote, error = verify.remote_fingerprint(f"{REMOTE}/life.db", now_ms)
                    sent = bool(remote)
                    if remote and not all(v == "match" for v in verify.compare(local, remote, ignore_file=True).values()):
                        print("incremental copy differs from this Mac's: full copy", flush=True)
                        sent = False
                else:
                    print(f"incremental upload not possible ({why}): full copy", flush=True)
            if not sent:
                if outbox.is_seeded(ob) and outbox.last_seq(ob) and why not in ("network", "no_key"):
                    outbox.wait_applied(ob, outbox.last_seq(ob), timeout=60)  # what the server holds must be applied before a full copy replaces it
                sent, via = rsync(snapshot, "life.db"), "rsync"
                if sent:
                    print(f"upload: {local['size'] // 1_000_000} MB up to date on the server", flush=True)
            # even after a failed upload: say how the server really differs
            if via == "rsync" or remote is None:
                remote, error = verify.remote_fingerprint(f"{REMOTE}/life.db", now_ms)
            if via == "rsync" and sent and remote and all(v == "match" for v in verify.compare(local, remote).values()):
                outbox.supersede(ob)
                outbox.seed(ob, db)  # the server is exactly this journal: later sends are increments of it
    finally:
        snapshot.unlink()
    verdicts = verify.compare(local, remote, ignore_file=(via == "https")) if remote else {}
    unknown = "unverified" if send else "not_checked"
    for label, entry in status["sources"].items():
        mine = local["sources"].get(label, {"count": 0, "newest_ms": None, "hash": None})
        entry.update(journal_count=mine["count"], journal_newest_ms=mine["newest_ms"], hash=mine["hash"])
        theirs = remote["sources"].get(label, {}) if remote else {}
        entry.update(server_count=theirs.get("count", 0 if remote else None), server_newest_ms=theirs.get("newest_ms"),
                     server_hash=theirs.get("hash"))
        # a source with no item on either side matches trivially
        entry["server"] = verdicts.get(label, "match") if remote else unknown
    server_ok = bool(sent and remote and all(v == "match" for v in verdicts.values()))
    status["server_equals_mac"] = {
        "ok": server_ok if send else None, "uploaded": sent, "error": error, "via": via,
        "file": verdicts.get("(file)", unknown), "people": verdicts.get("(people)", unknown),
        "mismatched": sorted(k for k, v in verdicts.items() if v != "match"),
        "file_sha256": local["file_sha256"], "bytes": local["size"]}
    status["outbox"] = outbox.report(ob)
    ob.close()
    return server_ok if send else True


def finish(status, server_ok, send):
    """Print the proof, keep it here and on the server. Returns the exit code.
    A source that is degraded or broken does not fail the export: the others were exported and checked, and the status
    names the source, its level and why (`sources_level`, `broken_sources`, `degraded_sources`)."""
    levels = {k: verify.level(v) for k, v in status["sources"].items()}
    for k, v in status["sources"].items():
        v["level"], v["reasons"] = levels[k], verify.reasons(v)
    status["broken_sources"] = sorted(k for k, v in levels.items() if v == "broken")
    status["degraded_sources"] = sorted(k for k, v in levels.items() if v == "degraded")
    status["failed_sources"] = status["broken_sources"]  # name read by older readers (server health)
    status["ok"] = bool(server_ok)
    status["finished_at"] = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    print(verify.table(status), flush=True)
    a = status["server_equals_mac"]
    print("(a) server == journal of this Mac: " + ("NOT CHECKED (--no-upload)" if not send else
          f"YES (identical sources and people, via {a.get('via')})" if a["ok"] else
          f"NO (uploaded={a['uploaded']}, error={a['error']}, differences={a['mismatched']})"), flush=True)
    print("(b) journal against this Mac's sources: " + (
          "no anomaly found by the checks above" if not (status["broken_sources"] or status["degraded_sources"]) else
          "; ".join([f"BROKEN: {k} ({', '.join(status['sources'][k]['reasons'])})" for k in status["broken_sources"]]
                    + [f"degraded: {k} ({', '.join(status['sources'][k]['reasons'])})" for k in status["degraded_sources"]])), flush=True)
    print(verify.LIMIT_NOTE, flush=True)
    path = OUT / "sync_status.json"
    verify.write_status(path, status)
    if send and not rsync(path, "sync_status.json"):
        status["ok"] = False
        status["status_upload_failed"] = True
        verify.write_status(path, status)
    outcome = "OK" if status["ok"] else "ECHEC"
    if status["ok"] and status["broken_sources"]:
        outcome += " (source manquante : " + ", ".join(status["broken_sources"]) + ")"
    print(f"result: {outcome}", flush=True)
    return 0 if status["ok"] else 1


def announce(status):
    """Tell the user that this run failed, or that a source is missing. Never changes the outcome of the export."""
    try:
        notify.notify_once(OUT, (notify.export_failures(status) if not status.get("ok") else []) + notify.source_problems(status))
    except Exception as e:
        print(f"notification impossible ({type(e).__name__})", flush=True)


def reredact(db):
    """Apply today's masking rules to what is already stored (rules improve over time)."""
    version = hashlib.sha256(Path(__file__).with_name("redact.py").read_bytes()).hexdigest()[:16]
    db.execute("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT)")
    row = db.execute("SELECT value FROM meta WHERE key='redaction'").fetchone()
    if row and row[0] == version:
        return
    changes = []
    for item_id, title, text in db.execute("SELECT id,title,text FROM items WHERE source<>'contacts'"):
        new = (redact(title), redact(text))
        if new != (title, text):
            changes.append((*new, item_id))
    with db:
        db.executemany("UPDATE items SET title=?, text=? WHERE id=?", changes)
        db.execute("INSERT OR REPLACE INTO meta VALUES('redaction', ?)", (version,))
    if changes:
        db.execute("INSERT INTO items_fts(items_fts) VALUES('optimize')")
        db.commit()
        db.execute("VACUUM")
    print(f"masking applied again: {len(changes)} items changed", flush=True)


def acquire(path):
    """The open lock file, or None if another run holds it."""
    lock = open(path, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        return None
    return lock


def main():
    os.umask(0o077)
    OUT.mkdir(parents=True, exist_ok=True)
    lock = acquire(OUT / "lock")
    if not lock:
        print(f"== {dt.datetime.now():%Y-%m-%d %H:%M} another export is running: nothing to do", flush=True)
        sys.exit(0)
    # no idle sleep while the run lasts (closing the lid still sleeps the Mac)
    try:
        subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())])
    except OSError:
        pass
    only = sys.argv[sys.argv.index("--only") + 1].split(",") if "--only" in sys.argv else None
    send = "--no-upload" not in sys.argv and bool(os.environ.get("LIFE_SSH_HOST"))  # no server configured: local export only
    print(f"== export {dt.datetime.now():%Y-%m-%d %H:%M}", flush=True)
    status = {"started_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"), "ok": False,
              "partial_run": only, "note": verify.LIMIT_NOTE}
    try:
        if "--no-open" not in sys.argv:
            apps = freshen.open_apps()
            print("applications : " + ", ".join(f"{k} {v}" for k, v in apps.items()), flush=True)
            waited = freshen.wait_quiet()
            print(f"waiting for sync: {waited['waited_s']} s, "
                  + ("databases stable" if waited["settled"] else f"still changing: {', '.join(waited['still_changing'])}"), flush=True)
            status["freshen"] = {"apps": apps, **waited}
        db = store.connect(OUT / "life.db")
        report = {}
        export(db, only, report)
        reredact(db)
        status["sources"] = source_status(db, report)
        server_ok = sync(db, status, send)
        arrivals(status["sources"], report)
        code = finish(status, server_ok, send)
    except Exception as e:  # never leave an old "ok" status behind a run that broke
        status.update(ok=False, crashed=type(e).__name__, finished_at=dt.datetime.now().astimezone().isoformat(timespec="seconds"))
        verify.write_status(OUT / "sync_status.json", status)
        if send:
            rsync(OUT / "sync_status.json", "sync_status.json", attempts=1)
        print(f"result: FAILED ({type(e).__name__})", flush=True)
        traceback.print_tb(e.__traceback__)  # where it broke, without the message
        code = 1
    if send and (code or status.get("broken_sources")):
        announce(status)
    sys.exit(code)


if __name__ == "__main__":
    main()
