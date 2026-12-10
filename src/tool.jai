// The bash tool - and the dispatch.
//
// Runs a command through `/bin/sh -c` under a timeout and turns whatever came
// back - exit status, stdout, stderr - into the single string the model reads
// as the tool result. Everything the model learns about the machine arrives
// through this one procedure, which is why it formats a report rather than
// returning a structure: the result is prose to the model, not data.
//
// The command starts in `cwd`, the working directory jagent was started in
// (`src/config.jai`), handed to the stdlib as `run_command`'s `working_directory`
// and made the child's current directory there (`Process/launch.jai` chdir-s
// before exec). So a relative path in a command means to the model what it means
// in a shell the user opened in this directory.
//
// An async call runs detached: there is no timeout, the command is not waited
// for, and the tool result is only "started, and here is how to check on it".
// The agent's next turn (and every turn after) begins with a notification line
// for each async command that has finished since - that is the "it is done"
// signal, and the only thing in the harness that notices a finished async
// command. See src/pending.jai for the bookkeeping and src/agent.jai for where
// the notification is injected.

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

// The directory a call runs in: the one it asked for, or the default (src/config.jai).
//
// A path that does not exist is not checked here. The child chdir-s before
// /bin/sh is exec'd, so a bad directory never reaches the shell: the stdlib
// reports FAILED_TO_LAUNCH with empty output (run.jai), the child's errno
// (ENOENT/ENOTDIR) is set on the process, and the report below is the one
// wording the model gets either way. Checking it here would only mean a second,
// different wording for the same mistake.
run_in :: (call: Tool_Call) -> string {
    if call.cwd.count > 0 return call.cwd;
    return cwd;
}

run_bash :: (call: Tool_Call) -> string {
    if call.title.count == 0 {
        return "error: the bash tool requires a short \"title\" naming this command or background shell\n";
    }
    if call.sync return run_bash_sync(call);
    return run_bash_async(call);
}

// Which tool a call names, run. The dispatch is by name alone: bash is the
// default, so a call that predates the name field (an empty one, replayed
// from an older history) still runs its command. ask_user lives in
// src/ask.jai; everything below this line is bash.
run_tool :: (call: Tool_Call) -> string {
    if call.name == "ask_user" return run_ask(call);
    if call.name == "list_shells" return run_list_shells();
    return run_bash(call);
}

// The synchronous path, the opt-in one ("sync": true): run to the end under
// the per-command timeout, then format the report. Every call without the
// flag takes the async path below.
run_bash_sync :: (call: Tool_Call) -> string {
    result, out, err, timed_out := run_command(
        "/bin/sh", "-c", call.command,
        working_directory = run_in(call),
        capture_and_return_output = true,
        timeout_ms = bash_timeout_ms
    );
    defer free(out);
    defer free(err);

    return format_report(result, out, err, timed_out, bash_timeout_ms);
}

// The asynchronous path: start the command detached and answer at once. The
// answer is only "started" - nothing waits for the child - and the finish is
// reported later, at the start of the agent's next turn (src/pending.jai).
// There is no timeout on an async call: the point is to start something long
// and keep working, so the per-command timeout does not apply.
//
// The stdlib cannot start a fire-and-forget child (create_process keeps a
// supervisor alive for as long as the process runs), so this launches one
// with a shell instead: run_command's child backgrounds the real command,
// writes down its pid and exits, leaving the command orphaned - the machine,
// not jagent, reaps it. Its stdout and stderr go to a log file of its own
// (/tmp/jagent-async-<jagentpid>-<n>.log), so nothing it prints can stall it
// on a full pipe. The pid it reports is the backgrounded command's own:
// `ps -p <pid>` and `kill <pid>` both work on it from any later call.
run_bash_async :: (call: Tool_Call) -> string {
    log_path := tprint("/tmp/jagent-async-%-%.log", Posix.getpid(), async_log_seq);
    async_log_seq += 1;

    // The launcher, as one shell line: an inner subshell runs the command
    // with stdout and stderr redirected into the log (so nothing it prints
    // can stall it on a full pipe) and stdin from /dev/null (the same closed
    // stdin the synchronous tool promises), then appends the exit status;
    // the outer subshell backgrounds that inner one, records its pid - the
    // command's, the one `ps -p` and `kill` can use - as a
    // `jagent-async-pid:` log line and exits at once. There is deliberately
    // no `wait` in the launcher: waiting for the command before answering
    // is what a synchronous call does, and an async call must return before
    // the command has done anything at all - a `wait` here once blocked the
    // call until the command finished (or the launcher's own timeout cut a
    // long command loose as a false "could not be started"). The pid is
    // known the moment the background job exists (`$!`), so the launcher
    // can record it on its way out. The inner subshell stays a shell:
    // `exec`-ing the command would replace it and the trailer lines would
    // never run.
    script := tprint(
        "{ ( /bin/sh -c %; echo exit=\x24? ) >>% 2>&1 < /dev/null & echo jagent-async-pid: \x24! >>%; } < /dev/null",
        shell_quote(call.command), log_path, log_path);

    result, _, _, _ := run_command(
        "/bin/sh", "-c", script,
        working_directory = run_in(call),
        capture_and_return_output = true,
        timeout_ms = 10000);

    if result.type != .EXITED || result.exit_code != 0 {
        return "error: the command could not be started\n";
    }

    // The pid record is written by the launcher itself as its last act, so
    // run_command (which waited for exactly that exit) guarantees the line
    // is in the log; the retries only cover a filesystem slow enough to not
    // show the append yet. The record is the only line in this fresh,
    // per-command file that the command did not print, so scanning for the
    // first line that begins with the marker finds it wherever it sits -
    // the command's own output races it into the log.
    marker := "jagent-async-pid:";
    pid: s32;
    parsed := false;
    for attempt: 0..19 {
        data, read_ok := read_entire_file(log_path);
        if read_ok {
            line := marker_line(data, marker);
            if line.count > 0 {
                pid, parsed = string_to_int(trim(slice(line, marker.count, line.count - marker.count)), 10, s32);
                free(data);
                if parsed break;
            } else {
                free(data);
            }
        }
        sleep_milliseconds(50);
    }
    if !parsed {
        return "error: the command started, but its pid could not be read\n";
    }

    pending_add(pid, call.title, call.command, log_path);

    builder: String_Builder;
    append(*builder, tprint("async: started \"%\" with pid %. it is not done yet - this call never waits for it.\n", call.title, pid));
    append(*builder, tprint("to check on it later, run: ps -p % (or list all running async shells with list_shells)\n", pid));
    append(*builder, tprint("when it is done, the harness prints a notification at the start of the next turn; ask for its result with: cat %", log_path));
    return builder_to_string(*builder);
}

// The line of `text` ending at `*cursor`, with the cursor moved to the start
// of the line before it; "" when there is none. Walks back over a trailing
// newline, then to the newline before the line itself.
previous_line :: (text: string, cursor: *s64) -> string {
    end := cursor.*;
    if end > 0 && text[end - 1] == #char "\n" end -= 1;
    start := end;
    while start > 0 && text[start - 1] != #char "\n" start -= 1;
    cursor.* = start;
    return slice(text, start, end - start);
}

// The first line of `text` that begins with `marker`, or "" when there is
// none. The launcher's pid record is the only line the harness writes into
// a fresh async log, so the first match is the record no matter where in
// the file it sits.
marker_line :: (text: string, marker: string) -> string {
    cursor: s64 = 0;
    while cursor < text.count {
        end := cursor;
        while end < text.count && text[end] != #char "\n" end += 1;
        line := slice(text, cursor, end - cursor);
        if begins_with(line, marker) return line;
        cursor = end + 1;
    }
    return "";
}

// `text` as a single-quoted shell word: the only quoting /bin/sh cannot undo,
// because a single quote cannot appear inside single quotes - close, escaped,
// reopen. Used to hand the model's command to the launcher script untouched.
// Note the doubled backslash in the Jai literal: jaic reads "\'" as a bare
// quote (dropping the backslash), which unquoted backslashes and quotes in the
// model's command once they reached the shell; "\\'" keeps the backslash.
shell_quote :: (text: string) -> string {
    builder: String_Builder;
    append(*builder, "'");
    for i: 0..text.count - 1 {
        if text[i] == #char "'" {
            append(*builder, "'\\''");
        } else {
            append(*builder, text[i]);
        }
    }
    append(*builder, "'");
    return builder_to_string(*builder);
}

// One async command the harness is watching: the grandchild's pid, the
// command it runs, its start time (to say how long it took) and the log file
// its output lands in. The /tmp path is in the tool result and the
// notification, so the model can read the output itself; it is deliberately
// not a scratch directory, so the log survives jagent exiting before the
// command finishes.
Pending_Command :: struct {
    pid: s32;
    title: string;   // the call's title, for list_shells and the notification
    command: string; // the shell command, for the notification
    started_ms: s64;
    log_path: string; // /tmp/jagent-async-<jagentpid>-<n>.log
}

// Sequence number for the async log files, one per command. The child's pid
// is not known until the launch, so a command's log is named
// /tmp/jagent-async-<jagentpid>-<n>.log with its own `n`; a file per command
// also keeps concurrent commands' output apart, which the one shared file
// never could - its records for one command read as the other's, and reaping
// one command deleted the other's log with it.
async_log_seq: s64;

// Every async command still running, in the order it was started. A small
// array beats a hash table for the few dozen a task runs at most; both the
// drain (once per turn) and the final sweep walk it linearly.
pending_commands: [..] Pending_Command;

pending_add :: (pid: s32, title: string, command: string, log_path: string) {
    item: Pending_Command;
    item.pid = pid;
    item.title = copy_string(title);
    item.command = copy_string(command);
    item.log_path = copy_string(log_path);
    item.started_ms = monotonic_ms();
    array_add(*pending_commands, item);
}

// Monotonic milliseconds, or 0 when the clock cannot be read. The one clock
// to measure a command's run with: the wall clock can jump (its owner can set
// it), a monotonic one cannot.
monotonic_ms :: () -> s64 {
    ms, ok := to_milliseconds(current_time_monotonic());
    if !ok return 0;
    return ms;
}

// The report the synchronous path ends with: how it ended, then the captured
// output. (The async path builds its own, from the log file - src/pending.jai.)
format_report :: (result: Process_Result, out: string, err: string, timed_out: bool, timeout_ms: int) -> string {
    builder: String_Builder;
    budget: s64 = MAX_OUTPUT;

    if timed_out {
        append(*builder, tprint("error: the command timed out after % ms\n", timeout_ms));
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
