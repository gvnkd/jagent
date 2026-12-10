// Compile-time defaults and the runtime knobs they seed.
//
// The constants are what the harness uses when the environment says nothing;
// `main` reads the JAGENT_* variables into the mutable globals below at
// startup (see the `env_positive_int` reader here and the parse block in
// `main`). Everything else in the harness reads the globals, never the
// constants, so an override reaches every module without being threaded
// through.

MAX_TURNS :: 100;           // default model round trips one task may take (JAGENT_MAX_TURNS overrides)
BASH_TIMEOUT_MS :: 30_000;  // default per-command timeout, ms (JAGENT_TIMEOUT_MS overrides)
MAX_OUTPUT :: 16_000;       // bytes of command output handed back to the model
MAX_REPEATS :: 3;           // identical commands in a row allowed before repeats are refused
MAX_TOKENS :: 65_536;       // output token budget sent to the API (0 omits max_tokens)
THINKING :: "none";         // reasoning effort sent as "reasoning_effort" ("none" disables reasoning; "omit" sends nothing)
PENDING_NOTIFICATION_LINES :: 4; // async-command notifications kept per turn (JAGENT_PENDING_LINES overrides)

// Runtime-configurable knobs. main parses JAGENT_MAX_TURNS / JAGENT_TIMEOUT_MS
// / JAGENT_MAX_REPEATS into these at startup; the constants above are the defaults.
max_turns: int = MAX_TURNS;
bash_timeout_ms: int = BASH_TIMEOUT_MS;
max_repeats: int = MAX_REPEATS;
max_tokens: int = MAX_TOKENS;   // output token budget (JAGENT_MAX_TOKENS overrides)
thinking: string = THINKING;    // reasoning effort (JAGENT_THINKING overrides)
pending_notification_lines: int = PENDING_NOTIFICATION_LINES; // async notices kept per turn (JAGENT_PENDING_LINES overrides)

// The working directory every bash command starts in: wherever jagent itself was
// started, read at startup by read_cwd (src/settings.jai) and handed to
// run_command as the child's current directory (src/tool.jai). Empty means the
// child is never chdir-ed and simply inherits jagent's own directory - what the
// stdlib does with an empty `working_directory` - so an unknown directory leaves
// the harness working exactly as it did before, never guessing.
cwd: string;

// Reads a positive decimal integer from an environment variable; invalid or
// absent values fall back to the default (with a warning for invalid ones).
env_positive_int :: (name: string, default: int) -> int {
    text := environment_variable(name);
    if text.count == 0 return default;
    value, ok, _ := string_to_int(text, 10, int);
    if !ok || value <= 0 {
        print("warning: %=\"%\" is not a positive integer; using default %\n", name, text, default);
        return default;
    }
    return value;
}
