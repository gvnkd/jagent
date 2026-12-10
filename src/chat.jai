// Talking to the model: the two exchanges, and reading a reply back.
//
// Both paths POST the body src/request.jai built and both return one
// assistant Message. They differ only in how the answer arrives:
//
// - chat_completion           one JSON document, read in full (JAGENT_STREAM=0)
// - chat_completion_stream    a server-sent event stream, interpreted by
//                             src/sse.jai while it arrives
//
// The streaming path must run inside Io.io_run: called from plain code the
// Http client's send() buffers the whole body before returning, which would
// replay the stream from storage instead of printing it live.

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

// Whether `name` is one of the tools this harness offers.
known_tool :: (name: string) -> bool {
    return name == "bash" || name == "list_shells" || name == "ask_user";
}

unknown_tool_error :: (name: string) -> string {
    return sprint("the model asked for the tool '%', but the only tools are bash, list_shells and ask_user", name);
}

// One tool call out of the wire: the function name decides which arguments
// are read. bash carries title/command/cwd/sync; ask_user carries the
// questions document; list_shells carries none. An unknown name is the model
// asking for a tool that does not exist, and the exchange fails on it - a
// history that cannot be answered is worse than a loud error.
tool_call_from_json :: (name: string, arguments: string) -> (call: Tool_Call, error_message: string) {
    call: Tool_Call;
    call.name = name;

    args, args_error := from_json(Json_Value, arguments);
    if args_error.kind == .NONE {
        if name == "ask_user" {
            call.questions = json_text(json_member(*args, "questions"));
        } else if name == "list_shells" {
            // No arguments.
        } else {
            call.title = json_text(json_member(*args, "title"));
            call.command = json_text(json_member(*args, "command"));
            call.cwd = json_text(json_member(*args, "cwd"));
            call.sync = json_flag(json_member(*args, "sync"));
        }
        free_json(*args);
    }

    if name == "ask_user" {
        if call.questions.count == 0 {
            return call, copy_string("the ask_user call carried no questions");
        }
    } else if name == "list_shells" {
        // No arguments to validate.
    } else {
        if call.command.count == 0 {
            return call, copy_string("the bash call carried no command");
        }
    }

    return call, "";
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
    // 64 KiB per read: reasoning models stream many small deltas, so a bigger
    // buffer means fewer reads for the same stream. A chunk boundary still
    // splits lines; the carried-over `pending` tail reassembles them.
    buffer: [65536] u8;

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
        if !known_tool(state.names[i]) {
            return false, .{}, unknown_tool_error(state.names[i]);
        }

        arguments := builder_to_string(*state.args[i]);

        call, parse_error := tool_call_from_json(state.names[i], arguments);
        free(arguments);
        if parse_error.count > 0 {
            return false, .{}, parse_error;
        }
        // Keep the id the stream opened this call with: the tool result points
        // back at it by tool_call_id, and without it the model cannot match the
        // answer to its call (ask_user used to lose it here and ask again).
        call.id = state.calls[i].id;

        array_add(*message.tool_calls, call);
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

    // Non-streaming reasoning replies carry the thinking in `reasoning_content`
    // (DeepSeek/Kimi) or `reasoning` (vLLM/OpenRouter). Print it dimmed like the
    // streaming path; it is never stored in result.content or replayed back.
    reasoning := json_text(json_member(message, "reasoning_content"));
    if reasoning.count == 0 {
        free(reasoning);
        reasoning = json_text(json_member(message, "reasoning"));
    }
    if reasoning.count > 0 {
        color := stdout_is_tty();
        if color print(ANSI_THINKING);
        print("%", reasoning);
        if color print(ANSI_RESET);
        print("\n");
    }
    free(reasoning);

    calls := json_member(message, "tool_calls");

    if calls != null && calls.kind == .ARRAY {
        for i: 0..calls.items.count - 1 {
            call_value := json_at(calls, i);
            if call_value == null continue;

            call: Tool_Call;
            call.id = json_text(json_member(call_value, "id"));

            function := json_member(call_value, "function");
            name := json_text(json_member(function, "name"));

            if !known_tool(name) {
                return false, .{}, unknown_tool_error(name);
            }

            arguments := json_text(json_member(function, "arguments"));
            parsed, parse_error := tool_call_from_json(name, arguments);
            if parse_error.count > 0 {
                free(arguments);
                return false, .{}, parse_error;
            }
            free(arguments);

            call = parsed;
            call.id = json_text(json_member(call_value, "id"));

            array_add(*result.tool_calls, call);
        }
    }

    return true, result, "";
}
