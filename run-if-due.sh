#!/usr/bin/env bash
# run-if-due.sh — gatekeeper for "every N days" scheduling.
# Run run-backup.sh only if at least INTERVAL_DAYS have passed since the last successful run.
#
# Cron entry (daily at 03:00):
#   0 3 * * * /home/bckpgit/git_repos/run-if-due.sh
#
# Override defaults via env vars in cron if needed:
#   0 3 * * * INTERVAL_DAYS=7 EMAIL_ENABLED=1 EMAIL_TO=you@example.com /home/bckpgit/git_repos/run-if-due.sh
#
# To force an immediate run, delete the stamp file:
#   rm /home/bckpgit/git_repos/.last_run

STAMP="${STAMP:-/home/bckpgit/git_repos/.last_run}"
INTERVAL_DAYS="${INTERVAL_DAYS:-10}"
WRAPPER="${WRAPPER:-/home/bckpgit/git_repos/run-backup.sh}"

if [[ ! -x "$WRAPPER" ]]; then
  echo "Wrapper script not executable: $WRAPPER" >&2
  exit 1
fi

now=$(date +%s)
if [[ -f "$STAMP" ]]; then
  last=$(cat "$STAMP" 2>/dev/null || echo 0)
  elapsed_days=$(( (now - last) / 86400 ))
  if (( elapsed_days < INTERVAL_DAYS )); then
    # Not yet due — exit quietly so cron doesn't email about it.
    exit 0
  fi
fi

# Pass through all env vars (EMAIL_*, KEEP_SNAPSHOTS, etc.) to the wrapper.
"$WRAPPER"
rc=$?

# Only update the stamp on success. Failed runs are retried at the next cron tick.
if [[ $rc -eq 0 ]]; then
  echo "$now" > "$STAMP"
fi

exit $rc