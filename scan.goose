// The scanner thread: lists each target depth first and ships packed variable-mode
// Event batches to the remover while running ahead for the progress bar.
import binary;
import helpers;
import os;
import std;
import sys;

namespace scan;

// Something to delete: `name` in the open directory `fd`, which the user called `parent`.
struct Target { fd: i32, parent: u8[], name: u8[] }

// Variable-mode events packed tightly into a Batch: Leave and End are 1 byte each,
// while Enter carries only its directory's NUL-terminated filenames.
enum Event {
    Start { fd: i32, parent: u8[] },               // a target; what follows is inside `fd`
    Enter { id: sys::FileId, name: u8[], count: i64, files: u8[] },
    Leave,
    File { name: u8[] },                           // a target that is not a directory
    Stub { name: u8[] },                           // an empty btrfs placeholder, see below
    Skipped { name: u8[] },                        // different filesystem, mount, or subvolume
    Failed { name: u8[], code: i32 },              // could not open or list
    End,
}

// A flat contiguous chunk of packed variable-size events sent over the thread queue.
struct Batch { events: Event..[] }

// How much has been found so far.
struct Found { entries: i64 = 0, done: bool = false }

// Sent back by the receiver, so that waiting batches take a bounded amount of memory.
struct Consumed { bytes: i64 }

let MAX_WAITING = 256 << 20;
let BATCH_BYTES = 64 << 10;
let REPORT_EVERY = 20000000;    // nanoseconds
let DT_UNKNOWN: u8 = 0;
let DT_DIR: u8 = 4;
// Inode of the empty directory btrfs shows where a snapshot lacks a nested subvolume.
let BTRFS_STUB: u64 = 2;

struct Frame { fd: i32, first: i64, next: i64 }    // `first` and `next` index `names`

root struct Scanner {
    stack: Frame[>..<] = [],
    names: u8[>..<] = [],          // subdirectories still to enter, one run per frame
    files: u8[>..<] = [],          // scratch buffer for the current directory's files
    batch: Event..[>..] = [],      // packed outgoing events awaiting flush
    buf: u8[>..] = [],
    top: sys::FileId = sys::FileId { 0, 0, 0 },    // the target itself
    found: i64 = 0,
    ops: i64 = 0,
    flushed: i64 = clock_ns(),
    waiting: i64 = 0,              // bytes sent and not yet consumed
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
        qput(Found { entries: s.found, done: false });
        s.flushed = now;
    }
}

// Appends what is in `fd` to `s.files` or `s.names`. Returns the number of files or -errno.
fn list(s: Scanner&, fd: i32) -> i64 {
    var count = 0;
    loop {
        let n = sys::getdents(fd, s.buf);
        if n <= 0 { return if n < 0 { n } else { count }; }
        let buf = s.buf[..n];
        var at = 0;
        while at < buf.len {
            // struct linux_dirent64: ino u64, off i64, reclen u16, type u8, name
            assert(at >= 0 && at + 19 <= buf.len);
            let size = binary::u16le(buf, at + 16) as i64;
            assert(size >= 19 && at + size <= buf.len);
            let kind = buf[at + 18];
            let name = helpers::first_name(buf[at + 19..at + size]);
            at += size;
            if name == ".\0" || name == "..\0" { continue; }
            if kind == DT_DIR || (kind == DT_UNKNOWN && sys::is_dir(fd, name) == 1) {
                s.names.append(name);
            } else {
                s.files.append(name);
                count++;
            }
        }
    }
}

// Opens and lists `name` in `parent`, and pushes a frame for it if it is to be deleted.
fn enter(s: Scanner&, parent: i32, name: const u8[:]) {
    let fd = sys::open_dir(parent, name);
    if fd < 0 {
        // Someone else deleted it after we listed its parent.
        if fd != -sys::ENOENT || s.stack.len == 0 {
            s.batch.push(Event.Failed { name: name, code: -fd });
            s.flush(false);
        }
        return;
    }
    var close_fd = fd;
    defer if close_fd >= 0 { sys::close(close_fd); }
    var id = sys::FileId { 0, 0, 0 };
    let code = sys::identify(fd, id);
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
    let first = s.names.len;
    s.files.clear();
    let count = s.list(fd);
    if count < 0 {
        s.names.resize(first);
        s.batch.push(Event.Failed { name: name, code: (-count) as i32 });
        s.flush(false);
        return;
    }
    s.found += 1 + count;
    s.batch.push(Event.Enter { id: id, name: name, count: count, files: s.files[..] });
    s.flush(false);
    s.stack.push(Frame { fd: fd, first: first, next: first });
    close_fd = -1;
}

thread_fn run(targets: Target[], ignore_missing: bool) {
    var s = Scanner { .. };
    s.buf.resize(65536, 0);
    var name: u8[>..] = [];        // a copy, since entering a directory grows `names`
    for t in targets {
        s.batch.push(Event.Start { fd: t.fd, parent: t.parent[..] });
        match sys::entry_kind(t.fd, t.name) {
            Dir => {
                s.enter(t.fd, t.name);
                while s.stack.len > 0 {
                    let top = last(s.stack);
                    if top.next == s.names.len {
                        s.batch.push(Event.Leave);
                        s.flush(false);
                        sys::close(top.fd);
                        s.names.resize(top.first);
                        s.stack.pop_n(1);
                        continue;
                    }
                    name.clear();
                    name.append(helpers::first_name(s.names[top.next..]));
                    last(s.stack).next += name.len;
                    s.enter(top.fd, name);
                }
            },
            File => {
                s.found++;
                s.batch.push(Event.File { name: t.name[..] });
                s.flush(false);
            },
            Err e => {
                if e.code != sys::ENOENT || !ignore_missing {
                    s.batch.push(Event.Failed { name: t.name[..], code: e.code });
                    s.flush(false);
                }
            },
        }
    }
    qput(Found { entries: s.found, done: true });
    s.batch.push(Event.End);
    s.flush(true);
}
