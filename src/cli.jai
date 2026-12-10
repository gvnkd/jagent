// The command line: the usage text, and turning the arguments into one task.
//
// There are no flags. The task is the whole command line - every argument after
// the program name, joined with single spaces - so `jagent fix the failing
// tests` and `jagent "fix the failing tests"` ask the same thing. That is
// deliberate: the harness is driven from a shell, and a shell splits prose into
// words, so reading only the first argument sent the single word "fix" to the
// model. Extensions/Args is the way in if flags are ever added.

// Prints the usage text and its environment reference, and reports whether the
// run should stop because no task was given.
print_usage :: () -> bool {
    if get_command_line_arguments().count >= 2 return false;

    print("usage: jagent \"task words ...\"   (every argument is the task)\n");
    print("\n");
    print("environment:\n");
    print("  JAGENT_API_BASE  api base url  (default https://api.openai.com/v1)\n");
    print("  JAGENT_API_KEY   api key       (optional)\n");
    print("  JAGENT_MODEL     model name    (default gpt-4o-mini)\n");
    print("  JAGENT_STREAM    \"0\" turns streaming off (default: on)\n");
    print("  JAGENT_MAX_TURNS    max model round trips per task  (default %)\n", MAX_TURNS);
    print("  JAGENT_TIMEOUT_MS   per-command timeout in ms       (default %)\n", BASH_TIMEOUT_MS);
    print("  JAGENT_MAX_REPEATS  identical commands in a row before refusal (default %)\n", MAX_REPEATS);
    print("  JAGENT_THINKING   thinking effort: off/low/high/xhigh (default off)\n");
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
