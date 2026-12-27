# vaultdir

A directory of secrets kept in an encrypted LUKS2 file. It's mounted only while someone who knows the passphrase has opened it, and it closes itself after a set time.

## How it works

- One LUKS2 image file per vault (argon2id; ext4 inside), mounted **at the directory itself** (`MOUNT`). When the vault is closed, the directory is empty. Every consumer then fails on a missing file instead of silently reading a plaintext copy. Nothing may live in `MOUNT` outside the vault; `open` refuses if something does.
- `open` arms a systemd timer (`vaultdir-close-NAME`) that closes the vault after `TIMEOUT`. Re-running `open` on an open vault re-arms it. If the timed close finds the mount busy, it runs `ALERT_CMD` and retries every 5 minutes (`Restart=on-failure`) until it succeeds or someone runs `close`.
- `init --adopt` copies the files in, flushes and unmounts the vault, mounts it again and compares what it **reads back**. Only then does it shred the originals, so a crash at any point leaves one complete copy.
- The passphrase is read by `cryptsetup` from the terminal, or, with `--web`, from a single-use page on the tailnet. The page is use-computer's `secretpage`: tailnet IP only, a 192-bit token in the path, dead after one success, 5 failures or 10 minutes. The passphrase goes from the HTTP body into cryptsetup's stdin. It never goes into argv, a file or the log, so the agent that started the unlock sees only the URL and the result.

## Install

```bash
ownbox install vaultdir
```

Needs `cryptsetup`, `sudo` and systemd. `--web` also needs use-computer installed through ownbox (its venv provides `secretpage`); set `VAULTDIR_PY` to a different Python that can import `use_computer` if yours lives elsewhere.

## Usage

```bash
vaultdir init NAME --adopt [--web] [--size 20G]   # create; --adopt moves MOUNT's files in, verifies the copy, shreds the originals
vaultdir open NAME [--web]           # unlock + mount + arm the auto-close timer
vaultdir close NAME                  # unmount + lock now (refuses, listing processes, if the mount is busy)
vaultdir status NAME                 # exit 0 open, 3 closed
vaultdir check NAME [--web]          # prove a passphrase opens the vault; changes nothing
vaultdir require NAME                # exit 0 open, 3 closed with a message: call it first in anything that WRITES into MOUNT
vaultdir resize NAME 20G             # make it bigger; contents stay; applies at the next open
vaultdir delete NAME                 # destroy it for good; asks you to type the name
```

`resize` takes `500M`, `20G`, `1T` and so on, up to the free disk space. It needs no passphrase: it extends the image file, and the next `open` grows the filesystem to match. On an open vault it's safe too, but the new size applies only after `close` and `open`. The space is reserved at once, so a 20G vault takes 20G on disk even when it's empty. A sparse file would look cheaper, but writes inside the vault would be lost once the disk filled up. It never shrinks.

`delete` works on a closed vault only and can't be undone. It erases the LUKS key slots first, then removes the header backup, the image and the empty mount directory. It leaves the config file, and tells you where that is. Without a terminal it needs `--confirm NAME`. It refuses a file that isn't a LUKS image, and leaves a header backup alone when it belongs to another vault.

Run `check --web` right after `init`, while the vault is still open, with the passphrase pasted from your password manager. If it fails, the files are still readable through the open mount, so nothing is lost. Close the vault and find out later and they are gone.

`require` exists because writers are the dangerous consumers. A reader fails on a missing file when the vault is closed. A writer would silently recreate plaintext in the empty directory.

Config, optional: `~/.config/vaultdir/NAME.conf`. It holds `KEY=value` lines, read and never sourced:

| Key | Default |
|---|---|
| `IMAGE` | `~/.NAME-vault.img` |
| `MOUNT` | `~/.NAME` |
| `TIMEOUT` | `2h` (`30s`, `45min`, `8h`) |
| `SIZE` | `64M` (at `init` only; `init --size` overrides it, `resize` changes it later) |
| `OPTS` | `nodev,nosuid,noexec` (mount options; scripts inside run as `bash FILE`) |
| `HEADER_BACKUP` | empty; a path makes `init` write `cryptsetup luksHeaderBackup` there (useless without the passphrase, saves the vault from one bad sector in the header) |
| `ALERT_CMD` | empty; a command that gets a message FILE appended when the timer's close fails |

Exit codes: 0 ok, 1 failed, 2 usage or refused, 3 closed (`status`).

## Tests

`bash tests/run.sh` creates throwaway vaults under a temp dir (needs sudo). 55 checks, plus 12 in the two scripts it calls, among them:
- init/adopt, the header backup and noexec;
- open, close, status and require, plus the refusals when MOUNT holds stray files;
- the auto-close timer firing;
- a timed close against a busy mount: the alert runs, the vault stays open and the retry is armed, and a manual close then stops the retry loop;
- growing an open and a closed vault: contents intact, the new space writable, the filesystem clean, and refusals to shrink or to exceed the disk;
- every refusal of `delete` leaves the vault working, and after a real delete a kept copy of the image no longer opens;
- the web unlock driven by `curl`: a wrong passphrase rejected, the right one accepted, the link dead after use.

- a failed init removes a blank image only when `cryptsetup isLuks` positively says "not LUKS", and never once formatting succeeded. `tests/late-fail.sh` fails the header backup after the shred, with isLuks wrong or erroring, and expects the vault to survive and decrypt;
- `HEADER_BACKUP`'s directory is checked before anything is created.

Not tested: a crash between the copy and the read-back. The ordering is in the code and was reviewed; a mutant that shreds before the read-back is security's check.

## Limitations

- **It protects data at rest only.** While the vault is open, any process running as you, or as root, reads it like any directory. It covers a stolen or discarded disk, or a powered-off machine. It does not cover a compromised session while open.
- **Root is required.** `cryptsetup open` and `mount` go through `sudo`, so the user needs sudo for those.
- **The timer counts from `open`, not from the last use.** A long session gets closed mid-work; run `open` again (it re-arms) or raise `TIMEOUT`.
- **`delete` reaches only what it can see.** A copy of the image or of the header backup made elsewhere (a system backup, a disk that isn't mounted) still opens with the passphrase. On an SSD the erased key slots may also stay readable from the raw disk for a while.
- Growing was tested from 64M to 20G on a real vault. Larger sizes are untested.
- **Lost passphrase = lost vault.** There's no recovery key. Store the passphrase in a password manager before `init`.
- `close` fails when a process holds a file open in the vault, and then it says which process. The timer's close fails the same way; the vault then stays open until the next `close`.
- **`--adopt` does not erase history on an SSD.** `shred` overwrites a file in place, but an SSD's flash translation layer writes those overwrites to new pages. Without TRIM the old pages stay readable from the raw disk, and so do earlier versions of a file and deleted copies. So the vault protects secrets created or rotated **after** adoption. Anything that lived on the plain disk before should be rotated if a stolen disk is in your threat model. (Measured on archserver, 2026-12-17: root on unencrypted NVMe, `fstrim.timer` disabled.)
- The auto-close timer is monotonic: time the machine spends suspended does not count.
- Root runs the user-owned script for the timed close. That is no escalation while the user already has `NOPASSWD: ALL`; if sudo is ever narrowed, pin a root-owned copy for the timer.
