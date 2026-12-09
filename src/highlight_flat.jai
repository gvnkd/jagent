// Coloring a bash command line: the flat scan, the fallback path.
//
// `highlight_bash` (src/highlight.jai) tries the syntax tree in
// src/highlight_ast.jai first and only comes here for commands that grammar
// does not parse - heredocs ("<<EOF"), "case", "((...))". Being the floor, it
// colors a command however exotic, which is why it is kept now that the tree
// exists.
//
// Colors a bash command line for the terminal, the way a syntax highlighter
// would: words that open a command are bold green, words that look like
// options are yellow, quoted spans cyan, shell operators blue. Only the
// terminal display is colored; the model always receives the plain command.
//
// The tokenizer is deliberately naive - it knows nothing about variables,
// command substitution or subshells beyond "an unmatched quote swallows
// everything" - which is plenty for showing the model's commands at a glance.
sh_word_char :: (c: u8) -> bool {
    return is_alnum(c) || c == #char "_" || c == #char "-" || c == #char "." || c == #char "/" || c == #char ":" || c == #char "+" || c == #char "@";
}

// Whether an operator run introduces a new command (&&, ||, ;, |, |&, grouping)
// as opposed to redirecting into a word (>, <, >>, 2>&1, ...).
sh_op_is_separator :: (op: string) -> bool {
    if op.count == 0 return false;
    if op == "&&" || op == "||" || op == ";" return true;
    if op == "|" || op == "|&" return true;
    if op == "(" || op == "{" return true;
    return false;
}

// Whether a word looks like a flag: it starts with "-".
sh_is_flag :: (word: string) -> bool {
    return word.count > 0 && word.data[0] == #char "-";
}

// Emits one word of a command line: a flag is yellow, the command of a
// segment is bold green, anything else stays plain.
sh_flush_word :: (builder: *String_Builder, word: string, is_command: bool, color: bool) {
    is_flag := sh_is_flag(word);
    if color && is_flag {
        append(builder, ANSI_FLAG);
    }
    if color && is_command && !is_flag {
        append(builder, ANSI_COMMAND);
    }
    append(builder, word);
    if color && (is_flag || (is_command && !is_flag)) {
        append(builder, ANSI_RESET);
    }
}

// Emits a span (a quoted string or an operator run) wrapped in its style.
sh_flush_span :: (builder: *String_Builder, span: string, style: string, color: bool) {
    if color {
        append(builder, style);
        append(builder, span);
        append(builder, ANSI_RESET);
    } else {
        append(builder, span);
    }
}

highlight_bash_flat :: (command: string, color: bool) -> string {
    builder: String_Builder;
    word_start: s64 = -1;
    expect_command: bool = true; // the start of the line runs a program
    flags_pending: s64 = 0;      // how many words the last flag still consumes as values (-C, -o, ...)
    i: s64 = 0;
    while i < command.count {
        c := command.data[i];

        if is_space(c) {
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                // A flag consumes the next word as its value; the word after
                // that can be the command again ("git -C dir status").
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            append(*builder, c);
            i += 1;
        }
        else if c == #char "\"" || c == #char "'" {
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            end := i + 1;
            while end < command.count && command.data[end] != c end += 1;
            if end < command.count end += 1; // include the closing quote; an unterminated one runs to the end of the line
            sh_flush_span(*builder, slice(command, i, end - i), ANSI_STRING, color);
            i = end;
        }
        else if sh_word_char(c) {
            if word_start < 0 {
                word_start = i;
            }
            i += 1;
        }
        else {
            // Operators (&&, |, >, ;, ...) and stray punctuation: colored as a
            // run, so ">>" or "2>&1" stays one piece.
            if word_start >= 0 {
                word := slice(command, word_start, i - word_start);
                sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
                if sh_is_flag(word) {
                    flags_pending = 1;
                } else if flags_pending > 0 {
                    flags_pending -= 1;
                }
                expect_command = false;
                word_start = -1;
            }
            end := i;
            while end < command.count && !sh_word_char(command.data[end]) && !is_space(command.data[end]) end += 1;
            op := slice(command, i, end - i);
            sh_flush_span(*builder, op, ANSI_OPERATOR, color);
            expect_command = sh_op_is_separator(op);
            flags_pending = 0;
            i = end;
        }
    }

    if word_start >= 0 {
        word := slice(command, word_start, command.count - word_start);
        sh_flush_word(*builder, word, expect_command && flags_pending == 0, color);
    }
    // No trailing ANSI_RESET here: every styled word and span already closed
    // its own escape, and a second reset would show up at the line end.
    return builder_to_string(*builder);
}
