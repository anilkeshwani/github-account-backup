#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Regenerate the working tree of the github-account-archive repo from the mirror.

Usage: github_account_archive_sync.py MIRROR_DIR ARCHIVE_DIR

Rebuilds gists/, wikis/, repositories/, account/ and README.md in ARCHIVE_DIR
from the github-backup mirror. Each managed path is replaced wholesale, so
files that vanished from the mirror vanish from the archive. Nothing else in
ARCHIVE_DIR is touched, in particular not .git. Output contains no timestamps,
so repeated runs on the same mirror give byte-identical trees.

Webhook records (hooks/) are never copied because they can hold secrets.
Prints one summary line to stdout and warnings to stderr. Exits 1 if the
mirror is unusable or the two directories overlap.
"""
import io
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

RECORD_KINDS = ("issues", "pulls", "releases", "labels", "milestones", "security-advisories")
MANAGED = ("gists", "wikis", "repositories", "account", "README.md")
README = """# GitHub account archive

This repository is generated daily from the GitHub account backup by the
`github-account-backup` project. Edits made here are overwritten by the next run.

- `gists/`: the files of each gist at its latest revision, with an index in `gists/README.md`.
- `wikis/`: the files of each repository wiki at its latest revision.
- `repositories/`: issues, pull requests, releases, labels, milestones and security advisories as JSON, per repository.
- `account/`: starred repositories, watched repositories, followers and following as JSON.
"""


def warn(msg: str) -> None:
    print(f"warning: {msg}", file=sys.stderr)


def extract_head(bare: Path, dest: Path) -> int:
    """Write the files at HEAD of a bare repo under dest and return their count."""
    proc = subprocess.run(["git", f"--git-dir={bare}", "archive", "HEAD"], capture_output=True)
    if proc.returncode != 0:
        return 0
    base = dest.resolve()
    count = 0
    with tarfile.open(fileobj=io.BytesIO(proc.stdout)) as tar:
        for member in tar:
            if not member.isreg():
                if not member.isdir():
                    warn(f"{bare}: skipping non-regular member {member.name!r}")
                continue
            target = (base / member.name).resolve()
            if not target.is_relative_to(base) or target == base:
                warn(f"{bare}: skipping unsafe member {member.name!r}")
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            source = tar.extractfile(member)
            if source is None:
                continue
            target.write_bytes(source.read())
            target.chmod(0o755 if member.mode & 0o111 else 0o644)
            count += 1
    return count


def slugify(gist: dict, gist_id: str) -> str:
    names = sorted(gist.get("files") or [])
    stem = re.sub(r"[^a-z0-9]+", "-", names[0].lower()).strip("-")[:40].strip("-") if names else ""
    return f"{stem or 'gist'}-{gist_id[:8]}"


def table_cell(text: str, limit: int = 100) -> str:
    line = " ".join(text.split()).replace("|", "\\|")
    return line if len(line) <= limit else line[: limit - 3].rstrip("\\ ") + "..."


def sync_gists(mirror: Path, out: Path) -> int:
    rows, used = [], set()
    for gist_dir in sorted(p for p in (mirror / "gists").glob("*") if p.is_dir()):
        try:
            gist = json.loads((gist_dir / "gist.json").read_text())
        except (OSError, ValueError) as err:
            warn(f"skipping gist {gist_dir.name}: unreadable gist.json ({err})")
            continue
        gist_id = str(gist.get("id") or gist_dir.name)
        slug = slugify(gist, gist_id)
        if slug in used:
            warn(f"slug collision for gist {gist_id}; using full id")
            slug = f"{slug}-{re.sub(r'[^A-Za-z0-9]', '', gist_id)}"
        if not extract_head(gist_dir / "repository", out / slug):
            warn(f"skipping gist {gist_id}: repository has no commits")
            continue
        used.add(slug)
        rows.append((gist.get("created_at") or "", gist_id, slug, gist))
    rows.sort(reverse=True)
    if rows:
        lines = ["# Gists", "", "| Folder | Description | Visibility | Files | Updated | Link |", "|---|---|---|---|---|---|"]
        for _, _, slug, g in rows:
            visibility = "public" if g.get("public") else "secret"
            lines.append(
                f"| [{slug}]({slug}/) | {table_cell(g.get('description') or '')} | {visibility} "
                f"| {len(g.get('files') or {})} | {(g.get('updated_at') or '')[:10]} | [gist]({g.get('html_url', '')}) |"
            )
        (out / "README.md").write_text("\n".join(lines) + "\n")
    return len(rows)


def copy_tree(src: Path, dest: Path) -> int:
    count = 0
    for path in sorted(src.rglob("*")):
        if path.is_file() and not path.is_symlink():
            target = dest / path.relative_to(src)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, target)
            count += 1
    return count


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 1
    mirror, archive = Path(argv[1]).resolve(), Path(argv[2]).resolve()
    if not mirror.is_dir() or not ((mirror / "gists").is_dir() or (mirror / "repositories").is_dir()):
        print(f"error: {mirror} is not a github-backup mirror", file=sys.stderr)
        return 1
    if archive.is_relative_to(mirror) or mirror.is_relative_to(archive):
        print("error: MIRROR_DIR and ARCHIVE_DIR must not contain each other", file=sys.stderr)
        return 1
    archive.mkdir(parents=True, exist_ok=True)
    gists = wikis = records = repos = 0
    # The build dir sits beside ARCHIVE_DIR so the final renames stay on one filesystem.
    build = Path(tempfile.mkdtemp(prefix=f".{archive.name}-build-", dir=archive.parent))
    try:
        gists = sync_gists(mirror, build / "gists") if (mirror / "gists").is_dir() else 0
        for repo in sorted(p for p in (mirror / "repositories").glob("*") if p.is_dir()):
            if repo.name.startswith("."):
                continue
            if (repo / "wiki" / "repository").is_dir() and extract_head(repo / "wiki" / "repository", build / "wikis" / repo.name):
                wikis += 1
            n = sum(copy_tree(repo / kind, build / "repositories" / repo.name / kind) for kind in RECORD_KINDS if (repo / kind).is_dir())
            records += n
            repos += n > 0
        if (mirror / "account").is_dir():
            for path in sorted((mirror / "account").glob("*.json")):
                (build / "account").mkdir(exist_ok=True)
                shutil.copyfile(path, build / "account" / path.name)
        (build / "README.md").write_text(README)
        for name in MANAGED:
            old = archive / name
            if old.is_dir() and not old.is_symlink():
                shutil.rmtree(old)
            elif old.exists() or old.is_symlink():
                old.unlink()
            if (build / name).exists():
                (build / name).replace(old)
    finally:
        shutil.rmtree(build, ignore_errors=True)
    print(f"archive: {gists} gists, {wikis} wikis, {records} records from {repos} repos")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
