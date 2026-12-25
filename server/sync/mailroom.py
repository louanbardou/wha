"""One mailbox for the owner: "Contact us" messages and received e-mails, grouped by correspondent, with replies.
Only reachable on this machine (/internal/mail, never forwarded by the public site) and only with WHA_ADMIN_KEY."""
import os, json, re
from email.utils import parseaddr
from html import unescape

DOMAIN = os.environ.get("WHA_MAIL_DOMAIN", "@example.com")
MAX_REPLY = 20000


def setup(c):
    c.execute("""create table if not exists replies(id integer primary key, peer text not null, sender text not null,
      subject text not null, body text not null, kind text not null, ref integer not null, sent text not null)""")
    if "message_id" not in [r[1] for r in c.execute("pragma table_info(inbox)")]:
        c.execute("alter table inbox add column message_id text")
    c.commit()


def address(value):
    return parseaddr(value or "")[1].lower()


def plain(html):
    """Readable text of an HTML-only e-mail; the HTML itself is never sent to the page."""
    text = re.sub(r"(?is)<(script|style|head)\b.*?</\1>", " ", html or "")
    text = re.sub(r"(?i)<(br|/p|/div|/tr|/li|/h[1-6])\b[^>]*>", "\n", text)
    return re.sub(r"\n\s*\n+", "\n\n", unescape(re.sub(r"<[^>]*>", "", text))).strip()


def threads(c):
    found = {}

    def add(peer, item, name=""):
        t = found.setdefault(peer or "help-%d" % item["id"], {"peer": peer, "name": "", "items": []})
        t["name"] = t["name"] or name
        t["items"].append(item)

    for i, sender, to, subject, text, html, files, when, handled in c.execute(
            "select id,sender,recipients,subject,body_text,body_html,attachments,received,handled from inbox order by id desc limit 500"):
        add(address(sender), {"kind": "inbox", "id": i, "when": when.replace(" ", "T"), "subject": subject,
                              "body": text or plain(html), "to": ", ".join(json.loads(to)), "handled": bool(handled),
                              "files": [a.get("filename") or "fichier" for a in json.loads(files)]}, parseaddr(sender)[0])
    for i, user, email, body, device, app, when, handled in c.execute(
            "select id,user,email,body,device,app,created,handled from messages order by id desc limit 500"):
        add((email or "").lower(), {"kind": "messages", "id": i, "when": when, "body": body, "handled": bool(handled),
                                    "device": " · ".join(x for x in (device, app) if x), "signed": user is not None})
    for i, peer, sender, subject, body, when in c.execute("select id,peer,sender,subject,body,sent from replies order by id desc limit 1000"):
        if peer in found:
            found[peer]["items"].append({"kind": "out", "id": i, "when": when, "subject": subject, "body": body, "from": sender})
    for t in found.values():
        t["items"].sort(key=lambda m: m["when"])
        t["last"] = t["items"][-1]["when"]
        t["open"] = sum(not m.get("handled", True) for m in t["items"])
    return sorted(found.values(), key=lambda t: t["last"], reverse=True)


def compose(c, kind, ref, body):
    """The reply to one stored message. The recipient always comes from that message, never from the request."""
    if kind == "inbox":
        row = c.execute("select sender,recipients,subject,body_text,body_html,message_id,received from inbox where id=?", (ref,)).fetchone()
        if not row:
            return None
        sender, to, subject, text, html, mid, when = row
        peer = address(sender)
        ours = next((address(a) for a in json.loads(to) if address(a).endswith(DOMAIN)), "wha" + DOMAIN)
        subject = " ".join((subject or "").split()) or "your message"
        subject = subject if subject.lower().startswith("re:") else "Re: " + subject
        quoted = text or plain(html)
    elif kind == "messages":
        row = c.execute("select email,body,created from messages where id=?", (ref,)).fetchone()
        if not row:
            return None
        peer, quoted, when = (row[0] or "").lower(), row[1], row[2]
        ours, subject, mid = "wha" + DOMAIN, "Re: your message to wha.", None
    else:
        return None
    quote = "\n".join("> " + line for line in quoted[:5000].splitlines())
    mail = {"from": f"wha. <{ours}>", "to": [peer], "reply_to": ours, "subject": subject,
            "text": f"{body}\n\nOn {when[:10]} you wrote:\n{quote}"}
    if mid and re.fullmatch(r"<[^<>\s]{3,500}>", mid):
        mail["headers"] = {"In-Reply-To": mid, "References": mid}
    return peer, ours, mail
