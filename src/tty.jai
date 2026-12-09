// Whether the harness is talking to a terminal.
//
// ANSI styles are a terminal convenience; piped output stays plain. `test.sh`
// captures output through pipes, which is how its assertions about the
// transcript see uncolored text.
#if OS == .WINDOWS {
    stdout_is_tty :: () -> bool { return false; }
} else {
    libc :: #system_library "c"; @native(external)
    c_isatty :: (fd: s32) -> s32 #foreign libc "isatty";
    stdout_is_tty :: () -> bool { return c_isatty(1) != 0; }
}
