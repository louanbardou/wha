#!/bin/bash
# Install or update the task outbox. Run on the server:  sudo bash install.sh
# Idempotent. Existing keys are kept. No key is ever printed.
# It (re)starts wha-tasks only; bracelet-ask and bracelet-web are left running.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
SRC=$(cd "$(dirname "$0")" && pwd)
cd /  # the service users cannot enter every folder
USER_Q=whatasks
STATE=/var/lib/wha-tasks
CODE=/opt/wha-tasks
ASK_DATA=/var/lib/bracelet
ASK_USER=${ASK_USER:-wha}
for f in queue_server.py wha-tasks.service tasks-dropin.conf; do
  [ -f "$SRC/$f" ] || { echo "missing $SRC/$f"; exit 1; }
done
[ -d "$ASK_DATA" ] || { echo "missing $ASK_DATA"; exit 1; }

id -u "$USER_Q" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir "$STATE" --shell /usr/sbin/nologin "$USER_Q"
install -d -o root -g root -m 755 "$CODE"
install -o root -g root -m 644 "$SRC/queue_server.py" "$CODE/queue_server.py"
install -d -o "$USER_Q" -g "$USER_Q" -m 700 "$STATE"

# Keys are created by their owner, through a pipe: never on a command line, never on screen.
for name in muse_key publish_key; do
  runuser -u "$USER_Q" -- /bin/sh -c '
    umask 077
    [ -s "$1" ] || { python3 -I -c "import secrets; print(secrets.token_urlsafe(32))" > "$1.tmp" && mv "$1.tmp" "$1"; }
    chmod 600 "$1"' sh "$STATE/$name"
done
# The Ask service needs the publish key only. Root reads it; the Ask user writes its own copy, so that
# root never writes inside a folder another user controls.
runuser -u "$ASK_USER" -- /bin/sh -c 'umask 077; cat > "$1.tmp" && chmod 600 "$1.tmp" && mv "$1.tmp" "$1"' sh "$ASK_DATA/task_publish_key" < "$STATE/publish_key"

install -o root -g root -m 644 "$SRC/wha-tasks.service" /etc/systemd/system/wha-tasks.service
for unit in bracelet-ask bracelet-web; do
  install -d -o root -g root -m 755 "/etc/systemd/system/$unit.service.d"
  install -o root -g root -m 644 "$SRC/tasks-dropin.conf" "/etc/systemd/system/$unit.service.d/tasks.conf"
done
systemctl daemon-reload
systemctl enable wha-tasks.service >/dev/null
systemctl restart wha-tasks.service
sleep 1
systemctl is-active --quiet wha-tasks.service || { echo "wha-tasks did not start: journalctl -u wha-tasks"; exit 1; }
echo "wha-tasks is running on 127.0.0.1:3019."
echo "Agent key (read it yourself, in private): sudo cat $STATE/muse_key"
echo "Next: copy the new Ask and web code (server.py, agent/ask_server.py, agent/deletion.py, agent/markers.py),"
echo "      then: sudo systemctl restart bracelet-ask bracelet-web"
