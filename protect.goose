// Refuses targets that are almost certainly a mistake. Directories are compared by
// identity, so a symlink, `..` or a bind mount cannot hide what a path leads to.
import os;
import sys;

namespace protect;

fn same(a: sys::FileId, b: sys::FileId) -> bool { a.dev == b.dev && a.ino == b.ino }

// The directory at `path`, or a zero id if there is none.
fn id_of(path: const u8[:]) -> sys::FileId {
    var id = sys::FileId { 0, 0, 0 };
    let fd = sys::open_path(path);
    guard fd >= 0 else { return id; }
    defer sys::close(fd);
    if sys::identify(fd, id) < 0 { return sys::FileId { 0, 0, 0 }; }
    return id;
}

// Whether the directory at `path` is `dir` or is somewhere inside it.
fn is_inside(path: const u8[:], dir: sys::FileId) -> bool {
    var fd = sys::open_path(path);
    defer if fd >= 0 { sys::close(fd); }
    var last = sys::FileId { 0, 0, 0 };
    while fd >= 0 {
        var id = sys::FileId { 0, 0, 0 };
        let code = sys::identify(fd, id);
        let up = sys::open_parent(fd);
        sys::close(fd);
        fd = up;
        if code < 0 || same(id, last) { return false; }     // the parent of `/` is `/`
        if same(id, dir) { return true; }
        last = id;
    }
    return false;
}

// Why `name` in the open directory `parent` must not be deleted, or an empty string.
fn objection(parent: i32, name: const u8[:]) -> const u8[:] {
    let fd = sys::open_dir(parent, name);
    if fd >= 0 {
        defer sys::close(fd);
        let why = directory_objection(fd);
        if why.len > 0 { return why; }
    }
    // These hold for files and links too: /bin is often a symlink.
    var above = sys::FileId { 0, 0, 0 };
    if sys::identify(parent, above) < 0 { return "parent directory cannot be identified"; }
    if same(above, id_of("/\0")) { return "is directly in /"; }
    if same(above, id_of("/home\0")) { return "is directly in /home"; }
    return "";
}

fn directory_objection(fd: i32) -> const u8[:] {
    var id = sys::FileId { 0, 0, 0 };
    if sys::identify(fd, id) < 0 { return "cannot be identified"; }
    var home: u8[>..] = [];
    if env("HOME", home) {
        home.push(0);
        if is_inside(home, id) { return "is or contains your home directory"; }
    }
    if is_inside(".\0", id) { return "is or contains the current directory"; }
    if sys::is_mount_point(fd) { return "is a mount point"; }
    return "";
}
