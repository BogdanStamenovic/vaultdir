#!/usr/bin/env bash
# End-to-end tests on throwaway vaults (needs sudo, cryptsetup, systemd, curl;
# the web cases need use-computer's venv, else they are SKIPPED and the run fails).
set -uo pipefail
V=$(cd "$(dirname "$0")/.." && pwd)/bin/vaultdir
T=$(mktemp -d); pass=0 fail=0
ok(){ echo "ok   $1"; pass=$((pass+1)); }; no(){ echo "FAIL $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1"; fi; }
cleanup(){ for n in vt1 vt2 vhb vblank vsz vdel; do VAULTDIR_CONF=$T/$n.conf "$V" close $n >/dev/null 2>&1; done; rm -rf "$T"; }
trap cleanup EXIT
mk(){ mkdir -p "$T/$1/m"; printf 'IMAGE=%s/%s/img\nMOUNT=%s/%s/m\nTIMEOUT=%s\nSIZE=32M\nHEADER_BACKUP=%s/%s/hdr\n' "$T" "$1" "$T" "$1" "$2" "$T" "$1" > "$T/$1.conf"; }
printf 'test-passphrase-123' > "$T/key"; chmod 600 "$T/key"

mk vt1 10min; export VAULTDIR_CONF=$T/vt1.conf
echo a > "$T/vt1/m/a"; mkdir "$T/vt1/m/d"; echo b > "$T/vt1/m/d/b"; echo "VAULTDIR-PLAINTEXT-MARKER-7f3a9c2e" > "$T/vt1/m/marker"
check "init refuses a non-empty MOUNT without --adopt" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 >/dev/null 2>&1 && [ ! -e $T/vt1/img ]'
check "init --adopt" 'VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 --adopt >/dev/null'
check "adopted files readable inside" '[ "$(cat $T/vt1/m/a $T/vt1/m/d/b)" = "a
b" ]'
check "status 0 when open" '"$V" status vt1 >/dev/null'
printf 'wrong-passphrase-xyz' > "$T/wrongkey"
check "check: the right passphrase verifies" 'VAULTDIR_TEST_KEYFILE=$T/key "$V" check vt1 >/dev/null 2>&1'
check "check: a wrong one is refused" '! VAULTDIR_TEST_KEYFILE=$T/wrongkey "$V" check vt1 >/dev/null 2>&1'
check "check: the vault stays open and mounted" '"$V" status vt1 >/dev/null'
check "require 0 when open" '"$V" require vt1 2>/dev/null'
check "originals gone from plain disk after adopt" '[ ! -e $T/vt1/m/a ] || findmnt $T/vt1/m >/dev/null'
check "LUKS header backup written" '[ -s $T/vt1/hdr ] && sudo cryptsetup isLuks $T/vt1/hdr'
check "mounted noexec" 'findmnt -no OPTIONS $T/vt1/m | grep -q noexec'
check "close" '"$V" close vt1 >/dev/null'
check "closed MOUNT is empty" '[ -z "$(ls -A $T/vt1/m)" ]'
check "status 3 when closed" '"$V" status vt1 >/dev/null; [ $? = 3 ]'
check "require 3 when closed" '"$V" require vt1 2>/dev/null; [ $? = 3 ]'
check "plaintext not in the image" '! grep -qa VAULTDIR-PLAINTEXT-MARKER-7f3a9c2e $T/vt1/img'
echo stray > "$T/vt1/m/stray"
check "open refuses stray files in MOUNT" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" open vt1 >/dev/null 2>&1'
rm "$T/vt1/m/stray"
check "init refuses an existing image" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 >/dev/null 2>&1'
sed -i 's/^TIMEOUT=.*/TIMEOUT=15s/' "$T/vt1.conf"
check "open" 'VAULTDIR_TEST_KEYFILE=$T/key "$V" open vt1 >/dev/null'
check "timer closes it" 'timeout 60 bash -c "until ! findmnt $T/vt1/m >/dev/null; do sleep 2; done" && [ ! -e /dev/mapper/vaultdir-vt1 ]'

# busy at the timer: close must fail, the alert must run, and the vault must stay open
printf '#!/bin/sh\ncp "$1" %s/alerted\n' "$T" > "$T/alert.sh"; chmod 0755 "$T/alert.sh"; chmod 0711 "$T"
sed -i 's/^TIMEOUT=.*/TIMEOUT=15s/' "$T/vt1.conf"; echo "ALERT_CMD=$T/alert.sh" >> "$T/vt1.conf"
VAULTDIR_TEST_KEYFILE=$T/key "$V" open vt1 >/dev/null
( cd "$T/vt1/m" && sleep 45 ) & holder=$!
check "busy timer close: alert sent" 'timeout 40 bash -c "until [ -s $T/alerted ]; do sleep 2; done" && grep -q "FAILED" $T/alerted'
check "busy timer close: vault stays open" '"$V" status vt1 >/dev/null'
check "busy timer close: retry armed" 'timeout 15 bash -c "until [ \"\$(systemctl show vaultdir-close-vt1.service -p SubState --value)\" = auto-restart ]; do sleep 1; done"'
kill $holder 2>/dev/null; wait $holder 2>/dev/null
"$V" close vt1 >/dev/null
# A unit in auto-restart reports "activating", so is-active alone would pass a live retry loop.
check "manual close stops the retry loop" 'case $(systemctl show vaultdir-close-vt1.service -p ActiveState --value) in inactive|failed) true;; *) false;; esac && ! systemctl is-active -q vaultdir-close-vt1.timer'
sed -i '/^ALERT_CMD=/d' "$T/vt1.conf"

# a failed format (here: an unreadable key file) must not leave a blank image that blocks retries
mk vblank 10min
mk vhb 10min; sed -i "s#^HEADER_BACKUP=.*#HEADER_BACKUP=$T/no-such-dir/hdr#" "$T/vhb.conf"
check "missing HEADER_BACKUP dir: refused, nothing created" '! VAULTDIR_CONF=$T/vhb.conf VAULTDIR_TEST_KEYFILE=$T/key "$V" init vhb >/dev/null 2>&1; [ ! -e $T/vhb/img ]'
check "failed init leaves no image" '! VAULTDIR_CONF=$T/vblank.conf VAULTDIR_TEST_KEYFILE=$T/does-not-exist "$V" init vblank >/dev/null 2>&1; [ ! -e $T/vblank/img ]'

# resize: contents survive, the filesystem follows at the next open, nothing shrinks
export TK=$T/key; run(){ local n=$1; shift; VAULTDIR_CONF=$T/$n.conf VAULTDIR_TEST_KEYFILE=$TK "$V" "$1" "$n" "${@:2}"; }
fsmb(){ echo $(( $(stat -f -c '%b*%S' "$1") / 1048576 )); }
mk vsz 10min; echo keepme > "$T/vsz/m/k"
check "init --size beats the config" 'run vsz init --adopt --size 40M >/dev/null && [ "$(stat -c %s $T/vsz/img)" = $((40*1048576)) ]'
check "init --size refuses nonsense" '! run vblank init --size 5X >/dev/null 2>&1 && [ ! -e $T/vblank/img ]'
check "init bigger than the disk: refused, no image left" '! run vblank init --size 900000T >/dev/null 2>&1 && [ ! -e $T/vblank/img ]'
check "resize an OPEN vault" 'run vsz resize 300M >/dev/null && [ "$(stat -c %s $T/vsz/img)" = $((300*1048576)) ]'
check "resize open: files still readable, old size" '[ "$(cat $T/vsz/m/k)" = keepme ] && [ $(fsmb $T/vsz/m) -lt 40 ]'
run vsz close >/dev/null; run vsz open >/dev/null
check "after reopening: new size, contents kept" '[ $(fsmb $T/vsz/m) -gt 220 ] && [ "$(cat $T/vsz/m/k)" = keepme ]'
check "the new space is really writable" 'head -c 150M /dev/urandom > $T/vsz/m/big && a=$(sha256sum < $T/vsz/m/big) && run vsz close >/dev/null && run vsz open >/dev/null && [ "$(sha256sum < $T/vsz/m/big)" = "$a" ]'
run vsz close >/dev/null
check "resize a CLOSED vault" 'run vsz resize 400M >/dev/null && run vsz open >/dev/null && [ $(fsmb $T/vsz/m) -gt 320 ] && [ "$(cat $T/vsz/m/k)" = keepme ]'
run vsz close >/dev/null
check "resize never shrinks" '! run vsz resize 64M >/dev/null 2>&1 && [ "$(stat -c %s $T/vsz/img)" = $((400*1048576)) ]'
check "resize beyond the disk: refused, size unchanged" '! run vsz resize 900000T >/dev/null 2>&1 && [ "$(stat -c %s $T/vsz/img)" = $((400*1048576)) ]'
check "resize refuses nonsense" '! run vsz resize 5X >/dev/null 2>&1 && ! run vsz resize >/dev/null 2>&1'
check "filesystem clean after growing" 'sudo cryptsetup open --key-file $TK $T/vsz/img vaultdir-vsz && sudo e2fsck -fn /dev/mapper/vaultdir-vsz >/dev/null 2>&1; r=$?; sudo cryptsetup close vaultdir-vsz; [ $r = 0 ]'

# delete: refusals first, each must leave the image in place
mk vdel 10min; run vdel init >/dev/null; cp "$T/vdel/hdr" "$T/hdr.copy"
check "delete refuses an open vault" '! run vdel delete --confirm vdel >/dev/null 2>&1 && [ -e $T/vdel/img ] && run vdel status >/dev/null'
run vdel close >/dev/null
check "delete without a terminal needs --confirm" '! run vdel delete </dev/null >/dev/null 2>&1 && run vdel check >/dev/null'
check "delete refuses the wrong name" '! run vdel delete --confirm vsz >/dev/null 2>&1 && run vdel check >/dev/null'
# The name is typed after a pause: sudo's own pty swallows input that comes before the question.
typed(){ (sleep 3; echo "$1"; sleep 3) | script -qec "VAULTDIR_CONF=$T/vdel.conf $V delete vdel" /dev/null > "$T/typed" 2>&1; }
check "delete on a terminal: wrong name refused" 'typed nope; grep -q "does not match" $T/typed && run vdel check >/dev/null'
echo precious > "$T/notavault"; sed "s#^IMAGE=.*#IMAGE=$T/notavault#" "$T/vdel.conf" > "$T/vwrong.conf"
check "delete refuses a file that is no vault" '! run vwrong delete --confirm vwrong >/dev/null 2>&1 && [ "$(cat $T/notavault)" = precious ]'
cp "$T/vsz/hdr" "$T/other.hdr"; ln "$T/vdel/img" "$T/img.kept"
check "delete removes image, header backup and mount point" 'run vdel delete --confirm vdel >/dev/null && [ ! -e $T/vdel/img ] && [ ! -e $T/vdel/hdr ] && [ ! -e $T/vdel/m ]'
check "the keys are gone from the data itself" '! sudo cryptsetup open --test-passphrase --key-file $TK $T/img.kept 2>/dev/null'
check "delete stops the timer" '! systemctl is-active -q vaultdir-close-vdel.timer'
sed -i "s#^HEADER_BACKUP=.*#HEADER_BACKUP=$T/other.hdr#" "$T/vdel.conf"
check "delete on a terminal works; another vault's header backup is left alone" 'cp $T/other.hdr $T/o2 && rm $T/other.hdr && mkdir -p $T/vdel/m && run vdel init >/dev/null && run vdel close >/dev/null && cp $T/o2 $T/other.hdr && typed vdel; grep -q "belongs to another vault" $T/typed && [ ! -e $T/vdel/img ] && cmp -s $T/o2 $T/other.hdr'

PY=${VAULTDIR_PY:-$HOME/.local/share/ownbox/tools/use-computer/.venv/bin/python}
if "$PY" -c 'import use_computer.secretpage' 2>/dev/null; then
  sed -i 's/^TIMEOUT=.*/TIMEOUT=10min/' "$T/vt1.conf"
  ( "$V" open vt1 --web > "$T/w.out" 2> "$T/w.err"; echo "exit=$?" >> "$T/w.out" ) &
  U=""; for _ in $(seq 1 30); do U=$(grep -oE 'http://[^ ]+' "$T/w.err" | head -1); [ -n "$U" ] && break; sleep 1; done
  check "web page served" '[ -n "$U" ]'
  check "web rejects a wrong passphrase" 'curl -s -m 10 --data-urlencode secret=wrong-passphrase "$U" | grep -q "Wrong passphrase"'
  check "web accepts the right one" 'curl -s -m 60 --data-urlencode "secret=$(cat $T/key)" "$U" | grep -q Unlocked'
  sleep 3
  check "vault open after web unlock" '"$V" status vt1 >/dev/null'
  check "web link dead after use" '[ "$(curl -s -o /dev/null -w %{http_code} -m 5 "$U")" != 200 ]'
  ( "$V" check vt1 --web > "$T/c.out" 2> "$T/c.err"; echo "exit=$?" >> "$T/c.out" ) &
  U=""; for _ in $(seq 1 30); do U=$(grep -oE 'http://[^ ]+' "$T/c.err" | head -1); [ -n "$U" ] && break; sleep 1; done
  check "web check: a wrong passphrase is NOT verified" 'curl -s -m 30 --data-urlencode secret=wrong-passphrase-xyz "$U" | grep -q "does NOT open"'
  check "web check: the right one is verified" 'curl -s -m 60 --data-urlencode "secret=$(cat $T/key)" "$U" | grep -q Verified'
  sleep 2
  check "web check: exit 0 and the vault still open" 'grep -q exit=0 $T/c.out && "$V" status vt1 >/dev/null'
  "$V" close vt1 >/dev/null
else
  no "web cases SKIPPED: use_computer.secretpage not importable with $PY"
fi
echo "vaultdir: $pass passed, $fail failed"
echo "== crash test"; bash "$(dirname "$0")/crash-adopt.sh" "$(cd "$(dirname "$0")/.." && pwd)" || fail=$((fail+1))
echo "== late failure"; bash "$(dirname "$0")/late-fail.sh" "$(cd "$(dirname "$0")/.." && pwd)" || fail=$((fail+1))
[ $fail = 0 ]
