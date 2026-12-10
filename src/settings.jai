// Where the run gets its settings: the environment.
//
// Everything configurable is read here, once, at startup, into the globals
// src/config.jai declares - which is why the rest of the harness never touches
// the environment itself. The defaults are the compile-time constants; an
// invalid value warns and falls back rather than failing the run, so a typo in
// one knob cannot make the harness unusable.

// The endpoint settings: base URL, key and model, each with its default.
endpoint :: struct {
    base: string;
    key: string;
    model: string;
    streaming: bool;
}

read_endpoint :: () -> endpoint {
    config: endpoint;

    config.base = environment_variable("JAGENT_API_BASE");
    if config.base.count == 0 config.base = "https://api.openai.com/v1";

    config.key = environment_variable("JAGENT_API_KEY");

    config.model = environment_variable("JAGENT_MODEL");
    if config.model.count == 0 config.model = "gpt-4o-mini";

    // Streaming is on unless JAGENT_STREAM says otherwise; endpoints that do
    // not speak SSE keep working through the one-JSON-document path.
    config.streaming = environment_variable("JAGENT_STREAM") != "0";

    return config;
}

// Reads the runtime knobs into the globals in src/config.jai. Called once,
// before the first request.
read_knobs :: () {
    // Compile-time defaults, overridable per run.
    max_turns = env_positive_int("JAGENT_MAX_TURNS", MAX_TURNS);
    bash_timeout_ms = env_positive_int("JAGENT_TIMEOUT_MS", BASH_TIMEOUT_MS);
    max_repeats = env_positive_int("JAGENT_MAX_REPEATS", MAX_REPEATS);
    pending_notification_lines = env_positive_int("JAGENT_PENDING_LINES", PENDING_NOTIFICATION_LINES);

    // The output budget: like the other knobs it wants a positive integer,
    // but 0 is meaningful here - "do not send max_tokens at all".
    tokens := environment_variable("JAGENT_MAX_TOKENS");
    if tokens.count == 0 {
        max_tokens = MAX_TOKENS;
    } else {
        value, ok, _ := string_to_int(tokens, 10, int);
        if !ok || value < 0 {
            print("warning: JAGENT_MAX_TOKENS=\"%\" is not a non-negative integer; using default %\n", tokens, MAX_TOKENS);
            max_tokens = MAX_TOKENS;
        } else {
            max_tokens = value;
        }
    }
    thinking = thinking_effort(environment_variable("JAGENT_THINKING"));

    read_cwd();
}

// The directory the bash tool runs its commands in: JAGENT_CWD when it is set,
// otherwise the directory jagent was started in, so relative paths in a command
// mean what they would mean in a shell opened here. get_working_directory hands
// back an empty string when the system cannot give the directory (deleted out
// from under the program), which leaves `cwd` empty and the children inheriting
// jagent's own - a missing directory cannot break the run.
read_cwd :: () {
    cwd = environment_variable("JAGENT_CWD");
    if cwd.count > 0 return;

    directory := get_working_directory();
    if directory.count > 0 cwd = directory;
}
