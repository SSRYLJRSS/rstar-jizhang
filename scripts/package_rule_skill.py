#!/usr/bin/env python3
# Package the Rstar rule-author skill as a self-contained zip (stdlib only).
# Copies the frozen v1/v2 spec md/sha bytes verbatim, rewrites only repo doc
# links in copied markdown, generates references/SOURCES.md and SHA256SUMS,
# and verifies each frozen spec against its sha256 file before packaging.
# The repository source SKILL.source.md is written as the package root SKILL.md.

import hashlib
import os
import posixpath
import re
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPT_DIR)
SKILL_SRC = os.path.join(REPO_ROOT, "skills", "rstar-rule-author")
DOCS_RULES = os.path.join(REPO_ROOT, "docs", "rules")
SCRIPT_SRC_REL = "skills/rstar-rule-author/scripts"

if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
import package_skillhub  # noqa: E402

sys.path.insert(0, os.path.join(SKILL_SRC, "scripts"))
from rule_common import verify_spec_sha, verify_spec_sha_named  # noqa: E402

TOP_NAME = "rstar-rule-author"
SEMVER_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")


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


def rewrite_links(text, package_rel_path):
    """Rewrite repo docs/rules links to package-local relative links.

    package_rel_path is the markdown file's path relative to the package root
    (for example "SKILL.md" or "references/sub/guide.md"). Relative targets are
    resolved against that file's actual package directory so nested docs keep
    working after the package layout no longer mirrors the repository.
    """
    package_rel_path = package_rel_path.replace(os.sep, "/")
    package_rel_dir = posixpath.dirname(package_rel_path)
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
        # Only rewrite links aimed at repo-root docs/rules/, regardless of how
        # many "../" segments the source file needs to get there.
        probe = 0
        while target_full[probe : probe + 3] == "../":
            probe += 3
        if probe == 0 or not target_full[probe:].startswith("docs/rules/"):
            out.append(text[index : close + 1])
            index = close + 1
            continue
        rest = target_full[probe + len("docs/rules/") :]
        fragment = ""
        if "#" in rest:
            rest, frag = rest.split("#", 1)
            fragment = "#" + frag
        if rest in ("rule-pack-v1.md", "rule-pack-v1.sha256"):
            dest = "references/" + rest
        elif rest.startswith("v2/"):
            dest = rest
        elif rest.startswith("examples/") or rest.startswith("test-vectors/"):
            dest = rest
        else:
            raise PackageError(
                "unsupported docs/rules link target in skill markdown: " + rest
            )
        new_target = posixpath.relpath(dest, package_rel_dir or ".") + fragment
        out.append(text[index:pos])
        out.append("](" + new_target + ")")
        index = close + 1
    return package_skillhub.rewrite_source_skill_links("".join(out), package_rel_path)


def copy_tree_files(src_dir, dst_dir, transform=None, skip_names=()):
    return package_skillhub.copy_tree_files(
        src_dir,
        dst_dir,
        transform=transform,
        skip_names=skip_names,
        error_cls=PackageError,
    )


def load_version():
    data = read_bytes(os.path.join(SKILL_SRC, "VERSION"))
    try:
        text = data.decode("utf-8").strip()
    except UnicodeDecodeError:
        raise PackageError("VERSION is not valid UTF-8")
    if not text or not SEMVER_RE.match(text):
        raise PackageError("VERSION must be SemVer MAJOR.MINOR.PATCH")
    if text.split(".")[0] not in ("1", "2"):
        raise PackageError("VERSION major must be 1 or 2 for the rule-author skill package")
    return text, data


def default_out_rel(version=None):
    if version is None:
        version, _version_bytes = load_version()
    return os.path.join("dist", TOP_NAME + "-skill-" + version + ".zip")


def build_package(stage_root):
    root = os.path.join(stage_root, TOP_NAME)
    os.makedirs(root)

    # Skill source files.
    version, version_bytes = load_version()
    write_bytes(os.path.join(root, "VERSION"), version_bytes)

    skill_md = read_bytes(os.path.join(SKILL_SRC, "SKILL.source.md")).decode("utf-8")
    skill_md = rewrite_links(skill_md, "SKILL.md")
    write_bytes(os.path.join(root, "SKILL.md"), skill_md.encode("utf-8"))

    write_bytes(os.path.join(root, "LICENSE"), read_bytes(os.path.join(REPO_ROOT, "LICENSE")))
    quickstart_text = read_bytes(
        os.path.join(REPO_ROOT, "docs", "skills", "quick-start.md")
    ).decode("utf-8")
    try:
        quickstart_text = package_skillhub.adapt_quickstart(quickstart_text, "rule-author")
    except package_skillhub.SkillHubError as exc:
        raise PackageError(str(exc))
    write_bytes(os.path.join(root, "QUICKSTART.md"), quickstart_text.encode("utf-8"))
    readme = (
        "# rstar-rule-author\n\n"
        "R星规则作者 Skill（版本 " + version + "）。\n\n"
        "- 快速上手：[QUICKSTART.md](QUICKSTART.md)\n"
        "- Skill 说明：[SKILL.md](SKILL.md)\n"
        "- 来源与校验和：[references/SOURCES.md](references/SOURCES.md)\n"
        "- 文件校验：[SHA256SUMS](SHA256SUMS)\n\n"
        "只用合成数据与测试设备；不要把真实账单、截图、商户、账户或令牌写入规则、示例或对话。\n"
    )
    write_bytes(os.path.join(root, "README.md"), readme.encode("utf-8"))

    refs_src = os.path.join(SKILL_SRC, "references")
    refs_dst = os.path.join(root, "references")
    copy_tree_files(
        refs_src,
        refs_dst,
        transform=lambda text, rel: rewrite_links(text, "references/" + rel),
    )

    copy_tree_files(os.path.join(SKILL_SRC, "templates"), os.path.join(root, "templates"))
    copy_tree_files(os.path.join(SKILL_SRC, "scripts"), os.path.join(root, "scripts"))
    legacy_keystore = os.path.join(
        SKILL_SRC, "fixtures", "android-rstar-skill-lab", "lab-debug.keystore"
    )
    if os.path.lexists(legacy_keystore):
        raise PackageError(
            "generated keystore binary must not be committed or packaged: "
            "fixtures/android-rstar-skill-lab/lab-debug.keystore"
        )
    copy_tree_files(os.path.join(SKILL_SRC, "fixtures"), os.path.join(root, "fixtures"))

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

    # Frozen v2 spec and companion tree: byte-for-byte copies, no header.
    v2_md_bytes = read_bytes(os.path.join(DOCS_RULES, "v2", "rule-pack-v2.md"))
    v2_sha_bytes = read_bytes(os.path.join(DOCS_RULES, "v2", "rule-pack-v2.sha256"))
    try:
        v2_sha_text = v2_sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError("rule-pack-v2.sha256 is not valid UTF-8")
    v2_digest = verify_spec_sha_named(v2_md_bytes, v2_sha_text, "rule-pack-v2.md")
    if v2_digest is None:
        raise PackageError("rule-pack-v2.md SHA-256 does not match rule-pack-v2.sha256")
    write_bytes(os.path.join(root, "v2", "rule-pack-v2.md"), v2_md_bytes)
    write_bytes(os.path.join(root, "v2", "rule-pack-v2.sha256"), v2_sha_bytes)
    copy_tree_files(
        os.path.join(DOCS_RULES, "v2", "examples"),
        os.path.join(root, "v2", "examples"),
    )
    copy_tree_files(
        os.path.join(DOCS_RULES, "v2", "test-vectors"),
        os.path.join(root, "v2", "test-vectors"),
    )
    copy_tree_files(
        os.path.join(DOCS_RULES, "v2", "references"),
        os.path.join(root, "v2", "references"),
    )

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
    sources.append("- `v2/rule-pack-v2.md` ← `docs/rules/v2/rule-pack-v2.md`（逐字节原样复制，无头注）")
    sources.append(
        "- `v2/rule-pack-v2.sha256` ← `docs/rules/v2/rule-pack-v2.sha256`（逐字节原样复制；"
        "校验和文件名 `rule-pack-v2.md`，SHA-256 `" + v2_digest + "`）"
    )
    sources.append("- `v2/examples/`、`v2/test-vectors/`、`v2/references/` ← `docs/rules/v2/`（逐字节复制）")
    sources.append("- `scripts/` ← `skills/rstar-rule-author/scripts/`（逐字节复制，唯一实现）")
    sources.append("- `templates/` ← `skills/rstar-rule-author/templates/`（逐字节复制）")
    sources.append(
        "- `fixtures/` ← `skills/rstar-rule-author/fixtures/`（逐字节复制；含 android-rstar-skill-lab 合成 App 源码/构建说明/场景清单/canonical 规则）"
    )
    sources.append("- `references/` 教程等 ← `skills/rstar-rule-author/references/`（仅改写指向 `docs/rules/` 的链接为包内本地相对路径）")
    sources.append(
        "- `SKILL.md` ← `skills/rstar-rule-author/` 的仓库源 Skill 说明（打包时改名为包内入口 `SKILL.md`；"
        "仅改写指向 `docs/rules/` 的链接为包内本地相对路径）"
    )
    sources.append("- `VERSION` ← `skills/rstar-rule-author/VERSION`")
    sources.append("- `LICENSE` ← 仓库根 `LICENSE`（逐字节原样复制，MITNC-1.0）")
    sources.append("- `QUICKSTART.md` ← `docs/skills/quick-start.md`（仅改写相对链接为包内路径或仓库地址）")
    sources.append("- `README.md`（由打包器生成的包内导航，不复制仓库其他 README）")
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
    try:
        package_skillhub.validate_skillhub_tree(root, require_frontmatter=False)
    except package_skillhub.SkillHubError as exc:
        raise PackageError(str(exc))

    return root, digest, len(all_files) + 1


def write_zip(root, zip_path):
    return package_skillhub.write_deterministic_zip(root, TOP_NAME, zip_path)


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
    try:
        version, _version_bytes = load_version()
    except PackageError as exc:
        sys.stderr.write("error: " + str(exc) + "\n")
        return 1
    default_out = default_out_rel(version)
    if out_arg is None:
        out_path = os.path.join(REPO_ROOT, default_out)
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
            sys.stdout.write("wrote: " + default_out.replace(os.sep, "/") + "\n")
        return 0
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
