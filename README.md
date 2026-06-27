# Git_Backups

A small set of Bash scripts to back up multiple Git repositories as local **mirror clones**, optionally bundle them into **password-protected snapshot archives**, and orchestrate everything with a single **wrapper** suitable for cron or systemd timers.

Designed for unattended use where you want a verifiable, complete backup — full history, all branches, all tags — plus periodic encrypted snapshots that survive even if someone deletes the live mirror.

## Components

| Script             | What it does                                                                                          |
|--------------------|-------------------------------------------------------------------------------------------------------|
| `backup-repos.sh`  | Mirror-clones / updates each repo listed in `repos.json`. Verifies local `HEAD` against remote.       |
| `snapshot.sh`      | Creates a password-protected `tar.gz.gpg` snapshot of a directory. AES256, retention, logged.         |
| `run-backup.sh`    | Wrapper that runs the backup, then the snapshot only if the backup succeeded. Single email summary.   |
| `run-if-due.sh`    | Gatekeeper for "every N days" scheduling with a daily cron — see [Scheduling](#scheduling).           |

You can use them independently or together via the wrapper.

## Features

- Mirror clones (`git clone --mirror`) — full history, all refs, prunes deleted branches on update.
- Multiple repos from a single JSON config.
- Per-repo transport: HTTPS or SSH.
- SSH private key support, with optional passphrase from a file or inline.
- ssh-agent fallback for older OpenSSH versions that don't support `SSH_ASKPASS_REQUIRE=force`.
- Per-repo verification: compares local `HEAD` with remote `HEAD` after fetching.
- Reports local size, GitHub-reported remote size (when available), and total commit count.
- Stderr from failed git operations is captured into the log.
- Log rotation by size, with configurable retention.
- Optional email notifications (always on failure, optionally on success).
- Failures in one repo do not stop the rest; exit code reflects overall success.
- Password-protected snapshots via `tar | gpg --symmetric --cipher-algo AES256`.
- Snapshot retention (keep N newest).
- Wrapper runs both steps in sequence and emits a single combined status email.

## Requirements

- Bash 4+
- `git`, `jq`, `curl`, `awk`, `du`, `stat`, `tar`, `gpg`
- One of `mail`, `sendmail`, or `msmtp` if you want email notifications
- For passphrase-protected SSH keys on **OpenSSH < 8.4**: `expect` or `sshpass`

Check your OpenSSH version with `ssh -V`. On 8.4+ no extra tools are needed.

## System setup (dedicated user and backup location)

For production use, run the backups under a dedicated, unprivileged user with its own group, and store the mirror clones on a separate filesystem (or directory) owned by that user. This isolates the backups from your personal account and makes permissions easy to reason about.

The example creates user `bckpgit` in group `backgrpgit`, with a backup root at `/backup_git_repos`:

```bash
# 1. Create the group
sudo groupadd backgrpgit

# 2. Create the user (with home directory and bash shell)
sudo useradd -m -d /home/bckpgit -g backgrpgit -s /bin/bash bckpgit

# 3. Set a password for the user (required for interactive login)
sudo passwd bckpgit

# 4. Create the mount point directory
sudo mkdir -p /backup_git_repos

# 5. Set ownership and permissions
sudo chown root:backgrpgit /backup_git_repos
sudo chmod 2770 /backup_git_repos
```

`2770` = setgid + rwx for owner/group, nothing for others. The setgid bit (`2`) makes every new file/subdirectory inherit group `backgrpgit` automatically, so all members of the group keep access regardless of who created the file.

If `/backup_git_repos` is a separate disk or NFS mount, add it to `/etc/fstab` so it is mounted at boot before cron runs.

### NFS gotcha

With `sec=sys` (the default for NFS), the server compares **numeric UID/GID**, not names. Even `sudo chown` on the client will fail with `Operation not permitted` because of root_squash. Two options:

- **Run ownership changes on the NFS server**, using the numeric GID of `backgrpgit` from the client (`getent group backgrpgit`):
  ```bash
  ssh nfs-server
  sudo chown root:<gid> /export/path
  sudo chmod 2770 /export/path
  ```
- **Ask the NFS admin** to set `anonuid`/`anongid` in the export so writes from the client map to your backup user, or to disable root_squash on this specific export.

### Continue as the backup user

```bash
sudo -iu bckpgit
# clone the project, edit configs, set up SSH keys
```

Generate SSH keys for the backup user (under `/home/bckpgit/.ssh/`) and register them as **read-only deploy keys** on the Git server. The backup user never needs write access.

## Files

```
Git_Backups/
├── backup-repos.sh        # backup script
├── snapshot.sh            # encrypted snapshot script
├── run-backup.sh          # wrapper (backup + snapshot)
├── run-if-due.sh          # gatekeeper for "every N days" cron
├── repos.example.json     # example config — copy to repos.json and edit
├── repos.json             # your real config (chmod 600)
└── README.md
```

## Quick start

```bash
git clone <this-repo> Git_Backups
cd Git_Backups
cp repos.example.json repos.json
chmod 600 repos.json
chmod +x backup-repos.sh snapshot.sh run-backup.sh run-if-due.sh
# edit repos.json to point at your repositories
./run-backup.sh
```

---

## `repos.json` config format

`repos.json` contains a single `repos` array. Each entry describes one repository.

```json
{
  "repos": [
    {
      "url": "https://github.com/user/public-repo.git",
      "local": "/backup_git_repos/public-repo.git",
      "protocol": "http"
    },
    {
      "url": "git@github.com:user/private-repo.git",
      "local": "/backup_git_repos/private-repo.git",
      "protocol": "git",
      "ssh_key": "/home/bckpgit/.ssh/id_ed25519"
    },
    {
      "url": "git@gitlab.com:group/repo-with-passphrase.git",
      "local": "/backup_git_repos/repo-with-passphrase.git",
      "protocol": "git",
      "ssh_key": "/home/bckpgit/.ssh/git_ssh_priv",
      "ssh_key_passphrase_file": "/home/bckpgit/.ssh/git_pass_key"
    }
  ]
}
```

### Fields

| Field                       | Required | Description                                                                                  |
|-----------------------------|----------|----------------------------------------------------------------------------------------------|
| `url`                       | yes      | Remote URL. HTTPS or SSH form depending on `protocol`.                                       |
| `local`                     | yes      | Local destination directory. Convention: end with `.git` since it is a bare mirror.          |
| `protocol`                  | no       | `"http"` (default) or `"git"`. `"git"` means SSH transport.                                  |
| `ssh_key`                   | no       | Path to a private key, used only when `protocol` is `"git"`.                                 |
| `ssh_key_passphrase_file`   | no       | Path to a file containing the key passphrase. **Preferred** over inline.                     |
| `ssh_key_passphrase`        | no       | Inline passphrase. Less secure — keep `repos.json` 600.                                      |

If both `ssh_key_passphrase_file` and `ssh_key_passphrase` are given, the file wins. The same key + passphrase can be reused across multiple repos by repeating those fields per entry.

---

## `backup-repos.sh` — the backup script

```bash
./backup-repos.sh [config.json] [logfile]
```

Both arguments are optional. Defaults: `repos.json` and `backup.log` in the current directory. Exits `0` only when every repository finished successfully.

### How the verification works

For each repo, the script:

1. Calls `git ls-remote <url> HEAD` to obtain the remote `HEAD` SHA without downloading anything.
2. Optionally queries the GitHub API for the repo's reported size (best effort; unauthenticated, 60 req/hour limit).
3. Runs `git clone --mirror` on first run, or `git remote update --prune` on subsequent runs.
4. Reads the local `HEAD` and compares it to the SHA from step 1.

If they match, the log shows:

```
Downloaded repo <name> and check completed for <name> 100% completed
```

If they differ (rare — typically a force-push between steps 1 and 3), the run is marked as failed for that repo.

On failure, the captured stderr from the failed `git clone`/`git remote update` is logged, so you can diagnose without re-running interactively.

### Log rotation

The log is rotated by size. Before each run, if the file exceeds `LOG_MAX_SIZE_BYTES` (default 5 MB), existing rotated logs are shifted:

```
backup.log       # current
backup.log.1     # most recent rotation
...
backup.log.7     # oldest kept (default LOG_KEEP_ROTATED=7)
```

Tune via env vars:

```bash
LOG_MAX_SIZE_BYTES=10485760 LOG_KEEP_ROTATED=14 ./backup-repos.sh
```

### Email notifications (built into backup-repos.sh)

Disabled by default. Enable via env vars:

```bash
EMAIL_ENABLED=1 \
EMAIL_TO=admin@example.com \
./backup-repos.sh
```

| Variable                | Default                  | Description                                       |
|-------------------------|--------------------------|---------------------------------------------------|
| `EMAIL_ENABLED`         | `0`                      | Set to `1` to enable email.                       |
| `EMAIL_TO`              | empty                    | Recipient address. Required when enabled.         |
| `EMAIL_FROM`            | `git-backup@<hostname>`  | Sender address.                                   |
| `EMAIL_SUBJECT_PREFIX`  | `[Git_Backups]`          | Prepended to every subject.                       |
| `EMAIL_ON_SUCCESS`      | `0`                      | Set to `1` to also email when all repos succeed.  |

Mail transport is auto-detected: `mail` → `sendmail` → `msmtp`.

**When using the wrapper, leave email config to the wrapper** — it sends one combined email.

### SSH authentication details

**Without a passphrase** — git is invoked with:
```
GIT_SSH_COMMAND="ssh -i <key> -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
```
`IdentitiesOnly=yes` prevents default keys from being offered first. `accept-new` trusts a host on first connection but refuses later key changes.

**With a passphrase (OpenSSH ≥ 8.4)** — uses `SSH_ASKPASS_REQUIRE=force` with an ephemeral askpass helper that reads the passphrase from an env var. Never written to disk in plaintext.

**With a passphrase (OpenSSH < 8.4) — ssh-agent fallback.** A temporary `ssh-agent` is started, the key is loaded (using `expect` or `sshpass` to feed the passphrase), and killed at exit. Install one of:
```bash
sudo apt install expect
# or
sudo apt install sshpass
```

---

## `snapshot.sh` — encrypted snapshot archives

Creates a `tar.gz.gpg` archive of a directory, encrypted symmetrically with AES256. Useful as a "point-in-time" backup on top of the mirror, since the mirror itself reflects whatever is on remote *right now* (force-pushes, deletions and all).

### Usage

```bash
./snapshot.sh <source_dir> <output_dir> <password_source>
```

| Arg              | Meaning                                                                              |
|------------------|--------------------------------------------------------------------------------------|
| `source_dir`     | Directory to snapshot (e.g. `/backup_git_repos`).                                    |
| `output_dir`     | Where to write the snapshot (created if missing).                                    |
| `password_source`| Either a path to a file containing the password, OR `-` to read it from stdin.       |

```bash
# Password from a file
./snapshot.sh /backup_git_repos /backup_git_repos/snapshots /home/bckpgit/.snapshot_pass

# Password piped from stdin (cat)
cat /home/bckpgit/.snapshot_pass | ./snapshot.sh /backup_git_repos /backup_git_repos/snapshots -
```

Output filename pattern: `<source_name>_YYYY-MM-DD_HHMMSS.tar.gz.gpg`.

The script automatically excludes a subdirectory called `snapshots` (configurable via `EXCLUDE_DIR`) from the archive, so snapshots stored under the source dir don't end up recursively nested.

### Creating the password file

```bash
printf '%s' 'YourStrongPassphrase' > /home/bckpgit/.snapshot_pass
chmod 600 /home/bckpgit/.snapshot_pass
```

Use `printf` (not `echo`) to avoid a trailing newline.

### Retention

By default keeps the 7 most recent snapshots:

```bash
KEEP_SNAPSHOTS=30 ./snapshot.sh /backup_git_repos /backup_git_repos/snapshots /home/bckpgit/.snapshot_pass
```

Set `KEEP_SNAPSHOTS=0` to disable cleanup entirely.

### Restoring a snapshot

```bash
# List contents without extracting
gpg --batch --pinentry-mode loopback --passphrase-file /home/bckpgit/.snapshot_pass \
    -d snapshot_file.tar.gz.gpg | tar -tzf -

# Extract to current directory
gpg --batch --pinentry-mode loopback --passphrase-file /home/bckpgit/.snapshot_pass \
    -d snapshot_file.tar.gz.gpg | tar -xzf -
```

---

## `run-backup.sh` — wrapper script

Runs `backup-repos.sh` first, then `snapshot.sh` only if the backup succeeded. Sends one combined email instead of two. Designed to be the single entry point for cron.

### Configuration

All paths are configured at the top of the script and can be overridden via env vars:

| Variable           | Default                                       | Description                                       |
|--------------------|-----------------------------------------------|---------------------------------------------------|
| `PROJECT_DIR`      | `/home/bckpgit/git_repos`                     | Where the scripts and `repos.json` live.          |
| `LOG_DIR`          | `/home/bckpgit/git_repos_logs`                | Where logs go (created if missing).               |
| `BACKUP_SCRIPT`    | `$PROJECT_DIR/backup-repos.sh`                | Path to backup script.                            |
| `SNAPSHOT_SCRIPT`  | `$PROJECT_DIR/snapshot.sh`                    | Path to snapshot script.                          |
| `REPOS_JSON`       | `$PROJECT_DIR/repos.json`                     | Path to config.                                   |
| `SNAPSHOT_SRC`     | `/backup_git_repos`                           | Directory to snapshot.                            |
| `SNAPSHOT_OUT`     | `/backup_git_repos/snapshots`                 | Where snapshots are written.                      |
| `SNAPSHOT_PASS`    | `/home/bckpgit/.snapshot_pass`                | File with the snapshot password.                  |
| `BACKUP_LOG`       | `$LOG_DIR/logs_git.log`                       | Log file for backup-repos.sh.                     |
| `WRAPPER_LOG`      | `$LOG_DIR/wrapper.log`                        | Log file for the wrapper itself.                  |
| `SNAPSHOT_ALWAYS`  | `0`                                           | `1` = snapshot even if backup failed.             |
| `KEEP_SNAPSHOTS`   | `7`                                           | Passed through to snapshot.sh.                    |
| `EMAIL_ENABLED`    | `0`                                           | `1` = enable combined email.                      |
| `EMAIL_TO`         | empty                                         | Recipient.                                        |
| `EMAIL_ON_SUCCESS` | `0`                                           | `1` = also email on full success.                 |

### Usage

```bash
./run-backup.sh
# with email on failure
EMAIL_ENABLED=1 EMAIL_TO=you@example.com ./run-backup.sh
# longer retention, always snapshot even on partial backup failure
KEEP_SNAPSHOTS=30 SNAPSHOT_ALWAYS=1 ./run-backup.sh
```

The wrapper exits `0` only if both the backup and the snapshot succeeded (or snapshot was correctly skipped).

---

## Scheduling

### Cron — every N days (daily cron + gatekeeper)

Cron has no native "every N days" syntax, and `*/10` in the day-of-month field gives uneven gaps (1, 11, 21, 31 each month). The clean way is a **daily** cron that calls a small gatekeeper, which decides whether enough time has passed since the last successful run.

Create `run-if-due.sh` alongside the other scripts:

```bash
#!/usr/bin/env bash
# Run run-backup.sh only if at least INTERVAL_DAYS have passed since the last success.

STAMP="${STAMP:-/home/bckpgit/git_repos/.last_run}"
INTERVAL_DAYS="${INTERVAL_DAYS:-10}"
WRAPPER="${WRAPPER:-/home/bckpgit/git_repos/run-backup.sh}"

now=$(date +%s)
if [[ -f "$STAMP" ]]; then
  last=$(cat "$STAMP")
  elapsed_days=$(( (now - last) / 86400 ))
  if (( elapsed_days < INTERVAL_DAYS )); then
    exit 0   # not yet due — exit quietly
  fi
fi

"$WRAPPER"
rc=$?
# Only update the stamp on success, so failed runs are retried tomorrow.
[[ $rc -eq 0 ]] && echo "$now" > "$STAMP"
exit $rc
```

```bash
chmod +x /home/bckpgit/git_repos/run-if-due.sh
```

Crontab entry — runs every day at 03:00, but the gatekeeper allows actual execution only every 10 days:

```cron
0 3 * * * /home/bckpgit/git_repos/run-if-due.sh
```

With email on failure:

```cron
0 3 * * * EMAIL_ENABLED=1 EMAIL_TO=admin@example.com /home/bckpgit/git_repos/run-if-due.sh
```

**Why this is better than `*/10` in cron:**

- True 10-day spacing — not 1, 11, 21, 31 (which gives uneven gaps at month boundaries).
- Automatic retry — if a run fails (network down, server off), the stamp isn't updated, so the next day's cron tick will try again instead of waiting 10 more days.
- First run executes immediately when the stamp file does not exist.
- Tunable per host by editing `INTERVAL_DAYS` (or override at the env level in cron).

**To force an immediate run** (e.g. after editing config), just delete the stamp:

```bash
rm /home/bckpgit/git_repos/.last_run
```

The next cron tick will then execute the wrapper.

### Cron — daily (no gatekeeper)

If you want a simple daily run instead:

```cron
0 3 * * * EMAIL_ENABLED=1 EMAIL_TO=admin@example.com /home/bckpgit/git_repos/run-backup.sh
```

---

## Restoring from a backup

A mirror clone is a bare repo. To get a working copy:

```bash
git clone /backup_git_repos/repo1.git ~/work/repo1
```

To push the backup to a new remote (migrating to a new server):

```bash
git -C /backup_git_repos/repo1.git push --mirror git@new-host:user/repo1.git
```

For encrypted snapshots, see [Restoring a snapshot](#restoring-a-snapshot) above.

---

## Security notes

- `chmod 600 repos.json` — paths, keys, and (if used) inline passphrases are sensitive.
- `chmod 600` on all SSH key files and password files.
- Prefer `ssh_key_passphrase_file` over inline passphrases in JSON.
- For automation, the cleanest option is **dedicated keys without passphrase**, registered as read-only deploy keys on the Git server. This avoids the passphrase problem and limits blast radius.
- `GIT_TERMINAL_PROMPT=0` disables interactive credential prompts so cron jobs fail fast instead of hanging.
- The temporary askpass helper script is created `chmod 700` and removed on exit via `trap`. Any ssh-agent started by the script is killed on exit too.
- Snapshot password files should live outside the snapshot output directory — otherwise the snapshot contains the very password used to encrypt it.
- Consider keeping snapshots on a **separate volume or host** from the live mirror, so a single-volume failure or accidental deletion doesn't wipe both.

## Limitations

- GitHub API size lookup is unauthenticated by default (60 req/hour limit). For larger fleets, add a token to the curl call inside the script.
- "HEAD mismatch" between the `ls-remote` step and the post-fetch verification is possible if someone force-pushes mid-run. The script will flag the repo as failed; a re-run typically clears it.
- Only GitHub URLs are recognized for the remote-size lookup. Other hosts will simply skip that line.
- The snapshot archive is a single file — no incremental snapshot mode. For very large repos consider filesystem-level snapshots (ZFS / btrfs) on the storage backend instead.

## License

MIT — do what you want, no warranty.