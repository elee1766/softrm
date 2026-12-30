# softrm

`rm -rf` for Linux with a progress bar, optional rate limiting, and safety guards. Written in [Goose](https://github.com/aardappel/goose) with Linux syscalls inlined via `sys.h`.

## Usage

```
Usage: softrm [OPTION]... FILE...
Remove (unlink) the FILE(s), and directories recursively, showing progress.

  -f, --force           ignore nonexistent files, never prompt
  -n, --dry-run         count entries without removing them
  -q, --quiet           suppress progress and summary
  -r, -R, --recursive   ignored, for compatibility with rm
  -s, --size            report the disk space freed, slightly slower
      --rate=N          remove at most N entries per second
      --no-protect      do not refuse protected files
  -h, --help            display this help and exit
```

To remove a file whose name starts with `-`, use `softrm -- -foo` or `softrm ./-foo`.

## Behavior

- Prompts once before removing anything when stdin and stderr are terminals (unless `-f` or `-n` is set).
- Scans depth-first in a background thread, packing variable-mode `Event..` batches to send across the queue while deleting in the foreground, bounding queued batches to 256 MiB and displaying progress, rate, and ETA on stderr.
- Refuses `/`, `.`, `..`, and (unless `--no-protect` is given) the home directory, the current directory, their parents, mount points, and anything directly in `/` or `/home`. Targets are checked by `(dev, ino)` identity so symlinks, `..`, and bind mounts cannot bypass the check.
- Never follows symlinks during traversal; re-verifies directory identity via `openat(..., O_NOFOLLOW)` and `statx` when opening directories to delete.
- Skips directories on a different filesystem, bind mount, or btrfs subvolume than their target (while still removing empty btrfs snapshot placeholder stubs).
- Opens directories with `O_NOATIME` (falling back if `EPERM`) to avoid extra metadata writes on filesystems such as btrfs.
- Escapes control characters when printing file paths to stderr.

## Layout

| File | Role |
| --- | --- |
| `softrm.goose` | Entry point and argument validation |
| `options.goose` | CLI option parsing and help text |
| `helpers.goose` | Shared path, name-iteration, and formatting utilities |
| `protect.goose` | Failsafe checks for protected targets |
| `scan.goose` | Background scanner shipping packed `Event..[]` batches |
| `remove.goose` | Case-function event handlers and directory fd stack |
| `pace.goose` | Optional `--rate=N` deletion pacer |
| `progress.goose` | Confirmation prompt, progress bar, errors, and summary |
| `sys.goose`, `sys.h` | Inlined Linux syscall wrappers (`openat`, `getdents64`, `statx`, `unlinkat`) |
| `softrm.build` | Goose build manifest |
| `test.sh` | Integration test suite |

## Build and test

Requires Linux and the [Goose](https://github.com/aardappel/goose) compiler:

```sh
goose build softrm.goose
./test.sh
```

`test.sh` runs in a temporary directory under `~/.cache` (which needs to be on btrfs for the btrfs subvolume checks to run).
