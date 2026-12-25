#!/usr/bin/env python3
"""Personal invite codes, each tied to one person's own Groq key. Run as root on the server.
  invites.py add FILE|-     one code per key (one key per line; - reads what is typed). The key is checked with Groq.
  invites.py list           codes, key endings, state
  invites.py remove ID      an unused code and its key, or the line of a code whose account was deleted
A key is erased when its account is deleted: to invite that person again, add the key again (new code)."""
import os, pwd, secrets, sqlite3, sys, time, urllib.error, urllib.request
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import provision

SITE = os.environ.get("WHA_PUBLIC_URL", "https://example.com").rstrip("/")
ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"  # no 0/o, 1/l/i


def shown(code):
    return "-".join(code[i:i + 4] for i in range(0, len(code), 4))


def database(sql, args=()):
    """As wha, so that no root-owned file ever appears next to the account database."""
    user = pwd.getpwnam("wha")
    os.setegid(user.pw_gid)
    os.seteuid(user.pw_uid)
    try:
        c = sqlite3.connect(f"file:{provision.ACCOUNTS}?mode=rw", uri=True, timeout=30)
        try:
            c.execute("PRAGMA secure_delete=ON")
            with c:
                return c.execute(sql, args).fetchall()
        finally:
            c.close()
    finally:
        os.seteuid(0)
        os.setegid(0)


def groq_accepts(key):
    r = urllib.request.Request("https://api.groq.com/openai/v1/models",
                               headers={"Authorization": "Bearer " + key, "User-Agent": "bracelet-client"})
    try:
        with urllib.request.urlopen(r, timeout=30) as x:
            return x.status == 200
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            return False
        raise


def add(key, check=True):
    key = key.strip()
    if not provision.GROQ_KEY.fullmatch(key):
        raise SystemExit("not a Groq key (gsk_...)")
    if key == provision.read_key(provision.OWNER_KEY):
        raise SystemExit(f"…{key[-4:]} is the owner's own key")
    if any(provision.read_key(p) == key for p in (provision.KEYS / "invite").glob("*")):
        raise SystemExit(f"…{key[-4:]} already has a code (invites.py list)")
    if check and not groq_accepts(key):
        raise SystemExit(f"Groq refuses the key …{key[-4:]}")
    invite, code = secrets.token_hex(8), "".join(secrets.choice(ALPHABET) for _ in range(12))
    path = provision.KEYS / "invite" / invite
    provision.put(path, key, 0, 0, 0o600)
    try:
        database("insert into invites(id,code,tail,created) values(?,?,?,?)",
                 (invite, code, key[-4:], time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
    except BaseException:
        path.unlink(missing_ok=True)
        raise
    print(f"{invite}  key …{key[-4:]}  code {shown(code)}  {SITE}/join?code={shown(code)}")


def main(argv):
    if os.geteuid() != 0:
        raise SystemExit("run with sudo")
    os.umask(0o077)
    for path in (provision.KEYS, provision.KEYS / "invite", provision.KEYS / "account"):
        path.mkdir(mode=0o700, exist_ok=True)
    if len(argv) >= 2 and argv[0] == "add":
        with (sys.stdin if argv[1] == "-" else open(argv[1])) as f:
            for line in f:
                if line.strip():
                    add(line, "--no-check" not in argv)
    elif argv == ["list"]:
        for invite, code, tail, used, erased in database("select id,code,tail,used_at,erased_at from invites order by rowid"):
            state = f"account deleted {erased}" if erased else f"used {used}" if used else "free"
            held = "key stored" if provision.read_key(provision.KEYS / "invite" / invite) else "NO KEY"
            print(f"{invite}  key …{tail}  code {shown(code)}  {state}  {held}")
    elif len(argv) == 2 and argv[0] == "remove":
        row = database("select used_at, erased_at from invites where id=?", (argv[1],))
        if not row:
            raise SystemExit("no such invite")
        if row[0][0] and not row[0][1]:
            raise SystemExit("an account uses it: delete the account instead")
        database("delete from invites where id=?", (argv[1],))
        (provision.KEYS / "invite" / argv[1]).unlink(missing_ok=True)
        print("removed")
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
