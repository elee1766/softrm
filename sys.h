/* Linux calls that Goose's standard library lacks, inlined via c_headers.
   Goose passes ordinary length-delimited byte slices; NUL termination happens here
   at the C boundary. Errors come back as -errno. */
#ifndef SOFTRM_SYS_H
#define SOFTRM_SYS_H

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/stat.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef O_NOATIME
#define O_NOATIME 01000000
#endif
#ifndef O_PATH
#define O_PATH 010000000
#endif
#ifndef AT_EMPTY_PATH
#define AT_EMPTY_PATH 0x1000
#endif
#ifndef AT_STATX_DONT_SYNC
#define AT_STATX_DONT_SYNC 0x4000
#endif

#define SRM_CNAME(buf, s) \
    char buf[256]; \
    if ((s).len > 255) return -ENAMETOOLONG; \
    if ((s).len > 0) memcpy(buf, (s).data, (size_t)(s).len); \
    buf[(s).len] = '\0'

static inline int64_t srm_ret(int64_t r) { return r < 0 ? -errno : r; }

static inline gs_i32 srm_open_dir(gs_i32 parent, sl_u8 name) {
    SRM_CNAME(cname, name);
    int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    /* Reading a directory would otherwise update its access time. On btrfs that more
       than doubled what a delete writes. Only the owner may ask for this. */
    int fd = openat(parent, cname, flags | O_NOATIME);
    if (fd < 0 && errno == EPERM) fd = openat(parent, cname, flags);
    return (gs_i32)srm_ret(fd);
}

/* Follows symlinks: for the part of a path the user typed, as rm does. */
static inline gs_i32 srm_open_path(sl_u8 path) {
    char stack_buf[PATH_MAX];
    char *p = stack_buf;
    if (path.len >= (int64_t)sizeof stack_buf) {
        p = (char *)malloc((size_t)path.len + 1);
        if (!p) return -ENOMEM;
    }
    if (path.len > 0) memcpy(p, path.data, (size_t)path.len);
    p[path.len] = '\0';
    int fd = open(p, O_PATH | O_DIRECTORY | O_CLOEXEC);
    int err = errno;
    if (p != stack_buf) free(p);
    return fd < 0 ? -err : (gs_i32)fd;
}

static inline gs_i32 srm_open_parent(gs_i32 fd) { return (gs_i32)srm_ret(openat(fd, "..", O_PATH | O_DIRECTORY | O_CLOEXEC)); }
static inline void srm_close(gs_i32 fd) { close(fd); }

static inline gs_i32 srm_identify(gs_i32 fd, r_helpers_FileId_g7 out) {
    struct statx st;
    if (syscall(SYS_statx, fd, "", AT_EMPTY_PATH, STATX_INO | STATX_MNT_ID, &st)) return -errno;
    out->dev_g = (uint64_t)st.stx_dev_major << 32 | st.stx_dev_minor;
    out->ino_g = st.stx_ino;
    out->mount_g = st.stx_mask & STATX_MNT_ID ? st.stx_mnt_id : 0;
    return 0;
}

static inline uint8_t srm_is_mount_point(gs_i32 fd) {
    struct statx st;
    return !syscall(SYS_statx, fd, "", AT_EMPTY_PATH, 0, &st) && (st.stx_attributes & STATX_ATTR_MOUNT_ROOT) != 0;
}

/* 1 for a directory, 0 for anything else, symlinks included. */
static inline gs_i32 srm_is_dir(gs_i32 parent, sl_u8 name) {
    SRM_CNAME(cname, name);
    struct stat st;
    if (fstatat(parent, cname, &st, AT_SYMLINK_NOFOLLOW)) return -errno;
    return S_ISDIR(st.st_mode);
}

static inline gs_i64 srm_getdents(gs_i32 fd, sl_u8 buf) { return srm_ret(syscall(SYS_getdents64, fd, buf.data, (size_t)buf.len)); }

static inline gs_i32 srm_unlink(gs_i32 dir, sl_u8 name) {
    SRM_CNAME(cname, name);
    return (gs_i32)srm_ret(unlinkat(dir, cname, 0));
}

static inline gs_i32 srm_rmdir(gs_i32 dir, sl_u8 name) {
    SRM_CNAME(cname, name);
    return (gs_i32)srm_ret(unlinkat(dir, cname, AT_REMOVEDIR));
}

/* Adds the disk space the file used to `bytes`, unless another hard link keeps it.
   Unlinking loads the inode anyway, so looking at it first costs no extra reads. */
static inline gs_i32 srm_unlink_sized(gs_i32 dir, sl_u8 name, r_i64 bytes) {
    SRM_CNAME(cname, name);
    struct statx st;
    int known = !syscall(SYS_statx, dir, cname, AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC,
                         STATX_BLOCKS | STATX_NLINK, &st);
    if (unlinkat(dir, cname, 0)) return -errno;
    if (known && st.stx_nlink == 1) *bytes += (int64_t)st.stx_blocks * 512;
    return 0;
}

static inline void srm_raise_fd_limit(void) {
    struct rlimit l;
    if (getrlimit(RLIMIT_NOFILE, &l)) return;
    l.rlim_cur = l.rlim_max;
    setrlimit(RLIMIT_NOFILE, &l);
}

static inline uint8_t srm_is_tty(gs_i32 fd) { return isatty(fd) == 1; }

/* Appends the absolute path of an open directory, with all symlinks resolved. */
static inline void srm_path_of(gs_i32 fd, gs_rref out) {
    char link[32], path[PATH_MAX];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof path);
    if (n > 0) gs_bld_append(out, path, n);
}

static inline void srm_strerror(gs_i32 code, gs_rref out) {
    const char *s = strerror(code);
    gs_bld_append(out, s, (int64_t)strlen(s));
}

/* Length up to the first NUL byte (excluding the NUL), for linux_dirent64.d_name. */
static inline gs_i64 srm_cstr_len(sl_u8 s) {
    const uint8_t *p = (const uint8_t *)memchr(s.data, 0, (size_t)s.len);
    return p ? (gs_i64)(p - s.data) : s.len;
}

#endif
