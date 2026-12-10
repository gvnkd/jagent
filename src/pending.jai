// Async command bookkeeping: watching the commands `run_bash_async` started,
// and telling the agent when one is done.
//
// The contract an async call makes (`src/tool.jai`): the tool result is only
// "started", and the agent's *next turn* begins with a notification for every
// async command that has finished since. That notification is the whole "it is
// done" signal - an async command never reports back inside the turn that
// started it, and the model is told so in the tool result, the tool
// description and the system prompt.
//
// How a command is watched: it is a process jagent's launcher orphaned, so
// the only thing the harness can ask the machine about it is whether the pid
// still exists - `Posix.kill(pid, 0)` fails with ESRCH when the process is
// gone, for any reason (exit, signal, anything). Its output went to a
// /tmp/jagent-async-<jagentpid>-<n>.log file of its own from the start, so
// nothing about watching it touches the child itself. `drain_pending` (every
// turn) and `notify_all` (at the end) reap the finished ones, reporting how
// each ended - the exit status rides the log file's last lines, written by
// the launcher - and deleting their logs. A command still running at the end
// of the task is waited for - the final sweep does not end a run with a
// "[done]" that names a process about to die.
//
// `drain_pending` runs once per model turn, before the request is built, so a
// finished command's notification is already in the history when the model is
// asked again - no extra round trip.

// Polls every running async command - with one short wait, long enough for a
// just-finished command's status trailer to reach its log file - and returns
// the notification lines for the ones that finished since the last drain.
// Called at the top of every turn; the caller prints what comes back and
// appends it to the history before building the request. Turn boundaries are
// seconds apart at the API, so the wait costs nothing the turn did not already
// spend.
drain_pending :: () -> string {
    if pending_commands.count == 0 return "";

    sleep_milliseconds(200);

    builder: String_Builder;
    reaped: [..] string;

    // Remove finished commands newest-first (so removing by index never
    // shifts an unvisited slot), then emit oldest-first so the most recent
    // notification is the last one in the batch - the per-turn cap below and
    // the model both care most about the newest. Reverse iteration in Jai
    // takes an ascending range: "for < i: count-1..0" is an empty range.
    count := pending_commands.count;
    if count == 0 return "";
    for < i: 0..count - 1 {
        item := pending_commands[i];
        if !pending_finished(item) continue;
        note_builder: String_Builder;
        pending_reap(*note_builder, item);
        array_add(*reaped, builder_to_string(*note_builder));
        array_ordered_remove_by_index(*pending_commands, i);
    }

    if reaped.count == 0 return "";
    for < j: 0..reaped.count - 1 {
        append(*builder, reaped[j]);
        // Terminate each notification so two back-to-back reaps never glue
        // the next "[done]" onto the tail of a command with no trailing \n.
        append(*builder, "\n");
    }

    text := builder_to_string(*builder);

    // Keep at most `pending_notification_lines` notifications of the batch,
    // the most recent ones. A notification starts with "[done]" and owns its
    // multi-line output tail, so split on "\n[done]" rather than bare "\n":
    // splitting on bare newlines used to cut off the header and leading
    // output of any command that printed more than a few lines, leaving the
    // model with an unexplained fragment and no exit code. The history gets
    // exactly what the screen shows, so the model never reads about a
    // notification it could not see.
    keep := pending_notification_lines;
    if keep <= 0 keep = 1;
    notes := split(text, "\n[done]");
    if notes.count <= keep return text;

    dropped := notes.count - keep;
    out: String_Builder;
    for i: dropped..notes.count - 1 {
        // Restore the "[done]" the split stripped off the first kept note,
        // and the "\n[done]" separator between the ones after it. Starting
        // with "[done]" (not "\n[done]") keeps append_pending_notice from
        // seeing an empty first fragment and dropping the marker.
        if i > dropped append(*out, "\n[done]");
        else if i > 0 append(*out, "[done]");
        append(*out, notes[i]);
    }
    free(text);
    return builder_to_string(*out);
}

// Waits for every command still running, then reports each finish and reaps
// it. Called once, after the task's final turn: nothing may be left pointing
// at a process that outlived the conversation.
notify_all :: () {
    count := pending_commands.count;
    if count == 0 return;
    for < i: 0..count - 1 {
        item := pending_commands[i];
        while !pending_finished(item) {
            sleep_milliseconds(50);
        }
        sleep_milliseconds(200); // the status trailer trails the exit slightly
        builder: String_Builder;
        pending_reap(*builder, item);
        print("%", builder_to_string(*builder));
        array_ordered_remove_by_index(*pending_commands, i);
    }
}

// Whether the process `pid` still exists. The call fails with ESRCH exactly
// when it does not; EPERM (a pid owned by someone else, reused) means it does.
pending_finished :: (item: Pending_Command) -> bool {
    rc := Posix.kill(item.pid, 0);
    if rc == 0 return false;
    return Posix.errno() != Posix.EPERM;
}

// One command's "it is done" line: what ran, how it ended, how long it took
// and its output. The log's shape, written by the launcher (src/tool.jai):
// the pid record is a `jagent-async-pid: N` line the launcher wrote at start,
// before the command produced anything, and the exit status (`exit=N` or
// `signal=N`) is the inner subshell's last act, so it ends the file. Neither
// is command output: the pid record is stripped wherever it sits, the status
// peeled off the bottom, and the log deleted - the model already has the
// output from the notification, and the file has served its purpose.
pending_reap :: (builder: *String_Builder, item: Pending_Command) {
    out, ok := read_entire_file(item.log_path);
    if !ok out = copy_string("");

    text := remove_marker_line(out, "jagent-async-pid:");
    free(out);

    exit_code := -1;
    signal := 0;
    output := text;

    // Peel the status trailer off the bottom; the lines above it are the
    // command's own output. A log without the trailer (the child overwrote
    // it, or wrote nothing) reports the command as gone without a code -
    // the pid was the only certainty.
    cursor := text.count;
    line := previous_line(text, *cursor);
    if begins_with(line, "exit=") || begins_with(line, "signal=") {
        if begins_with(line, "exit=") {
            value, parsed := string_to_int(slice(line, 5, line.count), 10, s32);
            if parsed exit_code = value;
        } else {
            value, parsed := string_to_int(slice(line, 7, line.count), 10, s32);
            if parsed signal = value;
        }
        output = to_string(text.data, cursor);
    }

    elapsed_ms := ifx item.started_ms > 0 then monotonic_ms() - item.started_ms else 0;

    if signal > 0 {
        append(builder, tprint("[done] async bash \"%\" (pid %) % was killed by signal % after % ms", item.title, item.pid, item.command, signal, elapsed_ms));
    } else if exit_code >= 0 {
        append(builder, tprint("[done] async bash \"%\" (pid %) % exited with code % after % ms", item.title, item.pid, item.command, exit_code, elapsed_ms));
    } else {
        append(builder, tprint("[done] async bash \"%\" (pid %) % finished after % ms", item.title, item.pid, item.command, elapsed_ms));
    }

    // The output, in the same shape the synchronous tool's report gives it.
    shown := output;
    if shown.count > MAX_OUTPUT shown = .{ MAX_OUTPUT, shown.data };
    append(builder, tprint("; output (first % bytes):\n%", MAX_OUTPUT, shown));

    free(text);
    free(item.title);
    free(item.command);
    free(item.log_path);
    file_delete(item.log_path);
}

// The list_shells tool: the async commands that have not finished yet, with
// the title the model gave each one and the pid it can check or kill with bash.
run_list_shells :: () -> string {
    if pending_commands.count == 0 {
        return copy_string("no async shells are running\n");
    }

    builder: String_Builder;
    append(*builder, tprint("running async shells (%):\n", pending_commands.count));
    for pending_commands {
        finished := "";
        if pending_finished(it) finished = " (finished; notification pending)";
        elapsed_ms := ifx it.started_ms > 0 then monotonic_ms() - it.started_ms else 0;
        append(*builder, tprint("- pid %: \"%\"% - running for % ms; command: %; log: %\n", it.pid, it.title, finished, elapsed_ms, it.command, it.log_path));
    }
    return builder_to_string(*builder);
}

// `text` without its first line that begins with `marker` - always a freshly
// built string, so the caller can free the original unconditionally. The
// launcher's pid record is bookkeeping riding in the command's log, not
// output. A command that prints the same marker textually is
// indistinguishable from the record, the same ambiguity the old last-line
// layout had.
remove_marker_line :: (text: string, marker: string) -> string {
    cursor: s64 = 0;
    while cursor < text.count {
        end := cursor;
        while end < text.count && text[end] != #char "\n" end += 1;
        if begins_with(slice(text, cursor, end - cursor), marker) {
            builder: String_Builder;
            append(*builder, slice(text, 0, cursor));
            if end < text.count append(*builder, slice(text, end + 1, text.count - end - 1));
            return builder_to_string(*builder);
        }
        cursor = end + 1;
    }
    return copy_string(text);
}
