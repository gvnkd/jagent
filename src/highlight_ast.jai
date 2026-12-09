// The bash syntax tree: lexer, parser, colorer.
//
// This is the primary highlighter; src/highlight_flat.jai is the fallback for
// the commands the grammar here does not cover.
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

