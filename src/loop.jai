// Loop detection.
//
// A model can get stuck: it asks for the same command again, reads the same
// result, and asks once more. Nothing else in the harness stops that, and with
// MAX_TURNS at 100 it would spend the whole budget that way. Consecutive
// identical bash calls are counted: the nth call in a row is reported back to
// the model, and once max_repeats (default 3) identical calls in a row have
// run, further identical calls are refused - with a tool result telling the
// model not to repeat the command, without ending the session.
//
// "Identical" means the same command in the same directory (command_key): a
// command run from two different cwds asks two different questions. The count
// is a streak of consecutive runs: as soon as a different command runs, the
// counter resets, because whatever ran in between may have changed the machine.

// The command key of the most recent call that ran, how many times in a row
// it has run, and the output of its last synchronous run (to tell the model
// honestly whether the output actually stayed the same).
last_command_key: string;
consecutive_repeats: int;
last_command_output: string;

// What two calls are compared by: the command, and the directory it ran in.
// `pwd` from two directories is two questions, so a call that names a cwd must
// not be counted as a repeat of the same command elsewhere. Calls that name no
// directory - every call a model makes without the optional argument - key on
// the command alone. An ask_user call keys on its questions document instead.
command_key :: (call: Tool_Call) -> string {
    if call.name == "ask_user" return tprint("(ask_user) %", call.questions);
    if call.name == "list_shells" return "(list_shells)";
    if call.cwd.count == 0 return call.command;
    return tprint("(cd %) %", call.cwd, call.command);
}

// How many times `what` - a command_key - has already been run in the current
// unbroken streak of identical calls.
command_repeats :: (what: string) -> int {
    if what != last_command_key return 0;
    return consecutive_repeats;
}

// Whether the last run of `what` produced exactly `output`. Only synchronous
// runs record an output: an async call's result is a launch receipt carrying a
// fresh pid and log path every time, not the command's output.
command_same_output :: (what: string, output: string) -> bool {
    if what != last_command_key || consecutive_repeats == 0 return false;
    return last_command_output == output;
}

// Remembers that `what` ran. A call with a different key resets the streak;
// a call with the same key extends it. `output` is the raw tool result before
// any repeat note was prepended.
command_remember :: (what: string, output: string, sync: bool) {
    if what == last_command_key {
        consecutive_repeats += 1;
    } else {
        last_command_key = copy_string(what);
        consecutive_repeats = 1;
    }
    if sync {
        last_command_output = copy_string(output);
    } else {
        last_command_output = "";
    }
}
