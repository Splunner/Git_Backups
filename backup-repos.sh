#!/usr/bin/env bash
# Git_Backups — mirror-clone backup tool for multiple Git repositories
# Usage: ./backup-repos.sh [config.json] [logfile]

set -uo pipefail
export GIT_TERMINAL_PROMPT=0  # don't hang on HTTPS auth prompts

CONFIG="${1:-repos.json}"
LOG="${2:-backup.log}"

# ---------- Settings (override via env or edit here) ----------
LOG_MAX_SIZE_BYTES="${LOG_MAX_SIZE_BYTES:-5242880}"   # 5 MB — rotate when exceeded
LOG_KEEP_ROTATED="${LOG_KEEP_ROTATED:-7}"             # keep N rotated logs
EMAIL_ENABLED="${EMAIL_ENABLED:-0}"                   # 1 to enable
EMAIL_TO="${EMAIL_TO:-}"                              # recipient
EMAIL_FROM="${EMAIL_FROM:-git-backup@$(hostname -f 2>/dev/null || hostname)}"
EMAIL_SUBJECT_PREFIX="${EMAIL_SUBJECT_PREFIX:-[Git_Backups]}"
EMAIL_ON_SUCCESS="${EMAIL_ON_SUCCESS:-0}"             # 1 to email even on full success

# ---------- Logging ----------
log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"
}

rotate_log() {
  [[ -f "$LOG" ]] || return 0
  local size
  size=$(stat -c%s "$LOG" 2>/dev/null || stat -f%z "$LOG" 2>/dev/null || echo 0)
  (( size < LOG_MAX_SIZE_BYTES )) && return 0

  # shift .N -> .(N+1), drop the oldest
  for ((n=LOG_KEEP_ROTATED-1; n>=1; n--)); do
    [[ -f "$LOG.$n" ]] && mv "$LOG.$n" "$LOG.$((n+1))"
  done
  [[ -f "$LOG.$LOG_KEEP_ROTATED" ]] && rm -f "$LOG.$LOG_KEEP_ROTATED"
  mv "$LOG" "$LOG.1"
  # keep only the most recent KEEP rotated files
  ls -1 "$LOG".* 2>/dev/null | sort -V | tail -n +$((LOG_KEEP_ROTATED+1)) | xargs -r rm -f
}

# ---------- Email ----------
send_email() {
  local subject="$1" body="$2"
  [[ "$EMAIL_ENABLED" == "1" && -n "$EMAIL_TO" ]] || return 0

  if command -v mail >/dev/null 2>&1; then
    printf '%s\n' "$body" | mail -s "$subject" -r "$EMAIL_FROM" "$EMAIL_TO"
  elif command -v sendmail >/dev/null 2>&1; then
    {
      printf 'From: %s\n' "$EMAIL_FROM"
      printf 'To: %s\n' "$EMAIL_TO"
      printf 'Subject: %s\n\n' "$subject"
      printf '%s\n' "$body"
    } | sendmail -t
  elif command -v msmtp >/dev/null 2>&1; then
    {
      printf 'From: %s\n' "$EMAIL_FROM"
      printf 'To: %s\n' "$EMAIL_TO"
      printf 'Subject: %s\n\n' "$subject"
      printf '%s\n' "$body"
    } | msmtp "$EMAIL_TO"
  else
    log "    ! No mail transport found (mail/sendmail/msmtp) — skipping email"
  fi
}

# ---------- Preflight ----------
[[ -f "$CONFIG" ]] || { echo "Config file not found: $CONFIG" >&2; exit 1; }
for cmd in jq git curl du awk; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "$cmd not installed" >&2; exit 1; }
done

rotate_log

# ---------- SSH askpass helper (for OpenSSH >= 8.4) ----------
ASKPASS=$(mktemp)
chmod 700 "$ASKPASS"
cat > "$ASKPASS" <<'EOF'
#!/bin/sh
printf '%s\n' "$SSH_PASS"
EOF

# ---------- ssh-agent fallback (for older OpenSSH) ----------
AGENT_STARTED=0
AGENT_KEYS_LOADED=()

start_agent_if_needed() {
  [[ "$AGENT_STARTED" == "1" ]] && return 0
  if ! command -v ssh-agent >/dev/null 2>&1; then
    return 1
  fi
  eval "$(ssh-agent -s)" >/dev/null 2>&1 || return 1
  AGENT_STARTED=1
  return 0
}

stop_agent() {
  if [[ "$AGENT_STARTED" == "1" ]]; then
    ssh-agent -k >/dev/null 2>&1 || true
  fi
}

# Detect whether SSH_ASKPASS_REQUIRE=force is supported (OpenSSH >= 8.4)
askpass_force_supported() {
  local v
  v=$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
  [[ -z "$v" ]] && return 1
  local major minor
  read -r major minor <<<"$v"
  (( major > 8 )) || { (( major == 8 )) && (( minor >= 4 )); }
}

# Load key into ssh-agent (fallback path) — uses expect or sshpass if available
load_key_into_agent() {
  local key="$1" pass="$2"
  # already loaded?
  local fp
  fp=$(ssh-keygen -lf "$key" 2>/dev/null | awk '{print $2}')
  if [[ -n "$fp" ]] && ssh-add -l 2>/dev/null | grep -q "$fp"; then
    return 0
  fi

  if [[ -z "$pass" ]]; then
    ssh-add "$key" >/dev/null 2>&1
    return $?
  fi

  if command -v expect >/dev/null 2>&1; then
    expect <<EOF >/dev/null 2>&1
log_user 0
spawn ssh-add "$key"
expect "passphrase"
send "$pass\r"
expect eof
EOF
    return $?
  elif command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$pass" sshpass -P passphrase -e ssh-add "$key" >/dev/null 2>&1
    return $?
  else
    log "    ! ssh-agent fallback needs 'expect' or 'sshpass' to load passphrase-protected keys"
    return 1
  fi
}

cleanup() {
  rm -f "$ASKPASS"
  stop_agent
}
trap cleanup EXIT

# ---------- Auth helpers ----------
resolve_passphrase() {
  local pass_file="$1"
  local pass_inline="$2"
  if [[ -n "$pass_file" && "$pass_file" != "null" && -f "$pass_file" ]]; then
    cat "$pass_file"
  elif [[ -n "$pass_inline" && "$pass_inline" != "null" ]]; then
    printf '%s' "$pass_inline"
  fi
}

run_git() {
  local protocol="$1" ssh_key="$2" ssh_pass="$3"
  shift 3

  if [[ "$protocol" == "git" ]]; then
    local ssh_cmd="ssh -o StrictHostKeyChecking=accept-new"
    if [[ -n "$ssh_key" && "$ssh_key" != "null" ]]; then
      ssh_cmd="ssh -i $ssh_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    fi

    if [[ -n "$ssh_pass" ]]; then
      if askpass_force_supported; then
        # Modern path — SSH_ASKPASS with 'force'
        SSH_PASS="$ssh_pass" \
        GIT_SSH_COMMAND="$ssh_cmd" \
        SSH_ASKPASS="$ASKPASS" \
        SSH_ASKPASS_REQUIRE=force \
        DISPLAY=dummy \
          git "$@"
      else
        # Fallback — load key into ssh-agent
        if start_agent_if_needed && load_key_into_agent "$ssh_key" "$ssh_pass"; then
          GIT_SSH_COMMAND="ssh -o StrictHostKeyChecking=accept-new" git "$@"
        else
          log "    ! Could not load key into ssh-agent"
          return 1
        fi
      fi
    else
      GIT_SSH_COMMAND="$ssh_cmd" git "$@"
    fi
  else
    git "$@"
  fi
}

# ---------- Main loop ----------
count=$(jq '.repos | length' "$CONFIG")
ok=0
fail=0
failed_repos=()
start_ts=$(date '+%Y-%m-%d %H:%M:%S')

log "===================================================="
log "Git_Backups run started — $count repo(s) to process"
log "===================================================="

for i in $(seq 0 $((count - 1))); do
  url=$(jq -r       ".repos[$i].url"                              "$CONFIG")
  dir=$(jq -r       ".repos[$i].local"                            "$CONFIG")
  protocol=$(jq -r  ".repos[$i].protocol // \"http\""             "$CONFIG")
  ssh_key=$(jq -r   ".repos[$i].ssh_key // \"\""                  "$CONFIG")
  pass_file=$(jq -r ".repos[$i].ssh_key_passphrase_file // \"\""  "$CONFIG")
  pass_inline=$(jq -r ".repos[$i].ssh_key_passphrase // \"\""     "$CONFIG")
  name=$(basename "$dir" .git)

  ssh_pass=$(resolve_passphrase "$pass_file" "$pass_inline")

  log "=== [$((i+1))/$count] Start: $name ($url) [protocol: $protocol]"

  # 1. Remote HEAD SHA — without fetching objects
  remote_head=$(run_git "$protocol" "$ssh_key" "$ssh_pass" \
                  ls-remote "$url" HEAD 2>/dev/null | awk '{print $1}')
  if [[ -z "$remote_head" ]]; then
    log "    ! Cannot connect to remote (check credentials / network)"
    ((fail++)); failed_repos+=("$name"); continue
  fi
  log "    Remote HEAD: ${remote_head:0:12}"

  # 2. Remote size from GitHub API (best effort, public repos)
  remote_size_info=""
  if [[ "$url" =~ github\.com[/:]([^/]+)/([^/.]+?)(\.git)?$ ]]; then
    owner="${BASH_REMATCH[1]}"
    repo="${BASH_REMATCH[2]}"
    size_kb=$(curl -fsSL "https://api.github.com/repos/$owner/$repo" 2>/dev/null \
              | jq -r '.size // empty')
    [[ -n "$size_kb" ]] && remote_size_info=", remote: $((size_kb / 1024)) MB"
  fi

  # 3. Clone or update
  if [[ -d "$dir" ]]; then
    if git -C "$dir" rev-parse --is-bare-repository >/dev/null 2>&1; then
      if ! run_git "$protocol" "$ssh_key" "$ssh_pass" \
             -C "$dir" remote update --prune >/dev/null 2>&1; then
        log "    ! Update failed"
        ((fail++)); failed_repos+=("$name"); continue
      fi
    else
      log "    ! $dir exists but is not a bare repo — skipping"
      ((fail++)); failed_repos+=("$name"); continue
    fi
  else
    mkdir -p "$(dirname "$dir")"
    if ! run_git "$protocol" "$ssh_key" "$ssh_pass" \
           clone --mirror "$url" "$dir" >/dev/null 2>&1; then
      log "    ! Clone failed"
      ((fail++)); failed_repos+=("$name"); continue
    fi
  fi

  # 4. Verify local HEAD matches remote
  local_head=$(git -C "$dir" rev-parse HEAD 2>/dev/null)
  local_size=$(du -sh "$dir" 2>/dev/null | cut -f1)
  commit_count=$(git -C "$dir" rev-list --all --count 2>/dev/null)

  if [[ "$local_head" == "$remote_head" ]]; then
    log "    Downloaded repo $name and check completed for $name 100% completed"
    log "    Local size: $local_size$remote_size_info | commits: $commit_count | HEAD: ${local_head:0:12}"
    ((ok++))
  else
    log "    ! HEAD mismatch — remote: ${remote_head:0:12}, local: ${local_head:0:12}"
    ((fail++)); failed_repos+=("$name")
  fi
done

end_ts=$(date '+%Y-%m-%d %H:%M:%S')
log "----------------------------------------------------"
log "Summary: OK=$ok, FAIL=$fail of $count"
log "Started: $start_ts | Finished: $end_ts"
log "===================================================="

# ---------- Email notification ----------
if [[ "$EMAIL_ENABLED" == "1" ]]; then
  if (( fail > 0 )); then
    body="Git_Backups run finished with FAILURES.

Started:  $start_ts
Finished: $end_ts
Total:    $count
OK:       $ok
FAIL:     $fail

Failed repos:
$(printf ' - %s\n' "${failed_repos[@]}")

Log file: $LOG (last 50 lines):
$(tail -n 50 "$LOG")
"
    send_email "$EMAIL_SUBJECT_PREFIX FAIL ($fail/$count) on $(hostname)" "$body"
  elif [[ "$EMAIL_ON_SUCCESS" == "1" ]]; then
    body="Git_Backups run finished successfully.

Started:  $start_ts
Finished: $end_ts
Total:    $count
OK:       $ok
"
    send_email "$EMAIL_SUBJECT_PREFIX OK ($ok/$count) on $(hostname)" "$body"
  fi
fi

[[ $fail -eq 0 ]]