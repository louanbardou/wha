#!/bin/sh
# Starts the account service locally (throwaway data), then runs all the BraceletCore tests.
D=$(mktemp -d)
SYNC=${WHA_SYNC:-$(dirname "$0")/../../server/sync/sync.py}
WHA_SYNC_DATA="$D" PORT=3999 WHA_INVITE=test-invite python3 "$SYNC" & P=$!
trap 'kill $P; rm -rf "$D"' EXIT
sleep 1
cd "$(dirname "$0")/../BraceletCore" && WHA_TEST_SYNC=http://127.0.0.1:3999 swift test "$@"
