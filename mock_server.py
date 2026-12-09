#!/usr/bin/env python3
"""A minimal OpenAI-compatible chat-completions endpoint for trying jagent without an API key.

It plays the part of a model that uses the one tool jagent offers. On the first turn it asks to run
a bash command; once it sees the command's result it answers in prose. Enough to exercise jagent's
request building, JSON parsing and tool loop end to end.

    python3 mock_server.py [port]        # default 8399

    JAGENT_API_BASE=http://127.0.0.1:8399/v1 ./jagent "do the thing"
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# The command the fake model asks for on the first turn.
COMMAND = "echo hello from the jagent mock && pwd"


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if not self.path.endswith("/chat/completions"):
            self.send_error(404, "only /chat/completions is implemented")
            return

        length = int(self.headers.get("Content-Length", 0))
        request = json.loads(self.rfile.read(length) or b"{}")
        messages = request.get("messages", [])

        # A tool result in the history means the command already ran: answer in prose.
        saw_tool_result = any(m.get("role") == "tool" for m in messages)

        if saw_tool_result:
            message = {
                "role": "assistant",
                "content": "The bash tool ran and reported back; there is nothing else to do.",
            }
        else:
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_1",
                        "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps({"command": COMMAND})},
                    }
                ],
            }

        body = json.dumps(
            {"choices": [{"message": message, "finish_reason": "stop"}]}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):  # keep the test output clean
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8399
    print(f"mock OpenAI endpoint on http://127.0.0.1:{port}/v1", file=sys.stderr)
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
