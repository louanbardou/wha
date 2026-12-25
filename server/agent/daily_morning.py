#!/usr/bin/env python3
"""10:00 Europe/Paris (bracelet-today.timer): asks each account's own question service for its morning list.
One account at a time. Reads no journal: only the port and the key of each service. Prints codes and counts."""
import json, os, sys, time, urllib.request
from pathlib import Path

OWNER = Path(os.environ.get("OWNER_DATA", "/var/lib/bracelet"))
CONTROL = Path(os.environ.get("CONTROL", "/var/lib/wha/control"))
OWNER_PORT = int(os.environ.get("OWNER_PORT", 3018))


def services():
    yield "owner", OWNER_PORT, OWNER / "read_token"
    for folder in sorted(CONTROL.iterdir()) if CONTROL.is_dir() else []:
        try:
            yield folder.name, int((folder / "port").read_text()), folder / "read_token"
        except (OSError, ValueError):
            continue  # being prepared


def ask(port, key):
    request = urllib.request.Request(f"http://127.0.0.1:{port}/today/morning", b"{}", method="POST",
                                     headers={"Authorization": "Bearer " + key.read_text().strip(), "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=600) as r:
        return json.load(r)["result"]


def main():
    failed = 0
    for n, (name, port, key) in enumerate(services()):
        try:
            result = ask(port, key)
        except Exception as e:
            result, failed = type(e).__name__, failed + 1
        print(f"daily: account {name if name == 'owner' else n}: {result}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
