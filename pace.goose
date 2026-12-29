// Keeps deletes below the rate the user asked for.
// Backing off while the disk is busy was tried and removed: on btrfs the time a delete
// takes says little about the load, and going slower did not help other programs.
import std;
import os;

namespace pace;

let MS = 1000000;

struct Pacer {
    rate: i64,                     // entries per second, or 0 for no limit
    started: i64 = clock_ns(),
}

// Call after each delete.
fn pause(p: Pacer&, deleted: i64) {
    guard p.rate > 0 else { return; }
    let ms = deleted * 1000 / p.rate - (clock_ns() - p.started) / MS;
    if ms > 0 { sleep_ms(ms); }
}
