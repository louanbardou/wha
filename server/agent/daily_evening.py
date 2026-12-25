#!/usr/bin/env python3
"""Every 5 minutes (wha-evening.timer). Asks each account's own question service to write its evening recap when its
time has come (daynote.py, default 21:30 Paris), then e-mails it for the accounts listed in
$CONTROL/recap_mail.json {"owner" or space: address}. No file, no e-mail. Reads no journal; prints codes and counts.
`daily_evening.py on <owner|space> <address>` / `off <owner|space>` edit that list (needs write access: sudo)."""
import json, os, sys, urllib.request
from pathlib import Path

from daily_morning import CONTROL, services

LIST = CONTROL / "recap_mail.json"
STATE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/wha-evening")) / "sent.json"
MAIL_FROM = os.environ.get("WHA_MAIL_FROM", "wha. <wha@example.com>")


def read(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {}


def ask(port, key, path, body=None):
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", body,
                                     headers={"Authorization": "Bearer " + key.read_text().strip(), "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as r:
        return json.load(r)


def send(to, note):
    mail = {"from": MAIL_FROM, "to": [to], "subject": "wha. · " + note["title"], "text": note["text"], "html": note["html"]}
    request = urllib.request.Request("https://api.resend.com/emails", json.dumps(mail).encode(), method="POST",
                                     headers={"Authorization": "Bearer " + os.environ["RESEND_API_KEY"],
                                              "Content-Type": "application/json", "User-Agent": "wha-evening/1.0"})
    with urllib.request.urlopen(request, timeout=30) as r:
        return r.status


def main():
    wanted, sent, failed = read(LIST), read(STATE), 0
    for name, port, key in services():
        label = "owner" if name == "owner" else "account"
        try:
            ask(port, key, "/today/evening", b"{}")
            if name not in wanted:
                continue
            note = ask(port, key, "/recap")
            if not note["ready"] or note["empty"] or sent.get(name, "") >= note["day"]:
                continue
            status = send(wanted[name], note)
            sent[name] = note["day"]
            STATE.write_text(json.dumps(sent))
            print(f"evening: {label}: e-mail accepted by Resend ({status})", flush=True)
        except Exception as e:
            failed += 1
            print(f"evening: {label}: {type(e).__name__} {getattr(e, 'code', '')}", flush=True)
    return 1 if failed else 0


def edit(argv):
    wanted = read(LIST)
    if argv[0] == "on":
        wanted[argv[1]] = argv[2]
    else:
        wanted.pop(argv[1], None)
    LIST.write_text(json.dumps(wanted))
    os.chmod(LIST, 0o640)
    os.chown(LIST, 0, CONTROL.stat().st_gid)
    print(f"e-mail on for {len(wanted)} account(s)")


if __name__ == "__main__":
    sys.exit(edit(sys.argv[1:]) if sys.argv[1:] else main())
