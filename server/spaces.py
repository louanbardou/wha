"""Who a request belongs to. The owner keeps the original journal ($DATA); every other wha. account has its own
folder under $SPACES, prepared by provision.py, and nothing else. The caller never chooses the folder: it comes
from the account service's answer about the token."""
import hashlib, hmac, json, os, re, secrets, shutil, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path

SPACES = Path(os.environ.get("SPACES", "/var/lib/wha/users"))
CONTROL = Path(os.environ.get("CONTROL", SPACES.parent / "control"))
GUEST_FREE = int(os.environ.get("GUEST_FREE", 30 * 1024 ** 3))
ACCOUNTS = os.environ.get("ACCOUNTS_URL", "")  # empty: no accounts, only the owner's keys work
NAME = re.compile(r"u[0-9]{1,9}x[0-9a-f]{12}")
QUOTA = int(os.environ.get("SPACE_QUOTA", 5 * 1024 ** 3))
VOICE_MAX = 3 * 1024 * 1024
KEEP_S = 30  # an answer about a token is trusted this long
_known, _sizes, _lock = {}, {}, threading.Lock()


class Space:
    def __init__(self, data, owner, legacy=False, ask=None, ready=True, read_token=None):
        self.data, self.owner, self.legacy, self.ask, self.ready = data, owner, legacy, ask, ready
        self.read_token = read_token


def control(name):
    """Root-owned, read only here: what says where an account's services are and which key opens them."""
    return CONTROL / name


def bearer(path):
    return "Bearer " + path.read_text().strip()


def is_key(authorization, path):
    try:
        return hmac.compare_digest(authorization.encode("latin-1", "replace"), bearer(path).encode())
    except OSError:
        return False


def account(token):
    """The account behind a wha. token, or None."""
    if not ACCOUNTS:
        return None
    key, now = hashlib.sha256(token.encode()).hexdigest(), time.time()
    with _lock:
        hit = _known.get(key)
        if hit and now - hit[0] < KEEP_S:
            return hit[1]
    try:
        request = urllib.request.Request(ACCOUNTS, headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(request, timeout=10) as r:
            found = json.load(r)
    except urllib.error.HTTPError as e:
        if e.code != 401:
            return None  # not an answer about the token: ask again next time
        found = None
    except (OSError, ValueError):
        return None
    with _lock:
        if len(_known) > 2000:
            _known.clear()
        _known[key] = (now, found)
    return found


def identify(authorization, upload_key, owner_data):
    if hmac.compare_digest(authorization.encode("latin-1", "replace"), b"Bearer " + upload_key.encode()):
        return Space(owner_data, True, legacy=True)
    kind, _, token = authorization.partition(" ")
    if kind != "Bearer" or not re.fullmatch(r"[A-Za-z0-9_-]{20,100}", token):
        return None
    found = account(token)
    if not found:
        return None
    if found.get("developer") is True:
        return Space(owner_data, True)
    name = str(found.get("space", ""))
    if not NAME.fullmatch(name):
        return None
    data, port = SPACES / name, port_of(name)
    if port is None:
        return Space(data, False, ready=False)
    return Space(data, False, ask=f"http://127.0.0.1:{port}", read_token=control(name) / "read_token")


def port_of(name):
    try:
        port = int((control(name) / "port").read_text())
    except (OSError, ValueError):
        return None
    return port if 1024 <= port <= 65000 else None


# An agent key opens one account's journal (read only) and one account's task queue, nothing else.
AGENT = re.compile(r"Bearer wha_(owner|u[0-9]{1,9}x[0-9a-f]{12})_[A-Za-z0-9_-]{43}")


def agent_route(authorization, owner_data, owner_ask, owner_queue):
    """(question service, its header, task queue, its header) for an agent key; None when it is not one.
    The services themselves check the key; only the owner's, which predate accounts, need theirs swapped in."""
    m = AGENT.fullmatch(authorization or "")
    if not m:
        return None
    name = m.group(1)
    if name == "owner":
        try:
            known = (owner_data / "agent_key_hash").read_text().strip()
        except OSError:
            return None
        given = hashlib.sha256(authorization[7:].encode()).hexdigest()  # one fingerprint per line
        if not any([hmac.compare_digest(given, k) for k in known.split()]):
            return None
        swap = lambda file: bearer(owner_data / file) if (owner_data / file).is_file() else authorization
        return owner_ask, swap("ia_password"), owner_queue, swap("agent_queue_key")
    port = port_of(name)
    if port is None:
        return None
    return f"http://127.0.0.1:{port}", authorization, f"http://127.0.0.1:{port + 100}", authorization


def _private(path, text):
    handle, tmp = tempfile.mkstemp(dir=path.parent, prefix=".")  # a new file, 0600
    with os.fdopen(handle, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def agent_state(space):
    return {"set": (space.data / ("agent_key_hash" if space.owner else "queue/muse_key")).is_file()}


def agent_create(space):
    """A new key, replacing the previous one. Returned once; the owner's is kept only as a fingerprint."""
    name = "owner" if space.owner else space.data.name
    key = f"wha_{name}_{secrets.token_urlsafe(32)}"
    if space.owner:
        _private(space.data / "agent_key_hash", hashlib.sha256(key.encode()).hexdigest())
    else:
        _private(space.data / "ia.json", json.dumps({"enabled": True, "days": 0}))
        _private(space.data / "ia_password", key)
        _private(space.data / "queue" / "muse_key", key)
    return key


def agent_delete(space):
    for file in ("agent_key_hash",) if space.owner else ("ia_password", "ia.json", "queue/muse_key"):
        (space.data / file).unlink(missing_ok=True)


def full(space, more):
    """Other accounts stop well before the disk is full, so that the owner's recordings always fit."""
    if space.owner:
        return False
    return shutil.disk_usage(space.data).free - more < GUEST_FREE or over_quota(space, more)


def over_quota(space, more):
    if space.owner:
        return False
    now = time.time()
    at, size = _sizes.get(space.data, (0, 0))
    if now - at > 60:
        size = sum(p.stat().st_size for p in space.data.rglob("*") if p.is_file() and not p.is_symlink())
    _sizes[space.data] = (at if now - at <= 60 else now, size + more)
    return size + more > QUOTA


def healthy():
    return {"state": "ok", "checked_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "problems": []}


def no_music():
    """No music service is linked to this account: the phone keeps everything, without waiting."""
    return {"seen_ms": int(time.time() * 1000), "spans": []}


def voice_state(data):
    done = [n for n in (1, 2, 3) if (data / "voice" / f"phrase{n}.wav").is_file()]
    return {"sentences": done, "complete": len(done) == 3}


def voice_delete(data):
    for n in (1, 2, 3):
        (data / "voice" / f"phrase{n}.wav").unlink(missing_ok=True)
