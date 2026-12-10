// Reading the server-sent event stream into assistant turns.
//
// The streaming half of talking to the model. src/chat.jai owns the HTTP
// exchange; this file owns the *interpretation*: splitting the byte stream into
// lines, decoding each "data:" payload, and accumulating the deltas into one
// Message while printing text as it arrives.
//
// Two mechanics here are load-bearing:
//
// - A chunk boundary can split a line, so the unfinished tail is carried over
//   to the next read (`pending`), which is why this reads bytes and not text.
// - Reasoning models (Kimi, DeepSeek, ...) stream their thinking as separate
//   `reasoning_content` deltas. It is printed dimmed and *not* stored: the
//   conversation keeps the answer only.

// The accumulating state of one streamed assistant turn. Tool calls grow one
// fragment at a time: the first fragment of a call carries its id (that is
// how we know a new call started), later fragments carry only pieces of its
// arguments JSON.
Stream_Piece :: enum { NONE; THINKING; ANSWER; } // what the last printed delta was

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
    free(piece);

    // Reasoning models stream their thinking separately - DeepSeek/Kimi as
    // `reasoning_content`, vLLM/OpenRouter as `reasoning` (some endpoints send
    // both with the same text, so prefer reasoning_content and only fall back
    // to reasoning when the first is empty). Display only; it is not part of
    // the answer stored in the conversation.
    thinking := json_text(json_member(delta, "reasoning_content"));
    if thinking.count == 0 {
        free(thinking);
        thinking = json_text(json_member(delta, "reasoning"));
    }
    if thinking.count > 0 {
        if state.last_print == .ANSWER print("\n");
        if state.color && state.last_print != .THINKING print(ANSI_THINKING);
        print("%", thinking);
        state.last_print = .THINKING;
    }
    free(thinking);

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

            // Parallel tool calls arrive interleaved, tagged by `index`.
            // Follow the index when the endpoint sends one; fall back to the
            // most recently opened call when it does not.
            slot := state.calls.count - 1;
            index_value := json_member(d, "index");
            if index_value != null && index_value.kind == .NUMBER {
                index, ok := json_as_float64(index_value);
                if ok && index >= 0 && cast(s64) index < state.calls.count {
                    slot = cast(s64) index;
                }
            }

            if slot >= 0 {
                function := json_member(d, "function");
                name := json_text(json_member(function, "name"));
                if name.count > 0 state.names[slot] = name;

                arguments := json_text(json_member(function, "arguments"));
                if arguments.count > 0 append(*state.args[slot], arguments);
            }
        }
        i += 1;
    }
}

find_byte :: (bytes: [] u8, needle: u8) -> s64 {
    for bytes if it == needle return it_index;
    return -1;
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
