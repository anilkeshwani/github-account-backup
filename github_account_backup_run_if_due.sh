#!/bin/bash
# launchd entry point. launchd fires several times a day and after wake or
# login; this runs the real job only if it has not yet succeeded in the
# current period, so a failed or missed slot is retried at the next one.
# The job runs under caffeinate so idle sleep does not interrupt it.
#
# Usage: github_account_backup_run_if_due.sh daily|weekly

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/github_account_backup.env" ] && . "$SCRIPT_DIR/github_account_backup.env"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups/github-account}"

# launchd also fires missed slots during the brief maintenance wakes of a
# sleeping laptop. A run started then is cut off by sleep seconds later and
# its network calls hang, so wait for a slot where the display is on.
if ! pmset -g systemstate 2>/dev/null | grep -q Graphics; then
    echo "$(date '+%Y-%m-%dT%H:%M:%S') laptop is not fully awake; skipping this slot"
    exit 0
fi

case "${1:-}" in
    daily)
        stamp="$BACKUP_ROOT/last_success"
        # Succeeded since local midnight?
        if [ -f "$stamp" ] && [ "$(date -r "$stamp" +%Y-%m-%d)" = "$(date +%Y-%m-%d)" ]; then
            exit 0
        fi
        exec caffeinate -i /bin/bash "$SCRIPT_DIR/github_account_backup.sh"
        ;;
    weekly)
        stamp="$BACKUP_ROOT/last_verify_success"
        if [ -n "$(find "$stamp" -mtime -6 2>/dev/null)" ]; then
            exit 0
        fi
        # Verifying while a backup is writing gives false failures.
        [ -d "$BACKUP_ROOT/run.lock" ] && exit 0
        exec caffeinate -i /bin/bash "$SCRIPT_DIR/github_account_backup_verify.sh"
        ;;
    *)
        echo "usage: $0 daily|weekly" >&2
        exit 2
        ;;
esac
