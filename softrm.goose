// softrm: rm -rf with progress.
//
//   options   the command line
//   helpers   shared path, name, and formatting utilities
//   protect   refuses targets that are almost certainly a mistake
//   scan      a thread that lists the trees and ships packed event batches
//   remove    deletes what the batches name, using case-function dispatch
//   pace      the rate limit
//   progress  the progress line, errors and the summary
//   sys       Linux calls, inlined from sys.h
//
// Build: goose build softrm.goose    Test: ./test.sh

import helpers;
import options;
import os;
import pace;
import progress;
import protect;
import remove;
import scan;
import std;
import sys;

fn die(message: const u8[:]) {
    write_stderr(str("softrm: ", message, "\n"));
    exit(2);
}

fn main() {
    var o = options::Options { .. };
    let args = args();
    let wrong = o.parse(args[1..]);
    if wrong.len > 0 { die(str(wrong, "\nTry 'softrm --help' for more information.")); }
    if o.help { print(options::USAGE); return; }

    // Validate every path before opening or deleting anything.
    for p in o.paths {
        match helpers::parse_target(p) {
            Empty => die("cannot remove '': No such file or directory"),
            Root => die("it is dangerous to operate recursively on '/'"),
            Dot => die(str("refusing to remove '.' or '..' directory: '", helpers::escaped(p), "'")),
            Ok _ => {},
        }
    }

    sys::raise_fd_limit();         // deep trees need one descriptor per level
    var display = progress::Display { quiet: o.quiet, dry: o.dry };
    var errors = 0;
    var targets: scan::Target[>..] = [];
    for p in o.paths {
        match helpers::parse_target(p) {
            Ok t => {
                let dir = str(t.parent, "\0");
                let fd = sys::open_path(if t.parent.len == 0 { ".\0" } else { dir });
                if fd >= 0 {
                    let named = str(t.name, "\0");
                    let objection = if o.protect { protect::objection(fd, named) } else { "" };
                    if objection.len > 0 {
                        die(str("refusing to remove '", helpers::escaped(p), "': ", objection,
                                "\nsoftrm: use --no-protect to override this failsafe"));
                    }
                    targets.push(scan::Target { fd: fd, parent: dir[..], name: named[..] });
                } else if !o.force || (fd != -sys::ENOENT && fd != -sys::ENOTDIR) {
                    display.report_issue("", p, progress::Issue.Errno { code: -fd });
                    errors++;
                }
            },
            _ => {},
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
    display.finish(remover.deleted, o.size, remover.bytes);
    exit(if remover.errors > 0 { 1 } else { 0 });
}
