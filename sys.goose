// Linux calls, inlined from sys.h. Names are slices that include their NUL. A negative
// result is -errno.
namespace sys;

let ENOENT: i32 = 2;
let ENOTDIR: i32 = 20;
let ESTALE: i32 = 116;

// Which directory this is, and through which mount it was reached.
struct FileId { dev: u64, ino: u64, mount: u64 }

enum Kind { File, Dir, Err { code: i32 } }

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
