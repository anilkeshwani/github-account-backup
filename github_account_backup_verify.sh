#!/bin/bash
# Weekly verification of the GitHub account backup. Every check runs even if
# an earlier one fails; the exit code is 1 if any failed.
#
#   1. the daily job succeeded within the last 48 hours
#   2. every repo GitHub lists has a local mirror
#   3. every mirror passes `git fsck`
#   4. every branch and tag in the mirrors is on GitLab at the same commit
#   5. restic verifies its structure and re-reads 10% of the stored data
#   6. one randomly chosen repo restores from restic and passes `git fsck`
#
# Pings $HEALTHCHECK_VERIFY_URL on success and $HEALTHCHECK_VERIFY_URL/fail
# on failure, if set.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/github_account_backup.env" ] && . "$SCRIPT_DIR/github_account_backup.env"

GITHUB_USER="${GITHUB_USER:-anilkeshwani}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups/github-account}"
MIRROR_DIR="$BACKUP_ROOT/mirror"
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-$BACKUP_ROOT/restic}"
export RESTIC_PASSWORD_COMMAND="${RESTIC_PASSWORD_COMMAND:-security find-generic-password -s github-account-backup-restic -w}"
GITLAB_TOKEN_KEYCHAIN_ITEM="${GITLAB_TOKEN_KEYCHAIN_ITEM:-github-account-backup-gitlab-token}"
HEALTHCHECK_VERIFY_URL="${HEALTHCHECK_VERIFY_URL:-}"

export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

failed=()
log() { echo "$(date '+%Y-%m-%dT%H:%M:%S') $*"; }
fail() { failed+=("$1"); log "FAILED: $1"; }

log "1. freshness of the daily job"
if [ -z "$(find "$BACKUP_ROOT/last_success" -mtime -2 2>/dev/null)" ]; then
    fail "daily backup has not succeeded in the last 48 hours"
fi

log "2. GitHub repo list against local mirrors"
if names="$(gh api --paginate "user/repos?affiliation=owner&per_page=100" --jq '.[].name')"; then
    missing=0
    while read -r name; do
        [ -d "$MIRROR_DIR/repositories/$name/repository" ] || { log "no mirror for $name"; missing=$((missing + 1)); }
    done <<< "$names"
    [ "$missing" -eq 0 ] || fail "$missing GitHub repos have no local mirror"
else
    fail "could not list repos from GitHub"
fi

log "3. git fsck on every mirror"
broken=0
for repo in "$MIRROR_DIR"/repositories/*/repository "$MIRROR_DIR"/gists/*/repository; do
    [ -d "$repo" ] || continue
    git -C "$repo" fsck --no-dangling --no-progress >/dev/null 2>&1 || { log "fsck failed: $repo"; broken=$((broken + 1)); }
done
[ "$broken" -eq 0 ] || fail "$broken mirrors failed git fsck"

log "4. local mirrors against GitLab"
if GITLAB_TOKEN="$(security find-generic-password -s "$GITLAB_TOKEN_KEYCHAIN_ITEM" -w 2>/dev/null)"; then
    export GITLAB_TOKEN GITLAB_NAMESPACE GITLAB_HOST
    uv run --script "$SCRIPT_DIR/gitlab_mirror_push.py" "$MIRROR_DIR" --check || fail "GitLab differs from the local mirrors"
    unset GITLAB_TOKEN
else
    fail "no GitLab token in the Keychain, so there is no offsite copy"
fi

log "5. restic check"
restic check --quiet --read-data-subset=10% || fail "restic check"

log "6. restore test"
sample="$(ls "$MIRROR_DIR/repositories" | sort -R | head -1)"
target="$(mktemp -d)"
if restic restore latest --quiet --tag github-account --target "$target" \
        --include "$MIRROR_DIR/repositories/$sample/repository"; then
    restored="$target$MIRROR_DIR/repositories/$sample/repository"
    if git -C "$restored" fsck --no-dangling --no-progress >/dev/null 2>&1; then
        log "restored $sample: $(git -C "$restored" show-ref | wc -l | tr -d ' ') refs, fsck clean"
    else
        fail "restored copy of $sample failed git fsck"
    fi
else
    fail "restic restore of $sample"
fi
rm -rf "$target"

if [ "${#failed[@]}" -eq 0 ]; then
    log "all checks passed"
    touch "$BACKUP_ROOT/last_verify_success"
    [ -n "$HEALTHCHECK_VERIFY_URL" ] && curl -fsS -m 20 --retry 3 -o /dev/null "$HEALTHCHECK_VERIFY_URL"
    exit 0
fi
log "${#failed[@]} checks failed:"
printf '  %s\n' "${failed[@]}"
[ -n "$HEALTHCHECK_VERIFY_URL" ] && curl -fsS -m 20 --retry 3 -o /dev/null "$HEALTHCHECK_VERIFY_URL/fail"
exit 1
