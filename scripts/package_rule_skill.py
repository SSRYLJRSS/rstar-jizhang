#!/usr/bin/env python3
# Package the Rstar rule-author skill as a self-contained zip (stdlib only).
# Copies the frozen spec md/sha bytes verbatim, rewrites only repo doc links in
# copied markdown, generates references/SOURCES.md and SHA256SUMS, and verifies
# sha256(rule-pack-v1.md) against rule-pack-v1.sha256 before packaging.

import hashlib
import os
import shutil
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPT_DIR)
SKILL_SRC = os.path.join(REPO_ROOT, "skills", "rstar-rule-author")
DOCS_RULES = os.path.join(REPO_ROOT, "docs", "rules")
SCRIPT_SRC_REL = "skills/rstar-rule-author/scripts"

sys.path.insert(0, os.path.join(SKILL_SRC, "scripts"))
from rule_common import verify_spec_sha  # noqa: E402

TOP_NAME = "rstar-rule-author"
DEFAULT_OUT = os.path.join("dist", "rstar-rule-author-skill-v1.zip")
ZIP_DATE = (2020, 1, 1, 0, 0, 0)


class PackageError(Exception):
    pass


def read_bytes(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise PackageError("required input file is missing or unreadable")


def write_bytes(path, data):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "wb") as handle:
        handle.write(data)


def rewrite_links(text, package_rel_dir):
    """Rewrite repo docs/rules links to package-local relative links."""
    out = []
    index = 0
    while True:
        pos = text.find("](../../", index)
        if pos < 0:
            out.append(text[index:])
            break
        close = text.find(")", pos + 1)
        if close < 0:
            raise PackageError("unterminated markdown link in skill docs")
        target_full = text[pos + 2 : close]
        # Only rewrite links aimed at docs/rules/ (../../docs/rules/ or ../../../docs/rules/).
        if not (
            target_full.startswith("../../docs/rules/")
            or target_full.startswith("../../../docs/rules/")
        ):
            out.append(text[index : close + 1])
            index = close + 1
            continue
        if target_full.startswith("../../../docs/rules/"):
            rest = target_full[len("../../../docs/rules/") :]
        else:
            rest = target_full[len("../../docs/rules/") :]
        fragment = ""
        if "#" in rest:
            rest, frag = rest.split("#", 1)
            fragment = "#" + frag
        if rest in ("rule-pack-v1.md", "rule-pack-v1.sha256"):
            prefix = "" if package_rel_dir == "references" else "references/"
            new_target = prefix + rest + fragment
        elif rest.startswith("examples/"):
            prefix = "" if package_rel_dir == "" else "../"
            new_target = prefix + rest + fragment
        elif rest.startswith("test-vectors/"):
            prefix = "" if package_rel_dir == "" else "../"
            new_target = prefix + rest + fragment
        else:
            raise PackageError(
                "unsupported docs/rules link target in skill markdown: " + rest
            )
        out.append(text[index:pos])
        out.append("](" + new_target + ")")
        index = close + 1
    return "".join(out)


def copy_tree_files(src_dir, dst_dir, transform=None, skip_names=()):
    if not os.path.isdir(src_dir):
        raise PackageError("required source directory is missing")
    names = sorted(os.listdir(src_dir))
    copied = 0
    for name in names:
        if name in skip_names or name == "__pycache__":
            continue
        src = os.path.join(src_dir, name)
        if not os.path.isfile(src):
            continue
        if name.endswith(".pyc"):
            continue
        dst = os.path.join(dst_dir, name)
        if not os.path.isdir(dst_dir):
            os.makedirs(dst_dir)
        data = read_bytes(src)
        if transform is not None and name.endswith(".md"):
            text = data.decode("utf-8")
            data = transform(text, name).encode("utf-8")
        write_bytes(dst, data)
        copied += 1
    return copied


def load_version():
    data = read_bytes(os.path.join(SKILL_SRC, "VERSION"))
    try:
        text = data.decode("utf-8").strip()
    except UnicodeDecodeError:
        raise PackageError("VERSION is not valid UTF-8")
    if not text or text.split(".")[0] != "1":
        raise PackageError("VERSION major must be 1 for the v1 skill package")
    return text, data


def build_package(stage_root):
    root = os.path.join(stage_root, TOP_NAME)
    os.makedirs(root)

    # Skill source files.
    _version, version_bytes = load_version()
    write_bytes(os.path.join(root, "VERSION"), version_bytes)

    skill_md = read_bytes(os.path.join(SKILL_SRC, "SKILL.md")).decode("utf-8")
    skill_md = rewrite_links(skill_md, "")
    write_bytes(os.path.join(root, "SKILL.md"), skill_md.encode("utf-8"))

    refs_src = os.path.join(SKILL_SRC, "references")
    refs_dst = os.path.join(root, "references")
    copy_tree_files(
        refs_src,
        refs_dst,
        transform=lambda text, _name: rewrite_links(text, "references"),
    )

    copy_tree_files(os.path.join(SKILL_SRC, "templates"), os.path.join(root, "templates"))
    copy_tree_files(os.path.join(SKILL_SRC, "scripts"), os.path.join(root, "scripts"))

    # Frozen spec md and sha file: byte-for-byte copy, no header injection.
    md_bytes = read_bytes(os.path.join(DOCS_RULES, "rule-pack-v1.md"))
    sha_bytes = read_bytes(os.path.join(DOCS_RULES, "rule-pack-v1.sha256"))
    try:
        sha_text = sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError("rule-pack-v1.sha256 is not valid UTF-8")
    digest = verify_spec_sha(md_bytes, sha_text)
    if digest is None:
        raise PackageError("rule-pack-v1.md SHA-256 does not match rule-pack-v1.sha256")
    write_bytes(os.path.join(root, "references", "rule-pack-v1.md"), md_bytes)
    write_bytes(os.path.join(root, "references", "rule-pack-v1.sha256"), sha_bytes)

    copy_tree_files(os.path.join(DOCS_RULES, "examples"), os.path.join(root, "examples"))
    copy_tree_files(
        os.path.join(DOCS_RULES, "test-vectors"), os.path.join(root, "test-vectors")
    )

    sources = []
    sources.append("# 来源与校验和（SOURCES）")
    sources.append("")
    sources.append("本文件由仓库 `scripts/package_rule_skill.py` 生成；不修改任何规范或示例字节。")
    sources.append("")
    sources.append("- `references/rule-pack-v1.md` ← `docs/rules/rule-pack-v1.md`（逐字节原样复制，无头注）")
    sources.append(
        "- `references/rule-pack-v1.sha256` ← `docs/rules/rule-pack-v1.sha256`（逐字节原样复制；"
        "校验和文件名 `rule-pack-v1.md`，SHA-256 `" + digest + "`）"
    )
    sources.append("- `examples/` ← `docs/rules/examples/`（逐字节复制）")
    sources.append("- `test-vectors/` ← `docs/rules/test-vectors/`（逐字节复制）")
    sources.append("- `scripts/` ← `skills/rstar-rule-author/scripts/`（逐字节复制，唯一实现）")
    sources.append("- `templates/` ← `skills/rstar-rule-author/templates/`（逐字节复制）")
    sources.append("- `references/` 教程等 ← `skills/rstar-rule-author/references/`（仅改写指向 `docs/rules/` 的链接为包内本地相对路径）")
    sources.append("- `SKILL.md` ← `skills/rstar-rule-author/SKILL.md`（仅改写指向 `docs/rules/` 的链接为包内本地相对路径）")
    sources.append("- `VERSION` ← `skills/rstar-rule-author/VERSION`")
    sources.append("")
    sources.append(
        "`SHA256SUMS` 覆盖包内除自身外的全部文件（路径相对 `rstar-rule-author/` 根目录，格式为 `<sha256>  <path>`）；"
        "在包根目录运行 `sha256sum -c SHA256SUMS` 校验。"
    )
    sources.append("")
    write_bytes(
        os.path.join(root, "references", "SOURCES.md"),
        "\n".join(sources).encode("utf-8"),
    )

    all_files = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for filename in filenames:
            full = os.path.join(dirpath, filename)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            all_files.append(rel)
    all_files.sort()

    sums = []
    for rel in all_files:
        if rel == "SHA256SUMS":
            continue
        data = read_bytes(os.path.join(root, *rel.split("/")))
        sums.append(hashlib.sha256(data).hexdigest() + "  " + rel)
    write_bytes(os.path.join(root, "SHA256SUMS"), ("\n".join(sums) + "\n").encode("utf-8"))

    return root, digest, len(all_files) + 1


def write_zip(root, zip_path):
    entries = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for filename in filenames:
            full = os.path.join(dirpath, filename)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            entries.append((rel, full))
    entries.sort(key=lambda item: item[0])
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for rel, full in entries:
            data = read_bytes(full)
            info = zipfile.ZipInfo(TOP_NAME + "/" + rel, date_time=ZIP_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    with open(zip_path, "rb") as handle:
        zip_bytes = handle.read()
    return hashlib.sha256(zip_bytes).hexdigest()


def parse_args(argv):
    out = None
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--out":
            if out is not None or index + 1 >= len(argv):
                return None, "invalid --out option"
            out = argv[index + 1]
            index += 2
        elif arg.startswith("-"):
            return None, "unknown option"
        else:
            return None, "unexpected positional argument"
    return out, None


def main(argv):
    out_arg, usage_error = parse_args(argv)
    if usage_error is not None:
        sys.stderr.write("error: " + usage_error + "\n")
        sys.stderr.write("usage: package_rule_skill.py [--out <zip>]\n")
        return 2
    if out_arg is None:
        out_path = os.path.join(REPO_ROOT, DEFAULT_OUT)
    elif os.path.isabs(out_arg):
        out_path = out_arg
    else:
        out_path = os.path.abspath(out_arg)

    try:
        stage = tempfile.mkdtemp(prefix="rstar-rule-skill-")
    except OSError:
        sys.stderr.write("error: cannot create temporary directory\n")
        return 2
    try:
        try:
            root, digest, file_count = build_package(stage)
            tmp_zip = os.path.join(stage, "package.zip")
            zip_digest = write_zip(root, tmp_zip)
        except PackageError as exc:
            sys.stderr.write("error: " + str(exc) + "\n")
            return 1
        except OSError:
            sys.stderr.write("error: cannot stage package files\n")
            return 2
        try:
            parent = os.path.dirname(out_path)
            if parent and not os.path.isdir(parent):
                os.makedirs(parent)
            shutil.copyfile(tmp_zip, out_path)
        except OSError:
            sys.stderr.write("error: cannot write output zip\n")
            return 2
        sys.stdout.write("rule-pack-v1.md sha256: " + digest + "\n")
        sys.stdout.write("files: %d\n" % file_count)
        sys.stdout.write("zip sha256: " + zip_digest + "\n")
        if out_arg is None:
            sys.stdout.write("wrote: " + DEFAULT_OUT.replace(os.sep, "/") + "\n")
        return 0
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
