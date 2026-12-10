// The second tool: ask_user. A questionnaire the harness runs on the terminal.
//
// The model fills it in: one or more pages, each a list of questions - pick
// one, pick many, or type free text - and the last page a summary with a
// submit button. The user walks the pages with the arrow keys, picks an option
// with the number keys (Space toggles on a multi question), types text, and
// submits from the summary. What comes back to the model is the transcript:
// one line per answer, plus "no answer" for whatever was skipped.
//
// The schema is a single JSON *string* property ("questions") - a schema
// inside a schema - because the tools array has to stay valid for every
// endpoint and a nested object schema per question is more than the wire
// needs. The model writes one JSON document into one string property;
// parse_questions reads it back.
//
// Raw mode: the terminal is switched to raw (no line editing, no echo) for
// the duration of the questionnaire and restored on the way out - a cancel,
// an EOF, a failed tcsetattr: every exit path goes through the same defer. A questionnaire that
// cannot run on a terminal - jagent is piped, or there is no tty at all -
// answers right away with "no answer", which is also what the tests exercise:
// the tool never blocks on input that can never come.

Ask_Question :: struct {
    prompt: string;
    kind: string;     // "single" (pick one), "multi" (toggle any), "text" (free text)
    options: [..] string;
    default: int;     // preselected option index, -1 for none
    value: string;    // the answer: the picked option (single) or the typed text (text)
    chosen: [..] int; // the toggled option indexes (multi)
}

Ask_Page :: struct {
    title: string;
    questions: [..] Ask_Question;
}

// --- the raw terminal ---------------------------------------------------------

// One questionnaire session: the saved terminal state, restored by
// ask_terminal_end whatever the walk ended with.
Ask_Terminal :: struct {
    saved: Posix.termios;
    active: bool;
}

ask_terminal_begin :: (term: *Ask_Terminal) -> bool {
    term.active = false;
    if Posix.tcgetattr(0, *term.saved) != 0 return false;
    if Posix.tcsetattr(0, Posix.TCSANOW, *term.saved) != 0 return false;

    // Raw on the input side - that is what makes a key-by-key walk possible:
    // no echo, no line buffering, no signal handling (ctrl-c is a key here,
    // not a death). VMIN 1 / VTIME 0: read() blocks until at least one byte
    // arrives.
    raw := term.saved;
    raw.c_iflag &= ~(Posix.IGNBRK | Posix.BRKINT | Posix.PARMRK | Posix.INPCK | Posix.ISTRIP);
    raw.c_lflag &= ~(Posix.ECHO | Posix.ECHONL | Posix.ICANON | Posix.IEXTEN | Posix.ISIG);
    raw.c_cc[Posix.VMIN] = 1;
    raw.c_cc[Posix.VTIME] = 0;

    // The output side stays cooked, and that is deliberate: cfmakeraw clears
    // OPOST, and with OPOST the driver stops mapping NL to CR-NL (ONLCR). A
    // page drawn as "...\n...\n" then leaves the cursor wherever the last
    // line ended instead of at column 0, so every line after the first starts
    // further right than the one before it - the questionnaire used to render
    // as a staircase. ask_out writes bare \n everywhere (see ask_out), so the
    // driver has to do the CR itself.
    raw.c_oflag |= Posix.OPOST | Posix.ONLCR;
    raw.c_oflag &= ~Posix.OCRNL; // a newline must move left, not right

    if Posix.tcsetattr(0, Posix.TCSANOW, *raw) != 0 return false;

    term.active = true;
    return true;
}

ask_terminal_end :: (term: *Ask_Terminal) {
    if !term.active return;
    Posix.tcsetattr(0, Posix.TCSANOW, *term.saved);
    term.active = false;
}

// Writes one string straight to stdout. write_string is unbuffered, so the
// raw walk never mixes with the buffered print() stream the transcript uses.
//
// Newlines go out bare ("\n"): ask_terminal_begin keeps OPOST|ONLCR on, so the
// driver turns each one into CR+LF and the cursor lands at column 0. Writing
// "\r\n" here would double up the carriage returns, and clearing OPOST would
// make every line start where the previous one ended.
ask_out :: (text: string) {
    write_string(text);
}

// Clears the screen and homes the cursor; every draw starts with this, so a
// redraw replaces the previous page instead of scrolling it away.
ask_clear :: () {
    ask_out("\x1b[2J\x1b[H");
}

// --- reading keys ---------------------------------------------------------------

// Reads one byte from stdin, blocking. The terminal is in raw mode by then, so
// the byte is a key, not a line. -1 at end of input or on a hard error.
ask_read_byte :: () -> s32 {
    b: u8;
    while true {
        n := Posix.read(0, *b, 1);
        if n == 1 return cast(s32) b;
        if n < 0 {
            // EINTR: a signal came in; the questionnaire just keeps waiting.
            if Posix.errno() == Posix.EINTR continue;
            return -1;
        }
        return -1; // end of input
    }
}

// Whether a key is already waiting, without consuming it. The one thing this
// disambiguates is ESC: alone it is the cancel key, followed by "[" it opens
// an arrow sequence whose bytes follow immediately.
ask_key_waiting :: (milliseconds: s32) -> bool {
    p: Posix.pollfd;
    p.fd = 0;
    p.events = Posix.POLLIN;
    return Posix.poll(*p, 1, milliseconds) == 1;
}

// The key codes the walk understands, beyond plain bytes (which come back as
// themselves: numbers, letters, space, ...).
Ask_Key :: enum {
    NONE;        // a plain byte; its code rides along in the second return
    ENTER;       // 13 / 10
    TAB;         // 9
    BACKTAB;     // shift-tab, ESC [ Z
    UP;
    DOWN;
    LEFT;
    RIGHT;
    BACKSPACE;   // 127 / 8
    ESC;
    CANCEL;      // ctrl-c
    IGNORE;      // an escape sequence this walk does not know: skipped, never typed
    EOF;         // the input stream ended: the questionnaire cancels
}

// Reads one key. Arrow sequences are reassembled here (ESC [ A and friends)
// because raw mode delivers their three bytes one at a time.
ask_read_key :: () -> Ask_Key, s32 {
    b := ask_read_byte();
    if b < 0 return .EOF, -1;
    if b == 13 || b == 10 return .ENTER, b;
    if b == 9 return .TAB, b;
    if b == 127 || b == 8 return .BACKSPACE, b;
    if b == 3 return .CANCEL, b; // ctrl-c
    if b != 27 return .NONE, b;  // a plain byte

    // ESC: alone it cancels; followed by [ (or the older ESC O) it opens a
    // sequence. The 30 ms wait covers the gap between the sequence's bytes.
    if !ask_key_waiting(30) return .ESC, b;

    open := ask_read_byte();
    if open != cast(s32) #char "[" && open != cast(s32) #char "O" return .ESC, b;
    seq := ask_read_byte();
    if seq == cast(s32) #char "A" return .UP, seq;
    if seq == cast(s32) #char "B" return .DOWN, seq;
    if seq == cast(s32) #char "C" return .RIGHT, seq;
    if seq == cast(s32) #char "D" return .LEFT, seq;
    if seq == cast(s32) #char "Z" return .BACKTAB, seq;
    // An unknown sequence (function keys, page up, ...): swallowed, so its
    // bytes never reach a question as typed characters.
    return .IGNORE, seq;
}

// --- parsing the model's questions ------------------------------------------------

// The questions document into pages. The model's JSON is checked, not
// trusted: a question with no prompt is dropped, options are capped at nine
// (the number keys reach them), the default is clamped into range, and a
// broken document answers with an error the model can read and fix - the
// questionnaire itself never fails on bad input.
parse_questions :: (text: string) -> (pages: [..] Ask_Page, error_message: string) {
    doc, error := from_json(Json_Value, text);
    if error.kind != .NONE {
        problem := sprint("the questions document is not valid JSON: %", error.message);
        free_json(*error);
        return pages, problem;
    }
    defer free_json(*doc);

    list := json_member(*doc, "pages");
    if list == null || list.kind != .ARRAY || json_count(list) == 0 {
        return pages, copy_string("the questions document carries no pages");
    }

    for i: 0 .. json_count(list) - 1 {
        page_value := json_at(list, i);
        if page_value == null continue;

        page: Ask_Page;
        page.title = json_text(json_member(page_value, "title"));
        if page.title.count == 0 page.title = tprint("Page %", i + 1);

        questions := json_member(page_value, "questions");
        if questions != null && questions.kind == .ARRAY {
            for q: 0 .. json_count(questions) - 1 {
                q_value := json_at(questions, q);
                if q_value == null continue;

                question: Ask_Question;
                question.prompt = json_text(json_member(q_value, "prompt"));
                if question.prompt.count == 0 continue;

                kind := json_text(json_member(q_value, "kind"));
                if kind.count == 0 kind = "single";
                if kind != "single" && kind != "multi" && kind != "text" kind = "single";
                question.kind = kind;

                options := json_member(q_value, "options");
                if options != null && options.kind == .ARRAY {
                    count := json_count(options);
                    if count > 9 count = 9;
                    for o: 0 .. count - 1 {
                        option := json_text(json_at(options, o));
                        if option.count == 0 continue;
                        array_add(*question.options, option);
                    }
                }
                // A choice question needs options; without them it is a text
                // question, which is the only kind that can still be answered.
                if question.kind != "text" && question.options.count == 0 {
                    question.kind = "text";
                }

                question.default = -1;
                default_value := json_member(q_value, "default");
                if default_value != null && default_value.kind == .NUMBER {
                    number, ok := json_as_float64(default_value);
                    if ok && number >= 0 && number < cast(float64) question.options.count {
                        question.default = cast(int) number;
                    }
                }

                array_add(*page.questions, question);
            }
        }

        if page.questions.count > 0 array_add(*pages, page);
    }

    if pages.count == 0 {
        return pages, copy_string("the questions document carries no usable questions");
    }
    return pages, "";
}

// --- the transcript ---------------------------------------------------------------

// The answers, as the tool result: one line per question, in order. The model
// reads this like any other tool result.
format_answers :: (pages: [] Ask_Page) -> string {
    builder: String_Builder;
    append(*builder, "the user answered:\n");
    for pages {
        for question: it.questions {
            append(*builder, tprint("- % (%): ", question.prompt, question.kind));
            if question.kind == "text" {
                if question.value.count > 0 {
                    append(*builder, question.value);
                } else {
                    append(*builder, "no answer");
                }
            } else if question.kind == "multi" {
                if question.chosen.count == 0 {
                    append(*builder, "no answer");
                } else {
                    for question.chosen {
                        if it_index > 0 append(*builder, ", ");
                        append(*builder, question.options[it]);
                    }
                }
            } else {
                if question.value.count > 0 {
                    append(*builder, question.value);
                } else if question.default >= 0 && question.default < question.options.count {
                    append(*builder, question.options[question.default]);
                } else {
                    append(*builder, "no answer");
                }
            }
            append(*builder, "\n");
        }
    }
    return builder_to_string(*builder);
}

// --- the questionnaire walk --------------------------------------------------------

// Where the walk is: the current page, the current question on it, and the
// cursor for the multi questions.
Ask_Walk :: struct {
    pages: [..] Ask_Page;
    page: int;
    question: int;
    option_cursor: int; // for multi: which option is highlighted
    summary_selected: bool; // the submit button on the summary page
}

// Keeps an index inside 0..count-1, wrapping around.
ask_wrap :: (index: int, count: int) -> int {
    if count == 0 return 0;
    index %= count;
    if index < 0 index += count;
    return index;
}

// The question one step above the current one, moving walk.page when the page
// runs out: the previous question on the page, or - when the current one is
// the page's first - the previous page's last question. The very first
// question has no question above it; the walk stays where it is.
ask_question_before :: (walk: *Ask_Walk) -> int {
    if walk.question > 0 return walk.question - 1;
    if walk.page > 0 {
        walk.page -= 1;
        return walk.pages[walk.page].questions.count - 1;
    }
    return walk.question;
}

// The question one step below the current one, moving walk.page when the page
// runs out: the next question on the page, or - when the current one is the
// page's last - the next page's first question. The very last question has no
// question below it; the walk stays where it is.
ask_question_after :: (walk: *Ask_Walk) -> int {
    if walk.question < walk.pages[walk.page].questions.count - 1 return walk.question + 1;
    if walk.page < walk.pages.count - 1 {
        walk.page += 1;
        return 0;
    }
    return walk.question;
}

// Draws one question page: the title, every question with its options, and
// the key legend. The current question is marked; a redraw replaces the
// whole screen.
ask_draw_page :: (walk: *Ask_Walk) {
    page := walk.pages[walk.page];
    ask_clear();

    title := page.title;
    if title.count == 0 title = "Questions";
    ask_out(tprint("\x1b[1m% (\x1b[0m%/\x1b[1m%)\x1b[0m\n\n", title, walk.page + 1, walk.pages.count));

    for i: 0 .. page.questions.count - 1 {
        question := page.questions[i];
        current := i == walk.question;

        marker := "  ";
        if current marker = "> ";

        ask_out(tprint("%\x1b[1m% %\x1b[0m\n", marker, i + 1, question.prompt));

        if question.kind == "text" {
            shown := question.value;
            if shown.count == 0 shown = "(type your answer, Enter when done)";
            if current shown = tprint("%_", shown); // the typing cursor
            ask_out(tprint("    %\n", shown));
        } else {
            for o: 0 .. question.options.count - 1 {
                picked := false;
                if question.kind == "single" {
                    picked = question.value == question.options[o];
                } else {
                    for chosen: question.chosen if chosen == o picked = true;
                }

                box := "[ ]";
                if picked box = "[x]";
                cursor := " ";
                if current && question.kind == "multi" && o == walk.option_cursor cursor = ">";

                ask_out(tprint("    % % % %\n", cursor, o + 1, box, question.options[o]));
            }
            if question.kind == "single" && question.value.count == 0 && question.default >= 0 && question.default < question.options.count {
                ask_out(tprint("    (default: %)\n", question.options[question.default]));
            }
        }
    }

    ask_out(tprint(
        "\n\x1b[90m%\x1b[0m\n",
        "up-down: question/option   left-right: option or page   number: pick/toggle   space: toggle   enter: next   esc: cancel"));
}

// Draws the summary page: every answer in order and the submit button. Enter
// submits (the button is always the selected control - there is nothing else
// to move to), esc cancels, left goes back to the questions.
ask_draw_summary :: (walk: *Ask_Walk) {
    ask_clear();
    ask_out("\x1b[1mSummary\x1b[0m\n\n");

    for pages: walk.pages {
        for question: pages.questions {
            ask_out(tprint("  \x1b[90m%:\x1b[0m ", question.prompt));
            if question.kind == "text" {
                if question.value.count > 0 ask_out(question.value);
                else ask_out("\x1b[90mno answer\x1b[0m");
            } else if question.kind == "multi" {
                if question.chosen.count > 0 {
                    for i: 0 .. question.chosen.count - 1 {
                        if i > 0 ask_out(", ");
                        ask_out(question.options[question.chosen[i]]);
                    }
                } else ask_out("\x1b[90mno answer\x1b[0m");
            } else {
                if question.value.count > 0 ask_out(question.value);
                else if question.default >= 0 && question.default < question.options.count ask_out(tprint("default: %", question.options[question.default]));
                else ask_out("\x1b[90mno answer\x1b[0m");
            }
            ask_out("\n");
        }
    }

    ask_out("\n");
    if walk.summary_selected ask_out("\x1b[7m\x1b[1m[ Submit ]\x1b[0m\n");
    else ask_out("\x1b[1m[ Submit ]\x1b[0m\n");
    ask_out(tprint("\n\x1b[90m%\x1b[0m\n", "enter: submit   esc: cancel   left: back to the questions"));
}

// The whole questionnaire: the walk over the pages, ending in the submit.
// Returns the answers text for the tool result.
ask_run :: (pages: [..] Ask_Page) -> string {
    term: Ask_Terminal;
    if !ask_terminal_begin(*term) {
        // No terminal to walk on: the model hears that the user never saw the
        // questions, instead of the run hanging on input that cannot come.
        return "no answer: the questionnaire could not run - stdin/stdout is not a terminal\n";
    }
    defer ask_terminal_end(*term);

    walk: Ask_Walk;
    walk.pages = pages;
    walk.summary_selected = true;

    submitted := false;

    while true {
        if walk.page >= walk.pages.count {
            // Past the last page: the summary, with its submit button.
            ask_draw_summary(*walk);
        } else {
            ask_draw_page(*walk);
        }

        key, b := ask_read_key();

        if walk.page >= walk.pages.count {
            // --- on the summary page ---
            if key == .ENTER {
                submitted = true;
                break;
            }
            if key == .ESC || key == .CANCEL || key == .EOF {
                submitted = false;
                break;
            }
            if key == .LEFT || key == .BACKTAB {
                walk.page = walk.pages.count - 1;
                walk.question = walk.pages[walk.page].questions.count - 1;
            }
            continue;
        }

        // --- on a question page ---
        //
        // Vertical moves the option cursor on a multi question and the question
        // elsewhere; at the first option Up and at the last option Down leave
        // the option list for the neighbouring question (ask_question_before /
        // ask_question_after). Horizontal is contextual (the option cursor on a
        // multi question, pages everywhere else), numbers pick or toggle, Enter
        // walks forward, Esc cancels.

        if key == .ESC || key == .CANCEL || key == .EOF {
            submitted = false;
            break;
        }

        question := walk.pages[walk.page].questions[walk.question];
        multi := question.kind == "multi";

        if key == .UP || key == .DOWN {
            move := 1;
            if key == .UP move = -1;
            if multi && question.options.count > 0 {
                // Up at the first option, down at the last one: leave the
                // option list and move to the neighbouring question - the
                // previous question's last option going up, the next
                // question's first option going down, across the page edge
                // too. The old walk wrapped the cursor inside the options,
                // which made a multi question an escape hole: up and down
                // could never reach the question above or below.
                if key == .UP && walk.option_cursor == 0 {
                    walk.question = ask_question_before(*walk);
                    // Land on the question moved to, on its last option, so
                    // the cursor keeps travelling upwards. A question without
                    // options (text) has none to land on; the cursor rests 0.
                    above := walk.pages[walk.page].questions[walk.question];
                    walk.option_cursor = cast(int) above.options.count - 1;
                    if walk.option_cursor < 0 walk.option_cursor = 0;
                    continue;
                }
                if key == .DOWN && walk.option_cursor == cast(int) question.options.count - 1 {
                    walk.question = ask_question_after(*walk);
                    walk.option_cursor = 0;
                    continue;
                }
                walk.option_cursor = ask_wrap(walk.option_cursor + move, question.options.count);
            } else {
                walk.question = ask_wrap(walk.question + move, walk.pages[walk.page].questions.count);
                walk.option_cursor = 0;
            }
            continue;
        }
        if key == .LEFT || key == .RIGHT {
            if multi && question.options.count > 0 {
                move := 1;
                if key == .LEFT move = -1;
                walk.option_cursor = ask_wrap(walk.option_cursor + move, question.options.count);
            } else if key == .LEFT {
                if walk.page > 0 {
                    walk.page -= 1;
                    walk.question = 0;
                    walk.option_cursor = 0;
                }
            } else {
                if walk.page < walk.pages.count - 1 {
                    walk.page += 1;
                    walk.question = 0;
                    walk.option_cursor = 0;
                } else {
                    walk.page = walk.pages.count; // the summary
                }
            }
            continue;
        }
        if key == .ENTER || key == .TAB {
            if walk.question < walk.pages[walk.page].questions.count - 1 {
                walk.question += 1;
                walk.option_cursor = 0;
            } else if walk.page < walk.pages.count - 1 {
                walk.page += 1;
                walk.question = 0;
                walk.option_cursor = 0;
            } else {
                walk.page = walk.pages.count; // the summary
            }
            continue;
        }

        if question.kind == "text" {
            if key == .NONE && b >= 32 && b != 127 {
                // A printable byte, appended as it arrives. Bytes of a
                // multi-byte character come one at a time and in order, so
                // the value stays valid UTF-8.
                builder: String_Builder;
                append(*builder, question.value);
                append(*builder, cast(u8) b);
                question.value = builder_to_string(*builder);
                walk.pages[walk.page].questions[walk.question] = question;
            } else if key == .BACKSPACE {
                if question.value.count > 0 question.value.count -= 1;
                walk.pages[walk.page].questions[walk.question] = question;
            }
            continue;
        }

        if key == .NONE && b >= cast(s32) #char "1" && b <= cast(s32) #char "9" {
            index := cast(int) (b - cast(s32) #char "1");
            if index < question.options.count {
                if question.kind == "single" {
                    question.value = question.options[index];
                    walk.pages[walk.page].questions[walk.question] = question;
                    // A pick moves to the next question, like a wizard.
                    if walk.question < walk.pages[walk.page].questions.count - 1 {
                        walk.question += 1;
                    } else if walk.page < walk.pages.count - 1 {
                        walk.page += 1;
                        walk.question = 0;
                    }
                    walk.option_cursor = 0;
                } else {
                    // multi: toggle the option, and move the cursor with it.
                    found := -1;
                    for i: 0 .. question.chosen.count - 1 if question.chosen[i] == index found = i;
                    if found >= 0 {
                        array_ordered_remove_by_index(*question.chosen, found);
                    } else {
                        array_add(*question.chosen, index);
                    }
                    walk.option_cursor = index;
                    walk.pages[walk.page].questions[walk.question] = question;
                }
            }
            continue;
        }

        if multi && key == .NONE && b == cast(s32) #char " " {
            // Space toggles the option under the cursor.
            found := -1;
            for i: 0 .. question.chosen.count - 1 if question.chosen[i] == walk.option_cursor found = i;
            if found >= 0 {
                array_ordered_remove_by_index(*question.chosen, found);
            } else {
                array_add(*question.chosen, walk.option_cursor);
            }
            walk.pages[walk.page].questions[walk.question] = question;
        }
    }

    if !submitted {
        return "the user cancelled the questionnaire; no answers were collected\n";
    }
    return format_answers(walk.pages);
}

// --- the tool ------------------------------------------------------------------------

// ask_user: run the questionnaire the model described. The arguments carry
// the questions document as one JSON string ("questions").
run_ask :: (call: Tool_Call) -> string {
    pages, problem := parse_questions(call.questions);
    if problem.count > 0 return tprint("error: %\n", problem);
    return ask_run(pages);
}
