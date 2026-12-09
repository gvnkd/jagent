/*
    jagent - a minimal agent harness in Jai.

    One model, one tool: bash. The model gets a task, may call the bash tool
    any number of times, and answers when it is done. It speaks the OpenAI
    chat-completions protocol, so any compatible endpoint works (OpenAI,
    OpenRouter, Ollama, vLLM, LM Studio, ...).

    Usage:
        jagent "your task here"

    Environment:
        JAGENT_API_BASE   API base URL   (default https://api.openai.com/v1)
        JAGENT_API_KEY    API key        (optional, sent as a Bearer token)
        JAGENT_MODEL      model name     (default gpt-4o-mini)
        JAGENT_STREAM     "0" disables streaming (enabled by default)
        JAGENT_DEBUG      "1" logs the raw event stream to stderr
        JAGENT_MAX_TURNS  max model round trips (default 100)
        JAGENT_TIMEOUT_MS per-command timeout in ms (default 30000)

    Replies stream in while the model "thinks": the assistant's text is
    printed as it arrives, server-sent event by server-sent event, and tool
    calls are reassembled from their fragments.

    This is a teaching harness, not a production one: no retry
    logic, no sandboxing beyond the timeout, and the conversation lives in one
    process that frees almost nothing (the OS collects at exit).
*/

MAX_TURNS :: 100;           // default model round trips one task may take (JAGENT_MAX_TURNS overrides)
BASH_TIMEOUT_MS :: 30_000;  // default per-command timeout, ms (JAGENT_TIMEOUT_MS overrides)
MAX_OUTPUT :: 16_000;       // bytes of command output handed back to the model

// Runtime-configurable knobs. main parses JAGENT_MAX_TURNS / JAGENT_TIMEOUT_MS
// into these at startup; the constants above are the defaults.
max_turns: int = MAX_TURNS;
bash_timeout_ms: int = BASH_TIMEOUT_MS;

// Reads a positive decimal integer from an environment variable; invalid or
// absent values fall back to the default (with a warning for invalid ones).
env_positive_int :: (name: string, default: int) -> int {
    text := environment_variable(name);
    if text.count == 0 return default;
    value, ok, _ := string_to_int(text, 10, int);
    if !ok || value <= 0 {
        print("warning: %=\"%\" is not a positive integer; using default %\n", name, text, default);
        return default;
    }
    return value;
}

Tool_Call :: struct {
    id: string;      // the call's id, echoed back in the tool result
    command: string; // the bash command to run
}

// One turn of the conversation. An assistant turn may carry tool calls; a
// tool turn points back at one call by id.
Message :: struct {
    role: string;
    content: string;
    tool_calls: [..] Tool_Call; // assistant turns only
    tool_call_id: string;       // tool turns only
}

SYSTEM_PROMPT :: #string DONE
You are working in a terminal.
You have one tool: bash. Use it to inspect the machine and carry out the task step by step.
You should use the bash tool read, create and edit files using default linux command line tools.
When the task is done, answer with a short summary and no tool calls.

.opencode/wiki/index.md :: useful information lives here
if you have find some important information use .opencode/skills/llm-wiki/SKILL.md to update wiki-pages
DONE

// --- the one tool ----------------------------------------------------------

// Appends `text` under `label`, cut to what is left of `budget`.
append_cut :: (builder: *String_Builder, budget: *s64, label: string, text: string) {
    if text.count == 0 return;

    append(builder, label);
    append(builder, ":\n");

    shown := text;
    if shown.count > budget.* shown = .{ budget.*, shown.data };
    append(builder, shown);
    budget.* -= shown.count;

    if text.count > shown.count append(builder, "\n... (output truncated)\n");
    else append(builder, "\n");
}

run_bash :: (command: string) -> string {
    result, out, err, timed_out := run_command(
        "/bin/sh", "-c", command,
        capture_and_return_output = true,
        timeout_ms = bash_timeout_ms
    );
    defer free(out);
    defer free(err);

    builder: String_Builder;
    budget: s64 = MAX_OUTPUT;

    if timed_out {
        append(*builder, tprint("error: the command timed out after % ms\n", bash_timeout_ms));
    } else if result.type == .EXITED {
        append(*builder, tprint("exit code: %\n", result.exit_code));
    } else if result.type == .SIGNALED {
        append(*builder, tprint("error: the command was killed by signal %\n", result.signal));
    } else {
        append(*builder, "error: the command could not be run\n");
    }

    append_cut(*builder, *budget, "stdout", out);
    append_cut(*builder, *budget, "stderr", err);

    return builder_to_string(*builder);
}

// --- bash command highlighting ---------------------------------------------

// Colors a bash command line for the terminal, the way a syntax highlighter
// would: words that open a command are bold green, words that look like
// options are yellow, quoted spans cyan, shell operators blue. Only the
// terminal display is colored; the model always receives the plain command.
//
// The tokenizer is deliberately naive - it knows nothing about variables,
// command substitution or subshells beyond "an unmatched quote swallows
// everything" - which is plenty for showing the model's commands at a glance.
sh_word_char :: (c: u8) -> bool {
    return is_alnum(c) || c == #char "_" || c == #char "-" || c == #char "." || c == #char "/" || c == #char ":" || c == #char "+" || c == #char "@";
}

// Whether an operator run introduces a new command (&&, ||, ;, |, |&, grouping)
// as opposed to redirecting into a word (>, <, >>, 2>&1, ...).
sh_op_is_separator :: (op: string) -> bool {
    if op.count == 0 return false;
    if op == "&&" || op == "||" || op == ";" return true;
    if op == "|" || op == "|&" return true;
    if op == "(" || op == "{" return true;
    return false;
}

// Whether a word looks like a flag: it starts with "-".
sh_is_flag :: (word: string) -> bool {
    return word.count > 0 && word.data[0] == #char "-";
}

// Emits one word of a command line: a flag is yellow, the command of a
// segment is bold green, anything else stays plain.
sh_flush_word :: (builder: *String_Builder, word: string, is_command: bool, color: bool) {
    is_flag := sh_is_flag(word);
    if color && is_flag {
        append(builder, ANSI_FLAG);
    }
    if color && is_command && !is_flag {
        append(builder, ANSI_COMMAND);
    }
    append(builder, word);
    if color && (is_flag || (is_command && !is_flag)) {
        append(builder, ANSI_RESET);
    }
}

// Emits a span (a quoted string or an operator run) wrapped in its style.
sh_flush_span :: (builder: *String_Builder, span: string, style: string, color: bool) {
    if color {
        append(builder, style);
        append(builder, span);
        append(builder, ANSI_RESET);
    } else {
        append(builder, span);
    }
}

highlight_bash :: (command: string, color: bool) -> string {
    builder: String_Builder;
    word_start: s64 = -1;
    expect_command: bool = true; // the start of the line runs a program
    flags_pending: s64 = 0;      // how many words the last flag still consumes as values (-C, -o, ...)
    i: s64 = 0;
    // Bound to locals: jaic 0.45's lexer misreads a single-quote char literal
    // that sits inside an "||" chain.
    double_quote := #char "\"";
    single_quote := #char "'";

    while i < command.count {
        c := command.data[i];

        if is_space(c) {
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                // A flag consumes the next word as its value; the word after
                // that can be the command again ("git -C dir status").
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            append(*builder, c);
            i += 1;
        }
        else if c == double_quote || c == single_quote {
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            end := i + 1;
            while end < command.count && command.data[end] != c end += 1;
            if end < command.count end += 1; // include the closing quote; an unterminated one runs to the end of the line
            sh_flush_span(*builder, slice(command, i, end - i), ANSI_STRING, color);
            i = end;
        }
        else if sh_word_char(c) {
            if word_start < 0 {
                word_start = i;
            }
            i += 1;
        }
        else {
            // Operators (&&, |, >, ;, ...) and stray punctuation: colored as a
            // run, so ">>" or "2>&1" stays one piece.
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            end := i;
            while end < command.count && !sh_word_char(command.data[end]) && !is_space(command.data[end]) end += 1;
            op := slice(command, i, end - i);
            sh_flush_span(*builder, op, ANSI_OPERATOR, color);
            expect_command = sh_op_is_separator(op);
            flags_pending = 0;
            i = end;
        }
    }

    if word_start >= 0 {
        word := slice(command, word_start, command.count - word_start);
        sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
    }
    // No trailing ANSI_RESET here: every styled word and span already closed
    // its own escape, and a second reset would show up at the line end.
    return builder_to_string(*builder);
}

// --- the conversation, as JSON ---------------------------------------------

// A member of an object, or null. Unlike json_get this survives a null object.
json_member :: (object: *Json_Value, key: string) -> *Json_Value {
    if object == null return null;
    return json_get(object, key);
}

// The text of a string value, copied so the document can be freed. "" for
// anything else.
json_text :: (value: *Json_Value) -> string {
    if value == null || value.kind != .STRING return "";

    text, ok := json_as_string(value);
    if !ok return "";

    return copy_string(text);
}

json_of_message :: (m: Message) -> Json_Value {
    value := json_object();
    json_set(*value, "role", json_string(m.role));
    json_set(*value, "content", json_string(m.content));

    if m.tool_calls.count > 0 {
        calls := json_array();

        for m.tool_calls {
            call := json_object();
            json_set(*call, "id", json_string(it.id));
            json_set(*call, "type", json_string("function"));

            function := json_object();
            json_set(*function, "name", json_string("bash"));

            // The arguments of a function call are themselves a JSON string.
            arguments := json_object();
            json_set(*arguments, "command", json_string(it.command));
            json_set(*function, "arguments", json_string(to_json(arguments)));
            free_json(*arguments);

            json_set(*call, "function", function);
            json_push(*calls, call);
        }

        json_set(*value, "tool_calls", calls);
    }

    // Tool turns must point back at the call they answer, or the API
    // rejects the request with "tool_call_id is not found".
    if m.tool_call_id.count > 0 {
        json_set(*value, "tool_call_id", json_string(m.tool_call_id));
    }

    return value;
}

tools_json :: () -> Json_Value {
    tools := json_array();

    bash := json_object();
    json_set(*bash, "type", json_string("function"));

    function := json_object();
    json_set(*function, "name", json_string("bash"));
    json_set(*function, "description", json_string("Run a bash command and return its output and exit code."));

    parameters := json_object();
    json_set(*parameters, "type", json_string("object"));

    properties := json_object();
    command := json_object();
    json_set(*command, "type", json_string("string"));
    json_set(*command, "description", json_string("The command to run."));
    json_set(*properties, "command", command);

    required := json_array();
    json_push(*required, json_string("command"));
    json_set(*parameters, "required", required);
    json_set(*parameters, "properties", properties);

    json_set(*function, "parameters", parameters);
    json_set(*bash, "function", function);
    json_push(*tools, bash);

    return tools;
}

build_request :: (model: string, messages: [] Message, stream: bool) -> string {
    request := json_object();
    json_set(*request, "model", json_string(model));

    list := json_array();
    for messages json_push(*list, json_of_message(it));
    json_set(*request, "messages", list);

    json_set(*request, "tools", tools_json());
    json_set(*request, "tool_choice", json_string("auto"));
    if stream json_set(*request, "stream", json_bool(true));

    text := to_json(request);
    free_json(*request);

    return text;
}

// --- the model --------------------------------------------------------------

chat_completion :: (base: string, key: string, body: string) -> (text: string, error_message: string) {
    client: Client;
    client.base_url = base;
    client.timeout = 120_000;

    headers: [..] Header_Field;
    array_add(*headers, Header_Field.{ name = "Content-Type", value = "application/json" });
    if key.count > 0 array_add(*headers, Header_Field.{ name = "Authorization", value = tprint("Bearer %", key) });

    response, error := send(*client, .{
        method = .POST,
        url = "/chat/completions",
        headers = headers,
        body = bytes_of(body),
    });
    defer close(*response);

    if error.kind != .NONE return "", sprint("the request failed: %", error_text(error));

    if response.status != 200 {
        text, _ := read_text(*response); // the API's complaint, when it has one
        result := sprint("the API answered %: %", response.status, text);
        free(text);
        return "", result;
    }

    text, read_error := read_text(*response);

    if read_error.kind != .NONE {
        free(text);
        return "", sprint("could not read the response: %", error_text(read_error));
    }

    return text, "";
}

// --- streaming ---------------------------------------------------------------

// The accumulating state of one streamed assistant turn. Tool calls grow one
// fragment at a time: the first fragment of a call carries its id (that is
// how we know a new call started), later fragments carry only pieces of its
// arguments JSON.
Stream_Piece :: enum { NONE; THINKING; ANSWER; } // what the last printed delta was

// Thinking is shown dimmed; answers in the terminal's default color. Bash
// command lines get green commands, yellow flags, cyan strings, blue
// operators.
ANSI_RESET    :: "\x1b[0m";
ANSI_THINKING :: "\x1b[90m";
ANSI_COMMAND  :: "\x1b[1;32m"; // bold green: the program being run
ANSI_FLAG     :: "\x1b[33m";   // yellow: arguments starting with "-"
ANSI_STRING   :: "\x1b[36m";   // cyan: single/double-quoted strings
ANSI_OPERATOR :: "\x1b[34m";   // blue: shell operators like &&, |, >, ;

Stream_State :: struct {
    content: String_Builder;   // the model's text, printed as it arrives
    calls: [..] Tool_Call;      // ids, in the order the deltas opened them
    names: [..] string;         // per-call function name, checked at the end
    args: [..] String_Builder;  // per-call arguments JSON, fragment by fragment
    saw_event: bool;            // whether any SSE data line arrived
    done: bool;                 // set by "data: [DONE]"
    error_message: string;       // an error the API reported mid-stream
    last_print: Stream_Piece;    // for separating thinking from answers
    color: bool;                // ANSI styles only when stdout is a terminal
}

// One line of an SSE event stream. Comment lines (": ...") and blank lines
// are ignored; "data:" lines carry JSON payloads.
handle_sse_line :: (state: *Stream_State, line: string) {
    line := trim(line);
    if line.count < 5 || slice(line, 0, 5) != "data:" return;

    payload := trim(slice(line, 5, line.count));
    if payload == "[DONE]" {
        state.done = true;
        return;
    }
    state.saw_event = true;

    doc, error := from_json(Json_Value, payload);
    if error.kind != .NONE {  // tolerate a chunk we cannot parse; the stream goes on
        free_json(*error);
        return;
    }
    defer free_json(*doc);

    // The API reports trouble as a regular SSE event carrying an "error".
    api_error := json_member(*doc, "error");
    if api_error != null {
        state.error_message = json_text(json_member(api_error, "message"));
        if state.error_message.count == 0 state.error_message = copy_string("the API reported an error mid-stream");
        return;
    }

    choices := json_member(*doc, "choices");
    if choices == null || json_count(choices) == 0 return;

    delta := json_member(json_at(choices, 0), "delta");
    if delta == null return;

    piece := json_text(json_member(delta, "content"));
    if piece.count > 0 {
        append(*state.content, piece);

        // Switching from thinking to answer: restore the color, new line.
        if state.last_print == .THINKING {
            if state.color print(ANSI_RESET);
            print("\n");
        }
        print("%", piece);
        state.last_print = .ANSWER;
    }

    // Reasoning models (Kimi, DeepSeek, ...) stream their thinking separately:
    // show it dimmed, on its own line. Display only; it is not part of the
    // answer stored in the conversation.
    thinking := json_text(json_member(delta, "reasoning_content"));
    if thinking.count > 0 {
        if state.last_print == .ANSWER print("\n");
        if state.color && state.last_print != .THINKING print(ANSI_THINKING);
        print("%", thinking);
        state.last_print = .THINKING;
    }

    deltas := json_member(delta, "tool_calls");
    if deltas == null || deltas.kind != .ARRAY return;

    i := 0;
    while i < json_count(deltas) {
        d := json_at(deltas, i);
        if d != null {
            id := json_text(json_member(d, "id"));
            if id.count > 0 {
                call: Tool_Call;
                call.id = id;
                array_add(*state.calls, call);
                array_add(*state.names, "");
                fragments: String_Builder;
                array_add(*state.args, fragments);
            }

            if state.calls.count > 0 {
                last := state.calls.count - 1;

                function := json_member(d, "function");
                name := json_text(json_member(function, "name"));
                if name.count > 0 state.names[last] = name;

                arguments := json_text(json_member(function, "arguments"));
                if arguments.count > 0 append(*state.args[last], arguments);
            }
        }
        i += 1;
    }
}

find_byte :: (bytes: [] u8, needle: u8) -> s64 {
    for bytes if it == needle return it_index;
    return -1;
}

// ANSI styles are a terminal convenience; piped output stays plain.
#if OS == .WINDOWS {
    stdout_is_tty :: () -> bool { return false; }
} else {
    libc :: #system_library "c"; @native(external)
    c_isatty :: (fd: s32) -> s32 #foreign libc "isatty";
    stdout_is_tty :: () -> bool { return c_isatty(1) != 0; }
}

// Drops the first n bytes of a growable buffer.
consume :: (bytes: *[..] u8, n: s64) {
    remaining := bytes.count - n;
    i := 0;
    while i < remaining {
        bytes.data[i] = bytes.data[n + i];
        i += 1;
    }
    bytes.count = remaining;
}

to_text :: (bytes: [] u8) -> string {
    return .{ bytes.count, bytes.data };
}

// The streamed cousin of chat_completion + parse_assistant: it asks for
// "stream": true and turns the server-sent event stream into one assistant
// message, printing the text deltas as they arrive.
chat_completion_stream :: (base: string, key: string, body: string) -> (ok: bool, message: Message, error_message: string) {
    // The exchange must run on an Io scheduler. Called from plain code, send()
    // reads the whole body into memory before returning (a connection cannot
    // outlive the scheduler it was born on), which would turn the live event
    // stream into one replay from storage at the end. On a scheduler the body
    // stays on the connection and read_some hands back each chunk as it
    // arrives, so the thinking prints while the model is still generating.
    call: Stream_Call;
    call.base = base;
    call.key = key;
    call.body = body;

    Io.io_run(run_stream_call, *call);

    return call.ok, call.message, call.error_message;
}

Stream_Call :: struct {
    base: string;
    key: string;
    body: string;
    ok: bool;
    message: Message;
    error_message: string;
}

run_stream_call :: (call: *Stream_Call) {
    call.ok, call.message, call.error_message = stream_exchange(call.base, call.key, call.body);
}

stream_exchange :: (base: string, key: string, body: string) -> (ok: bool, message: Message, error_message: string) {
    client: Client;
    client.base_url = base;
    client.timeout = 120_000;

    headers: [..] Header_Field;
    array_add(*headers, Header_Field.{ name = "Content-Type", value = "application/json" });
    array_add(*headers, Header_Field.{ name = "Accept", value = "text/event-stream" });
    if key.count > 0 array_add(*headers, Header_Field.{ name = "Authorization", value = tprint("Bearer %", key) });

    response, error := send(*client, .{
        method = .POST,
        url = "/chat/completions",
        headers = headers,
        body = bytes_of(body),
    });
    defer close(*response);

    if error.kind != .NONE return false, .{}, sprint("the request failed: %", error_text(error));

    if response.status != 200 {
        text, _ := read_text(*response); // the API's complaint, when it has one
        result := sprint("the API answered %: %", response.status, text);
        free(text);
        return false, .{}, result;
    }

    state: Stream_State;
    state.color = stdout_is_tty();
    debug := environment_variable("JAGENT_DEBUG") == "1";

    // SSE is line-based, but a chunk boundary can split a line, so the
    // unfinished tail is carried over to the next read. read_some is the
    // client-side incremental body read: it hands back whatever has arrived
    // and 0 at the end of the stream (read_text is its read-it-all sibling).
    pending: [..] u8;
    buffer: [8192] u8;

    while !state.done {
        n, read_error := read_some(*response, buffer);
        if read_error.kind != .NONE return false, .{}, sprint("could not read the response: %", error_text(read_error));
        if n <= 0 break;

        if debug {
            write_string(tprint("[dbg] read % bytes\n", n), true);
        }

        i := 0;
        while i < n {
            array_add(*pending, buffer[i]);
            i += 1;
        }

        newline := find_byte(pending, #char "\n");
        while newline >= 0 {
            line := slice(to_text(pending), 0, newline);
            if debug write_string(tprint("[dbg] line: %\n", line), true);
            handle_sse_line(*state, line);
            consume(*pending, newline + 1);
            newline = find_byte(pending, #char "\n");
        }
    }

    if debug write_string(tprint("[dbg] loop exited: done=% pending=%\n", state.done, pending.count), true);

    // Close the streamed block: restore the color after trailing thinking and
    // end the line, so "[bash] ..." and the next prompt start cleanly.
    if state.last_print == .THINKING {
        if state.color print(ANSI_RESET);
    }
    if state.last_print != .NONE print("\n");

    if state.error_message.count > 0 return false, .{}, state.error_message;

    if !state.saw_event {
        return false, .{}, copy_string("the endpoint did not send an event stream; set JAGENT_STREAM=0 to turn streaming off");
    }

    message: Message;
    message.role = "assistant";
    message.content = builder_to_string(*state.content);

    // Reassemble each call's arguments and validate it, exactly the checks
    // parse_assistant applies to a whole reply.
    i := 0;
    while i < state.calls.count {
        if state.names[i] != "bash" {
            return false, .{}, sprint("the model asked for the tool '%', but the only tool is bash", state.names[i]);
        }

        arguments := builder_to_string(*state.args[i]);
        parsed, args_error := from_json(Json_Value, arguments);
        free(arguments);

        if args_error.kind == .NONE {
            state.calls[i].command = json_text(json_member(*parsed, "command"));
            free_json(*parsed);
        }

        if state.calls[i].command.count == 0 {
            return false, .{}, copy_string("the bash call carried no command");
        }

        array_add(*message.tool_calls, state.calls[i]);
        i += 1;
    }

    return true, message, "";
}

// The assistant's turn out of a chat-completions reply: its text and, when it
// asked for one, the single bash call.
parse_assistant :: (text: string) -> (ok: bool, message: Message, error_message: string) {
    doc, error := from_json(Json_Value, text);

    if error.kind != .NONE {
        problem := sprint("the API's reply is not valid JSON: %", error.message);
        free_json(*error);
        return false, .{}, problem;
    }
    defer free_json(*doc);

    choices := json_member(*doc, "choices");

    if choices == null || json_count(choices) == 0 {
        return false, .{}, copy_string("the API's reply has no choices");
    }

    message := json_member(json_at(choices, 0), "message");

    if message == null {
        return false, .{}, copy_string("the API's reply has no message");
    }

    result: Message;
    result.role = "assistant";
    result.content = json_text(json_member(message, "content"));

    calls := json_member(message, "tool_calls");

    if calls != null && calls.kind == .ARRAY {
        for i: 0..calls.items.count - 1 {
            call_value := json_at(calls, i);
            if call_value == null continue;

            call: Tool_Call;
            call.id = json_text(json_member(call_value, "id"));

            function := json_member(call_value, "function");
            name := json_text(json_member(function, "name"));

            if name != "bash" {
                return false, .{}, sprint("the model asked for the tool '%', but the only tool is bash", name);
            }

            arguments := json_text(json_member(function, "arguments"));
            args, args_error := from_json(Json_Value, arguments);

            if args_error.kind == .NONE {
                call.command = json_text(json_member(*args, "command"));
                free_json(*args);
            }

            if call.command.count == 0 {
                return false, .{}, copy_string("the bash call carried no command");
            }

            array_add(*result.tool_calls, call);
        }
    }

    return true, result, "";
}

// --- main -------------------------------------------------------------------

main :: () {
    args := get_command_line_arguments();

    if args.count < 2 {
        print("usage: jagent \"task\"\n");
        print("\n");
        print("environment:\n");
        print("  JAGENT_API_BASE  api base url  (default https://api.openai.com/v1)\n");
        print("  JAGENT_API_KEY   api key       (optional)\n");
        print("  JAGENT_MODEL     model name    (default gpt-4o-mini)\n");
        print("  JAGENT_STREAM    \"0\" turns streaming off (default: on)\n");
        print("  JAGENT_MAX_TURNS    max model round trips per task  (default %)\n", MAX_TURNS);
        print("  JAGENT_TIMEOUT_MS   per-command timeout in ms       (default %)\n", BASH_TIMEOUT_MS);
        return;
    }

    task := args[1];

    base := environment_variable("JAGENT_API_BASE");
    if base.count == 0 base = "https://api.openai.com/v1";

    key := environment_variable("JAGENT_API_KEY");

    model := environment_variable("JAGENT_MODEL");
    if model.count == 0 model = "gpt-4o-mini";

    // Streaming is on unless JAGENT_STREAM says otherwise; endpoints that do
    // not speak SSE keep working through the one-JSON-document path below.
    streaming := environment_variable("JAGENT_STREAM") != "0";

    // Bash command lines are syntax-highlighted only on a terminal.
    color := stdout_is_tty();

    // Compile-time defaults, overridable per run.
    max_turns = env_positive_int("JAGENT_MAX_TURNS", MAX_TURNS);
    bash_timeout_ms = env_positive_int("JAGENT_TIMEOUT_MS", BASH_TIMEOUT_MS);

    messages: [..] Message;
    array_add(*messages, Message.{ role = "system", content = SYSTEM_PROMPT });
    array_add(*messages, Message.{ role = "user", content = task });

    for turn: 0..max_turns - 1 {
        body := build_request(model, messages, streaming);

        assistant: Message;
        error_message: string;
        ok: bool;

        if streaming {
            ok, assistant, error_message = chat_completion_stream(base, key, body);
        } else {
            text, request_error := chat_completion(base, key, body);
            if request_error.count > 0 {
                error_message = request_error;
            } else {
                ok, assistant, error_message = parse_assistant(text);
                free(text);
            }
        }
        free(body);

        if error_message.count > 0 {
            print("%\n", error_message);
            free(error_message);
            return;
        }

        if assistant.tool_calls.count == 0 {
            // In streaming mode the answer is already on screen, ended by a
            // newline inside chat_completion_stream.
            if !streaming print("%\n", assistant.content);
            return;
        }

        array_add(*messages, assistant);

        for assistant.tool_calls {
            print("[bash #%] %\n", turn, highlight_bash(it.command, color));

            output := run_bash(it.command);

            array_add(*messages, Message.{
                role = "tool",
                content = output,
                tool_call_id = it.id,
            });
        }
    }

    print("stopped after % turns without a final answer\n", max_turns);
}

#import "Basic";
#import "Process";
#import "String";
#import "Extensions/Json";
#import "Extensions/Http";
Io :: #import "Extensions/Io";
#import "Extensions/Environment";
