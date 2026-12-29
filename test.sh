#!/bin/bash
# Checks what softrm deletes and what it must leave alone, on real files.
# Usage: test.sh [binary]. Runs in a new directory under ~/.cache; the subvolume
# checks need that to be btrfs.
S=$(realpath "${1:-$(dirname "$0")/softrm}")
W=$(mktemp -d ~/.cache/softrm-test.XXXXXX) && cd "$W" || exit 1
trap 'chmod -R u+w "$W"; rm -rf "$W"' EXIT
failed=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }

mkdir -p keep a/b/c; echo k >keep/f
ln -s ../keep a/link; ln -s /nonexistent a/b/dangling; mkfifo a/b/fifo
touch 'a/b/sp ace' $'a/b/new\nline' $'a/b/\xff\xfe' a/b/-rf a/.hidden "a/b/$(printf 'n%.0s' {1..255})"
out=$($S -n a 2>&1); ok "dry run counts and keeps" '[ "$out" = "would remove 12 entries" ] && [ -d a/b/c ]'
$S -q a; ok "mixed tree" '[ $? = 0 ] && [ ! -e a ]'
ok "symlink target kept" '[ -f keep/f ]'
mkdir d; touch d/x; ln -s d l
$S -q l; ok "symlink argument" '[ ! -L l ] && [ -f d/x ]'
$S -q d//; ok "trailing slashes" '[ ! -e d ]'
mkdir -p s/in; ln -s ../../keep s/in/out; ln -s .. s/in/loop; ln -s "$W/keep" s/abs; ln -s keep dirlink
$S -q s; ok "links out of the tree and loops" '[ $? = 0 ] && [ ! -e s ] && [ -f keep/f ]'
$S -q dirlink/; ok "link/ removes only the link" '[ ! -L dirlink ] && [ -f keep/f ]'

# Swap a directory after it was listed. The slow rate keeps softrm busy with race/N first.
race() { mkdir -p race/sub victim; touch race/{1..80} race/sub/data victim/data
  $S -q --rate 80 race 2>err.txt & sleep 0.4; mv race/sub moved; eval "$1"; wait $!; }
race 'ln -s ../victim race/sub'
ok "directory swapped for a symlink" '[ $? = 1 ] && [ -f victim/data ] && [ -f moved/data ] && [ -L race/sub ]'
rm -r race moved; race 'mv victim race/sub'
ok "directory swapped for another" '[ $? = 1 ] && [ -f race/sub/data ] && grep -q "race/sub" err.txt'
rm -r race moved
touch f1 ./-x; $S -q -rf f1 -- -x; ok "files, -rf and --" '[ ! -e f1 ] && [ ! -e ./-x ]'
mkdir -p m1/s m2; touch m1/s/f; $S -q m1 "$W/m2" m1 2>/dev/null; ok "several targets, one twice" '[ ! -e m1 ] && [ ! -e m2 ]'
for p in / . .. keep/. keep/.. /// ""; do $S -q "$p" 2>/dev/null; ok "refuses '$p'" "[ $? = 2 ]"; done
ok "still intact" '[ -f keep/f ]'
$S -q missing 2>/dev/null; ok "missing path fails" '[ $? = 1 ]'
$S -q -f missing no/such/dir keep/f/x 2>/dev/null; ok "-f ignores missing paths" '[ $? = 0 ]'

# Always with -n: if a check fails here, nothing may be lost.
refuses() { local e; e=$(cd "${3:-.}" && $S -n -f "$1" 2>&1); ok "refuses $1, $2" "[ $? = 2 ] && [[ \$e = *'$2'* ]]"; }
mkdir -p in/side; ln -s "$HOME/.." up
refuses "$HOME" "your home directory"
refuses "$HOME/" "your home directory"
refuses "up/$(basename "$HOME")" "your home directory"
refuses /home "your home directory"
refuses ../../in "the current directory" in/side
refuses "$W" "the current directory"
refuses /usr "directly in /"
[ -L /bin ] && refuses /bin "directly in /"
refuses /root "directly in /"
refuses /proc "a mount point"
[ "$(dirname "$HOME")" = /home ] && (cd / && HOME=/nonexistent $S -n -q "$W/up/$(basename "$HOME")" 2>/dev/null); ok "home directory refused without HOME" '[ $? = 2 ]'
$S -n -f --no-protect in 2>/dev/null; ok "--no-protect allows it" '[ $? = 0 ] && [ -d in/side ]'

# script(1) provides a terminal. Outside one, nothing is asked.
answer() { mkdir -p q; touch q/f; echo "$1" | script -qec "$S $2 q" /dev/null >out.txt; }
answer n; ok "asks on a terminal, no keeps" '[ -f q/f ] && grep -q "$W/q" out.txt && grep -q "2 entries" out.txt'
answer ""; ok "just Enter keeps" '[ -f q/f ]'
answer y; ok "yes deletes" '[ ! -e q ]'
answer n -f; ok "-f does not ask" '[ ! -e q ]'

mkdir -p at/sub; touch -d 2020-01-01 at/sub at
$S -q -n at; ok "listing leaves access times alone" '[ "$(stat -c %x at/sub | cut -c1-4)" = 2020 ]'

long=$(printf 'a%.0s' {1..200}); long=$long/$long/$long/$long/$long/$long; mkdir -p "$long"; touch "$long/f"
$S -q "$long/f" 2>/dev/null; ok "path over 1,023 bytes" '[ $? = 0 ] && [ ! -e "$long/f" ]'

mkdir -p p/ro p/ok; touch p/ro/f p/ok/f; chmod 555 p/ro
want="softrm: cannot remove 'p/ro/f': Permission denied"
out=$($S -q p 2>&1); ok "permission error reported" '[ $? = 1 ] && [ "$out" = "$want" ]'
ok "the rest is deleted" '[ -f p/ro/f ] && [ ! -e p/ok ]'
mkdir -p p/x/y; chmod 000 p/x/y
want="softrm: cannot remove 'p/x/y': Permission denied"
out=$($S -n p 2>&1); ok "dry run names what it cannot read" '[ $? = 1 ] && [[ $out = "$want"* ]]'
chmod 755 p/x/y
mkdir $'p/x/\e[31mred'; touch $'p/x/\e[31mred/f'; chmod 555 $'p/x/\e[31mred'
want="softrm: cannot remove 'p/x/\\x1b[31mred/f': Permission denied"
out=$($S -q p/x 2>&1); ok "control characters escaped in errors" '[ "$out" = "$want" ]'

python3 - <<'E'
import os
os.mkdir('deep'); fd = os.open('deep', os.O_RDONLY)
for _ in range(3000):
    os.mkdir('dir-level-name', dir_fd=fd)
    n = os.open('dir-level-name', os.O_RDONLY, dir_fd=fd); os.close(fd); fd = n
for d in range(40):
    os.makedirs(f'wide/{d}/sub')
    for i in range(500): open(f'wide/{d}/file-{i}', 'w').close()
E
$S -q deep; ok "3000 levels, past PATH_MAX" '[ $? = 0 ] && [ ! -e deep ]'
out=$($S wide 2>&1); ok "20,081 entries counted" '[[ $out = "removed 20081 entries"* ]] && [ ! -e wide ]'

mkdir z; head -c 3M /dev/urandom >z/big; head -c 1M /dev/urandom >z/one; ln z/one z/two
head -c 5M /dev/urandom >kept; ln kept z/linked; truncate -s 1G z/sparse; ln -s big z/sym; sync -f .
out=$($S --size z 2>&1); ok "size counts disk use, hard links once" '[[ $out = "removed 7 entries (4.0M)"* ]] && [ -f kept ]'

if unshare -Urm true 2>/dev/null; then
  mkdir -p behind b/mnt b/other; touch behind/data b/other/f
  unshare -Urm sh -c 'mount --bind behind b/mnt && "$1" -q b 2>/dev/null' - "$S"
  ok "bind mount of the same filesystem kept" '[ $? = 1 ] && [ -f behind/data ] && [ ! -e b/other ]'
fi

if btrfs -q subvolume create sv 2>/dev/null; then
  mkdir sv/m; btrfs -q subvolume create sv/m/root; touch sv/m/root/data sv/m/f
  btrfs -q subvolume snapshot sv snap
  $S -q snap/m; ok "snapshot placeholder removed" '[ $? = 0 ] && [ ! -e snap/m ]'
  $S -q sv/m 2>/dev/null; ok "nested subvolume kept" '[ $? = 1 ] && [ -f sv/m/root/data ] && [ ! -e sv/m/f ]'
fi
exit $failed
