// The command line.
import std;

namespace options;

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

// Sets the rate and returns an empty string, or what is wrong with it.
fn set_rate(o: Options&, text: u8[:]) -> u8[>..] {
    let n, ok = parse_int(text);
    if !ok || n < 1 { return str("invalid rate: '", text, "'"); }
    o.rate = n;
    return str("");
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
        if a.len < 2 || a[0] != '-' { o.paths.push(a); }
        else if a == "--dry-run" { o.dry = true; }
        else if a == "--force" { o.force = true; }
        else if a == "--no-protect" { o.protect = false; }
        else if a == "--quiet" { o.quiet = true; }
        else if a == "--size" { o.size = true; }
        else if a == "--help" { o.help = true; }
        else if a == "--recursive" {}
        else if a == "--rate" || starts_with(a, "--rate=") {
            let arg = if a.len > 6 { a[7..] } else if i < args.len { args[i] } else {
                return str("option '--rate' requires an argument");
            };
            if a.len == 6 { i++; }
            let wrong = o.set_rate(arg);
            if wrong.len > 0 { return wrong; }
        }
        else if a[1] == '-' { return str("unrecognized option '", a, "'"); }
        else {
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
    }
    if o.paths.len == 0 && !o.help { return str("missing operand"); }
    return str("");
}
