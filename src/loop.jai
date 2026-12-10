// Loop detection.
//
// A model can get stuck: it asks for the same command again, reads the same
// result, and asks once more. Nothing else in the harness stops that, and with
// MAX_TURNS at 100 it would spend the whole budget that way. Every bash call is
// therefore compared against the ones that already ran in this task; the nth
// identical call is reported back to the model, and once the max_repeats
// (default 3) identical calls have all run the loop is broken.
//
// "Identical" means the same command in the same directory (command_key): a
// command run from two different cwds asks two different questions.
//
// The bookkeeping is an array of the commands seen, in order, rather than a
// hash table: a task runs a few dozen commands at most, and comparing a few
// dozen strings costs nothing. Each entry is a command_key.
command_history: [..] string;

// What two calls are compared by: the command, and the directory it ran in.
// `pwd` from two directories is two questions, so a call that names a cwd must
// not be counted as a repeat of the same command elsewhere. Calls that name no
// directory - every call a model makes without the optional argument - key on
// the command alone, so loop detection is exactly what it was before.
command_key :: (call: Tool_Call) -> string {
    // An ask_user call has no command; the questions document is what it
    // asks, so that is what repeats are measured by.
    if call.name == "ask_user" return tprint("(ask_user) %", call.questions);
    if call.cwd.count == 0 return call.command;
    return tprint("(cd %) %", call.cwd, call.command);
}

// How many times `what` - a command_key - has already been asked for, this task.
command_repeats :: (what: string) -> int {
    count := 0;
    for previous: command_history if previous == what count += 1;
    return count;
}

// Remembers that `what` ran, for command_repeats to count.
command_remember :: (what: string) {
    array_add(*command_history, copy_string(what));
}
