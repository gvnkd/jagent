// The agent loop: the task goes in, the model calls bash, the answer comes out.
//
// This is the part that makes it an *agent* rather than one API call. One turn
// is: build the request from the conversation, get an assistant turn, and then
// either stop (no tool calls, the answer is done) or run each requested
// command, append its result as a tool message, and go round again - up to
// max_turns.
//
// Three things here are worth knowing before editing it:
//
// - Loop breaking. A tool call that repeats a command already run max_repeats
//   times is not run at all; the turn ends with a tool message explaining why.
//   Every tool call gets a result, answered or not, so the history handed back
//   to the API never dangles a tool_call without one.
// - In streaming mode the answer is already on screen, printed delta by delta
//   in src/sse.jai, so it is not printed again here.
// - `break_reason` comes from tprint, which returns temporary memory. It is
//   deliberately never freed.

// One task, turn by turn, until the model answers or max_turns runs out.
agent_turns :: (task: string, base: string, key: string, model: string, streaming: bool, color: bool) {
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

        // The loop-breaking notice, when this turn is the one that trips it.
        break_reason: string;

        for assistant.tool_calls {
            // Repetition check before running anything: `repeats` identical
            // calls have already run at this point, so this one is the
            // (repeats + 1)th. The key is the command *and* the directory it
            // runs in, so the same command asked from two directories is two
            // questions rather than a false repeat.
            what := command_key(it);
            repeats := command_repeats(what);

            if repeats >= max_repeats {
                break_reason = tprint(
                    "you have asked for the same command % times and the result did not change:\n%\ndo not run it again; try something different, or answer with the task summary.",
                    repeats + 1, it.command);
                break;
            }

            print("[bash #%] %\n", turn, highlight_bash(it.command, color));
            output := run_bash(it);
            if repeats > 0 output = tprint(
                "note: you have run this exact command % times; the result is the same as before.\n%",
                repeats + 1, output);

            command_remember(what);

            array_add(*messages, Message.{
                role = "tool",
                content = output,
                tool_call_id = it.id,
            });
        }

        // Anything the break above left unanswered still gets a tool result, so
        // a history that is handed back to the API never dangles a tool_call
        // without one. The break notice is appended here too - the model hears
        // about the loop in its own language - but the run ends right after, so
        // the history is only the record of what happened.
        for assistant.tool_calls {
            answered := false;
            for m: messages {
                if m.role == "tool" && m.tool_call_id == it.id {
                    answered = true;
                    break;
                }
            }
            if answered continue;

            content := "error: this command was not run, the agent loop was stopped";
            if break_reason.count > 0 content = break_reason;

            array_add(*messages, Message.{ role = "tool", content = content, tool_call_id = it.id });
        }

        if break_reason.count > 0 {
            print("[loop] %\n", break_reason);
            // Not freed: tprint hands back temporary memory, which the temp
            // allocator collects on its own.
            return;
        }
    }

    print("stopped after % turns without a final answer\n", max_turns);
}
