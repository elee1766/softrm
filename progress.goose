// What the user sees on stderr: the progress line, errors and the summary.
import std;
import os;
import sys;
import scan;

namespace progress;

let DRAW_EVERY = 100000000;        // nanoseconds
let BAR = 30;
let SECOND = 1000000000;
// The rate covers the time since the oldest mark. With one mark a second, that is the
// last 15 seconds.
let MARKS = 16;

// How many entries were deleted at some moment.
struct Mark { at: i64, deleted: i64 }
struct Bytes { n: i64 }
struct Elapsed { ns: i64 }

struct Display {
    quiet: bool,
    dry: bool,
    tty: bool = sys::is_tty(2),
    started: i64 = clock_ns(),
    drawn: i64 = 0,
    found: scan::Found = scan::Found { .. },
    marks: Mark[MARKS] = [Mark { at: 0, deleted: 0 }; MARKS],     // a ring
    oldest: i64 = 0,
    marked: i64 = 0,               // when the newest mark was made, or 0
}

// Appends NUL-terminated names as a path. Control characters are escaped, since a file
// name could otherwise send commands to the terminal.
fn append_part(out: u8[>..]&, start: i64, names: const u8[:]) {
    for c in names {
        if c == 0 { if out.len > start && last(out) != '/' { out.push('/'); } }
        else if c < 32 || c == 127 { out.append("\\x"); format_uint(out, c, 16, 2, '0'); }
        else { out.push(c); }
    }
}

fn append_path(out: u8[>..]&, dirs: const u8[:], name: const u8[:]) {
    let start = out.len;
    append_part(out, start, dirs);
    append_part(out, start, name);
}

fn path_text(dirs: const u8[:], name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    append_path(out, dirs, name);
    return out;
}

fn format(out: u8[>..]&, e: Elapsed) {
    let tenths = e.ns / 100000000;
    format(out, tenths / 10, ".", tenths % 10, "s");
}

// Like `du -h`: 1536 is "1.5K", 20480 is "20K".
fn format(out: u8[>..]&, b: Bytes) {
    let UNITS = ["", "K", "M", "G", "T"];
    var unit = 0;
    var tenths = b.n * 10;
    while tenths >= 10240 && unit < UNITS.len - 1 { tenths /= 1024; unit++; }
    if unit == 0 || tenths >= 100 { format(out, tenths / 10, UNITS[unit]); }
    else { format(out, tenths / 10, ".", tenths % 10, UNITS[unit]); }
}

fn clear_line(d: Display&) -> const u8[:] { if d.tty { "\r\x1b[K" } else { "" } }

fn report_path(d: Display&, prefix: const u8[:], dirs: const u8[:], name: const u8[:], suffix: const u8[:], code: i32) {
    var line: u8[>..] = [];
    format(line, d.clear_line(), "softrm: ", prefix);
    append_path(line, dirs, name);
    line.append(suffix);
    if code != 0 { sys::strerror(code, line); }
    line.push('\n');
    write_stderr(line);
}

fn report_failure(d: Display&, dirs: const u8[:], name: const u8[:], code: i32) {
    d.report_path("cannot remove '", dirs, name, "': ", code);
}

fn report_skip(d: Display&, dirs: const u8[:], name: const u8[:]) {
    d.report_path("skipping '", dirs, name, "', since it's on a different device", 0);
}

// Shows what is about to be deleted and asks. Waits up to a second for the full count.
fn confirm(d: Display&, targets: scan::Target[>..]&) -> bool {
    let asked = clock_ns();
    while !d.found.done && clock_ns() - asked < 1000000000 { d.receive(); sleep_ms(5); }
    var text: u8[>..] = [];
    for t, i in targets {
        if i == 10 { format(text, "softrm: and ", targets.len - 10, " more\n"); break; }
        var dir: u8[>..] = [];
        sys::path_of(t.fd, dir);
        dir.push(0);
        text.append("softrm: '");
        append_path(text, dir, t.name[..t.name.len - 1]);
        text.append("'\n");
    }
    format(text, "softrm: remove ", targets.len, if targets.len == 1 { " argument" } else { " arguments" }, " recursively (",
           d.found.entries, if d.found.done { "" } else { "+" }, if d.found.entries == 1 { " entry" } else { " entries" }, ")? [y/N] ");
    write_stderr(text);
    var answer: u8[>..] = [];
    read_line(answer);
    // The time spent asking is not part of the delete.
    d.started = clock_ns();
    return answer == "y" || answer == "Y" || answer == "yes";
}

fn receive(d: Display&) {
    loop {
        let f, ok = qpoll<scan::Found>();
        guard ok else { return; }
        d.found = f;
    }
}

// Entries deleted per second lately.
fn rate(d: Display&, now: i64, deleted: i64) -> i64 {
    if d.marked == 0 {
        d.marks = [Mark { at: d.started, deleted: 0 }; MARKS];
        d.marked = d.started;
    } else if now - d.marked >= SECOND {
        d.marks[d.oldest] = Mark { at: now, deleted: deleted };
        d.oldest = (d.oldest + 1) % MARKS;
        d.marked = now;
    }
    let from = d.marks[d.oldest];
    return (deleted - from.deleted) * 1000 / max(1, (now - from.at) / 1000000);
}

fn draw(d: Display&, deleted: i64) {
    guard d.tty && !d.quiet else { return; }
    let now = clock_ns();
    guard now - d.drawn >= DRAW_EVERY else { return; }
    d.drawn = now;
    d.receive();
    let rate = d.rate(now, deleted);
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
    if d.quiet { return; }
    var line: u8[..256] = [];
    if d.dry {
        format(line, d.clear_line(), "would remove ", d.found.entries, if d.found.entries == 1 { " entry\n" } else { " entries\n" });
        write_stderr(line);
        return;
    }
    // An error has already said why.
    if deleted == 0 { write_stderr(d.clear_line()); return; }
    format(line, d.clear_line(), "removed ", deleted, if deleted == 1 { " entry" } else { " entries" });
    if sized { format(line, " (", Bytes { n: bytes }, ")"); }
    format(line, " in ", Elapsed { ns: clock_ns() - d.started }, "\n");
    write_stderr(line);
}
