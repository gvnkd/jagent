// Loop detection.
//
// A model can get stuck: it asks for the same command again, reads the same
// result, and asks once more. Nothing else in the harness stops that, and with
// MAX_TURNS at 100 it would spend the whole budget that way. Every bash command
// is therefore compared against the ones that already ran in this task; the
// nth identical call is reported back to the model, and once the max_repeats
// (default 3) identical calls have all run the loop is broken.
//
// The bookkeeping is an array of the commands seen, in order, rather than a
// hash table: a task runs a few dozen commands at most, and comparing the
command_history: [..] string;

// How many times `command` has already been asked for, this task.
command_repeats :: (command: string) -> int {
    count := 0;
    for previous: command_history if previous == command count += 1;
    return count;
}

// Remembers that `command` ran, for command_repeats to count.
command_remember :: (command: string) {
    array_add(*command_history, copy_string(command));
}
