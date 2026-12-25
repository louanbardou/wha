"""Counts and hashes of a journal, never content. The same file runs on this Mac (imported) and on the server
(sent over ssh to `python3 -I -`), so both sides are computed by identical code. Standard library only."""
import hashlib, json, sqlite3, sys

COLUMNS = "source,uid,kind,start_ms,end_ms,thread,person,handle,direction,title,text,extra"


def _feed(digest, row):
    for value in row:  # length-prefixed raw bytes: independent of the Python version
        if value is None:
            digest.update(b"N;")
        else:
            data = value if isinstance(value, bytes) else str(value).encode()
            digest.update(b"%d:" % len(data))
            digest.update(data)


def fingerprint(path, now_ms):
    """Every stored column of every item goes into its source's hash. now_ms: later dates do not count as 'newest'."""
    whole = hashlib.sha256()
    size = 0
    with open(str(path), "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            whole.update(block)
            size += len(block)
    uri = "file:" + str(path).replace("%", "%25").replace("?", "%3f").replace("#", "%23") + "?mode=ro"
    db = sqlite3.connect(uri, uri=True, timeout=60)
    db.text_factory = bytes
    sources = {}
    for row in db.execute(f"SELECT {COLUMNS} FROM items ORDER BY source,uid"):
        label = row[0].decode()
        if label == "calendar" and row[1].startswith(b"google:"):
            label = "google_calendar"
        entry = sources.get(label)
        if entry is None:
            entry = sources[label] = {"count": 0, "newest_ms": None, "hash": hashlib.sha256()}
        entry["count"] += 1
        when = row[3]
        if when is not None and when <= now_ms and (entry["newest_ms"] is None or when > entry["newest_ms"]):
            entry["newest_ms"] = when
        _feed(entry["hash"], row)
    for entry in sources.values():
        entry["hash"] = entry["hash"].hexdigest()[:24]
    people, count = hashlib.sha256(), 0
    for row in db.execute("SELECT handle,name,origin FROM people ORDER BY handle,name"):
        _feed(people, row)
        count += 1
    db.close()
    return {"file_sha256": whole.hexdigest(), "size": size, "sources": sources,
            "people": {"count": count, "hash": people.hexdigest()[:24]}}


if __name__ == "__main__":
    print(json.dumps(fingerprint(sys.argv[1], int(sys.argv[2]))))
