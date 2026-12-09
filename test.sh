#!/bin/sh
# End-to-end test for jagent against the offline mock endpoint (mock_server.py).
# Exercises: usage output, streaming and non-streaming tool loops, tool-call
# reassembly from SSE fragments, JAGENT_MAX_TURNS, JAGENT_TIMEOUT_MS (the
# timeout path via a mock that asks for "sleep 3"), and invalid env handling.
#
# Usage: ./test.sh [path-to-jagent]   (default: ./jagent, or builds a temp one)
set -eu

cd "$(dirname "$0")"
PYTHON="${PYTHON:-python3}"
PORT_MAIN=8901
PORT_SLEEP=8902
BIN="${1:-}"

if [ -z "$BIN" ]; then
    if [ -x ./jagent ]; then
        BIN=./jagent
    else
        BIN="$(mktemp -d)/jagent-test"
        echo "building $BIN ..." >&2
        jaic jagent.jai -exe "$BIN" >&2
    fi
fi

MOCK_LOG_DIR="${TMPDIR:-/tmp}/jagent-mock-logs.$$"
mkdir -p "$MOCK_LOG_DIR"

cleanup() {
    [ -n "${M1:-}" ] && kill "$M1" 2>/dev/null
    [ -n "${M2:-}" ] && kill "$M2" 2>/dev/null
    return 0
}
trap cleanup EXIT

# Log mock output to files so a failed bind is diagnosable.
"$PYTHON" mock_server.py "$PORT_MAIN" >"$MOCK_LOG_DIR/main.log" 2>&1 &
M1=$!
JAGENT_MOCK_COMMAND="sleep 3" "$PYTHON" mock_server.py "$PORT_SLEEP" >"$MOCK_LOG_DIR/sleep.log" 2>&1 &
M2=$!

fail() { echo "FAIL: $1" >&2; exit 1; }

expect_contains() {
    # expect_contains <haystack> <needle> <label>
    case "$1" in *"$2"*) ;; *) fail "$3: expected output to contain: $2
--- actual output ---
$1
-------------------";; esac
}

BASE="http://127.0.0.1:$PORT_MAIN/v1"
SLEEP_BASE="http://127.0.0.1:$PORT_SLEEP/v1"

# Wait for a mock's port to accept connections instead of a fixed sleep:
# slow machines (and CI) may need longer to bind.
wait_for_port() {
    # wait_for_port <port>
    i=0
    while [ "$i" -lt 100 ]; do
        if "$PYTHON" -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); s.connect(('127.0.0.1', $1)); s.close()" 2>/dev/null; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.1
    done
    echo "mock server on port $1 never came up; log:" >&2
    cat "$MOCK_LOG_DIR"/*.log >&2 2>/dev/null
    return 1
}

wait_for_port "$PORT_MAIN"
wait_for_port "$PORT_SLEEP"

echo "1/6 usage output"
out=$("$BIN" 2>&1)
expect_contains "$out" 'usage: jagent' "usage"
expect_contains "$out" 'JAGENT_API_BASE' "usage documents env vars"
expect_contains "$out" 'JAGENT_TIMEOUT_MS' "usage documents the timeout override"

echo "2/6 streaming tool loop"
out=$(JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "streaming got the tool result back"

echo "3/6 non-streaming tool loop"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "non-streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "non-streaming got the tool result back"

echo "4/6 JAGENT_MAX_TURNS override"
out=$(JAGENT_MAX_TURNS=1 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "max_turns=1 still ran one tool call"
expect_contains "$out" 'stopped after 1 turns' "max_turns=1 stopped the loop"

echo "5/6 JAGENT_TIMEOUT_MS override (timeout path)"
out=$(JAGENT_TIMEOUT_MS=200 JAGENT_API_BASE="$SLEEP_BASE" "$BIN" "sleep test" 2>/dev/null)
expect_contains "$out" '[bash #0] sleep 3' "sleep command ran"
expect_contains "$out" 'timed out after 200 ms' "200 ms timeout took effect"

echo "6/6 invalid overrides warn and fall back"
out=$(JAGENT_MAX_TURNS=abc JAGENT_TIMEOUT_MS=-5 JAGENT_API_BASE=http://127.0.0.1:9/v1 "$BIN" "x" 2>&1 || true)
expect_contains "$out" 'JAGENT_MAX_TURNS="abc" is not a positive integer; using default 100' "bad max turns warns"
expect_contains "$out" 'JAGENT_TIMEOUT_MS="-5" is not a positive integer; using default 30000' "bad timeout warns"

echo "all checks passed"
