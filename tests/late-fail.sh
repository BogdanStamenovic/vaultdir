#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok() never fails, so A && ok || no is safe here
# init must never delete an image that may be a vault. From security's 2026-12-17 demo
# against 1ca0670, where a late failure plus a failing isLuks deleted the only copy.
# Two independent layers, one scenario each, so removing either layer fails a test:
#   late:  failure AFTER the --adopt shred, isLuks says "not LUKS" (1)  -> only the formatted flag saves it
#   late4: the same, isLuks errors (4, as for access denied)           -> both layers save it
#   early: format fails (no key file), isLuks errors (4)                -> only the exact-1 rule keeps it
# Usage: late-fail.sh REPO_DIR
set -uo pipefail
V=$1/bin/vaultdir; pass=0 fail=0
ok(){ echo "ok   $1"; pass=$((pass+1)); }; no(){ echo "FAIL $1"; fail=$((fail+1)); }
run(){ # scenario isluks_rc
  local s=$1 irc=$2 T; T=$(mktemp -d)
  mkdir -p "$T/m" "$T/hb"; echo only-copy-secret > "$T/m/s"
  printf 'IMAGE=%s/img\nMOUNT=%s/m\nTIMEOUT=10min\nSIZE=32M\nHEADER_BACKUP=%s/hb/hdr\n' "$T" "$T" "$T" > "$T/c.conf"
  printf 'test-passphrase-123' > "$T/key"
  cat > "$T/fsudo" <<EOS
#!/usr/bin/env bash
case "\$1 \$2" in
  "cryptsetup isLuks") echo "simulated isLuks exit $irc" >&2; exit $irc;;
  "cryptsetup luksHeaderBackup") echo "simulated header backup failure" >&2; exit 1;;
esac
exec sudo "\$@"
EOS
  chmod +x "$T/fsudo"
  local key=$T/key; [ "$s" = early ] && key=$T/no-such-key
  VAULTDIR_CONF=$T/c.conf VAULTDIR_TEST_KEYFILE=$key VAULTDIR_SUDO=$T/fsudo "$V" init vdel --adopt >"$T/out" 2>&1; local rc=$?
  if [ "$s" = early ]; then
    [ $rc != 0 ] && ! grep -q "and shredded the plaintext originals" "$T/out" && ok "$s: format failed before any shred" || no "$s: unexpected (rc=$rc): $(tail -2 "$T/out")"
    [ -e "$T/img" ] && ok "$s: image kept when isLuks could not answer" || no "$s: image deleted on an isLuks error"
    [ -e "$T/m/s" ] && ok "$s: originals intact" || no "$s: originals lost"
  else
    [ $rc != 0 ] && grep -q "and shredded the plaintext originals" "$T/out" && ok "$s: init failed AFTER the shred" || no "$s: the failure did not land after the shred (rc=$rc): $(tail -2 "$T/out")"
    [ -e "$T/img" ] && ok "$s: vault image kept" || no "$s: vault image DELETED, the only copy is gone"
    sudo umount "$T/m" 2>/dev/null; sudo cryptsetup close vaultdir-vdel 2>/dev/null
    if [ -e "$T/img" ] && sudo cryptsetup open --key-file "$T/key" "$T/img" vaultdir-vdel && sudo mount -o ro /dev/mapper/vaultdir-vdel "$T/m" && sudo grep -q only-copy-secret "$T/m/s"; then
      ok "$s: secret readable from the kept image"; else no "$s: secret not recoverable"; fi
  fi
  sudo umount "$T/m" 2>/dev/null; sudo cryptsetup close vaultdir-vdel 2>/dev/null
  for u in vaultdir-close-vdel.timer vaultdir-close-vdel.service; do sudo systemctl stop $u 2>/dev/null; done
  sudo rm -rf -- "$T"
}
run late 1; run late4 4; run early 4
echo "late-fail: $pass passed, $fail failed"; [ $fail = 0 ]
