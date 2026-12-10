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
// - Repeat gate. A tool call that repeats a command already run max_repeats
//   times in a row is not run; instead it gets a tool message telling the
//   model not to repeat the command, and the session goes on so the model can
//   try something else. Every tool call gets a result, run or refused, so the
//   history handed back to the API never dangles a tool_call without one.
// - In streaming mode the answer is already on screen, printed delta by delta
//   in src/sse.jai, so it is not printed again here.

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

        for assistant.tool_calls {
            // Repetition check before running anything: `repeats` identical
            // calls have already run in a row at this point, so this one would
            // be the (repeats + 1)th. The key is the command *and* the directory
            // it runs in, so the same command asked from two directories is two
            // questions rather than a false repeat. Any other command run in
            // between resets the streak (src/loop.jai).
            what := command_key(it);
            repeats := command_repeats(what);

            if repeats >= max_repeats {
                what_text := it.command;
                if it.name == "ask_user" what_text = "(ask_user questionnaire)";
                if it.name == "list_shells" what_text = "(list_shells)";
                // Not freed: tprint hands back temporary memory, which the temp
                // allocator collects on its own. Refuse this one call and keep
                // the session going - the model reads the refusal as the tool
                // result and can take a different approach.
                refusal := tprint(
                    "error: you have already run this exact command % times in a row; it was not run again.\n%\ndo not run it again - try a different command or approach, or answer with the task summary if the task is done.",
                    repeats + 1, what_text);
                print("[loop] %\n", refusal);
                array_add(*messages, Message.{
                    role = "tool",
                    content = refusal,
                    tool_call_id = it.id,
                });
                continue;
            }

            // The transcript line names the tool that ran: [bash #N] <title>: <command>
            // for a command, [shells #N] for the async-shell list, [ask #N] for
            // a questionnaire (whose questions are the model's document, too
            // long to print - the count stands in).
            if it.name == "ask_user" {
                print("[ask #%] questionnaire\n", turn);
            } else if it.name == "list_shells" {
                print("[shells #%] list running async shells\n", turn);
            } else if it.title.count > 0 {
                print("[bash #%] %: %\n", turn, it.title, highlight_bash(it.command, color));
            } else {
                print("[bash #%] %\n", turn, highlight_bash(it.command, color));
            }
            output := run_tool(it);

            // Only claim the output stayed the same when it really did: a
            // command repeated after an edit produces different output, and
            // telling the model otherwise makes it think the tool is stuck.
            same_output := repeats > 0 && command_same_output(what, output);
            command_remember(what, output, it.sync);

            if repeats > 0 {
                if same_output {
                    output = tprint(
                        "note: you have run this exact command % times in a row and the output is identical; do not run it again expecting a different result.\n%",
                        repeats + 1, output);
                } else {
                    output = tprint(
                        "note: you have run this exact command % times in a row; only repeat it if the machine state changed, otherwise try a different approach.\n%",
                        repeats + 1, output);
                }
            }

            array_add(*messages, Message.{
                role = "tool",
                content = output,
                tool_call_id = it.id,
            });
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
