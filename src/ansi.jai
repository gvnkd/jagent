// The terminal styles the transcript uses.
//
// Thinking is shown dimmed; answers in the terminal's default color. Bash
// command lines get green commands, yellow flags, cyan strings, blue
// operators. Colors are only ever emitted when stdout is a terminal
// (stdout_is_tty in src/tty.jai); the model always receives the plain command.
ANSI_RESET    :: "\x1b[0m";
ANSI_THINKING :: "\x1b[90m";
ANSI_COMMAND  :: "\x1b[1;32m"; // bold green: the program being run
ANSI_FLAG     :: "\x1b[33m";   // yellow: arguments starting with "-"
ANSI_STRING   :: "\x1b[36m";   // cyan: single/double-quoted strings
ANSI_OPERATOR :: "\x1b[34m";   // blue: shell operators like &&, |, >, ;
ANSI_VARIABLE :: "\x1b[35m";    // magenta: $name variables
ANSI_COMMENT  :: "\x1b[90m";    // grey: # comments
