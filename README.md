# vaultdir

A directory of secrets kept in an encrypted LUKS2 file. It's mounted only while someone who knows the passphrase has opened it, and it closes itself after a set time.

## How it works

- One LUKS2 image file per vault (argon2id; ext4 inside), mounted **at the directory itself** (`MOUNT`). When the vault is closed, the directory is empty. Every consumer then fails on a missing file instead of silently reading a plaintext copy. Nothing may live in `MOUNT` outside the vault; `open` refuses if something does.
- `open` arms a systemd timer (`vaultdir-close-NAME`) that closes the vault after `TIMEOUT`. Re-running `open` on an open vault re-arms it.
- The passphrase is read by `cryptsetup` from the terminal, or, with `--web`, from a single-use page on the tailnet. The page is use-computer's `secretpage`: tailnet IP only, a 192-bit token in the path, dead after one success, 5 failures or 10 minutes. The passphrase goes from the HTTP body into cryptsetup's stdin. It never goes into argv, a file or the log, so the agent that started the unlock sees only the URL and the result.

## Install

```bash
ownbox install vaultdir
```

Needs `cryptsetup`, `sudo` and systemd. `--web` also needs use-computer installed through ownbox (its venv provides `secretpage`); set `VAULTDIR_PY` to a different Python that can import `use_computer` if yours lives elsewhere.

## Usage

```bash
vaultdir init NAME --adopt [--web]   # create; --adopt moves MOUNT's files in, verifies the copy, shreds the originals
vaultdir open NAME [--web]           # unlock + mount + arm the auto-close timer
vaultdir close NAME                  # unmount + lock now (refuses, listing processes, if the mount is busy)
vaultdir status NAME                 # exit 0 open, 3 closed
```

Config, optional: `~/.config/vaultdir/NAME.conf`. It holds `KEY=value` lines, read and never sourced:

| Key | Default |
|---|---|
| `IMAGE` | `~/.NAME-vault.img` |
| `MOUNT` | `~/.NAME` |
| `TIMEOUT` | `2h` (`30s`, `45min`, `8h`) |
| `SIZE` | `64M` (at `init` only) |

Exit codes: 0 ok, 1 failed, 2 usage or refused, 3 closed (`status`).

## Tests

`bash tests/run.sh` creates throwaway vaults under a temp dir (needs sudo). It checks init/adopt, open/close/status, a refusal when MOUNT holds stray files, the auto-close timer firing, and the web unlock driven by `curl`: a wrong passphrase rejected, the right one accepted, the link dead after use.

## Limitations

- **It protects data at rest only.** While the vault is open, any process running as you, or as root, reads it like any directory. It covers a stolen or discarded disk, or a powered-off machine. It does not cover a compromised session while open.
- **Root is required.** `cryptsetup open` and `mount` go through `sudo`, so the user needs sudo for those.
- **The timer counts from `open`, not from the last use.** A long session gets closed mid-work; run `open` again (it re-arms) or raise `TIMEOUT`.
- **Lost passphrase = lost vault.** There's no recovery key. Store the passphrase in a password manager before `init`.
- `close` fails when a process holds a file open in the vault, and then it says which process. The timer's close fails the same way; the vault then stays open until the next `close`.
- `--adopt` shreds the originals on ext4. `shred` doesn't reach copies left in journal blocks, so data that was ever on the plain disk may survive there until it's overwritten.
