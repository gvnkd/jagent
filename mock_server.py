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
    answering, which is what jagent's loop detection breaks out of.

    JAGENT_MOCK_LOG_REQUEST=1 logs every request body, which is how the tests
    check what the model was actually sent (reasoning_effort, max_tokens, ...).
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# The command the fake model asks for on the first turn; overridable so the timeout
# path can be exercised (JAGENT_MOCK_COMMAND="sleep 3").
import os

COMMAND = os.environ.get("JAGENT_MOCK_COMMAND", "echo hello from the jagent mock && pwd")

# JAGENT_MOCK_MODE="loop" plays the part of a stuck agent: it asks for COMMAND on
# every turn, never answers in prose, so a client that watches for repeated tool
# calls has something to detect.
MODE = os.environ.get("JAGENT_MOCK_MODE", "")


def call_id(message, turns):
    """The id the tool call carries, so the stream and json paths agree.

    Each turn gets its own id, because a real endpoint does; a client that keys
    tool results by id needs to see that the ids differ.
    """
    return (message.get("tool_calls") or [{"id": "call_%d" % turns}])[0]["id"]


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
        # every turn, which is what a client with loop detection has to break.
        saw_tool_result = MODE != "loop" and any(m.get("role") == "tool" for m in messages)

        if saw_tool_result:
            message = {
                "role": "assistant",
                "content": "Tool result was: " + next(m.get("content", "") for m in messages if m.get("role") == "tool"),
            }
        else:
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_%d" % turns,
                        "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps({"command": COMMAND})},
                    }
                ],
            }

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
            arguments = message["tool_calls"][0]["function"]["arguments"]
            cut = len(arguments) // 2
            deltas = [
                (
                    {
                        "role": "assistant",
                        "tool_calls": [
                            {
                                "index": 0,
                                "id": call_id(message, turns),
                                "type": "function",
                                "function": {"name": "bash", "arguments": ""},
                            }
                        ],
                    },
                    None,
                ),
                ({"tool_calls": [{"index": 0, "function": {"arguments": arguments[:cut]}}]}, None),
                ({"tool_calls": [{"index": 0, "function": {"arguments": arguments[cut:]}}]}, "tool_calls"),
            ]
        else:
            content = message["content"]
            cut = max(1, len(content) // 3)  # a few content deltas, not just one
            parts = [content[i : i + cut] for i in range(0, len(content), cut)]
            deltas = [({"content": part}, None) for part in parts]
            deltas[-1] = (deltas[-1][0], "stop")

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
