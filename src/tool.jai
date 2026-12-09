// The one tool: bash.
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
    result, out, err, timed_out := run_command(
        "/bin/sh", "-c", call.command,
        working_directory = run_in(call),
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
