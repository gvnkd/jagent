#!/usr/bin/env python3
"""A minimal OpenAI-compatible chat-completions endpoint for trying jagent without an API key.

It plays the part of a model that uses the one tool jagent offers. On the first turn it asks to run
a bash command; once it sees the command's result it answers in prose. It answers plain requests
and "stream": true ones (the tool call's arguments JSON is split across SSE chunks, so a streaming
client has to reassemble fragments). Enough to exercise jagent's request building, JSON and SSE
parsing and tool loop end to end.

    python3 mock_server.py [port]        # default 8399

    JAGENT_API_BASE=http://127.0.0.1:8399/v1 ./jagent "do the thing"
    JAGENT_STREAM=0 JAGENT_API_BASE=http://127.0.0.1:8399/v1 ./jagent "do the thing"  # no streaming

    JAGENT_MOCK_MODE="loop" makes it repeat one command on every turn instead of
    answering, which is what jagent's repeat gate refuses (without ending the run).

    JAGENT_MOCK_SEQUENCE='["cmd1", ["bg1", "bg2"], "cmd3"]' asks for each entry
    in order (a string runs synchronously; a list of strings issues those calls
    asynchronously in one turn), then answers in prose once the sequence ends.

    JAGENT_MOCK_CWD makes every command it asks for name that directory, so the
    optional "cwd" argument of the bash tool can be exercised (the tests run one
    command from a temporary directory and check the result is that directory).

    JAGENT_MOCK_SYNC="1" makes the asked call carry "sync": true, so jagent runs
    the command to the end inside the call instead of starting it detached. The
    tests use it to exercise the synchronous path; every call without it is
    asynchronous by default. JAGENT_MOCK_SYNC_STRING="1" spells the flag as the
    string "true" instead - what a model sends when the schema declared the
    property a string - which the harness must read as set all the same.

    Every bash call carries a "title" (JAGENT_MOCK_TITLE, default "mock command");
    JAGENT_MOCK_NO_TITLE="1" omits it, to exercise the harness's missing-title
    tool error. A JAGENT_MOCK_SEQUENCE entry of {"tool": "list_shells"} calls
    list_shells instead of bash.

    JAGENT_MOCK_LOG_REQUEST=1 logs every request body, which is how the tests
    check what the model was actually sent (reasoning_effort, max_tokens, the
    tool schema, the cwd argument, ...).

    JAGENT_MOCK_ASK="1" makes the first turn ask the ask_user tool instead of
    bash, with JAGENT_MOCK_QUESTIONS as its questions document (a default
    questionnaire when that is not set). The tool result it gets back is
    whatever jagent's ask_user produced - on a terminal, the user's answers;
    piped, the "not a terminal" report - and the next turn answers in prose
    quoting it. JAGENT_MOCK_LOG_REQUEST=1 shows the questions document the
    mock asked with, and the tool result it was given.

    JAGENT_MOCK_REASONING="some text" attaches that text as the assistant
    message's `reasoning` field on prose replies (and as a leading `reasoning`
    SSE delta when streaming), the way vLLM/OpenRouter report reasoning.
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# The command the fake model asks for on the first turn; overridable so the timeout
# path can be exercised (JAGENT_MOCK_COMMAND="sleep 3").
COMMAND = os.environ.get("JAGENT_MOCK_COMMAND", "echo hello from the jagent mock && pwd")

# JAGENT_MOCK_MODE="loop" plays the part of a stuck agent: it asks for COMMAND on
# every turn, never answers in prose, so a client that watches for repeated tool
# calls has something to detect.
MODE = os.environ.get("JAGENT_MOCK_MODE", "")

# JAGENT_MOCK_SEQUENCE is a JSON list of steps: a string asks for that command
# synchronously, a list of strings asks for those commands asynchronously in
# one turn. After the last step the mock answers in prose.
SEQUENCE = json.loads(os.environ.get("JAGENT_MOCK_SEQUENCE", "")) if os.environ.get("JAGENT_MOCK_SEQUENCE") else []

# JAGENT_MOCK_CWD makes every command the mock asks for carry a "cwd" argument,
# the optional second parameter of jagent's bash tool: the directory that one
# command should run in. The command itself stays JAGENT_MOCK_COMMAND - by
# default `echo hello from the jagent mock && pwd`, whose output already names
# the directory it ran in. test.sh drives both halves of the round trip from
# here: JAGENT_MOCK_COMMAND="pwd" to ask for the directory itself, and
# JAGENT_MOCK_CWD to make a call carry an argument of its own.
CWD = os.environ.get("JAGENT_MOCK_CWD", "")

# JAGENT_MOCK_SYNC="1" makes the asked call carry "sync": true, the bash tool's
# opt-in "run to the end inside the call" flag. Without it a call is
# asynchronous: jagent starts the command detached and the mock's next turn is
# where the "[done]" notification must arrive (it is injected at the start of
# every turn, so it is in the history the second request carries).
SYNC = os.environ.get("JAGENT_MOCK_SYNC", "")
# JAGENT_MOCK_SYNC_STRING="1" makes the asked call carry "sync": "true" - the
# flag spelled as a string, the way a model answers a schema that declared the
# property a string. The harness must read that spelling as set; the tests
# exercise the lenient parse.
SYNC_STRING = os.environ.get("JAGENT_MOCK_SYNC_STRING", "")
# JAGENT_MOCK_TITLE is the title every bash call carries (the bash tool's
# required argument); JAGENT_MOCK_NO_TITLE="1" omits it so the tests can
# check that a call without a title is refused as a tool error.
TITLE = os.environ.get("JAGENT_MOCK_TITLE", "mock command")
NO_TITLE = os.environ.get("JAGENT_MOCK_NO_TITLE", "")
# JAGENT_MOCK_ASK="1" makes the first turn ask the ask_user tool instead of
# bash: the questionnaire round trip - schema, questions document, tool result
# - exercised end to end. The questions themselves come from
# JAGENT_MOCK_QUESTIONS (a JSON document; a default questionnaire when unset).
ASK = os.environ.get("JAGENT_MOCK_ASK", "")
# JAGENT_MOCK_REASONING attaches a `reasoning` field to prose replies, in the
# spelling vLLM/OpenRouter use (jagent must display it and never replay it).
REASONING = os.environ.get("JAGENT_MOCK_REASONING", "")
DEFAULT_QUESTIONS = {
    "pages": [
        {
            "title": "Setup",
            "questions": [
                {"prompt": "Which shell?", "kind": "single", "options": ["sh", "bash", "fish"], "default": 1},
                {"prompt": "Which tools do you use?", "kind": "multi", "options": ["git", "make", "nix"]},
            ],
        },
        {
            "title": "Details",
            "questions": [
                {"prompt": "Anything else?", "kind": "text"},
            ],
        },
    ]
}
try:
    QUESTIONS = json.loads(os.environ.get("JAGENT_MOCK_QUESTIONS", "")) if os.environ.get("JAGENT_MOCK_QUESTIONS") else DEFAULT_QUESTIONS
except ValueError:
    print("mock: JAGENT_MOCK_QUESTIONS is not valid JSON; using the default", file=sys.stderr, flush=True)
    QUESTIONS = DEFAULT_QUESTIONS

# One line at startup naming what this mock will ask for, so a log of a run says
# which environment the mock was started with.
if ASK:
    print("mock: asking ask_user with %d pages" % len(QUESTIONS.get("pages", [])), file=sys.stderr, flush=True)
else:
    print("mock: asking for %r in %r" % (COMMAND, CWD or "the default directory"), file=sys.stderr, flush=True)


def arguments_for(command):
    """The arguments of one tool call: the command, the directory and the sync
    flag, each only when one is set."""
    arguments = {"command": command}
    if not NO_TITLE:
        arguments["title"] = TITLE
    if CWD:
        arguments["cwd"] = CWD
    if SYNC:
        arguments["sync"] = True
    if SYNC_STRING:
        arguments["sync"] = "true"
    return arguments


def step_arguments(command, force_sync):
    """Arguments for a JAGENT_MOCK_SEQUENCE command: sync when it is a bare string."""
    arguments = {"command": command}
    if not NO_TITLE:
        arguments["title"] = TITLE
    if force_sync:
        arguments["sync"] = True
    return arguments


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if not self.path.endswith("/chat/completions"):
            self.send_error(404, "only /chat/completions is implemented")
            return

        length = int(self.headers.get("Content-Length", 0))
        request = json.loads(self.rfile.read(length) or b"{}")
        self.last_request = request
        if os.environ.get("JAGENT_MOCK_LOG_REQUEST") == "1":
            print(json.dumps(request), file=sys.stderr, flush=True)
        messages = request.get("messages", [])

        # The turn this request is: the history grows by one message per turn,
        # so its length is a good enough counter, and it is what makes every
        # tool call carry its own id. The count is roles, not messages - jagent
        # opens with a system prompt, which is not a turn.
        turns = sum(1 for m in messages if m.get("role") in ("tool", "user"))

        # A tool result in the history means the command already ran: answer in
        # prose. The "loop" mode never answers, it asks for the same command on
        # every turn, which is what a client with loop detection has to refuse.
        tool_results = sum(1 for m in messages if m.get("role") == "tool")
        saw_tool_result = MODE != "loop" and tool_results > 0

        if SEQUENCE and tool_results < len(SEQUENCE):
            step = SEQUENCE[tool_results]
            if isinstance(step, dict) and "commands" in step:
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_%d_%d" % (turns, i),
                            "type": "function",
                            "function": {
                                "name": "bash",
                                "arguments": json.dumps(step_arguments(cmd, True)),
                            },
                        }
                        for i, cmd in enumerate(step["commands"])
                    ],
                }
            elif isinstance(step, dict):
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_%d_0" % turns,
                            "type": "function",
                            "function": {"name": step["tool"], "arguments": "{}"},
                        }
                    ],
                }
            else:
                commands = [step] if isinstance(step, str) else step
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_%d_%d" % (turns, i),
                            "type": "function",
                            "function": {
                                "name": "bash",
                                "arguments": json.dumps(step_arguments(cmd, isinstance(step, str))),
                            },
                        }
                        for i, cmd in enumerate(commands)
                    ],
                }
        elif SEQUENCE:
            message = {"role": "assistant", "content": "sequence done"}
        elif saw_tool_result:
            message = {
                "role": "assistant",
                "content": "Tool result was: " + next(m.get("content", "") for m in messages if m.get("role") == "tool"),
            }
        elif ASK:
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_%d" % turns,
                        "type": "function",
                        "function": {
                            "name": "ask_user",
                            # The questions document is a JSON string inside the
                            # call's arguments, exactly like a real model sends it.
                            "arguments": json.dumps({"questions": json.dumps(QUESTIONS)}),
                        },
                    }
                ],
            }
        else:
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_%d" % turns,
                        "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps(arguments_for(COMMAND))},
                    }
                ],
            }

        if REASONING and not message.get("tool_calls"):
            message["reasoning"] = REASONING

        if request.get("stream"):
            self.send_stream(message, turns)
        else:
            self.send_json(message)

    def send_json(self, message):
        body = json.dumps(
            {"choices": [{"message": message, "finish_reason": "stop"}]}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_stream(self, message, turns):
        # The same answer as send_json, cut into SSE deltas: the tool call's
        # arguments arrive in two fragments a real client must reassemble.
        if message.get("tool_calls"):
            calls = message["tool_calls"]
            # Every call opens in the first delta with its id and name (tagged
            # by index), then the argument fragments arrive interleaved across
            # calls - so a client that ignores the index cannot reassemble
            # parallel calls correctly.
            deltas = [
                (
                    {
                        "role": "assistant",
                        "tool_calls": [
                            {
                                "index": i,
                                "id": call["id"],
                                "type": "function",
                                "function": {"name": call["function"]["name"], "arguments": ""},
                            }
                            for i, call in enumerate(calls)
                        ],
                    },
                    None,
                )
            ]
            fragments = []
            for i, call in enumerate(calls):
                arguments = call["function"]["arguments"]
                cut = len(arguments) // 2
                fragments.append((i, call["function"]["name"], [arguments[:cut], arguments[cut:]]))
            for part in (0, 1):
                deltas.append(
                    (
                        {
                            "tool_calls": [
                                {"index": i, "function": {"name": name, "arguments": pieces[part]}}
                                for i, name, pieces in fragments
                                if pieces[part]
                            ]
                        },
                        None,
                    )
                )
            deltas[-1] = (deltas[-1][0], "tool_calls")
        else:
            content = message["content"]
            cut = max(1, len(content) // 3)  # a few content deltas, not just one
            parts = [content[i : i + cut] for i in range(0, len(content), cut)]
            deltas = [({"content": part}, None) for part in parts]
            deltas[-1] = (deltas[-1][0], "stop")
            if message.get("reasoning"):
                deltas.insert(0, ({"reasoning": message["reasoning"]}, None))

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        for delta, finish_reason in deltas:
            payload = {"choices": [{"delta": delta, "finish_reason": finish_reason}]}
            self.wfile.write(("data: %s\n\n" % json.dumps(payload)).encode())
        self.wfile.write(b"data: [DONE]\n\n")

    def log_message(self, *args):  # keep the test output clean
        pass



if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8399
    print(f"mock OpenAI endpoint on http://127.0.0.1:{port}/v1", file=sys.stderr)
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
