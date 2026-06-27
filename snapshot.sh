#!/usr/bin/env bash
# snapshot.sh — create a password-protected tar.gz snapshot of a directory
# Usage:
#   ./snapshot.sh <source_dir> <output_dir> <password_source>
#
#   <source_dir>       Directory to snapshot (e.g. /backup_git_repos)
#   <output_dir>       Where to put the snapshot file (e.g. /backup_git_repos/snapshots)
#   <password_source>  Either a path to a file containing the password,
#                      or '-' to read the password from stdin (use with cat/echo pipe).
#
# Examples:
#   ./snapshot.sh /backup_git_repos /backup_git_repos/snapshots /home/bckpgit/.snapshot_pass
#   cat /home/bckpgit/.snapshot_pass | ./snapshot.sh /backup_git_repos /backup_git_repos/snapshots -
#   echo 'secret' | ./snapshot.sh /backup_git_repos /backup_git_repos/snapshots -
#
# Optional env vars:
#   KEEP_SNAPSHOTS   How many recent snapshots to keep (default: 7). Set to 0 to disable cleanup.
#   LOG_FILE         Log file path (default: <output_dir>/snapshot.log)
#   EXCLUDE_DIR      Subdir name to exclude from the tar (default: snapshots — avoids recursion)

set -uo pipefail

SRC="${1:-}"
OUT="${2:-}"
PASS_SRC="${3:-}"

KEEP_SNAPSHOTS="${KEEP_SNAPSHOTS:-7}"
EXCLUDE_DIR="${EXCLUDE_DIR:-snapshots}"

usage() {
  echo "Usage: $0 <source_dir> <output_dir> <password_source>"
  echo "  <password_source>: path to file OR '-' for stdin"
  exit 1
}

[[ -z "$SRC" || -z "$OUT" || -z "$PASS_SRC" ]] && usage
[[ -d "$SRC" ]] || { echo "Source directory not found: $SRC" >&2; exit 1; }

for cmd in tar gpg du stat; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "$cmd not installed" >&2; exit 1; }
done

mkdir -p "$OUT"
LOG_FILE="${LOG_FILE:-$OUT/snapshot.log}"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# Read password
if [[ "$PASS_SRC" == "-" ]]; then
  PASS=$(cat)
else
  [[ -f "$PASS_SRC" ]] || { echo "Password file not found: $PASS_SRC" >&2; exit 1; }
  # strip trailing newline if present
  PASS=$(< "$PASS_SRC")
fi

if [[ -z "$PASS" ]]; then
  echo "Empty password — refusing to encrypt with nothing" >&2
  exit 1
fi

TS=$(date +%Y-%m-%d_%H%M%S)
SRC_NAME=$(basename "$SRC")
OUT_FILE="$OUT/${SRC_NAME}_${TS}.tar.gz.gpg"
TMP_FILE="${OUT_FILE}.partial"

log "===================================================="
log "Snapshot started"
log "  source: $SRC"
log "  output: $OUT_FILE"
log "  exclude (relative to source parent): $EXCLUDE_DIR"

start_ts=$(date +%s)

# Tar from the parent dir so the archive contains a top-level folder named like the source.
# Exclude the snapshots dir itself if it sits under the source (prevents recursion).
PARENT=$(dirname "$SRC")

# Build tar | gpg pipeline. Pass the passphrase to gpg via fd 3 to avoid leaking on cmdline / env in ps.
if tar -czf - \
       --exclude="${SRC_NAME}/${EXCLUDE_DIR}" \
       --warning=no-file-changed \
       -C "$PARENT" "$SRC_NAME" 2>>"$LOG_FILE" \
   | gpg --batch --yes --pinentry-mode loopback \
         --passphrase-fd 3 \
         --symmetric --cipher-algo AES256 \
         -o "$TMP_FILE" 3<<<"$PASS"
then
  mv "$TMP_FILE" "$OUT_FILE"
  size=$(du -h "$OUT_FILE" | cut -f1)
  elapsed=$(( $(date +%s) - start_ts ))
  log "  OK — size: $size, took ${elapsed}s"
else
  rm -f "$TMP_FILE"
  log "  ! Snapshot FAILED"
  exit 1
fi

# Retention — keep only the N newest snapshots in this output dir
if (( KEEP_SNAPSHOTS > 0 )); then
  mapfile -t old < <(ls -1t "$OUT"/"${SRC_NAME}"_*.tar.gz.gpg 2>/dev/null | tail -n +$((KEEP_SNAPSHOTS + 1)))
  for f in "${old[@]}"; do
    rm -f "$f" && log "  Pruned old snapshot: $(basename "$f")"
  done
fi

log "Snapshot finished"
log "===================================================="