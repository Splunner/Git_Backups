#!/usr/bin/env bash
# run-backup.sh — wrapper that runs backup-repos.sh and then snapshot.sh.
# Snapshot only runs if backup finished successfully (unless SNAPSHOT_ALWAYS=1).
#
# Usage: ./run-backup.sh
#
# All paths configured at the top — edit once, then point cron at this script.

set -uo pipefail

# ============================================================
# Config — edit these to match your environment
# ============================================================
PROJECT_DIR="${PROJECT_DIR:-/home/bckpgit/git_repos}"
LOG_DIR="${LOG_DIR:-/home/bckpgit/git_repos_logs}"

BACKUP_SCRIPT="${BACKUP_SCRIPT:-$PROJECT_DIR/backup-repos.sh}"
SNAPSHOT_SCRIPT="${SNAPSHOT_SCRIPT:-$PROJECT_DIR/snapshot.sh}"
REPOS_JSON="${REPOS_JSON:-$PROJECT_DIR/repos.json}"

# What to snapshot, where to put it, password source
SNAPSHOT_SRC="${SNAPSHOT_SRC:-/backup_git_repos}"
SNAPSHOT_OUT="${SNAPSHOT_OUT:-/backup_git_repos/snapshots}"
SNAPSHOT_PASS="${SNAPSHOT_PASS:-/home/bckpgit/.snapshot_pass}"

# Logs
BACKUP_LOG="${BACKUP_LOG:-$LOG_DIR/logs_git.log}"
WRAPPER_LOG="${WRAPPER_LOG:-$LOG_DIR/wrapper.log}"

# Behaviour
SNAPSHOT_ALWAYS="${SNAPSHOT_ALWAYS:-0}"     # 1 = snapshot even if backup partially failed
KEEP_SNAPSHOTS="${KEEP_SNAPSHOTS:-7}"        # passed through to snapshot.sh

# Email (set EMAIL_ENABLED=1 to enable; passed through to backup-repos.sh too)
EMAIL_ENABLED="${EMAIL_ENABLED:-0}"
EMAIL_TO="${EMAIL_TO:-}"
EMAIL_FROM="${EMAIL_FROM:-git-backup@$(hostname -f 2>/dev/null || hostname)}"
EMAIL_SUBJECT_PREFIX="${EMAIL_SUBJECT_PREFIX:-[Git_Backups]}"
EMAIL_ON_SUCCESS="${EMAIL_ON_SUCCESS:-0}"

# ============================================================
# Helpers
# ============================================================
mkdir -p "$LOG_DIR"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [wrapper] $*" | tee -a "$WRAPPER_LOG"
}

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
    log "No mail transport available (mail/sendmail/msmtp) — skipping email"
  fi
}

# ============================================================
# Preflight
# ============================================================
[[ -x "$BACKUP_SCRIPT"   ]] || { log "Backup script not executable: $BACKUP_SCRIPT";   exit 1; }
[[ -x "$SNAPSHOT_SCRIPT" ]] || { log "Snapshot script not executable: $SNAPSHOT_SCRIPT"; exit 1; }
[[ -f "$REPOS_JSON"      ]] || { log "Repos config not found: $REPOS_JSON";           exit 1; }
[[ -f "$SNAPSHOT_PASS"   ]] || { log "Snapshot password file not found: $SNAPSHOT_PASS"; exit 1; }

run_start=$(date '+%Y-%m-%d %H:%M:%S')
log "===================================================="
log "Run started: $run_start"
log "  backup script:   $BACKUP_SCRIPT"
log "  snapshot script: $SNAPSHOT_SCRIPT"
log "  repos:           $REPOS_JSON"
log "  snapshot src:    $SNAPSHOT_SRC"
log "  snapshot out:    $SNAPSHOT_OUT"
log "===================================================="

# ============================================================
# Step 1 — backup
# ============================================================
log "Step 1/2: running backup..."

# Disable backup-script's own email — wrapper sends one summary email instead
EMAIL_ENABLED=0 \
"$BACKUP_SCRIPT" "$REPOS_JSON" "$BACKUP_LOG"
backup_rc=$?

if [[ $backup_rc -eq 0 ]]; then
  log "Step 1/2: backup OK (all repos succeeded)"
else
  log "Step 1/2: backup FAILED (one or more repos — exit code $backup_rc)"
fi

# ============================================================
# Step 2 — snapshot (conditional)
# ============================================================
snapshot_rc="skipped"
if [[ $backup_rc -eq 0 || "$SNAPSHOT_ALWAYS" == "1" ]]; then
  log "Step 2/2: running snapshot..."
  KEEP_SNAPSHOTS="$KEEP_SNAPSHOTS" \
  "$SNAPSHOT_SCRIPT" "$SNAPSHOT_SRC" "$SNAPSHOT_OUT" "$SNAPSHOT_PASS"
  snapshot_rc=$?
  if [[ $snapshot_rc -eq 0 ]]; then
    log "Step 2/2: snapshot OK"
  else
    log "Step 2/2: snapshot FAILED (exit code $snapshot_rc)"
  fi
else
  log "Step 2/2: snapshot SKIPPED (backup failed and SNAPSHOT_ALWAYS=0)"
fi

run_end=$(date '+%Y-%m-%d %H:%M:%S')

# Pre-compute human-readable status strings (used in log + email)
if [[ $backup_rc -eq 0 ]]; then
  backup_status="OK"
else
  backup_status="FAIL (exit $backup_rc)"
fi

if [[ "$snapshot_rc" == "skipped" ]]; then
  snapshot_status="SKIPPED"
elif [[ $snapshot_rc -eq 0 ]]; then
  snapshot_status="OK"
else
  snapshot_status="FAIL (exit $snapshot_rc)"
fi

log "----------------------------------------------------"
log "Run finished: $run_end"
log "  backup:   $backup_status"
log "  snapshot: $snapshot_status"
log "===================================================="

# ============================================================
# Overall status + email
# ============================================================
overall_ok=1
[[ $backup_rc -ne 0 ]] && overall_ok=0
[[ "$snapshot_rc" != "skipped" && "$snapshot_rc" -ne 0 ]] && overall_ok=0

if [[ "$EMAIL_ENABLED" == "1" ]]; then
  wrapper_tail=$(tail -n 30 "$WRAPPER_LOG" 2>/dev/null || echo '(no wrapper log)')
  backup_tail=$(tail -n 50 "$BACKUP_LOG" 2>/dev/null || echo '(no backup log)')

  if (( overall_ok == 0 )); then
    body="Git_Backups wrapper run finished with FAILURES.

Started:  $run_start
Finished: $run_end

Backup:   $backup_status
Snapshot: $snapshot_status

--- Wrapper log (last 30 lines) ---
$wrapper_tail

--- Backup log (last 50 lines) ---
$backup_tail
"
    send_email "$EMAIL_SUBJECT_PREFIX FAIL on $(hostname)" "$body"
  elif [[ "$EMAIL_ON_SUCCESS" == "1" ]]; then
    body="Git_Backups wrapper run finished successfully.

Started:  $run_start
Finished: $run_end

Backup:   $backup_status
Snapshot: $snapshot_status
"
    send_email "$EMAIL_SUBJECT_PREFIX OK on $(hostname)" "$body"
  fi
fi

(( overall_ok == 1 )) && exit 0 || exit 1