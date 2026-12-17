#!/usr/bin/env bash
# End-to-end tests on throwaway vaults (needs sudo, cryptsetup, systemd, curl;
# the web cases need use-computer's venv, else they are SKIPPED and the run fails).
set -uo pipefail
V=$(cd "$(dirname "$0")/.." && pwd)/bin/vaultdir
T=$(mktemp -d); pass=0 fail=0
ok(){ echo "ok   $1"; pass=$((pass+1)); }; no(){ echo "FAIL $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1"; fi; }
cleanup(){ for n in vt1 vt2; do VAULTDIR_CONF=$T/$n.conf "$V" close $n >/dev/null 2>&1; done; rm -rf "$T"; }
trap cleanup EXIT
mk(){ mkdir -p "$T/$1/m"; printf 'IMAGE=%s/%s/img\nMOUNT=%s/%s/m\nTIMEOUT=%s\nSIZE=32M\n' "$T" "$1" "$T" "$1" "$2" > "$T/$1.conf"; }
printf 'test-passphrase-123' > "$T/key"; chmod 600 "$T/key"

mk vt1 10min; export VAULTDIR_CONF=$T/vt1.conf
echo a > "$T/vt1/m/a"; mkdir "$T/vt1/m/d"; echo b > "$T/vt1/m/d/b"
check "init refuses a non-empty MOUNT without --adopt" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 >/dev/null 2>&1 && [ ! -e $T/vt1/img ]'
check "init --adopt" 'VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 --adopt >/dev/null'
check "adopted files readable inside" '[ "$(cat $T/vt1/m/a $T/vt1/m/d/b)" = "a
b" ]'
check "status 0 when open" '"$V" status vt1 >/dev/null'
check "close" '"$V" close vt1 >/dev/null'
check "closed MOUNT is empty" '[ -z "$(ls -A $T/vt1/m)" ]'
check "status 3 when closed" '"$V" status vt1 >/dev/null; [ $? = 3 ]'
check "plaintext not in the image" '! grep -qa "^b$" $T/vt1/img'
echo stray > "$T/vt1/m/stray"
check "open refuses stray files in MOUNT" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" open vt1 >/dev/null 2>&1'
rm "$T/vt1/m/stray"
check "init refuses an existing image" '! VAULTDIR_TEST_KEYFILE=$T/key "$V" init vt1 >/dev/null 2>&1'
sed -i 's/^TIMEOUT=.*/TIMEOUT=15s/' "$T/vt1.conf"
check "open" 'VAULTDIR_TEST_KEYFILE=$T/key "$V" open vt1 >/dev/null'
check "timer closes it" 'timeout 60 bash -c "until ! findmnt $T/vt1/m >/dev/null; do sleep 2; done" && [ ! -e /dev/mapper/vaultdir-vt1 ]'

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
  "$V" close vt1 >/dev/null
else
  no "web cases SKIPPED: use_computer.secretpage not importable with $PY"
fi
echo "vaultdir: $pass passed, $fail failed"; [ $fail = 0 ]
