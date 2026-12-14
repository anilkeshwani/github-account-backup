#!/bin/bash
# Pull every repo, gist and wiki of a GitHub account, plus issue/PR/release
# metadata, into local mirror clones, commit the gists and metadata to a private
# archive repo, push every repo to private GitLab projects and take a versioned
# restic snapshot. A failed step does not stop the others.
#
# Extra arguments are passed to github-backup, e.g. `-R dotfiles` to limit a
# test run to one repo.
#
# Side effects: writes under $BACKUP_ROOT, pushes to GitHub ($ARCHIVE_REPO) and
# GitLab, reads Keychain items, and pings $HEALTHCHECK_URL (if set): the plain
# URL after a fully successful run, URL/fail otherwise.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/github_account_backup.env" ] && . "$SCRIPT_DIR/github_account_backup.env"

GITHUB_USER="${GITHUB_USER:-anilkeshwani}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups/github-account}"
MIRROR_DIR="$BACKUP_ROOT/mirror"
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-$BACKUP_ROOT/restic}"
export RESTIC_PASSWORD_COMMAND="${RESTIC_PASSWORD_COMMAND:-security find-generic-password -s github-account-backup-restic -w}"
GITHUB_BACKUP_VERSION="${GITHUB_BACKUP_VERSION:-0.69.1}"
TOKEN_KEYCHAIN_ITEM="${TOKEN_KEYCHAIN_ITEM:-github-account-backup-token}"
HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"
GITLAB_TOKEN_KEYCHAIN_ITEM="${GITLAB_TOKEN_KEYCHAIN_ITEM:-github-account-backup-gitlab-token}"
GITLAB_NAMESPACE="${GITLAB_NAMESPACE:-}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.com}"
ARCHIVE_REPO="${ARCHIVE_REPO:-github-account-archive}"
ARCHIVE_DIR="$BACKUP_ROOT/archive"

export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Lets git notice a connection that died while the laptop slept.
export GIT_SSH_COMMAND="ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=4"

log() { echo "$(date '+%Y-%m-%dT%H:%M:%S') $*"; }

mkdir -p "$MIRROR_DIR"
LOCK="$BACKUP_ROOT/run.lock"
# A lock whose owner is no longer running was left by a shutdown mid-run.
if [ -d "$LOCK" ] && ! kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    rm -rf "$LOCK"
fi
if ! mkdir "$LOCK" 2>/dev/null; then
    log "another run holds $LOCK; exiting"
    exit 1
fi
echo $$ > "$LOCK/pid"
TOKEN_FILE=""
cleanup() { rm -rf "$LOCK"; if [ -n "$TOKEN_FILE" ]; then rm -f "$TOKEN_FILE"; fi; }
trap cleanup EXIT

# A dedicated read-only token in the Keychain takes precedence; without one
# the gh CLI's own token is used, which also has write scopes.
if token="$(security find-generic-password -s "$TOKEN_KEYCHAIN_ITEM" -w 2>/dev/null)"; then
    TOKEN_FILE="$(mktemp)"
    chmod 600 "$TOKEN_FILE"
    printf '%s' "$token" > "$TOKEN_FILE"
    case "$token" in
        github_pat_*) auth=(--token-fine "file://$TOKEN_FILE") ;;
        *) auth=(--token "file://$TOKEN_FILE") ;;
    esac
    unset token
else
    auth=(--token-from-gh)
fi

failed=()
kill_tree() {
    local child
    for child in $(pgrep -P "$1"); do kill_tree "$child"; done
    kill -TERM "$1" 2>/dev/null || true
}

# step NAME LIMIT_MINUTES COMMAND...
# A network call that hangs (seen after the laptop slept mid-request) would
# otherwise hold the lock forever and block every later run.
step() {
    local name="$1" limit="$2" pid watchdog rc=0
    shift 2
    log "$name"
    "$@" &
    pid=$!
    ( sleep $((limit * 60)); echo "$(date '+%Y-%m-%dT%H:%M:%S') timed out after $limit minutes: $name"; kill_tree "$pid" ) &
    watchdog=$!
    wait "$pid" || rc=$?
    kill_tree "$watchdog"
    wait "$watchdog" 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
        failed+=("$name")
        log "FAILED: $name"
    fi
}

pull_from_github() {
    # --prefer-ssh keeps the API token out of the clone URLs.
    # --no-prune keeps branches and tags that were deleted on GitHub.
    # --all is avoided because it also downloads release assets (5 GB for tessera).
    # --lfs is omitted: add it (and install git-lfs) if a repo starts using LFS.
    uvx --from "github-backup==$GITHUB_BACKUP_VERSION" github-backup "$GITHUB_USER" \
        "${auth[@]}" \
        --output-directory "$MIRROR_DIR" \
        --repositories --wikis --private --fork --gists \
        --issues --issue-comments --issue-events \
        --pulls --pull-comments --pull-commits --pull-details \
        --labels --milestones --hooks --releases \
        --security-advisories --discussions \
        --starred --watched --followers --following \
        --bare --no-prune --prefer-ssh \
        --throttle-limit 300 --throttle-pause 60 \
        "$@"
}

# The mirrors are snapshotted and pushed elsewhere, so no clone URL may carry
# a credential.
assert_no_tokens_in_configs() {
    ! grep -lE 'url = https://[^/]*@' "$MIRROR_DIR"/*/*/repository/config 2>/dev/null
}

push_to_gitlab() {
    local token
    if ! token="$(security find-generic-password -s "$GITLAB_TOKEN_KEYCHAIN_ITEM" -w 2>/dev/null)"; then
        log "no Keychain item $GITLAB_TOKEN_KEYCHAIN_ITEM"
        return 1
    fi
    GITLAB_TOKEN="$token" GITLAB_NAMESPACE="$GITLAB_NAMESPACE" GITLAB_HOST="$GITLAB_HOST" \
        uv run --script "$SCRIPT_DIR/gitlab_mirror_push.py" "$MIRROR_DIR"
}

# Gists, wikis and issue/PR records are not git repos on GitHub, so they are
# written into an ordinary private repo there, which the GitLab push then
# carries like any other.
sync_archive_repo() {
    local mirror="$MIRROR_DIR/repositories/$ARCHIVE_REPO/repository"
    if [ ! -d "$ARCHIVE_DIR/.git" ]; then
        git clone --quiet "git@github.com:$GITHUB_USER/$ARCHIVE_REPO.git" "$ARCHIVE_DIR" || return 1
    fi
    uv run --script "$SCRIPT_DIR/github_account_archive_sync.py" "$MIRROR_DIR" "$ARCHIVE_DIR" || return 1
    git -C "$ARCHIVE_DIR" add --all || return 1
    if ! git -C "$ARCHIVE_DIR" diff --cached --quiet; then
        git -C "$ARCHIVE_DIR" commit --quiet -m "Sync from GitHub account backup" || return 1
    fi
    git -C "$ARCHIVE_DIR" push --quiet origin HEAD || return 1
    # The mirror was fetched before this push; refresh it so GitLab gets today's state.
    if [ -d "$mirror" ]; then
        git --git-dir="$mirror" fetch --quiet origin '+refs/heads/*:refs/heads/*'
    fi
}

snapshot_with_restic() {
    restic cat config >/dev/null 2>&1 || restic init || return 1
    restic backup --quiet --tag github-account "$MIRROR_DIR" || return 1
    # Grouping by tag keeps one retention series even when the laptop's
    # hostname changes between networks.
    restic forget --quiet --tag github-account --group-by tags --prune \
        --keep-daily 30 --keep-monthly 12 --keep-yearly 5
}

step "pull $GITHUB_USER from GitHub into $MIRROR_DIR" 120 pull_from_github "$@"
if assert_no_tokens_in_configs; then
    step "sync gists, wikis and records into $ARCHIVE_REPO" 15 sync_archive_repo
    step "push mirrors to GitLab" 90 push_to_gitlab
    step "snapshot to $RESTIC_REPOSITORY" 60 snapshot_with_restic
else
    failed+=("a mirror config contains a credential; skipped GitLab and restic")
fi

if [ "${#failed[@]}" -gt 0 ]; then
    log "${#failed[@]} steps failed:"
    printf '  %s\n' "${failed[@]}"
    [ -n "$HEALTHCHECK_URL" ] && curl -fsS -m 20 --retry 3 -o /dev/null "$HEALTHCHECK_URL/fail"
    exit 1
fi

date -u '+%Y-%m-%dT%H:%M:%SZ' > "$BACKUP_ROOT/last_success"
if [ -n "$HEALTHCHECK_URL" ]; then curl -fsS -m 20 --retry 3 -o /dev/null "$HEALTHCHECK_URL"; fi
log "done"
