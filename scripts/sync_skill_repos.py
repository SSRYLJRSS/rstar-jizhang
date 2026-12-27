#!/usr/bin/env python3
# Build the standalone GitHub Skill repositories for the two Rstar skills from
# the main repository, validate them, and optionally sync + push them later.
# Python 3.8+ standard library only; never reads, prints or stores credentials.

import argparse
import hashlib
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.parse

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPT_DIR)
PACKAGE_SKILLHUB = os.path.join(SCRIPT_DIR, "package_skillhub.py")

if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import package_skillhub  # noqa: E402

SKILL_KEYS = ("rule-author", "ledger-converter")
REQUIRED_FILES = ("SKILL.md", "VERSION", "LICENSE", "README.md", "QUICKSTART.md", "SHA256SUMS")
FORBIDDEN_NAMES = (
    ".git",
    ".DS_Store",
    ".env",
    ".npmrc",
    ".netrc",
    "Thumbs.db",
    "__pycache__",
)
SOURCE_PATHSPECS = (
    "skills",
    "scripts",
    "docs/skills/quick-start.md",
    "docs/rules",
    "docs/import",
    "LICENSE",
)
OWNER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
GITHUB_HOST = "github.com"
GITHUB_HOSTS = ("github.com", "ssh.github.com")
SECRET_PATTERNS = (
    (re.compile(r"(://)[^/@\s]+@"), r"\1<redacted>@"),
    (re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]+"), "<redacted>"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]+"), "<redacted>"),
    (re.compile(r"\bskh_[A-Za-z0-9_]+"), "<redacted>"),
    (re.compile(r"(?i)(authorization:\s*(?:bearer|token)\s+)\S+"), r"\1<redacted>"),
)


class SyncError(Exception):
    pass


def sanitize(text):
    for pattern, replacement in SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    return text


def _short_detail(text, limit=400):
    cleaned = sanitize(text or "").strip()
    if len(cleaned) > limit:
        cleaned = cleaned[-limit:]
    return cleaned


def parse_github_repo(remote_url):
    value = (remote_url or "").strip()
    if not value:
        return ""
    host = ""
    path = ""
    if "://" not in value:
        scp_like = re.match(r"^(?:[^@/:]+@)?([^/:]+):(.+)$", value)
        if scp_like:
            host = scp_like.group(1)
            path = scp_like.group(2)
    else:
        parsed = urllib.parse.urlsplit(value)
        host = parsed.hostname or ""
        path = parsed.path
    if host.lower() not in GITHUB_HOSTS:
        return ""
    segments = [segment for segment in path.strip("/").split("/") if segment]
    if len(segments) < 2:
        return ""
    owner, repo = segments[-2], segments[-1]
    if repo.endswith(".git"):
        repo = repo[: -len(".git")]
    if not owner or not repo:
        return ""
    return owner + "/" + repo


def _is_forbidden_name(name):
    return (
        name in FORBIDDEN_NAMES
        or name.startswith(".env.")
        or name.endswith(".pyc")
    )


def _is_link_or_reparse(path, entry_stat):
    reparse_flag = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)
    file_attributes = getattr(entry_stat, "st_file_attributes", 0)
    is_junction = getattr(os.path, "isjunction", None)
    return (
        stat.S_ISLNK(entry_stat.st_mode)
        or os.path.islink(path)
        or bool(reparse_flag and (file_attributes & reparse_flag))
        or (is_junction is not None and is_junction(path))
    )


def load_skill_specs():
    distribution = package_skillhub.load_distribution()
    skills = distribution.get("skills")
    if not isinstance(skills, dict) or set(skills.keys()) != set(SKILL_KEYS):
        raise SyncError(
            "skill-distribution.json must define exactly: " + ", ".join(SKILL_KEYS)
        )
    specs = []
    for key in SKILL_KEYS:
        meta = package_skillhub.metadata_for(distribution, key)
        version = package_skillhub.read_version_exact(key)
        package_skillhub.validate_metadata(key, meta, version)
        specs.append(
            {
                "key": key,
                "slug": meta["slug"],
                "version": version,
                "meta": meta,
            }
        )
    return distribution, specs


def copy_tree_checked(src_dir, dst_dir):
    if not os.path.isdir(src_dir):
        raise SyncError("source directory is missing: " + src_dir)
    if not os.path.isdir(dst_dir):
        os.makedirs(dst_dir)
    files = 0
    total_bytes = 0

    def walk(src, dst, rel_prefix):
        nonlocal files, total_bytes
        for name in sorted(os.listdir(src)):
            src_path = os.path.join(src, name)
            rel = rel_prefix + name
            try:
                entry_stat = os.lstat(src_path)
            except OSError:
                raise SyncError("cannot inspect packaged entry: " + rel)
            if _is_forbidden_name(name):
                raise SyncError("forbidden entry in skill repo: " + rel)
            if _is_link_or_reparse(src_path, entry_stat):
                raise SyncError("symlink/junction not allowed in skill repo: " + rel)
            if stat.S_ISDIR(entry_stat.st_mode):
                os.makedirs(os.path.join(dst, name), exist_ok=True)
                walk(src_path, os.path.join(dst, name), rel + "/")
                continue
            if not stat.S_ISREG(entry_stat.st_mode):
                raise SyncError("unsupported file type in skill repo: " + rel)
            with open(src_path, "rb") as handle:
                data = handle.read()
            target = os.path.join(dst, name)
            parent = os.path.dirname(target)
            if parent and not os.path.isdir(parent):
                os.makedirs(parent)
            with open(target, "wb") as handle:
                handle.write(data)
            files += 1
            total_bytes += len(data)

    walk(src_dir, dst_dir, "")
    return files, total_bytes


def build_variant(skill_key, out_dir):
    # Invoke the existing CLI so the source of the variant stays package_skillhub.py.
    env = dict(os.environ)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    cmd = [sys.executable, PACKAGE_SKILLHUB, "--skill", skill_key, "--out", out_dir]
    try:
        result = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            encoding="utf-8",
            errors="replace",
            env=env,
        )
    except OSError as exc:
        raise SyncError("cannot run package_skillhub.py: " + str(exc))
    if result.returncode != 0:
        lines = [line for line in (result.stderr or result.stdout or "").splitlines() if line.strip()]
        detail = _short_detail(lines[-1]) if lines else "exit code %d" % result.returncode
        raise SyncError("package_skillhub.py --skill " + skill_key + " failed: " + detail)
    summary = {}
    for line in result.stdout.splitlines():
        for field in ("slug", "version", "files", "self_test", "zip sha256"):
            prefix = field + ": "
            if line.startswith(prefix):
                summary[field] = line[len(prefix) :]
    return summary


def validate_staging(root, spec, distribution):
    root = os.path.abspath(root)
    slug = spec["slug"]
    if os.path.basename(root) != slug:
        raise SyncError(
            "staging directory name does not match slug "
            + slug
            + ": "
            + os.path.basename(root)
        )
    if not os.path.isdir(root):
        raise SyncError("staging directory is missing: " + root)

    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames) + sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if _is_forbidden_name(name):
                raise SyncError("staging contains forbidden entry: " + rel)
            try:
                entry_stat = os.lstat(full)
            except OSError:
                raise SyncError("cannot inspect staging entry: " + rel)
            if _is_link_or_reparse(full, entry_stat):
                raise SyncError("staging contains symlink/junction: " + rel)

    files = package_skillhub.list_package_files(root)
    file_set = set(files)
    for required in REQUIRED_FILES:
        if required not in file_set:
            raise SyncError("staging is missing " + required)

    version = spec["version"]
    dist_meta = package_skillhub.metadata_for(distribution, spec["key"])
    if dist_meta.get("slug") != slug or dist_meta.get("version") != version:
        raise SyncError("skill-distribution.json is inconsistent for " + spec["key"])

    raw_version = package_skillhub.read_bytes(
        os.path.join(root, "VERSION"), "staging VERSION"
    )
    if raw_version != (version + "\n").encode("utf-8"):
        raise SyncError("staging VERSION does not match " + version)

    skill_text = package_skillhub.read_text(
        os.path.join(root, "SKILL.md"), "staging SKILL.md"
    )
    manifest = package_skillhub.load_capabilities()
    package_skillhub.validate_skillhub_skill_md(
        spec["key"], skill_text, spec["meta"], version, manifest
    )
    fields = package_skillhub.parse_frontmatter_fields(skill_text)
    if fields.get("slug") != slug:
        raise SyncError("SKILL.md slug does not match repository name " + slug)
    if fields.get("version") != version:
        raise SyncError("SKILL.md version does not match VERSION " + version)
    support_list = package_skillhub.render_capability_list(spec["key"], manifest)
    if support_list not in skill_text:
        raise SyncError("SKILL.md capability list differs from skill-capabilities.json")

    compliance = package_skillhub.validate_skillhub_tree(
        root,
        skill_key=spec["key"],
        meta=dist_meta,
        manifest=manifest,
        version=version,
    )
    sums_entries = package_skillhub.verify_sha256sums(root)
    package_skillhub.verify_markdown_links(root)
    return {
        "files": len(files),
        "bytes": compliance["bytes"],
        "sha256sums_entries": sums_entries,
    }


def summarize_tree(root):
    files = package_skillhub.list_package_files(root)
    total_bytes = 0
    lines = []
    for rel in files:
        path = os.path.join(root, *rel.split("/"))
        with open(path, "rb") as handle:
            data = handle.read()
        total_bytes += len(data)
        lines.append(hashlib.sha256(data).hexdigest() + "  " + rel)
    content_sha256 = hashlib.sha256(("\n".join(lines) + "\n").encode("utf-8")).hexdigest()
    return {
        "files": len(files),
        "bytes": total_bytes,
        "content_sha256": content_sha256,
    }


def format_summary(spec, stats, info):
    return (
        "%s %s: %d files, %d bytes, content_sha256 %s, SHA256SUMS ok (%d entries)"
        % (
            spec["slug"],
            spec["version"],
            stats["files"],
            stats["bytes"],
            stats["content_sha256"],
            info["sha256sums_entries"],
        )
    )


def guard_output_dir(stage_dir):
    abs_dir = os.path.abspath(stage_dir)
    if abs_dir == REPO_ROOT or abs_dir.startswith(REPO_ROOT + os.sep):
        raise SyncError("stage dir must be outside the main repository: " + abs_dir)
    real_dir = os.path.realpath(abs_dir)
    real_root = os.path.realpath(REPO_ROOT)
    if real_dir == real_root or real_dir.startswith(real_root + os.sep):
        raise SyncError("stage dir must be outside the main repository: " + abs_dir)
    if os.path.dirname(abs_dir) == abs_dir:
        raise SyncError("refusing to use a filesystem root as stage dir")
    if abs_dir == os.path.abspath(os.path.expanduser("~")):
        raise SyncError("refusing to use the home directory as stage dir")
    if os.path.exists(abs_dir) and not os.path.isdir(abs_dir):
        raise SyncError("stage dir exists and is not a directory: " + abs_dir)


def run_check(specs, distribution):
    work_dir = tempfile.mkdtemp(prefix="rstar-skill-repos-check-")
    try:
        lines = []
        for spec in specs:
            variant_dir = os.path.join(work_dir, spec["key"] + "-skillhub")
            build_variant(spec["key"], variant_dir)
            target = os.path.join(work_dir, "stage", spec["slug"])
            copy_tree_checked(variant_dir, target)
            info = validate_staging(target, spec, distribution)
            stats = summarize_tree(target)
            lines.append(format_summary(spec, stats, info))
        lines.append("check: ok")
        return lines
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)


def _remove_path(path):
    if not os.path.lexists(path):
        return

    def on_rm_error(func, failed_path, exc_info):
        try:
            os.chmod(failed_path, stat.S_IWRITE | stat.S_IREAD)
            func(failed_path)
        except OSError:
            raise

    if os.path.isdir(path) and not os.path.islink(path):
        shutil.rmtree(path, onerror=on_rm_error)
    else:
        try:
            os.remove(path)
        except PermissionError:
            os.chmod(path, stat.S_IWRITE | stat.S_IREAD)
            os.remove(path)


def run_stage_dir(stage_dir, specs, distribution):
    stage_dir = os.path.abspath(stage_dir)
    guard_output_dir(stage_dir)
    os.makedirs(stage_dir, exist_ok=True)
    work_dir = tempfile.mkdtemp(prefix="rstar-skill-repos-build-")
    lines = []
    try:
        for spec in specs:
            variant_dir = os.path.join(work_dir, spec["key"] + "-skillhub")
            build_variant(spec["key"], variant_dir)
            new_dir = tempfile.mkdtemp(prefix=".new-" + spec["slug"] + "-", dir=stage_dir)
            final_dir = os.path.join(stage_dir, spec["slug"])
            backup = None
            installed = False
            try:
                copy_tree_checked(variant_dir, new_dir)
                if os.path.lexists(final_dir):
                    entry_stat = os.lstat(final_dir)
                    if not stat.S_ISDIR(entry_stat.st_mode) or _is_link_or_reparse(
                        final_dir, entry_stat
                    ):
                        raise SyncError(
                            "refusing to replace non-directory staging target: " + final_dir
                        )
                    backup = os.path.join(stage_dir, ".prev-" + spec["slug"])
                    _remove_path(backup)
                    os.rename(final_dir, backup)
                os.rename(new_dir, final_dir)
                new_dir = None
                installed = True
                info = validate_staging(final_dir, spec, distribution)
                stats = summarize_tree(final_dir)
            except BaseException:
                if new_dir is not None:
                    _remove_path(new_dir)
                if installed and os.path.lexists(final_dir):
                    _remove_path(final_dir)
                if backup is not None and os.path.isdir(backup):
                    os.rename(backup, final_dir)
                raise
            if backup is not None:
                _remove_path(backup)
            lines.append(format_summary(spec, stats, info))
        lines.append("stage: ok (" + stage_dir + ")")
        return lines
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)


def git_env():
    env = dict(os.environ)
    # Fail instead of blocking on an interactive credential prompt.
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GCM_INTERACTIVE"] = "never"
    return env


def run_git(args, cwd=None, check=True, label=None):
    try:
        result = subprocess.run(
            ["git"] + list(args),
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            encoding="utf-8",
            errors="replace",
            env=git_env(),
        )
    except OSError as exc:
        raise SyncError("git is not available: " + str(exc))
    if check and result.returncode != 0:
        prefix = label or ("git " + (args[0] if args else ""))
        raise SyncError(prefix + " failed: " + _short_detail(result.stderr))
    return result


def rev_parse(repo_dir, ref):
    result = run_git(["rev-parse", "--verify", ref], cwd=repo_dir)
    value = result.stdout.strip()
    if not value:
        raise SyncError("git rev-parse returned nothing for " + ref)
    return value


def collect_source_info():
    head = rev_parse(REPO_ROOT, "HEAD")
    branch = run_git(
        ["rev-parse", "--abbrev-ref", "HEAD"], cwd=REPO_ROOT
    ).stdout.strip()
    main_rev = ""
    for ref in ("refs/remotes/origin/main", "refs/heads/main"):
        result = run_git(
            ["rev-parse", "--verify", "--quiet", ref], cwd=REPO_ROOT, check=False
        )
        if result.returncode == 0 and result.stdout.strip():
            main_rev = result.stdout.strip()
            break
    identity = ""
    origin = run_git(["remote", "get-url", "origin"], cwd=REPO_ROOT, check=False)
    if origin.returncode == 0 and origin.stdout.strip():
        identity = parse_github_repo(origin.stdout.strip())
    status = run_git(
        ["status", "--porcelain", "--"] + list(SOURCE_PATHSPECS),
        cwd=REPO_ROOT,
        check=False,
    )
    return {
        "head": head,
        "short": head[:12],
        "branch": branch,
        "main": main_rev,
        "repo": identity,
        "dirty": bool(status.stdout.strip()),
    }


def commit_message(spec, source):
    subject = "sync(%s): %s from %s@%s" % (
        spec["slug"],
        spec["version"],
        source["repo"] or "source",
        source["short"],
    )
    body = "\n".join(
        [
            "source-repo: " + (source["repo"] or "unknown"),
            "source-branch: " + source["branch"],
            "source-commit: " + source["head"],
            "source-main: " + (source["main"] or "unknown"),
            "skill-version: " + spec["version"],
        ]
        + (["source-dirty: true"] if source["dirty"] else [])
    )
    return subject, body


def current_branch(clone_dir):
    result = run_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"], cwd=clone_dir, check=False
    )
    if result.returncode == 0 and result.stdout.strip():
        return result.stdout.strip()
    fallback = run_git(
        ["rev-parse", "--abbrev-ref", "HEAD"], cwd=clone_dir, check=False
    )
    if fallback.returncode == 0 and fallback.stdout.strip() != "HEAD":
        return fallback.stdout.strip()
    return ""


def check_clean_main(clone_dir, url, allow_empty=False):
    branch = current_branch(clone_dir)
    if branch != "main":
        raise SyncError(
            url + ": checked-out branch is not main (" + (branch or "detached") + ")"
        )
    status = run_git(
        ["status", "--porcelain", "--untracked-files=all"], cwd=clone_dir
    ).stdout
    if status.strip():
        raise SyncError(url + ": target working tree is not clean")
    head_result = run_git(
        ["rev-parse", "--verify", "--quiet", "HEAD"], cwd=clone_dir, check=False
    )
    head = head_result.stdout.strip() if head_result.returncode == 0 else ""
    if not head:
        if allow_empty:
            return
        raise SyncError(url + ": target main branch has no commits")
    origin_result = run_git(
        ["rev-parse", "--verify", "--quiet", "origin/main"], cwd=clone_dir, check=False
    )
    origin_main = origin_result.stdout.strip() if origin_result.returncode == 0 else ""
    if origin_main != head:
        raise SyncError(url + ": local main is not at origin/main")


def prepare_clone(url, clone_dir):
    # Returns True when the target is an empty repository waiting for its first push.
    result = run_git(
        ["clone", "--quiet", "--single-branch", "--branch", "main", url, clone_dir],
        check=False,
    )
    if result.returncode == 0:
        check_clean_main(clone_dir, url)
        return False

    probe = run_git(["ls-remote", "--heads", url], check=False)
    if probe.returncode != 0:
        raise SyncError(
            "cannot access "
            + url
            + " (repository missing or access denied): "
            + _short_detail(probe.stderr)
        )
    heads = sorted(
        line.split("\t", 1)[1].strip()
        for line in probe.stdout.splitlines()
        if "\t" in line
    )
    if heads:
        if "refs/heads/main" in heads:
            raise SyncError(
                "cannot clone main branch of "
                + url
                + ": "
                + _short_detail(result.stderr)
            )
        raise SyncError(
            "target repository exists but has no main branch ("
            + ", ".join(heads)
            + "): "
            + url
        )

    _remove_path(clone_dir)
    run_git(["init", "--quiet", clone_dir], label="git init for " + url)
    run_git(
        ["symbolic-ref", "HEAD", "refs/heads/main"],
        cwd=clone_dir,
        label="git symbolic-ref for " + url,
    )
    run_git(
        ["remote", "add", "origin", url],
        cwd=clone_dir,
        label="git remote add for " + url,
    )
    check_clean_main(clone_dir, url, allow_empty=True)
    return True


def replace_worktree(clone_dir, staged_dir):
    for name in sorted(os.listdir(clone_dir)):
        if name == ".git":
            continue
        _remove_path(os.path.join(clone_dir, name))
    copy_tree_checked(staged_dir, clone_dir)


def repo_url(owner, slug, protocol="ssh"):
    if protocol == "ssh":
        return "git@" + GITHUB_HOST + ":" + owner + "/" + slug + ".git"
    if protocol == "https":
        return "https://" + GITHUB_HOST + "/" + owner + "/" + slug + ".git"
    raise SyncError("unsupported git protocol: " + str(protocol))


def run_push(owner, specs, distribution, protocol="ssh"):
    if OWNER_RE.match(owner) is None:
        raise SyncError("owner must be a valid GitHub owner name: " + owner)
    source = collect_source_info()
    work_dir = tempfile.mkdtemp(prefix="rstar-skill-repos-push-")
    try:
        clones = {}
        for spec in specs:
            url = repo_url(owner, spec["slug"], protocol)
            clone_dir = os.path.join(work_dir, "clone-" + spec["slug"])
            empty = prepare_clone(url, clone_dir)
            clones[spec["slug"]] = (clone_dir, url, empty)

        stage_root = os.path.join(work_dir, "stage")
        for spec in specs:
            variant_dir = os.path.join(work_dir, spec["key"] + "-skillhub")
            build_variant(spec["key"], variant_dir)
            target = os.path.join(stage_root, spec["slug"])
            copy_tree_checked(variant_dir, target)
            validate_staging(target, spec, distribution)

        prepared = []
        lines = []
        for spec in specs:
            clone_dir, url, empty = clones[spec["slug"]]
            staged_dir = os.path.join(stage_root, spec["slug"])
            base_rev = None if empty else rev_parse(clone_dir, "HEAD")
            replace_worktree(clone_dir, staged_dir)
            run_git(["add", "-A"], cwd=clone_dir)
            status = run_git(["status", "--porcelain"], cwd=clone_dir).stdout
            if not status.strip():
                lines.append(
                    spec["slug"]
                    + " "
                    + spec["version"]
                    + ": already up to date, nothing to push"
                )
                continue
            subject, body = commit_message(spec, source)
            run_git(
                ["commit", "-m", subject, "-m", body],
                cwd=clone_dir,
                label="git commit for " + spec["slug"],
            )
            if not empty:
                run_git(
                    ["fetch", "--quiet", "origin", "main"],
                    cwd=clone_dir,
                    label="git fetch for " + spec["slug"],
                )
                remote_rev = rev_parse(clone_dir, "origin/main")
                if remote_rev != base_rev:
                    raise SyncError(
                        spec["slug"]
                        + ": remote main moved since clone; refusing to push"
                    )
                ancestor = run_git(
                    ["merge-base", "--is-ancestor", "origin/main", "HEAD"],
                    cwd=clone_dir,
                    check=False,
                )
                if ancestor.returncode != 0:
                    raise SyncError(
                        spec["slug"] + ": push would not be a fast-forward; refusing"
                    )
            prepared.append(
                (spec, clone_dir, url, rev_parse(clone_dir, "HEAD"), subject, empty)
            )

        for spec, clone_dir, url, head_rev, subject, empty in prepared:
            result = run_git(
                ["push", "origin", "HEAD:refs/heads/main"],
                cwd=clone_dir,
                check=False,
            )
            if result.returncode != 0:
                raise SyncError(
                    "git push failed for "
                    + spec["slug"]
                    + ": "
                    + _short_detail(result.stderr)
                )
            lines.append(
                "pushed "
                + url
                + " main"
                + (" (first push)" if empty else "")
                + " -> "
                + head_rev[:12]
                + " ("
                + subject
                + ")"
            )
        lines.append("push: ok")
        return lines
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="sync_skill_repos.py",
        description=(
            "Build and validate the standalone flat GitHub repositories for the "
            "two Rstar skills, or push them to GitHub."
        ),
    )
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument(
        "--check",
        action="store_true",
        help="build and validate both stagings in a temp dir, then clean up",
    )
    group.add_argument(
        "--stage-dir",
        metavar="DIR",
        help="write the validated flat repo staging to DIR/<slug>/ (outside the main repo)",
    )
    group.add_argument(
        "--push",
        metavar="OWNER",
        help=(
            "sync and push both GitHub repositories under OWNER (normal push, no force; "
            "supports empty repositories and existing clean main branches)"
        ),
    )
    parser.add_argument(
        "--protocol",
        choices=("ssh", "https"),
        default="ssh",
        help=(
            "transport for --push: ssh uses git@github.com:<owner>/<slug>.git and honors "
            "url.<base>.insteadOf (default); https uses https://github.com/<owner>/<slug>.git"
        ),
    )
    return parser.parse_args(argv)


def main(argv):
    args = parse_args(argv)
    try:
        distribution, specs = load_skill_specs()
        if not args.push and args.protocol != "ssh":
            raise SyncError("--protocol only applies to --push")
        if args.check:
            lines = run_check(specs, distribution)
        elif args.stage_dir is not None:
            lines = run_stage_dir(args.stage_dir, specs, distribution)
        else:
            lines = run_push(args.push, specs, distribution, args.protocol)
    except SyncError as exc:
        sys.stderr.write("error: " + _short_detail(str(exc), limit=1200) + "\n")
        return 1
    except package_skillhub.SkillHubError as exc:
        sys.stderr.write("error: " + _short_detail(str(exc), limit=1200) + "\n")
        return 1
    except OSError as exc:
        sys.stderr.write("error: " + _short_detail(str(exc), limit=1200) + "\n")
        return 2
    for line in lines:
        sys.stdout.write(sanitize(line) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
