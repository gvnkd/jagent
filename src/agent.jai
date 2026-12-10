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
        // Async commands that finished since the last turn are reported before
        // the request is built, so the notification is in the history the model
        // is asked on - no extra round trip to learn "it is done". The most
        // recent lines are kept when there are more than the knob allows.
        notice := drain_pending();
        if notice.count > 0 {
            print("%", notice);
            append_pending_notice(*messages, notice);
            free(notice);
        }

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
            notify_all();
            return;
        }

        if assistant.tool_calls.count == 0 {
            // In streaming mode the answer is already on screen, ended by a
            // newline inside chat_completion_stream.
            if !streaming print("%\n", assistant.content);
            notify_all();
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
                what_text := it.command;
                if it.name == "ask_user" what_text = "(ask_user questionnaire)";
                break_reason = tprint(
                    "you have asked for the same command % times and the result did not change:\n%\ndo not run it again; try something different, or answer with the task summary.",
                    repeats + 1, what_text);
                break;
            }

            // The transcript line names the tool that ran: [bash #N] for a
            // command, [ask #N] for a questionnaire (whose questions are the
            // model's document, too long to print - the count stands in).
            if it.name == "ask_user" {
                print("[ask #%] questionnaire\n", turn);
            } else {
                print("[bash #%] %\n", turn, highlight_bash(it.command, color));
            }
            output := run_tool(it);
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
            notify_all();
            return;
        }
    }

    print("stopped after % turns without a final answer\n", max_turns);
    notify_all();
}

// Stores an async-notification batch as a user message. It is appended to the
// conversation (not spliced under the last assistant turn) because the API
// requires every tool_call to be answered by the tool turn that follows it;
// the lines name the pid, so the model can still match a notification to the
// call that started the command. Only the most recent `pending_notification_lines`
// lines are kept, so a burst of finishes cannot flood the history; the same
// cap is visible on screen, where print_pending_notification keeps the last
// lines too.
append_pending_notice :: (messages: *[..] Message, notice: string) {
    keep := pending_notification_lines;
    if keep <= 0 keep = 1;
    // The batch arrives as one notification per command; a notification's
    // output tail can hold newlines of its own, so split on the line the
    // notifications themselves begin with, and count those.
    lines := split(notice, "\n[done]");

    first := 0;
    total := 0;
    for lines if it.count > 0 total += 1;
    if total > keep {
        dropped := total - keep;
        for lines {
            if it.count == 0 continue;
            if dropped > 0 {
                dropped -= 1;
                continue;
            }
            first = it_index;
            break;
        }
    }

    builder: String_Builder;
    appended := 0;
    for i: first..lines.count - 1 {
        line := lines[i];
        if line.count == 0 continue;
        // split ate the "\n[done]" separator of every fragment after the
        // first; restore it. The first fragment keeps whatever prefix the
        // batch began with.
        if appended > 0 append(*builder, "\n[done]");
        append(*builder, line);
        appended += 1;
    }

    text := builder_to_string(*builder);
    if text.count > 0 {
        array_add(messages, Message.{ role = "user", content = tprint("[async notification]\n%", text) });
    }
}
