/* Linux calls that Goose's standard library lacks. No state and no policy here.
   Names arrive as slices that include their NUL. Errors come back as -errno. */
#define _GNU_SOURCE
#include "goose.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

typedef struct { uint8_t *data; int64_t len; } slice; /* a Goose u8[:] */
typedef struct { uint64_t dev, ino, mount; } file_id; /* sys::FileId */

static int64_t ret(int64_t r) { return r < 0 ? -errno : r; }

int32_t srm_open_dir(int32_t parent, slice name) {
    int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    /* Reading a directory would otherwise update its access time. On btrfs that more
       than doubled what a delete writes. Only the owner may ask for this. */
    int fd = openat(parent, (const char *)name.data, flags | O_NOATIME);
    if (fd < 0 && errno == EPERM) fd = openat(parent, (const char *)name.data, flags);
    return (int32_t)ret(fd);
}

/* Follows symlinks: for the part of a path the user typed, as rm does. */
int32_t srm_open_path(slice path) {
    return (int32_t)ret(open((const char *)path.data, O_PATH | O_DIRECTORY | O_CLOEXEC));
}

int32_t srm_open_parent(int32_t fd) { return (int32_t)ret(openat(fd, "..", O_PATH | O_DIRECTORY | O_CLOEXEC)); }

void srm_close(int32_t fd) { close(fd); }

int32_t srm_identify(int32_t fd, file_id *out) {
    struct statx st;
    if (statx(fd, "", AT_EMPTY_PATH, STATX_INO | STATX_MNT_ID, &st)) return -errno;
    out->dev = (uint64_t)st.stx_dev_major << 32 | st.stx_dev_minor;
    out->ino = st.stx_ino;
    out->mount = st.stx_mask & STATX_MNT_ID ? st.stx_mnt_id : 0;
    return 0;
}

uint8_t srm_is_mount_point(int32_t fd) {
    struct statx st;
    return !statx(fd, "", AT_EMPTY_PATH, 0, &st) && st.stx_attributes & STATX_ATTR_MOUNT_ROOT;
}

/* 1 for a directory, 0 for anything else, symlinks included. */
int32_t srm_is_dir(int32_t parent, slice name) {
    struct stat st;
    if (fstatat(parent, (const char *)name.data, &st, AT_SYMLINK_NOFOLLOW)) return -errno;
    return S_ISDIR(st.st_mode);
}

int64_t srm_getdents(int32_t fd, slice buf) { return ret(syscall(SYS_getdents64, fd, buf.data, (size_t)buf.len)); }

int32_t srm_unlink(int32_t dir, slice name) { return (int32_t)ret(unlinkat(dir, (const char *)name.data, 0)); }

/* Adds the disk space the file used to `bytes`, unless another hard link keeps it.
   Unlinking loads the inode anyway, so looking at it first costs no extra reads. */
int32_t srm_unlink_sized(int32_t dir, slice name, int64_t *bytes) {
    struct statx st;
    int known = !statx(dir, (const char *)name.data, AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC,
                       STATX_BLOCKS | STATX_NLINK, &st);
    if (unlinkat(dir, (const char *)name.data, 0)) return -errno;
    if (known && st.stx_nlink == 1) *bytes += (int64_t)st.stx_blocks * 512;
    return 0;
}

int32_t srm_rmdir(int32_t dir, slice name) { return (int32_t)ret(unlinkat(dir, (const char *)name.data, AT_REMOVEDIR)); }

void srm_raise_fd_limit(void) {
    struct rlimit l;
    if (getrlimit(RLIMIT_NOFILE, &l)) return;
    l.rlim_cur = l.rlim_max;
    setrlimit(RLIMIT_NOFILE, &l);
}

uint8_t srm_is_tty(int32_t fd) { return isatty(fd) == 1; }

/* Appends the absolute path of an open directory, with all symlinks resolved. */
void srm_path_of(int32_t fd, gs_rref out) {
    char link[32], path[PATH_MAX];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof path);
    if (n > 0) gs_bld_append(out, path, n);
}

void srm_strerror(int32_t code, gs_rref out) {
    const char *s = strerror(code);
    gs_bld_append(out, s, (int64_t)strlen(s));
}
