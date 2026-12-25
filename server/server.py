#!/usr/bin/env python3
"""Bracelet upload service (stdlib only). Listens on 127.0.0.1, behind the Cloudflare tunnel.

One journal per account (spaces.py): a wha. account token is accepted wherever a journal key is. The owner's
account, and the keys built into the owner's app, reach the original journal; every other account reaches only
its own folder and its own isolated question service.

PUT /bracelet/api/voice/<1|2|3>          one sentence of the voice profile (WAV)
GET /bracelet/api/voice, POST /bracelet/api/voice/delete
PUT /bracelet/api/segments/<name>.bseg   store one segment (idempotent), build a playable .ogg
GET /bracelet/api/segments                 list
GET /bracelet/api/files/<day>/<name>       download .bseg or .ogg
POST /bracelet/api/ask, /bracelet/api/task, /bracelet/api/delete  forwarded to the Ask service (read key)
POST /bracelet/api/marker                  double tap on the bracelet (upload key), committed before the 200
GET /bracelet/api/today, GET+PUT /bracelet/api/today/profile, POST /bracelet/api/today/feedback
                                           the day's tasks of the caller's own journal (agent/daily.py)
PUT/GET /bracelet/api/life                 the Mac's journal, incremental (lifesync.py): the owner's dedicated key only
GET /wha/tasks/next                      forwarded to the task queue (its own key)
GET /wha/tasks/<id>/files/<name>         attachment of a task, forwarded to the task queue (same key)
Everything else requires "Authorization: Bearer <token>". No audio file is ever deleted or overwritten.
"""
import hashlib, hmac, json, os, re, shutil, sqlite3, struct, sys, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import outputs, spaces
sys.path.insert(0, str(Path(__file__).resolve().parent / "life"))
import lifesync

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
TOKEN = (DATA / "token").read_text().strip()
PORT = int(os.environ.get("PORT", 3017))
ASK_URL = os.environ.get("ASK_URL", "http://127.0.0.1:3018/ask")
QUEUE_URL = os.environ.get("QUEUE_URL", "http://127.0.0.1:3019")
MAX_BODY = 8 * 1024 * 1024
MIN_FREE = int(os.environ.get("MIN_FREE", 5 * 1024 ** 3))  # full disk: refuse, the phone keeps its copy
NAME = re.compile(r"^rec_(\d{8})_\d{6}_\d{3}(_\d+)?\.bseg$")
FILE = re.compile(r"^/bracelet/api/files/(\d{8})/(rec_[0-9_a-f]+\.(bseg|ogg))$")
TASK_FILE = re.compile(r"/wha/tasks/t_[0-9a-f]{32}/files/(transcription\.txt|contexte\.txt)")
MARKER = re.compile(r"[0-9]{1,10}-[0-9]{1,10}")
MARKER_DAILY = int(os.environ.get("MARKER_DAILY_LIMIT", 100))  # new markers per 24 h
VOICE = re.compile(r"/bracelet/api/voice/([123])")


def parse_segment(b):
    """.bseg: 'BRAS', version 1, codec, u16, start ms u64; records: type u8, len u16, offset ms u32."""
    if len(b) < 16 or b[:4] != b"BRAS" or b[4] != 1:
        raise ValueError("bad header")
    info = {"start_ms": struct.unpack_from("<Q", b, 8)[0], "missing": 0, "last_offset_ms": 0}
    frames, i = [], 16
    while i + 7 <= len(b):
        kind, length, offset = struct.unpack_from("<BHI", b, i)
        body = b[i + 7:i + 7 + length]
        if len(body) < length:
            break
        info["last_offset_ms"] = max(info["last_offset_ms"], offset)
        if kind == 1:
            frames.append(body)
        elif kind == 2 and length == 4:
            info["missing"] += struct.unpack("<I", body)[0]
        i += 7 + length
    info["truncated"] = i != len(b)
    info["frames"] = len(frames)
    return info, frames


def _crc_table():
    out = []
    for n in range(256):
        r = n << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04C11DB7 if r & 0x80000000 else r << 1) & 0xFFFFFFFF
        out.append(r)
    return out


CRC = _crc_table()


def ogg_page(packets, granule, seq, flags):
    lacing, body = bytearray(), b"".join(packets)
    for p in packets:
        lacing += b"\xff" * (len(p) // 255) + bytes([len(p) % 255])
    page = bytearray(b"OggS" + struct.pack("<BBqIIIB", 0, flags, granule, 0x4F4D4931, seq, 0, len(lacing)) + lacing + body)
    crc = 0
    for byte in page:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ CRC[(crc >> 24) ^ byte]
    page[22:26] = struct.pack("<I", crc)
    return bytes(page)


def ogg_opus(frames):
    """RFC 7845 stream. Each frame is 960 samples at 48 kHz; gaps are not padded."""
    head = b"OpusHead" + struct.pack("<BBHIhB", 1, 1, 312, 16000, 0, 0)
    tags = b"OpusTags" + struct.pack("<I", 8) + b"bracelet" + struct.pack("<I", 0)
    out = ogg_page([head], 0, 0, 2) + ogg_page([tags], 0, 1, 0 if frames else 4)
    granule = 0
    for n, start in enumerate(range(0, len(frames), 50)):
        chunk = frames[start:start + 50]
        granule += 960 * len(chunk)
        out += ogg_page(chunk, granule, n + 2, 4 if start + 50 >= len(frames) else 0)
    return out


def write_atomic(path, data):
    tmp = path.with_name("." + path.name + ".tmp-" + os.urandom(4).hex())
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def store(name, body, data=None):
    info, frames = parse_segment(body)
    day = NAME.match(name).group(1)
    folder = (data or DATA) / "segments" / day
    folder.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256(body).hexdigest()
    target = folder / name
    if target.exists() and target.read_bytes() != body:  # never overwrite different content
        target = folder / f"{target.stem}_{digest[:12]}.bseg"
    if not target.exists():
        write_atomic(target, body)
    if not target.with_suffix(".ogg").exists():
        write_atomic(target.with_suffix(".ogg"), ogg_opus([f for f in frames if 0 < len(f) <= 400]))
    return {"stored": f"{day}/{target.name}", "sha256": digest, **info}


def store_listening(items, now=None, data=None):
    """How long the microphone listened, per recording session (id = its start, Unix s), in frames of
    19.84 ms, silences included. Reports only ever grow a session."""
    now = now or time.time()
    rows = []
    for item in items:
        session, frames = int(item["session"]), int(item["frames"])
        if not (now - 40 * 86400 < session < now + 3600) or not 0 <= frames <= 40 * 86400 * 51:
            raise ValueError("implausible session")
        rows.append((session, frames))
    db = sqlite3.connect((data or DATA) / "bracelet.db", timeout=30)
    try:
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS listening(session INTEGER PRIMARY KEY, frames INTEGER NOT NULL)")
            db.executemany("INSERT INTO listening VALUES(?,?) ON CONFLICT(session) DO UPDATE SET frames=MAX(frames, excluded.frames)", rows)
    finally:
        db.close()
    return len(rows)


def store_marker(body, now=None, data=None):
    """body: the decoded JSON of POST /bracelet/api/marker. Returns (HTTP status, payload). The Ask service
    (agent/markers.py) turns each row into a task; a known marker id changes nothing."""
    now = now or time.time()
    if not isinstance(body, dict):
        return 400, {"error": "bad marker"}
    marker_id, time_ms = body.get("marker_id"), body.get("time_ms")
    if (not isinstance(marker_id, str) or not MARKER.fullmatch(marker_id) or type(time_ms) is not int
            or not 0 < time_ms <= (now + 3600) * 1000):
        return 400, {"error": "bad marker"}
    db = sqlite3.connect((data or DATA) / "markers.db", timeout=30, isolation_level=None)
    try:
        db.execute("PRAGMA synchronous=EXTRA")  # on disk before the answer: the phone then forgets the marker
        db.execute("CREATE TABLE IF NOT EXISTS markers(marker_id TEXT PRIMARY KEY, time_ms INTEGER NOT NULL, received REAL NOT NULL)")
        db.execute("BEGIN IMMEDIATE")
        if not db.execute("SELECT 1 FROM markers WHERE marker_id=?", (marker_id,)).fetchone():
            if db.execute("SELECT COUNT(*) FROM markers WHERE received>?", (now - 86400,)).fetchone()[0] >= MARKER_DAILY:
                db.execute("ROLLBACK")
                return 429, {"error": "daily limit reached"}  # the phone keeps it and tries again
            db.execute("INSERT INTO markers VALUES(?,?,?)", (marker_id, time_ms, now))
        db.execute("COMMIT")
    finally:
        db.close()
    return 200, {"ok": True}


def forwarded(url, body, authorization, method=None):
    headers = {"Authorization": authorization}
    if body is not None:
        headers["Content-Type"] = "application/json"
    return urllib.request.Request(url, body, headers, method=method)


def voicecal():
    """agent/voicecal.py (stdlib part)."""
    here = Path(__file__).resolve().parent
    path = str(here / "pipeline" / "agent" if (here / "pipeline").is_dir() else here / "agent")
    if path not in sys.path:
        sys.path.append(path)
    import voicecal as module
    return module


class Handler(BaseHTTPRequestHandler):
    server_version = "bracelet"
    sys_version = ""
    timeout = 60

    def reply(self, code, payload=None, data=None, kind="application/json", headers=()):
        if data is None:
            data = json.dumps(payload or {}).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        """Whose journal this request writes to or reads, or None (already answered)."""
        space = spaces.identify(self.headers.get("Authorization", ""), TOKEN, DATA)
        if space is None:
            self.close_connection = True
            self.reply(401, {"error": "unauthorized"})
        elif not space.ready:
            self.close_connection = True
            self.reply(503, {"error": "your space is being prepared"})
        else:
            return space
        return None

    def journal(self, route, body=None, method=None):
        """Views, questions, tasks and deletions: handed to the question service of the caller's own journal."""
        given = self.headers.get("Authorization", "")
        base = ASK_URL.rsplit("/", 1)[0]
        space = None if spaces.is_key(given, DATA / "read_token") else spaces.identify(given, TOKEN, DATA)
        if space is not None and not space.legacy:
            if space.owner:
                given = spaces.bearer(DATA / "read_token")
            elif not space.ready:
                return self.reply(503, {"error": "your space is being prepared"})
            elif route == "/health":
                return self.reply(200, spaces.healthy())
            elif route.startswith("/music"):
                return self.reply(200, spaces.no_music())
            else:
                if route == "/task" and not (space.data / "queue" / "muse_key").is_file():
                    return self.reply(403, {"error": "no agent connected to this account"})
                base, given = space.ask, spaces.bearer(space.read_token)
        # an app key, or anything unknown: the question service of the owner decides, as before
        return self.forward(forwarded(base + route, body, given, method))

    def agent(self, change=None):
        """The account's key for its own agent: managed by its owner (account token, or the app's read key)."""
        given = self.headers.get("Authorization", "")
        if spaces.is_key(given, DATA / "read_token"):
            space = spaces.Space(DATA, True)
        else:
            space = spaces.identify(given, TOKEN, DATA)
            if space is None or space.legacy:  # the upload key must never open reading
                self.close_connection = True
                return self.reply(401, {"error": "unauthorized"})
        if not space.ready:
            return self.reply(503, {"error": "your space is being prepared"})
        if change == "create":
            return self.reply(200, {"key": spaces.agent_create(space)})
        if change == "delete":
            spaces.agent_delete(space)
        return self.reply(200, spaces.agent_state(space))

    def voice(self, space, **more):
        return self.reply(200, {**spaces.voice_state(space.data), **voicecal().voice_state(space.data), **more})

    def voice_data(self):
        """The journal whose voice print this request manages, or None (already answered). The upload key opens nothing."""
        if spaces.is_key(self.headers.get("Authorization", ""), DATA / "read_token"):
            return spaces.Space(DATA, True)
        space = self.allowed()
        if space and space.legacy:
            return self.reply(401, {"error": "unauthorized"})
        return space

    def voice_post(self):
        """POST /voice/consent|enrol|delete."""
        space = self.voice_data()
        if not space:
            return
        action = self.path.rsplit("/", 1)[1]
        try:
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length) or b"{}") if 0 <= length <= 1024 else None
            if action == "delete":
                spaces.voice_delete(space.data)
                voicecal().erase(space.data)
                return self.voice(space, deleted=True)
            if action == "consent":
                assert body["scope"] == "enrol" and body["granted"] in (True, False)
                assert not body["granted"] or body["text_version"] == voicecal().TEXT_VERSION
                voicecal().set_consent(space.data, body["granted"])
            else:
                done = voicecal().request_enrol(space.data, body["id"], body["start_ms"], body["end_ms"])
                if done != "ok":
                    return self.reply(409 if done == "consent" else 400, {"error": done})
        except (ValueError, TypeError, KeyError, AssertionError):
            return self.reply(400, {"error": "bad request"})
        except (sqlite3.Error, OSError) as e:
            print("voice: not done:", type(e).__name__, flush=True)
            return self.reply(503, {"error": "voice unavailable, try again"})
        return self.voice(space)

    def forward(self, request):
        try:
            with urllib.request.urlopen(request, timeout=200) as r:
                return self.reply(r.status, data=r.read())
        except urllib.error.HTTPError as e:
            return self.reply(e.code, data=e.read())
        except OSError:
            return self.reply(503, {"error": "agent unavailable"})

    def external_ai(self):
        """Forward /wha/ia to the isolated service, which checks its own password."""
        base, given = ASK_URL.rsplit("/", 1)[0], self.headers.get("Authorization", "")
        agent = spaces.agent_route(given, DATA, base, QUEUE_URL)
        if agent:  # that account's journal only
            base, given = agent[0], agent[1]
        headers = {"Authorization": given, "X-Client": self.headers.get("CF-Connecting-IP", "local")}
        request = urllib.request.Request(base + self.path[len("/wha"):], headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=120)
        except urllib.error.HTTPError as e:
            response = e
        except OSError:
            return self.reply(503, {"error": "unavailable"})
        data = response.read()
        self.send_response(response.status)
        for name in ("Content-Type", "WWW-Authenticate", "X-Robots-Tag"):
            if response.headers.get(name):
                self.send_header(name, response.headers[name])
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def mcp(self):
        """/wha/mcp: only an agent key, forwarded to that account's own service, which checks it again."""
        given = self.headers.get("Authorization", "")
        agent = spaces.agent_route(given, DATA, ASK_URL.rsplit("/", 1)[0], QUEUE_URL)
        if not agent:
            return self.reply(401, {"error": "unauthorized"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 2 <= length <= 65536:
            return self.reply(413, {"error": "bad size"})
        request = urllib.request.Request(agent[0] + "/ia/mcp", self.rfile.read(length), {
            "Authorization": agent[1], "Content-Type": "application/json",
            "X-Client": self.headers.get("CF-Connecting-IP", "local")})
        try:
            with urllib.request.urlopen(request, timeout=120) as r:
                return self.reply(r.status, data=r.read())
        except urllib.error.HTTPError as e:
            return self.reply(e.code, data=e.read())
        except OSError:
            return self.reply(503, {"error": "unavailable"})

    def task_queue(self):
        """Forward the public queue routes; the queue service checks its own key."""
        attachment = TASK_FILE.fullmatch(self.path)
        if self.path != "/wha/tasks/next" and not attachment:
            return self.reply(404, {"error": "not found"})
        base, given = QUEUE_URL, self.headers.get("Authorization", "")
        agent = spaces.agent_route(given, DATA, ASK_URL.rsplit("/", 1)[0], QUEUE_URL)
        if agent:  # that account's tasks only
            base, given = agent[2], agent[3]
        request = urllib.request.Request(base + self.path, headers={
            "Authorization": given,
            "X-Client": self.headers.get("CF-Connecting-IP", "local")})
        try:
            with urllib.request.urlopen(request, timeout=30) as r:
                status, data = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, data = e.code, e.read()
        except OSError:
            return self.reply(503, {"error": "unavailable"})
        if status == 204:
            self.send_response(204)
            self.send_header("Cache-Control", "no-store, private")
            return self.end_headers()
        if attachment and status == 200:
            return self.reply(status, data=data, kind="text/plain; charset=utf-8",
                              headers=[("Content-Disposition", f'attachment; filename="{attachment.group(1)}"'),
                                       ("X-Content-Type-Options", "nosniff")])
        self.reply(status, data=data)

    def marker(self):
        space = self.allowed()
        if not space:
            return
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 2 <= length <= 512:
            return self.reply(413, {"error": "bad size"})
        if spaces.full(space, length):
            return self.reply(507, {"error": "disk full"})
        try:
            body = json.loads(self.rfile.read(length))
        except (ValueError, RecursionError):
            return self.reply(400, {"error": "bad marker"})
        try:
            self.reply(*store_marker(body, data=space.data))
        except (sqlite3.Error, OSError) as e:
            print("marker: not stored:", type(e).__name__, flush=True)
            self.reply(503, {"error": "not stored"})

    def do_GET(self):
        route = self.path.split("?")[0]
        if route == "/bracelet/api/agent":
            return self.agent()
        if route == "/bracelet/api/life":
            return self.life_state()
        if route == "/bracelet/api/outputs":
            if self.allowed():  # verdicts are shared by every account: they hold device names, nothing else
                self.reply(200, {"classes": outputs.verdicts(DATA)})
            return
        if route == "/wha/mcp":  # no server-sent stream: POST only
            return self.reply(405, {"error": "use POST"}, headers=[("Allow", "POST")])
        if route == "/wha/ia" or route.startswith("/wha/ia/"):
            return self.external_ai()
        if route == "/wha/tasks" or route.startswith("/wha/tasks/"):
            return self.task_queue()
        if route in ("/bracelet/api/day", "/bracelet/api/conversation", "/bracelet/api/history", "/bracelet/api/health",
                     "/bracelet/api/music", "/bracelet/api/today", "/bracelet/api/today/profile", "/bracelet/api/recap", "/bracelet/api/screen"):
            return self.journal(self.path[len("/bracelet/api"):])  # the isolated service checks the key
        if route == "/bracelet/api/voice/ask":
            return self.voice_ask()
        if route == "/bracelet/api/voice":
            space = self.voice_data()
            return space and self.voice(space)
        space = self.allowed()
        if not space:
            return
        path = self.path.split("?")[0]
        if path == "/bracelet/api/voice":
            return self.voice(space)
        if path == "/bracelet/api/segments":
            files = sorted((space.data / "segments").glob("*/*.bseg"))
            return self.reply(200, {"count": len(files), "segments": [
                {"path": f"{p.parent.name}/{p.name}", "bytes": p.stat().st_size} for p in files[-500:]]})
        m = FILE.match(path)
        if m:
            f = space.data / "segments" / m.group(1) / m.group(2)
            if f.is_file():
                return self.reply(200, data=f.read_bytes(), kind="audio/ogg" if m.group(3) == "ogg" else "application/octet-stream")
        self.reply(404, {"error": "not found"})

    def voice_ask(self, answer=None):
        """"Was it you?": GET gives the question waiting (or null), POST {id, me: true|false|null} answers it."""
        space = self.voice_data()
        if not space:
            return
        if answer is None:
            return self.reply(200, {"ask": voicecal().pending(space.data)})
        ok = voicecal().answer(space.data, answer["id"], answer["me"])
        return self.reply(200 if ok else 404, {"ok": ok})

    def do_POST(self):
        """Forward questions, tasks and deletions to the isolated agent service, which checks its own read key."""
        self.close_connection = True
        if self.path == "/wha/mcp":
            return self.mcp()
        if self.path == "/bracelet/api/marker":
            return self.marker()
        if self.path in ("/bracelet/api/agent", "/bracelet/api/agent/delete"):
            return self.agent("delete" if self.path.endswith("delete") else "create")
        if self.path == "/bracelet/api/voice/ask":
            try:
                length = int(self.headers.get("Content-Length", ""))
                body = json.loads(self.rfile.read(length)) if 2 <= length <= 256 else None
                assert type(body["id"]) is int and body["me"] in (True, False, None)
            except (ValueError, TypeError, KeyError, AssertionError):
                return self.reply(400, {"error": "bad request"})
            return self.voice_ask(body)
        if self.path in ("/bracelet/api/voice/consent", "/bracelet/api/voice/enrol", "/bracelet/api/voice/delete"):
            return self.voice_post()
        limits = {"/bracelet/api/ask": 8192, "/bracelet/api/task": 32768, "/bracelet/api/delete": 8192,
                  "/bracelet/api/today/feedback": 16384,
                  "/bracelet/api/erase": 1024, "/bracelet/api/undo": 1024}
        if self.path not in limits:
            return self.reply(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 2 <= length <= limits[self.path]:
            return self.reply(413, {"error": "bad size"})
        body = self.rfile.read(length)
        return self.journal(self.path[len("/bracelet/api"):], body)

    def life_open(self):
        """The Mac's life journal route: its own key, nothing else (an account token or the upload key gets the same 401)."""
        self.close_connection = True
        if not lifesync.authorized(self.headers.get("Authorization", ""), DATA):
            self.reply(401, {"error": "unauthorized"})
            return None
        return self.headers.get("X-Life-Stream", "")

    def life_state(self):
        stream = self.life_open()
        if stream is not None:
            if not lifesync.STREAM.fullmatch(stream):
                return self.reply(400, {"error": "bad stream"})
            self.reply(200, lifesync.state(DATA, stream))

    def life_put(self):
        stream = self.life_open()
        if stream is None:
            return
        try:
            length, seq = int(self.headers.get("Content-Length", "")), int(self.headers.get("X-Life-Seq", ""))
        except ValueError:
            return self.reply(411, {"error": "length and number required"})
        if not 16 <= length <= lifesync.MAX_BODY:
            return self.reply(413, {"error": "bad size"})
        body = self.rfile.read(length)
        if len(body) != length:
            return self.reply(400, {"error": "incomplete"})
        try:
            self.reply(*lifesync.store(DATA, stream, seq, body, self.headers.get("X-SHA256", ""), MIN_FREE))
        except OSError as e:
            print("life: not stored:", type(e).__name__, flush=True)
            self.reply(503, {"error": "not stored"})

    def today_profile(self):
        """Handed to the caller's own question service, which checks the key (the upload key opens nothing there)."""
        self.close_connection = True
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 2 <= length <= 16384:
            return self.reply(413, {"error": "bad size"})
        return self.journal("/today/profile", self.rfile.read(length), "PUT")

    def do_PUT(self):
        if self.path == "/bracelet/api/life":
            return self.life_put()
        if self.path == "/bracelet/api/today/profile":
            return self.today_profile()
        space = self.allowed()
        if not space:
            return
        self.close_connection = True
        sentence = VOICE.fullmatch(self.path)
        if sentence:
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                return self.reply(411, {"error": "length required"})
            if not 1000 <= length <= spaces.VOICE_MAX:
                return self.reply(413, {"error": "bad size"})
            if spaces.full(space, length):
                return self.reply(507, {"error": "disk full"})
            body = self.rfile.read(length)
            if len(body) != length or body[:4] != b"RIFF" or body[8:12] != b"WAVE":
                return self.reply(400, {"error": "not a recording"})
            folder = space.data / "voice"
            folder.mkdir(parents=True, exist_ok=True)
            write_atomic(folder / f"phrase{sentence.group(1)}.wav", body)
            return self.voice(space)
        if self.path == "/bracelet/api/outputs":
            try:
                length = int(self.headers.get("Content-Length", ""))
                assert 2 <= length <= 8192
                items = json.loads(self.rfile.read(length))["outputs"]
                assert isinstance(items, list)
                return self.reply(200, {"new": outputs.record(items, data=DATA)})
            except (ValueError, KeyError, TypeError, AssertionError, sqlite3.Error):
                return self.reply(400, {"error": "bad report"})
        if self.path == "/bracelet/api/listening":
            try:
                length = int(self.headers.get("Content-Length", ""))
                assert 2 <= length <= 65536
                if spaces.full(space, length):
                    return self.reply(507, {"error": "disk full"})
                items = json.loads(self.rfile.read(length))["sessions"]
                assert isinstance(items, list) and len(items) <= 500
                return self.reply(200, {"stored": store_listening(items, data=space.data)})
            except (ValueError, KeyError, TypeError, AssertionError):
                return self.reply(400, {"error": "bad report"})
        prefix = "/bracelet/api/segments/"
        name = self.path[len(prefix):] if self.path.startswith(prefix) else ""
        if not NAME.match(name):
            return self.reply(404, {"error": "bad name"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 16 <= length <= MAX_BODY:
            return self.reply(413, {"error": "bad size"})
        if shutil.disk_usage(space.data).free - length < MIN_FREE or spaces.full(space, length):
            return self.reply(507, {"error": "disk full"})
        body = self.rfile.read(length)
        if len(body) != length:
            return self.reply(400, {"error": "incomplete"})
        expected = self.headers.get("X-SHA256", "").lower()
        if expected != hashlib.sha256(body).hexdigest():
            return self.reply(422, {"error": "checksum mismatch"})
        try:
            self.reply(200, store(name, body, space.data))
        except ValueError as e:
            self.reply(400, {"error": str(e)})


if __name__ == "__main__":
    os.umask(0o077)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
