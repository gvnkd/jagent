#!/bin/sh
# End-to-end test for jagent against the offline mock endpoint (mock_server.py).
# Exercises: usage output, the task being the whole command line (not just the
# first argument), streaming and non-streaming tool loops, tool-call reassembly
# from SSE fragments, JAGENT_MAX_TURNS, JAGENT_TIMEOUT_MS (the timeout path via
# a mock that asks for "sleep 3"), loop detection (the mock's "loop" mode,
# which repeats one command forever), invalid env handling, the
# thinking-effort / max-tokens request parameters and the user prompt the
# harness sends - all of the last ones checked against what the mock actually
# receives, via JAGENT_MOCK_LOG_REQUEST=1.
#
# Usage: ./test.sh [path-to-jagent]   (default: ./jagent, or builds a temp one)
set -eu

cd "$(dirname "$0")"
PYTHON="${PYTHON:-python3}"
# The jagent knobs this suite reasons about. The dev shell exports them
# (.envrc -> `use flake`), and every check below asserts either what jagent
# sends by default or what it does with one override: an inherited
# JAGENT_THINKING or JAGENT_MAX_TOKENS would leak into the "the default sends
# neither parameter" checks and fail them. So each knob is cleared here and
# re-set per run, which makes the suite independent of the shell it runs in.
unset JAGENT_THINKING JAGENT_MAX_TOKENS JAGENT_STREAM JAGENT_MAX_TURNS
unset JAGENT_TIMEOUT_MS JAGENT_MAX_REPEATS JAGENT_API_KEY JAGENT_MODEL
unset JAGENT_DEBUG
# JAGENT_API_BASE is set per run; cleared so an inherited one cannot point a
# check at a real endpoint (the last section deliberately aims at a dead port).
unset JAGENT_API_BASE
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
# A logging mock, for the checks that care what went over the wire: the request
# parameters and the user prompt assembled from the command line.
PORT_REQ=8904
JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_REQ" >"$MOCK_LOG_DIR/req.log" 2>&1 &
M4=$!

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

# One logged request body, picked out of a mock's log by what it must hold.
#
# A run logs one request per turn and the log keeps them all: the last one is
# the final turn (the whole conversation, user prompt included), which is why
# `cat` is the wrong way to read these logs - it appends every turn of the run.
# The mock logs with `json.dumps`, so a body never spans lines. `-a` matters: an
# empty tool result puts a NUL byte in a logged body, which makes grep call the
# log binary and answer "binary file matches" instead of printing the line.
request_with() {
    # request_with <log-file> <text-that-must-appear>
    # `|| true`: an absent log (or a run that sent nothing) makes grep exit 1,
    # which `set -e` would turn into a silent exit before the check can report.
    grep -a -- "$2" "$1" | tail -1 || true
}

prompt_of() {
    # prompt_of <log-file> - the request body carrying the user prompt.
    request_with "$1" '"role": "user"'
}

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
wait_for_port "$PORT_REQ"

echo "1/10 usage output"
out=$("$BIN" 2>&1)
expect_contains "$out" 'usage: jagent' "usage"
expect_contains "$out" 'JAGENT_API_BASE' "usage documents env vars"
expect_contains "$out" 'JAGENT_TIMEOUT_MS' "usage documents the timeout override"
expect_contains "$out" 'JAGENT_MAX_REPEATS' "usage documents the repeat override"
expect_contains "$out" 'JAGENT_THINKING' "usage documents the thinking effort override"
expect_contains "$out" 'JAGENT_MAX_TOKENS' "usage documents the output token override"

echo "2/10 streaming tool loop"
out=$(JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "streaming got the tool result back"

echo "3/10 non-streaming tool loop"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "non-streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "non-streaming got the tool result back"

echo "4/10 JAGENT_MAX_TURNS override"
out=$(JAGENT_MAX_TURNS=1 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "max_turns=1 still ran one tool call"
expect_contains "$out" 'stopped after 1 turns' "max_turns=1 stopped the loop"

echo "5/10 JAGENT_TIMEOUT_MS override (timeout path)"
out=$(JAGENT_TIMEOUT_MS=200 JAGENT_API_BASE="$SLEEP_BASE" "$BIN" "sleep test" 2>/dev/null)
expect_contains "$out" '[bash #0] sleep 3' "sleep command ran"
expect_contains "$out" 'timed out after 200 ms' "200 ms timeout took effect"

echo "6/10 a repeated command is reported, the loop is broken"
: >"$MOCK_LOG_DIR/loop.log"   # assert on this run's requests, not an earlier one's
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
# `request_with` picks that one request body out of the log; see its comment.
expect_contains "$(request_with "$MOCK_LOG_DIR/loop.log" 'this exact command 2 times')" 'you have run this exact command 2 times' "the model was told about the repeat"

REQ_BASE="http://127.0.0.1:$PORT_REQ/v1"

echo "7/10 the task is the whole command line, not just the first argument"
# Every run logs on its own (: > below), and the prompt is the user message it
# carries - the same message on every turn of that run.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" fix the failing tests 2>/dev/null >/dev/null
expect_contains "$(prompt_of "$MOCK_LOG_DIR/req.log")" '"content": "fix the failing tests"' "unquoted arguments were joined into one prompt"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" "do the thing" 2>/dev/null >/dev/null
expect_contains "$(prompt_of "$MOCK_LOG_DIR/req.log")" '"content": "do the thing"' "a single quoted argument still arrives as itself"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" summarize the read me and the changelog 2>/dev/null >/dev/null
expect_contains "$(prompt_of "$MOCK_LOG_DIR/req.log")" '"content": "summarize the read me and the changelog"' "a longer task keeps every word, in order"

echo "8/10 thinking effort and max tokens reach the API"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_THINKING=xhigh JAGENT_MAX_TOKENS=65536 JAGENT_API_BASE="$REQ_BASE" "$BIN" "think hard" 2>/dev/null >/dev/null
req_log="$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)"
expect_contains "$req_log" '"reasoning_effort": "xhigh"' "the effort was sent as reasoning_effort"
expect_contains "$req_log" '"max_tokens": 65536' "the output budget was sent as max_tokens"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_THINKING=low JAGENT_API_BASE="$REQ_BASE" "$BIN" "think lightly" 2>/dev/null >/dev/null
req_log="$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)"
expect_contains "$req_log" '"reasoning_effort": "low"' "the non-streaming path sends the effort too"
# The default sends neither parameter: endpoints that reject unknown ones keep
# working. The whole log is searched - a run must not mention the parameter at
# all, on any of its turns.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_API_BASE="$REQ_BASE" "$BIN" "plain" 2>/dev/null >/dev/null
case "$(cat "$MOCK_LOG_DIR/req.log")" in *reasoning_effort*) fail "default should not send reasoning_effort";; esac
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" max_tokens)" '"max_tokens": 65536' "the default output budget is the variant maximum"
# JAGENT_MAX_TOKENS=0 omits the cap; a bad effort warns and falls back to off.
JAGENT_MAX_TOKENS=0 JAGENT_THINKING=medium JAGENT_API_BASE="$REQ_BASE" "$BIN" "x" >"$MOCK_LOG_DIR/warn.log" 2>&1 || true
expect_contains "$(cat "$MOCK_LOG_DIR/warn.log")" 'JAGENT_THINKING="medium" is not a known effort' "unknown effort warns and falls back"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_MAX_TOKENS=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" "x" 2>/dev/null >/dev/null
case "$(cat "$MOCK_LOG_DIR/req.log")" in *max_tokens*) fail "max_tokens=0 should omit the cap";; esac

echo "9/10 JAGENT_MAX_REPEATS overrides how long a repeat is tolerated"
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

echo "10/10 invalid overrides warn and fall back"
out=$(JAGENT_MAX_TURNS=abc JAGENT_TIMEOUT_MS=-5 JAGENT_API_BASE=http://127.0.0.1:9/v1 "$BIN" "x" 2>&1 || true)
expect_contains "$out" 'JAGENT_MAX_TURNS="abc" is not a positive integer; using default 100' "bad max turns warns"
expect_contains "$out" 'JAGENT_TIMEOUT_MS="-5" is not a positive integer; using default 30000' "bad timeout warns"

echo "all checks passed"
