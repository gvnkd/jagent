// The interactive prompt: what jagent reads the task from when it is started
// without arguments on a terminal.
//
// The point of this file is pasting: long prompts go in as text, not as shell
// arguments. The buffer is a full multi-line editor - the whole task is kept as
// one string with newlines in it - and the keys are the ones a terminal editor
// has taught everyone:
//
//     enter / ctrl-d submit the task
//     shift+enter  insert a newline (alt+enter and ctrl+j do too)
//     up/down      move the cursor between the buffer's lines
//     left/right   move the cursor
//     ctrl-left/right (or alt-left/right, or ESC b/f) jump over words
//     backspace    delete backwards        ctrl-k / ctrl-u cut to the end/start
//     ctrl-c / esc cancel
//
// The Enter question, and what Alacritty does about it:
//
// Enter submits; Shift+Enter inserts a newline. Most terminals deliver
// Shift+Enter as the very same byte as plain Enter - CR, 13 - unless they speak
// the kitty keyboard protocol. On start the prompt pushes that protocol's
// disambiguate flag (CSI > 1 u, ignored by terminals that do not know it) and
// pops it on exit (CSI < u); capable terminals (kitty, ghostty, wezterm, ...)
// then report Shift+Enter as CSI 13;2u.
//
// There is no way for jagent to make Alacritty send that on its own: the
// protocol has to be implemented by the terminal itself, and Alacritty 0.17
// does not have it (checked by inspecting the binary and its config surface,
// 2026-12-10). On a terminal that cannot tell Shift+Enter from Enter, Alt+Enter
// (ESC CR) or Ctrl+J (LF) inserts the newline - or an Alacritty keybinding can
// map Shift+Enter to chars = "\u001b[13;2u". Pasted multi-line text is wrapped
// in bracketed-paste markers (CSI ? 2004 h / l), so newlines inside a paste are
// inserted literally and never submit the prompt mid-paste.
//
// The drawing is an immediate-mode full redraw of the frame: a header line, a
// window onto the buffer's display rows, and a footer with the key legend.
// Every key redraws the whole frame, and the cursor is parked with an absolute
// move (ESC[row;colH) after the draw so word wrap, tabs and resizes need no
// relative-cursor bookkeeping.

// --- the terminal ------------------------------------------------------------

Prompt_Terminal :: struct {
    saved: Posix.termios;
    active: bool;
}

prompt_terminal_begin :: (term: *Prompt_Terminal) -> bool {
    term.active = false;
    if Posix.tcgetattr(0, *term.saved) != 0 return false;

    // Raw on the input side, exactly like the ask_user questionnaire: no echo,
    // no line buffering, no signal handling - ctrl-c is a key here, not a
    // death. VMIN 0 / VTIME 1: read() waits up to a tenth of a second and
    // returns anyway, which is what lets the loop below re-check the terminal
    // size after a resize instead of sleeping on a key that never comes.
    raw := term.saved;
    // ICRNL must go too: left on, the driver turns Enter's CR into LF before
    // we read it, making Enter indistinguishable from Ctrl+J.
    raw.c_iflag &= ~(Posix.IGNBRK | Posix.BRKINT | Posix.PARMRK | Posix.INPCK | Posix.ISTRIP | Posix.ICRNL | Posix.INLCR | Posix.IXON);
    raw.c_lflag &= ~(Posix.ECHO | Posix.ECHONL | Posix.ICANON | Posix.IEXTEN | Posix.ISIG);
    raw.c_cc[Posix.VMIN] = 0;
    raw.c_cc[Posix.VTIME] = 1;

    // The output side stays cooked, and that is deliberate: clearing OPOST
    // stops the driver mapping NL to CR-NL (ONLCR), and every line the prompt
    // draws would then start where the previous one ended - the staircase the
    // ask_user questionnaire already learned about once (src/ask.jai).
    raw.c_oflag |= Posix.OPOST | Posix.ONLCR;
    raw.c_oflag &= ~Posix.OCRNL;

    if Posix.tcsetattr(0, Posix.TCSANOW, *raw) != 0 return false;

    // A resize during the prompt: SIGWINCH must not interrupt read()/poll().
    // The handler is SIG_IGN, so the signal is simply dropped and the loop
    // notices the new size on its next pass; siginterrupt makes the guarantee
    // explicit (without it, a handled signal would make poll() fail EINTR).
    Posix.signal(Posix.SIGWINCH, Posix.SIG_IGN);
    Posix.siginterrupt(Posix.SIGWINCH, 0);

    // Optional terminal features, both ignored by terminals that lack them:
    // push the kitty keyboard disambiguate flag so Shift+Enter is reported as
    // CSI 13;2u (restored by CSI < u on exit), and enable bracketed paste so a
    // pasted newline is data, not an Enter keypress.
    prompt_out("\x1b[>1u\x1b[?2004h");

    term.active = true;
    return true;
}

prompt_terminal_end :: (term: *Prompt_Terminal) {
    if !term.active return;
    Posix.tcsetattr(0, Posix.TCSANOW, *term.saved);
    prompt_out("\x1b[<u\x1b[?2004l");
    term.active = false;
}

// One string straight to stdout, unbuffered - the raw walk must never mix with
// the buffered print() stream. Newlines go out bare: the terminal keeps
// OPOST|ONLCR, so the driver does the CR itself (see above).
prompt_out :: (text: string) {
    write_string(text);
}

// The terminal's size in columns and rows. A pty that was never sized (a test
// harness, a script) reports 0 columns, and a 0-column terminal wraps every
// character - so anything unreadable or zero falls back to 80x24, the size the
// drawing assumes anyway.
prompt_terminal_size :: () -> (columns: int, rows: int) {
    win: Posix.winsize;
    if Posix.ioctl(0, Posix.TIOCGWINSZ, *win) != 0 return 80, 24;
    columns := cast(int) win.ws_col;
    rows := cast(int) win.ws_row;
    if columns <= 0 columns = 80;
    if rows <= 0 rows = 24;
    return columns, rows;
}

// --- reading keys ---------------------------------------------------------------

// One byte from stdin. With VMIN 0 / VTIME 1 this returns -1 when no key came
// within the tenth of a second (the loop uses that to re-check the size), and
// -2 on a real read error, which ends the prompt.
prompt_read_byte :: () -> s32 {
    b: u8;
    while true {
        n := Posix.read(0, *b, 1);
        if n == 1 return cast(s32) b;
        if n < 0 {
            if Posix.errno() == Posix.EINTR continue;
            return -2;
        }
        return -1; // timeout: no key waiting
    }
}

// One byte from stdin, blocking: the terminal is switched to VMIN 1 for the
// read and back to VMIN 0 after it. Escape-sequence bytes must be read this
// way: with the prompt's VMIN 0 / VTIME 1 a byte that arrives a tenth of a
// second after the previous one ends the sequence as "truncated", and a
// ctrl+arrow whose parameter bytes are split by any hiccup is swallowed whole
// - the jump never happens. The first key of a sequence is only ever read
// after poll() said a byte is waiting, so this cannot block on nothing.
prompt_read_byte_blocking :: () -> s32 {
    raw: Posix.termios;
    if Posix.tcgetattr(0, *raw) == 0 {
        raw.c_cc[Posix.VMIN] = 1;
        raw.c_cc[Posix.VTIME] = 0;
        Posix.tcsetattr(0, Posix.TCSANOW, *raw);
    }
    defer {
        if Posix.tcgetattr(0, *raw) == 0 {
            raw.c_cc[Posix.VMIN] = 0;
            raw.c_cc[Posix.VTIME] = 1;
            Posix.tcsetattr(0, Posix.TCSANOW, *raw);
        }
    }

    b: u8;
    while true {
        n := Posix.read(0, *b, 1);
        if n == 1 return cast(s32) b;
        if n < 0 {
            if Posix.errno() == Posix.EINTR continue;
            return -2;
        }
        return -1;
    }
}

// Whether a key is already waiting, without consuming it. The one thing this
// disambiguates is ESC: alone it is the cancel key, followed by "[" it opens
// an escape sequence whose bytes follow immediately.
prompt_key_waiting :: (milliseconds: s32) -> bool {
    p: Posix.pollfd;
    p.fd = 0;
    p.events = Posix.POLLIN;
    while true {
        n := Posix.poll(*p, 1, milliseconds);
        if n < 0 {
            if Posix.errno() == Posix.EINTR continue;
            return false;
        }
        return n > 0;
    }
}

// The keys the prompt understands, beyond plain bytes (which come back as
// themselves). The codes follow src/ask.jai's Ask_Key.
Prompt_Key :: enum {
    NONE;        // a plain byte; its code rides along in the second return
    ENTER;       // 13 (CR), or CSI 13u / CSI 13;1u - submit
    NEWLINE;     // 10 (ctrl-j), alt+enter, or CSI 13;2u - insert a newline
    PASTED;      // a bracketed paste was inserted into the buffer: redraw once
    UP;
    DOWN;
    LEFT;
    RIGHT;
    WORD_LEFT;   // ctrl-left / alt-left / ESC b
    WORD_RIGHT;  // ctrl-right / alt-right / ESC f
    HOME;        // CSI H / ESC O H
    END;         // CSI F / ESC O F
    BACKSPACE;   // 127 / 8
    DELETE;      // CSI 3~
    CANCEL;      // ctrl-c, or esc alone
    SUBMIT;      // ctrl-d
    CUT_LINE;    // ctrl-k (cut to end of line, marker -1) / ctrl-u (to start, marker -2)
    EOF;         // the input stream ended
    IGNORE;      // an escape sequence this prompt does not know: skipped
    TIMEOUT;     // no key for a tenth of a second (the size re-check)
}

// ESC <char> at the top level: the alt-modified keys terminals that do not
// report modifiers spell this way. alt-b/alt-f are the word jumps, alt+enter
// inserts a newline; anything else is ignored rather than typed, so a stray
// ESC never lands in the buffer.
prompt_alt_key :: (b: s32) -> Prompt_Key {
    if b == cast(s32) #char "b" return .WORD_LEFT;
    if b == cast(s32) #char "f" return .WORD_RIGHT;
    if b == 13 || b == 10 return .NEWLINE; // alt+enter
    return .IGNORE;
}

// Reads one key. Arrow and modifier sequences are reassembled here because raw
// mode delivers their bytes one at a time.
prompt_read_key :: (buf: *Prompt_Buffer) -> Prompt_Key, s32 {
    b := prompt_read_byte();
    if b == -2 return .EOF, -1;
    if b == -1 return .TIMEOUT, -1;
    if b == 13 return .ENTER, b;    // enter (CR)
    if b == 10 return .NEWLINE, b;  // ctrl-j (LF): newline on every terminal
    if b == 127 || b == 8 return .BACKSPACE, b;
    if b == 3 return .CANCEL, b;    // ctrl-c
    if b == 4 return .SUBMIT, b;    // ctrl-d
    if b == 11 return .CUT_LINE, -1; // ctrl-k
    if b == 21 return .CUT_LINE, -2; // ctrl-u (the marker says which)
    if b != 27 return .NONE, b;     // a plain byte

    // ESC: alone it cancels; followed by [ (or the older ESC O) it opens a
    // sequence. The 30 ms wait covers the gap between the sequence's bytes.
    if !prompt_key_waiting(30) return .CANCEL, b;

    open := prompt_read_byte_blocking();
    if open == -1 return .CANCEL, b;
    if open != cast(s32) #char "[" && open != cast(s32) #char "O" {
        // ESC <char>: an alt-modified key the way terminals that do not
        // report modifiers spell them - alt-b/alt-f are the word jumps.
        return prompt_alt_key(open), open;
    }

    // ESC O <char>: the older function-key form.
    if open == cast(s32) #char "O" {
        seq := prompt_read_byte_blocking();
        if seq == cast(s32) #char "A" return .UP, seq;
        if seq == cast(s32) #char "B" return .DOWN, seq;
        if seq == cast(s32) #char "C" return .RIGHT, seq;
        if seq == cast(s32) #char "D" return .LEFT, seq;
        if seq == cast(s32) #char "H" return .HOME, seq;
        if seq == cast(s32) #char "F" return .END, seq;
        return .IGNORE, seq;
    }

    // ESC [ <parameters> <final>: CSI. The parameters arrive as bytes until
    // the final byte, which is in the range 0x40..0x7E. The bytes are kept
    // verbatim, separators (';') included: CSI 1;5D stores '1', ';', '5'.
    params: [16] u8;
    param_count := 0;
    while true {
        c := prompt_read_byte_blocking();
        if c == -1 return .IGNORE, -1; // a truncated sequence: swallowed
        if c >= 0x40 && c <= 0x7E {
            // CSI 1;3C / CSI 1;5C: left/right with a modifier (1 = alt,
            // 5 = ctrl). This check comes BEFORE the plain-arrow returns
            // below: CSI 1;5D ends in 'D' like plain left does, and a check
            // placed after it would never see the modifier. Shift (2) and
            // friends arrive the same way and fall through to plain LEFT.
            //
            // The parameters are stored verbatim, ';' included, so CSI 1;5D
            // holds '1', ';', '5': the modifier digit is params[2], the byte
            // after the separator - reading params[1] reads the ';' itself.
            if (c == cast(s32) #char "C" || c == cast(s32) #char "D") && param_count >= 3 &&
               params[0] == cast(u8) #char "1" && params[1] == cast(u8) #char ";" {
                modifier := cast(int) params[2] - cast(int) cast(s32) #char "0";
                if modifier == 3 || modifier == 5 {
                    if c == cast(s32) #char "C" return .WORD_RIGHT, c;
                    return .WORD_LEFT, c;
                }
            }

            if c == cast(s32) #char "A" return .UP, c;
            if c == cast(s32) #char "B" return .DOWN, c;
            if c == cast(s32) #char "C" return .RIGHT, c;
            if c == cast(s32) #char "D" return .LEFT, c;
            if c == cast(s32) #char "H" return .HOME, c;
            if c == cast(s32) #char "F" return .END, c;

            // CSI 3~: delete. CSI 200~: bracketed paste start (the end marker
            // CSI 201~ is consumed inside prompt_read_paste).
            if c == cast(s32) #char "~" {
                if param_count == 1 && params[0] == cast(u8) #char "3" return .DELETE, c;
                if param_count == 3 && params[0] == cast(u8) #char "2" &&
                   params[1] == cast(u8) #char "0" && params[2] == cast(u8) #char "0" {
                    prompt_read_paste(buf);
                    return .PASTED, c;
                }
            }

            // The kitty keyboard protocol's CSI u spelling of Enter:
            //   CSI 13u / CSI 13;1u      plain enter -> submit
            //   CSI 13;2u (shift), ;3u (alt), ;5u (ctrl) -> newline
            // Terminals without the protocol send 13 for all of them - see
            // the note at the top.
            if c == cast(s32) #char "u" && param_count >= 2 &&
               params[0] == cast(u8) #char "1" && params[1] == cast(u8) #char "3" {
                if param_count == 2 return .ENTER, c;
                if param_count >= 4 && params[2] == cast(u8) #char ";" {
                    modifier := cast(int) params[3] - cast(int) cast(s32) #char "0";
                    if modifier == 1 return .ENTER, c;
                    if modifier == 2 || modifier == 3 || modifier == 5 return .NEWLINE, c;
                }
            }

            // Everything else (function keys, page up, ...): swallowed, so its
            // bytes never reach the buffer as typed characters.
            return .IGNORE, c;
        }
        if param_count < 16 params[param_count] = cast(u8) c;
        param_count += 1;
    }

    // Unreachable: the loop above only ends by returning.
    return .IGNORE, -1;
}

// --- the buffer -----------------------------------------------------------------

// The text being edited: one string, newlines included, with the cursor as a
// byte index into it. Every mutation goes through the helpers below so the
// cursor stays inside the text.
Prompt_Buffer :: struct {
    text: [..] u8;
    cursor: int;
    top_row: int; // first buffer display row drawn (scrolled to keep cursor visible)
}

// Inserts one byte at the cursor. Bytes of a multi-byte character arrive one at
// a time and in order, so the text stays valid UTF-8.
prompt_insert :: (buf: *Prompt_Buffer, b: u8) {
    array_insert_at(*buf.text, b, buf.cursor);
    buf.cursor += 1;
}

// Inserts a newline at the cursor.
prompt_insert_newline :: (buf: *Prompt_Buffer) {
    prompt_insert(buf, #char "\n");
}

// One pasted byte: CR (and CRLF as one), LF and Tab are kept, other control
// bytes (a stray ctrl-c or escape inside a paste) are dropped rather than
// acted on, so a paste cannot cancel or submit the prompt.
prompt_paste_byte :: (buf: *Prompt_Buffer, b: u8, pending_cr: *bool) {
    if pending_cr.* {
        pending_cr.* = false;
        if b == cast(u8) #char "\n" return; // the LF half of a CRLF
    }
    if b == cast(u8) #char "\r" {
        prompt_insert_newline(buf);
        pending_cr.* = true;
    } else if b == cast(u8) #char "\n" || b == cast(u8) #char "\t" || b >= 32 {
        prompt_insert(buf, b);
    }
}

// Reads a bracketed paste up to its CSI 201~ terminator and inserts it into
// the buffer. Only a prefix of the terminator is ever held back, so a pasted
// ESC[2 or ESC alone in the text is not eaten.
prompt_read_paste :: (buf: *Prompt_Buffer) {
    terminator := "\x1b[201~";
    tail: [6] u8;
    tail_count := 0;
    pending_cr := false;

    while true {
        b := prompt_read_byte_blocking();
        if b < 0 break;

        if cast(s32) terminator[tail_count] == b {
            tail[tail_count] = cast(u8) b;
            tail_count += 1;
            if tail_count == terminator.count {
                tail_count = 0; // the terminator itself is not pasted text
                break;
            }
            continue;
        }
        for i: 0 .. tail_count - 1 prompt_paste_byte(buf, tail[i], *pending_cr);
        tail_count = 0;
        if b == cast(s32) terminator[0] {
            tail[0] = cast(u8) b;
            tail_count = 1;
        } else {
            prompt_paste_byte(buf, cast(u8) b, *pending_cr);
        }
    }
    for i: 0 .. tail_count - 1 prompt_paste_byte(buf, tail[i], *pending_cr);
}

// The byte length of the UTF-8 character starting at `at`, or 1 when the byte
// there does not begin a complete sequence (a half-typed character or a stray
// byte). Always >= 1 so cursor steps always make progress.
prompt_char_size :: (buf: *Prompt_Buffer, at: int) -> int {
    if at < 0 || at >= buf.text.count return 1;
    _, size := Utf8.decode(to_text(buf.text), at);
    if size <= 0 return 1;
    return cast(int) size;
}

// The byte index where the character before `at` starts. Multi-byte UTF-8
// characters are deleted and stepped over whole, never split into invalid
// bytes; a stray or truncated sequence still backs up by one byte.
prompt_prev_char :: (buf: *Prompt_Buffer, at: int) -> int {
    if at <= 0 return 0;
    i := at - 1;
    steps := 0;
    while i > 0 && steps < 3 && (buf.text[i] & 0xC0) == 0x80 {
        i -= 1;
        steps += 1;
    }
    if prompt_char_size(buf, i) != at - i return at - 1;
    return i;
}

// The terminal cells one byte occupies in prompt_draw: a tab is drawn as four
// spaces, any other character (control bytes included) as one cell.
prompt_byte_cells :: (b: u8) -> int {
    if b == cast(u8) #char "\t" return 4;
    return 1;
}

// Deletes the character before the cursor.
prompt_backspace :: (buf: *Prompt_Buffer) {
    if buf.cursor == 0 return;
    start := prompt_prev_char(buf, buf.cursor);
    while buf.cursor > start {
        buf.cursor -= 1;
        array_ordered_remove_by_index(*buf.text, buf.cursor);
    }
}

// Deletes the character at the cursor.
prompt_delete :: (buf: *Prompt_Buffer) {
    if buf.cursor >= buf.text.count return;
    count := prompt_char_size(buf, buf.cursor);
    for i: 0 .. count - 1 array_ordered_remove_by_index(*buf.text, buf.cursor);
}

// Moves the cursor by `by` characters, clamped into the text.
prompt_move :: (buf: *Prompt_Buffer, by: int) {
    if by < 0 {
        for i: 0 .. (-by) - 1 {
            if buf.cursor == 0 break;
            buf.cursor = prompt_prev_char(buf, buf.cursor);
        }
    } else {
        for i: 0 .. by - 1 {
            if buf.cursor >= buf.text.count break;
            buf.cursor += prompt_char_size(buf, buf.cursor);
            if buf.cursor > buf.text.count buf.cursor = buf.text.count;
        }
    }
}

// The byte index of the line break at or after `from`, or -1 for the end of
// the text.
prompt_find_newline :: (buf: *Prompt_Buffer, from: int) -> int {
    for i: from .. buf.text.count - 1 {
        if buf.text[i] == cast(u8) #char "\n" return i;
    }
    return -1;
}

// Whether a byte is part of a word for the word jumps: ASCII letters, digits,
// underscore, and any non-ASCII byte (UTF-8 letters). Spaces, newlines and
// ASCII punctuation are separators.
prompt_word_byte :: (b: u8) -> bool {
    return (b >= cast(u8) #char "a" && b <= cast(u8) #char "z") ||
           (b >= cast(u8) #char "A" && b <= cast(u8) #char "Z") ||
           (b >= cast(u8) #char "0" && b <= cast(u8) #char "9") ||
           b == cast(u8) #char "_" || b >= 0x80;
}

// Jumps the cursor over words: negative goes back, positive forward. A word is
// a run of word bytes; the run of separators before it is crossed too, so from
// mid-word the jump lands on the word's first byte, and from the end of one
// word on the next word's first byte.
prompt_word_jump :: (buf: *Prompt_Buffer, direction: int) {
    if direction < 0 {
        if buf.cursor == 0 return;
        i := buf.cursor;
        // Step over the separators the cursor sits in or just before.
        while i > 0 && !prompt_word_byte(buf.text[i - 1]) i -= 1;
        // Step over the word itself.
        while i > 0 && prompt_word_byte(buf.text[i - 1]) i -= 1;
        buf.cursor = i;
    } else {
        if buf.cursor >= buf.text.count return;
        i := buf.cursor;
        while i < buf.text.count && !prompt_word_byte(buf.text[i]) i += 1;
        while i < buf.text.count && prompt_word_byte(buf.text[i]) i += 1;
        buf.cursor = i;
    }
}

// Cuts to the end of the current line (ctrl-k) or from the start of it
// (ctrl-u); `to_end` says which. Ctrl-k with the cursor on the line break
// deletes the break itself, joining the next line up, as in readline.
prompt_cut :: (buf: *Prompt_Buffer, to_end: bool) {
    if to_end {
        end := prompt_find_newline(buf, buf.cursor);
        if end < 0 end = buf.text.count;
        count := end - buf.cursor;
        if count == 0 && end < buf.text.count count = 1;
        for i: 0 .. count - 1 array_ordered_remove_by_index(*buf.text, buf.cursor);
    } else {
        // From the start of the current line to the cursor.
        start := buf.cursor;
        while start > 0 && buf.text[start - 1] != cast(u8) #char "\n" start -= 1;
        for i: 0 .. buf.cursor - start - 1 {
            array_ordered_remove_by_index(*buf.text, start);
        }
        buf.cursor = start;
    }
}

// The byte range of the line the cursor sits on, the newline excluded.
prompt_current_line :: (buf: *Prompt_Buffer) -> (start: int, end: int) {
    start := buf.cursor;
    while start > 0 && buf.text[start - 1] != cast(u8) #char "\n" start -= 1;
    end := prompt_find_newline(buf, buf.cursor);
    if end < 0 end = buf.text.count;
    return start, end;
}

// The display cells from `start` up to the cursor (stops at the line break).
prompt_column :: (buf: *Prompt_Buffer, start: int, end: int) -> int {
    cells := 0;
    at := start;
    while at < buf.cursor && at < end {
        cells += prompt_byte_cells(buf.text[at]);
        at += prompt_char_size(buf, at);
    }
    return cells;
}

// The byte index on a line whose display column is `column`, clamped to the
// line end and kept on a character boundary.
prompt_column_byte :: (buf: *Prompt_Buffer, start: int, end: int, column: int) -> int {
    cells := 0;
    at := start;
    while at < end && cells < column {
        cells += prompt_byte_cells(buf.text[at]);
        at += prompt_char_size(buf, at);
        if at > end at = end;
    }
    return at;
}

// Moves the cursor to the same display column on the neighbouring line,
// clamped to that line's length. Up goes to the previous line, down to the
// next one.
prompt_move_vertical :: (buf: *Prompt_Buffer, down: bool) {
    line_start, line_end := prompt_current_line(buf);
    column := prompt_column(buf, line_start, line_end);

    if down {
        nl := prompt_find_newline(buf, line_end);
        if nl < 0 return; // the last line: nowhere to go
        next_start := nl + 1;
        next_nl := prompt_find_newline(buf, next_start);
        if next_nl < 0 next_nl = buf.text.count;
        buf.cursor = prompt_column_byte(buf, next_start, next_nl, column);
    } else {
        if line_start == 0 return; // the first line: nowhere to go
        // The previous line is the one above the newline at line_start - 1.
        prev_nl := line_start - 1;
        prev_start := 0;
        for i: 0 .. prev_nl - 1 {
            if buf.text[i] == cast(u8) #char "\n" prev_start = i + 1;
        }
        buf.cursor = prompt_column_byte(buf, prev_start, prev_nl, column);
    }
}

// --- drawing ---------------------------------------------------------------------

PROMPT_HEADER :: "jagent - type or paste the task";
PROMPT_LEGEND :: "enter/ctrl-d: submit   shift+enter (or alt+enter, ctrl-j): newline   arrows: move   ctrl-arrows: words   ctrl-k/u: cut   ctrl-c: quit";

// Advances the display (row, column) by one buffer byte, matching how
// prompt_draw renders it: \n breaks the line, \t is four spaces, other control
// bytes are drawn as one '?', and UTF-8 continuation bytes (10xxxxxx) add no
// width to the character they complete. Wrapping is deferred until the next
// printable cell, as a real terminal does - so a full line followed by \n
// advances one row, not two.
prompt_advance :: (b: u8, columns: int, row: *int, column: *int) {
    if b == cast(u8) #char "\n" {
        row.* += 1;
        column.* = 0;
        return;
    }
    if b >= 0x80 && (b & 0xC0) == 0x80 return; // UTF-8 continuation byte
    width := prompt_byte_cells(b);
    for w: 0 .. width - 1 {
        if column.* >= columns {
            row.* += 1;
            column.* = 0;
        }
        column.* += 1;
    }
}

// The prompt's frame: a header line, a window onto the buffer's display rows,
// and a footer pinned to the bottom of the screen. Every position is an
// absolute move (ESC[row;colH), so word wrap, tabs and long pastes never
// scroll the header away or drift off the cursor's cell. Note Jai's formatter
// takes plain '%' for arguments - C-style '%d' would print "<n>d" instead.
prompt_draw :: (buf: *Prompt_Buffer) {
    columns, rows := prompt_terminal_size();

    header_rows := (PROMPT_HEADER.count + columns - 1) / columns;
    footer_rows := (PROMPT_LEGEND.count + columns - 1) / columns;
    buffer_rows := rows - header_rows - footer_rows;
    if buffer_rows < 1 buffer_rows = 1;

    cursor_row, cursor_column := prompt_cursor_position(buf, columns);
    if buf.top_row < 0 buf.top_row = 0;
    if cursor_row < buf.top_row buf.top_row = cursor_row;
    if cursor_row >= buf.top_row + buffer_rows {
        buf.top_row = cursor_row - buffer_rows + 1;
    }
    park_row := header_rows + cursor_row - buf.top_row + 1;

    builder: String_Builder;
    append(*builder, "\x1b[2J\x1b[H");
    append(*builder, "\x1b[1m");
    append(*builder, PROMPT_HEADER);
    append(*builder, "\x1b[0m");

    append(*builder, tprint("\x1b[%;1H", header_rows + 1));
    row := 0;
    column := 0;
    for i: 0 .. buf.text.count - 1 {
        if row >= buf.top_row + buffer_rows break;
        b := buf.text[i];
        if row >= buf.top_row {
            if b == cast(u8) #char "\n" append(*builder, "\n");
            else if b == cast(u8) #char "\t" append(*builder, "    ");
            else if b < 32 append(*builder, "?");
            else append(*builder, b);
        }
        prompt_advance(b, columns, *row, *column);
    }

    append(*builder, tprint("\x1b[%;1H\x1b[90m%\x1b[0m", rows - footer_rows + 1, PROMPT_LEGEND));
    append(*builder, tprint("\x1b[%;%H", park_row, cursor_column + 1));

    frame := builder_to_string(*builder);
    prompt_out(frame);
    free(frame);
}

// Where the cursor sits, as a (row, column) pair in terminal cells, measured
// from the top of the buffer's first line (row 0 is the buffer's first line -
// the header is above it and the caller adds it).
prompt_cursor_position :: (buf: *Prompt_Buffer, columns: int) -> (row: int, column: int) {
    row := 0;
    column := 0;
    for i: 0 .. buf.cursor - 1 {
        prompt_advance(buf.text[i], columns, *row, *column);
    }
    return row, column;
}

// --- the walk ---------------------------------------------------------------------

// What the prompt ended with: the task, or nothing when it was cancelled.
Prompt_Result :: struct {
    task: string;
    submitted: bool;
}

// The whole prompt: raw mode, the key loop, the redraws, and the way out. The
// loop is driven by one key at a time; a TIMEOUT key (no input for a tenth of a
// second) is how a terminal resize gets noticed - the size is re-read and the
// frame redrawn, which is also what keeps the drawing correct after SIGWINCH.
prompt_run :: () -> Prompt_Result {
    term: Prompt_Terminal;
    if !prompt_terminal_begin(*term) {
        // No terminal to walk on: the caller falls back to the usage text.
        return .{ task = "", submitted = false };
    }
    defer prompt_terminal_end(*term);

    buf: Prompt_Buffer;
    columns, rows := prompt_terminal_size();

    // The frame is drawn once before the first key, and again on every key.
    prompt_draw(*buf);

    while true {
        key, b := prompt_read_key(*buf);

        if key == .TIMEOUT {
            // No key: re-check the size (a resize may have happened) and
            // redraw only when it changed.
            new_columns, new_rows := prompt_terminal_size();
            if new_columns != columns || new_rows != rows {
                columns = new_columns;
                rows = new_rows;
                prompt_draw(*buf);
            }
            continue;
        }

        if key == .CANCEL || key == .EOF {
            // Cancel: clear the prompt, leave the cursor on a fresh line.
            prompt_out("\x1b[2J\x1b[H");
            return .{ task = "", submitted = false };
        }

        if key == .SUBMIT {
            // Ctrl-D submits whatever is in the buffer - on an empty buffer
            // that is the same as cancelling, and the caller treats an empty
            // task as "nothing to do".
            prompt_out("\x1b[2J\x1b[H");
            return .{ task = to_text(buf.text), submitted = true };
        }

        if key == .ENTER {
            // Enter always submits (empty or not; the caller ignores an empty
            // task). Shift+enter / alt+enter / ctrl+j take the NEWLINE path.
            prompt_out("\x1b[2J\x1b[H");
            return .{ task = to_text(buf.text), submitted = true };
        }

        if key == .NEWLINE {
            prompt_insert_newline(*buf);
            prompt_draw(*buf);
            continue;
        }

        if key == .PASTED {
            // The whole bracketed paste was inserted at once: one redraw.
            prompt_draw(*buf);
            continue;
        }

        if key == .UP {
            prompt_move_vertical(*buf, false);
            prompt_draw(*buf);
            continue;
        }
        if key == .DOWN {
            prompt_move_vertical(*buf, true);
            prompt_draw(*buf);
            continue;
        }
        if key == .LEFT {
            prompt_move(*buf, -1);
            prompt_draw(*buf);
            continue;
        }
        if key == .RIGHT {
            prompt_move(*buf, 1);
            prompt_draw(*buf);
            continue;
        }
        if key == .WORD_LEFT {
            prompt_word_jump(*buf, -1);
            prompt_draw(*buf);
            continue;
        }
        if key == .WORD_RIGHT {
            prompt_word_jump(*buf, 1);
            prompt_draw(*buf);
            continue;
        }
        if key == .HOME {
            buf.cursor = 0;
            prompt_draw(*buf);
            continue;
        }
        if key == .END {
            buf.cursor = buf.text.count;
            prompt_draw(*buf);
            continue;
        }
        if key == .BACKSPACE {
            prompt_backspace(*buf);
            prompt_draw(*buf);
            continue;
        }
        if key == .DELETE {
            prompt_delete(*buf);
            prompt_draw(*buf);
            continue;
        }
        if key == .CUT_LINE {
            prompt_cut(*buf, b != -2);
            prompt_draw(*buf);
            continue;
        }

        if key == .NONE {
            // A printable byte, appended as it arrives. Bytes of a multi-byte
            // character come one at a time and in order, so the buffer stays
            // valid UTF-8. Control bytes other than the ones above (ctrl-a..z
            // beyond the handled ones) are ignored rather than inserted.
            if b >= 32 || b == cast(s32) #char "\t" {
                prompt_insert(*buf, cast(u8) b);
                prompt_draw(*buf);
            }
            continue;
        }

        // .IGNORE and anything else: swallowed, redraw not needed.
    }

    // Unreachable: the loop above only ends by returning.
    return .{ task = "", submitted = false };
}
