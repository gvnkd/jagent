/*
    jagent - a minimal agent harness in Jai.

    One model, three tools: bash, list_shells and ask_user. The model gets a
    task, may call any tool any number of times, and answers when it is done. It
    speaks the OpenAI chat-completions protocol, so any compatible endpoint
    works (OpenAI, OpenRouter, Ollama, vLLM, LM Studio, ...).

    Every command runs in a working directory - the directory jagent was started
    in, or JAGENT_CWD - and the tool description tells the model which, so
    relative paths in a command mean what they mean in a shell opened here. A
    single call may name another directory for itself (the optional "cwd"
    argument), which is how a model looks around the machine without cd-ing.

    Usage:
        jagent "your task here"
        jagent                  (on a terminal: reads the task from a prompt)

    The task is the whole command line: every argument after the program name
    is joined with a space and sent as the one user prompt, so both
        jagent "fix the failing tests"
    and
        jagent fix the failing tests
    ask the same thing.

    Started without arguments on a terminal, jagent opens an interactive
    prompt (src/prompt_line.jai) instead of the usage menu: a multi-line,
    paste-friendly editor for long prompts - arrow keys move, ctrl+arrows jump
    over words, enter (or ctrl+d) submits, and shift+enter (or alt+enter,
    ctrl+j) inserts a newline. See the file's header for what shift+enter can
    and cannot mean on a given terminal.

    Environment:
        JAGENT_API_BASE   API base URL   (default https://api.openai.com/v1)
        JAGENT_API_KEY    API key        (optional, sent as a Bearer token)
        JAGENT_MODEL      model name     (default gpt-4o-mini)
        JAGENT_STREAM     "0" disables streaming (enabled by default)
        JAGENT_DEBUG      "1" logs the raw event stream to stderr
        JAGENT_MAX_TURNS  max model round trips (default 100)
        JAGENT_TIMEOUT_MS per-command timeout in ms (default 30000)
        JAGENT_MAX_REPEATS  how many times in a row the same command may run
                         before further repeats are refused (default 3)
        JAGENT_THINKING   reasoning effort: none (default), minimal, low,
                         medium, high, xhigh, default; "off" aliases "none",
                         "omit" sends no "reasoning_effort" at all
        JAGENT_MAX_TOKENS output token budget sent as "max_tokens"
                         (default 65536; "0" omits the limit)
        JAGENT_CWD        directory the bash tool runs its commands in
                         (default: the directory jagent was started in)
        JAGENT_PENDING_LINES  async notifications kept per turn (default 4)

    Replies stream in while the model "thinks": the assistant's text is
    printed as it arrives, server-sent event by server-sent event, and tool
    calls are reassembled from their fragments.

    Repetition is watched for: an agent that asks for the same command over
    and over gets told so, and once three identical commands in a row have
    run, further repeats are refused (with a note to try something else).

    This is a teaching harness, not a production one: no retry
    logic, no sandboxing beyond the timeout, and the conversation lives in one
    process that frees almost nothing (the OS collects at exit).

    The modules live in src/ and are pulled in with #load at the bottom of this
    file, in dependency order. jaic's #load is a textual include resolved
    relative to the file that loads it, so each file under src/ is written against its
    own neighbours and none of them carries its own #import list - they share
    the imports declared there. (A src/ directory cannot be #import-ed: #import
    only searches the module path and the stdlib.)

    Module map:
        src/config.jai         defaults, runtime knobs, the env int reader
        src/settings.jai       reading JAGENT_* into those knobs
        src/types.jai          Tool_Call, Message
        src/prompt.jai         SYSTEM_PROMPT
        src/cli.jai            usage text, command line -> task, the tty check
        src/prompt_line.jai    interactive prompt: reading the task when jagent
                              starts without arguments (raw mode, key walk)
        src/tty.jai            stdout_is_tty
        src/ansi.jai           the ANSI style constants
        src/highlight.jai      highlight_bash (the entry point)
        src/highlight_ast.jai  bash lexer, parser, tree colorer
        src/highlight_flat.jai the flat-scan fallback colorer
        src/tool.jai           run_tool: the dispatch; run_bash: the bash tool (sync and async)
        src/ask.jai            run_ask: the ask_user tool - the terminal questionnaire
        src/pending.jai        watching async commands; the "it is done" notices; list_shells
        src/loop.jai           repeat detection
        src/request.jai        messages + tools -> request JSON
        src/chat.jai           the two exchanges, parse_assistant
        src/sse.jai            the event stream, delta accumulation
        src/agent.jai          the turn loop
*/

// --- the modules ------------------------------------------------------------
//
// Order matters only where a value is read while a declaration is evaluated;
// procedures resolve at the call, so the loop and its helpers can be loaded in
// any order. Dependencies run outward from the data types to the loop.
#load "src/config.jai";
#load "src/types.jai";
#load "src/prompt.jai";
#load "src/settings.jai";
#load "src/cli.jai";
#load "src/prompt_line.jai";
#load "src/tty.jai";
#load "src/ansi.jai";
#load "src/highlight_flat.jai";
#load "src/highlight_ast.jai";
#load "src/highlight.jai";
#load "src/tool.jai";
#load "src/ask.jai";
#load "src/pending.jai";
#load "src/loop.jai";
#load "src/request.jai";
#load "src/sse.jai";
#load "src/chat.jai";
#load "src/agent.jai";

// --- main -------------------------------------------------------------------

main :: () {
    // No arguments on a terminal: read the task from the interactive prompt
    // instead of printing the usage menu.
    if prompt_available() {
        result := prompt_run();
        if !result.submitted || result.task.count == 0 return;

        api := read_endpoint();
        read_knobs();
        color := stdout_is_tty();
        agent_turns(result.task, api.base, api.key, api.model, api.streaming, color);
        return;
    }

    if print_usage() return;

    api := read_endpoint();
    read_knobs();

    // Bash command lines are syntax-highlighted only on a terminal.
    color := stdout_is_tty();

    agent_turns(command_line_task(), api.base, api.key, api.model, api.streaming, color);
}

#import "Basic";
Posix :: #import "POSIX";
#import "File";
#import "Process";
#import "String";
#import "Extensions/Json";
#import "Extensions/Http";
Io :: #import "Extensions/Io";
#import "Extensions/Environment";
Utf8 :: #import "Extensions/Utf8";
