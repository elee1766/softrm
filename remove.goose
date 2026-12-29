// Deletes what the scanner finds, one entry at a time and in the order it arrives.
// Doing several at once, with threads or io_uring, was slower on btrfs and ext4.
import sys;
import scan;
import pace;
import progress;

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
    consumed: i64 = 0,             // bytes of events not yet reported to the scanner
}

let REPORT_BYTES = 1 << 20;

fn fail(r: Remover&, name: const u8[:], code: i32) {
    assert(r.stack.len > 0 && name.len > 0);
    let tail = name[..name.len - 1];
    if code == scan::OTHER_MOUNT { r.display.report_skip(r.path, tail); }
    else { r.display.report_failure(r.path, tail, code); }
    r.errors++;
    r.stack[r.stack.len - 1].keep = true;
}

// Records the result of deleting `name` in the innermost directory.
fn record(r: Remover&, name: const u8[:], code: i32) {
    // Already gone is what we wanted.
    if code >= 0 || code == -sys::ENOENT { r.deleted++; } else { r.fail(name, -code); }
    r.pacer.pause(r.deleted);
    r.display.draw(r.deleted);
}

// A descriptor for the innermost directory, or -errno. Each level is opened from the one
// above without following symlinks, and has to be the directory that was listed.
fn innermost(r: Remover&) -> i32 {
    let last = r.stack.len - 1;
    assert(last >= 0);
    var level = last;
    while level > 0 && r.stack[level].fd < 0 { level--; }
    while level < last {
        let next = level + 1;
        let fd = sys::open_dir(r.stack[level].fd, sys::first_name(r.path[r.stack[next].name_at..]));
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
    return r.stack[last].fd;
}

fn push(r: Remover&, fd: i32, id: sys::FileId, name: const u8[:]) {
    r.stack.push(Frame { fd: fd, id: id, name_at: r.path.len, keep: false });
    r.path.append(name);
}

fn unlink(r: Remover&, fd: i32, name: const u8[:]) {
    r.record(name, if r.sized { sys::unlink_sized(fd, name, r.bytes) } else { sys::unlink(fd, name) });
}

fn enter(r: Remover&, d: scan::Event.Enter&) {
    r.push(-1, d.id, d.name);
    if r.dry || d.count == 0 { return; }
    let fd = r.innermost();
    if fd == -sys::ENOENT { r.deleted += d.count; return; }
    if fd < 0 { r.fail("\0", -fd); return; }
    var at = 0;
    while at < d.files.len {
        let name = sys::first_name(d.files[at..]);
        at += name.len;
        r.unlink(fd, name);
    }
}

fn leave(r: Remover&) {
    let top = r.stack.pop();
    if top.fd >= 0 { sys::close(top.fd); }
    assert(r.stack.len > 0 && top.name_at <= r.path.len);
    var name: u8[>..] = [];
    name.append(r.path[top.name_at..]);
    r.path.resize(top.name_at);
    if top.keep { r.stack[r.stack.len - 1].keep = true; return; }
    r.remove_dir(name);
}

fn remove_dir(r: Remover&, name: const u8[:]) {
    if r.dry { return; }
    let fd = r.innermost();
    r.record(name, if fd < 0 { fd } else { sys::rmdir(fd, name) });
}

// Returns false after the last event.
fn handle(r: Remover&, e: scan::Event..&) -> bool {
    match e {
        Start &s => {
            r.stack.clear();
            r.path.clear();
            r.push(s.fd, sys::FileId { 0, 0, 0 }, s.parent);
        },
        Enter &d => r.enter(d),
        Leave => r.leave(),
        File &f => { if !r.dry { r.unlink(r.innermost(), f.name); } },
        Stub &s => r.remove_dir(s.name),
        Kept &k => r.fail(k.name, k.code),
        End => { return false; },
    }
    r.consumed += scan::size(e);
    if r.consumed >= REPORT_BYTES {
        qput(scan::Consumed { bytes: r.consumed });
        r.consumed = 0;
    }
    return true;
}

// Handles events until the scanner is done.
fn run(r: Remover&) {
    loop {
        let e, ok = qget<scan::Event..>(50);
        if ok && !r.handle(e) { return; }
        r.display.draw(r.deleted);
    }
}
