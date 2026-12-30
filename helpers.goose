// Shared path, text, and formatting helpers.
import std;
import sys;

namespace helpers;

// Parsed command-line target path: POSIX '/' splitting only (so '\' and ':' stay literal).
enum TargetPath {
    Empty,
    Root,
    Dot,
    Ok { parent: const u8[:], name: const u8[:] },
}

struct Bytes { n: i64 }
struct Elapsed { ns: i64 }

fn same_file(a: sys::FileId, b: sys::FileId) -> bool { a.dev == b.dev && a.ino == b.ino }

fn first_name(s: const u8[:]) -> const u8[:] { s[..sys::cstr_len(s)] }

// Calls F for each NUL-terminated name in a packed name buffer, keeping each trailing NUL.
fn each_name<F>(names: const u8[:]) {
    var at = 0;
    while at < names.len {
        let name = first_name(names[at..]);
        at += name.len;
        F(name);
    }
}

fn parse_target(path: const u8[:]) -> TargetPath {
    if path.len == 0 { return TargetPath.Empty; }
    var end = path.len;
    while end > 0 && path[end - 1] == '/' { end--; }
    if end == 0 { return TargetPath.Root; }
    var start = end;
    while start > 0 && path[start - 1] != '/' { start--; }
    let name = path[start..end];
    if name == "." || name == ".." { return TargetPath.Dot; }
    return TargetPath.Ok { parent: path[..start], name: name };
}

// Appends NUL-separated path parts with control characters escaped so filenames
// cannot inject terminal escape sequences.
fn append_path(out: u8[>..]&, dirs: const u8[:], name: const u8[:]) {
    let start = out.len;
    fn write(out: u8[>..]&, start: i64, part: const u8[:]) {
        for c in part {
            if c == 0 { if out.len > start && last(out) != '/' { out.push('/'); } }
            else if c < 32 || c == 127 { out.append("\\x"); format_uint(out, c, 16, 2, '0'); }
            else { out.push(c); }
        }
    }
    write(out, start, dirs);
    write(out, start, name);
}

fn escaped(path: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    append_path(out, "", path);
    return out;
}

fn plural(n: i64, one: const u8[:], many: const u8[:]) -> const u8[:] {
    if n == 1 { one } else { many }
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
