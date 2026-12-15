# GitHub account backup

Keeps copies of every repo, gist and wiki of the `anilkeshwani` GitHub account in three places besides GitHub: mirror clones on this laptop, versioned restic snapshots of those clones and private projects on GitLab. Gists and issue and PR records, which GitLab cannot mirror directly, travel inside a private repo named `github-account-archive`.

## What runs

| Job | launchd fires at | Runs | Log |
| --- | --- | --- | --- |
| `io.keshwani.github-account-backup` | hourly from 09:30 to 17:30, and at login | `github_account_backup.sh`, once a day | `~/Library/Logs/github-account-backup.log` |
| `io.keshwani.github-account-backup-verify` | 11:00, 13:00, 15:00 and 17:00 | `github_account_backup_verify.sh`, once every 6 days | `~/Library/Logs/github-account-backup-verify.log` |

Both jobs start through `github_account_backup_run_if_due.sh`. It exits immediately if the job already succeeded in its period, so a failed run is retried at the next slot. It also skips a slot when the laptop is not fully awake: launchd fires missed slots during the short maintenance wakes of a sleeping laptop, and a run started then is cut off by sleep within seconds. Once started, a run holds off idle sleep with `caffeinate`.

The daily job does four things in order. A failure in one does not stop the others, and the job pings healthchecks.io only if all four succeed. Each step has a time limit (75, 15, 90 and 60 minutes), after which it is stopped and counted as failed, so a network call that hangs cannot block later runs.

1. `github-backup` (PyPI, pinned to 0.69.1) lists every repo from the GitHub API and fetches each into a bare mirror under `~/backups/github-account/mirror/`. It also saves issues, pull requests, releases, labels, milestones and hooks as JSON. Fetches never prune, so a branch deleted on GitHub stays in the mirror.
2. `github_account_archive_sync.py` regenerates the working tree of `github-account-archive` from the mirror: the current files of every gist with an index, any wikis, and the issue, pull request, release, label and milestone records. The job commits the changes and pushes them to GitHub. Webhook records are left out because they can hold secrets.
3. `gitlab_mirror_push.py` creates a private GitLab project for each repo that lacks one and pushes all branches and tags, retrying each repo once. It never prunes.
4. `restic` snapshots the mirror directory into `~/backups/github-account/restic/` and keeps 30 daily, 12 monthly and 5 yearly snapshots. The snapshots are what recover a branch after a force-push, because both mirrors follow a force-push.

The weekly job checks that the daily job ran in the last 48 hours, that every GitHub repo has a mirror, that every mirror passes `git fsck`, that GitLab holds every branch and tag at the same commit, that restic can re-read 10% of its data, and that one random repo restores from restic intact.

## Secrets

All secrets are generic-password items in the login Keychain.

| Keychain service | Purpose | Required |
| --- | --- | --- |
| `github-account-backup-restic` | restic repository password | yes |
| `github-account-backup-gitlab-token` | GitLab personal access token with the `api` scope | yes, for the GitLab copy |
| `github-account-backup-token` | read-only GitHub token; without it the job uses the `gh` CLI's token | no |

Store a token with:

```sh
security add-generic-password -a "$USER" -s github-account-backup-gitlab-token -w
```

Print the restic password with `security find-generic-password -s github-account-backup-restic -w` and keep a copy in a password manager. Without it the snapshots cannot be read.

Other settings (healthchecks.io ping URLs, GitLab namespace) are in `github_account_backup.env`, which git ignores because anyone holding a ping URL can report a false success. Copy `github_account_backup.env.example` to create it.

## Install or reload the jobs

The plists hold absolute paths to this checkout, so edit them if it lives elsewhere than `~/projects/github-account-backup`. The archive repo must exist on GitHub before the first run: `gh repo create github-account-archive --private`.

```sh
cp io.keshwani.github-account-backup*.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.keshwani.github-account-backup.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.keshwani.github-account-backup-verify.plist
```

Run a job immediately with `launchctl kickstart gui/$(id -u)/io.keshwani.github-account-backup`.

## Restore

From GitLab: clone the project.

From the local mirror: `git clone ~/backups/github-account/mirror/repositories/NAME/repository NAME`.

From a restic snapshot, for example to recover a state from before a force-push:

```sh
export RESTIC_REPOSITORY=~/backups/github-account/restic
export RESTIC_PASSWORD_COMMAND="security find-generic-password -s github-account-backup-restic -w"
restic snapshots
restic restore SNAPSHOT_ID --target /tmp/restore --include "$HOME/backups/github-account/mirror/repositories/NAME"
```

## Known gaps

- The restic snapshots are on this laptop only. Pointing `RESTIC_REPOSITORY` at an object store in `github_account_backup.env` moves them offsite.
- Git LFS objects are not fetched. No repo used LFS when this was set up.
