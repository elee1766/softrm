// What the user sees on stderr: confirmation prompt, progress line, errors, and summary.
import helpers;
import os;
import std;

namespace ui;

let DRAW_EVERY = 100000000;        // nanoseconds
let BAR = 30;
let SECOND = 1000000000;
// The rate covers the time since the oldest mark. With one mark a second, that is the
// last 15 seconds.
let MARKS = 16;

// How many entries were deleted at some moment.
struct Mark { at: i64, deleted: i64 }

enum Issue { Skip, Errno { code: i32 } }

struct Display {
    quiet: bool,
    dry: bool,
    tty: bool = helpers::is_tty(2),
    started: i64 = clock_ns(),
    drawn: i64 = 0,
    found: helpers::Found = helpers::Found { .. },
    marks: Mark[MARKS] = [Mark { at: 0, deleted: 0 }; MARKS],     // a ring
    oldest: i64 = 0,
    marked: i64 = 0,               // when the newest mark was made, or 0
}

fn clear_line(d: Display&) -> const u8[:] { if d.tty { "\r\x1b[K" } else { "" } }

fn report_issue(d: Display&, dirs: const u8[:], name: const u8[:], issue: Issue) {
    var line: u8[>..] = [];
    let verb = match issue { Skip => "skipping '", Errno _ => "cannot remove '" };
    format(line, d.clear_line(), "softrm: ", verb);
    helpers::append_path(line, dirs, name);
    match issue {
        Skip => line.append("', since it's on a different device\n"),
        Errno e => { line.append("': "); helpers::strerror(e.code, line); line.push('\n'); },
    }
    write_stderr(line);
}

// Shows what is about to be deleted and asks. Waits up to a second for the full count.
fn confirm(d: Display&, targets: helpers::Target[>..]&) -> bool {
    let asked = clock_ns();
    while !d.found.done && clock_ns() - asked < 1000000000 { d.receive(); sleep_ms(5); }
    var text: u8[>..] = [];
    for t, i in targets {
        if i == 10 { format(text, "softrm: and ", targets.len - 10, " more\n"); break; }
        var dir: u8[>..] = [];
        helpers::path_of(t.fd, dir);
        dir.push(0);
        text.append("softrm: '");
        helpers::append_path(text, dir, t.name[..t.name.len - 1]);
        text.append("'\n");
    }
    format(text, "softrm: remove ", targets.len, helpers::plural(targets.len, " argument", " arguments"),
           " recursively (", d.found.entries, if d.found.done { "" } else { "+" },
           helpers::plural(d.found.entries, " entry", " entries"), ")? [y/N] ");
    write_stderr(text);
    var answer: u8[>..] = [];
    read_line(answer);
    // The time spent asking is not part of the delete.
    d.started = clock_ns();
    return answer == "y" || answer == "Y" || answer == "yes";
}

fn receive(d: Display&) {
    loop {
        let f, ok = qpoll<helpers::Found>();
        guard ok else { return; }
        d.found = f;
    }
}

fn draw(d: Display&, deleted: i64) {
    guard d.tty && !d.quiet else { return; }
    let now = clock_ns();
    guard now - d.drawn >= DRAW_EVERY else { return; }
    d.drawn = now;
    d.receive();
    if d.marked == 0 {
        d.marks = [Mark { at: d.started, deleted: 0 }; MARKS];
        d.marked = d.started;
    } else if now - d.marked >= SECOND {
        d.marks[d.oldest] = Mark { at: now, deleted: deleted };
        d.oldest = (d.oldest + 1) % MARKS;
        d.marked = now;
    }
    let from = d.marks[d.oldest];
    let rate = (deleted - from.deleted) * 1000 / max(1, (now - from.at) / 1000000);
    // Without auto-wrap, a line too long for the terminal is cut off, not broken in two.
    var line: u8[..256] = [];
    format(line, d.clear_line(), "\x1b[?7l");
    if d.dry {
        format(line, d.found.entries, " found");
    } else if !d.found.done {
        format(line, deleted, " removed, ", max(d.found.entries, deleted), " found, ", rate, "/s");
    } else {
        let total = max(1, d.found.entries);
        let left = (total - deleted) / max(1, rate);
        let filled = deleted * BAR / total;
        line.push('[');
        push_n(line, '#', filled);
        push_n(line, '-', BAR - filled);
        format(line, "] ", deleted * 100 / total, "% ", deleted, "/", total, " ", rate, "/s");
        if rate > 0 { format(line, " ETA ", left / 60, ":"); format_int(line, left % 60, 10, 2, '0'); }
    }
    line.append("\x1b[?7h");
    write_stderr(line);
}

fn finish(d: Display&, deleted: i64, sized: bool, bytes: i64) {
    d.receive();
    guard !d.quiet else { return; }
    var line: u8[..256] = [];
    if d.dry {
        format(line, d.clear_line(), "would remove ", d.found.entries,
               helpers::plural(d.found.entries, " entry\n", " entries\n"));
        write_stderr(line);
        return;
    }
    // An error has already said why.
    if deleted == 0 { write_stderr(d.clear_line()); return; }
    format(line, d.clear_line(), "removed ", deleted, helpers::plural(deleted, " entry", " entries"));
    if sized { format(line, " (", helpers::Bytes { n: bytes }, ")"); }
    format(line, " in ", helpers::Elapsed { ns: clock_ns() - d.started }, "\n");
    write_stderr(line);
}
