#!/usr/bin/env python3
# Package the Rstar ledger-converter skill as a self-contained deterministic zip (stdlib only).
# Copies the frozen/v2 spec md/sha bytes verbatim from docs/import/ (requiring byte-identity
# with skills/rstar-ledger-converter/references/), copies the non-frozen account-init spec
# byte-identically, generates references/SOURCES.md and SHA256SUMS, and verifies spec
# SHA-256 checksums (v1, photo v1, photo v2, v2) before packaging.
# The repository source SKILL.source.md is written as the package root SKILL.md.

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
DOCS_IMPORT = os.path.join(REPO_ROOT, "docs", "import")

if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
import package_skillhub  # noqa: E402

sys.path.insert(0, os.path.join(SKILL_SRC, "scripts"))
from ledger_common import (  # noqa: E402
    LEDGER_PACKAGE_SPEC_FILENAME,
    LEDGER_PACKAGE_SPEC_SHA_FILENAME,
    PHOTO_SPEC_FILENAME,
    PHOTO_SPEC_SHA_FILENAME,
    PHOTO_SPEC_V2_FILENAME,
    PHOTO_SPEC_V2_SHA_FILENAME,
    SPEC_FILENAME,
    SPEC_SHA_FILENAME,
    SPEC_V2_FILENAME,
    SPEC_V2_SHA_FILENAME,
    verify_photo_spec_sha,
    verify_photo_v2_spec_sha,
    verify_ledger_package_spec_sha,
    verify_spec_sha,
    verify_v2_spec_sha,
)
import materialize_examples  # noqa: E402

TOP_NAME = "rstar-ledger-converter"
ACCOUNT_INIT_SPEC_FILENAME = "rstar-account-init-v1.md"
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
    return text, data


def default_out_rel(version=None):
    if version is None:
        version, _version_bytes = load_version()
    return os.path.join("dist", TOP_NAME + "-skill-" + version + ".zip")


def build_package(stage_root):
    root = os.path.join(stage_root, TOP_NAME)
    os.makedirs(root)

    version, version_bytes = load_version()
    write_bytes(os.path.join(root, "VERSION"), version_bytes)
    try:
        skill_source = read_bytes(
            os.path.join(SKILL_SRC, "SKILL.source.md")
        ).decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError("SKILL.source.md is not valid UTF-8")
    skill_output = package_skillhub.rewrite_source_skill_links(
        skill_source, "SKILL.md"
    )
    write_bytes(os.path.join(root, "SKILL.md"), skill_output.encode("utf-8"))

    write_bytes(os.path.join(root, "LICENSE"), read_bytes(os.path.join(REPO_ROOT, "LICENSE")))
    quickstart_text = read_bytes(
        os.path.join(REPO_ROOT, "docs", "skills", "quick-start.md")
    ).decode("utf-8")
    try:
        quickstart_text = package_skillhub.adapt_quickstart(
            quickstart_text, "ledger-converter"
        )
    except package_skillhub.SkillHubError as exc:
        raise PackageError(str(exc))
    write_bytes(os.path.join(root, "QUICKSTART.md"), quickstart_text.encode("utf-8"))
    readme = (
        "# rstar-ledger-converter\n\n"
        "R星账单转换 Skill（版本 " + version + "）。\n\n"
        "- 快速上手：[QUICKSTART.md](QUICKSTART.md)\n"
        "- Skill 说明：[SKILL.md](SKILL.md)\n"
        "- 来源与校验和：[references/SOURCES.md](references/SOURCES.md)\n"
        "- 文件校验：[SHA256SUMS](SHA256SUMS)\n\n"
        "本包脚本只在本地运行、不联网；示例全部为合成数据，不要把真实账单、截图或令牌交给云端模型。\n"
    )
    write_bytes(os.path.join(root, "README.md"), readme.encode("utf-8"))

    copy_tree_files(
        os.path.join(SKILL_SRC, "references"),
        os.path.join(root, "references"),
        transform=lambda text, rel: package_skillhub.rewrite_source_skill_links(
            text, "references/" + rel
        ),
    )
    copy_tree_files(os.path.join(SKILL_SRC, "templates"), os.path.join(root, "templates"))
    for rel in sorted(materialize_examples.BINARY_EXAMPLES):
        if os.path.lexists(os.path.join(SKILL_SRC, "examples", *rel.split("/"))):
            raise PackageError(
                "generated binary example must not be committed or packaged: examples/"
                + rel
                + " (materialize into a temporary directory instead)"
            )
    copy_tree_files(os.path.join(SKILL_SRC, "examples"), os.path.join(root, "examples"))
    copy_tree_files(os.path.join(SKILL_SRC, "test-vectors"), os.path.join(root, "test-vectors"))
    copy_tree_files(os.path.join(SKILL_SRC, "scripts"), os.path.join(root, "scripts"))

    # Verify frozen spec md & sha in docs/import match references/ byte-for-byte (LF only).
    md_bytes = read_bytes(os.path.join(DOCS_IMPORT, SPEC_FILENAME))
    sha_bytes = read_bytes(os.path.join(DOCS_IMPORT, SPEC_SHA_FILENAME))
    ref_md_bytes = read_bytes(os.path.join(SKILL_SRC, "references", SPEC_FILENAME))
    ref_sha_bytes = read_bytes(os.path.join(SKILL_SRC, "references", SPEC_SHA_FILENAME))
    if ref_md_bytes != md_bytes or ref_sha_bytes != sha_bytes:
        raise PackageError("skills/rstar-ledger-converter/references spec copy differs from docs/import")
    try:
        sha_text = sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError(SPEC_SHA_FILENAME + " is not valid UTF-8")
    digest = verify_spec_sha(md_bytes, sha_text)
    if digest is None:
        raise PackageError(SPEC_FILENAME + " SHA-256 verification failed (or CRLF detected)")

    write_bytes(os.path.join(root, "references", SPEC_FILENAME), md_bytes)
    write_bytes(os.path.join(root, "references", SPEC_SHA_FILENAME), sha_bytes)

    photo_md_bytes = read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_FILENAME))
    photo_sha_bytes = read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_SHA_FILENAME))
    photo_ref_md_bytes = read_bytes(os.path.join(SKILL_SRC, "references", PHOTO_SPEC_FILENAME))
    photo_ref_sha_bytes = read_bytes(os.path.join(SKILL_SRC, "references", PHOTO_SPEC_SHA_FILENAME))
    if photo_ref_md_bytes != photo_md_bytes or photo_ref_sha_bytes != photo_sha_bytes:
        raise PackageError("skills/rstar-ledger-converter/references photo spec copy differs from docs/import")
    try:
        photo_sha_text = photo_sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError(PHOTO_SPEC_SHA_FILENAME + " is not valid UTF-8")
    photo_digest = verify_photo_spec_sha(photo_md_bytes, photo_sha_text)
    if photo_digest is None:
        raise PackageError(PHOTO_SPEC_FILENAME + " SHA-256 verification failed (or CRLF detected)")

    write_bytes(os.path.join(root, "references", PHOTO_SPEC_FILENAME), photo_md_bytes)
    write_bytes(os.path.join(root, "references", PHOTO_SPEC_SHA_FILENAME), photo_sha_bytes)

    photo_v2_md_bytes = read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_V2_FILENAME))
    photo_v2_sha_bytes = read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_V2_SHA_FILENAME))
    photo_v2_ref_md_bytes = read_bytes(os.path.join(SKILL_SRC, "references", PHOTO_SPEC_V2_FILENAME))
    photo_v2_ref_sha_bytes = read_bytes(os.path.join(SKILL_SRC, "references", PHOTO_SPEC_V2_SHA_FILENAME))
    if photo_v2_ref_md_bytes != photo_v2_md_bytes or photo_v2_ref_sha_bytes != photo_v2_sha_bytes:
        raise PackageError("skills/rstar-ledger-converter/references photo v2 spec copy differs from docs/import")
    try:
        photo_v2_sha_text = photo_v2_sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError(PHOTO_SPEC_V2_SHA_FILENAME + " is not valid UTF-8")
    photo_v2_digest = verify_photo_v2_spec_sha(photo_v2_md_bytes, photo_v2_sha_text)
    if photo_v2_digest is None:
        raise PackageError(PHOTO_SPEC_V2_FILENAME + " SHA-256 verification failed (or CRLF detected)")

    write_bytes(os.path.join(root, "references", PHOTO_SPEC_V2_FILENAME), photo_v2_md_bytes)
    write_bytes(os.path.join(root, "references", PHOTO_SPEC_V2_SHA_FILENAME), photo_v2_sha_bytes)

    v2_md_bytes = read_bytes(os.path.join(DOCS_IMPORT, SPEC_V2_FILENAME))
    v2_sha_bytes = read_bytes(os.path.join(DOCS_IMPORT, SPEC_V2_SHA_FILENAME))
    v2_ref_md_bytes = read_bytes(os.path.join(SKILL_SRC, "references", SPEC_V2_FILENAME))
    v2_ref_sha_bytes = read_bytes(os.path.join(SKILL_SRC, "references", SPEC_V2_SHA_FILENAME))
    if v2_ref_md_bytes != v2_md_bytes or v2_ref_sha_bytes != v2_sha_bytes:
        raise PackageError("skills/rstar-ledger-converter/references v2 spec copy differs from docs/import")
    try:
        v2_sha_text = v2_sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError(SPEC_V2_SHA_FILENAME + " is not valid UTF-8")
    v2_digest = verify_v2_spec_sha(v2_md_bytes, v2_sha_text)
    if v2_digest is None:
        raise PackageError(SPEC_V2_FILENAME + " SHA-256 verification failed (or CRLF detected)")

    write_bytes(os.path.join(root, "references", SPEC_V2_FILENAME), v2_md_bytes)
    write_bytes(os.path.join(root, "references", SPEC_V2_SHA_FILENAME), v2_sha_bytes)

    ledger_package_md_bytes = read_bytes(
        os.path.join(DOCS_IMPORT, LEDGER_PACKAGE_SPEC_FILENAME)
    )
    ledger_package_sha_bytes = read_bytes(
        os.path.join(DOCS_IMPORT, LEDGER_PACKAGE_SPEC_SHA_FILENAME)
    )
    ledger_package_ref_md_bytes = read_bytes(
        os.path.join(SKILL_SRC, "references", LEDGER_PACKAGE_SPEC_FILENAME)
    )
    ledger_package_ref_sha_bytes = read_bytes(
        os.path.join(SKILL_SRC, "references", LEDGER_PACKAGE_SPEC_SHA_FILENAME)
    )
    if (
        ledger_package_ref_md_bytes != ledger_package_md_bytes
        or ledger_package_ref_sha_bytes != ledger_package_sha_bytes
    ):
        raise PackageError(
            "skills/rstar-ledger-converter/references ledger package spec copy differs from docs/import"
        )
    try:
        ledger_package_sha_text = ledger_package_sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise PackageError(LEDGER_PACKAGE_SPEC_SHA_FILENAME + " is not valid UTF-8")
    ledger_package_digest = verify_ledger_package_spec_sha(
        ledger_package_md_bytes,
        ledger_package_sha_text,
    )
    if ledger_package_digest is None:
        raise PackageError(
            LEDGER_PACKAGE_SPEC_FILENAME + " SHA-256 verification failed (or CRLF detected)"
        )
    write_bytes(
        os.path.join(root, "references", LEDGER_PACKAGE_SPEC_FILENAME),
        ledger_package_md_bytes,
    )
    write_bytes(
        os.path.join(root, "references", LEDGER_PACKAGE_SPEC_SHA_FILENAME),
        ledger_package_sha_bytes,
    )

    account_init_doc_bytes = read_bytes(
        os.path.join(DOCS_IMPORT, ACCOUNT_INIT_SPEC_FILENAME)
    )
    account_init_ref_bytes = read_bytes(
        os.path.join(SKILL_SRC, "references", ACCOUNT_INIT_SPEC_FILENAME)
    )
    if account_init_ref_bytes != account_init_doc_bytes:
        raise PackageError(
            "skills/rstar-ledger-converter/references account-init spec copy differs from docs/import"
        )
    write_bytes(
        os.path.join(root, "references", ACCOUNT_INIT_SPEC_FILENAME),
        account_init_doc_bytes,
    )

    sources = [
        "# 来源与校验和（SOURCES）",
        "",
        "本文件由仓库 `scripts/package_import_skill.py` 生成；不修改任何规范、示例或向量字节。",
        "",
        "- `references/standard-ledger-v1.md` ← `docs/import/standard-ledger-v1.md`（逐字节一致，固定 LF）",
        "- `references/standard-ledger-v1.sha256` ← `docs/import/standard-ledger-v1.sha256`（SHA-256 `" + digest + "`）",
        "- `references/photo-package-v1.md` ← `docs/import/photo-package-v1.md`（逐字节一致，固定 LF）",
        "- `references/photo-package-v1.sha256` ← `docs/import/photo-package-v1.sha256`（SHA-256 `" + photo_digest + "`）",
        "- `references/photo-package-v2.md` ← `docs/import/photo-package-v2.md`（逐字节一致，固定 LF）",
        "- `references/photo-package-v2.sha256` ← `docs/import/photo-package-v2.sha256`（SHA-256 `" + photo_v2_digest + "`）",
        "- `references/standard-ledger-v2.md` ← `docs/import/standard-ledger-v2.md`（逐字节一致，固定 LF）",
        "- `references/standard-ledger-v2.sha256` ← `docs/import/standard-ledger-v2.sha256`（SHA-256 `" + v2_digest + "`）",
        "- `references/ledger-package-v1.md` ← `docs/import/ledger-package-v1.md`（逐字节一致，固定 LF）",
        "- `references/ledger-package-v1.sha256` ← `docs/import/ledger-package-v1.sha256`（SHA-256 `" + ledger_package_digest + "`）",
        "- `references/rstar-account-init-v1.md` ← `docs/import/rstar-account-init-v1.md`（逐字节一致，非冻结账户初始化包规范）",
        "- `references/source-mappings.md` ← `skills/rstar-ledger-converter/references/source-mappings.md`",
        "- `references/photo-workflow.md` ← `skills/rstar-ledger-converter/references/photo-workflow.md`（指向仓库源 Skill 说明的链接改写为包内 `../SKILL.md`）",
        "- `references/book-context-v1.md` ← `skills/rstar-ledger-converter/references/book-context-v1.md`",
        "- `references/onboarding.md` ← `skills/rstar-ledger-converter/references/onboarding.md`",
        "- `references/troubleshooting.md` ← `skills/rstar-ledger-converter/references/troubleshooting.md`",
        "- `references/beginner-guide.md` ← `skills/rstar-ledger-converter/references/beginner-guide.md`（纯文本小白教程）",
        "- `references/third-party-headers/` ← `skills/rstar-ledger-converter/references/third-party-headers/`（8 类第三方逐表头说明）",
        "- `examples/` ← `skills/rstar-ledger-converter/examples/`（100% 合成数据；含 `legacy-fixtures/` 与 `third-party-synthetic/`）",
        "- `templates/` ← `skills/rstar-ledger-converter/templates/`（100% 合成数据；含 `book-context.v1.json` 与 `rstar-account-init-v1.csv`）",
        "- `test-vectors/` ← `skills/rstar-ledger-converter/test-vectors/`（100% 合成数据；含 v1/v2、photo、account-init、legacy/mapping/third-party 向量）",
        "- `scripts/` ← `skills/rstar-ledger-converter/scripts/`（Python 3.8+ 纯标准库，零联网；含 v1/v2 校验、统一账单包制作/校验、safe_convert 新旧命令、账户初始化包校验、h1 导入键助手、固定 legacy 适配器、严格 context 向导与合成二进制示例物化脚本）",
        "- `SKILL.md` ← `skills/rstar-ledger-converter/` 的仓库源 Skill 说明（打包时改名为包内入口 `SKILL.md`）",
        "- `VERSION` ← `skills/rstar-ledger-converter/VERSION`",
        "- `LICENSE` ← 仓库根 `LICENSE`（逐字节原样复制，MITNC-1.0）",
        "- `QUICKSTART.md` ← `docs/skills/quick-start.md`（仅改写相对链接为包内路径或仓库地址）",
        "- `README.md`（由打包器生成的包内导航）",
        "",
        "`SHA256SUMS` 覆盖包内除自身外的全部文件（格式 `<sha256>  <path>`）；可在包根运行 `sha256sum -c SHA256SUMS` 校验。",
        "",
    ]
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
        sys.stdout.write("standard-ledger-v1.md sha256: " + digest + "\n")
        sys.stdout.write("files: %d\n" % file_count)
        sys.stdout.write("zip sha256: " + zip_digest + "\n")
        if out_arg is None:
            sys.stdout.write("wrote: " + default_out.replace(os.sep, "/") + "\n")
        photo_digest = hashlib.sha256(
            read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_FILENAME))
        ).hexdigest()
        sys.stdout.write("photo-package-v1.md sha256: " + photo_digest + "\n")
        photo_v2_digest = hashlib.sha256(
            read_bytes(os.path.join(DOCS_IMPORT, PHOTO_SPEC_V2_FILENAME))
        ).hexdigest()
        sys.stdout.write("photo-package-v2.md sha256: " + photo_v2_digest + "\n")
        v2_digest = hashlib.sha256(
            read_bytes(os.path.join(DOCS_IMPORT, SPEC_V2_FILENAME))
        ).hexdigest()
        sys.stdout.write("standard-ledger-v2.md sha256: " + v2_digest + "\n")
        return 0
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
