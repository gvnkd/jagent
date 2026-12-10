#!/bin/sh
# End-to-end test for jagent against the offline mock endpoint (mock_server.py).
# Exercises: usage output, the task being the whole command line (not just the
# first argument), streaming and non-streaming tool loops, tool-call reassembly
# from SSE fragments, JAGENT_MAX_TURNS, JAGENT_TIMEOUT_MS (the timeout path via
# a mock that asks for "sleep 3"), loop detection (the mock's "loop" mode,
# which repeats one command forever), invalid env handling, the
# thinking-effort / max-tokens request parameters, the working directory the
# bash tool runs its commands in (JAGENT_CWD, the default, and the optional "cwd"
# argument of a call), and the user prompt the harness sends - all of the last
# ones checked against what the mock actually receives, via
# JAGENT_MOCK_LOG_REQUEST=1. Section 12 exercises the bash tool's default
# asynchronous path end to end: the call starts the command detached, the
# "[done]" notification lands in the next turn's history, the sync flag
# round-trips the wire, and JAGENT_PENDING_LINES caps the batch. Section 14
# guards the async contract itself: the call must answer before a slow
# command has finished, which the "[done]" line's own elapsed time proves.
# Section 15 guards the sync flag's spelling: the schema declares it a
# boolean, and the parser also accepts the string "true" a model was taught
# by an older string-typed schema.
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
# JAGENT_CWD is cleared like JAGENT_API_BASE: an inherited one would make the
# "commands run where jagent was started" check pass for the wrong reason.
unset JAGENT_CWD
unset JAGENT_PENDING_LINES
# JAGENT_API_BASE is set per run; cleared so an inherited one cannot point a
# check at a real endpoint (the last section deliberately aims at a dead port).
unset JAGENT_API_BASE
PORT_MAIN=8901
PORT_SLEEP=8902
PORT_LOOP=8903
# Resolved to an absolute path once, here. The working-directory checks below run
# jagent from another directory, and a `./jagent` handed to them no longer exists
# once they have cd-ed: "No such file or directory" for a path that was there a
# moment ago (see .agent/wiki/docs/shell-scripting-traps).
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
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"

# The directory the checks run commands in: a scratch one, so nothing a command
# writes lands in the repository and the expected answer is a path no checkout
# happens to have. TMPDIR keeps it out of /tmp when that is a fixture here.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jagent-cwd.XXXXXX")"

MOCK_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jagent-mock-logs.XXXXXX")"
mkdir -p "$MOCK_LOG_DIR"

cleanup() {
    [ -n "${M1:-}" ] && kill "$M1" 2>/dev/null
    [ -n "${M2:-}" ] && kill "$M2" 2>/dev/null
    [ -n "${M3:-}" ] && kill "$M3" 2>/dev/null
    [ -n "${M4:-}" ] && kill "$M4" 2>/dev/null
    [ -n "${PWD_MOCK:-}" ] && kill "$PWD_MOCK" 2>/dev/null
    [ -n "${M5:-}" ] && kill "$M5" 2>/dev/null
    [ -n "${M6:-}" ] && kill "$M6" 2>/dev/null
    [ -n "${M7:-}" ] && kill "$M7" 2>/dev/null
    [ -n "${M8:-}" ] && kill "$M8" 2>/dev/null
    rm -rf "$WORK_DIR" 2>/dev/null
    return 0
}
trap cleanup EXIT

# Log mock output to files so a failed bind is diagnosable.
"$PYTHON" mock_server.py "$PORT_MAIN" >"$MOCK_LOG_DIR/main.log" 2>&1 &
M1=$!
# The sleep mock asks to run synchronously: the timeout only exists on the
# sync path, and test 5 asserts it fires.
JAGENT_MOCK_SYNC=1 JAGENT_MOCK_COMMAND="sleep 3" "$PYTHON" mock_server.py "$PORT_SLEEP" >"$MOCK_LOG_DIR/sleep.log" 2>&1 &
M2=$!
# A mock that never answers in prose, only asking for the same command again.
JAGENT_MOCK_MODE="loop" JAGENT_MOCK_COMMAND="echo same" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_LOOP" >"$MOCK_LOG_DIR/loop.log" 2>&1 &
M3=$!
# A logging mock, for the checks that care what went over the wire: the request
# parameters, the tool schema and the user prompt assembled from the command line.
PORT_REQ=8904
JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_REQ" >"$MOCK_LOG_DIR/req.log" 2>&1 &
M4=$!
# (A mock that asks for `pwd` is started per check further down, on its own port:
#  it needs an environment of its own, and a suite-wide mock is already bound.)

fail() { echo "FAIL: $1" >&2; exit 1; }

expect_contains() {
    # expect_contains <haystack> <needle> <label>
    case "$1" in *"$2"*) ;; *) fail "$3: expected output to contain: $2
--- actual output ---
$1
-------------------";; esac
}

expect_not_contains() {
    # expect_not_contains <haystack> <needle> <label>
    case "$1" in *"$2"*) fail "$3: expected output NOT to contain: $2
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

# A mock for the default asynchronous path: the command it asks for carries no
# flag, so jagent starts it detached.
PORT_ASYNC=8905
JAGENT_MOCK_LOG_REQUEST=1 JAGENT_MOCK_COMMAND="echo async-done" "$PYTHON" mock_server.py "$PORT_ASYNC" >"$MOCK_LOG_DIR/async.log" 2>&1 &
M5=$!

wait_for_port "$PORT_MAIN"
wait_for_port "$PORT_SLEEP"
wait_for_port "$PORT_LOOP"
wait_for_port "$PORT_REQ"
wait_for_port "$PORT_ASYNC"

echo "1/11 usage output"
out=$("$BIN" 2>&1)
expect_contains "$out" 'usage: jagent' "usage"
expect_contains "$out" 'JAGENT_API_BASE' "usage documents env vars"
expect_contains "$out" 'JAGENT_TIMEOUT_MS' "usage documents the timeout override"
expect_contains "$out" 'JAGENT_MAX_REPEATS' "usage documents the repeat override"
expect_contains "$out" 'JAGENT_THINKING' "usage documents the thinking effort override"
expect_contains "$out" 'JAGENT_MAX_TOKENS' "usage documents the output token override"
expect_contains "$out" 'JAGENT_CWD' "usage documents the working directory override"

echo "2/11 streaming tool loop"
out=$(JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "streaming got the tool result back"

echo "3/11 non-streaming tool loop"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "non-streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "non-streaming got the tool result back"

echo "4/11 JAGENT_MAX_TURNS override"
out=$(JAGENT_MAX_TURNS=1 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] echo hello from the jagent mock' "max_turns=1 still ran one tool call"
expect_contains "$out" 'stopped after 1 turns' "max_turns=1 stopped the loop"

echo "5/11 JAGENT_TIMEOUT_MS override (timeout path)"
# The timeout applies to sync calls, and the sleep mock asks for one, so the
# kill fires inside the tool call rather than in the end-of-run sweep.
out=$(JAGENT_TIMEOUT_MS=200 JAGENT_API_BASE="$SLEEP_BASE" "$BIN" "sleep test" 2>/dev/null)
expect_contains "$out" '[bash #0] sleep 3' "sleep command ran"
expect_contains "$out" 'timed out after 200 ms' "200 ms timeout took effect"

echo "6/11 a repeated command is reported, the loop is broken"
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

echo "7/11 the task is the whole command line, not just the first argument"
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

echo "8/11 thinking effort and max tokens reach the API"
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

echo "9/11 JAGENT_MAX_REPEATS overrides how long a repeat is tolerated"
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

echo "10/11 the working directory: JAGENT_CWD, the default, and a call's own cwd"
# The tool description is what the model reads about where its commands run, so
# it must name the directory - not a placeholder, and not the repository the
# tests happen to live in. request_with picks the request body out of the mock's
# log by a string it must hold (see its comment); '"tools"' is in every body, so
# the last one - the final turn of this run - is the one read here.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" "where am I" 2>/dev/null >/dev/null
tools="$(request_with "$MOCK_LOG_DIR/req.log" '"tools"')"
expect_contains "$tools" "The command starts in the working directory $PWD;" "the tool description names the directory commands start in"
expect_contains "$tools" '"cwd": {' "the tool schema offers the optional cwd argument"
expect_contains "$tools" '"required": [' "cwd is optional; only command is required"
case "$tools" in *'"required": ["command", "cwd"]'*) fail "cwd should not be a required argument";; esac

# JAGENT_CWD points the run somewhere else entirely, and the description follows.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_CWD="$WORK_DIR" JAGENT_STREAM=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" "where am I" 2>/dev/null >/dev/null
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" '"tools"')" "The command starts in the working directory $WORK_DIR;" "JAGENT_CWD is what the tool description says"

# One mock for both checks below, on a second port: the first one is already
# bound by the suite and a server that is merely killed keeps its port until the
# kernel notices, which would leave the second check answering from the first
# check's environment.
PORT_PWD=8907

ask_and_stop_pwd_mock () {
    # ask_and_stop_pwd_mock [command] [cwd]
    #
    # The mock's two knobs, passed through as they are: $1 is JAGENT_MOCK_COMMAND
    # (the command the mock asks for; empty keeps the mock's own default) and $2
    # is JAGENT_MOCK_CWD (the "cwd" argument the asked call carries; empty means
    # the call carries no cwd). Both are unset when empty, so a value set by an
    # earlier check cannot leak into this one.
    : >"$MOCK_LOG_DIR/pwd.log"
    if [ -n "${1:-}" ]; then export JAGENT_MOCK_COMMAND="$1"; else unset JAGENT_MOCK_COMMAND; fi
    if [ -n "${2:-}" ]; then export JAGENT_MOCK_CWD="$2"; else unset JAGENT_MOCK_CWD; fi
    # Request logging on: the check below reads the call's "cwd" argument out of
    # this log, the same way the wire checks read the other request parameters.
    # The checks read the synchronous report ("stdout:" block), so the calls
    # ask to run synchronously; without the flag they would start detached.
    JAGENT_MOCK_SYNC=1 JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_PWD" >"$MOCK_LOG_DIR/pwd.log" 2>&1 &
    PWD_MOCK=$!
    wait_for_port "$PORT_PWD"
    # The mock prints one line when it comes up, naming the command it will ask
    # for; that line is the proof the environment above reached it, and the only
    # record there is if a later check fails.
    cat "$MOCK_LOG_DIR/pwd.log" >&2
}

stop_pwd_mock () {
    if [ -n "$PWD_MOCK" ]; then
        kill "$PWD_MOCK" 2>/dev/null || true
        wait "$PWD_MOCK" 2>/dev/null || true
        PWD_MOCK=""
    fi
}

# The default: the directory jagent itself was started in. The run is started
# from $WORK_DIR (a subshell cd, so the rest of the suite is unaffected) and the
# command answers `pwd`, which is the directory the harness put the child in.
ask_and_stop_pwd_mock "pwd"
PWD_BASE="http://127.0.0.1:$PORT_PWD/v1"
out=$(cd "$WORK_DIR" && JAGENT_STREAM=0 JAGENT_API_BASE="$PWD_BASE" "$BIN" "where am I" 2>/dev/null)
if [ -z "$out" ]; then
    # A run that printed nothing: the mock it talked to is the likely reason, and
    # its log is the only record of what it was started as.
    echo "the run printed nothing; the mock's log:" >&2
    cat "$MOCK_LOG_DIR/pwd.log" >&2
fi
expect_contains "$out" '[bash #0] pwd' "the cwd mock's command ran"
expect_contains "$out" "stdout:
$WORK_DIR" "commands run in the directory jagent was started in"
# JAGENT_CWD overrides that directory for the same run.
out=$(JAGENT_STREAM=0 JAGENT_CWD=/ JAGENT_API_BASE="$PWD_BASE" "$BIN" "where am I" 2>/dev/null)
expect_contains "$out" "stdout:
/" "JAGENT_CWD is the directory the command runs in"
stop_pwd_mock

# A call that names a directory of its own. Both halves of the round trip are
# checkable here: the argument reaching the endpoint, and the command having run
# where it was told to.
# The command is `pwd` so stdout is the directory itself - the assertion below
# is about where the command ran, not about a fixture's own output.
ask_and_stop_pwd_mock "pwd" "$WORK_DIR"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$PWD_BASE" "$BIN" "look in the scratch directory" 2>/dev/null)
# The call's arguments are nested JSON inside the logged request: quotes
# backslash-escaped, and jagent's serializer writes them tight - \"cwd\":\"...
# \" with no space after the colon (the mock's own json.dumps leaves a space;
# what comes back over the wire is jagent's re-serialization of the call, which
# is the round trip this check is about: parse, store, send back). The needle is
# built by concatenation - single quotes keep the backslashes literal, and
# $WORK_DIR sits outside them so the path is expanded. Single-quoting the whole
# needle left it unexpanded and unmatched at once (an earlier version of this
# check did both: doubled backslashes *and* the mock's spaced form).
needle='\"cwd\":\"'"$WORK_DIR"'\"'
expect_contains "$(cat "$MOCK_LOG_DIR/pwd.log")" "$needle" "the call carried its cwd argument to the endpoint"
expect_contains "$out" "stdout:
$WORK_DIR" "the command ran in the directory the call named"
stop_pwd_mock

echo "11/11 invalid overrides warn and fall back"
out=$(JAGENT_MAX_TURNS=abc JAGENT_TIMEOUT_MS=-5 JAGENT_API_BASE=http://127.0.0.1:9/v1 "$BIN" "x" 2>&1 || true)
expect_contains "$out" 'JAGENT_MAX_TURNS="abc" is not a positive integer; using default 100' "bad max turns warns"
expect_contains "$out" 'JAGENT_TIMEOUT_MS="-5" is not a positive integer; using default 30000' "bad timeout warns"

echo "12/12 async bash calls: started detached, [done] notifies the next turn"
ASYNC_BASE="http://127.0.0.1:$PORT_ASYNC/v1"
# The run: turn 0 starts the async command, turn 1 must open with its [done]
# notification (the mock's short echo is long done by then). JAGENT_STREAM=0 to
# keep the transcript to the tool lines.
: >"$MOCK_LOG_DIR/async.log"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$ASYNC_BASE" "$BIN" "run it in the background" 2>/dev/null)
expect_contains "$out" 'async: started with pid' "an async call answers at once, with the pid"
case "$out" in *'exit code:'*) fail "async: the tool result must not carry an exit code - the command was not waited for";; esac
expect_contains "$out" '[done] async bash' "the finish is notified"
expect_contains "$out" 'exited with code 0' "the command ran to its end"
expect_contains "$out" 'async-done' "the notification carries the command's output"
# The "it is done" signal is injected at the start of the next turn, so the
# second request's history holds it - asserted against the mock's log, not the
# transcript.
expect_contains "$(request_with "$MOCK_LOG_DIR/async.log" '[async notification]')" '[async notification]' "the notification reached the model"
expect_contains "$(request_with "$MOCK_LOG_DIR/async.log" 'exited with code 0')" 'exited with code 0' "the notification names how it ended"
expect_contains "$(request_with "$MOCK_LOG_DIR/async.log" 'async-done')" 'async-done' "the notification carries the output"
# The async calls never ask to wait: no replayed call carries the sync flag
# (jagent's compact serializer writes it as "sync":true, no space).
expect_not_contains "$(request_with "$MOCK_LOG_DIR/async.log" 'tool_call_id')" '\"sync\":true' "the async calls never carry the sync flag"
# JAGENT_PENDING_LINES caps how many notification lines one turn keeps. The
# mock starts one async command per turn, so turn 2's batch has 2 lines; with
# the cap at 1 only the last stays. JAGENT_MAX_TURNS=2 ends the run right after.
: >"$MOCK_LOG_DIR/async.log"
out=$(JAGENT_PENDING_LINES=1 JAGENT_MAX_TURNS=2 JAGENT_STREAM=0 JAGENT_API_BASE="$ASYNC_BASE" "$BIN" "background again" 2>/dev/null)
second_history="$(request_with "$MOCK_LOG_DIR/async.log" '"role": "user"')"
expect_contains "$second_history" '[async notification]' "a capped batch is still delivered"
case "$second_history" in
    *'exited with code 0 after '*' ms; output (first 16000 bytes):'*)
        fail "JAGENT_PENDING_LINES=1 should keep only the last notification line, without the output tail"
        ;;
esac

echo "13/13 sync bash calls: run to the end inside the call"
PORT_SYNC=8908
JAGENT_MOCK_SYNC=1 JAGENT_MOCK_LOG_REQUEST=1 JAGENT_MOCK_COMMAND="echo sync-result && pwd" "$PYTHON" mock_server.py "$PORT_SYNC" >"$MOCK_LOG_DIR/sync.log" 2>&1 &
M6=$!
wait_for_port "$PORT_SYNC"
SYNC_BASE="http://127.0.0.1:$PORT_SYNC/v1"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$SYNC_BASE" "$BIN" "run it and tell me" 2>/dev/null)
expect_contains "$out" 'exit code: 0' "a sync call reports the exit code - it waited"
expect_contains "$out" 'sync-result' "the tool result carries the output"
expect_not_contains "$out" 'async: started with pid' "a sync call is not started detached"
expect_not_contains "$out" '[done] async bash' "a sync call never gets a [done] notification"
expect_contains "$(cat "$MOCK_LOG_DIR/sync.log")" '\"sync\":true' "the sync flag reached the endpoint"
expect_not_contains "$out" 'jagent-async-' "a sync call's result never mentions the async log path"
kill "$M6" 2>/dev/null || true

echo "14/14 an async call answers before the command has finished"
# The contract: the call returns at once, so the harness records the start
# time before the command could have done any work, and a 2-second command's
# [done] reports at least its sleep. The launcher once waited for the command
# before answering: then the start time was recorded after the finish and the
# same [done] reported only the few hundred milliseconds in between.
PORT_SLOW=8909
JAGENT_MOCK_COMMAND="sleep 2; echo async-slow-done" "$PYTHON" mock_server.py "$PORT_SLOW" >"$MOCK_LOG_DIR/slow.log" 2>&1 &
M7=$!
wait_for_port "$PORT_SLOW"
SLOW_BASE="http://127.0.0.1:$PORT_SLOW/v1"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$SLOW_BASE" "$BIN" "start it and move on" 2>/dev/null)
expect_contains "$out" 'async: started with pid' "the async call answered"
expect_contains "$out" '[done] async bash' "the finish was notified"
expect_contains "$out" 'async-slow-done' "the notification carries the command's output"
elapsed=$(printf '%s\n' "$out" | sed -n 's/.*exited with code 0 after \([0-9][0-9]*\) ms.*/\1/p' | head -1)
[ -n "$elapsed" ] || fail "the [done] line did not carry an elapsed time"
if [ "$elapsed" -lt 1500 ]; then
    fail "the async call waited for the command: [done] reports only ${elapsed} ms for a 2-second command"
fi
kill "$M7" 2>/dev/null || true

echo "15/15 a string-spelled sync flag still runs synchronously"
# A model answers the schema it was shown: when "sync" was declared a string
# property it sent "true" as a string, which the harness used to read as
# "not set" - every call ran detached, and the model could never wait for
# a result. The schema declares the boolean type now, and the parser also
# accepts the string spelling.
PORT_SYNCSTR=8910
JAGENT_MOCK_SYNC_STRING=1 JAGENT_MOCK_LOG_REQUEST=1 JAGENT_MOCK_COMMAND="echo sync-string-result" "$PYTHON" mock_server.py "$PORT_SYNCSTR" >"$MOCK_LOG_DIR/syncstr.log" 2>&1 &
M8=$!
wait_for_port "$PORT_SYNCSTR"
SYNCSTR_BASE="http://127.0.0.1:$PORT_SYNCSTR/v1"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$SYNCSTR_BASE" "$BIN" "run it and tell me" 2>/dev/null)
expect_contains "$out" 'exit code: 0' "a string-spelled sync flag ran to the end inside the call"
expect_contains "$out" 'sync-string-result' "the tool result carries the output"
expect_not_contains "$out" 'async: started with pid' "the call was not started detached"
expect_contains "$(request_with "$MOCK_LOG_DIR/syncstr.log" '"tools"')" '"sync": {"type": "boolean"' "the schema declares sync as a boolean"
kill "$M8" 2>/dev/null || true

echo "all checks passed"
