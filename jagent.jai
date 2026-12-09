/*
    jagent - a minimal agent harness in Jai.

    One model, one tool: bash. The model gets a task, may call the bash tool
    any number of times, and answers when it is done. It speaks the OpenAI
    chat-completions protocol, so any compatible endpoint works (OpenAI,
    OpenRouter, Ollama, vLLM, LM Studio, ...).

    Usage:
        jagent "your task here"

    The task is the whole command line: every argument after the program name
    is joined with a space and sent as the one user prompt, so both
        jagent "fix the failing tests"
    and
        jagent fix the failing tests
    ask the same thing.

    Environment:
        JAGENT_API_BASE   API base URL   (default https://api.openai.com/v1)
        JAGENT_API_KEY    API key        (optional, sent as a Bearer token)
        JAGENT_MODEL      model name     (default gpt-4o-mini)
        JAGENT_STREAM     "0" disables streaming (enabled by default)
        JAGENT_DEBUG      "1" logs the raw event stream to stderr
        JAGENT_MAX_TURNS  max model round trips (default 100)
        JAGENT_TIMEOUT_MS per-command timeout in ms (default 30000)
        JAGENT_MAX_REPEATS  how many times the same command may be asked for
                         before the loop is broken (default 3)
        JAGENT_THINKING   thinking effort: off (default), low, high, xhigh;
                         sent to the API as "reasoning_effort"
        JAGENT_MAX_TOKENS output token budget sent as "max_tokens"
                         (default 65536; "0" omits the limit)

    Replies stream in while the model "thinks": the assistant's text is
    printed as it arrives, server-sent event by server-sent event, and tool
    calls are reassembled from their fragments.

    Repetition is watched for: an agent that asks for the same command over
    and over gets told so, and once the third identical command has run the
    loop is broken instead of burning turns.

    This is a teaching harness, not a production one: no retry
    logic, no sandboxing beyond the timeout, and the conversation lives in one
    process that frees almost nothing (the OS collects at exit).
*/

MAX_TURNS :: 100;           // default model round trips one task may take (JAGENT_MAX_TURNS overrides)
BASH_TIMEOUT_MS :: 30_000;  // default per-command timeout, ms (JAGENT_TIMEOUT_MS overrides)
MAX_OUTPUT :: 16_000;       // bytes of command output handed back to the model
MAX_REPEATS :: 3;           // identical commands allowed before the loop is broken
MAX_TOKENS :: 65_536;       // output token budget sent to the API (0 omits max_tokens)
THINKING :: "off";          // reasoning effort sent as "reasoning_effort" ("off" omits it)

// Runtime-configurable knobs. main parses JAGENT_MAX_TURNS / JAGENT_TIMEOUT_MS
// / JAGENT_MAX_REPEATS into these at startup; the constants above are the defaults.
max_turns: int = MAX_TURNS;
bash_timeout_ms: int = BASH_TIMEOUT_MS;
max_repeats: int = MAX_REPEATS;
max_tokens: int = MAX_TOKENS;   // output token budget (JAGENT_MAX_TOKENS overrides)
thinking: string = THINKING;    // reasoning effort (JAGENT_THINKING overrides)

// Reads a positive decimal integer from an environment variable; invalid or
// absent values fall back to the default (with a warning for invalid ones).
env_positive_int :: (name: string, default: int) -> int {
    text := environment_variable(name);
    if text.count == 0 return default;
    value, ok, _ := string_to_int(text, 10, int);
    if !ok || value <= 0 {
        print("warning: %=\"%\" is not a positive integer; using default %\n", name, text, default);
        return default;
    }
    return value;
}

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

SYSTEM_PROMPT :: #string DONE
You are working in a terminal.
You have one tool: bash. Use it to inspect the machine and carry out the task step by step.
You should use the bash tool read, create and edit files using default linux command line tools.
When the task is done, answer with a short summary and no tool calls.
Never run the same command twice and expect a different result: if a command returned the same output as before, change your approach instead of repeating it. Repeating a command is detected, and the run is stopped after a few identical calls.

.opencode/wiki/index.md :: useful information lives here
if you have find some important information use .opencode/skills/llm-wiki/SKILL.md to update wiki-pages
Make your notes to the llm-wiki right when you have found the information due to the session is ephemerial and if it fails then all the info will be lost!
DONE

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

// --- loop detection --------------------------------------------------------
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
// strings keeps the whole detection readable in one procedure.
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

run_bash :: (command: string) -> string {
    result, out, err, timed_out := run_command(
        "/bin/sh", "-c", command,
        capture_and_return_output = true,
        timeout_ms = bash_timeout_ms
    );
    defer free(out);
    defer free(err);

    builder: String_Builder;
    budget: s64 = MAX_OUTPUT;

    if timed_out {
        append(*builder, tprint("error: the command timed out after % ms\n", bash_timeout_ms));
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

// --- bash command highlighting ---------------------------------------------

// The fallback path: the old flat scan, used when the tree parser below does
// not cover a command (heredocs, "case", ...). Colors a bash command line for
// the terminal the way a syntax highlighter would: words that open a command
// are bold green, words that look like options are yellow, quoted spans cyan,
// shell operators blue. Only the terminal display is colored; the model always
// receives the plain command.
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

// --- bash syntax tree: lexer, parser, colorer --------------------------------
//
// The `[bash #N]` line is colored from a real syntax tree instead of the old
// word loop: a small lexer turns the command into tokens (kind + byte range,
// the trivia-preserving shape Extensions/Jai_Format/lexer.jai uses), a
// recursive-descent parser builds an AST in the shape jaic's own parser has
// (crates/jaic-syntax/src/parser/mod.rs: a list of statements, commands nested
// under lists), and color_bash walks that tree picking one ANSI style per node
// kind — the pattern crates/jaic-syntax/src/highlight.rs + render.rs use for
// code.
//
// Why it is written here and not imported: jacket's Jai_Lexer lexes *Jai*
// (its tables are generated from the compiler's lexer by
// tools/generators/generate_jai_lexer_contract.py — probed with
// /tmp/lexprobe26.jai: it even eats a bash "echo one // text" as a Jai line
// comment), Jai_Format formats Jai, and the Compiler module's Code_* AST is
// #compiler-only. There is no bash frontend to import, so this is the
// "second lexer by necessity" pattern applied to bash.
//
// The tree also fixes things the flat scanner could not: "$PATH" is one
// variable token (no longer a word of command position), "x=1" colors the name
// as an assignment, and a "#" comment at word start is a comment instead of a
// stray operator. Commands the grammar does not cover (heredocs "<<EOF",
// "case", "((...))") make the parse fail, and the caller falls back to the old
// flat scan, so nothing ever renders worse than before.

Bsh_Word_Char :: enum u8 {
    NONE;
    WORD;      // plain characters: letters, digits, _, -, ., /, :, +, @
    OPERATOR;  // punctuation that is not a word character, space or quote
    SINGLE;    // inside '...'
    DOUBLE;    // inside "..."
}

sh_word_class :: (c: u8) -> Bsh_Word_Char {
    if sh_word_char(c) return .WORD;
    if is_space(c) return .NONE;
    return .OPERATOR;
}

// Multi-character operators, longest match first, as Jai_Format's PUNCTUATION table is kept.
Bsh_Operators :: string.[
    "<<", ">>", "&&", "||", "|&", "2>", "<&", ">&",
    "|", ">", "<", "(", ")", ";", "&",
];

Bsh_Tok_Kind :: enum u8 {
    WORD;       // bare word: a command name, an argument, a flag
    ASSIGN;     // name=value at word start
    QUOTED;     // "..." or '...', quotes included
    VARIABLE;   // $name or ${...}
    COMMENT;    // # ... to end of line, at word start only
    OPERATOR;   // one of Bsh_Operators, or any other punctuation run
    NEWLINE;    // line separator; a command lists commands
    EOF;
}

Bsh_Tok :: struct {
    kind: Bsh_Tok_Kind;
    start: s64; // byte range in the source
    end: s64;
}

// The command as tokens; `error` is set (and `tokens` empty) on an unterminated
// quote or a construct the grammar does not color (heredoc "<<EOF", "((...))").
// On success the token array ends with .EOF.
sh_lex :: (command: string) -> (tokens: [..] Bsh_Tok, error: string) {
    at: s64 = 0;
    start: s64 = 0; // the byte the token being scanned starts at

    // Adds the token covering [start, at). Pointers/parameters because jaic
    // 0.45 nested procedures cannot capture enclosing locals at all.
    add :: (kind: Bsh_Tok_Kind, start: s64, at: s64, tokens: *[..] Bsh_Tok) {
        token := Bsh_Tok.{ kind = kind, start = start, end = at };
        array_add(tokens, token);
    }

    // The word run starting at `at` (a pointer, since jaic 0.45 nested
    // procedures cannot capture enclosing locals at all — the source is passed
    // in too), quotes and backslash escapes handled; `at.*` ends past it.
    // Returns the class of its last character (telling the callers where a "#"
    // may begin a comment).
    scan_word :: (at: *s64, source: string) -> Bsh_Word_Char {
        last := Bsh_Word_Char.NONE;
        p := at.*;
        while p < source.count {
            c := source[p];
            if c == #char "\"" {
                p += 1;
                last = .DOUBLE;
                while p < source.count && source[p] != #char "\"" p += 1;
                if p >= source.count break;
                p += 1;
                last = .OPERATOR;
            } else if c == #char "'" {
                p += 1;
                last = .SINGLE;
                while p < source.count && source[p] != #char "'" p += 1;
                if p >= source.count break;
                p += 1;
                last = .OPERATOR;
            } else if c == #char "\\" {
                p += 1;
                if p < source.count p += 1; // the escaped character, if any
                last = .OPERATOR;
            } else if sh_word_char(c) {
                p += 1;
                last = .WORD;
            } else {
                break;
            }
        }
        at.* = p;
        return last;
    }

    while at < command.count {
        c := command[at];

        if c == #char "\n" {
            start = at;
            at += 1;
            add(.NEWLINE, start, at, *tokens);
            continue;
        }

        if is_space(c) {
            at += 1;
            continue;
        }

        start = at;

        // A comment runs from "#" at word start (after whitespace, an operator
        // or a line break) to the end of the line; "a#b" is a word.
        if c == #char "#" {
            prev := Bsh_Word_Char.OPERATOR;
            if start > 0 prev = sh_word_class(command[start - 1]);
            if prev != .WORD {
                while at < command.count && command[at] != #char "\n" at += 1;
                add(.COMMENT, start, at, *tokens);
                continue;
            }
        }

        if c == #char "\"" || c == #char "'" {
            before := at;
            last := scan_word(*at, command);
            if last == .NONE && at == before {
                error = ifx command[start] == #char "\"" then "unterminated double quote" else "unterminated single quote";
                return tokens, error;
            }
            add(.QUOTED, start, at, *tokens);
            continue;
        }

        if c == #char "$" {
            at += 1;
            if at < command.count && command[at] == #char "{" {
                at += 1;
                while at < command.count && command[at] != #char "}" at += 1;
                if at < command.count at += 1;
            } else {
                while at < command.count && is_alnum(command[at]) at += 1;
            }
            add(.VARIABLE, start, at, *tokens);
            continue;
        }

        if sh_word_char(c) {
            // name=... at word start is an assignment; a word that merely
            // contains "=" ("a=b=c") stays one word.
            word_end := at;
            scan_word(*at, command);
            has_equals := false;
            for i: start..word_end - 1 {
                if command[i] == #char "=" {
                    has_equals = true;
                    break;
                }
            }
            if has_equals {
                add(.ASSIGN, start, at, *tokens);
            } else {
                add(.WORD, start, at, *tokens);
            }
            continue;
        }

        // Operators: a longest-match run, or any punctuation run as one token
        // so ">>" and "2>&1" stay single pieces, as before.
        matched := false;
        for op: Bsh_Operators {
            if at + op.count <= command.count && memcmp(command.data + at, op.data, op.count) == 0 {
                at += op.count;
                matched = true;
                break;
            }
        }
        if matched {
            // Heredocs and arithmetic need line context this scanner does not
            // have; let the caller fall back to the flat scan.
            op := slice(command, start, at - start);
            if op == "<<" || op == "((" {
                error = sprint("unsupported construct: %", op);
                return tokens, error;
            }
            add(.OPERATOR, start, at, *tokens);
            continue;
        }

        while at < command.count && sh_word_class(command[at]) == .OPERATOR at += 1;
        add(.OPERATOR, start, at, *tokens);
    }

    start = at;
    add(.EOF, start, at, *tokens);
    return tokens, error;
}

// The AST. A statement list holds commands separated by ";", "&&", "||" or
// newlines; a pipeline joins commands with "|"; a simple command is words,
// assignments, redirections and an optional trailing comment — the shape
// jaic's parser builds for statements (parser/stmt.rs), scaled to bash.
Bsh_Expr_Kind :: enum u8 {
    LIST;        // sequential: ";", "&&", "||", newlines
    PIPE;        // pipeline: "|"
    SUBSHELL;    // ( ... )
    SIMPLE;      // words, assignments, redirects
    WORD;        // leaf: a word, flag, quoted span, variable, comment, operator
}

Bsh_Expr :: struct {
    kind: Bsh_Expr_Kind;
    text: string;       // the source this node covers, for leaves and separators
    children: [..] *Bsh_Expr;
    // Separator between list children: "" within a pipeline, ";", "&&", "||"
    // or "\n" in a list.
    separator: string;
}

// The parser state: the token array, its cursor, and the source text so node
// texts are slices of it (nothing is copied).
sh_parser :: struct {
    tokens: [..] Bsh_Tok;
    cursor: s64;
    source: string;
    error: string;
}

sh_tok_text :: (parser: *sh_parser, tok: Bsh_Tok) -> string {
    return slice(parser.source, tok.start, tok.end - tok.start);
}

sh_node :: (parser: *sh_parser, kind: Bsh_Expr_Kind, text: string = "") -> *Bsh_Expr {
    // The tree lives for one print; like the rest of the harness it is not
    // freed, the OS collects it at exit.
    node := New(Bsh_Expr);
    node.kind = kind;
    node.text = text;
    return node;
}

// Whether the token at the cursor can start a word (an operator ends a
// command position; a separator ends the command itself).
sh_is_word_start :: (parser: *sh_parser) -> bool {
    if parser.cursor >= parser.tokens.count return false;
    kind := parser.tokens[parser.cursor].kind;
    return kind == .WORD || kind == .ASSIGN || kind == .QUOTED || kind == .VARIABLE;
}

// The token after the cursor, or EOF.
sh_peek :: (parser: *sh_parser) -> Bsh_Tok {
    if parser.cursor >= parser.tokens.count return Bsh_Tok.{ kind = .EOF };
    return parser.tokens[parser.cursor];
}

sh_eat :: (parser: *sh_parser) -> Bsh_Tok {
    tok := sh_peek(parser);
    parser.cursor += 1;
    return tok;
}

// command: (pipeline separator)*  — separator: [";"|"&&"|"||"|"\n"] pipeline
sh_parse_command_list :: (parser: *sh_parser) -> *Bsh_Expr {
    list := sh_node(parser, .LIST);

    first := sh_parse_pipeline(parser);
    if first == null return null;
    array_add(*list.children, first);

    while true {
        // Newlines and ";" separate; "&&"/"||" separate and color as
        // operators. The separator is consumed exactly when recognized, so an
        // operator that is not a separator ("|") ends the list instead of
        // leaving the token in place to be re-eaten as one.
        separator: string = "";
        tok := sh_peek(parser);
        if tok.kind == .NEWLINE {
            separator = "\n";
        } else if tok.kind == .OPERATOR {
            text := sh_tok_text(parser, tok);
            if text == ";" || text == "&&" || text == "||" {
                separator = text;
            }
        }
        if separator.count == 0 break;
        parser.cursor += 1;

        // Skip redundant separator runs (";;", "&&\n") ...
        while sh_peek(parser).kind == .NEWLINE {
            parser.cursor += 1;
        }

        // ... until a word can follow; trailing separators end the list.
        if !sh_is_word_start(parser) && sh_peek(parser).kind != .COMMENT break;

        next := sh_parse_pipeline(parser);
        if next == null {
            parser.error = "unexpected end of command";
            return null;
        }
        array_add(*list.children, next);
        list.separator = separator;
    }

    return list;
}

// pipeline: simple ("|" simple)*
sh_parse_pipeline :: (parser: *sh_parser) -> *Bsh_Expr {
    first := sh_parse_simple(parser);
    if first == null return null;

    // No "|" follows: the command is just the simple command. (A PIPE node is
    // only built when a "|" is actually there, so its children are always
    // operand, "|", operand, ... — the colorer relies on that shape.)
    if !(sh_peek(parser).kind == .OPERATOR && sh_tok_text(parser, sh_peek(parser)) == "|") return first;

    pipe := sh_node(parser, .PIPE);
    array_add(*pipe.children, first);

    while sh_peek(parser).kind == .OPERATOR && sh_tok_text(parser, sh_peek(parser)) == "|" {
        op := sh_eat(parser);
        array_add(*pipe.children, sh_node(parser, .WORD, sh_tok_text(parser, op)));
        next := sh_parse_simple(parser);
        if next == null {
            parser.error = "unexpected end of pipeline";
            return null;
        }
        array_add(*pipe.children, next);
    }

    return pipe;
}

// simple: (assignment | word | redirect | comment)*
sh_parse_simple :: (parser: *sh_parser) -> *Bsh_Expr {
    command := sh_node(parser, .SIMPLE);

    while true {
        tok := sh_peek(parser);
        if tok.kind == .WORD || tok.kind == .ASSIGN || tok.kind == .QUOTED || tok.kind == .VARIABLE || tok.kind == .COMMENT {
            array_add(*command.children, sh_node(parser, .WORD, sh_tok_text(parser, tok)));
            parser.cursor += 1;
            continue;
        }
        if tok.kind == .OPERATOR {
            text := sh_tok_text(parser, tok);
            // Redirections and their fd prefixes ("2>&1", ">>file") belong to
            // the command; "|" and separators end it.
            if text == "|" || text == ";" || text == "&&" || text == "||" || text == "\n" {
                break;
            }
            if text == ")" {
                break;
            }
            array_add(*command.children, sh_node(parser, .WORD, text));
            parser.cursor += 1;
            continue;
        }
        break;
    }

    return command;
}

// The whole command: either a "( ... )" subshell or a command list.
sh_parse :: (command: string) -> (root: *Bsh_Expr, error: string) {
    tokens, lex_error := sh_lex(command);
    if lex_error.count > 0 {
        error = lex_error;
        return;
    }

    parser: sh_parser;
    parser.tokens = tokens;
    parser.source = command;
    defer array_free(parser.tokens);

    // "( ... )" runs as a subshell.
    if parser.tokens.count > 1 && parser.tokens[0].kind == .OPERATOR && sh_tok_text(*parser, parser.tokens[0]) == "(" {
        parser.cursor = 1;
        inner := sh_parse_command_list(*parser);
        if inner == null {
            error = parser.error;
            return;
        }
        if sh_peek(*parser).kind == .OPERATOR && sh_tok_text(*parser, sh_peek(*parser)) == ")" {
            parser.cursor += 1;
        }
        sub := sh_node(*parser, .SUBSHELL);
        array_add(*sub.children, inner);
        root = sub;
        return;
    }

    parsed := sh_parse_command_list(*parser);
    if parsed == null {
        error = parser.error;
        return;
    }
    root = parsed;
    return;
}

// The style of one leaf node: the lexer already classified comments, quoted
// spans and variables; the colorer decides flag vs command word from position.
// Returns the styled text, or the plain text when color is off or the piece
// has no style.
sh_style_word :: (node: *Bsh_Expr, is_command: bool, color: bool) -> string {
    text := node.text;
    if text.count == 0 return "";

    style: string = "";
    if text[0] == #char "#" && text.count > 1 {
        style = ANSI_COMMENT;
    } else if text[0] == #char "$" {
        style = ANSI_VARIABLE;
    } else if text[0] == #char "\"" || text[0] == #char "'" {
        style = ANSI_STRING;
    } else if text[0] == #char "-" && text.count > 1 {
        style = ANSI_FLAG;
    } else if is_command {
        style = ANSI_COMMAND;
    }

    if color && style.count > 0 {
        return sprint("% % %", style, text, ANSI_RESET);
    }
    return text;
}

// Walks the tree, emitting styled text; returns whether the next word can run
// a command (the same thing the old flat scanner tracked with expect_command).
sh_color :: (node: *Bsh_Expr, expect_command: bool, color: bool, builder: *String_Builder) -> bool {
    if node == null return expect_command;

    if node.kind == .LIST {
        for child, i: node.children {
            if i > 0 {
                // The separator itself is an operator; the word after it can
                // be a command again.
                sep := node.separator;
                if sep.count == 0 sep = "\n";
                if color {
                    append(builder, ANSI_OPERATOR);
                    append(builder, sep);
                    append(builder, ANSI_RESET);
                } else {
                    append(builder, sep);
                }
            }
            expect_command = sh_color(child, true, color, builder);
        }
    }
    else if node.kind == .PIPE {
        // Children alternate: operand, "|", operand, "|" ...
        for child: node.children {
            if child.kind == .WORD {
                // A bare "|" operator: blue, and the next operand is a command.
                if color {
                    append(builder, ANSI_OPERATOR);
                    append(builder, child.text);
                    append(builder, ANSI_RESET);
                } else {
                    append(builder, child.text);
                }
                expect_command = true;
                continue;
            }
            expect_command = sh_color(child, expect_command, color, builder);
        }
    }
    else if node.kind == .SUBSHELL {
        append(builder, "(");
        first := true;
        for child: node.children {
            if !first append(builder, " ");
            first = false;
            sh_color(child, true, color, builder);
        }
        append(builder, ")");
    }
    else if node.kind == .SIMPLE {
        word_index: s64 = 0;
        for child: node.children {
            if word_index > 0 append(builder, " ");
            is_command := word_index == 0 && expect_command;
            append(builder, sh_style_word(child, is_command, color));
            word_index += 1;
        }
        // A command word does not make the words after it commands.
        expect_command = false;
    }
    else if node.kind == .WORD {
        append(builder, sh_style_word(node, expect_command, color));
        expect_command = false;
    }

    return expect_command;
}

// Colors a whole command line from its syntax tree; false with "" when the
// command does not parse, so the caller can fall back to the flat scan.
highlight_bash_ast :: (command: string, color: bool) -> (result: string, ok: bool) {
    root, error := sh_parse(command);
    if root == null return "", false;

    builder: String_Builder;
    init_string_builder(*builder, command.count + command.count / 4 + 64);
    defer free_buffers(*builder);

    sh_color(root, true, color, *builder);

    // No trailing ANSI_RESET: every styled piece closed its own escape.
    result = builder_to_string(*builder);
    return result, true;
}


// The highlighter the transcript uses: the syntax-tree colorer, falling back
// to the flat scan for commands its grammar does not cover.
highlight_bash :: (command: string, color: bool) -> string {
    result, ok := highlight_bash_ast(command, color);
    if ok return result;
    return highlight_bash_flat(command, color);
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

// --- streaming ---------------------------------------------------------------

// The accumulating state of one streamed assistant turn. Tool calls grow one
// fragment at a time: the first fragment of a call carries its id (that is
// how we know a new call started), later fragments carry only pieces of its
// arguments JSON.
Stream_Piece :: enum { NONE; THINKING; ANSWER; } // what the last printed delta was

// Thinking is shown dimmed; answers in the terminal's default color. Bash
// command lines get green commands, yellow flags, cyan strings, blue
// operators.
ANSI_RESET    :: "\x1b[0m";
ANSI_THINKING :: "\x1b[90m";
ANSI_COMMAND  :: "\x1b[1;32m"; // bold green: the program being run
ANSI_FLAG     :: "\x1b[33m";   // yellow: arguments starting with "-"
ANSI_STRING   :: "\x1b[36m";   // cyan: single/double-quoted strings
ANSI_OPERATOR :: "\x1b[34m";   // blue: shell operators like &&, |, >, ;
ANSI_VARIABLE :: "\x1b[35m";    // magenta: $name variables
ANSI_COMMENT  :: "\x1b[90m";    // grey: # comments

Stream_State :: struct {
    content: String_Builder;   // the model's text, printed as it arrives
    calls: [..] Tool_Call;      // ids, in the order the deltas opened them
    names: [..] string;         // per-call function name, checked at the end
    args: [..] String_Builder;  // per-call arguments JSON, fragment by fragment
    saw_event: bool;            // whether any SSE data line arrived
    done: bool;                 // set by "data: [DONE]"
    error_message: string;       // an error the API reported mid-stream
    last_print: Stream_Piece;    // for separating thinking from answers
    color: bool;                // ANSI styles only when stdout is a terminal
}

// One line of an SSE event stream. Comment lines (": ...") and blank lines
// are ignored; "data:" lines carry JSON payloads.
handle_sse_line :: (state: *Stream_State, line: string) {
    line := trim(line);
    if line.count < 5 || slice(line, 0, 5) != "data:" return;

    payload := trim(slice(line, 5, line.count));
    if payload == "[DONE]" {
        state.done = true;
        return;
    }
    state.saw_event = true;

    doc, error := from_json(Json_Value, payload);
    if error.kind != .NONE {  // tolerate a chunk we cannot parse; the stream goes on
        free_json(*error);
        return;
    }
    defer free_json(*doc);

    // The API reports trouble as a regular SSE event carrying an "error".
    api_error := json_member(*doc, "error");
    if api_error != null {
        state.error_message = json_text(json_member(api_error, "message"));
        if state.error_message.count == 0 state.error_message = copy_string("the API reported an error mid-stream");
        return;
    }

    choices := json_member(*doc, "choices");
    if choices == null || json_count(choices) == 0 return;

    delta := json_member(json_at(choices, 0), "delta");
    if delta == null return;

    piece := json_text(json_member(delta, "content"));
    if piece.count > 0 {
        append(*state.content, piece);

        // Switching from thinking to answer: restore the color, new line.
        if state.last_print == .THINKING {
            if state.color print(ANSI_RESET);
            print("\n");
        }
        print("%", piece);
        state.last_print = .ANSWER;
    }

    // Reasoning models (Kimi, DeepSeek, ...) stream their thinking separately:
    // show it dimmed, on its own line. Display only; it is not part of the
    // answer stored in the conversation.
    thinking := json_text(json_member(delta, "reasoning_content"));
    if thinking.count > 0 {
        if state.last_print == .ANSWER print("\n");
        if state.color && state.last_print != .THINKING print(ANSI_THINKING);
        print("%", thinking);
        state.last_print = .THINKING;
    }

    deltas := json_member(delta, "tool_calls");
    if deltas == null || deltas.kind != .ARRAY return;

    i := 0;
    while i < json_count(deltas) {
        d := json_at(deltas, i);
        if d != null {
            id := json_text(json_member(d, "id"));
            if id.count > 0 {
                call: Tool_Call;
                call.id = id;
                array_add(*state.calls, call);
                array_add(*state.names, "");
                fragments: String_Builder;
                array_add(*state.args, fragments);
            }

            if state.calls.count > 0 {
                last := state.calls.count - 1;

                function := json_member(d, "function");
                name := json_text(json_member(function, "name"));
                if name.count > 0 state.names[last] = name;

                arguments := json_text(json_member(function, "arguments"));
                if arguments.count > 0 append(*state.args[last], arguments);
            }
        }
        i += 1;
    }
}

find_byte :: (bytes: [] u8, needle: u8) -> s64 {
    for bytes if it == needle return it_index;
    return -1;
}

// ANSI styles are a terminal convenience; piped output stays plain.
#if OS == .WINDOWS {
    stdout_is_tty :: () -> bool { return false; }
} else {
    libc :: #system_library "c"; @native(external)
    c_isatty :: (fd: s32) -> s32 #foreign libc "isatty";
    stdout_is_tty :: () -> bool { return c_isatty(1) != 0; }
}

// Drops the first n bytes of a growable buffer.
consume :: (bytes: *[..] u8, n: s64) {
    remaining := bytes.count - n;
    i := 0;
    while i < remaining {
        bytes.data[i] = bytes.data[n + i];
        i += 1;
    }
    bytes.count = remaining;
}

to_text :: (bytes: [] u8) -> string {
    return .{ bytes.count, bytes.data };
}

// The streamed cousin of chat_completion + parse_assistant: it asks for
// "stream": true and turns the server-sent event stream into one assistant
// message, printing the text deltas as they arrive.
chat_completion_stream :: (base: string, key: string, body: string) -> (ok: bool, message: Message, error_message: string) {
    // The exchange must run on an Io scheduler. Called from plain code, send()
    // reads the whole body into memory before returning (a connection cannot
    // outlive the scheduler it was born on), which would turn the live event
    // stream into one replay from storage at the end. On a scheduler the body
    // stays on the connection and read_some hands back each chunk as it
    // arrives, so the thinking prints while the model is still generating.
    call: Stream_Call;
    call.base = base;
    call.key = key;
    call.body = body;

    Io.io_run(run_stream_call, *call);

    return call.ok, call.message, call.error_message;
}

Stream_Call :: struct {
    base: string;
    key: string;
    body: string;
    ok: bool;
    message: Message;
    error_message: string;
}

run_stream_call :: (call: *Stream_Call) {
    call.ok, call.message, call.error_message = stream_exchange(call.base, call.key, call.body);
}

stream_exchange :: (base: string, key: string, body: string) -> (ok: bool, message: Message, error_message: string) {
    client: Client;
    client.base_url = base;
    client.timeout = 120_000;

    headers: [..] Header_Field;
    array_add(*headers, Header_Field.{ name = "Content-Type", value = "application/json" });
    array_add(*headers, Header_Field.{ name = "Accept", value = "text/event-stream" });
    if key.count > 0 array_add(*headers, Header_Field.{ name = "Authorization", value = tprint("Bearer %", key) });

    response, error := send(*client, .{
        method = .POST,
        url = "/chat/completions",
        headers = headers,
        body = bytes_of(body),
    });
    defer close(*response);

    if error.kind != .NONE return false, .{}, sprint("the request failed: %", error_text(error));

    if response.status != 200 {
        text, _ := read_text(*response); // the API's complaint, when it has one
        result := sprint("the API answered %: %", response.status, text);
        free(text);
        return false, .{}, result;
    }

    state: Stream_State;
    state.color = stdout_is_tty();
    debug := environment_variable("JAGENT_DEBUG") == "1";

    // SSE is line-based, but a chunk boundary can split a line, so the
    // unfinished tail is carried over to the next read. read_some is the
    // client-side incremental body read: it hands back whatever has arrived
    // and 0 at the end of the stream (read_text is its read-it-all sibling).
    pending: [..] u8;
    // 64 KiB per read: reasoning models stream many small deltas, so a bigger
    // buffer means fewer reads for the same stream. A chunk boundary still
    // splits lines; the carried-over `pending` tail reassembles them.
    buffer: [65536] u8;

    while !state.done {
        n, read_error := read_some(*response, buffer);
        if read_error.kind != .NONE return false, .{}, sprint("could not read the response: %", error_text(read_error));
        if n <= 0 break;

        if debug {
            write_string(tprint("[dbg] read % bytes\n", n), true);
        }

        i := 0;
        while i < n {
            array_add(*pending, buffer[i]);
            i += 1;
        }

        newline := find_byte(pending, #char "\n");
        while newline >= 0 {
            line := slice(to_text(pending), 0, newline);
            if debug write_string(tprint("[dbg] line: %\n", line), true);
            handle_sse_line(*state, line);
            consume(*pending, newline + 1);
            newline = find_byte(pending, #char "\n");
        }
    }

    if debug write_string(tprint("[dbg] loop exited: done=% pending=%\n", state.done, pending.count), true);

    // Close the streamed block: restore the color after trailing thinking and
    // end the line, so "[bash] ..." and the next prompt start cleanly.
    if state.last_print == .THINKING {
        if state.color print(ANSI_RESET);
    }
    if state.last_print != .NONE print("\n");

    if state.error_message.count > 0 return false, .{}, state.error_message;

    if !state.saw_event {
        return false, .{}, copy_string("the endpoint did not send an event stream; set JAGENT_STREAM=0 to turn streaming off");
    }

    message: Message;
    message.role = "assistant";
    message.content = builder_to_string(*state.content);

    // Reassemble each call's arguments and validate it, exactly the checks
    // parse_assistant applies to a whole reply.
    i := 0;
    while i < state.calls.count {
        if state.names[i] != "bash" {
            return false, .{}, sprint("the model asked for the tool '%', but the only tool is bash", state.names[i]);
        }

        arguments := builder_to_string(*state.args[i]);
        parsed, args_error := from_json(Json_Value, arguments);
        free(arguments);

        if args_error.kind == .NONE {
            state.calls[i].command = json_text(json_member(*parsed, "command"));
            free_json(*parsed);
        }

        if state.calls[i].command.count == 0 {
            return false, .{}, copy_string("the bash call carried no command");
        }

        array_add(*message.tool_calls, state.calls[i]);
        i += 1;
    }

    return true, message, "";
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
        print("usage: jagent \"task words ...\"   (every argument is the task)\n");
        print("\n");
        print("environment:\n");
        print("  JAGENT_API_BASE  api base url  (default https://api.openai.com/v1)\n");
        print("  JAGENT_API_KEY   api key       (optional)\n");
        print("  JAGENT_MODEL     model name    (default gpt-4o-mini)\n");
        print("  JAGENT_STREAM    \"0\" turns streaming off (default: on)\n");
        print("  JAGENT_MAX_TURNS    max model round trips per task  (default %)\n", MAX_TURNS);
        print("  JAGENT_TIMEOUT_MS   per-command timeout in ms       (default %)\n", BASH_TIMEOUT_MS);
        print("  JAGENT_MAX_REPEATS  identical commands before break  (default %)\n", MAX_REPEATS);
        print("  JAGENT_THINKING   thinking effort: off/low/high/xhigh (default off)\n");
        print("  JAGENT_MAX_TOKENS output token budget sent as max_tokens (default %; 0 omits)\n", MAX_TOKENS);
        return;
    }

    // The whole command line is the task, not just the first argument: a task
    // is prose, and prose split over words is what people actually type.
    // `jagent fix the failing tests` reads as one prompt; only arguments[0]
    // (the program name) is left out. Quoting one argument stays equivalent -
    // the shell strips the quotes before the program ever sees them - and a
    // task that needs newlines or odd whitespace still passes them through,
    // as one argument or with `$'...'`.
    builder: String_Builder;
    for i: 1 .. args.count - 1 {
        if i > 1 append(*builder, " ");
        append(*builder, args[i]);
    }
    task := builder_to_string(*builder);

    base := environment_variable("JAGENT_API_BASE");
    if base.count == 0 base = "https://api.openai.com/v1";

    key := environment_variable("JAGENT_API_KEY");

    model := environment_variable("JAGENT_MODEL");
    if model.count == 0 model = "gpt-4o-mini";

    // Streaming is on unless JAGENT_STREAM says otherwise; endpoints that do
    // not speak SSE keep working through the one-JSON-document path below.
    streaming := environment_variable("JAGENT_STREAM") != "0";

    // Bash command lines are syntax-highlighted only on a terminal.
    color := stdout_is_tty();

    // Compile-time defaults, overridable per run.
    max_turns = env_positive_int("JAGENT_MAX_TURNS", MAX_TURNS);
    bash_timeout_ms = env_positive_int("JAGENT_TIMEOUT_MS", BASH_TIMEOUT_MS);
    max_repeats = env_positive_int("JAGENT_MAX_REPEATS", MAX_REPEATS);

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

    messages: [..] Message;
    array_add(*messages, Message.{ role = "system", content = SYSTEM_PROMPT });
    array_add(*messages, Message.{ role = "user", content = task });

    for turn: 0..max_turns - 1 {
        body := build_request(model, messages, streaming);

        assistant: Message;
        error_message: string;
        ok: bool;

        if streaming {
            ok, assistant, error_message = chat_completion_stream(base, key, body);
        } else {
            text, request_error := chat_completion(base, key, body);
            if request_error.count > 0 {
                error_message = request_error;
            } else {
                ok, assistant, error_message = parse_assistant(text);
                free(text);
            }
        }
        free(body);

        if error_message.count > 0 {
            print("%\n", error_message);
            free(error_message);
            return;
        }

        if assistant.tool_calls.count == 0 {
            // In streaming mode the answer is already on screen, ended by a
            // newline inside chat_completion_stream.
            if !streaming print("%\n", assistant.content);
            return;
        }

        array_add(*messages, assistant);

        // The loop-breaking notice, when this turn is the one that trips it.
        break_reason: string;

        for assistant.tool_calls {
            // Repetition check before running anything: `repeats` identical
            // calls have already run at this point, so this one is the
            // (repeats + 1)th.
            repeats := command_repeats(it.command);

            if repeats >= max_repeats {
                break_reason = tprint(
                    "you have asked for the same command % times and the result did not change:\n%\ndo not run it again; try something different, or answer with the task summary.",
                    repeats + 1, it.command);
                break;
            }

            print("[bash #%] %\n", turn, highlight_bash(it.command, color));

            output := run_bash(it.command);
            if repeats > 0 output = tprint(
                "note: you have run this exact command % times; the result is the same as before.\n%",
                repeats + 1, output);

            command_remember(it.command);

            array_add(*messages, Message.{
                role = "tool",
                content = output,
                tool_call_id = it.id,
            });
        }

        // Anything the break above left unanswered still gets a tool result, so
        // a history that is handed back to the API never dangles a tool_call
        // without one. The break notice is appended here too - the model hears
        // about the loop in its own language - but the run ends right after, so
        // the history is only the record of what happened.
        for assistant.tool_calls {
            answered := false;
            for m: messages {
                if m.role == "tool" && m.tool_call_id == it.id {
                    answered = true;
                    break;
                }
            }
            if answered continue;

            content := "error: this command was not run, the agent loop was stopped";
            if break_reason.count > 0 content = break_reason;

            array_add(*messages, Message.{ role = "tool", content = content, tool_call_id = it.id });
        }

        if break_reason.count > 0 {
            print("[loop] %\n", break_reason);
            // Not freed: tprint hands back temporary memory, which the temp
            // allocator collects on its own.
            return;
        }
    }

    print("stopped after % turns without a final answer\n", max_turns);
}

#import "Basic";
#import "Process";
#import "String";
#import "Extensions/Json";
#import "Extensions/Http";
Io :: #import "Extensions/Io";
#import "Extensions/Environment";
