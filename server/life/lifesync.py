"""Mac journal -> server, incremental (route /bracelet/api/life). Standard library only.

PUT  /bracelet/api/life   one numbered batch (gzip JSON), headers X-Life-Stream, X-Life-Seq, X-SHA256; the 200 is the
                          acknowledgement: the batch is on disk (fsync), validated, and will not be asked for twice.
GET  /bracelet/api/life   header X-Life-Stream: {stored_through, applied_through, pending}.
Only the owner's dedicated key (DATA/life_key) opens it: no account token, not even the owner's upload key, does.
The batches wait in DATA/life-spool; life_apply.py (another unit, the only one allowed to write life.db) applies them in order.
Everything in a batch is data: it is checked for shape and size, never interpreted."""
import gzip, hashlib, hmac, io, json, os, re, shutil
from pathlib import Path

FIELDS = ("source", "uid", "kind", "start_ms", "end_ms", "thread", "person", "handle", "direction", "title", "text", "extra")
INTS = ("start_ms", "end_ms")
MAX_BODY = 8 * 1024 * 1024
MAX_RAW = 48 * 1024 * 1024
MAX_ITEMS = 5000
MAX_FIELD = 200_000
STREAM = re.compile(r"[0-9a-f]{16,32}")
SOURCE = re.compile(r"[a-z_]{1,30}")
NAME = re.compile(r"([0-9a-f]{16,32})_(\d{9})\.json\.gz")


def spool(data):
    return Path(data) / "life-spool"


def authorized(header, data):
    """True only for the dedicated key. A missing or empty key file closes the route."""
    try:
        key = (Path(data) / "life_key").read_text().strip()
    except OSError:
        return False
    given = header[7:] if header.startswith("Bearer ") else ""
    return len(key) >= 32 and hmac.compare_digest(given.encode(), key.encode())


def _text(v, limit=MAX_FIELD):
    return v is None or (isinstance(v, str) and len(v) <= limit and "\x00" not in v)


def validate(body, stream, seq):
    """The decoded batch, or raises ValueError (message without any content)."""
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(body)) as g:
            raw = g.read(MAX_RAW + 1)
    except (OSError, EOFError, ValueError):
        raise ValueError("not gzip")
    if len(raw) > MAX_RAW:
        raise ValueError("too large")
    try:
        batch = json.loads(raw)
    except ValueError:
        raise ValueError("not json")
    if not isinstance(batch, dict) or batch.get("stream") != stream or batch.get("seq") != seq:
        raise ValueError("wrong stream or number")
    items, people = batch.get("items", []), batch.get("people", [])
    if not isinstance(items, list) or not isinstance(people, list) or len(items) + len(people) > MAX_ITEMS:
        raise ValueError("bad lists")
    for it in items:
        if not isinstance(it, dict) or set(it) - set(FIELDS) or not all(k in it for k in ("source", "uid", "kind")):
            raise ValueError("bad item")
        if not isinstance(it["source"], str) or not SOURCE.fullmatch(it["source"]) or not isinstance(it["uid"], str) or not it["uid"] or not it["kind"]:
            raise ValueError("bad item")
        for k in INTS:
            if it.get(k) is not None and (type(it[k]) is not int or abs(it[k]) > 1 << 53):
                raise ValueError("bad item")
        if not all(_text(it.get(k)) for k in FIELDS if k not in INTS):
            raise ValueError("bad item")
    for p in people:
        if not (isinstance(p, list) and len(p) == 3 and all(isinstance(x, str) and 0 < len(x) <= 2000 for x in p)):
            raise ValueError("bad person")
    return batch


def _fsync_dir(path):
    fd = os.open(str(path), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def applied_through(data, stream):
    try:
        return int(json.loads((spool(data) / "state.json").read_text()).get(stream, {}).get("applied_through", 0))
    except (OSError, ValueError, AttributeError, TypeError):
        return 0


def state(data, stream):
    folder = spool(data)
    applied = applied_through(data, stream)
    held = set()
    if folder.is_dir():
        for p in folder.iterdir():
            m = NAME.fullmatch(p.name)
            if m and m.group(1) == stream:
                held.add(int(m.group(2)))
    stored = applied
    while stored + 1 in held:
        stored += 1
    return {"stored_through": stored, "applied_through": applied, "pending": len([s for s in held if s > applied])}


def store(data, stream, seq, body, sha_header, min_free=5 * 1024 ** 3):
    """(http status, reply). Idempotent: the same batch twice is acknowledged twice, a different one under the same number is refused."""
    if not STREAM.fullmatch(stream or "") or not isinstance(seq, int) or not 1 <= seq <= 10 ** 9:
        return 400, {"error": "bad stream or number"}
    digest = hashlib.sha256(body).hexdigest()
    if not hmac.compare_digest((sha_header or "").lower(), digest):
        return 422, {"error": "checksum mismatch"}
    try:
        validate(body, stream, seq)
    except ValueError as e:
        return 422, {"error": str(e)}
    folder = spool(data)
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{stream}_{seq:09d}.json.gz"
    if seq <= applied_through(data, stream):
        return 200, {"stream": stream, "seq": seq, "sha256": digest, "duplicate": True}
    if target.exists():
        same = hashlib.sha256(target.read_bytes()).hexdigest() == digest
        return (200, {"stream": stream, "seq": seq, "sha256": digest, "duplicate": True}) if same else (409, {"error": "number already used"})
    if shutil.disk_usage(folder).free - len(body) < min_free:
        return 507, {"error": "disk full"}
    tmp = folder / f".{target.name}.{os.getpid()}.tmp"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(body)
            f.flush()
            os.fsync(f.fileno())
        os.replace(str(tmp), str(target))
        _fsync_dir(folder)
    finally:
        if tmp.exists():
            tmp.unlink()
    return 200, {"stream": stream, "seq": seq, "sha256": digest, "duplicate": False}
