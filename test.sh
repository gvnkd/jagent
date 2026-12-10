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
# by an older string-typed schema. Section 16 exercises the second tool,
# ask_user: the schema reaches the endpoint, the model's questions document
# round-trips the wire, and the piped run (no terminal) answers with the
# "not a terminal" report instead of blocking. Section 17 does what section 16
# cannot - it gives jagent a pty and walks the questionnaire there, checking
# every drawn line starts at column 0 (raw mode must keep the driver's NL ->
# CR+LF mapping, or the page renders as a staircase). Section 18 walks the same
# questionnaire with up/down and checks the option cursor escapes a multi
# question at its first and last option (up at the first, down at the last:
# the neighbouring question, across the page edge too - the old walk wrapped
# the cursor inside the options and could never leave them). Sections 19-21
# cover the repeat gate: the counter is a consecutive streak that resets when
# a different command runs, a refused repeat reports back to the model without
# ending the session, the repeat note only claims identical output when it
# really is identical, and async [done] notifications keep their header and
# multi-line output (and preserve quotes/backslashes in the command).
# Section 22 checks the bash tool's mandatory "title": required in the schema,
# replayed in the history, and a call without it refused as a tool error.
# Section 23 checks the list_shells tool: the schema reaches the endpoint, a
# running async shell is reported with its title and pid, and the empty case
# says so. Section 24 runs ask_user on a pty with streaming enabled and checks
# the tool call's id survives into the history and matches the tool result's
# tool_call_id - without it the model could not match the answers to its call
# and asked the same questions again. Section 25 checks parallel streamed tool
# calls reassemble by their `index` rather than merging into the last call.
# Section 26 walks the interactive prompt (the no-argument run on a terminal)
# on a pty: cursor placement, typed text, UTF-8 backspace, ctrl+left word
# jumps, shift+enter / alt+enter / bracketed-paste newlines, plain-enter
# submit, and the task reaching the endpoint with its newlines intact; esc
# cancels without sending anything and restores the terminal modes.
#
# Usage: ./test.sh [path-to-jagent]   (default: ./jagent, or builds a temp one)
set -eu

cd "$(dirname "$0")"
PYTHON="${PYTHON:-python3}"
# The jagent knobs this suite reasons about. The dev shell exports them
# (.envrc -> `use flake`), and every check below asserts either what jagent
# sends by default or what it does with one override: an inherited
# JAGENT_THINKING or JAGENT_MAX_TOKENS would leak into the default-reasoning
# and max-tokens checks and fail them. So each knob is cleared here and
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

# One mock, killed without tripping `set -e`: a mock that already exited makes
# kill fail, and `[ -n ... ] && kill ...` as the last command of the trap would
# then abort the trap before the cleanup below ever runs (the suite would print
# "all checks passed" and still exit 1). `|| true` on every line, and the whole
# body wrapped so the trap always ends 0.
kill_mock() {
    [ -n "${1:-}" ] && kill "$1" 2>/dev/null || true
    return 0
}

cleanup() {
    kill_mock "${M1:-}"
    kill_mock "${M2:-}"
    kill_mock "${M3:-}"
    kill_mock "${M4:-}"
    kill_mock "${PWD_MOCK:-}"
    kill_mock "${M5:-}"
    kill_mock "${M6:-}"
    kill_mock "${M7:-}"
    kill_mock "${M8:-}"
    kill_mock "${M9:-}"
    kill_mock "${M10:-}"
    kill_mock "${M11:-}"
    kill_mock "${M12:-}"
    kill_mock "${M13:-}"
    kill_mock "${M14:-}"
    kill_mock "${M15:-}"
    kill_mock "${M16:-}"
    kill_mock "${M17:-}"
    kill_mock "${M18:-}"
    kill_mock "${M19:-}"
    kill_mock "${M20:-}"
    rm -rf "$WORK_DIR" 2>/dev/null || true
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
    grep -a -F -- "$2" "$1" | tail -1 || true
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

echo "1/26 usage output"
out=$("$BIN" 2>&1)
expect_contains "$out" 'usage: jagent' "usage"
expect_contains "$out" 'reads the task from a prompt' "usage mentions the interactive prompt"
expect_contains "$out" 'JAGENT_API_BASE' "usage documents env vars"
expect_contains "$out" 'JAGENT_TIMEOUT_MS' "usage documents the timeout override"
expect_contains "$out" 'JAGENT_MAX_REPEATS' "usage documents the repeat override"
expect_contains "$out" 'JAGENT_THINKING' "usage documents the thinking effort override"
expect_contains "$out" 'JAGENT_MAX_TOKENS' "usage documents the output token override"
expect_contains "$out" 'JAGENT_CWD' "usage documents the working directory override"

echo "2/26 streaming tool loop"
out=$(JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo hello from the jagent mock' "streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "streaming got the tool result back"

echo "3/26 non-streaming tool loop"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo hello from the jagent mock' "non-streaming ran the tool"
expect_contains "$out" 'hello from the jagent mock' "non-streaming got the tool result back"

echo "4/26 JAGENT_MAX_TURNS override"
out=$(JAGENT_MAX_TURNS=1 JAGENT_API_BASE="$BASE" "$BIN" "do the thing" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo hello from the jagent mock' "max_turns=1 still ran one tool call"
expect_contains "$out" 'stopped after 1 turns' "max_turns=1 stopped the loop"

echo "5/26 JAGENT_TIMEOUT_MS override (timeout path)"
# The timeout applies to sync calls, and the sleep mock asks for one, so the
# kill fires inside the tool call rather than in the end-of-run sweep.
out=$(JAGENT_TIMEOUT_MS=200 JAGENT_API_BASE="$SLEEP_BASE" "$BIN" "sleep test" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: sleep 3' "sleep command ran"
expect_contains "$out" 'timed out after 200 ms' "200 ms timeout took effect"

echo "6/26 a repeated command is refused, and the session keeps going"
: >"$MOCK_LOG_DIR/loop.log"   # assert on this run's requests, not an earlier one's
# JAGENT_MAX_TURNS bounds the stuck loop mock: the gate refuses the repeats but
# no longer ends the session, so the run goes on to the turn cap.
out=$(JAGENT_MAX_TURNS=5 JAGENT_STREAM=0 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo same' "the loop mock's command ran the first time"
expect_contains "$out" '[bash #1] mock command: echo same' "a repeated command is still run once"
expect_contains "$out" '[bash #2] mock command: echo same' "a repeated command is still run twice"
expect_contains "$out" 'already run this exact command 4 times in a row' "the repeat gate fired"
expect_contains "$out" 'do not run it again' "the refusal tells the agent not to repeat"
expect_contains "$out" 'stopped after 5 turns without a final answer' "the repeat gate did not kill the session"
# The default lets three identical commands in a row run (turns #0, #1, #2);
# the fourth and fifth are refused instead of being run again.
case "$out" in *'[bash #3]'*) fail "loop detection: a 4th identical command should not run";; esac
case "$out" in *'[bash #4]'*) fail "loop detection: a 5th identical command should not run";; esac
# Both the per-repeat note and the refusal go to the model as tool results;
# check them against what the mock actually received.
expect_contains "$(request_with "$MOCK_LOG_DIR/loop.log" 'this exact command 2 times')" 'you have run this exact command 2 times in a row' "the model was told about the repeat"
expect_contains "$(request_with "$MOCK_LOG_DIR/loop.log" 'do not run it again')" 'do not run it again' "the model received the refusal as a tool result"

REQ_BASE="http://127.0.0.1:$PORT_REQ/v1"

echo "7/26 the task is the whole command line, not just the first argument"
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

echo "8/26 thinking effort and max tokens reach the API"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_THINKING=xhigh JAGENT_MAX_TOKENS=65536 JAGENT_API_BASE="$REQ_BASE" "$BIN" "think hard" 2>/dev/null >/dev/null
req_log="$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)"
expect_contains "$req_log" '"reasoning_effort": "xhigh"' "the effort was sent as reasoning_effort"
expect_contains "$req_log" '"max_tokens": 65536' "the output budget was sent as max_tokens"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_STREAM=0 JAGENT_THINKING=low JAGENT_API_BASE="$REQ_BASE" "$BIN" "think lightly" 2>/dev/null >/dev/null
req_log="$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)"
expect_contains "$req_log" '"reasoning_effort": "low"' "the non-streaming path sends the effort too"
# The default explicitly disables reasoning: reasoning models (Qwen, DeepSeek,
# gpt-oss, ...) think by default when reasoning_effort is omitted, so "off"
# has to go on the wire as "none". "off" stays an alias for "none".
: >"$MOCK_LOG_DIR/req.log"
JAGENT_API_BASE="$REQ_BASE" "$BIN" "plain" 2>/dev/null >/dev/null
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)" '"reasoning_effort": "none"' "default sends reasoning_effort none"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_THINKING=off JAGENT_API_BASE="$REQ_BASE" "$BIN" "plain" 2>/dev/null >/dev/null
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)" '"reasoning_effort": "none"' "JAGENT_THINKING=off aliases none"
# JAGENT_THINKING=omit sends no reasoning_effort at all, for endpoints that
# reject unknown parameters. The whole log is searched, on every turn.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_THINKING=omit JAGENT_API_BASE="$REQ_BASE" "$BIN" "plain" 2>/dev/null >/dev/null
case "$(cat "$MOCK_LOG_DIR/req.log")" in *reasoning_effort*) fail "JAGENT_THINKING=omit should not send reasoning_effort";; esac
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" max_tokens)" '"max_tokens": 65536' "the default output budget is the variant maximum"
# JAGENT_MAX_TOKENS=0 omits the cap; a bad effort warns and falls back to none.
: >"$MOCK_LOG_DIR/req.log"
JAGENT_MAX_TOKENS=0 JAGENT_THINKING=bogus JAGENT_API_BASE="$REQ_BASE" "$BIN" "x" >"$MOCK_LOG_DIR/warn.log" 2>&1 || true
expect_contains "$(cat "$MOCK_LOG_DIR/warn.log")" 'JAGENT_THINKING="bogus" is not a known effort' "unknown effort warns and falls back"
expect_contains "$(request_with "$MOCK_LOG_DIR/req.log" reasoning_effort)" '"reasoning_effort": "none"' "unknown effort falls back to none on the wire"
: >"$MOCK_LOG_DIR/req.log"
JAGENT_MAX_TOKENS=0 JAGENT_API_BASE="$REQ_BASE" "$BIN" "x" 2>/dev/null >/dev/null
case "$(cat "$MOCK_LOG_DIR/req.log")" in *max_tokens*) fail "max_tokens=0 should omit the cap";; esac

# Reasoning in the reply (vLLM/OpenRouter spell it `reasoning`, DeepSeek/Kimi
# `reasoning_content`): shown on screen in both streaming and non-streaming
# modes, and never stored in the history sent back on the next turn.
PORT_REASON=8922
REASON_BASE="http://127.0.0.1:$PORT_REASON/v1"
JAGENT_MOCK_REASONING="pondering the ping" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_REASON" >"$MOCK_LOG_DIR/reason.log" 2>&1 &
M20=$!
wait_for_port "$PORT_REASON"
for mode in 0 1; do
    : >"$MOCK_LOG_DIR/reason.log"
    out=$(JAGENT_STREAM="$mode" JAGENT_THINKING=low JAGENT_API_BASE="$REASON_BASE" "$BIN" "think then answer" 2>/dev/null)
    expect_contains "$out" 'pondering the ping' "stream=$mode shows the model's reasoning"
    expect_contains "$out" 'Tool result was:' "stream=$mode still prints the final answer"
    # Turn 2 carries the whole history: the reasoning text must not be in it.
    history=$(request_with "$MOCK_LOG_DIR/reason.log" '"role": "tool"')
    expect_not_contains "$history" 'pondering the ping' "stream=$mode reasoning is never replayed in the conversation"
done
kill "$M20" 2>/dev/null || true

echo "9/26 JAGENT_MAX_REPEATS overrides how long a repeat is tolerated"
out=$(JAGENT_MAX_REPEATS=0 JAGENT_MAX_TURNS=5 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" 'JAGENT_MAX_REPEATS="0" is not a positive integer; using default 3' "max_repeats=0 warns and falls back"
expect_contains "$out" '[bash #2] mock command: echo same' "the fallback default is 3 identical runs"
expect_contains "$out" 'already run this exact command 4 times in a row' "the fallback default refuses the 4th"
out=$(JAGENT_MAX_REPEATS=5 JAGENT_MAX_TURNS=8 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #4] mock command: echo same' "max_repeats=5 let five identical commands run"
expect_contains "$out" 'already run this exact command 6 times in a row' "max_repeats=5 refused the sixth"
case "$out" in *'[bash #5]'*) fail "loop detection: max_repeats=5 should refuse the sixth identical run";; esac
out=$(JAGENT_MAX_REPEATS=1 JAGENT_MAX_TURNS=3 JAGENT_API_BASE="$LOOP_BASE" "$BIN" "spin" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo same' "max_repeats=1 still ran the first call"
case "$out" in *'[bash #1]'*) fail "loop detection: max_repeats=1 should refuse a second identical run";; esac
expect_contains "$out" 'already run this exact command 2 times in a row' "max_repeats=1 refused the second identical call"

echo "10/26 the working directory: JAGENT_CWD, the default, and a call's own cwd"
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
expect_contains "$tools" '"required": ["command", "title"]' "command and title are required; cwd and sync are optional"
expect_contains "$tools" '"name": "list_shells"' "the list_shells schema reaches the endpoint"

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
expect_contains "$out" '[bash #0] mock command: pwd' "the cwd mock's command ran"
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

echo "11/26 invalid overrides warn and fall back"
out=$(JAGENT_MAX_TURNS=abc JAGENT_TIMEOUT_MS=-5 JAGENT_API_BASE=http://127.0.0.1:9/v1 "$BIN" "x" 2>&1 || true)
expect_contains "$out" 'JAGENT_MAX_TURNS="abc" is not a positive integer; using default 100' "bad max turns warns"
expect_contains "$out" 'JAGENT_TIMEOUT_MS="-5" is not a positive integer; using default 30000' "bad timeout warns"

echo "12/26 async bash calls: started detached, [done] notifies the next turn"
ASYNC_BASE="http://127.0.0.1:$PORT_ASYNC/v1"
# The run: turn 0 starts the async command, turn 1 must open with its [done]
# notification (the mock's short echo is long done by then). JAGENT_STREAM=0 to
# keep the transcript to the tool lines.
: >"$MOCK_LOG_DIR/async.log"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$ASYNC_BASE" "$BIN" "run it in the background" 2>/dev/null)
expect_contains "$out" 'async: started "mock command" with pid' "an async call answers at once, with the pid"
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
# JAGENT_PENDING_LINES caps how many notifications one turn keeps (a whole
# notification: its [done] header plus its output tail, not raw lines).
# JAGENT_MAX_TURNS=2 ends the run right after the second turn.
: >"$MOCK_LOG_DIR/async.log"
out=$(JAGENT_PENDING_LINES=1 JAGENT_MAX_TURNS=2 JAGENT_STREAM=0 JAGENT_API_BASE="$ASYNC_BASE" "$BIN" "background again" 2>/dev/null)
second_history="$(request_with "$MOCK_LOG_DIR/async.log" '"role": "user"')"
expect_contains "$second_history" '[async notification]' "a capped batch is still delivered"
expect_contains "$second_history" '[done] async bash' "a capped notification keeps its [done] header"
expect_contains "$second_history" 'mock command' "a capped notification keeps its title"
expect_contains "$second_history" 'echo async-done exited with code 0' "a capped notification keeps its exit code"
expect_contains "$second_history" 'async-done' "a capped notification keeps its output"

echo "13/26 sync bash calls: run to the end inside the call"
PORT_SYNC=8908
JAGENT_MOCK_SYNC=1 JAGENT_MOCK_LOG_REQUEST=1 JAGENT_MOCK_COMMAND="echo sync-result && pwd" "$PYTHON" mock_server.py "$PORT_SYNC" >"$MOCK_LOG_DIR/sync.log" 2>&1 &
M6=$!
wait_for_port "$PORT_SYNC"
SYNC_BASE="http://127.0.0.1:$PORT_SYNC/v1"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$SYNC_BASE" "$BIN" "run it and tell me" 2>/dev/null)
expect_contains "$out" 'exit code: 0' "a sync call reports the exit code - it waited"
expect_contains "$out" 'sync-result' "the tool result carries the output"
expect_not_contains "$out" 'async: started "mock command" with pid' "a sync call is not started detached"
expect_not_contains "$out" '[done] async bash' "a sync call never gets a [done] notification"
expect_contains "$(cat "$MOCK_LOG_DIR/sync.log")" '\"sync\":true' "the sync flag reached the endpoint"
expect_not_contains "$out" 'jagent-async-' "a sync call's result never mentions the async log path"
kill "$M6" 2>/dev/null || true

echo "14/26 an async call answers before the command has finished"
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
expect_contains "$out" 'async: started "mock command" with pid' "the async call answered"
expect_contains "$out" '[done] async bash' "the finish was notified"
expect_contains "$out" 'async-slow-done' "the notification carries the command's output"
elapsed=$(printf '%s\n' "$out" | sed -n 's/.*exited with code 0 after \([0-9][0-9]*\) ms.*/\1/p' | head -1)
[ -n "$elapsed" ] || fail "the [done] line did not carry an elapsed time"
if [ "$elapsed" -lt 1500 ]; then
    fail "the async call waited for the command: [done] reports only ${elapsed} ms for a 2-second command"
fi
kill "$M7" 2>/dev/null || true

echo "15/26 a string-spelled sync flag still runs synchronously"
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
expect_not_contains "$out" 'async: started "mock command" with pid' "the call was not started detached"
expect_contains "$(request_with "$MOCK_LOG_DIR/syncstr.log" '"tools"')" '"sync": {"type": "boolean"' "the schema declares sync as a boolean"
kill "$M8" 2>/dev/null || true

echo "16/26 the ask_user tool: schema, questions round trip, no-terminal answer"
PORT_ASK=8911
JAGENT_MOCK_ASK=1 JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_ASK" >"$MOCK_LOG_DIR/ask.log" 2>&1 &
M9=$!
wait_for_port "$PORT_ASK"
ASK_BASE="http://127.0.0.1:$PORT_ASK/v1"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$ASK_BASE" "$BIN" "ask me something" 2>/dev/null)
# The transcript line names the tool that ran.
expect_contains "$out" '[ask #0] questionnaire' "the ask_user call ran"
# Piped, there is no terminal to walk: the tool answers right away instead of
# blocking on input that can never come, and the model is told so.
expect_contains "$out" 'no answer: the questionnaire could not run' "a piped run answers without a terminal"
# The schema: both tools are offered, ask_user with its questions property.
tools="$(request_with "$MOCK_LOG_DIR/ask.log" '"tools"')"
expect_contains "$tools" '"name": "ask_user"' "the ask_user schema reaches the endpoint"
expect_contains "$tools" '"questions": {"type": "string"' "the questions argument is a string property"
# The call round-tripped: the replayed call carries the tool name and the
# questions document (jagent's compact serializer writes it tight, the mock's
# log re-serializes with json.dumps - the needle is the name plus the start of
# the escaped document).
expect_contains "$(request_with "$MOCK_LOG_DIR/ask.log" 'tool_call_id')" '"name": "ask_user"' "the replayed call carries the tool name"
expect_contains "$(request_with "$MOCK_LOG_DIR/ask.log" 'tool_call_id')" '{\"questions\":' "the replayed call carries the questions document"
kill "$M9" 2>/dev/null || true

echo "17/26 the ask_user questionnaire on a real terminal: no staircase"
# Section 16 can only see the no-terminal fallback: piped, the walk never runs,
# so the raw-mode terminal code is untested there. This check gives jagent a pty
# (python's pty.fork - no external tool needed) and walks the questionnaire with
# real keys, then looks at what the terminal was told to draw.
#
# What it guards is output post-processing. Raw mode has to turn off echo, line
# buffering and signal handling, but *not* OPOST: without it the driver stops
# mapping NL to CR+LF (ONLCR), and a page written as bare "\n" leaves the cursor
# wherever the previous line ended, so every line starts further right than the
# one before it - a staircase. That is exactly what ask_terminal_begin used to
# do when it cleared c_oflag wholesale; this check fails on it.
PORT_ASKPTY=8912
ASKPTY_BASE="http://127.0.0.1:$PORT_ASKPTY/v1"

# The questions this check walks: a choice question and a text one, so the
# Enter-walks-past-the-default path and the typing path both run. The mock reads
# JAGENT_MOCK_QUESTIONS from its own environment, so it is set on the mock's
# launch line, not on jagent's.
JAGENT_MOCK_ASK=1 JAGENT_MOCK_QUESTIONS='{"pages": [{"title": "Setup", "questions": [
    {"prompt": "Which shell?", "kind": "single", "options": ["sh", "bash", "fish"], "default": 1},
    {"prompt": "Anything else?", "kind": "text"}
]}]}' "$PYTHON" mock_server.py "$PORT_ASKPTY" >"$MOCK_LOG_DIR/askpty.log" 2>&1 &
M10=$!
wait_for_port "$PORT_ASKPTY"

# The walk, driven on a pty. Two Enters walk past the single question to the
# text one, the text is typed, and the last Enter submits from the summary; the
# harness then answers in prose with the transcript. The driver is bounded in
# time and kills jagent if it has not exited by then, so a walk that waits for a
# key that never comes fails the check instead of hanging the suite.
pty_out="$(
    JAGENT_API_BASE="$ASKPTY_BASE" JAGENT_STREAM=0 JAGENT_MODEL=mock \
        "$PYTHON" - "$BIN" <<'PTY_DRIVER'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], [sys.argv[1], "ask me something"])

screen = b""

def drain(seconds):
    """Read whatever the terminal is given for `seconds`, then return."""
    global screen
    end = time.time() + seconds
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.1)
        if not readable:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return
        if not chunk:
            return
        screen += chunk

def send(key):
    os.write(fd, key)
    drain(1.0)

drain(3.0)              # the questionnaire's first page
send(b"\r")            # Enter: past the single question to the text one
send(b"note the thing") # type the answer into the text question
send(b"\r")            # Enter: the text question is the last, so to the summary
send(b"\r")            # Enter on the summary: submit
drain(3.0)              # the harness's closing answer

# Bounded: if jagent is still alive, the walk never finished - kill it so the
# check fails on its output rather than hanging the suite.
deadline = time.time() + 5
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    drain(0.2)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)

os.close(fd)
sys.stdout.buffer.write(screen)
PTY_DRIVER
)"

# The staircase check, on the byte stream rather than the rendered screen: with
# OPOST on, the terminal driver turns every bare "\n" the harness writes into a
# "\r\n" pair, so each drawn line ends CR+LF and the next starts at column 0.
# With OPOST cleared the driver sends a bare "\n" - the cursor stays where the
# line ended and every following line starts further right. So a page that ends
# its lines with bare newlines is the staircase bug, and one that ends them with
# CR+LF is not. (A literal-space check cannot see this: the indentation is a
# cursor position, not bytes on the wire.)
python_check="$MOCK_LOG_DIR/staircase.py"
cat >"$python_check" <<'STAIR'
import sys

data = open(sys.argv[1], "rb").read()
crlf = data.count(b"\r\n")
lf = data.count(b"\n")
bare = lf - crlf
# The questionnaire draws many lines per page; a healthy run has them all
# CR+LF. A handful of bare newlines means the driver is not returning the
# cursor, which is what renders the page as a staircase.
if bare > 2:
    print("FAIL: %d of %d newlines were bare (no CR): the driver is not "
          "returning the cursor, the page renders as a staircase" % (bare, lf))
    sys.exit(1)
print("ok: %d lines, all CR+LF" % crlf)
STAIR

# The captured stream is written to a file rather than fed through a here-doc:
# the driver's output is binary-ish (ANSI escapes) and a shell here-doc would
# mangle it - and $pty_out in a command substitution would strip its trailing
# newlines, which is exactly what this check counts.
pty_file="$MOCK_LOG_DIR/askpty-stream.bin"
printf '%s' "$pty_out" >"$pty_file"
if ! "$PYTHON" "$python_check" "$pty_file"; then
    fail "the questionnaire's newlines did not come back as CR+LF (raw mode cleared OPOST)"
fi

# The answers came back: the typed text was collected and submitted.
expect_contains "$pty_out" 'the user answered:' "the submitted answers reached the model"
expect_contains "$pty_out" 'Anything else? (text): note the thing' "the typed answer came back"
# And the walk really ran on a terminal: pages were drawn, then the summary.
expect_contains "$pty_out" 'Which shell?' "the questionnaire was drawn"
expect_contains "$pty_out" '[ Submit ]' "the summary page was drawn"
kill "$M10" 2>/dev/null || true

echo "18/26 the ask_user option cursor escapes a multi question at its ends"
# A multi question's option list used to wrap inside itself: up at the first
# option wrapped to the last and down at the last wrapped to the first, so up
# and down could never reach the question above or below - the only way out of
# a multi question was Enter. The fix: up at the first option moves to the
# previous question (landing on its last option), down at the last option to
# the next question (its first option), across the page edge too. This check
# walks a two-page questionnaire on a pty - a single, a multi, then a text
# question - and compares every drawn frame (one per redraw; every draw starts
# with the clear+home the driver splits on) against what the walk should have
# landed on: the marked question and the option under the cursor.
PORT_ASKESC=8913
ASKESC_BASE="http://127.0.0.1:$PORT_ASKESC/v1"

# The questions this check walks: page 1 a single and a multi, page 2 a text
# question, so the down-escape crosses the page edge and the up-escape stays
# inside the page. The mock reads JAGENT_MOCK_QUESTIONS from its own
# environment, so it is set on the mock's launch line, not on jagent's.
JAGENT_MOCK_ASK=1 JAGENT_MOCK_QUESTIONS='{"pages": [
    {"title": "First", "questions": [
        {"prompt": "Alpha?", "kind": "single", "options": ["a1", "a2"]},
        {"prompt": "Beta?", "kind": "multi", "options": ["b1", "b2", "b3"]}
    ]},
    {"title": "Second", "questions": [
        {"prompt": "Gamma?", "kind": "text"}
    ]}
]}' "$PYTHON" mock_server.py "$PORT_ASKESC" >"$MOCK_LOG_DIR/askesc.log" 2>&1 &
M11=$!
wait_for_port "$PORT_ASKESC"

# The walk, driven on a pty. Bounded in time like section 17's: if jagent is
# still alive after the keys ran out, it is killed so the check fails on its
# output rather than hanging the suite.
esc_out="$(
    JAGENT_API_BASE="$ASKESC_BASE" JAGENT_STREAM=0 JAGENT_MODEL=mock \
        "$PYTHON" - "$BIN" <<'PTY_DRIVER'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], [sys.argv[1], "ask me something"])

screen = b""

def drain(seconds):
    """Read whatever the terminal is given for `seconds`, then return."""
    global screen
    end = time.time() + seconds
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.1)
        if not readable:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return
        if not chunk:
            return
        screen += chunk

def send(key):
    os.write(fd, key)
    drain(1.0)

UP = b"\x1b[A"
DOWN = b"\x1b[B"
LEFT = b"\x1b[D"
ENTER = b"\r"

drain(3.0)
send(DOWN)             # into the multi question, cursor on its first option
send(DOWN)             # second option
send(DOWN)             # last option
send(DOWN)             # past the last: the next question, on the next page
send(UP)               # the text question is the only one on its page: stays
send(LEFT)             # back to the first page, first question
send(DOWN)             # into the multi question again
send(UP)               # at the first option: the previous question
send(DOWN)             # back into the multi question
send(ENTER)            # the multi is the last question: the next page
send(ENTER)            # the text question is the last: the summary
send(ENTER)            # submit
drain(3.0)

# Bounded: if jagent is still alive, the walk never finished - kill it so the
# check fails on its output rather than hanging the suite.
deadline = time.time() + 5
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    drain(0.2)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)

os.close(fd)
sys.stdout.buffer.write(screen)
PTY_DRIVER
)"

# The captured stream is written to a file rather than fed through a here-doc,
# like section 17's: the driver's output is binary-ish (ANSI escapes) and a
# shell here-doc would mangle it.
esc_file="$MOCK_LOG_DIR/askesc-stream.bin"
printf '%s' "$esc_out" >"$esc_file"

esc_check="$MOCK_LOG_DIR/askesc_frames.py"
cat >"$esc_check" <<'FRAMES'
import re, sys

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

def describe(frame):
    """One drawn frame: its page title, the marked question, the option under
    the cursor, and whether it is the summary page."""
    text = ANSI.sub("", frame.decode("utf-8", "replace"))
    title = current = cursor = None
    kind = "PAGE"
    for line in text.split("\r\n"):
        line = line.rstrip("\r")
        if title is None and re.match(r"^.+ \(\d+/\d+\)$", line):
            title = line
        if line.startswith("> "):
            current = re.sub(r"^\d+ ", "", line[2:].strip())
        if line.startswith("    > "):
            cursor = re.sub(r"^\d+ \[[ x]\] ", "", line[6:].strip())
    if "[ Submit ]" in text:
        kind = "SUMMARY"
    return (title, current, cursor, kind)

data = open(sys.argv[1], "rb").read()
frames = [describe(f) for f in data.split(b"\x1b[2J\x1b[H")[1:]]

# What the walk above should have drawn, frame by frame. Frames 4 and 8 are
# the ones the old walk never reached: down at the last option used to wrap
# back to the first, up at the first used to wrap to the last, and the
# questionnaire could only be left with Enter.
expect = [
    ("First (1/2)", "Alpha?", None, "PAGE"),
    ("First (1/2)", "Beta?", "b1", "PAGE"),
    ("First (1/2)", "Beta?", "b2", "PAGE"),
    ("First (1/2)", "Beta?", "b3", "PAGE"),
    ("Second (2/2)", "Gamma?", None, "PAGE"),   # down past the last option
    ("Second (2/2)", "Gamma?", None, "PAGE"),   # up: one question on the page
    ("First (1/2)", "Alpha?", None, "PAGE"),    # left: back to the first page
    ("First (1/2)", "Beta?", "b1", "PAGE"),
    ("First (1/2)", "Alpha?", None, "PAGE"),    # up at the first option
    ("First (1/2)", "Beta?", "b1", "PAGE"),
    ("Second (2/2)", "Gamma?", None, "PAGE"),   # enter: last question, next page
    (None, None, None, "SUMMARY"),              # enter: the summary
]

ok = True
if len(frames) != len(expect):
    print("FAIL: %d frames drawn, expected %d" % (len(frames), len(expect)))
    ok = False
for i, want in enumerate(expect):
    if i >= len(frames):
        break
    if frames[i] != want:
        print("FAIL: frame %d: expected %r, got %r" % (i, want, frames[i]))
        ok = False
if not ok:
    for i, f in enumerate(frames):
        print("  frame %d: %r" % (i, f))
    sys.exit(1)
print("ok: %d frames, the option cursor escapes at both ends" % len(frames))
FRAMES

if ! "$PYTHON" "$esc_check" "$esc_file"; then
    fail "up/down did not leave the multi question's option list at its ends"
fi
expect_contains "$esc_out" 'the user answered:' "the submitted answers reached the model"
kill "$M11" 2>/dev/null || true

echo "19/26 the repeat counter resets after a different command runs"
PORT_SEQ=8914
SEQ_BASE="http://127.0.0.1:$PORT_SEQ/v1"
# echo a, echo a, echo b, then echo a four times: the echo b in between must
# reset the consecutive-repeat streak, so the first three echo a's after it
# all run and only the fourth is refused.
JAGENT_MOCK_SEQUENCE='["echo a", "echo a", "echo b", "echo a", "echo a", "echo a", "echo a"]' "$PYTHON" mock_server.py "$PORT_SEQ" >"$MOCK_LOG_DIR/seq.log" 2>&1 &
M12=$!
wait_for_port "$PORT_SEQ"
out=$(JAGENT_MAX_TURNS=12 JAGENT_STREAM=0 JAGENT_API_BASE="$SEQ_BASE" "$BIN" "run the sequence" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo a' "sequence: first echo a ran"
expect_contains "$out" '[bash #1] mock command: echo a' "sequence: second echo a ran"
expect_contains "$out" '[bash #2] mock command: echo b' "sequence: echo b ran"
expect_contains "$out" '[bash #3] mock command: echo a' "sequence: the counter reset after echo b, so echo a ran again"
expect_contains "$out" '[bash #4] mock command: echo a' "sequence: echo a ran a second time after the reset"
expect_contains "$out" '[bash #5] mock command: echo a' "sequence: echo a ran a third time after the reset"
expect_contains "$out" 'already run this exact command 4 times in a row' "sequence: the fourth echo a after the reset was refused"
case "$out" in *'[bash #6]'*) fail "sequence: a fourth consecutive echo a after the reset should not run";; esac
expect_contains "$out" 'sequence done' "sequence: the session continued to the final prose answer"
kill "$M12" 2>/dev/null || true

echo "20/26 a repeat note only claims identical output when the output is identical"
PORT_OUT=8915
OUT_BASE="http://127.0.0.1:$PORT_OUT/v1"
JAGENT_MOCK_SEQUENCE="[\"echo same\", \"echo same\", \"echo tick >> $WORK_DIR/ticks; wc -l < $WORK_DIR/ticks\", \"echo tick >> $WORK_DIR/ticks; wc -l < $WORK_DIR/ticks\"]" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_OUT" >"$MOCK_LOG_DIR/out.log" 2>&1 &
M13=$!
wait_for_port "$PORT_OUT"
: >"$MOCK_LOG_DIR/out.log"
out=$(JAGENT_MAX_TURNS=8 JAGENT_STREAM=0 JAGENT_API_BASE="$OUT_BASE" "$BIN" "check outputs" 2>/dev/null)
history="$(request_with "$MOCK_LOG_DIR/out.log" 'only repeat it if the machine state changed')"
expect_contains "$history" 'output is identical; do not run it again expecting a different result.\nexit code: 0\nstdout:\nsame' "an unchanged sync output is reported as identical"
expect_contains "$history" 'only repeat it if the machine state changed, otherwise try a different approach.\nexit code: 0\nstdout:\n2' "a changed sync output is not called identical"
expect_not_contains "$history" 'output is identical; do not run it again expecting a different result.\nexit code: 0\nstdout:\n2' "the changed output never got the identical-output note"
kill "$M13" 2>/dev/null || true

echo "21/26 async notifications keep their header and multi-line output"
PORT_MULTI=8916
MULTI_BASE="http://127.0.0.1:$PORT_MULTI/v1"
# Ten lines of output: the old line-based truncation kept only the last four
# lines and dropped the [done] header, the exit code and lines 1-6.
JAGENT_MOCK_COMMAND="printf 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n'" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_MULTI" >"$MOCK_LOG_DIR/multi.log" 2>&1 &
M14=$!
wait_for_port "$PORT_MULTI"
: >"$MOCK_LOG_DIR/multi.log"
out=$(JAGENT_MAX_TURNS=2 JAGENT_STREAM=0 JAGENT_API_BASE="$MULTI_BASE" "$BIN" "multi line" 2>/dev/null)
expect_contains "$out" '[done] async bash' "multi-line: [done] printed on screen"
history="$(request_with "$MOCK_LOG_DIR/multi.log" '[async notification]')"
expect_contains "$history" '[done] async bash' "multi-line: the [done] header reached the model"
expect_contains "$history" 'exited with code 0' "multi-line: the exit code reached the model"
expect_contains "$out" 'l1
l2
l3
l4
l5
l6
l7
l8
l9
l10' "multi-line: the async launcher kept quotes and backslashes intact on screen"
expect_contains "$history" 'l1\\nl2\\nl3\\nl4\\nl5\\nl6\\nl7\\nl8\\nl9\\nl10' "multi-line: the real newlines reached the model in the history"

# JAGENT_PENDING_LINES caps whole notifications in a multi-command batch: three
# async calls in one turn finish together; with the cap at 2 only the newest
# two are reported, each complete with its [done] header and output.
kill "$M14" 2>/dev/null || true
wait "$M14" 2>/dev/null || true
JAGENT_MOCK_SEQUENCE='[["echo bg1", "echo bg2", "echo bg3"]]' JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_MULTI" >"$MOCK_LOG_DIR/multi.log" 2>&1 &
M14=$!
wait_for_port "$PORT_MULTI"
: >"$MOCK_LOG_DIR/multi.log"
out=$(JAGENT_PENDING_LINES=2 JAGENT_MAX_TURNS=3 JAGENT_STREAM=0 JAGENT_API_BASE="$MULTI_BASE" "$BIN" "batch" 2>/dev/null)
history="$(request_with "$MOCK_LOG_DIR/multi.log" '[async notification]')"
expect_contains "$history" '[done] async bash' "batch: the second-newest notification survived"
expect_contains "$history" 'echo bg2 exited with code 0' "batch: the second-newest command survived"
expect_contains "$history" 'echo bg3 exited with code 0' "batch: the newest notification survived"
expect_not_contains "$history" 'echo bg1 exited with code 0' "batch: the oldest notification was capped out"
kill "$M14" 2>/dev/null || true

echo "22/26 the bash tool's mandatory title: schema, replay, and missing-title refusal"
PORT_TITLE=8917
TITLE_BASE="http://127.0.0.1:$PORT_TITLE/v1"
JAGENT_MOCK_TITLE="check the tree" JAGENT_MOCK_COMMAND="echo titled-run" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_TITLE" >"$MOCK_LOG_DIR/title.log" 2>&1 &
M15=$!
wait_for_port "$PORT_TITLE"
: >"$MOCK_LOG_DIR/title.log"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$TITLE_BASE" "$BIN" "run with a title" 2>/dev/null)
expect_contains "$out" '[bash #0] check the tree: echo titled-run' "the transcript names the call's title"
expect_contains "$out" 'titled-run' "the titled command ran"
expect_contains "$(request_with "$MOCK_LOG_DIR/title.log" 'tool_call_id')" '\"title\":\"check the tree\"' "the title round-tripped into the replayed call history"
kill "$M15" 2>/dev/null || true
wait "$M15" 2>/dev/null || true

# A model that omits the required title gets a tool error it can fix, not a
# dead session - and the command never runs.
JAGENT_MOCK_NO_TITLE=1 JAGENT_MOCK_COMMAND="touch $WORK_DIR/untitled-ran" JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_TITLE" >"$MOCK_LOG_DIR/title.log" 2>&1 &
M15=$!
wait_for_port "$PORT_TITLE"
: >"$MOCK_LOG_DIR/title.log"
out=$(JAGENT_STREAM=0 JAGENT_API_BASE="$TITLE_BASE" "$BIN" "run without a title" 2>/dev/null)
expect_contains "$out" 'requires a short "title"' "a missing title is reported back to the model"
expect_contains "$(request_with "$MOCK_LOG_DIR/title.log" 'requires a short')" 'requires a short' "the missing-title refusal reached the history"
if [ -e "$WORK_DIR/untitled-ran" ]; then
    fail "a bash call without a title must not run its command"
fi
kill "$M15" 2>/dev/null || true

echo "23/26 list_shells reports running async shells with their titles and pids"
PORT_SHELLS=8918
SHELLS_BASE="http://127.0.0.1:$PORT_SHELLS/v1"
JAGENT_MOCK_TITLE="background sleeper" JAGENT_MOCK_SEQUENCE='[["sleep 1.5; echo slept"], {"tool": "list_shells"}]' JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_SHELLS" >"$MOCK_LOG_DIR/shells.log" 2>&1 &
M16=$!
wait_for_port "$PORT_SHELLS"
: >"$MOCK_LOG_DIR/shells.log"
out=$(JAGENT_MAX_TURNS=5 JAGENT_STREAM=0 JAGENT_API_BASE="$SHELLS_BASE" "$BIN" "start it and list it" 2>/dev/null)
expect_contains "$out" '[shells #1] list running async shells' "the list_shells call ran"
expect_contains "$out" '[done] async bash "background sleeper"' "the background sleeper finished and notified"
# Turn 2's request carries the list_shells tool result: the title, the pid and
# the command of the still-running shell.
shells_req="$(request_with "$MOCK_LOG_DIR/shells.log" 'running async shells')"
expect_contains "$shells_req" 'running async shells (1)' "list_shells counted the running shell"
expect_contains "$shells_req" 'background sleeper' "list_shells reported the shell's title"
expect_contains "$shells_req" 'sleep 1.5; echo slept' "list_shells reported the shell's command"
expect_contains "$shells_req" 'pid ' "list_shells reported the shell's pid"
expect_not_contains "$shells_req" 'no async shells are running' "a running shell is not reported as empty"
kill "$M16" 2>/dev/null || true
wait "$M16" 2>/dev/null || true

# With nothing started, list_shells says no async shells are running.
JAGENT_MOCK_SEQUENCE='[{"tool": "list_shells"}]' JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_SHELLS" >"$MOCK_LOG_DIR/shells.log" 2>&1 &
M16=$!
wait_for_port "$PORT_SHELLS"
: >"$MOCK_LOG_DIR/shells.log"
out=$(JAGENT_MAX_TURNS=3 JAGENT_STREAM=0 JAGENT_API_BASE="$SHELLS_BASE" "$BIN" "list nothing" 2>/dev/null)
expect_contains "$(request_with "$MOCK_LOG_DIR/shells.log" 'no async shells are running')" 'no async shells are running' "an empty async table is reported as such"
kill "$M16" 2>/dev/null || true

echo "24/26 streaming ask_user on a terminal returns the answers under the call's own id"
# Regression: stream_exchange rebuilt each Tool_Call from its argument
# fragments without copying the streamed call's id. The assistant turn went
# back with "id": "" and the tool result without a tool_call_id, so the model
# could not match the user's answers to its question and asked again.
PORT_ASKSTREAM=8919
ASKSTREAM_BASE="http://127.0.0.1:$PORT_ASKSTREAM/v1"
JAGENT_MOCK_ASK=1 JAGENT_MOCK_LOG_REQUEST=1 JAGENT_MOCK_QUESTIONS='{"pages": [{"title": "Setup", "questions": [{"prompt": "Favorite color?", "kind": "text"}]}]}' "$PYTHON" mock_server.py "$PORT_ASKSTREAM" >"$MOCK_LOG_DIR/askstream.log" 2>&1 &
M17=$!
wait_for_port "$PORT_ASKSTREAM"
: >"$MOCK_LOG_DIR/askstream.log"

stream_ask_out="$(
    JAGENT_API_BASE="$ASKSTREAM_BASE" JAGENT_STREAM=1 JAGENT_MODEL=mock \
        "$PYTHON" - "$BIN" <<'PTY_DRIVER'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], [sys.argv[1], "ask me something"])

screen = b""

def drain(seconds):
    global screen
    end = time.time() + seconds
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.1)
        if not readable:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return
        if not chunk:
            return
        screen += chunk

drain(2.0)
os.write(fd, b"blue")
drain(0.5)
os.write(fd, b"\r")            # to the summary
drain(0.5)
os.write(fd, b"\r")            # submit
drain(2.0)

deadline = time.time() + 5
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    drain(0.2)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)

os.close(fd)
sys.stdout.buffer.write(screen)
PTY_DRIVER
)"

expect_contains "$stream_ask_out" 'the user answered:' "the streamed ask_user returned the answers"
expect_contains "$stream_ask_out" 'Favorite color? (text): blue' "the typed answer reached the model"
case "$stream_ask_out" in *'[ask #1]'*) fail "the model asked again instead of using the streamed answers";; esac
stream_req="$(request_with "$MOCK_LOG_DIR/askstream.log" 'Favorite color? (text): blue')"
expect_contains "$stream_req" '"id": "call_1"' "the replayed streamed ask_user call kept its id"
expect_not_contains "$stream_req" '"id": ""' "the replayed streamed call never had an empty id"
expect_contains "$stream_req" '"tool_call_id": "call_1"' "the answers tool result pointed back at the call"
kill "$M17" 2>/dev/null || true

echo "25/26 parallel streamed tool calls reassemble by index"
PORT_PAR=8920
PAR_BASE="http://127.0.0.1:$PORT_PAR/v1"
JAGENT_MOCK_SEQUENCE='[{"commands": ["echo par-one", "echo par-two"]}]' JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_PAR" >"$MOCK_LOG_DIR/par.log" 2>&1 &
M18=$!
wait_for_port "$PORT_PAR"
: >"$MOCK_LOG_DIR/par.log"
out=$(JAGENT_MAX_TURNS=3 JAGENT_STREAM=1 JAGENT_API_BASE="$PAR_BASE" "$BIN" "run both in parallel" 2>/dev/null)
expect_contains "$out" '[bash #0] mock command: echo par-one' "the first parallel call ran"
expect_contains "$out" '[bash #0] mock command: echo par-two' "the second parallel call ran"
expect_contains "$out" 'par-one' "the first parallel command produced output"
expect_contains "$out" 'par-two' "the second parallel command produced output"
expect_contains "$out" 'sequence done' "both parallel calls completed"
kill "$M18" 2>/dev/null || true

echo "26/26 the interactive prompt on a real terminal: keys, newlines, submit"
# The no-argument run on a terminal reads the task from the interactive prompt
# (src/prompt_line.jai) instead of printing the usage menu. This check gives
# jagent a pty and walks the prompt with real keys:
#   - the cursor-park sequence is a well-formed CSI row;colH on the text row
#     (below the header, not on it, and no C-style %d garbage),
#   - typed text is inserted at the cursor; a multi-byte UTF-8 character is
#     deleted whole by one backspace,
#   - ctrl+left jumps over a word, the arrows walk the cursor, backspace
#     deletes,
#   - shift+enter (the kitty protocol's CSI 13;2u), alt+enter (ESC CR), and a
#     bracketed paste with CRLF all insert newlines without submitting,
#   - plain enter submits right away, and the task reaches the endpoint as the
#     user prompt with its newlines intact.
# The cancel path is checked in the same section: esc leaves without sending
# anything and restores the terminal modes it enabled.
PORT_PROMPT=8921
PROMPT_BASE="http://127.0.0.1:$PORT_PROMPT/v1"
JAGENT_MOCK_LOG_REQUEST=1 "$PYTHON" mock_server.py "$PORT_PROMPT" >"$MOCK_LOG_DIR/prompt.log" 2>&1 &
M19=$!
wait_for_port "$PORT_PROMPT"
: >"$MOCK_LOG_DIR/prompt.log"

prompt_out="$(
    JAGENT_API_BASE="$PROMPT_BASE" JAGENT_STREAM=0 JAGENT_MODEL=mock \
        "$PYTHON" - "$BIN" <<'PTY_DRIVER'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], [sys.argv[1]])

screen = b""

def drain(seconds):
    global screen
    end = time.time() + seconds
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.05)
        if not readable:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return
        if not chunk:
            return
        screen += chunk

def drain_idle(quiet=0.35, cap=3.0):
    # Read until the terminal has been quiet for `quiet` seconds (the prompt
    # redraws a full frame per key; a fixed wait is a race - a slow frame
    # leaves the next key queued and the walk lands off by one character).
    global screen
    end = time.time() + cap
    last = time.time()
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.05)
        if readable:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            screen += chunk
            last = time.time()
        elif time.time() - last > quiet:
            return

def send(key):
    os.write(fd, key)
    drain_idle()

LEFT = b"\x1b[D"; RIGHT = b"\x1b[C"; END = b"\x1b[F"
CTRL_LEFT = b"\x1b[1;5D"
SHIFT_ENTER = b"\x1b[13;2u"
ALT_ENTER = b"\x1b\r"
ENTER = b"\r"; BACKSPACE = b"\x7f"

drain(1.5)
send(b"hello world foo")
send(b"\xc3\xa9")              # 2-byte UTF-8 character: deleted whole below
send(BACKSPACE)                # one backspace removes both bytes
send(CTRL_LEFT)                # jump over "foo"          -> cursor 12
send(LEFT); send(LEFT)         # back two characters      -> cursor 10
send(RIGHT)                    # forward one              -> cursor 11
send(BACKSPACE)                # delete "d"               -> "hello worl foo"
send(b"d")                     # put it back              -> "hello world foo", cursor 11
send(END)                      # to the end of the line   -> cursor 15
send(SHIFT_ENTER)              # newline: the kitty protocol's shift+enter
send(b"second line")
send(ALT_ENTER)                # newline on a terminal without kitty CSI u
send(b"third")
send(b"\x1b[200~\nfourth line\r\nfifth\x1b[201~")  # bracketed paste: CRLF + LF
send(ENTER)                    # plain enter submits
drain(1.0)

# The walk must finish; a prompt that waits for a key that never comes is
# killed so the check fails on its output rather than hanging the suite.
deadline = time.time() + 5
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    drain(0.2)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)

os.close(fd)
sys.stdout.buffer.write(screen)
PTY_DRIVER
)"

# The submitted task must have reached the endpoint as the user prompt, with
# every newline intact and nothing else attached: "hello world foo" + newline +
# "second line" + newline + "third" + newline + "fourth line" + newline +
# "fifth". The needle is built by concatenation, not printf: dash's printf
# turns \n into a real newline, but the mock logs the body with json.dumps,
# where the newlines are escaped as \n - the needle must carry the escaping.
# The trailing " pins the end of the prompt: a prompt with anything appended
# (a key that arrived late, a walk off by one) does not match.
prompt_needle='hello world foo'"\n"'second line'"\n"'third'"\n"'fourth line'"\n"'fifth"'
expect_contains "$(request_with "$MOCK_LOG_DIR/prompt.log" '"role": "user"')" "$prompt_needle" "the prompt's task reached the model with its newlines"
# The frame drew itself: the header, the typed text, the footer legend, and a
# well-formed cursor park on the buffer's first row (2;1H on an 80x24 pty).
expect_contains "$prompt_out" 'type or paste the task' "the prompt drew its header"
expect_contains "$prompt_out" 'hello world' "the prompt drew the typed text"
expect_contains "$prompt_out" 'enter/ctrl-d: submit' "the prompt drew its key legend"
expect_contains "$prompt_out" '2;1H' "the prompt parked the cursor below the header"
expect_not_contains "$prompt_out" 'dH' "the cursor park never used C-style %d formatting"

# The cancel path: esc leaves the prompt without sending anything.
: >"$MOCK_LOG_DIR/prompt.log"
cancel_out="$(
    JAGENT_API_BASE="$PROMPT_BASE" JAGENT_STREAM=0 JAGENT_MODEL=mock \
        "$PYTHON" - "$BIN" <<'PTY_DRIVER'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], [sys.argv[1]])

screen = b""

def drain(seconds):
    global screen
    end = time.time() + seconds
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.05)
        if not readable:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return
        if not chunk:
            return
        screen += chunk

def drain_idle(quiet=0.35, cap=3.0):
    global screen
    end = time.time() + cap
    last = time.time()
    while time.time() < end:
        readable, _, _ = select.select([fd], [], [], 0.05)
        if readable:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            screen += chunk
            last = time.time()
        elif time.time() - last > quiet:
            return

drain(1.5)
os.write(fd, b"typed but cancelled")
drain_idle()
os.write(fd, b"\x1b")        # esc: cancel
drain_idle()

deadline = time.time() + 5
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    drain(0.2)
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)

os.close(fd)
sys.stdout.buffer.write(screen)
PTY_DRIVER
)"
expect_contains "$cancel_out" 'typed but cancelled' "the cancelled prompt still drew what was typed"
expect_contains "$cancel_out" '2004h' "the prompt enabled bracketed paste"
expect_contains "$cancel_out" '2004l' "the prompt restored bracketed paste on exit"
# Nothing was sent: the log holds no request at all.
if grep -a -q '"role": "user"' "$MOCK_LOG_DIR/prompt.log"; then
    fail "the cancelled prompt still sent a task to the endpoint"
fi
kill "$M19" 2>/dev/null || true

echo "all checks passed"
