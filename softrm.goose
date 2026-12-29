// softrm: rm -rf with progress.
//
//   options   the command line
//   protect   refuses targets that are almost certainly a mistake
//   scan      a thread that lists the trees and sends events
//   remove    deletes what the events name, at the same time
//   pace      the rate limit
//   progress  the progress line, errors and the summary
//   sys       Linux calls, in sys.c
//
// Build: goose build softrm.goose    Test: ./test.sh

import std;
import os;
import options;
import sys;
import protect;
import scan;
import remove;
import pace;
import progress;

fn die(message: const u8[:]) {
    write_stderr(str("softrm: ", message, "\n"));
    exit(2);
}

fn trim_slashes(path: const u8[:]) -> const u8[:] {
    var end = path.len;
    while end > 0 && path[end - 1] == '/' { end--; }
    return path[..end];
}

// Splits a path into the directory holding it and its name there. The name is empty for
// `/`, `.` and `..`, which are never deleted.
fn split_target(path: const u8[:]) -> const u8[:], const u8[:] {
    let end = trim_slashes(path).len;
    var start = end;
    while start > 0 && path[start - 1] != '/' { start--; }
    let name = path[start..end];
    if name == "." || name == ".." { return path[..start], ""; }
    return path[..start], name;
}

fn main() {
    var o = options::Options { .. };
    let args = args();
    let wrong = o.parse(args[1..]);
    if wrong.len > 0 { die(str(wrong, "\nTry 'softrm --help' for more information.")); }
    if o.help { print(options::USAGE); return; }
    // Check every path before deleting anything.
    for p in o.paths {
        let parent, name = split_target(p);
        if name.len > 0 { continue; }
        let path = progress::path_text("", p);
        if p.len == 0 { die("cannot remove '': No such file or directory"); }
        if trim_slashes(p).len == 0 { die("it is dangerous to operate recursively on '/'"); }
        die(str("refusing to remove '.' or '..' directory: '", path, "'"));
    }

    sys::raise_fd_limit();         // deep trees need one descriptor per level
    var display = progress::Display { quiet: o.quiet, dry: o.dry };
    var errors = 0;
    var targets: scan::Target[>..] = [];
    for p in o.paths {
        let parent, name = split_target(p);
        let dir = str(parent, "\0");
        let fd = sys::open_path(if parent.len == 0 { ".\0" } else { dir });
        if fd >= 0 {
            let named = str(name, "\0");
            let objection = if o.protect { protect::objection(fd, named) } else { "" };
            if objection.len > 0 {
                die(str("refusing to remove '", progress::path_text("", p), "': ", objection,
                        "\nsoftrm: use --no-protect to override this failsafe"));
            }
            targets.push(scan::Target { fd: fd, parent: dir[..], name: named[..] });
        } else if !o.force || (fd != -sys::ENOENT && fd != -sys::ENOTDIR) {
            display.report_failure(progress::path_text("", p), -fd);
            errors++;
        }
    }

    let scanner = thread_spawn(scan::run, copy(targets), o.force);
    if !o.force && !o.dry && targets.len > 0 && sys::is_tty(0) && sys::is_tty(2) && !display.confirm(targets) {
        exit(1);
    }
    var pacer = pace::Pacer { rate: o.rate };
    var remover = remove::Remover { pacer: pacer, display: display, dry: o.dry, sized: o.size, errors: errors };
    remover.run();
    thread_wait(scanner);
    var freed: u8[>..] = [];
    if o.size { format(freed, " (", progress::size(remover.bytes), ")"); }
    display.finish(remover.deleted, freed);
    exit(if remover.errors > 0 { 1 } else { 0 });
}
