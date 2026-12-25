#!/usr/bin/env python3
"""Run as root every 30 s. Each account other than the owner's gets a folder and its own sandboxed services;
when an account is deleted, its services stop and its folder is erased.

Groq key of an account (root-only store, bound read only into that account's services):
  keys/invite/<id>      the key given with a personal invite code (put there by invites.py)
  keys/account/<name>   what the account's services see. An account opened with a personal code gets that code's key
                        or nothing, never another one. The others (general code) use the owner's, as before."""
import json, os, pwd, re, secrets, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

SPACES = Path("/var/lib/wha/users")     # one folder per account, its services' only view of /var/lib
CONTROL = Path("/var/lib/wha/control")  # root-owned: ports and the keys the gateway uses; no account can change them
MAX_SPACES = 10
ACCOUNTS = os.environ.get("WHA_ACCOUNTS_DB", "/opt/wha/sync/data/sync.db")
KEYS = Path("/var/lib/wha/keys")        # root only
OWNER_KEY = Path("/var/lib/bracelet/groq_key")
INVITE_ID = re.compile(r"[0-9a-f]{16}")
GROQ_KEY = re.compile(r"gsk_[A-Za-z0-9]{20,200}")
NAME = re.compile(r"u[0-9]{1,9}x[0-9a-f]{12}")
UNITS = ("wha-queue@{}.service", "wha-ask@{}.service", "wha-worker@{}.service", "wha-voice@{}.service", "wha-transcribe@{}.service", "wha-overview@{}.timer")
PORTS = range(3100, 3200)


def accounts():
    """({folder name: (is the owner, personal invite id or None)}, ids of the keys to erase). Raises rather than answer half."""
    c = sqlite3.connect(f"file:{ACCOUNTS}?mode=ro", uri=True, timeout=30)
    try:
        c.execute("begin")  # both answers from the same moment
        found = {"u%dx%s" % (i, space): (bool(dev), invite) for i, space, dev, invite in
                 c.execute("select id, space, developer, invite from users where space is not null")}
        erased = [r[0] for r in c.execute("select id from invites where erased_at is not null")]
    finally:
        c.close()
    if not any(owner for owner, _ in found.values()):
        raise SystemExit("no owner account: nothing is touched")
    return found, erased


def read_key(path):
    """The key in this file, or "" (missing, a link, not a Groq key)."""
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "r") as f:
            key = f.read(300).strip()
    except (OSError, UnicodeDecodeError):
        return ""
    return key if GROQ_KEY.fullmatch(key) else ""


def give_key(name, invite, gid):
    """Writes in place: the running services keep seeing the same file."""
    if invite is None:
        key = read_key(OWNER_KEY)
        if not key:
            return  # the owner's file is being changed: leave what is there
    else:
        key = read_key(KEYS / "invite" / invite) if INVITE_ID.fullmatch(invite) else ""
    path = KEYS / "account" / name
    if not os.path.lexists(path):
        put(path, key, 0, gid, 0o440)
    elif path.read_text() != key:
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW), "w") as f:
            f.write(key)


def systemctl(*args):
    subprocess.run(["systemctl", *args], check=True, timeout=120)


def put(path, text, uid, gid, mode):
    """A new file only: nothing that already exists, link or not, is ever written to by root."""
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode), "w") as f:
        f.write(text)
        os.fchown(f.fileno(), uid, gid)
        os.fchmod(f.fileno(), mode)


def folder(path, uid, gid, mode):
    path.mkdir(mode=0o700)
    os.chown(path, uid, gid, follow_symlinks=False)
    os.chmod(path, mode)


def erase(name):
    systemctl("disable", "--now", "--quiet", *(u.format(name) for u in UNITS))
    subprocess.run(["systemctl", "stop", f"wha-overview@{name}.service"], timeout=120)
    for top in (CONTROL, SPACES):  # the control folder first: the gateway stops announcing the account
        if (top / name).is_dir():
            shutil.rmtree(top / name)
    (KEYS / "account" / name).unlink(missing_ok=True)


def prepare(name, user, invite):
    erase_partial = (SPACES / name).exists() or (CONTROL / name).exists()
    if erase_partial:  # an earlier attempt stopped half way: the account never saw it
        erase(name)
    used = {int(p.read_text().split("=")[1]) for p in CONTROL.glob("*/port.env")}
    port = next(p for p in PORTS if p not in used)
    space, control = SPACES / name, CONTROL / name
    # filled while still root's, handed over at the end: nobody else can have put anything in it
    folder(space, 0, 0, 0o700)
    inside = [space / n for n in ("segments", "journal", "claude", "queue")]
    for path in inside:
        folder(path, 0, 0, 0o700)
    read_token, publish = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
    files = {"token": secrets.token_urlsafe(32), "read_token": read_token,
             "transcribe.json": json.dumps({"enabled_since_ms": 0, "note": "set when the account is prepared"}),
             "claude_oauth_token": "", "groq_key": "",  # covered inside the sandbox only (see give_key)
             "task_publish_key": publish, "queue/publish_key": publish}
    for file, text in files.items():
        put(space / file, text, user.pw_uid, user.pw_gid, 0o600)
    for path in inside + [space]:
        os.chown(path, user.pw_uid, user.pw_gid, follow_symlinks=False)
    give_key(name, invite, user.pw_gid)  # before the services start: they need the file
    folder(control, 0, user.pw_gid, 0o750)
    put(control / "read_token", read_token, 0, user.pw_gid, 0o640)
    put(control / "port.env", f"PORT={port}\n", 0, user.pw_gid, 0o640)
    put(control / "ask.env", f"PORT={port}\nTASK_QUEUE_URL=http://127.0.0.1:{port + 100}/internal/publish\n", 0, user.pw_gid, 0o640)
    put(control / "queue.env", f"PORT={port + 100}\n", 0, user.pw_gid, 0o640)
    systemctl("enable", "--now", "--quiet", *(u.format(name) for u in UNITS))
    put(control / "port", str(port), 0, user.pw_gid, 0o640)  # last: the account is announced as ready


def main():
    (found, erased), user = accounts(), pwd.getpwnam("wha")
    failed = []
    for path in (KEYS, KEYS / "invite", KEYS / "account"):
        path.mkdir(mode=0o700, exist_ok=True)
    for invite in erased:  # the account was deleted: its key goes
        if INVITE_ID.fullmatch(invite):
            (KEYS / "invite" / invite).unlink(missing_ok=True)
    # erasing first: nothing below may keep a deleted account's data on the disk
    present = {p.name for top in (SPACES, CONTROL, KEYS / "account") for p in top.iterdir() if NAME.fullmatch(p.name) and not p.is_symlink()}
    for name in sorted(present - set(found)):
        try:
            erase(name)
            print("erased", name, flush=True)
        except Exception as e:
            failed.append(name)
            print("not erased", name, type(e).__name__, flush=True)
    for name, (owner, invite) in found.items():
        if not owner and (CONTROL / name / "port").exists():
            try:
                give_key(name, invite, user.pw_gid)
            except Exception as e:
                failed.append(name)
                print("key not written", name, type(e).__name__, flush=True)
    for name, (owner, invite) in found.items():
        if owner or (CONTROL / name / "port").exists():
            continue
        if sum(1 for _ in CONTROL.glob("*/port")) >= MAX_SPACES:
            print("no room for more accounts", flush=True)
            break
        try:
            prepare(name, user, invite)
            print("prepared", name, flush=True)
        except Exception as e:
            failed.append(name)
            print("not prepared", name, type(e).__name__, flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
