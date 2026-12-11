# /// script
# requires-python = ">=3.11"
# ///
"""Push the local GitHub mirror clones to private projects on GitLab.

Usage: gitlab_mirror_push.py MIRROR_DIR [--check]

Reads the GitLab token from the GITLAB_TOKEN environment variable. Projects are
created under GITLAB_NAMESPACE (a user or group path; default: the token's
user) on GITLAB_HOST (default: gitlab.com).

Only branches and tags are pushed, without pruning, so a branch or repo deleted
on GitHub stays on GitLab. A force-push on GitHub does overwrite the GitLab
branch; older states live in the restic snapshots.

With --check nothing is pushed: the script exits 1 if any branch or tag in a
local mirror is missing from GitLab or points at a different commit.
"""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

HOST = os.environ.get("GITLAB_HOST", "gitlab.com")
TOKEN = os.environ["GITLAB_TOKEN"]
API = f"https://{HOST}/api/v4"

# The helper reads the token from the environment, so it never appears in
# argv or in any repo's config.
GIT_AUTH = [
    "-c",
    "credential.helper=",
    "-c",
    'credential.helper=!f() { echo username=oauth2; echo "password=$GITLAB_TOKEN"; }; f',
]


def api(method: str, path: str, data: dict | None = None):
    body = json.dumps(data).encode() if data is not None else None
    for attempt in (1, 2, 3):
        req = urllib.request.Request(f"{API}{path}", data=body, method=method)
        req.add_header("PRIVATE-TOKEN", TOKEN)
        if body:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                text = resp.read()
                return json.loads(text) if text else None
        except urllib.error.HTTPError as err:
            if err.code == 404:
                return None
            raise RuntimeError(f"{method} {path}: HTTP {err.code} {err.read().decode()[:300]}") from err
        except OSError as err:
            # Dropped connections and timeouts (URLError is an OSError) are usually transient.
            if attempt == 3:
                raise RuntimeError(f"{method} {path}: {err}") from err
            time.sleep(5 * attempt)


def git(repo: Path, *args: str, auth: bool = False) -> subprocess.CompletedProcess:
    cmd = ["git", *(GIT_AUTH if auth else []), "-C", str(repo), *args]
    return subprocess.run(cmd, capture_output=True, text=True)


def refs(output: str) -> dict[str, str]:
    """Map ref name to sha for branch and tag lines of show-ref/ls-remote output."""
    result = {}
    for line in output.splitlines():
        sha, _, name = line.partition("\t") if "\t" in line else line.partition(" ")
        if name.startswith(("refs/heads/", "refs/tags/")) and not name.endswith("^{}"):
            result[name] = sha
    return result


def ensure_project(namespace: dict, name: str) -> dict:
    full_path = urllib.parse.quote(f"{namespace['full_path']}/{name}", safe="")
    project = api("GET", f"/projects/{full_path}")
    if project:
        # A same-named project that is not private would publish a private repo.
        if project.get("visibility") != "private":
            raise RuntimeError(f"GitLab project {name} is {project.get('visibility')}, not private; refusing to push")
        return project
    payload = {"name": name, "path": name, "visibility": "private"}
    if namespace["kind"] == "group":
        payload["namespace_id"] = namespace["id"]
    project = api("POST", "/projects", payload)
    if not project:
        raise RuntimeError(f"could not create GitLab project {name}")
    print(f"created {project['path_with_namespace']}")
    return project


def unprotect_branches(project: dict) -> None:
    # GitLab protects the default branch against force-pushes, which would make
    # the mirror fail forever after a force-push on GitHub.
    for branch in api("GET", f"/projects/{project['id']}/protected_branches") or []:
        name = urllib.parse.quote(branch["name"], safe="")
        api("DELETE", f"/projects/{project['id']}/protected_branches/{name}")


def main() -> int:
    args = [a for a in sys.argv[1:] if a != "--check"]
    check_only = "--check" in sys.argv[1:]
    mirror_dir = Path(args[0])

    try:
        user = api("GET", "/user")
        if not user:
            print("GitLab token was rejected", file=sys.stderr)
            return 1
        ns_path = os.environ.get("GITLAB_NAMESPACE") or user["username"]
        namespace = api("GET", f"/namespaces/{urllib.parse.quote(ns_path, safe='')}")
    except RuntimeError as err:
        print(f"GitLab is unreachable: {err}", file=sys.stderr)
        return 1
    if not namespace:
        print(f"GitLab namespace {ns_path!r} not found", file=sys.stderr)
        return 1

    failures = []
    repos = sorted(p for p in (mirror_dir / "repositories").glob("*/repository") if p.is_dir())
    for repo in repos:
        name = repo.parent.name
        local = refs(git(repo, "show-ref").stdout)
        if not local:
            continue  # empty repo: nothing to push
        url = f"https://{HOST}/{namespace['full_path']}/{name}.git"
        for attempt in (1, 2):
            try:
                if not check_only:
                    project = ensure_project(namespace, name)
                    push = git(repo, "push", "--force", url, "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*", auth=True)
                    if push.returncode != 0 and "protected branch" in push.stderr:
                        unprotect_branches(project)
                        push = git(repo, "push", "--force", url, "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*", auth=True)
                    if push.returncode != 0:
                        raise RuntimeError(push.stderr.strip()[-400:])
                listing = git(repo, "ls-remote", url, auth=True)
                if listing.returncode != 0:
                    raise RuntimeError(listing.stderr.strip()[-400:])
                remote = refs(listing.stdout)
                wrong = [ref for ref, sha in local.items() if remote.get(ref) != sha]
                if wrong:
                    raise RuntimeError(f"{len(wrong)} refs differ on GitLab, e.g. {wrong[0]}")
                break
            except RuntimeError as err:
                # GitLab sometimes rejects the first push to a project it has just created.
                if attempt == 2:
                    failures.append(name)
                    print(f"FAILED {name}: {err}", file=sys.stderr)
                else:
                    time.sleep(10)

    print(f"gitlab: {len(repos) - len(failures)} of {len(repos)} repos match, {len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
