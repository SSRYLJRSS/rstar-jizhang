#!/usr/bin/env python3
"""Package the doc-only Rstar ledger-converter skill as a deterministic ZIP."""

import hashlib
import os
import re
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPT_DIR)
SKILL_SRC = os.path.join(REPO_ROOT, "skills", "rstar-ledger-converter")
TOP_NAME = "rstar-ledger-converter"
SEMVER_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")

if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
import package_skillhub  # noqa: E402


class PackageError(Exception):
    pass


def read_bytes(path, label):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise PackageError(label + " is missing or unreadable")


def write_bytes(path, data):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "wb") as handle:
        handle.write(data)


def load_version():
    data = read_bytes(os.path.join(SKILL_SRC, "VERSION"), "VERSION")
    try:
        text = data.decode("utf-8").strip()
    except UnicodeDecodeError:
        raise PackageError("VERSION is not valid UTF-8")
    if not text or not SEMVER_RE.match(text):
        raise PackageError("VERSION must be SemVer MAJOR.MINOR.PATCH")
    return text, data


def default_out_rel(version=None):
    if version is None:
        version, _version_bytes = load_version()
    return os.path.join("dist", TOP_NAME + "-skill-" + version + ".zip")


def verify_source_shape():
    expected = {
        "VERSION",
        "SKILL.source.md",
        "references/format-spec.md",
    }
    actual = set()
    for dirpath, dirnames, filenames in os.walk(SKILL_SRC):
        dirnames.sort()
        for filename in sorted(filenames):
            full = os.path.join(dirpath, filename)
            actual.add(os.path.relpath(full, SKILL_SRC).replace(os.sep, "/"))
    if actual != expected:
        missing = sorted(expected - actual)
        extra = sorted(actual - expected)
        raise PackageError(
            "doc-only skill source must contain exactly three files"
            + ("; missing=" + ",".join(missing) if missing else "")
            + ("; extra=" + ",".join(extra) if extra else "")
        )


def build_package(stage_root):
    verify_source_shape()
    root = os.path.join(stage_root, TOP_NAME)
    os.makedirs(root)

    version, version_bytes = load_version()
    write_bytes(os.path.join(root, "VERSION"), version_bytes)

    try:
        skill_source = read_bytes(
            os.path.join(SKILL_SRC, "SKILL.source.md"), "SKILL.source.md"
        ).decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError("SKILL.source.md is not valid UTF-8")
    skill_output = package_skillhub.rewrite_source_skill_links(
        skill_source, "SKILL.md"
    )
    write_bytes(os.path.join(root, "SKILL.md"), skill_output.encode("utf-8"))

    write_bytes(
        os.path.join(root, "LICENSE"),
        read_bytes(os.path.join(REPO_ROOT, "LICENSE"), "repository LICENSE"),
    )

    try:
        quickstart_text = read_bytes(
            os.path.join(REPO_ROOT, "docs", "skills", "quick-start.md"),
            "docs/skills/quick-start.md",
        ).decode("utf-8")
        quickstart_text = package_skillhub.adapt_quickstart(
            quickstart_text, "ledger-converter"
        )
    except (UnicodeDecodeError, package_skillhub.SkillHubError) as exc:
        raise PackageError(str(exc))
    write_bytes(
        os.path.join(root, "QUICKSTART.md"), quickstart_text.encode("utf-8")
    )

    readme = (
        "# rstar-ledger-converter\n\n"
        "R星账单转换 Skill（版本 " + version + "）。\n\n"
        "本包是纯文本格式文档，不含脚本、示例、模板、测试向量或校验器。"
        "转换时由用户本机的 Agent 使用自身工具完成，原文件只读。\n\n"
        "- 工作流程：[SKILL.md](SKILL.md)\n"
        "- 格式规范：[references/format-spec.md](references/format-spec.md)\n"
        "- 快速上手：[QUICKSTART.md](QUICKSTART.md)\n"
        "- 来源说明：[references/SOURCES.md](references/SOURCES.md)\n"
        "- 文件校验：[SHA256SUMS](SHA256SUMS)\n\n"
        "真实账单只在本机处理，不要上传到云端模型、对话、示例或提交。"
    )
    write_bytes(os.path.join(root, "README.md"), readme.encode("utf-8"))

    try:
        format_spec = read_bytes(
            os.path.join(SKILL_SRC, "references", "format-spec.md"),
            "references/format-spec.md",
        ).decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError("references/format-spec.md is not valid UTF-8")
    format_spec = package_skillhub.rewrite_source_skill_links(
        format_spec, "references/format-spec.md"
    )
    write_bytes(
        os.path.join(root, "references", "format-spec.md"),
        format_spec.encode("utf-8"),
    )

    sources = "\n".join(
        [
            "# 来源与许可（SOURCES）",
            "",
            "本包由仓库 `scripts/package_import_skill.py` 从以下源文件确定性生成：",
            "",
            "- `SKILL.md` ← 主仓 `skills/rstar-ledger-converter/` 的 Skill 正文源文件（按包内路径改写相对链接）",
            "- `references/format-spec.md` ← `skills/rstar-ledger-converter/references/format-spec.md`",
            "- `VERSION` ← `skills/rstar-ledger-converter/VERSION`",
            "- `QUICKSTART.md` ← `docs/skills/quick-start.md`（按包内路径或仓库地址改写相对链接）",
            "- `LICENSE` ← 仓库根 `LICENSE`（逐字节原样复制，MITNC-1.0）",
            "- `README.md` ← 打包器生成的纯文档导航",
            "",
            "格式语义以仓库冻结规范 `docs/import/standard-ledger-v1.md`、"
            "`standard-ledger-v2.md`、`ledger-package-v1.md`、"
            "`rstar-account-init-v1.md` 与 Rust 导入实现为准；本包只携带便于 Agent 阅读的精简说明。",
            "",
            "`SHA256SUMS` 覆盖包内除自身外的全部文件（格式 `<sha256>  <path>`）；"
            "可在包根运行 `sha256sum -c SHA256SUMS` 校验。",
            "",
        ]
    )
    write_bytes(
        os.path.join(root, "references", "SOURCES.md"),
        sources.encode("utf-8"),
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
        data = read_bytes(os.path.join(root, *rel.split("/")), rel)
        sums.append(hashlib.sha256(data).hexdigest() + "  " + rel)
    write_bytes(
        os.path.join(root, "SHA256SUMS"),
        ("\n".join(sums) + "\n").encode("utf-8"),
    )

    try:
        package_skillhub.validate_skillhub_tree(root, require_frontmatter=False)
    except package_skillhub.SkillHubError as exc:
        raise PackageError(str(exc))
    return root, version, len(all_files) + 1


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
        sys.stderr.write("usage: package_import_skill.py [--out <zip>]\n")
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
        stage = tempfile.mkdtemp(prefix="rstar-import-skill-")
    except OSError:
        sys.stderr.write("error: cannot create temporary directory\n")
        return 2
    try:
        try:
            root, version, file_count = build_package(stage)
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
        sys.stdout.write("version: " + version + "\n")
        sys.stdout.write("files: %d\n" % file_count)
        sys.stdout.write("zip sha256: " + zip_digest + "\n")
        if out_arg is None:
            sys.stdout.write("wrote: " + default_out.replace(os.sep, "/") + "\n")
        return 0
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
