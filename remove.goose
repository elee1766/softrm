// Deletes what the scanner finds, one entry at a time and in the order it arrives.
// Doing several at once, with threads or io_uring, was slower on btrfs and ext4.
import helpers;
import pace;
import progress;
import scan;
import std;
import sys;

namespace remove;

// A directory we are inside of. The bottom frame holds the target and is never deleted.
struct Frame {
    fd: i32,             // -1 until something in it is deleted
    id: sys::FileId,
    name_at: i64,        // where its name starts in `path`
    keep: bool,          // something in it could not be deleted
}

root struct Remover {
    pacer: pace::Pacer&,
    display: progress::Display&,
    dry: bool,
    sized: bool,                   // add up `bytes`
    stack: Frame[>..<] = [],
    path: u8[>..<] = [],           // the names of all frames, each with its NUL
    deleted: i64 = 0,
    bytes: i64 = 0,                // disk space the deleted files used
    errors: i64 = 0,
    consumed: i64 = 0,             // bytes of batches not yet reported to the scanner
}

let REPORT_BYTES = 1 << 20;

fn note_issue(r: Remover&, name: const u8[:], issue: progress::Issue) {
    assert(r.stack.len > 0 && name.len > 0);
    r.display.report_issue(r.path, name[..name.len - 1], issue);
    r.errors++;
    last(r.stack).keep = true;
}

// Records the result of deleting `name` in the innermost directory.
fn record(r: Remover&, name: const u8[:], code: i32) {
    // Already gone is what we wanted.
    if code >= 0 || code == -sys::ENOENT { r.deleted++; }
    else { r.note_issue(name, progress::Issue.Errno { code: -code }); }
    r.pacer.pause(r.deleted);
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
        let fd = sys::open_dir(r.stack[level].fd, helpers::first_name(r.path[r.stack[next].name_at..]));
        if fd < 0 { return fd; }
        var close_fd = fd;
        defer if close_fd >= 0 { sys::close(close_fd); }
        var id = sys::FileId { 0, 0, 0 };
        let code = sys::identify(fd, id);
        if code < 0 || id != r.stack[next].id { return if code < 0 { code } else { -sys::ESTALE }; }
        r.stack[next].fd = fd;
        close_fd = -1;
        level = next;
    }
    return r.stack[top].fd;
}

fn push(r: Remover&, fd: i32, id: sys::FileId, name: const u8[:]) {
    r.stack.push(Frame { fd: fd, id: id, name_at: r.path.len, keep: false });
    r.path.append(name);
}

fn unlink(r: Remover&, fd: i32, name: const u8[:]) {
    r.record(name, if r.sized { sys::unlink_sized(fd, name, r.bytes) } else { sys::unlink(fd, name) });
}

fn remove_dir(r: Remover&, name: const u8[:]) {
    if r.dry { return; }
    let fd = r.innermost();
    r.record(name, if fd < 0 { fd } else { sys::rmdir(fd, name) });
}

// Case functions: exhaustive tag-dispatched handlers for each scan::Event variant.
fn apply(r: Remover&, s: scan::Event.Start&) -> bool {
    r.stack.clear();
    r.path.clear();
    r.push(s.fd, sys::FileId { 0, 0, 0 }, s.parent);
    return true;
}

fn apply(r: Remover&, d: scan::Event.Enter&) -> bool {
    r.push(-1, d.id, d.name);
    if r.dry || d.count == 0 { return true; }
    let fd = r.innermost();
    if fd == -sys::ENOENT { r.deleted += d.count; return true; }
    if fd < 0 { r.note_issue("\0", progress::Issue.Errno { code: -fd }); return true; }
    helpers::each_name(d.files) { r.unlink(fd, it); };
    return true;
}

fn apply(r: Remover&, _: scan::Event.Leave&) -> bool {
    let top = r.stack.pop();
    if top.fd >= 0 { sys::close(top.fd); }
    assert(r.stack.len > 0 && top.name_at <= r.path.len);
    var name: u8[>..] = [];
    name.append(r.path[top.name_at..]);
    r.path.resize(top.name_at);
    if top.keep { last(r.stack).keep = true; return true; }
    r.remove_dir(name);
    return true;
}

fn apply(r: Remover&, f: scan::Event.File&) -> bool {
    if !r.dry { r.unlink(r.innermost(), f.name); }
    return true;
}

fn apply(r: Remover&, s: scan::Event.Stub&) -> bool {
    r.remove_dir(s.name);
    return true;
}

fn apply(r: Remover&, s: scan::Event.Skipped&) -> bool {
    r.note_issue(s.name, progress::Issue.Skip);
    return true;
}

fn apply(r: Remover&, f: scan::Event.Failed&) -> bool {
    r.note_issue(f.name, progress::Issue.Errno { code: f.code });
    return true;
}

fn apply(r: Remover&, _: scan::Event.End&) -> bool { false }

// Handles event batches until the scanner sends End.
fn run(r: Remover&) {
    loop {
        let batch, ok = qget<scan::Batch>(50);
        if ok {
            for e in batch.events { if !r.apply(e) { return; } }
            r.consumed += bytes_of(batch.events).len;
            if r.consumed >= REPORT_BYTES {
                qput(scan::Consumed { bytes: r.consumed });
                r.consumed = 0;
            }
        }
        r.display.draw(r.deleted);
    }
}
