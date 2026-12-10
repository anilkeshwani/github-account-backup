#!/bin/bash
# launchd entry point. launchd fires several times a day and after wake or
# login; this runs the real job only if it has not yet succeeded in the
# current period, so a failed or missed slot is retried at the next one.
#
# Usage: github_account_backup_run_if_due.sh daily|weekly

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/github_account_backup.env" ] && . "$SCRIPT_DIR/github_account_backup.env"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups/github-account}"

case "${1:-}" in
    daily)
        stamp="$BACKUP_ROOT/last_success"
        # Succeeded since local midnight?
        if [ -f "$stamp" ] && [ "$(date -r "$stamp" +%Y-%m-%d)" = "$(date +%Y-%m-%d)" ]; then
            exit 0
        fi
        exec /bin/bash "$SCRIPT_DIR/github_account_backup.sh"
        ;;
    weekly)
        stamp="$BACKUP_ROOT/last_verify_success"
        if [ -n "$(find "$stamp" -mtime -6 2>/dev/null)" ]; then
            exit 0
        fi
        # Verifying while a backup is writing gives false failures.
        [ -d "$BACKUP_ROOT/run.lock" ] && exit 0
        exec /bin/bash "$SCRIPT_DIR/github_account_backup_verify.sh"
        ;;
    *)
        echo "usage: $0 daily|weekly" >&2
        exit 2
        ;;
esac
