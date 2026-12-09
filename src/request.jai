// The conversation, as JSON: the chat-completions request body.
//
// Everything here is serialization - turning [..] Message into the document
// the endpoint expects, and declaring the one tool it may call. Nothing in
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
            json_set(*function, "name", json_string("bash"));

            // The arguments of a function call are themselves a JSON string.
            arguments := json_object();
            json_set(*arguments, "command", json_string(it.command));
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

tools_json :: () -> Json_Value {
    tools := json_array();

    bash := json_object();
    json_set(*bash, "type", json_string("function"));

    function := json_object();
    json_set(*function, "name", json_string("bash"));
    json_set(*function, "description", json_string("Run a bash command and return its output and exit code."));

    parameters := json_object();
    json_set(*parameters, "type", json_string("object"));

    properties := json_object();
    command := json_object();
    json_set(*command, "type", json_string("string"));
    json_set(*command, "description", json_string("The command to run."));
    json_set(*properties, "command", command);

    required := json_array();
    json_push(*required, json_string("command"));
    json_set(*parameters, "required", required);
    json_set(*parameters, "properties", properties);

    json_set(*function, "parameters", parameters);
    json_set(*bash, "function", function);
    json_push(*tools, bash);

    return tools;
}

// Validates the JAGENT_THINKING value against the supported efforts. A model
// variant selects its reasoning effort with a body override ({"reasoning_effort":
// "high", ...}); jagent has one effort knob instead of a variant table, and
// "off" means the parameter is not sent at all, which keeps endpoints that
// reject unknown parameters working.
thinking_effort :: (value: string) -> string {
    if value.count == 0 return "off";  // unset: send nothing, do not warn
    if value == "off" || value == "low" || value == "high" || value == "xhigh" || value == "minimal" {
        return value;
    }
    print("warning: JAGENT_THINKING=\"%\" is not a known effort (off, low, high, xhigh); using off\n", value);
    return "off";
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

    // The thinking effort, as the reasoning models take it. "off" (the
    // default) leaves the parameter out entirely.
    if thinking != "off" json_set(*request, "reasoning_effort", json_string(thinking));

    // The output token budget: a reasoning model can think for tens of
    // thousands of tokens before it answers, so the default is the maximum
    // the reference variant declares (65536). 0 leaves the cap to the
    // endpoint's own default.
    if max_tokens > 0 json_set(*request, "max_tokens", json_int(max_tokens));

    text := to_json(request);
    free_json(*request);

    return text;
}
