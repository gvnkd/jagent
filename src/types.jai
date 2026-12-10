// The two structures the whole harness passes around: one tool call and one
// conversation turn.
//
// Both are plain data with no behaviour, and they are the currency of every
// other module: `chat` parses them out of the API's reply, `json` writes them
// back into the request, `tool` runs the command a call names and `ask` runs
// the questionnaire it carries, and `agent` collects the turns.
Tool_Call :: struct {
    id: string;        // the call's id, echoed back in the tool result
    name: string;      // which tool it is: "bash", "list_shells" or "ask_user"; "" replays as bash
    title: string;     // short name for this command/shell (bash calls, required)
    command: string;   // the bash command to run (bash calls)
    cwd: string;       // the directory this one command runs in; "" means the default
    sync: bool;        // true: run to the end inside this call; the default is async (detached)
    questions: string; // the questions document, one JSON string (ask_user calls)
}

// One turn of the conversation. An assistant turn may carry tool calls; a
// tool turn points back at one call by id.
Message :: struct {
    role: string;
    content: string;
    tool_calls: [..] Tool_Call; // assistant turns only
    tool_call_id: string;       // tool turns only
}
