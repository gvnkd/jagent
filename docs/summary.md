# Project report: jagent

**Generated**: 2026-12-09 (third revision — after the test/Nix/env-override work was committed) · **Repo**: `/home/pion/work/dev/jagent` · **Branch state**: working tree clean apart from this report; HEAD is `7801c5d Add offline end-to-end test, Nix check, and runtime-configurable limits`, on top of 7 earlier commits, all dated 2026-12-09 (single-day project)

## What it is

`jagent` is a minimal agent harness written in **Jai** (Jacket toolchain), in a single
source file. The design is deliberately narrow: **one model, one tool**. The model
receives a task, may call the `bash` tool any number of times, and replies in prose
when it is done. It speaks the OpenAI `chat/completions` protocol, so any
compatible endpoint works (OpenAI, OpenRouter, Ollama, vLLM, LM Studio).

The author labels it a *teaching harness, not a production one* — no retry logic, no
sandboxing beyond a per-command timeout, and almost nothing is freed (the OS
collects at exit).

## Repository layout

| Path | Lines | Role |
| --- | --- | --- |
| `jagent.jai` | 713 | the whole harness: tool, JSON, HTTP, SSE, agent loop |
| `test.sh` | 106 | offline end-to-end test: 6 checks against `mock_server.py` |
| `flake.nix` | 154 | dev shell, `packages` (`mbedtls`, `jagent`), `devShells`, `checks` |
| `mbedtls-jai.nix` | — | builds mbedTLS 3.6.7 with the Jai TLS glue, pure and hash-pinned |
| `mbedtls-driver.py` | 26 | drives Jacket's own native-library builder for the above |
| `mock_server.py` | 119 | offline OpenAI-compatible test double; honors `JAGENT_MOCK_COMMAND` and echoes the tool result back, so tests can assert on tool output and the timeout path |
| `jagent` | 4.3 MB | compiled binary, **gitignored** (local build artifact) |
| `.opencode/` | 80 wiki pages + 1 skill | LLM-maintained wiki and the `llm-wiki` skill |
| `docs/summary.md` | — | this report |

## Architecture (`jagent.jai`)

The file is organised into five clearly commented sections:

1. **The one tool** — `run_bash` runs `/bin/sh -c` with a timeout and returns
   `exit code` + `stdout` + `stderr`, each section cut to a shared 16 000-byte budget
   via `append_cut` (adds a truncation marker when clipped).
2. **Conversation → JSON** — `json_of_message`, `tools_json`, `build_request`. Function
   arguments are correctly double-encoded as a JSON *string* inside the tool call.
3. **The model** — `chat_completion`, the non-streaming path.
4. **Streaming** — `Stream_State`, `handle_sse_line`, `stream_exchange`.
5. **`main`** — the turn loop.

Constants: `MAX_TURNS = 100`, `BASH_TIMEOUT_MS = 30_000`, `MAX_OUTPUT = 16_000`
(the first two are only *defaults*). Core types: `Tool_Call { id, command }` and
`Message { role, content, tool_calls: [..] Tool_Call, tool_call_id }`.

Configuration is via environment variables: `JAGENT_API_BASE`
(default `https://api.openai.com/v1`), `JAGENT_API_KEY`, `JAGENT_MODEL`
(default `gpt-4o-mini`), `JAGENT_STREAM` (`"0"` disables), `JAGENT_DEBUG`
(`"1"` dumps raw SSE lines to stderr), plus `JAGENT_MAX_TURNS` and
`JAGENT_TIMEOUT_MS`, parsed at startup by `env_positive_int` into the globals
`max_turns` / `bash_timeout_ms`; invalid or non-positive values warn and fall back
to the compile-time defaults.

## Notable engineering

* **Incremental SSE parsing.** Reads happen in 8 KB chunks; a chunk boundary can split
  a line, so the unfinished tail is carried into a `pending` buffer. Unparseable
  chunks are tolerated rather than aborting the stream.
* **Streaming requires an `Io` scheduler.** `chat_completion_stream` wraps the
  exchange in `Io.io_run` so deltas print while the model still generates.
* **Tool-call reassembly from fragments.** A call's `id` arrives in its first
  fragment; later fragments only append argument JSON, re-validated with the same
  checks as the non-streaming path.
* **Reasoning models.** `reasoning_content` deltas print dimmed (ANSI 90), display
  only, deliberately not stored in the conversation.
* **Per-turn transcript markers.** Tool invocations print as `[bash #<turn>] <command>`,
  which makes multi-turn runs readable and is what `test.sh` asserts on.
* **Colour is terminal-aware** (`isatty` via `#foreign`, stubbed off on Windows).
* **Defensive error messages** are human-readable and actionable.
* **Runtime-tunable limits**: `JAGENT_MAX_TURNS` / `JAGENT_TIMEOUT_MS` remove
  the need to recompile for common experimentation (e.g. `JAGENT_MAX_TURNS=1` to
  watch a single tool round trip, a tiny timeout to exercise the timeout path).

## What landed in the last commit (`7801c5d`)

The previously-uncommitted work is now committed:

* `jagent.jai` — `env_positive_int`, the two runtime overrides, `[bash #<turn>]`
  logging, updated usage text and file header.
* `test.sh` — the 6-check offline suite (new file).
* `mock_server.py` — `JAGENT_MOCK_COMMAND` override and tool-result echo.
* `flake.nix` — `packages.<system>.jagent` (a `jaic` build in a derivation) and
  `checks.<system>.default` (builds the binary and runs `test.sh`).
* `.opencode/wiki/docs/jagent-project.md` — `MAX_TURNS :: 100` and the two new
  environment variables documented.

### One follow-up fix made while writing this report

The harness prints `[bash #<turn>]` but `test.sh` still asserted on the older
`[bash] ` prefix, so the suite **failed** on a clean checkout
(`FAIL: streaming ran the tool`). The expectations were updated to
`[bash #0] ` and all 6 checks pass again, both by hand and through the Nix
check. Committed as part of this report's commit.

## Verification performed for this update

| Check | Result |
| --- | --- |
| `jaic jagent.jai -exe /tmp/jagent-verify` | **pass** — compiles clean, 4.3 MB |
| `./jagent` with no args | **pass** — usage lists both new env vars |
| `./test.sh` (all 6 checks) | **pass** after the `[bash #0]` fix |
| `nix build .#checks.x86_64-linux.default --no-sandbox` | **pass** — builds jagent via jaic in the derivation and runs the suite |
| `nix flake show` | **pass** — `packages`, `devShells`, `checks` all evaluate for `x86_64-linux` |

The Nix check still sets `__noChroot` because it binds loopback mock servers, so it
must be run with `--no-sandbox` (or in a non-sandboxed CI). `test.sh` also runs
standalone in the dev shell (`./test.sh` or `./test.sh path/to/jagent`).

Note: a Jai `print` format-string gotcha surfaced earlier in the project — the `%s`
verb does **not** consume an argument in this toolchain (it prints a literal `s`);
bare `%` is the convention used throughout the codebase.

## Findings / issues (current)

1. ~~Wiki `MAX_TURNS` mismatch~~ — **fixed**.
2. ~~No automated tests~~ — **fixed**: `test.sh` + flake check (with the
   `--no-sandbox` caveat above).
3. ~~Compile-time-only limits~~ — **fixed**: two env overrides added and tested.
4. ~~`test.sh` out of sync with the `[bash #<turn>]` output~~ — **fixed** this
   session; caught only because the suite was actually run rather than trusted.
5. **The compiled binary sits in the repo root** (4.3 MB, gitignored). Unchanged;
   a local artifact, no action needed.
6. **`consume()` is O(n) per line** — quadratic worst case for very long SSE lines
   split across many chunks. Unchanged; irrelevant at typical chunk sizes.
7. **No sandboxing** — arbitrary model-authored commands run with the user's full
   privileges; only the (tunable) timeout guards it. Documented as intentional.
8. ~~Dirty working tree~~ — **resolved**: everything is committed as `7801c5d`;
   only this report is left to commit. `nix build` from a clean clone now works.
9. **The tests assert on human-readable output** (`[bash #0] ...`, the warning
   texts). That coupling is what broke in issue 4 — worth keeping in mind if the
   transcript format changes again.

## Assessment

The three concrete gaps identified two revisions ago are closed and committed, and
the test suite that was supposed to prove it was itself verified to work (and fixed
where it had drifted). The code stays small and readable; `env_positive_int` and the
mock's tool-result echo keep the test surface minimal. The remaining known weaknesses
are the intentional ones (no sandboxing, unfreed memory), the minor ones (`consume()`
quadratic worst case, the `--no-sandbox` requirement of the Nix check), and the new
observation that the tests are coupled to printed output.

## Suggested next steps

1. **Run the Nix check in CI with `--no-sandbox`**, or restructure the test to use a
   Unix domain socket / avoid loopback TCP so it can run sandboxed.
2. **Decouple `test.sh` from the transcript wording** — e.g. have the harness expose
   machine-readable markers, or assert only on the mock's echoed tool result — so a
   cosmetic change to the `[bash #N]` line cannot silently break the suite.
3. Consider extending `test.sh` with a truncation case (a mock command producing
   >16 KB of stdout) to cover `append_cut`.
4. If the harness is used for more than teaching, revisit the arbitrary-command
   execution model before pointing it at anything with real credentials.
