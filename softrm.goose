// softrm: rm -rf with progress.
//
//   softrm   CLI parsing, safety failsafes, and entry point
//   engine   scanner thread, packed Event..[] batches, pacer, and case-function remover
//   ui       confirmation prompt, progress bar, errors, and summary
//   helpers  inlined Linux syscalls (sys.h) and shared path/formatting utilities
//
// Build: goose build softrm.goose    Test: ./test.sh

import engine;
import helpers;
import os;
import std;
import ui;

let USAGE = """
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

    Prompts once before removing anything if run from a terminal.

    Symbolic links are removed, never followed. Directories on a different file
    system, mount or btrfs subvolume than their FILE are skipped.

    Protected files are the home directory, the current directory, their parents,
    mount points, and anything directly in / or /home.

    To remove a file whose name starts with a '-', for example '-foo',
    use one of these commands:
      softrm -- -foo

      softrm ./-foo
    """;

root struct Options {
    paths: u8[:][>..] = [],
    dry: bool = false,
    force: bool = false,
    protect: bool = true,
    quiet: bool = false,
    size: bool = false,
    help: bool = false,
    rate: i64 = 0,
}

struct ParentRule { path: const u8[:], reason: const u8[:] }

fn die(message: const u8[:]) {
    write_stderr(str("softrm: ", message, "\n"));
    exit(2);
}

// Returns what is wrong with the command line, or an empty string.
fn parse(o: Options&, args: u8[:][:]) -> u8[>..] {
    var i = 0;
    while i < args.len {
        let a = args[i];
        i++;
        if a == "--" {
            for p in args[i..] { o.paths.push(p); }
            break;
        }
        if a.len < 2 || a[0] != '-' {
            o.paths.push(a);
            continue;
        }
        if starts_with(a, "--") {
            let flag, val, has_val = split_once(a[2..], '=');
            if flag == "rate" {
                var text = val;
                if !has_val {
                    if i == args.len { return str("option '--rate' requires an argument"); }
                    text = args[i];
                    i++;
                }
                let n, ok = parse_int(text);
                if !ok || n < 1 { return str("invalid rate: '", text, "'"); }
                o.rate = n;
                continue;
            }
            if has_val { return str("unrecognized option '", a, "'"); }
            if flag == "dry-run" { o.dry = true; }
            else if flag == "force" { o.force = true; }
            else if flag == "no-protect" { o.protect = false; }
            else if flag == "quiet" { o.quiet = true; }
            else if flag == "size" { o.size = true; }
            else if flag == "help" { o.help = true; }
            else if flag != "recursive" { return str("unrecognized option '", a, "'"); }
            continue;
        }
        for c, at in a[1..] {
            match c {
                'n' => { o.dry = true; },
                'f' => { o.force = true; },
                'q' => { o.quiet = true; },
                's' => { o.size = true; },
                'h' => { o.help = true; },
                'r', 'R' => {},
                _ => { return str("invalid option -- '", a[at + 1..at + 2], "'"); },
            }
        }
    }
    if o.paths.len == 0 && !o.help { return str("missing operand"); }
    return str("");
}

// ---- Failsafe protection (compared by dev/ino so symlinks and bind mounts cannot hide) ----

fn id_of(path: const u8[:]) -> helpers::FileId {
    var id = helpers::FileId { 0, 0, 0 };
    let fd = helpers::open_path(path);
    guard fd >= 0 else { return id; }
    defer helpers::close(fd);
    if helpers::identify(fd, id) < 0 { return helpers::FileId { 0, 0, 0 }; }
    return id;
}

// Whether the directory at `path` is `dir` or is somewhere inside it.
fn is_inside(path: const u8[:], dir: helpers::FileId) -> bool {
    var fd = helpers::open_path(path);
    defer if fd >= 0 { helpers::close(fd); }
    var last = helpers::FileId { 0, 0, 0 };
    while fd >= 0 {
        var id = helpers::FileId { 0, 0, 0 };
        let code = helpers::identify(fd, id);
        let up = helpers::open_parent(fd);
        helpers::close(fd);
        fd = up;
        if code < 0 || helpers::same_file(id, last) { return false; }     // the parent of `/` is `/`
        if helpers::same_file(id, dir) { return true; }
        last = id;
    }
    return false;
}

// Why `name` in the open directory `parent` must not be deleted, or an empty string.
fn objection(parent: i32, name: const u8[:]) -> const u8[:] {
    let fd = helpers::open_dir(parent, name);
    if fd >= 0 {
        defer helpers::close(fd);
        var id = helpers::FileId { 0, 0, 0 };
        if helpers::identify(fd, id) < 0 { return "cannot be identified"; }
        var home: u8[>..] = [];
        if env("HOME", home) {
            home.push(0);
            if is_inside(home, id) { return "is or contains your home directory"; }
        }
        if is_inside(".\0", id) { return "is or contains the current directory"; }
        if helpers::is_mount_point(fd) { return "is a mount point"; }
    }
    // These hold for files and links too: /bin is often a symlink.
    var above = helpers::FileId { 0, 0, 0 };
    if helpers::identify(parent, above) < 0 { return "parent directory cannot be identified"; }
    for rule in [
        ParentRule { path: "/\0", reason: "is directly in /" },
        ParentRule { path: "/home\0", reason: "is directly in /home" },
    ] {
        if helpers::same_file(above, id_of(rule.path)) { return rule.reason; }
    }
    return "";
}

fn main() {
    var o = Options { .. };
    let args = args();
    let wrong = o.parse(args[1..]);
    if wrong.len > 0 { die(str(wrong, "\nTry 'softrm --help' for more information.")); }
    if o.help { print(USAGE); return; }

    // Validate every path before opening or deleting anything.
    for p in o.paths {
        match helpers::parse_target(p) {
            Empty => die("cannot remove '': No such file or directory"),
            Root => die("it is dangerous to operate recursively on '/'"),
            Dot => die(str("refusing to remove '.' or '..' directory: '", helpers::escaped(p), "'")),
            Ok _ => {},
        }
    }

    helpers::raise_fd_limit();     // deep trees need one descriptor per level
    var display = ui::Display { quiet: o.quiet, dry: o.dry };
    var errors = 0;
    var targets: helpers::Target[>..] = [];
    for p in o.paths {
        match helpers::parse_target(p) {
            Ok t => {
                let dir = str(t.parent, "\0");
                let fd = helpers::open_path(if t.parent.len == 0 { ".\0" } else { dir });
                if fd >= 0 {
                    let named = str(t.name, "\0");
                    let why = if o.protect { objection(fd, named) } else { "" };
                    if why.len > 0 {
                        die(str("refusing to remove '", helpers::escaped(p), "': ", why,
                                "\nsoftrm: use --no-protect to override this failsafe"));
                    }
                    targets.push(helpers::Target { fd: fd, parent: dir[..], name: named[..] });
                } else if !o.force || (fd != -helpers::ENOENT && fd != -helpers::ENOTDIR) {
                    display.report_issue("", p, ui::Issue.Errno { code: -fd });
                    errors++;
                }
            },
            _ => {},
        }
    }

    let scanner = thread_spawn(engine::scan, copy(targets), o.force);
    if !o.force && !o.dry && targets.len > 0 && helpers::is_tty(0) && helpers::is_tty(2) && !display.confirm(targets) {
        exit(1);
    }
    var remover = engine::Remover { display: display, rate: o.rate, dry: o.dry, sized: o.size, errors: errors };
    remover.run();
    thread_wait(scanner);
    display.finish(remover.deleted, o.size, remover.bytes);
    exit(if remover.errors > 0 { 1 } else { 0 });
}
