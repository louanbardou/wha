#!/usr/bin/env python3
"""wha. sync service (stdlib only), one isolated space per account.

Every item is stored as ciphertext made on the user's computer: this service cannot read it.
A readable copy exists only for the sources the account has explicitly agreed to share with the wha team,
and it is erased as soon as that agreement is withdrawn.

  python3 sync.py                      serve (WHA_SYNC_DATA, PORT=3040, listens on 127.0.0.1)
  python3 sync.py stats                accounts and volumes (no content)
  python3 sync.py export-shared DIR    readable copies of consenting accounts only
  python3 sync.py developer EMAIL on|off   allows the hidden developer menu of the phone app
  python3 sync.py messages             messages sent with "Contact us" (see ADMIN.md)
  python3 sync.py inbox                e-mails received at your mail domain
  python3 sync.py inbox-pull           fetches from Resend the received e-mails that are missing

Test phase: for the developer (owner) account only, the computer sends text files readable, not encrypted.
"""
import base64, hashlib, hmac, json, os, re, secrets, sqlite3, sys, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import mailroom
import telemetry

DATA = os.environ.get("WHA_SYNC_DATA", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
SOURCES = ("text", "notes", "recordings")  # "text": everything that is text on the computer; the others: first installers
CONSENT_VERSION = "2026-12-05"
INVITE = os.environ.get("WHA_INVITE", "")  # when set, only people who were given the code can open an account
MAX_BODY = 14 * 1024 * 1024
RESEND_KEY = os.environ.get("RESEND_API_KEY", "")  # a key allowed to send only
MAIL_FROM = os.environ.get("WHA_MAIL_FROM", "wha. <wha@example.com>")
SITE = os.environ.get("WHA_PUBLIC_URL", "https://example.com").rstrip("/")
MAX_MESSAGE = 4000
MAX_MESSAGES = 5000  # unsigned visitors can write: the table must not fill the disk
MAX_PER_ACCOUNT = int(os.environ.get("WHA_QUOTA", 2 * 1024 ** 3))
PLAIN_QUOTA = int(os.environ.get("WHA_PLAIN_QUOTA", 20 * 1024 ** 3))  # the owner's account, unencrypted uploads
# incoming mail: Resend calls the webhook (signed), then the message is read with a key allowed to read
WEBHOOK_SECRET = os.environ.get("RESEND_WEBHOOK_SECRET", "")
READ_KEY = os.environ.get("RESEND_READ_KEY", "")
RESEND_API = os.environ.get("WHA_RESEND_API", "https://api.resend.com")
MAX_MAIL_TEXT = 200_000
MAX_INBOX = 20000
ADMIN_KEY = os.environ.get("WHA_ADMIN_KEY", "")  # shared with the site, for the mailbox of /admin
HEX64 = re.compile(r"^[0-9a-f]{64}$")
HEX32 = re.compile(r"^[0-9a-f]{32}$")
EMAIL = re.compile(r"^[^@\s]{1,64}@[^@\s]{1,180}\.[^@\s.]{2,24}$")
LOCK = threading.Lock()
HITS = {}


def forget(c, uid):
    """Erases an account: tokens, journal, consent, messages and telemetry cascade; the mail exchanged with support goes too."""
    row = c.execute("select email from users where id=?", (uid,)).fetchone()
    if row:
        email = row[0].lower()
        c.execute("delete from replies where lower(peer)=?", (email,))
        c.execute("delete from inbox where lower(sender)=? or instr(lower(sender), ?)", (email, f"<{email}>"))
    c.execute("delete from users where id=?", (uid,))  # the provisioner then erases the folder


def db():
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    c = sqlite3.connect(os.path.join(DATA, "sync.db"), timeout=30)
    c.execute("PRAGMA foreign_keys=ON")
    c.execute("PRAGMA secure_delete=ON")  # erased content does not linger in the file
    c.executescript("""
      create table if not exists users(id integer primary key, email text unique not null, salt text not null,
        pw_salt blob not null, pw blob not null, share text not null default '{}', consent_version text, created text);
      create table if not exists tokens(hash text primary key, user integer not null references users(id) on delete cascade, device text, created text);
      create table if not exists items(user integer not null references users(id) on delete cascade, id text not null,
        source text not null, ts integer not null, blob text not null, shared text, seq integer not null, primary key(user, id));
      create table if not exists consent_log(user integer not null references users(id) on delete cascade, at text, share text, version text);
      create table if not exists meta(k text primary key, v text);
      create table if not exists inbox(id integer primary key, rid text unique not null, sender text, recipients text,
        subject text, body_text text, body_html text, attachments text, received text not null, handled integer not null default 0);
      create table if not exists messages(id integer primary key, user integer references users(id) on delete cascade,
        email text, body text not null, device text, app text, created text not null, handled integer not null default 0);
    """)
    if "developer" not in [r[1] for r in c.execute("pragma table_info(users)")]:
        c.execute("alter table users add column developer integer not null default 0")
    if "space" not in [r[1] for r in c.execute("pragma table_info(users)")]:
        c.execute("alter table users add column space text")
    if c.execute("select 1 from users where space is null limit 1").fetchone():
        # names the account's journal folder: drawn here, so nothing a client chooses can reach an older folder
        c.execute("update users set space=lower(hex(randomblob(6))) where space is null")
        c.commit()
    # personal invite codes: one use each, tied to a key that only root holds (see /usr/local/lib/wha/invites.py)
    c.execute("""create table if not exists invites(id text primary key, code text unique not null, tail text not null,
        created text not null, used_at text, erased_at text)""")
    if "invite" not in [r[1] for r in c.execute("pragma table_info(users)")]:
        c.execute("alter table users add column invite text")
    # however the account is deleted, its key must go: the provisioner erases the keys marked here
    c.execute("""create trigger if not exists invite_erased after delete on users when old.invite is not null
        begin update invites set erased_at=strftime('%Y-%m-%dT%H:%M:%SZ','now') where id=old.invite; end""")
    mailroom.setup(c)
    telemetry.setup(c)
    c.execute("insert or ignore into meta values('secret', ?)", (secrets.token_hex(32),))
    c.commit()
    return c


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def personal_code(typed):
    """What was typed, as a personal code is stored: capitals, spaces and dashes do not matter."""
    return re.sub(r"[^a-z0-9]", "", typed.lower())


def slow_hash(auth, salt):
    return hashlib.scrypt(auth.encode(), salt=salt, n=2 ** 14, r=8, p=1, dklen=32)


def clean_share(v):
    return {s: bool(isinstance(v, dict) and v.get(s) is True) for s in SOURCES}


def limited(key, limit, window=600):
    with LOCK:
        t = time.time()
        hits = [x for x in HITS.get(key, []) if t - x < window]
        hits.append(t)
        HITS[key] = hits
        return len(hits) > limit


def download_mail(to):
    links = [("Mac with Apple Silicon", "/dl/wha-0.2.0-mac-arm64.dmg"), ("Intel Mac", "/dl/wha-0.2.0-mac-x64.dmg"),
             ("Windows 10 / 11", "/dl/wha-0.2.0-windows-setup.exe")]
    intro = "Open this on your computer, install wha., then sign in with this email address."
    foot = ("You received this because the link was requested in the wha. app for this address. "
            "If it wasn't you, ignore this message. Please don't reply: to reach us, use Help > Contact us in the app.")
    text = f"{intro}\n\n" + "".join(f"{name}: {SITE}{path}\n" for name, path in links) + f"\nAll downloads: {SITE}/download.html\n\n{foot}\n"
    rows = "".join(f'<p style="margin:0 0 10px"><a href="{SITE}{path}" style="display:inline-block;background:#8fb4ff;color:#0a1530;'
                   f'text-decoration:none;font-weight:600;padding:13px 22px;border-radius:12px">{name}</a></p>' for name, path in links)
    html = ('<div style="font-family:Helvetica,Arial,sans-serif;background:#060b18;color:#eef2fa;padding:32px 24px;border-radius:16px;max-width:480px">'
            '<p style="font-size:30px;font-weight:700;margin:0 0 18px">wha<span style="color:#8fb4ff">.</span></p>'
            f'<p style="font-size:16px;line-height:1.5;margin:0 0 22px">{intro}</p>{rows}'
            f'<p style="font-size:14px;margin:18px 0 0"><a href="{SITE}/download.html" style="color:#8fb4ff">All downloads</a></p>'
            f'<p style="font-size:12px;line-height:1.5;color:#9fb0d0;margin:24px 0 0">{foot}</p></div>')
    return {"from": MAIL_FROM, "to": [to], "subject": "Install wha. on your computer", "text": text, "html": html}


def send_mail(mail):
    """True once the provider has accepted the message. Nothing about it is logged."""
    r = urllib.request.Request("https://api.resend.com/emails", data=json.dumps(mail).encode(), method="POST",
                               headers={"Authorization": "Bearer " + RESEND_KEY, "Content-Type": "application/json", "User-Agent": "wha-sync/1.0"})
    try:
        with urllib.request.urlopen(r, timeout=20) as x:
            return x.status == 200
    except (urllib.error.URLError, TimeoutError, OSError):
        return False


def signed_by_resend(headers, raw):
    """Svix signature of a webhook call; calls older or newer than five minutes are refused."""
    mid, ts, given = (headers.get(h, "") for h in ("svix-id", "svix-timestamp", "svix-signature"))
    if not (WEBHOOK_SECRET and mid and ts.isdigit() and abs(time.time() - int(ts)) < 300):
        return False
    key = base64.b64decode(WEBHOOK_SECRET.removeprefix("whsec_"))
    good = base64.b64encode(hmac.new(key, f"{mid}.{ts}.".encode() + raw, "sha256").digest()).decode()
    return any(hmac.compare_digest(good.encode(), part.split(",", 1)[-1].encode()) for part in given.split())


def resend_get(path):
    r = urllib.request.Request(RESEND_API + path, headers={"Authorization": "Bearer " + READ_KEY, "User-Agent": "wha-sync/1.0"})
    with urllib.request.urlopen(r, timeout=20) as x:
        return json.load(x)


def store_mail(c, rid):
    """Reads one received e-mail and keeps it once. Attachments: names and sizes only."""
    if c.execute("select 1 from inbox where rid=?", (rid,)).fetchone():
        return False
    if c.execute("select count(*) from inbox").fetchone()[0] >= MAX_INBOX:
        raise OSError("inbox full")
    m = resend_get("/emails/receiving/" + rid)
    files = [{k: a.get(k) for k in ("filename", "content_type", "size")} for a in (m.get("attachments") or [])[:50]]
    c.execute("insert or ignore into inbox(rid,sender,recipients,subject,body_text,body_html,attachments,received,message_id) values(?,?,?,?,?,?,?,?,?)",
              (rid, str(m.get("from") or "")[:320], json.dumps((m.get("to") or [])[:50]), str(m.get("subject") or "")[:1000],
               str(m.get("text") or "")[:MAX_MAIL_TEXT], str(m.get("html") or "")[:MAX_MAIL_TEXT], json.dumps(files),
               str(m.get("created_at") or now()), str(m.get("message_id") or "")[:600]))
    c.commit()
    return True


class Fail(Exception):
    def __init__(self, code, error):
        self.code, self.error = code, error


class H(BaseHTTPRequestHandler):
    server_version = "wha-sync"

    def log_message(self, fmt, *args):  # never log queries: they carry e-mail addresses
        pass

    def out(self, code, body):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(raw)

    def body(self):
        if self.headers.get("Content-Type", "").split(";")[0] != "application/json":
            raise Fail(415, "json only")
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise Fail(411, "length required")
        if not 0 < n <= MAX_BODY:
            raise Fail(413, "too large")
        try:
            v = json.loads(self.rfile.read(n))
        except ValueError:
            raise Fail(400, "bad json")
        if not isinstance(v, dict):
            raise Fail(400, "bad json")
        return v

    def who(self):
        return self.headers.get("Cf-Connecting-Ip") or self.client_address[0]

    def user(self, c):
        a = self.headers.get("Authorization", "")
        row = a.startswith("Bearer ") and c.execute(
            "select u.id, u.email, u.share, u.developer from tokens t join users u on u.id=t.user where t.hash=?",
            (hashlib.sha256(a[7:].encode()).hexdigest(),)).fetchone()
        if not row:
            raise Fail(401, "sign in again")
        return {"id": row[0], "email": row[1], "share": clean_share(json.loads(row[2])), "developer": bool(row[3])}

    def incoming_mail(self, c):
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise Fail(411, "length required")
        if not 0 < n <= 1024 * 1024:
            raise Fail(413, "too large")
        raw = self.rfile.read(n)
        if not signed_by_resend(self.headers, raw):
            raise Fail(401, "bad signature")
        try:
            event = json.loads(raw)
            if event.get("type") != "email.received":
                return self.out(200, {"ignored": True})
            rid = str(event["data"]["email_id"])
        except (ValueError, KeyError, TypeError, AttributeError):
            raise Fail(400, "bad event")
        if not re.fullmatch(r"[0-9a-zA-Z-]{8,80}", rid):
            raise Fail(400, "bad event")
        try:
            store_mail(c, rid)
        except (urllib.error.URLError, OSError, ValueError):
            raise Fail(502, "not stored")  # Resend calls again later
        return self.out(200, {"stored": True})

    def accounts(self, c, method, url):
        """Owner's account list and the three actions of /admin: change e-mail, sign out everywhere, delete.
        The owner's own account (developer=1) can never be deleted or renamed from here."""
        if (method, url.path) == ("GET", "/internal/accounts"):
            rows = c.execute("""select u.id,u.email,u.developer,u.created,u.space,i.tail,
                (select count(*) from items where user=u.id),(select count(*) from tokens where user=u.id),
                (select max(created) from tokens where user=u.id)
                from users u left join invites i on i.id=u.invite order by u.id""").fetchall()
            return self.out(200, {"accounts": [{"id": r[0], "email": r[1], "owner": bool(r[2]), "created": r[3],
                "space": "u%dx%s" % (r[0], r[4]) if r[4] else "", "key": r[5], "items": r[6], "devices": r[7], "signin": r[8]} for r in rows]})
        if method != "POST" or url.path not in ("/internal/accounts/email", "/internal/accounts/signout", "/internal/accounts/delete"):
            raise Fail(404, "not found")
        v = self.body()
        uid = v.get("id")
        row = c.execute("select email,developer from users where id=?", (uid,)).fetchone() if isinstance(uid, int) else None
        if not row:
            raise Fail(404, "no such account")
        action = url.path.rsplit("/", 1)[1]
        if action == "signout":
            c.execute("delete from tokens where user=?", (uid,))
            c.commit()
            return self.out(200, {"ok": True})
        if row[1]:
            raise Fail(403, "the owner's account cannot be changed here")
        if action == "email":
            new = str(v.get("email", "")).strip().lower()
            if not EMAIL.match(new):
                raise Fail(400, "invalid email")
            if c.execute("select 1 from users where email=? and id<>?", (new, uid)).fetchone():
                raise Fail(409, "already used")
            c.execute("update users set email=? where id=?", (new, uid))
            c.commit()
            return self.out(200, {"ok": True})
        if str(v.get("confirm", "")).strip().lower() != row[0].lower():  # the page makes the owner type the address
            raise Fail(400, "confirmation does not match")
        forget(c, uid)  # tokens, journal, consent and messages go with it; the provisioner erases the folder
        c.commit()
        return self.out(200, {"ok": True})

    def mailbox(self, c, method, url):
        if not (ADMIN_KEY and hmac.compare_digest(self.headers.get("X-Admin-Key", "").encode(), ADMIN_KEY.encode())):
            raise Fail(404, "not found")
        if url.path.startswith("/internal/accounts"):
            return self.accounts(c, method, url)
        if (method, url.path) == ("GET", "/internal/mail"):
            return self.out(200, {"threads": mailroom.threads(c)})
        if method != "POST" or url.path not in ("/internal/mail/reply", "/internal/mail/handled"):
            raise Fail(404, "not found")
        v = self.body()
        kind, ref = v.get("kind"), v.get("id")
        if kind not in ("inbox", "messages") or not isinstance(ref, int):
            raise Fail(400, "bad request")
        if url.path.endswith("/handled"):
            c.execute(f"update {kind} set handled=? where id=?", (int(v.get("handled") is True), ref))
            c.commit()
            return self.out(200, {"ok": True})
        text = str(v.get("body", "")).strip()
        if not text or len(text) > mailroom.MAX_REPLY:
            raise Fail(400, "empty or too long")
        draft = mailroom.compose(c, kind, ref, text)
        if not draft:
            raise Fail(404, "not found")
        peer, ours, mail = draft
        if not EMAIL.match(peer):
            raise Fail(400, "no address to reply to")
        if limited("reply", 60, 3600):
            raise Fail(429, "too many replies")
        if not RESEND_KEY or not send_mail(mail):
            raise Fail(502, "e-mail could not be sent")
        c.execute("insert into replies(peer,sender,subject,body,kind,ref,sent) values(?,?,?,?,?,?,?)",
                  (peer, ours, mail["subject"], text, kind, ref, now()))
        c.execute(f"update {kind} set handled=1 where id=?", (ref,))
        c.commit()
        return self.out(200, {"sent": True, "to": peer})

    def admin(self, c, method, url):
        """For the management interface: the owner's account only."""
        if (method, url.path) == ("GET", "/api/admin/inbox"):
            cols = ("id", "sender", "recipients", "subject", "text", "html", "attachments", "received", "handled")
            rows = c.execute("select id,sender,recipients,subject,body_text,body_html,attachments,received,handled from inbox order by id desc limit 100")
            out = [dict(zip(cols, r)) for r in rows]
            for m in out:
                m.update(recipients=json.loads(m["recipients"]), attachments=json.loads(m["attachments"]), handled=bool(m["handled"]))
            return self.out(200, {"emails": out})
        if (method, url.path) == ("GET", "/api/admin/messages"):
            cols = ("id", "user", "email", "body", "device", "app", "created", "handled")
            rows = c.execute("select id,user,email,body,device,app,created,handled from messages order by id desc limit 200")
            return self.out(200, {"messages": [{**dict(zip(cols, r)), "handled": bool(r[7])} for r in rows]})
        if (method, url.path) == ("POST", "/api/admin/handled"):
            v = self.body()
            if v.get("kind") not in ("inbox", "messages") or not isinstance(v.get("id"), int):
                raise Fail(400, "bad request")
            n = c.execute(f"update {v['kind']} set handled=? where id=?", (int(v.get("handled") is True), v["id"])).rowcount
            c.commit()
            if not n:
                raise Fail(404, "not found")
            return self.out(200, {"ok": True})
        raise Fail(404, "not found")

    def handle_one(self, method):
        c = db()
        try:
            url = urlparse(self.path)
            route = (method, url.path)
            if route == ("GET", "/api/health"):
                return self.out(200, {"ok": True})
            if route == ("GET", "/api/salt"):
                if limited("salt" + self.who(), 60):
                    raise Fail(429, "too many requests")
                email = parse_qs(url.query).get("email", [""])[0].strip().lower()
                row = c.execute("select salt from users where email=?", (email,)).fetchone()
                secret = c.execute("select v from meta where k='secret'").fetchone()[0]
                # unknown addresses get a stable decoy, so this cannot be used to list accounts
                return self.out(200, {"salt": row[0] if row else hmac.new(secret.encode(), email.encode(), "sha256").hexdigest()[:32]})
            if route in (("POST", "/api/signup"), ("POST", "/api/login")):
                if limited("auth" + self.who(), 20):
                    raise Fail(429, "too many requests")
                v = self.body()
                email = str(v.get("email", "")).strip().lower()
                auth, device = str(v.get("auth", "")), str(v.get("device", ""))[:60]
                if not EMAIL.match(email) or not HEX64.match(auth):
                    raise Fail(400, "invalid email or password")
                if url.path == "/api/signup":
                    typed = str(v.get("invite", "")).strip()[:80]
                    personal = c.execute("select id, used_at from invites where code=?", (personal_code(typed),)).fetchone()
                    if personal and personal[1]:
                        raise Fail(403, "wrong invite code")
                    if not personal and INVITE and not hmac.compare_digest(typed.encode(), INVITE.encode()):
                        raise Fail(403, "wrong invite code")
                    salt = str(v.get("salt", ""))
                    if not HEX32.match(salt):
                        raise Fail(400, "bad salt")
                    if v.get("accept") != CONSENT_VERSION:
                        raise Fail(400, "terms not accepted")
                    pw_salt = secrets.token_bytes(16)
                    hashed = slow_hash(auth, pw_salt)
                    # one transaction: a code is spent only if the account is created, and only once
                    if personal and not c.execute("update invites set used_at=? where id=? and used_at is null", (now(), personal[0])).rowcount:
                        raise Fail(403, "wrong invite code")
                    try:
                        uid = c.execute("insert into users(email,salt,pw_salt,pw,consent_version,created,space,invite) values(?,?,?,?,?,?,?,?)",
                                        (email, salt, pw_salt, hashed, CONSENT_VERSION, now(), secrets.token_hex(6),
                                         personal[0] if personal else None)).lastrowid
                    except sqlite3.IntegrityError:
                        raise Fail(409, "this address already has an account")
                else:
                    if limited("login" + email, 10):
                        raise Fail(429, "too many requests")
                    row = c.execute("select id, pw_salt, pw from users where email=?", (email,)).fetchone()
                    if not row or not hmac.compare_digest(slow_hash(auth, row[1]), row[2]):
                        raise Fail(401, "wrong email or password")
                    uid = row[0]
                token = secrets.token_urlsafe(32)
                c.execute("insert into tokens values(?,?,?,?)", (hashlib.sha256(token.encode()).hexdigest(), uid, device, now()))
                c.commit()
                return self.out(200, {"token": token})
            if url.path.startswith("/internal/"):
                return self.mailbox(c, method, url)
            if route == ("POST", "/api/resend-inbound"):
                return self.incoming_mail(c)

            if route == ("POST", "/api/contact"):
                if limited("contact" + self.who(), 5):
                    raise Fail(429, "too many messages, try again later")
                if int(self.headers.get("Content-Length") or 0) > 20_000:
                    raise Fail(413, "message too long")
                v = self.body()
                text = str(v.get("message", "")).strip()
                if not text or len(text) > MAX_MESSAGE:
                    raise Fail(400, "empty or too long message")
                u = self.user(c) if self.headers.get("Authorization") else None
                email = u["email"] if u else str(v.get("email", "")).strip().lower()
                if email and not EMAIL.match(email):
                    raise Fail(400, "invalid email")
                if c.execute("select count(*) from messages").fetchone()[0] >= MAX_MESSAGES:
                    raise Fail(507, "inbox full")
                c.execute("insert into messages(user,email,body,device,app,created) values(?,?,?,?,?,?)",
                          (u["id"] if u else None, email or None, text, str(v.get("device", ""))[:60], str(v.get("app", ""))[:30], now()))
                c.commit()
                return self.out(200, {"ok": True})

            u = self.user(c)
            if route == ("GET", "/api/me"):
                n, size = c.execute("select count(*), coalesce(sum(length(blob)),0) from items where user=?", (u["id"],)).fetchone()
                developer = c.execute("select developer from users where id=?", (u["id"],)).fetchone()[0]
                space = c.execute("select space from users where id=?", (u["id"],)).fetchone()[0]
                # "space" names this account's journal folder: random, never reused even if the number is
                return self.out(200, {"email": u["email"], "share": u["share"], "items": n, "bytes": size, "developer": bool(developer), "plain": bool(developer),
                                      "id": u["id"], "space": "u%dx%s" % (u["id"], space)})
            if route == ("POST", "/api/email-link"):
                # only ever to the account's own address, a few times an hour
                if limited("link%d" % u["id"], 3, 3600) or limited("linkip" + self.who(), 10, 3600):
                    raise Fail(429, "already sent, try again later")
                if not RESEND_KEY:
                    raise Fail(503, "e-mail is not set up")
                if not send_mail(download_mail(u["email"])):
                    raise Fail(502, "e-mail could not be sent")
                return self.out(200, {"sent": True})
            if url.path.startswith("/api/admin/"):
                if not u["developer"]:
                    raise Fail(403, "not allowed")
                return self.admin(c, method, url)
            if route == ("POST", "/api/logout"):
                c.execute("delete from tokens where hash=?", (hashlib.sha256(self.headers["Authorization"][7:].encode()).hexdigest(),))
                c.commit()
                return self.out(200, {"ok": True})
            if route == ("PUT", "/api/consent"):
                share = clean_share(self.body().get("share"))
                c.execute("update users set share=? where id=?", (json.dumps(share), u["id"]))
                c.execute("insert into consent_log values(?,?,?,?)", (u["id"], now(), json.dumps(share), CONSENT_VERSION))
                for source, on in share.items():
                    if not on:
                        c.execute("update items set shared=null where user=? and source=? and blob!='plain'", (u["id"], source))
                c.commit()
                return self.out(200, {"share": share})
            if route == ("POST", "/api/items"):
                items = self.body().get("items")
                if not isinstance(items, list) or not 0 < len(items) <= 50:
                    raise Fail(400, "1 to 50 items")
                used = c.execute("select coalesce(sum(length(blob)+coalesce(length(shared),0)),0) from items where user=?", (u["id"],)).fetchone()[0]
                quota = PLAIN_QUOTA if u["developer"] else MAX_PER_ACCOUNT
                seq = c.execute("select coalesce(max(seq),0) from items where user=?", (u["id"],)).fetchone()[0]
                for it in items:
                    if not (isinstance(it, dict) and HEX64.match(str(it.get("id", ""))) and it.get("source") in SOURCES
                            and isinstance(it.get("ts"), int) and isinstance(it.get("blob"), str) and it["blob"]):
                        raise Fail(400, "bad item")
                    plain = it["blob"] == "plain"  # readable, owner's account only
                    if plain and not (u["developer"] and isinstance(it.get("shared"), dict) and isinstance(it["shared"].get("data"), str)):
                        raise Fail(400, "bad item")
                    shared = it.get("shared") if plain or u["share"][it["source"]] else None  # refused unless agreed
                    used += len(it["blob"]) + (len(json.dumps(shared)) if shared is not None else 0)
                    if used > quota:
                        raise Fail(507, "storage full")
                    seq += 1
                    c.execute("insert into items values(?,?,?,?,?,?,?) on conflict(user,id) do update set ts=excluded.ts, blob=excluded.blob, shared=excluded.shared, seq=excluded.seq",
                              (u["id"], it["id"], it["source"], it["ts"], it["blob"], json.dumps(shared) if shared is not None else None, seq))
                c.commit()
                return self.out(200, {"stored": len(items)})
            if route == ("GET", "/api/items"):
                try:
                    since = int(parse_qs(url.query).get("since", ["0"])[0])
                except ValueError:
                    raise Fail(400, "bad since")
                rows, size = [], 0
                for r in c.execute("select id,source,ts,blob,seq,shared from items where user=? and seq>? order by seq limit 200", (u["id"], since)):
                    rows.append({"id": r[0], "source": r[1], "ts": r[2], "blob": r[3], "seq": r[4]})
                    if r[3] == "plain":
                        rows[-1]["content"] = json.loads(r[5])
                    size += len(r[3]) + (len(r[5]) if r[3] == "plain" else 0)
                    if size > MAX_BODY:
                        break
                return self.out(200, {"items": rows})
            if method == "DELETE" and url.path.startswith("/api/items/"):
                c.execute("delete from items where user=? and id=?", (u["id"], url.path[len("/api/items/"):]))
                c.commit()
                return self.out(200, {"ok": True})
            if route == ("POST", "/api/telemetry"):
                if limited("tele%d" % u["id"], 120, 600):
                    raise Fail(429, "too many requests")
                n = telemetry.store(c, u["id"], self.body())
                if n is None:
                    raise Fail(400, "1 to 200 records")
                return self.out(200, {"stored": n})
            if route == ("DELETE", "/api/account"):
                forget(c, u["id"])
                c.commit()
                return self.out(200, {"ok": True})
            raise Fail(404, "not found")
        except Fail as e:
            self.out(e.code, {"error": e.error})
        finally:
            c.close()

    def do_GET(self): self.handle_one("GET")
    def do_POST(self): self.handle_one("POST")
    def do_PUT(self): self.handle_one("PUT")
    def do_DELETE(self): self.handle_one("DELETE")


def stats():
    for r in db().execute("select u.email, u.created, count(i.id), coalesce(sum(length(i.blob)),0), count(i.shared), u.share from users u left join items i on i.user=u.id group by u.id"):
        print(f"{r[0]}  since {r[1][:10]}  items {r[2]}  {r[3] / 1e6:.1f} MB  shared {r[4]}  consent {r[5]}")


def set_developer(email, on):
    c = db()
    n = c.execute("update users set developer=? where email=?", (int(on), email.strip().lower())).rowcount
    c.commit()
    print("done" if n else "no such account")
    return n


def messages():
    for r in db().execute("select id, created, coalesce(email,'(no address)'), device, app, handled, body from messages order by id"):
        print(f"#{r[0]}  {r[1]}  {r[2]}  {r[3]}  {r[4]}{'  handled' if r[5] else ''}\n    {r[6]}")


def inbox():
    for r in db().execute("select id, received, sender, recipients, subject, handled from inbox order by id"):
        print(f"#{r[0]}  {r[1]}  {r[2]} -> {', '.join(json.loads(r[3]))}{'  handled' if r[5] else ''}\n    {r[4]}")


def inbox_pull():
    c = db()
    n = sum(store_mail(c, m["id"]) for m in resend_get("/emails/receiving?limit=100").get("data", []))
    print(n, "e-mails added")


def export_shared(out):
    """One folder per consenting account, named by a number rather than by the e-mail address."""
    n = 0
    for uid, source, ts, shared in db().execute("select user, source, ts, shared from items where shared is not null order by user, ts"):
        folder = os.path.join(out, f"user-{uid:05d}")
        os.makedirs(folder, mode=0o700, exist_ok=True)
        with open(os.path.join(folder, source + ".jsonl"), "a") as f:
            f.write(json.dumps({"ts": ts, **json.loads(shared)}, ensure_ascii=False) + "\n")
        n += 1
    print(n, "shared items exported to", out)


if __name__ == "__main__":
    if sys.argv[1:2] == ["stats"]:
        stats()
    elif sys.argv[1:2] == ["developer"] and len(sys.argv) == 4 and sys.argv[3] in ("on", "off"):
        set_developer(sys.argv[2], sys.argv[3] == "on")
    elif sys.argv[1:2] == ["messages"]:
        messages()
    elif sys.argv[1:2] == ["inbox"]:
        inbox()
    elif sys.argv[1:2] == ["inbox-pull"]:
        inbox_pull()
    elif sys.argv[1:2] == ["export-shared"] and len(sys.argv) == 3:
        export_shared(sys.argv[2])
    else:
        ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", 3040))), H).serve_forever()
