#!/bin/bash
# Connects the bracelet assistant to your Claude subscription. The token is never shown again nor logged.
set -u
OUT=${DATA:-/var/lib/bracelet}/claude_oauth_token
echo "=== Connecting the assistant to your Claude subscription ==="
echo "1) An address will be shown: open it in a browser, sign in, accept, then paste the requested code here."
echo "2) A token starting with sk-ant-oat will be shown: copy it."
echo
claude setup-token
echo
read -rsp "3) Paste the token here (nothing is shown) then press Enter: " TOKEN; echo
TOKEN=$(printf %s "$TOKEN" | tr -d '[:space:]')
case "$TOKEN" in
  sk-ant-oat*) ;;
  *) echo "This is not a subscription token (it must start with sk-ant-oat). Nothing was saved."; exit 1;;
esac
(umask 077; printf %s "$TOKEN" > "$OUT.tmp") && mv "$OUT.tmp" "$OUT"
unset TOKEN
clear
echo "Token saved. Testing..."
D=$(mktemp -d)
RESULT=$(cd "$D" && HOME="$D" CLAUDE_CONFIG_DIR="$D" CLAUDE_CODE_OAUTH_TOKEN="$(cat $OUT)" timeout 120 claude -p "Answer only: OK" --tools "" --strict-mcp-config --no-session-persistence --model sonnet 2>&1)
rm -rf "$D"
if [ "$(printf %s "$RESULT" | tr -d '[:space:].')" = "OK" ]; then echo "SUCCESS: Claude answers with your subscription."; else echo "FAILED: ${RESULT:0:300}"; fi
