// Scanner thread + foreground remover: the scanner lists trees depth-first into packed
// variable-mode Event.. batches while the remover deletes entries in order.
// Deleting several entries at once with threads or io_uring was slower on btrfs and ext4.
import binary;
import helpers;
import os;
import std;
import ui;

namespace engine;

// Variable-mode events packed tightly into a Batch: Leave and End are 1 byte each,
// while Enter stores its directory's filenames as a packed u8[varint][] array.
enum Event {
    Start { fd: i32, parent: u8[varint] },         // a target; what follows is inside `fd`
    Enter { id: helpers::FileId, name: u8[varint], files: u8[varint][] },
    Leave,
    File { name: u8[varint] },                     // a target that is not a directory
    Stub { name: u8[varint] },                     // an empty btrfs placeholder, see below
    Skipped { name: u8[varint] },                  // different filesystem, mount, or subvolume
    Failed { name: u8[varint], code: i32 },        // could not open or list
    End,
}

// A flat contiguous chunk of packed variable-size events sent over the thread queue.
struct Batch { events: Event..[] }

// Sent back by the remover so queued batches take bounded memory.
struct Consumed { bytes: i64 }

let MAX_WAITING = 256 << 20;
let BATCH_BYTES = 64 << 10;
let REPORT_BYTES = 1 << 20;
let REPORT_EVERY = 20000000;    // nanoseconds
let MS = 1000000;
let DT_UNKNOWN: u8 = 0;
let DT_DIR: u8 = 4;
// Inode of the empty directory btrfs shows where a snapshot lacks a nested subvolume.
let BTRFS_STUB: u64 = 2;

// ---- Scanner (runs on worker thread) ----

struct Span { at: i64, len: i64 }
struct ScanFrame { fd: i32, first_dir: i64, next_dir: i64, first_byte: i64 }

root struct Scanner {
    stack: ScanFrame[>..<] = [],
    dirs: Span[>..<] = [],          // pending subdir slices into `names`
    names: u8[>..<] = [],           // raw bytes of pending subdir names
    files: u8[varint][>..] = [],    // packed filenames in the current directory
    batch: Event..[>..] = [],       // packed outgoing events awaiting flush
    buf: u8[>..] = [],
    top: helpers::FileId = helpers::FileId { 0, 0, 0 },
    found: i64 = 0,
    ops: i64 = 0,
    flushed: i64 = clock_ns(),
    waiting: i64 = 0,               // bytes sent and not yet consumed
}

fn flush(s: Scanner&, force: bool) {
    let n = bytes_of(s.batch).len;
    s.ops++;
    let full = force || n >= BATCH_BYTES;
    guard full || (s.ops & 63) == 0 else { return; }
    let now = clock_ns();
    let due = now - s.flushed >= REPORT_EVERY;
    guard full || due else { return; }
    if n > 0 {
        while s.waiting > MAX_WAITING { s.waiting -= qget<Consumed>().bytes; }
        s.waiting += n;
        qput(Batch { events: copy(s.batch) });
        s.batch.clear();
    }
    if due && !force {
        qput(helpers::Found { entries: s.found, done: false });
        s.flushed = now;
    }
}

// Appends what is in `fd` to `s.files` or `s.dirs`/`s.names`. Returns 0 or -errno.
fn list(s: Scanner&, fd: i32) -> i32 {
    loop {
        let n = helpers::getdents(fd, s.buf);
        if n <= 0 { return n as i32; }
        let buf = s.buf[..n];
        var at = 0;
        while at < buf.len {
            // struct linux_dirent64: ino u64, off i64, reclen u16, type u8, name
            assert(at >= 0 && at + 19 <= buf.len);
            let size = binary::u16le(buf, at + 16) as i64;
            assert(size >= 19 && at + size <= buf.len);
            let kind = buf[at + 18];
            let name = helpers::cstr(buf[at + 19..at + size]);
            at += size;
            if name == "." || name == ".." { continue; }
            if kind == DT_DIR || (kind == DT_UNKNOWN && helpers::is_dir(fd, name) == 1) {
                s.dirs.push(Span { at: s.names.len, len: name.len });
                s.names.append(name);
            } else {
                s.files.push(name);
            }
        }
    }
}

// Opens and lists `name` in `parent`, and pushes a frame for it if it is to be deleted.
fn enter(s: Scanner&, parent: i32, name: const u8[:]) {
    let fd = helpers::open_dir(parent, name);
    if fd < 0 {
        // Someone else deleted it after we listed its parent.
        if fd != -helpers::ENOENT || s.stack.len == 0 {
            s.batch.push(Event.Failed { name: name, code: -fd });
            s.flush(false);
        }
        return;
    }
    var close_fd = fd;
    defer if close_fd >= 0 { helpers::close(close_fd); }
    var id = helpers::FileId { 0, 0, 0 };
    let code = helpers::identify(fd, id);
    if code < 0 { s.batch.push(Event.Failed { name: name, code: -code }); s.flush(false); return; }
    if s.stack.len == 0 { s.top = id; }
    if id.dev != s.top.dev || id.mount != s.top.mount {
        if id.ino == BTRFS_STUB && id.mount == s.top.mount {
            s.found++;
            s.batch.push(Event.Stub { name: name });
        } else {
            s.batch.push(Event.Skipped { name: name });
        }
        s.flush(false);
        return;
    }
    let first_dir = s.dirs.len;
    let first_byte = s.names.len;
    s.files.clear();
    let err = s.list(fd);
    if err < 0 {
        s.dirs.resize(first_dir);
        s.names.resize(first_byte);
        s.batch.push(Event.Failed { name: name, code: -err });
        s.flush(false);
        return;
    }
    s.found += 1 + s.files.len;
    s.batch.push(Event.Enter { id: id, name: name, files: copy(s.files) });
    s.flush(false);
    s.stack.push(ScanFrame { fd: fd, first_dir: first_dir, next_dir: first_dir, first_byte: first_byte });
    close_fd = -1;
}

thread_fn scan(targets: helpers::Target[], ignore_missing: bool) {
    var s = Scanner { .. };
    s.buf.resize(65536, 0);
    var name: u8[>..] = [];        // a copy, since entering a directory grows `names`
    for t in targets {
        s.batch.push(Event.Start { fd: t.fd, parent: t.parent[..] });
        match helpers::entry_kind(t.fd, t.name) {
            Dir => {
                s.enter(t.fd, t.name);
                while s.stack.len > 0 {
                    let top = last(s.stack);
                    if top.next_dir == s.dirs.len {
                        s.batch.push(Event.Leave);
                        s.flush(false);
                        helpers::close(top.fd);
                        s.dirs.resize(top.first_dir);
                        s.names.resize(top.first_byte);
                        s.stack.pop_n(1);
                        continue;
                    }
                    let span = s.dirs[top.next_dir];
                    last(s.stack).next_dir++;
                    name.clear();
                    name.append(s.names[span.at..span.at + span.len]);
                    s.enter(top.fd, name);
                }
            },
            File => {
                s.found++;
                s.batch.push(Event.File { name: t.name[..] });
                s.flush(false);
            },
            Err e => {
                if e.code != helpers::ENOENT || !ignore_missing {
                    s.batch.push(Event.Failed { name: t.name[..], code: e.code });
                    s.flush(false);
                }
            },
        }
    }
    qput(helpers::Found { entries: s.found, done: true });
    s.batch.push(Event.End);
    s.flush(true);
}

// ---- Remover (runs on main thread) ----

// A directory we are inside of. The bottom frame holds the target and is never deleted.
struct DirFrame {
    fd: i32,             // -1 until something in it is deleted
    id: helpers::FileId,
    path_at: i64,        // r.path length before this frame (including any '/' separator)
    name_at: i64,        // where this frame's own name starts in r.path
    name_len: i64,
    keep: bool,          // something in it could not be deleted
}

root struct Remover {
    display: ui::Display&,
    rate: i64,                     // entries per second, or 0 for no limit
    dry: bool,
    sized: bool,                   // add up `bytes`
    started: i64 = clock_ns(),
    stack: DirFrame[>..<] = [],
    path: u8[>..<] = [],           // current '/'-separated path of open frames
    deleted: i64 = 0,
    bytes: i64 = 0,                // disk space the deleted files used
    errors: i64 = 0,
    consumed: i64 = 0,             // bytes of batches not yet reported to the scanner
}

fn note_issue(r: Remover&, name: const u8[:], issue: ui::Issue) {
    assert(r.stack.len > 0);
    r.display.report_issue(r.path, name, issue);
    r.errors++;
    last(r.stack).keep = true;
}

// Records the result of deleting `name` in the innermost directory.
fn record(r: Remover&, name: const u8[:], code: i32) {
    // Already gone is what we wanted.
    if code >= 0 || code == -helpers::ENOENT { r.deleted++; }
    else { r.note_issue(name, ui::Issue.Errno { code: -code }); }
    if r.rate > 0 {
        let ms = r.deleted * 1000 / r.rate - (clock_ns() - r.started) / MS;
        if ms > 0 { sleep_ms(ms); }
    }
    r.display.draw(r.deleted);
}

// A descriptor for the innermost directory, or -errno. Each level is opened from the one
// above without following symlinks, and has to be the directory that was listed.
fn innermost(r: Remover&) -> i32 {
    let top = r.stack.len - 1;
    assert(top >= 0);
    var level = top;
    while level > 0 && r.stack[level].fd < 0 { level--; }
    while level < top {
        let next = level + 1;
        let f = r.stack[next];
        let fd = helpers::open_dir(r.stack[level].fd, r.path[f.name_at..f.name_at + f.name_len]);
        if fd < 0 { return fd; }
        var close_fd = fd;
        defer if close_fd >= 0 { helpers::close(close_fd); }
        var id = helpers::FileId { 0, 0, 0 };
        let code = helpers::identify(fd, id);
        if code < 0 || id != f.id { return if code < 0 { code } else { -helpers::ESTALE }; }
        r.stack[next].fd = fd;
        close_fd = -1;
        level = next;
    }
    return r.stack[top].fd;
}

fn push(r: Remover&, fd: i32, id: helpers::FileId, name: const u8[:]) {
    let path_at = r.path.len;
    if r.path.len > 0 && name.len > 0 && last(r.path) != '/' { r.path.push('/'); }
    let name_at = r.path.len;
    r.path.append(name);
    r.stack.push(DirFrame { fd: fd, id: id, path_at: path_at, name_at: name_at, name_len: name.len, keep: false });
}

fn unlink(r: Remover&, fd: i32, name: const u8[:]) {
    r.record(name, if r.sized { helpers::unlink_sized(fd, name, r.bytes) } else { helpers::unlink(fd, name) });
}

fn remove_dir(r: Remover&, name: const u8[:]) {
    if r.dry { return; }
    let fd = r.innermost();
    r.record(name, if fd < 0 { fd } else { helpers::rmdir(fd, name) });
}

// Case functions: exhaustive tag-dispatched handlers for each Event variant.
fn apply(r: Remover&, s: Event.Start&) -> bool {
    r.stack.clear();
    r.path.clear();
    r.push(s.fd, helpers::FileId { 0, 0, 0 }, s.parent);
    return true;
}

fn apply(r: Remover&, d: Event.Enter&) -> bool {
    r.push(-1, d.id, d.name);
    if r.dry || d.files.len == 0 { return true; }
    let fd = r.innermost();
    if fd == -helpers::ENOENT { r.deleted += d.files.len; return true; }
    if fd < 0 { r.note_issue("", ui::Issue.Errno { code: -fd }); return true; }
    for name in d.files { r.unlink(fd, name); }
    return true;
}

fn apply(r: Remover&, _: Event.Leave&) -> bool {
    let top = r.stack.pop();
    if top.fd >= 0 { helpers::close(top.fd); }
    assert(r.stack.len > 0 && top.path_at <= top.name_at && top.name_at + top.name_len <= r.path.len);
    var name: u8[>..] = [];
    name.append(r.path[top.name_at..top.name_at + top.name_len]);
    r.path.resize(top.path_at);
    if top.keep { last(r.stack).keep = true; return true; }
    r.remove_dir(name);
    return true;
}

fn apply(r: Remover&, f: Event.File&) -> bool {
    if !r.dry { r.unlink(r.innermost(), f.name); }
    return true;
}

fn apply(r: Remover&, s: Event.Stub&) -> bool {
    r.remove_dir(s.name);
    return true;
}

fn apply(r: Remover&, s: Event.Skipped&) -> bool {
    r.note_issue(s.name, ui::Issue.Skip);
    return true;
}

fn apply(r: Remover&, f: Event.Failed&) -> bool {
    r.note_issue(f.name, ui::Issue.Errno { code: f.code });
    return true;
}

fn apply(r: Remover&, _: Event.End&) -> bool { false }

// Handles event batches until the scanner sends End.
fn run(r: Remover&) {
    loop {
        let batch, ok = qget<Batch>(50);
        if ok {
            for e in batch.events { if !r.apply(e) { return; } }
            r.consumed += bytes_of(batch.events).len;
            if r.consumed >= REPORT_BYTES {
                qput(Consumed { bytes: r.consumed });
                r.consumed = 0;
            }
        }
        r.display.draw(r.deleted);
    }
}
