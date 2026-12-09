/*
    jagent - a minimal agent harness in Jai.

    One model, one tool: bash. The model gets a task, may call the bash tool
    any number of times, and answers when it is done. It speaks the OpenAI
    chat-completions protocol, so any compatible endpoint works (OpenAI,
    OpenRouter, Ollama, vLLM, LM Studio, ...).

    Usage:
        jagent "your task here"

    Environment:
        JAGENT_API_BASE   API base URL   (default https://api.openai.com/v1)
        JAGENT_API_KEY    API key        (optional, sent as a Bearer token)
        JAGENT_MODEL      model name     (default gpt-4o-mini)

    This is a teaching harness, not a production one: no streaming, no retry
    logic, no sandboxing beyond the timeout, and the conversation lives in one
    process that frees almost nothing (the OS collects at exit).
*/

MAX_TURNS :: 10;            // model round trips one task may take
BASH_TIMEOUT_MS :: 30_000;  // how long one command may run
MAX_OUTPUT :: 16_000;       // bytes of command output handed back to the model

Tool_Call :: struct {
    id: string;      // the call's id, echoed back in the tool result
    command: string; // the bash command to run
}

// One turn of the conversation. An assistant turn may carry tool calls; a
// tool turn points back at one call by id.
Message :: struct {
    role: string;
    content: string;
    tool_calls: [..] Tool_Call; // assistant turns only
    tool_call_id: string;       // tool turns only
}

SYSTEM_PROMPT :: "You are a coding agent working in a terminal.\nYou have one tool: bash. Use it to inspect the machine and carry out the task step by step.\nWhen the task is done, answer with a short summary and no tool calls.\n";

// --- the one tool ----------------------------------------------------------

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

run_bash :: (command: string) -> string {
    result, out, err, timed_out := run_command(
        "/bin/sh", "-c", command,
        capture_and_return_output = true,
        timeout_ms = BASH_TIMEOUT_MS
    );
    defer free(out);
    defer free(err);

    builder: String_Builder;
    budget: s64 = MAX_OUTPUT;

    if timed_out {
        append(*builder, tprint("error: the command timed out after % ms\n", BASH_TIMEOUT_MS));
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

// --- the conversation, as JSON ---------------------------------------------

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

build_request :: (model: string, messages: [] Message) -> string {
    request := json_object();
    json_set(*request, "model", json_string(model));

    list := json_array();
    for messages json_push(*list, json_of_message(it));
    json_set(*request, "messages", list);

    json_set(*request, "tools", tools_json());
    json_set(*request, "tool_choice", json_string("auto"));

    text := to_json(request);
    free_json(*request);

    return text;
}

// --- the model --------------------------------------------------------------

chat_completion :: (base: string, key: string, body: string) -> (text: string, error_message: string) {
    client: Client;
    client.base_url = base;
    client.timeout = 120_000;

    headers: [..] Header_Field;
    array_add(*headers, Header_Field.{ name = "Content-Type", value = "application/json" });
    if key.count > 0 array_add(*headers, Header_Field.{ name = "Authorization", value = tprint("Bearer %", key) });

    response, error := send(*client, .{
        method = .POST,
        url = "/chat/completions",
        headers = headers,
        body = bytes_of(body),
    });
    defer close(*response);

    if error.kind != .NONE return "", sprint("the request failed: %", error_text(error));

    if response.status != 200 {
        text, _ := read_text(*response); // the API's complaint, when it has one
        result := sprint("the API answered %: %", response.status, text);
        free(text);
        return "", result;
    }

    text, read_error := read_text(*response);

    if read_error.kind != .NONE {
        free(text);
        return "", sprint("could not read the response: %", error_text(read_error));
    }

    return text, "";
}

// The assistant's turn out of a chat-completions reply: its text and, when it
// asked for one, the single bash call.
parse_assistant :: (text: string) -> (ok: bool, message: Message, error_message: string) {
    doc, error := from_json(Json_Value, text);

    if error.kind != .NONE {
        problem := sprint("the API's reply is not valid JSON: %", error.message);
        free_json(*error);
        return false, .{}, problem;
    }
    defer free_json(*doc);

    choices := json_member(*doc, "choices");

    if choices == null || json_count(choices) == 0 {
        return false, .{}, copy_string("the API's reply has no choices");
    }

    message := json_member(json_at(choices, 0), "message");

    if message == null {
        return false, .{}, copy_string("the API's reply has no message");
    }

    result: Message;
    result.role = "assistant";
    result.content = json_text(json_member(message, "content"));

    calls := json_member(message, "tool_calls");

    if calls != null && calls.kind == .ARRAY {
        for i: 0..calls.items.count - 1 {
            call_value := json_at(calls, i);
            if call_value == null continue;

            call: Tool_Call;
            call.id = json_text(json_member(call_value, "id"));

            function := json_member(call_value, "function");
            name := json_text(json_member(function, "name"));

            if name != "bash" {
                return false, .{}, sprint("the model asked for the tool '%', but the only tool is bash", name);
            }

            arguments := json_text(json_member(function, "arguments"));
            args, args_error := from_json(Json_Value, arguments);

            if args_error.kind == .NONE {
                call.command = json_text(json_member(*args, "command"));
                free_json(*args);
            }

            if call.command.count == 0 {
                return false, .{}, copy_string("the bash call carried no command");
            }

            array_add(*result.tool_calls, call);
        }
    }

    return true, result, "";
}

// --- main -------------------------------------------------------------------

main :: () {
    args := get_command_line_arguments();

    if args.count < 2 {
        print("usage: jagent \"task\"\n");
        print("\n");
        print("environment:\n");
        print("  JAGENT_API_BASE  api base url  (default https://api.openai.com/v1)\n");
        print("  JAGENT_API_KEY   api key       (optional)\n");
        print("  JAGENT_MODEL     model name    (default gpt-4o-mini)\n");
        return;
    }

    task := args[1];

    base := environment_variable("JAGENT_API_BASE");
    if base.count == 0 base = "https://api.openai.com/v1";

    key := environment_variable("JAGENT_API_KEY");

    model := environment_variable("JAGENT_MODEL");
    if model.count == 0 model = "gpt-4o-mini";

    messages: [..] Message;
    array_add(*messages, Message.{ role = "system", content = SYSTEM_PROMPT });
    array_add(*messages, Message.{ role = "user", content = task });

    for turn: 0..MAX_TURNS - 1 {
        body := build_request(model, messages);
        text, error_message := chat_completion(base, key, body);
        free(body);

        if error_message.count > 0 {
            print("%\n", error_message);
            free(error_message);
            return;
        }

        ok, assistant, parse_error := parse_assistant(text);
        free(text);

        if !ok {
            print("%\n", parse_error);
            free(parse_error);
            return;
        }

        if assistant.tool_calls.count == 0 {
            print("%\n", assistant.content);
            return;
        }

        array_add(*messages, assistant);

        for assistant.tool_calls {
            print("[bash] %\n", it.command);

            output := run_bash(it.command);

            array_add(*messages, Message.{
                role = "tool",
                content = output,
                tool_call_id = it.id,
            });
        }
    }

    print("stopped after % turns without a final answer\n", MAX_TURNS);
}

#import "Basic";
#import "Process";
#import "Extensions/Json";
#import "Extensions/Http";
#import "Extensions/Environment";
