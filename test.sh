#!/bin/sh
# End-to-end test for jagent against the offline mock endpoint (mock_server.py).
# Exercises: usage output, streaming and non-streaming tool loops, tool-call
# reassembly from SSE fragments, JAGENT_MAX_TURNS, JAGENT_TIMEOUT_MS (the
# timeout path via a mock that asks for "sleep 3"), loop detection (the mock's
# "loop" mode, which repeats one command forever), invalid env handling, and
# the thinking-effort / max-tokens request parameters (checked against what
# the mock actually receives, via JAGENT_MOCK_LOG_REQUEST=1).
#
# Usage: ./test.sh [path-to-jagent]   (default: ./jagent, or builds a temp one)
set -eu

cd "$(dirname "$0")"
PYTHON="${PYTHON:-python3}"
PORT_MAIN=8901
PORT_SLEEP=8902
PORT_LOOP=8903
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

MOCK_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jagent-mock-logs.XXXXXX")"
mkdir -p "$MOCK_LOG_DIR"

cleanup() {
    [ -n "${M1:-}" ] && kill "$M1" 2>/dev/null
    [ -n "${M2:-}" ] && kill "$M2" 2>/dev/null
    [ -n "${M3:-}" ] && kill "$M3" 2>/dev/null
    [ -n "${M4:-}" ] && kill "$M4" 2>/dev/null
    return 0
}
trap cleanup EXIT

# Log mock output to files so a failed bind is diagnosable.
"$PYTHON" mock_server.py "$PORT_MAIN" >"$MOCK_LOG_DIR/main.log" 2>&1 &
M1=$!
JAGENT_MOCK_COMMAND="sleep 3" "$PYTHON" mock_server.py "$PORT_SLEEP" >"$MOCK_LOG_DIR/sleep.log" 2>&1 &
M2=$!
# A mock that never answers in prose, only asking for the same command again.
JAGENT_MOCK_MODE="loop" JAGENT_MOCK_COMMAND="echo same" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_LOOP" >"$MOCK_LOG_DIR/loop.log" 2>&1 &
M3=$!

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
LOOP_BASE="http://127.0.0.1:$PORT_LOOP/v1"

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
wait_for_port "$PORT_LOOP"

echo "1/9 usage output"
out=$("$BIN" 2>&1)
expect_contains "$out" 'usage: jagent' "usage"
expect_contains "$out" 'JAGENT_API_BASE' "usage documents env vars"
expect_contains "$out" 'JAGENT_TIMEOUT_MS' "usage documents the timeout override"
expect_contains "$out" 'JAGENT_MAX_REPEATS' "usage documents the repeat override"
expect_contains "$out" 'JAGENT_THINKING' "usage documents the thinking effort override"
expect_contains "$out" 'JAGENT_MAX_TOKENS' "usage documents the output token override"

echo "2/9 streaming tool loop"
out=$(JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "streaming got the tool result back"

echo "3/9 non-streaming tool loop"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "non-streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "non-streaming got the tool result back"

echo "4/9 JAGENT_MAX_TURNS override"
out=$(JAGENT_MAX_TURNS=1 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "max_turns=1 still ran one tool call"
expect_contains "$out" 'stopped after 1 turns' "max_turns=1 stopped the loop"

echo "5/9 JAGENT_TIMEOUT_MS override (timeout path)"
out=$(JAGENT_TIMEOUT_MS=200 JAGENT_API_BASE="$SLEEP_BASE" "$BIN" "sleep test" 2>/dev/null)
expect_contains "$out" '[bash #0] sleep 3' "sleep command ran"
expect_contains "$out" 'timed out after 200 ms' "200 ms timeout took effect"

echo "6/9 a repeated command is reported, the loop is broken"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #0] echo same' "the loop mock's command ran the first time"
expect_contains "$out" '[bash #1] echo same' "a repeated command is still run once"
expect_contains "$out" '[bash #2] echo same' "a repeated command is still run twice"
expect_contains "$out" 'you have asked for the same command 4 times' "the loop was reported"
# The default lets three identical commands run (turns #0, #1, #2); the fourth
# call is refused instead of being run again.
case "$out" in *'[bash #3]'*) fail "loop detection: a 4th identical command should not run";; esac
# The repeat notice goes to the model, not to the terminal, so it is checked
# against what the mock actually received (JAGENT_MOCK_LOG_REQUEST=1 above makes
# it log every request body). The per-repeat note rides along in a tool result;
# the break notice is printed and the run ends, so it never reaches the mock.
expect_contains "$(cat "$MOCK_LOG_DIR/loop.log")" 'you have run this exact command 2 times' "the model was told about the repeat"

echo "7/9 thinking effort and max tokens reach the API"
PORT_REQ=8904
JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_REQ" >"$MOCK_LOG_DIR/req.log" 2>&1 &
M4=$!
trap cleanup EXIT
wait_for_port "$PORT_REQ"
JAGENT_THINKING=xhigh JAGENT_MAX_TOKENS=65536 JAGENT_API_BASE="http://127.0.0.1:$PORT_REQ/v1" "$BIN" "think hard" 2>/dev/null >/dev/null
req_log="$(cat "$MOCK_LOG_DIR/req.log")"
expect_contains "$req_log" '"reasoning_effort": "xhigh"' "the effort was sent as reasoning_effort"
expect_contains "$req_log" '"max_tokens": 65536' "the output budget was sent as max_tokens"
JAGENT_STREAM=0 JAGENT_THINKING=low JAGENT_API_BASE="http://127.0.0.1:$PORT_REQ/v1" "$BIN" "think lightly" 2>/dev/null >/dev/null
req_log="$(cat "$MOCK_LOG_DIR/req.log")"
expect_contains "$req_log" '"reasoning_effort": "low"' "the non-streaming path sends the effort too"
# The default sends neither parameter: endpoints that reject unknown ones keep working.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_API_BASE="http://127.0.0.1:$PORT_REQ/v1" "$BIN" "plain" 2>/dev/null >/dev/null
req_log="$(cat "$MOCK_LOG_DIR/req.log")"
case "$req_log" in *reasoning_effort*) fail "default should not send reasoning_effort";; esac
expect_contains "$req_log" '"max_tokens": 65536' "the default output budget is the variant maximum"
# JAGENT_MAX_TOKENS=0 omits the cap; a bad effort warns and falls back to off.
JAGENT_MAX_TOKENS=0 JAGENT_THINKING=medium JAGENT_API_BASE="http://127.0.0.1:$PORT_REQ/v1" "$BIN" "x" >"$MOCK_LOG_DIR/warn.log" 2>&1 || true
expect_contains "$(cat "$MOCK_LOG_DIR/warn.log")" 'JAGENT_THINKING="medium" is not a known effort' "unknown effort warns and falls back"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_MAX_TOKENS=0 JAGENT_API_BASE="http://127.0.0.1:$PORT_REQ/v1" "$BIN" "x" 2>/dev/null >/dev/null
req_log="$(cat "$MOCK_LOG_DIR/req.log")"
case "$req_log" in *max_tokens*) fail "max_tokens=0 should omit the cap";; esac

echo "8/9 JAGENT_MAX_REPEATS overrides how long a repeat is tolerated"
out=$(JAGENT_MAX_REPEATS=0 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" 'JAGENT_MAX_REPEATS="0" is not a positive integer; using default 3' "max_repeats=0 warns and falls back"
expect_contains "$out" '[bash #2] echo same' "the fallback default is 3 identical runs"
out=$(JAGENT_MAX_REPEATS=5 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #4] echo same' "max_repeats=5 let five identical commands run"
expect_contains "$out" 'you have asked for the same command 6 times' "max_repeats=5 broke on the sixth"
out=$(JAGENT_MAX_REPEATS=1 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #0] echo same' "max_repeats=1 still ran the first call"
case "$out" in *'[bash #1]'*) fail "loop detection: max_repeats=1 should break before a second identical run";; esac
expect_contains "$out" 'you have asked for the same command 2 times' "max_repeats=1 broke on the second identical call"

echo "9/9 invalid overrides warn and fall back"
out=$(JAGENT_MAX_TURNS=abc JAGENT_TIMEOUT_MS=-5 JAGENT_API_BASE=http://127.0.0.1:9/v1 "$BIN" "x" 2>&1 || true)
expect_contains "$out" 'JAGENT_MAX_TURNS="abc" is not a positive integer; using default 100' "bad max turns warns"
expect_contains "$out" 'JAGENT_TIMEOUT_MS="-5" is not a positive integer; using default 30000' "bad timeout warns"

echo "all checks passed"
