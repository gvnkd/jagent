// The conversation, as JSON: the chat-completions request body.
//
// Everything here is serialization - turning [..] Message into the document
// the endpoint expects, and declaring the tools it may call. Nothing in
// this file knows about HTTP or about the agent loop; src/chat.jai posts
// whatever string comes out of build_request.


// A member of an object, or null. Unlike json_get this survives a null object.
json_member :: (object: *Json_Value, key: string) -> *Json_Value {
    if object == null return null;
    return json_get(object, key);
}

// The text of a string value, copied so the document can be freed. "" for
// anything else.
json_text :: (value: *Json_Value) -> string {
    if value == null || value.kind != .STRING return "";

    text, ok := json_as_string(value);
    if !ok return "";

    return copy_string(text);
}

json_of_message :: (m: Message) -> Json_Value {
    value := json_object();
    json_set(*value, "role", json_string(m.role));
    json_set(*value, "content", json_string(m.content));

    if m.tool_calls.count > 0 {
        calls := json_array();

        for m.tool_calls {
            call := json_object();
            json_set(*call, "id", json_string(it.id));
            json_set(*call, "type", json_string("function"));

            function := json_object();
            // The call's own tool, or bash for a call that predates the name
            // field - a history written by an older run replays unchanged.
            name := it.name;
            if name.count == 0 name = "bash";
            json_set(*function, "name", json_string(name));

            // The arguments of a function call are themselves a JSON string.
            // Each argument goes back only when the call set it, so a history
            // written by an older run replays unchanged.
            arguments := json_object();
            if it.name == "ask_user" {
                json_set(*arguments, "questions", json_string(it.questions));
            } else if it.name == "list_shells" {
                // No arguments.
            } else {
                if it.title.count > 0 json_set(*arguments, "title", json_string(it.title));
                json_set(*arguments, "command", json_string(it.command));
                if it.cwd.count > 0 json_set(*arguments, "cwd", json_string(it.cwd));
                if it.sync json_set(*arguments, "sync", json_bool(true));
            }
            json_set(*function, "arguments", json_string(to_json(arguments)));
            free_json(*arguments);

            json_set(*call, "function", function);
            json_push(*calls, call);
        }

        json_set(*value, "tool_calls", calls);
    }

    // Tool turns must point back at the call they answer, or the API
    // rejects the request with "tool_call_id is not found".
    if m.tool_call_id.count > 0 {
        json_set(*value, "tool_call_id", json_string(m.tool_call_id));
    }

    return value;
}

// The JSON boolean of a value, or false for anything else (including "absent").
//
// A model that was shown a string-typed "sync" property sends "true" as a
// string; accept that spelling too, or the flag silently never sets and
// every call runs detached - the schema below declares the boolean type,
// but not every caller reads it.
json_flag :: (value: *Json_Value) -> bool {
    if value == null return false;
    flag, ok := json_as_bool(value);
    if ok return flag;

    text, is_text := json_as_string(value);
    return is_text && text == "true";
}

// One string property of the tool's argument object, as the API wants it: a
// type, and the description the model reads when it decides whether to fill it
// in. `command` and `cwd` are plain strings.
json_string_property :: (description: string) -> Json_Value {
    property := json_object();
    json_set(*property, "type", json_string("string"));
    json_set(*property, "description", json_string(description));
    return property;
}

// The boolean sibling of json_string_property, for the "sync" flag: a model
// told the property is a string answers with one ("sync": "true"), which the
// parser then cannot read as a flag.
json_bool_property :: (description: string) -> Json_Value {
    property := json_object();
    json_set(*property, "type", json_string("boolean"));
    json_set(*property, "description", json_string(description));
    return property;
}

// The tools, as the API's `tools` array: the function schemas the model reads
// before it decides what to call - bash, and ask_user (src/ask.jai). It is worth more than it looks - the model
// never sees this program, so this text plus SYSTEM_PROMPT is the whole of what
// it knows about where its commands run, how big the answers are and what it
// must not do. `cwd` is filled in at run time (src/config.jai) so the model is
// told the directory its commands start in, not a placeholder.
tools_json :: () -> Json_Value {
    tools := json_array();

    bash := json_object();
    json_set(*bash, "type", json_string("function"));

    function := json_object();
    json_set(*function, "name", json_string("bash"));
    // The text below is the model's whole idea of what this tool does and where
    // it does it: the model cannot see the program, so anything left unsaid here
    // is left to be guessed. It is built with a String_Builder rather than
    // `+`: Jai has no `+` for two string literals, and one long line per idea
    // reads worse than the sentences do here. The three `%` come from the
    // runtime knobs, because a description that lies about the directory, the
    // output budget or the timeout is worse than a short one.
    description: String_Builder;
    append(*description, "Runs one command through /bin/sh -c and returns its exit code, stdout and stderr as one text report. Every call must carry a short \"title\" naming what the command or background shell is for (for example \"build project\" or \"run tests\"); async shells are listed and reported by this title and their pid. ");
    append(*description, tprint("The command starts in the working directory %; relative paths are resolved against it.", cwd));
    append(*description, " Every call is a fresh shell: cd, exported variables and background jobs do not carry over to the next call, so send one command or one pipeline per call and give absolute paths when in doubt. ");
    append(*description, "By default a call is asynchronous: it starts the command in the background and returns at once - the tool result only says it started, there is no timeout, and when the command finishes the harness prints a notification at the start of the next turn; the output is in /tmp/jagent-async-<pid>-<n>.log. ");
    append(*description, tprint("Set \"sync\": true to run the command to the end inside the call instead: stdin is closed, a command that reads it sees end of file; output is cut to the first % bytes; the command is killed after % ms.", MAX_OUTPUT, bash_timeout_ms));
    append(*description, " Nothing is sandboxed - the commands run with your own user's rights. ");
    append(*description, "Ask for the same command again only if the machine changed since last time: consecutive identical calls are reported back, and repeating one past the limit is refused.");
    json_set(*function, "description", json_string(builder_to_string(*description)));

    parameters := json_object();
    json_set(*parameters, "type", json_string("object"));

    properties := json_object();
    json_set(*properties, "title", json_string_property(
        "Required: a short human-readable name for this command or background shell, e.g. \"run tests\" or \"dev server\". Async shells are listed by this title and their pid."
    ));
    json_set(*properties, "command", json_string_property(
        "The shell command to run, e.g. \"git status --short\" or \"ls src | wc -l\". One command or one pipeline: it is the only thing the call runs."
    ));
    json_set(*properties, "cwd", json_string_property(
        "Optional: the directory this one command runs in, instead of the working directory named in the description above. Absolute path; the command does not run at all if the directory does not exist."
    ));
    json_set(*properties, "sync", json_bool_property(
        "Optional: true runs the command to the end inside this call and returns its exit code, stdout and stderr as one report. Use it only when the result is needed right now. The default is asynchronous: the command starts in the background and returns at once - the tool result only says it started, there is no timeout, and when it finishes the harness prints a notification at the start of the agent's next turn (that line is the only 'it is done' signal); the output is in /tmp/jagent-async-<pid>-<n>.log."
    ));
    // `command` and `title` are required; `cwd` and `sync` are optional
    // overrides, and a schema that lists them as required would force every
    // call to carry them.
    required := json_array();
    json_push(*required, json_string("command"));
    json_push(*required, json_string("title"));
    json_set(*parameters, "properties", properties);
    json_set(*parameters, "required", required);

    json_set(*function, "parameters", parameters);
    json_set(*bash, "function", function);
    json_push(*tools, bash);

    // The second tool: list_shells, the running async commands.
    shells := json_object();
    json_set(*shells, "type", json_string("function"));

    shells_function := json_object();
    json_set(*shells_function, "name", json_string("list_shells"));
    json_set(*shells_function, "description", json_string(
        "Lists the asynchronous bash commands that are still running, with their titles, pids, elapsed time and log files. Takes no arguments. Use it to check what is running in the background before starting more work or killing a process with bash."
    ));
    shells_parameters := json_object();
    json_set(*shells_parameters, "type", json_string("object"));
    json_set(*shells_parameters, "properties", json_object());
    json_set(*shells_function, "parameters", shells_parameters);
    json_set(*shells, "function", shells_function);
    json_push(*tools, shells);

    // The third tool: ask_user, the questionnaire. Its schema is one JSON
    // string property ("questions") holding a schema inside a schema - pages
    // of questions - because the tools array has to stay valid for every
    // endpoint, and the document is where the model puts the real structure.
    ask := json_object();
    json_set(*ask, "type", json_string("function"));

    ask_function := json_object();
    json_set(*ask_function, "name", json_string("ask_user"));
    ask_description: String_Builder;
    append(*ask_description, "Asks the user questions on their terminal and returns their answers as one text report. ");
    append(*ask_description, "Use it when the task is ambiguous and a wrong guess wastes work: ask instead of assuming. ");
    append(*ask_description, "The questionnaire has multiple pages; every page is a list of questions, and the last page is a summary with a submit button the user presses. ");
    append(*ask_description, "Question kinds: \"single\" (pick one option), \"multi\" (toggle any options), \"text\" (free text). The user picks options with the number keys, toggles with Space, types text, and walks the pages with the arrow keys and Enter. ");
    append(*ask_description, "The \"questions\" argument is one JSON string: { \"pages\": [ { \"title\": string, \"questions\": [ { \"prompt\": string, \"kind\": \"single|multi|text\", \"options\": [string], \"default\": int } ] } ] }. ");
    append(*ask_description, "Keep it short: one to four questions per page, options brief. The tool result is one line per answer; a skipped question comes back as \"no answer\". If the user has no terminal, the report says so - do not ask again, decide yourself and say what you assumed.");
    json_set(*ask_function, "description", json_string(builder_to_string(*ask_description)));

    ask_parameters := json_object();
    json_set(*ask_parameters, "type", json_string("object"));
    ask_properties := json_object();
    json_set(*ask_properties, "questions", json_string_property(
        "The questionnaire as one JSON string: pages of questions, each with a prompt, a kind (\"single\", \"multi\" or \"text\"), and for the choice kinds an options array. See the description for the shape."
    ));
    json_set(*ask_parameters, "properties", ask_properties);
    ask_required := json_array();
    json_push(*ask_required, json_string("questions"));
    json_set(*ask_parameters, "required", ask_required);
    json_set(*ask_function, "parameters", ask_parameters);
    json_set(*ask, "function", ask_function);
    json_push(*tools, ask);

    return tools;
}

// Validates the JAGENT_THINKING value against the supported efforts. A model
// selects its reasoning effort with a body field ({"reasoning_effort": "low", ...}).
// "none" (the default) explicitly turns reasoning off - omitting the field would
// leave reasoning ON by default on reasoning models. "off" is kept as an alias
// for "none"; "omit" sends no reasoning_effort at all for endpoints that reject
// unknown parameters.
thinking_effort :: (value: string) -> string {
    if value.count == 0 return THINKING;
    if value == "off" return "none";
    if value == "none" || value == "minimal" || value == "low" || value == "medium" ||
       value == "high" || value == "xhigh" || value == "default" || value == "omit" {
        return value;
    }
    print("warning: JAGENT_THINKING=\"%\" is not a known effort (none, minimal, low, medium, high, xhigh, default, omit); using %\n", value, THINKING);
    return THINKING;
}

build_request :: (model: string, messages: [] Message, stream: bool) -> string {
    request := json_object();
    json_set(*request, "model", json_string(model));

    list := json_array();
    for messages json_push(*list, json_of_message(it));
    json_set(*request, "messages", list);

    json_set(*request, "tools", tools_json());
    json_set(*request, "tool_choice", json_string("auto"));
    if stream json_set(*request, "stream", json_bool(true));

    // The reasoning effort: "none" (the default) disables thinking on reasoning
    // models; "omit" leaves the parameter out entirely.
    if thinking != "omit" json_set(*request, "reasoning_effort", json_string(thinking));

    // The output token budget: a reasoning model can think for tens of
    // thousands of tokens before it answers, so the default is the maximum
    // the reference variant declares (65536). 0 leaves the cap to the
    // endpoint's own default.
    if max_tokens > 0 json_set(*request, "max_tokens", json_int(max_tokens));

    text := to_json(request);
    free_json(*request);

    return text;
}
