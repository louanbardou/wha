#!/usr/bin/env python3
"""Applies the batches of lifsync (DATA/life-spool) to life.db, in order, each in one transaction. The only writer of
life.db besides the full copy. Idempotent: a batch applied twice changes nothing. Standard library only.
  life_apply.py            apply everything that is waiting
Env: DATA (default /var/lib/bracelet), LIFE_DIR (default /var/lib/wha-life)."""
import fcntl, json, os, sqlite3, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lifesync, store

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
LIFE = Path(os.environ.get("LIFE_DIR", "/var/lib/wha-life"))
KEEP_S = 86400
STALE_S = 2 * 86400


def write_state(folder, current):
    tmp = folder / "state.json.tmp"
    tmp.write_text(json.dumps(current))
    os.replace(tmp, folder / "state.json")


def apply_batch(db, batch):
    with db:
        for item in batch["items"]:
            store.put(db, {k: item.get(k) for k in lifesync.FIELDS})
        for handle, name, origin in batch["people"]:
            db.execute("INSERT INTO people VALUES(?,?,?) ON CONFLICT(handle,name) DO UPDATE SET origin=excluded.origin", (handle, name, origin))


def run(data=DATA, life=LIFE, now=None):
    folder = lifesync.spool(data)
    if not folder.is_dir():
        return 0
    lock = open(folder / ".apply.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return 0
    try:
        current = json.loads((folder / "state.json").read_text()) if (folder / "state.json").exists() else {}
    except ValueError:
        current = {}
    waiting = {}
    for p in folder.iterdir():
        m = lifesync.NAME.fullmatch(p.name)
        if m:
            waiting.setdefault(m.group(1), []).append((int(m.group(2)), p))
    done, db = 0, None
    (folder / "applied").mkdir(exist_ok=True)
    for stream, files in waiting.items():
        for seq, path in sorted(files):
            have = int(current.get(stream, {}).get("applied_through", 0))
            if seq <= have:
                os.replace(path, folder / "applied" / path.name)
                continue
            if seq != have + 1:
                if (now or time.time()) - path.stat().st_mtime > STALE_S:  # the Mac started a new stream after a full copy: this one is dead
                    os.replace(path, folder / "applied" / (path.name + ".skipped"))
                    continue
                print(f"{stream}: waiting for batch {have + 1}, found {seq}", flush=True)
                break
            try:
                batch = lifesync.validate(path.read_bytes(), stream, seq)  # the route checked it; a file changed on disk is not trusted
                if db is None:
                    db = store.connect(life / "life.db")
                    db.execute("PRAGMA busy_timeout=60000")
                apply_batch(db, batch)
            except (ValueError, sqlite3.Error, OSError) as e:
                print(f"{stream} {seq}: not applied ({type(e).__name__})", flush=True)  # no content in the log
                break
            os.replace(path, folder / "applied" / path.name)
            current[stream] = {"applied_through": seq, "at": int(time.time())}
            write_state(folder, current)
            done += 1
    if db:
        db.close()
    cutoff = (now or time.time()) - KEEP_S
    for p in (folder / "applied").iterdir():
        try:
            if p.stat().st_mtime < cutoff:
                p.unlink()
        except OSError:
            pass
    if done:
        print(f"applied {done} batch(es)", flush=True)
    return done


if __name__ == "__main__":
    os.umask(0o077)
    run()
