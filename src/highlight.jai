// The highlighter the transcript uses, and the one entry point the agent
// calls: a syntax-tree colorer that falls back to the flat scan for commands
// its grammar does not cover.
//
// Split out from src/highlight_ast.jai so `main` has one name to call
// (highlight_bash) and the two implementations stay interchangeable.

// Colors a whole command line; `color` false leaves every piece plain, which
// is what a piped stdout wants.
highlight_bash :: (command: string, color: bool) -> string {
    result, ok := highlight_bash_ast(command, color);
    if ok return result;
    return highlight_bash_flat(command, color);
}
