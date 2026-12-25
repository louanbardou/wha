#!/bin/sh
# Runs the test suites. Usage: scripts/test.sh [firmware] [ios] [python]   (default: all)
# PYTHON=/path/to/python selects the interpreter for the Python tests.
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
PYTHON=${PYTHON:-python3}
case "$PYTHON" in */*) PYTHON=$(cd "$(dirname "$PYTHON")" && pwd)/$(basename "$PYTHON") ;; esac
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1
status=0

# run NAME COMMAND...: counts a pass or a failure, shows the output of a failure.
run() {
    name=$1
    shift
    if "$@" >"$TMP/log" 2>&1; then
        ok=$((ok + 1))
    else
        ko=$((ko + 1))
        echo "FAIL $name"
        tail -20 "$TMP/log"
    fi
}

summary() {
    echo "$1: $ok ok, $ko failed"
    [ "$ko" -eq 0 ] || status=1
}

# host NAME FLAGS_AND_SOURCES...: builds one firmware host test and runs it.
host() {
    t=$1
    shift
    run "$t" sh -c 'out=$1; shift; ${CC:-cc} -I../src -o "$out" "$@" -lm && "$out"' sh "$TMP/$t" "$t.c" "$@"
}

firmware() {
    ok=0 ko=0
    cd "$ROOT/firmware/bracelet/test" || exit 1
    host test_battery
    host test_link
    host test_markers ../src/markers.c
    host test_modes
    host test_pdm ../src/pdm_chain.c
    host test_pipeline ../src/gate.c ../src/preroll.c
    host test_range ../src/gate.c
    host test_rec ../src/store.c
    host test_sensitivity ../src/gate.c
    host test_simple -DMODE_SIMPLE
    host test_store ../src/store.c
    summary "firmware host tests"
    if "$PYTHON" -c 'import numpy' >/dev/null 2>&1; then
        ok=0 ko=0
        run test_gate sh -c '${CC:-cc} -o "$1" gate_wav.c ../src/gate.c ../src/preroll.c -lm && "$2" test_gate.py "$1"' sh "$TMP/gate_wav" "$PYTHON"
        summary "sound gate scenarios"
    else
        echo "sound gate scenarios: skipped (numpy not installed)"
    fi
}

ios() {
    ok=0 ko=0
    cd "$ROOT/ios/BraceletCore" || exit 1
    echo "swift test (ios/BraceletCore)..."
    if swift test; then ok=1; else ko=1; fi
    summary "swift package"
}

# Every test_*.py under server/ and life/, each from its own folder.
# test_live_*.py need a running server and are left out.
python_tests() {
    ok=0 ko=0
    cd "$ROOT" || exit 1
    find server life -name 'test_*.py' ! -name 'test_live_*' | sort >"$TMP/files"
    while read -r f <&3; do
        cd "$ROOT/$(dirname "$f")" || exit 1
        base=$(basename "$f")
        if grep -q 'unittest\.TestCase' "$base" && ! grep -q 'unittest\.main' "$base"; then
            run "$f" "$PYTHON" -m unittest "${base%.py}"
        else
            run "$f" "$PYTHON" "$base"
        fi
    done 3<"$TMP/files"
    summary "python test files"
}

[ $# -gt 0 ] || set -- firmware ios python
for suite in "$@"; do
    case $suite in
    firmware) firmware ;;
    ios) ios ;;
    python) python_tests </dev/null ;;
    *) echo "unknown suite: $suite" >&2; exit 2 ;;
    esac
done
exit $status
