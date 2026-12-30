// Shared Linux syscall bindings (inlined from sys.h), core types, and path/formatting helpers.
// All strings in Goose are ordinary length-delimited byte slices; sys.h handles C NULs.
import std;

namespace helpers;

let ENOENT: i32 = 2;
let ENOTDIR: i32 = 20;
let ESTALE: i32 = 116;

// Which directory this is, and through which mount it was reached.
struct FileId { dev: u64, ino: u64, mount: u64 }

// Something to delete: `name` in the open directory `fd`, which the user called `parent`.
struct Target { fd: i32, parent: u8[varint], name: u8[varint] }

// How much the scanner has found so far.
struct Found { entries: i64 = 0, done: bool = false }

enum Kind { File, Dir, Err { code: i32 } }

// Parsed command-line target path: POSIX '/' splitting only (so '\' and ':' stay literal).
enum TargetPath {
    Empty,
    Root,
    Dot,
    Ok { parent: const u8[:], name: const u8[:] },
}

struct Bytes { n: i64 }
struct Elapsed { ns: i64 }

extern fn open_dir(parent: i32, name: const u8[:]) -> i32 = "srm_open_dir";
extern fn open_path(path: const u8[:]) -> i32 = "srm_open_path";
extern fn open_parent(fd: i32) -> i32 = "srm_open_parent";
extern fn close(fd: i32) = "srm_close";
extern fn identify(fd: i32, out: FileId&) -> i32 = "srm_identify";
extern fn is_dir(parent: i32, name: const u8[:]) -> i32 = "srm_is_dir";
extern fn is_mount_point(fd: i32) -> bool = "srm_is_mount_point";
extern fn getdents(fd: i32, buf: u8[:]) -> i64 = "srm_getdents";
extern fn unlink(dir: i32, name: const u8[:]) -> i32 = "srm_unlink";
extern fn unlink_sized(dir: i32, name: const u8[:], bytes: i64&) -> i32 = "srm_unlink_sized";
extern fn rmdir(dir: i32, name: const u8[:]) -> i32 = "srm_rmdir";
extern fn raise_fd_limit() = "srm_raise_fd_limit";
extern fn is_tty(fd: i32) -> bool = "srm_is_tty";
extern fn path_of(fd: i32, out: u8[>..]&) = "srm_path_of";
extern fn strerror(code: i32, out: u8[>..]&) = "srm_strerror";
extern fn cstr_len(s: const u8[:]) -> i64 = "srm_cstr_len";

fn entry_kind(parent: i32, name: const u8[:]) -> Kind {
    let r = is_dir(parent, name);
    match r {
        1 => Kind.Dir,
        0 => Kind.File,
        _ => Kind.Err { code: -r },
    }
}

fn same_file(a: FileId, b: FileId) -> bool { a.dev == b.dev && a.ino == b.ino }

// Trims NUL padding from a kernel dirent name.
fn cstr(s: const u8[:]) -> const u8[:] { s[..cstr_len(s)] }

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

// Appends bytes with control characters escaped so filenames cannot inject terminal escapes.
fn append_escaped(out: u8[>..]&, s: const u8[:]) {
    for c in s {
        if c < 32 || c == 127 { out.append("\\x"); format_uint(out, c, 16, 2, '0'); }
        else { out.push(c); }
    }
}

fn append_path(out: u8[>..]&, dirs: const u8[:], name: const u8[:]) {
    append_escaped(out, dirs);
    if dirs.len > 0 && name.len > 0 && last(dirs) != '/' { out.push('/'); }
    append_escaped(out, name);
}

fn escaped(path: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    append_escaped(out, path);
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
