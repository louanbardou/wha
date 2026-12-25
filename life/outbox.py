#!/usr/bin/python3
"""The Mac's send queue to your server (HTTPS, incremental). Standard library only.

The export writes the journal (life.db); enqueue() cuts what changed since the last send into numbered batches kept in
outbox.db; flush() sends them in order and a batch leaves the queue only when the server acknowledged it. A cut network,
a crash or a restart resumes at the first unacknowledged batch; the server answers "duplicate" for one it already holds,
so nothing is stored twice. Every failure is written to the error journal with the network that was in use.
  outbox.py flush     send what waits, once
  outbox.py status    counts, last acknowledgement, last errors (no content)
  outbox.py watch     flush when the network comes back and every 30 minutes (the LaunchAgent)
The key of the route is read from the Keychain (service wha-life-upload); it is never written to a file or a log."""
import fcntl, gzip, hashlib, http.client, json, os, re, secrets, socket, sqlite3, ssl, subprocess, sys, time, urllib.parse
from pathlib import Path
import fingerprint, notify

HOME = Path.home()
OUT = Path(os.environ.get("LIFE_DIR", HOME / "Library/Application Support/WhaLife"))
notify.load_config(OUT)
URL = os.environ.get("LIFE_URL", "")  # e.g. https://example.com/bracelet/api/life; empty: no HTTPS upload
KEYCHAIN_SERVICE = "wha-life-upload"
BATCH_ITEMS = 1500
BATCH_BYTES = 3 * 1024 * 1024       # before compression
INTERVAL_S = 1800
FIELDS = ("source", "uid", "kind", "start_ms", "end_ms", "thread", "person", "handle", "direction", "title", "text", "extra")
SCHEMA = """
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS sent(source TEXT NOT NULL, uid TEXT NOT NULL, hash BLOB NOT NULL, PRIMARY KEY(source, uid)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS sent_people(handle TEXT NOT NULL, name TEXT NOT NULL, hash BLOB NOT NULL, PRIMARY KEY(handle, name)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS batches(seq INTEGER PRIMARY KEY, sha256 TEXT NOT NULL, payload BLOB, items INTEGER NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending', tries INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL, acked REAL);
CREATE TABLE IF NOT EXISTS errors(id INTEGER PRIMARY KEY, at REAL NOT NULL, seq INTEGER, stage TEXT NOT NULL, kind TEXT NOT NULL,
  http_status INTEGER, network TEXT);
"""


def connect(folder=None):
    folder = Path(folder or OUT)
    folder.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(str(folder / "outbox.db"), timeout=60)
    db.execute("PRAGMA journal_mode=WAL")  # enqueue reads the memory of what was sent while it writes the new batches
    db.executescript(SCHEMA)
    os.chmod(str(folder / "outbox.db"), 0o600)
    return db


def meta(db, key, default=None):
    row = db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    return row[0] if row else default


def set_meta(db, key, value):
    db.execute("INSERT OR REPLACE INTO meta VALUES(?,?)", (key, str(value)))


def stream_id(db):
    s = meta(db, "stream")
    if not s:
        s = secrets.token_hex(8)
        set_meta(db, "stream", s)
        db.commit()
    return s


def row_hash(row):
    h = hashlib.sha256()
    fingerprint._feed(h, row)
    return h.digest()[:16]


def item_rows(journal):
    return journal.execute(f"SELECT {','.join(FIELDS)} FROM items ORDER BY source,uid")


# ---- cutting the journal into batches -------------------------------------------------------------------

def seed(db, journal):
    """The server holds exactly this journal (checked by the caller): remember it, send nothing."""
    with db:
        db.execute("DELETE FROM sent")
        db.execute("DELETE FROM sent_people")
        db.executemany("INSERT INTO sent VALUES(?,?,?)", ((r[0], r[1], row_hash(r)) for r in item_rows(journal)))
        db.executemany("INSERT INTO sent_people VALUES(?,?,?)",
                       ((h, n, row_hash((h, n, o))) for h, n, o in journal.execute("SELECT handle,name,origin FROM people")))
        set_meta(db, "seeded", int(time.time()))


def supersede(db):
    """A full copy of the journal replaced the server's: the batches still waiting would be older than it, and the server
    would wait for them for ever. They are dropped and numbering restarts in a new stream."""
    with db:
        db.execute("UPDATE batches SET state='superseded', payload=NULL WHERE state='pending'")
        set_meta(db, "stream", secrets.token_hex(8))
        set_meta(db, "next_seq", 1)
        last = db.execute("SELECT MAX(acked) FROM batches").fetchone()[0]
        if last:
            set_meta(db, "last_ack_at", last)
        db.execute("DELETE FROM batches")  # numbers restart: the rows of the old stream would collide


def is_seeded(db):
    return meta(db, "seeded") is not None


def _cut(db, stream, items, people, hashes_items, hashes_people):
    """Persist one batch and what it stands for, in one transaction: the queue and the memory of what was cut never disagree."""
    seq = int(meta(db, "next_seq", 1))
    raw = json.dumps({"stream": stream, "seq": seq, "items": items, "people": people}, ensure_ascii=False, separators=(",", ":")).encode()
    body = gzip.compress(raw, 6, mtime=0)
    with db:
        db.execute("INSERT INTO batches(seq,sha256,payload,items,created) VALUES(?,?,?,?,?)",
                   (seq, hashlib.sha256(body).hexdigest(), body, len(items) + len(people), time.time()))
        db.executemany("INSERT OR REPLACE INTO sent VALUES(?,?,?)", hashes_items)
        db.executemany("INSERT OR REPLACE INTO sent_people VALUES(?,?,?)", hashes_people)
        set_meta(db, "next_seq", seq + 1)
    return seq


def enqueue(db, journal):
    """Cut every item and person whose content differs from what was last cut. Returns the number of batches made."""
    stream = stream_id(db)
    known = sqlite3.connect(str(Path(db.execute("PRAGMA database_list").fetchone()[2])), timeout=60)  # own reader: db is written meanwhile
    old = known.execute("SELECT source,uid,hash FROM sent ORDER BY source,uid")
    current = next(old, None)
    items, hashes, size, made = [], [], 0, 0
    for row in item_rows(journal):
        while current is not None and (current[0], current[1]) < (row[0], row[1]):
            current = next(old, None)  # in the outbox memory but not in the journal: the journal only accumulates, nothing to send
        h = row_hash(row)
        if current is not None and (current[0], current[1]) == (row[0], row[1]) and current[2] == h:
            continue
        item = dict(zip(FIELDS, row))
        items.append(item)
        hashes.append((row[0], row[1], h))
        size += sum(len(v) for v in row if isinstance(v, str)) + 100
        if len(items) >= BATCH_ITEMS or size >= BATCH_BYTES:
            _cut(db, stream, items, [], hashes, [])
            items, hashes, size, made = [], [], 0, made + 1
    people, phashes = [], []
    seen = {(r[0], r[1]): bytes(r[2]) for r in known.execute("SELECT handle,name,hash FROM sent_people")}
    for h, n, o in journal.execute("SELECT handle,name,origin FROM people ORDER BY handle,name"):
        x = row_hash((h, n, o))
        if seen.get((h, n)) != x:
            people.append([h, n, o])
            phashes.append((h, n, x))
    known.close()
    if items or people:
        _cut(db, stream, items, people, hashes, phashes)
        made += 1
    return made


# ---- network ----------------------------------------------------------------------------------------------

def network():
    """Which network is in use, without any name that identifies a place: type of the primary interface, VPN or not."""
    try:
        text = subprocess.run(["/usr/sbin/scutil", "--nwi"], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    names = re.findall(r"^\s*(en\d+|utun\d+|pdp_ip\d+|bridge\d+)\s*:", text, re.M)
    if not names:
        return "none"
    primary = names[0]
    kind = "other"
    try:
        ports = subprocess.run(["/usr/sbin/networksetup", "-listallhardwareports"], capture_output=True, text=True, timeout=10).stdout
        for block in ports.split("\n\n"):
            m = re.search(r"Hardware Port: (.+)\nDevice: (\S+)", block)
            if m and m.group(2) == primary:
                port = m.group(1)
                kind = "wifi" if "Wi-Fi" in port else "ethernet" if "Ethernet" in port or "LAN" in port else "other"
    except (OSError, subprocess.SubprocessError):
        pass
    if primary.startswith("utun"):
        kind = "vpn"
    elif primary.startswith("pdp_ip"):
        kind = "cellular"
    vpn = any(n.startswith("utun") for n in names[1:]) or primary.startswith("utun")
    return f"{kind}:{primary}" + ("+vpn" if vpn and kind != "vpn" else "")


def log_error(db, seq, stage, kind, status=None, net=None):
    with db:
        db.execute("INSERT INTO errors(at,seq,stage,kind,http_status,network) VALUES(?,?,?,?,?,?)",
                   (time.time(), seq, stage, kind, status, net if net is not None else network()))
        db.execute("DELETE FROM errors WHERE id NOT IN (SELECT id FROM errors ORDER BY id DESC LIMIT 500)")


def key_from_keychain():
    try:
        r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-w"],
                           capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() or None if r.returncode == 0 else None


def request(method, url, headers, body=None, timeout=60):
    """(status, parsed json or None). Raises OSError family on network failure."""
    u = urllib.parse.urlsplit(url)
    cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
    conn = cls(u.netloc, timeout=timeout)
    try:
        conn.request(method, u.path, body=body, headers=headers)
        r = conn.getresponse()
        data = r.read(1 << 16)
        try:
            return r.status, json.loads(data)
        except ValueError:
            return r.status, None
    finally:
        conn.close()


def flush(db, url=None, key=None, send=request, max_batches=None):
    """Send pending batches in order, stop at the first failure. Returns {"sent", "pending", "error"}.
    One sender at a time (the export and the watcher can both ask): the other waits, then finds nothing left."""
    folder = Path(db.execute("PRAGMA database_list").fetchone()[2]).parent
    with open(folder / "outbox.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _flush(db, url, key, send, max_batches)


def _flush(db, url, key, send, max_batches):
    url = url or URL
    if not url:
        return {"sent": 0, "pending": pending(db), "error": "not_configured"}
    key = key or key_from_keychain()
    stream = stream_id(db)
    sent = 0
    if not key:
        log_error(db, None, "key", "no_key")
        return {"sent": 0, "pending": pending(db), "error": "no_key"}
    rows = db.execute("SELECT seq,sha256 FROM batches WHERE state='pending' ORDER BY seq").fetchall()
    for seq, sha in rows[:max_batches]:
        body = db.execute("SELECT payload FROM batches WHERE seq=?", (seq,)).fetchone()[0]
        headers = {"Authorization": "Bearer " + key, "X-Life-Stream": stream, "X-Life-Seq": str(seq), "X-SHA256": sha,
                   "Content-Type": "application/gzip", "Content-Length": str(len(body))}
        with db:
            db.execute("UPDATE batches SET tries=tries+1 WHERE seq=?", (seq,))
        try:
            status, reply = send("PUT", url, headers, body)
        except (OSError, http.client.HTTPException, socket.timeout, ssl.SSLError) as e:
            log_error(db, seq, "send", type(e).__name__)
            return {"sent": sent, "pending": pending(db), "error": "network"}
        if status == 200 and reply and reply.get("seq") == seq and reply.get("sha256") == sha:
            with db:  # the ack is what lets go of the payload
                db.execute("UPDATE batches SET state='acked', payload=NULL, acked=? WHERE seq=?", (time.time(), seq))
            sent += 1
            continue
        log_error(db, seq, "ack", "refused", status)
        return {"sent": sent, "pending": pending(db), "error": f"http_{status}"}
    return {"sent": sent, "pending": pending(db), "error": None}


def pending(db):
    return db.execute("SELECT COUNT(*), COALESCE(SUM(items),0) FROM batches WHERE state='pending'").fetchone()


def server_state(db, url=None, key=None, send=request):
    """{"stored_through", "applied_through", "pending"} from the server, or None."""
    try:
        status, reply = send("GET", url or URL, {"Authorization": "Bearer " + (key or key_from_keychain() or ""), "X-Life-Stream": stream_id(db)})
    except (OSError, http.client.HTTPException, socket.timeout, ssl.SSLError):
        return None
    return reply if status == 200 else None


def wait_applied(db, upto, url=None, key=None, send=request, timeout=180, sleep=time.sleep):
    """True once the server applied every batch up to `upto` (the acknowledgement only says it is on disk)."""
    end = time.time() + timeout
    while time.time() < end:
        s = server_state(db, url, key, send)
        if s and s.get("applied_through", 0) >= upto:
            return True
        sleep(3)
    return False


def last_seq(db):
    return int(meta(db, "next_seq", 1)) - 1


def report(db):
    """What goes into sync_status.json: counts and error kinds only."""
    n, items = pending(db)
    last = db.execute("SELECT MAX(acked) FROM batches").fetchone()[0] or meta(db, "last_ack_at")
    errors = [{"at": int(a), "seq": s, "stage": st, "kind": k, "http": h, "network": nw}
              for a, s, st, k, h, nw in db.execute("SELECT at,seq,stage,kind,http_status,network FROM errors ORDER BY id DESC LIMIT 5")]
    return {"seeded": is_seeded(db), "pending_batches": n, "pending_items": items, "last_ack_at": int(float(last)) if last else None,
            "last_seq": last_seq(db), "recent_errors": errors}


# ---- trigger ----------------------------------------------------------------------------------------------

def reachable(url=None, timeout=5):
    u = urllib.parse.urlsplit(url or URL)
    try:
        socket.create_connection((u.hostname, u.port or (443 if u.scheme == "https" else 80)), timeout=timeout).close()
        return True
    except OSError:
        return False


def watch(db_folder=None, interval=INTERVAL_S, run_flush=None, wait_change=None, reach=reachable, clock=time.time, rounds=None, settle=5):
    """Flush when the network configuration changes (and the server answers) and at least every `interval` seconds."""
    def default_wait(timeout):
        try:
            done = subprocess.run(["/usr/bin/notifyutil", "-1", "com.apple.system.config.network_change"], timeout=timeout, capture_output=True)
        except subprocess.TimeoutExpired:
            return "timer"
        except OSError:
            time.sleep(min(timeout, 60))
            return "timer"
        if done.returncode != 0:  # never spin if the tool refuses
            time.sleep(min(timeout, 60))
            return "timer"
        return "network"
    wait_change = wait_change or default_wait
    run_flush = run_flush or (lambda: flush(connect(db_folder)))
    last, n = 0.0, 0
    while rounds is None or n < rounds:
        n += 1
        why = wait_change(max(1, interval - (clock() - last)))
        if why == "network":
            time.sleep(settle)  # let the interface settle
            if clock() - last < 10:
                continue
        up = reach()
        print(f"{time.strftime('%F %T')} wake ({why}), server {'reachable' if up else 'not reachable'}", flush=True)
        if not up:
            last = clock() - interval + 60  # offline: look again in a minute, or at the next network change
            continue
        db = connect(db_folder)
        if db.execute("SELECT 1 FROM batches WHERE state='pending' LIMIT 1").fetchone():
            r = run_flush()
            print(f"{time.strftime('%F %T')} {why}: sent {r['sent']}, pending {r['pending'][0]}, {r['error'] or 'ok'}", flush=True)
        db.close()
        last = clock()


def main(argv):
    os.umask(0o077)
    cmd = argv[1] if len(argv) > 1 else "status"
    if cmd == "watch":
        if not URL:
            print("LIFE_URL is not set: nothing to watch")
            return 0
        watch()
        return 0
    db = connect()
    if cmd == "flush":
        r = flush(db)
        print(json.dumps({**r, "pending": list(r["pending"])}))
        return 0 if not r["error"] else 1
    print(json.dumps(report(db), indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
