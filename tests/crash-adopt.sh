#!/usr/bin/env bash
# Crash test for vaultdir init --adopt: SIGKILL vaultdir at the read-back remount
# (the moment after the copy, before verification), then assert the plaintext
# originals are intact and the image, reopened cold, holds a complete copy.
# Usage: crash-adopt.sh REPO_DIR
set -uo pipefail
V=$1/bin/vaultdir; T=$(mktemp -d); pass=0 fail=0
ok(){ echo "ok   $1"; pass=$((pass+1)); }; no(){ echo "FAIL $1"; fail=$((fail+1)); }
cleanup(){ sudo umount "$T"/chk 2>/dev/null; sudo cryptsetup close vaultdir-vc1 2>/dev/null; for d in "$T"/tmp/vaultdir-vc1.*; do sudo umount "$d" 2>/dev/null; done; sudo rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/m/d" "$T/tmp" "$T/chk"
printf 'IMAGE=%s/img\nMOUNT=%s/m\nTIMEOUT=10min\nSIZE=32M\n' "$T" "$T" > "$T/c.conf"
printf 'test-passphrase-123' > "$T/key"; chmod 600 "$T/key"
echo secret-a > "$T/m/a"; echo secret-b > "$T/m/d/b"; head -c 200000 /dev/urandom > "$T/m/big"
( builtin cd "$T/m" && find . -type f -exec sha256sum {} + | sort ) > "$T/before"
cat > "$T/fakesudo" <<EOF
#!/usr/bin/env bash
# count mounts of the staging dir; on the 2nd (the read-back remount) kill vaultdir
if [ "\$1" = mount ] && [[ "\${@: -1}" == $T/tmp/vaultdir-vc1.* ]]; then
  n=\$(( \$(cat $T/mounts 2>/dev/null || echo 0) + 1 )); echo \$n > $T/mounts
  if [ \$n = 2 ]; then kill -9 \$PPID; exit 137; fi
fi
exec sudo "\$@"
EOF
chmod +x "$T/fakesudo"
VAULTDIR_CONF=$T/c.conf VAULTDIR_TEST_KEYFILE=$T/key VAULTDIR_SUDO=$T/fakesudo TMPDIR=$T/tmp \
  "$V" init vc1 --adopt >"$T/out" 2>&1; rc=$?
[ "$(cat $T/mounts 2>/dev/null)" = 2 ] && ok "crash injected at the read-back remount (rc=$rc)" || no "crash point not reached (mounts=$(cat $T/mounts 2>/dev/null), rc=$rc): $(tail -3 $T/out)"
( builtin cd "$T/m" && find . -type f -exec sha256sum {} + | sort ) > "$T/after"
cmp -s "$T/before" "$T/after" && ok "plaintext originals intact after the crash" || no "originals damaged or shredded after the crash"
sudo cryptsetup close vaultdir-vc1 2>/dev/null
sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
if sudo cryptsetup open --key-file "$T/key" "$T/img" vaultdir-vc1 && sudo mount -o ro "/dev/mapper/vaultdir-vc1" "$T/chk"; then
  ( builtin cd "$T/chk" && sudo find . -type f -exec sha256sum {} + | sort ) > "$T/image"
  cmp -s "$T/before" "$T/image" && ok "cold-reopened image holds a complete copy" || no "image copy incomplete after the crash"
else no "image did not reopen after the crash"; fi
echo "crash-adopt: $pass passed, $fail failed"; [ $fail = 0 ]
