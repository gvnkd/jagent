// The command line: the usage text, and turning the arguments into one task.
//
// There are no flags. The task is the whole command line - every argument after
// the program name, joined with single spaces - so `jagent fix the failing
// tests` and `jagent "fix the failing tests"` ask the same thing. That is
// deliberate: the harness is driven from a shell, and a shell splits prose into
// words, so reading only the first argument sent the single word "fix" to the
// model. Extensions/Args is the way in if flags are ever added.
//
// Started without arguments on a terminal, jagent does not print this usage: it
// reads the task from an interactive prompt instead (src/prompt_line.jai) -
// a paste-friendly multi-line editor, because the whole point of the harness is
// feeding long prompts to the model. Started without arguments without a
// terminal (piped, in a test, in CI), there is nothing to read a task from and
// the usage text below is what the caller gets.

// Whether a terminal is attached on both ends: the interactive prompt needs a
// tty to read keys from and to draw on, so anything else - piped stdin, piped
// stdout, no tty at all - falls back to the usage text.
tty_check :: () -> bool {
    if !stdout_is_tty() return false;
#if OS == .WINDOWS {
    return false;
} else {
    libc :: #system_library "c"; @native(external)
    c_isatty :: (fd: s32) -> s32 #foreign libc "isatty";
    return c_isatty(0) != 0;
}
}

// Whether jagent was started without arguments: with them, every word is the
// task and there is nothing to ask.
no_arguments :: () -> bool {
    return get_command_line_arguments().count < 2;
}

// The interactive prompt is available exactly when there is no task on the
// command line and a terminal is attached.
prompt_available :: () -> bool {
    return no_arguments() && tty_check();
}

// Prints the usage text and its environment reference, and reports whether the
// run should stop because no task was given. On a terminal with no arguments
// main reads the task from the interactive prompt instead, so this only runs
// for the non-terminal case.
print_usage :: () -> bool {
    if get_command_line_arguments().count >= 2 return false;

    print("usage: jagent \"task words ...\"   (every argument is the task)\n");
    print("       jagent                      (reads the task from a prompt on a terminal)\n");
    print("\n");
    print("environment:\n");
    print("  JAGENT_API_BASE  api base url  (default https://api.openai.com/v1)\n");
    print("  JAGENT_API_KEY   api key       (optional)\n");
    print("  JAGENT_MODEL     model name    (default gpt-4o-mini)\n");
    print("  JAGENT_STREAM    \"0\" turns streaming off (default: on)\n");
    print("  JAGENT_MAX_TURNS    max model round trips per task  (default %)\n", MAX_TURNS);
    print("  JAGENT_TIMEOUT_MS   per-command timeout in ms       (default %)\n", BASH_TIMEOUT_MS);
    print("  JAGENT_MAX_REPEATS  identical commands in a row before refusal (default %)\n", MAX_REPEATS);
    print("  JAGENT_THINKING   reasoning effort: none/minimal/low/medium/high/xhigh/default (default none; off = none, omit = don't send)\n");
    print("  JAGENT_MAX_TOKENS output token budget sent as max_tokens (default %; 0 omits)\n", MAX_TOKENS);
    print("  JAGENT_CWD       directory bash commands run in     (default: this one)\n");
    print("  JAGENT_PENDING_LINES async notifications kept per turn (default %)\n", PENDING_NOTIFICATION_LINES);
    return true;
}

// The task: every argument after the program name, joined with single spaces.
command_line_task :: () -> string {
    args := get_command_line_arguments();

    builder: String_Builder;
    for i: 1 .. args.count - 1 {
        if i > 1 append(*builder, " ");
        append(*builder, args[i]);
    }
    return builder_to_string(*builder);
}
