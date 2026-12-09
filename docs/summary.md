# Project report: jagent

**Generated**: 2026-12-09 (updated same day after applying suggested changes) · **Repo**: `/home/pion/work/dev/jagent` · **Branch state**: uncommitted working-tree changes on top of 7 commits, all dated 2026-12-09 (single-day project)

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
| `jagent.jai` | ~720 | the whole harness: tool, JSON, HTTP, SSE, agent loop |
| `test.sh` | ~110 | **new** — offline end-to-end test: 6 checks against `mock_server.py` |
| `flake.nix` | — | dev shell, `packages` (`mbedtls`, **new** `jagent`), `devShells`, **new** `checks` |
| `mbedtls-jai.nix` | — | builds mbedTLS 3.6.7 with the Jai TLS glue, pure and hash-pinned |
| `mbedtls-driver.py` | ~30 | drives Jacket's own native-library builder for the above |
| `mock_server.py` | ~115 | offline OpenAI-compatible test double; **now** honors `JAGENT_MOCK_COMMAND` and echoes the tool result back, so tests can assert on tool output and the timeout path |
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
(the first two are now only *defaults*). Core types: `Tool_Call { id, command }` and
`Message { role, content, tool_calls: [..] Tool_Call, tool_call_id }`.

Configuration is via environment variables: `JAGENT_API_BASE`
(default `https://api.openai.com/v1`), `JAGENT_API_KEY`, `JAGENT_MODEL`
(default `gpt-4o-mini`), `JAGENT_STREAM` (`"0"` disables), `JAGENT_DEBUG`
(`"1"` dumps raw SSE lines to stderr), and — **new** — `JAGENT_MAX_TURNS` and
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
* **Colour is terminal-aware** (`isatty` via `#foreign`, stubbed off on Windows).
* **Defensive error messages** are human-readable and actionable.
* **Runtime-tunable limits** (new): `JAGENT_MAX_TURNS` / `JAGENT_TIMEOUT_MS` remove
  the need to recompile for common experimentation (e.g. `JAGENT_MAX_TURNS=1` to
  watch a single tool round trip, a tiny timeout to exercise the timeout path).

## Status of the previous report's suggested next steps

1. **Correct `MAX_TURNS :: 10` → `100` in the wiki — done.**
   `.opencode/wiki/docs/jagent-project.md` now documents `MAX_TURNS :: 100`, and its
   environment table lists the two new variables. The wiki page's "Last updated"
   already read 2026-12-09.
2. **Automated test — done.** New `test.sh` runs 6 offline checks against
   `mock_server.py`: usage output; streaming tool loop; non-streaming tool loop
   (both assert the tool result came back, enabled by the mock now echoing it);
   `JAGENT_MAX_TURNS=1`; `JAGENT_TIMEOUT_MS=200` against a mock that asks for
   `sleep 3` (verifies the timeout message); invalid env values warn and fall back.
   `flake.nix` gained `packages.<system>.jagent` (jaic build in a derivation) and
   `checks.<system>.default` which builds the binary and runs `test.sh`.
   **Caveat**: the check sets `__noChroot` because it binds loopback mock servers,
   so it must be run with `nix build .#checks.x86_64-linux.default --no-sandbox`
   (or in a non-sandboxed CI). It passes here. `test.sh` also runs standalone in
   the dev shell (`./test.sh` or `./test.sh path/to/jagent`).
3. **`JAGENT_MAX_TURNS` / `JAGENT_TIMEOUT` env overrides — done**, as
   `JAGENT_MAX_TURNS` and `JAGENT_TIMEOUT_MS` (milliseconds, matching the internal
   name `BASH_TIMEOUT_MS`). Usage text and the file header document them.
4. **Sandboxing — not addressed.** Still intentional for a teaching harness; the
   only guards remain the timeout and (now) the tunable turn limit.

## Verification performed for this update

| Check | Result |
| --- | --- |
| `jaic jagent.jai -exe jagent` | **pass** — compiles clean, 4.3 MB |
| `./jagent` with no args | **pass** — usage lists both new env vars |
| Streaming + non-streaming vs `mock_server.py` | **pass** — tool runs, result echoed, prose answer |
| `JAGENT_MAX_TURNS=1` | **pass** — one tool call, then `stopped after 1 turns` |
| `JAGENT_TIMEOUT_MS=200` vs mock `sleep 3` | **pass** — `error: the command timed out after 200 ms` reaches the model |
| Invalid `JAGENT_MAX_TURNS=abc`, `JAGENT_TIMEOUT_MS=-5` | **pass** — warnings, defaults used |
| `./test.sh` (all 6 checks) | **pass** |
| `nix build .#checks.x86_64-linux.default --no-sandbox` | **pass** — builds jagent via jaic in the derivation and runs the suite |
| `nix flake show` | **pass** — `packages`, `devShells`, `checks` all evaluate |

Note: a Jai `print` format-string gotcha surfaced during this work — the `%s` verb
does **not** consume an argument in this toolchain (it prints a literal `s`); bare
`%` is the convention used throughout the codebase, and the new code follows it.

## Findings / issues (current)

1. ~~Wiki `MAX_TURNS` mismatch~~ — **fixed** this session.
2. ~~No automated tests~~ — **fixed**: `test.sh` + flake check (with the
   `--no-sandbox` caveat above).
3. ~~Compile-time-only limits~~ — **fixed**: two env overrides added and tested.
4. **The compiled binary sits in the repo root** (4.3 MB, gitignored). Unchanged;
   a local artifact, no action needed.
5. **`consume()` is O(n) per line** — quadratic worst case for very long SSE lines
   split across many chunks. Unchanged; irrelevant at typical chunk sizes.
6. **No sandboxing** — arbitrary model-authored commands run with the user's full
   privileges; only the (now tunable) timeout guards it. Documented as intentional.
7. **Working tree is dirty**: this session's changes (wiki fix, `jagent.jai`,
   `flake.nix`, `mock_server.py`, new `test.sh`, this report) are uncommitted.
   `test.sh` was `git add -N`-ed so the flake source filter sees it; a real commit
   is still needed before `nix build` from a clean clone works.

## Assessment

The three concrete gaps identified in the previous report are closed: the wiki no
longer contradicts the source, there is an automated end-to-end test runnable both
by hand and through Nix, and the two most useful limits are runtime-configurable.
The code stays small and readable; the new `env_positive_int` helper and the mock's
tool-result echo keep the test surface minimal. The remaining known weaknesses are
the intentional ones (no sandboxing, unfreed memory) and minor ones (`consume()`
quadratic worst case, the `--no-sandbox` requirement of the Nix check).

## Suggested next steps

1. **Commit the working tree** (the changes are tested and passing).
2. Run the Nix check in CI with `--no-sandbox`, or restructure the test to use a
   Unix domain socket / avoid loopback TCP so it can run sandboxed.
3. Consider extending `test.sh` with a truncation case (a mock command producing
   >16 KB of stdout) to cover `append_cut`.
4. If the harness is used for more than teaching, revisit the arbitrary-command
   execution model before pointing it at anything with real credentials.
