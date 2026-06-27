# Git_Backups

A small Bash tool to back up multiple Git repositories as local **mirror clones**. Each repository is configured in a JSON file with its URL, local destination, transport protocol, and optional SSH key/passphrase. The script verifies that the local copy matches the remote `HEAD`, reports size and commit count, rotates its log file, and can email you on failures.

It is meant for unattended use (cron, systemd timer) where you want a verifiable, complete backup of one or more Git repos — including all branches, tags, and remote refs.

## Features

- Mirror clones (`git clone --mirror`) — full history, all refs, prunes deleted branches on update.
- Multiple repos from a single JSON config.
- Per-repo transport: HTTPS or SSH.
- SSH private key support, with optional passphrase from a file or inline.
- ssh-agent fallback for older OpenSSH versions that don't support `SSH_ASKPASS_REQUIRE=force`.
- Per-repo verification: compares local `HEAD` with remote `HEAD` after fetching.
- Reports local size, GitHub-reported remote size (when available), and total commit count.
- Log rotation by size, with configurable retention.
- Optional email notifications (always on failure, optionally on success).
- Failures in one repo do not stop the rest; exit code reflects overall success.

## Requirements

- Bash 4+
- `git`, `jq`, `curl`, `awk`, `du`, `stat`
- One of `mail`, `sendmail`, or `msmtp` if you want email notifications
- For passphrase-protected SSH keys on **OpenSSH < 8.4**: `expect` or `sshpass`

Check your OpenSSH version with `ssh -V`. On 8.4+ no extra tools are needed.

## Files

```
Git_Backups/
├── backup-repos.sh        # the script
├── repos.example.json     # example config — copy to repos.json and edit
├── repos.json             # your real config (gitignored, keep chmod 600)
└── backup.log             # log output (rotated automatically)
```

## Quick start

```bash
git clone <this-repo> Git_Backups
cd Git_Backups
cp repos.example.json repos.json
chmod 600 repos.json
chmod +x backup-repos.sh
# edit repos.json to point at your repositories
./backup-repos.sh repos.json backup.log
```

## Config file format

`repos.json` contains a single `repos` array. Each entry describes one repository.

```json
{
  "repos": [
    {
      "url": "https://github.com/user/public-repo.git",
      "local": "/home/user/backups/public-repo.git",
      "protocol": "http"
    },
    {
      "url": "git@github.com:user/private-repo.git",
      "local": "/home/user/backups/private-repo.git",
      "protocol": "git",
      "ssh_key": "/home/user/.ssh/id_ed25519"
    },
    {
      "url": "git@github.com:user/repo-with-passphrase.git",
      "local": "/home/user/backups/repo-with-passphrase.git",
      "protocol": "git",
      "ssh_key": "/home/user/.ssh/id_ed25519_backup",
      "ssh_key_passphrase_file": "/home/user/.ssh/backup_passphrase.txt"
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
| `ssh_key_passphrase`        | no       | Inline passphrase. Fallback when no file is provided. Less secure — keep `repos.json` 600.   |

If both `ssh_key_passphrase_file` and `ssh_key_passphrase` are given, the file wins.

## Usage

```bash
./backup-repos.sh [config.json] [logfile]
```

Both arguments are optional. Defaults: `repos.json` and `backup.log` in the current directory.

The script exits with code `0` only when every repository finished successfully. Useful for cron checks and pipelines.

## How the verification works

For each repo, the script:

1. Calls `git ls-remote <url> HEAD` to obtain the remote `HEAD` SHA without downloading anything.
2. Optionally queries the GitHub API for the repo's reported size (best effort, public data, unauthenticated — limited to 60 requests/hour without a token).
3. Runs `git clone --mirror` on first run, or `git remote update --prune` on subsequent runs.
4. Reads the local `HEAD` and compares it to the SHA from step 1.

If they match, the line is logged:

```
Downloaded repo <name> and check completed for <name> 100% completed
```

If they differ (rare — typically a forced push between steps 1 and 3), the run is marked as failed for that repo.

## Log rotation

The log file is rotated by **size**, not by time. Before each run the script checks the current log size; if it exceeds `LOG_MAX_SIZE_BYTES` (default 5 MB), it shifts existing rotated logs and starts a new file:

```
backup.log       # current
backup.log.1     # most recent rotation
backup.log.2
...
backup.log.7     # oldest kept (default LOG_KEEP_ROTATED=7)
```

Tune via environment variables:

```bash
LOG_MAX_SIZE_BYTES=10485760 LOG_KEEP_ROTATED=14 ./backup-repos.sh
```

Or edit the defaults at the top of the script.

## Email notifications

Disabled by default. Enable by setting environment variables when you run the script (or wrap it in a small launcher):

```bash
EMAIL_ENABLED=1 \
EMAIL_TO=admin@example.com \
EMAIL_FROM=git-backup@example.com \
./backup-repos.sh
```

| Variable                | Default                              | Description                                       |
|-------------------------|--------------------------------------|---------------------------------------------------|
| `EMAIL_ENABLED`         | `0`                                  | Set to `1` to enable email.                       |
| `EMAIL_TO`              | empty                                | Recipient address. Required when enabled.         |
| `EMAIL_FROM`            | `git-backup@<hostname>`              | Sender address.                                   |
| `EMAIL_SUBJECT_PREFIX`  | `[Git_Backups]`                      | Prepended to every subject.                       |
| `EMAIL_ON_SUCCESS`      | `0`                                  | Set to `1` to also email when all repos succeed.  |

Sends failure emails always when enabled; success emails only with `EMAIL_ON_SUCCESS=1`.

Mail transport is auto-detected in this order: `mail` → `sendmail` → `msmtp`. If none is installed the script logs a warning and continues. On a fresh server, `apt install mailutils msmtp-mta` (Debian/Ubuntu) is usually enough.

Example failure email body:

```
Git_Backups run finished with FAILURES.

Started:  2026-06-27 03:00:01
Finished: 2026-06-27 03:01:42
Total:    5
OK:       4
FAIL:     1

Failed repos:
 - private-repo-x

Log file: /var/log/backup.log (last 50 lines):
[2026-06-27 03:00:55] === [3/5] Start: private-repo-x ...
[2026-06-27 03:00:55]     ! Cannot connect to remote (check credentials / network)
...
```

## SSH authentication details

### Without a passphrase

The script invokes git with:

```
GIT_SSH_COMMAND="ssh -i <key> -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
```

`IdentitiesOnly=yes` prevents your default keys from being offered first. `accept-new` trusts a host the first time it's seen but refuses any later change — safer than `no`, more practical than `yes` for automation.

### With a passphrase (OpenSSH ≥ 8.4)

Uses the modern `SSH_ASKPASS_REQUIRE=force` mechanism: the passphrase is read from an ephemeral helper script that reads it from an environment variable (`SSH_PASS`). The passphrase is never written to a plaintext file on disk.

### With a passphrase (OpenSSH < 8.4) — ssh-agent fallback

If the script detects an older OpenSSH, it starts a temporary `ssh-agent`, loads the key into it (using `expect` or `sshpass` to feed the passphrase), runs git through the agent, then kills the agent at exit. You need **one** of:

```bash
sudo apt install expect
# or
sudo apt install sshpass
```

If neither is installed and the key has a passphrase, the script logs a clear error and marks the repo as failed.

## Restoring from a backup

A mirror clone is a bare repo. To get a working copy:

```bash
git clone /home/user/backups/repo1.git ~/work/repo1
```

To push the backup to a new remote (e.g. migrating to a new server):

```bash
git -C /home/user/backups/repo1.git push --mirror git@new-host:user/repo1.git
```

## Scheduling with cron

Daily at 03:00, with email on failure:

```cron
0 3 * * * EMAIL_ENABLED=1 EMAIL_TO=admin@example.com /opt/git-backups/backup-repos.sh /opt/git-backups/repos.json /var/log/git-backups.log
```

For systemd timers, place the env vars in the unit's `Environment=` directives or a `EnvironmentFile=`.

## Security notes

- `chmod 600 repos.json` — paths, keys, and (if used) inline passphrases are sensitive.
- Prefer `ssh_key_passphrase_file` (with `chmod 600`) over inline passphrases in JSON.
- Best practice for backup automation: use **dedicated keys without passphrase**, restricted on the server side (e.g. GitHub deploy keys with read-only access). This avoids the passphrase problem entirely and limits the blast radius if the backup host is compromised.
- The script disables interactive prompts (`GIT_TERMINAL_PROMPT=0`) so it fails fast on credential issues instead of hanging in cron.
- The temporary askpass helper script is created with `chmod 700` and removed on exit via `trap`. Likewise, any ssh-agent the script starts is killed on exit.

## Limitations

- GitHub API size lookup is unauthenticated by default (60 req/hour limit). For larger fleets, add a token to the curl call inside the script.
- "HEAD mismatch" between the `ls-remote` step and the post-fetch verification is possible if someone force-pushes mid-run. The script will flag the repo as failed; a re-run typically clears it.
- Only GitHub URLs are recognized for the remote-size lookup. Other hosts will simply skip that line.

## License

MIT — do what you want, no warranty.