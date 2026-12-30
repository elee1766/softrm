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
