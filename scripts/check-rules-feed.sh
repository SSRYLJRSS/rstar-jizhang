#!/usr/bin/env bash
# Official rules feed gates (Item 77-A).
# - deterministic rebuild + byte compare
# - sha256sum / strict v1 validate --lint / Skill self-test
# - not v1export; APK does not bundle rules-feed/**
# - v2 4 URL whitelist/order/canonical constants match Dart and Rust
# - reject unselected mirror/npm/self-hosted host constants
# - Release 5-asset manifest sha256 matches repo files
# - coverage matches rules-source/expressiveness-audit-result.json
# --remote: post-release owner-authorized GET-only check of 4 mirror URLs + Release assets.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-rules-feed: not inside a git repo"
  exit 2
}
ROOT=$(pwd)
MODE=local
if [ "${1:-}" = "--remote" ]; then
  MODE=remote
elif [ -n "${1:-}" ]; then
  echo "usage: bash scripts/check-rules-feed.sh [--remote]" >&2
  exit 2
fi

PY_CMD=()
for cand in "python3" "python" "py -3"; do
  if [ "$cand" = "py -3" ]; then
    if command -v py >/dev/null 2>&1 && py -3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      PY_CMD=(py -3)
      break
    fi
  elif command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY_CMD=("$cand")
    break
  fi
done
if [ "${#PY_CMD[@]}" -eq 0 ]; then
  echo "FAIL: Python 3.8+ not found"
  exit 1
fi

FEED_DIR="$ROOT/rules-feed/v1"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "== rebuild in temp and cmp"
"${PY_CMD[@]}" scripts/build-rules-feed.py --out "$TMP" --previous "$FEED_DIR/official.json" >/dev/null
for name in official.json official.sha256 official.check.json CHANGELOG.md README.md release-assets.sha256; do
  if ! cmp -s "$TMP/$name" "$FEED_DIR/$name"; then
    echo "FAIL: generated $name differs from rules-feed/v1/$name (run scripts/build-rules-feed.py)"
    exit 1
  fi
done

echo "== sha256sum -c official.sha256 / release-assets.sha256"
(cd "$FEED_DIR" && sha256sum -c official.sha256)
(cd "$FEED_DIR" && sha256sum -c release-assets.sha256)

echo "== strict v1 validate --lint (zero warnings)"
LINT_OUT=$("${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py "$FEED_DIR/official.json" --lint --json)
printf '%s\n' "$LINT_OUT"
"${PY_CMD[@]}" - "$LINT_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
if not data.get("ok"):
    raise SystemExit("validate --lint not ok")
if data.get("warnings"):
    raise SystemExit("validate --lint has warnings: %r" % (data.get("warnings"),))
PY

echo "== Skill self-test"
"${PY_CMD[@]}" skills/rstar-rule-author/scripts/self_test.py >/dev/null

echo "== official feed assertions / URL constants / coverage / release manifest"
"${PY_CMD[@]}" - <<'PY'
import hashlib, json, os, re, sys
from pathlib import Path

root = Path(".")
feed = root / "rules-feed" / "v1"

official_text = (feed / "official.json").read_text(encoding="utf-8")
if "v1export" in official_text.lower():
    raise SystemExit("official.json must not be a v1export sample")
official = json.loads(official_text)
if official.get("id") != "rstar.official":
    raise SystemExit("official.json id must be rstar.official")
if official.get("schema") != 1 or official.get("minEngine") not in (0, 1):
    raise SystemExit("official.json schema/minEngine mismatch")
if official.get("checkUpdateUrl") != "official.check.json":
    raise SystemExit("official.json checkUpdateUrl mismatch")
check = json.loads((feed / "official.check.json").read_text(encoding="utf-8"))
if set(check.keys()) != {"id", "version"} or check["id"] != official["id"] or check["version"] != official["version"]:
    raise SystemExit("official.check.json must contain only id/version matching official.json")

# Release asset manifest covers exactly the 5 Release assets and hashes match files.
manifest = (feed / "release-assets.sha256").read_text(encoding="utf-8").strip().splitlines()
expected_names = ["official.json", "official.sha256", "official.check.json", "CHANGELOG.md", "README.md"]
if len(manifest) != len(expected_names):
    raise SystemExit("release-assets.sha256 must list 5 files")
seen = []
for line in manifest:
    parts = line.split("  ", 1)
    if len(parts) != 2:
        raise SystemExit("bad release-assets.sha256 line: %r" % line)
    digest, name = parts
    seen.append(name)
    actual = hashlib.sha256((feed / name).read_bytes()).hexdigest()
    if actual != digest:
        raise SystemExit("release asset hash mismatch for %s" % name)
if seen != expected_names:
    raise SystemExit("release asset names/order mismatch: %r" % seen)
print("rules-feed local checks ok: %d apps, %d scenes, version %d" % (
    len(official["apps"]),
    sum(len(app["scenes"]) for app in official["apps"]),
    official["version"],
))
PY

"${PY_CMD[@]}" scripts/audit-v1-expressiveness.py --check-official-coverage

echo "== v2 feed rebuild in temp and cmp (V2-4B)"
FEED_V2_DIR="$ROOT/rules-feed/v2"
mkdir -p "$TMP/v2"
"${PY_CMD[@]}" scripts/build-rules-feed.py --feed v2 --out "$TMP/v2" --previous "$FEED_V2_DIR/official.json" >/dev/null
for name in official.json official.sha256 official.check.json CHANGELOG.md README.md release-assets.sha256; do
  if ! cmp -s "$TMP/v2/$name" "$FEED_V2_DIR/$name"; then
    echo "FAIL: generated v2 $name differs from rules-feed/v2/$name (run scripts/build-rules-feed.py --feed v2)"
    exit 1
  fi
done

echo "== v2 sha256sum -c official.sha256 / release-assets.sha256"
(cd "$FEED_V2_DIR" && sha256sum -c official.sha256)
(cd "$FEED_V2_DIR" && sha256sum -c release-assets.sha256)

echo "== strict v2 validate"
V2_VAL_OUT=$("${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py --schema 2 "$FEED_V2_DIR/official.json" --json)
printf '%s\n' "$V2_VAL_OUT"
"${PY_CMD[@]}" - "$V2_VAL_OUT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
if not data.get("ok"):
    raise SystemExit("v2 validate not ok: %r" % (data,))
PY

echo "== v2 feed assertions"
"${PY_CMD[@]}" - <<'PY'
import hashlib, json, os, re, sys
from pathlib import Path

root = Path(".")
feed = root / "rules-feed" / "v2"
src = root / "rules-source" / "official-v2.json"
expected_urls = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
]

def extract_url_list(text, name):
    match = re.search(r"%s\s*=\s*(?:const\s*)?<String>\[(.*?)\];" % re.escape(name), text, re.S)
    if not match:
        match = re.search(r"%s\s*=\s*(?:const\s*)?\[(.*?)\];" % re.escape(name), text, re.S)
    if not match:
        raise ValueError("Dart constant %s not found" % name)
    return re.findall(r"https?://[^'\"\s]+", match.group(1))

def verify_dart_urls(text, name, expected):
    urls = extract_url_list(text, name)
    if urls != expected:
        raise ValueError("Dart %s differs from whitelist order: %r" % (name, urls))

def verify_rust_urls(text, name, expected):
    match = re.search(r"%s[^=]*=\s*\[(.*?)\];" % re.escape(name), text, re.S)
    if not match:
        raise ValueError("Rust %s block not found" % name)
    urls = re.findall(r"https?://[^'\"\s]+", match.group(1))
    if urls != expected:
        raise ValueError("Rust %s differs from whitelist order: %r" % (name, urls))

# Negative self-test: empty / one / extra / duplicate ordered whitelists must fail.
for bad_dart in [
    "const List<String> kKnownOfficialSourceUrls = <String>[];",
    "const List<String> kKnownOfficialSourceUrls = <String>['%s'];" % expected_urls[0],
    "const List<String> kKnownOfficialSourceUrls = <String>[%s];" % ",".join("'%s'" % u for u in expected_urls + ["https://example.com/extra.json"]),
    "const List<String> kKnownOfficialSourceUrls = <String>[%s];" % ",".join("'%s'" % u for u in expected_urls[:3] + [expected_urls[0]]),
]:
    try:
        verify_dart_urls(bad_dart, "kKnownOfficialSourceUrls", expected_urls)
    except ValueError:
        pass
    else:
        raise SystemExit("selftest failed: accepted bad Dart whitelist: %s" % bad_dart)
try:
    verify_rust_urls("const KNOWN_OFFICIAL_SOURCE_URLS: &[&str] = &[];", "KNOWN_OFFICIAL_SOURCE_URLS", expected_urls)
except ValueError:
    pass
else:
    raise SystemExit("selftest failed: accepted bad Rust KNOWN_OFFICIAL_SOURCE_URLS")

# Dart and Rust constants: exact same four v2 URLs in exact order.
dart = (root / "app" / "lib" / "src" / "pages" / "auto" / "auto_feed_defaults.dart").read_text(encoding="utf-8")
try:
    verify_dart_urls(dart, "kOfficialFeedUrls", expected_urls)
    verify_dart_urls(dart, "kKnownOfficialSourceUrls", expected_urls)
except ValueError as exc:
    raise SystemExit(str(exc))
if not re.search(r"officialUrl\s*=\s*'%s'" % re.escape(expected_urls[2]), dart):
    raise SystemExit("Dart officialUrl must equal canonical raw URL")
if not re.search(r"kRulesFeedConsentVersion\s*=\s*1\s*;", dart):
    raise SystemExit("Dart kRulesFeedConsentVersion must stay 1")
if "Rstar-Android (SSRYLJRSS/rstar-jizhang)" not in dart:
    raise SystemExit("Dart fixed User-Agent constant missing")
if "application/json" not in dart:
    raise SystemExit("Dart Accept constant missing")

rust = root / "crates" / "rstar-bridge" / "src" / "subscription.rs"
if not rust.exists():
    raise SystemExit("Rust subscription.rs not found (requires official constants)")
rtext = rust.read_text(encoding="utf-8")
try:
    verify_rust_urls(rtext, "OFFICIAL_FEED_URLS", expected_urls)
    verify_rust_urls(rtext, "KNOWN_OFFICIAL_SOURCE_URLS", expected_urls)
except ValueError as exc:
    raise SystemExit(str(exc))

# Reject unselected mirror/npm/self-hosted host constants in code/data/scripts.
forbidden = ["npmmirror", "registry.npmjs.org", "gitee.com", "r2.dev", "testingcf.jsdelivr.net", "fastly.jsdelivr.net"]
scan_roots = [root / "app" / "lib", root / "crates", root / "rules-feed", root / "rules-source", root / "scripts"]
for base in scan_roots:
    if not base.exists():
        continue
    for path in base.rglob("*"):
        if not path.is_file():
            continue
        if path.resolve() == (root / "scripts" / "check-rules-feed.sh").resolve():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except Exception:
            continue
        lowered = text.lower()
        for token in forbidden:
            if token in lowered:
                raise SystemExit("unselected mirror/host constant %r found in %s" % (token, path))

official_bytes = (feed / "official.json").read_bytes()
if len(official_bytes) > 1024 * 1024:
    raise SystemExit("rules-feed/v2/official.json exceeds 1 MiB hard cap: %d" % len(official_bytes))
if official_bytes != src.read_bytes():
    raise SystemExit("rules-feed/v2/official.json bytes differ from rules-source/official-v2.json")

official_text = official_bytes.decode("utf-8")
if "v1export" in official_text.lower():
    raise SystemExit("rules-feed/v2/official.json must not be a v1export sample")
official = json.loads(official_text)
if official.get("id") != "rstar.official":
    raise SystemExit("v2 official.json id must be rstar.official")
if official.get("schema") != 2 or official.get("minEngine") != 2:
    raise SystemExit("v2 official.json schema/minEngine must be 2")
if not isinstance(official.get("version"), int) or official["version"] < 2:
    raise SystemExit("v2 official.json version must be integer >= 2")
if official.get("checkUpdateUrl") != "official.check.json":
    raise SystemExit("v2 official.json checkUpdateUrl mismatch")

apps = official.get("apps") or []
if len(apps) != 10:
    raise SystemExit("v2 official.json expected 10 apps, got %d" % len(apps))
if apps[0].get("packageNames") != ["com.eg.android.AlipayGphone"]:
    raise SystemExit("v2 official.json apps[0] must be alipay")
if apps[1].get("packageNames") != ["com.mybank.android.phone"]:
    raise SystemExit("v2 official.json apps[1] must be mybank")
scenes = sum(len(app.get("scenes") or []) for app in apps)
rules = sum(len(app.get("rules") or []) for app in apps)
if scenes != 29:
    raise SystemExit("v2 official.json expected 29 scenes, got %d" % scenes)
if rules > 200 or rules != 38:
    raise SystemExit("v2 official.json expected 38 rules (<=200), got %d" % rules)

check = json.loads((feed / "official.check.json").read_text(encoding="utf-8"))
if set(check.keys()) != {"id", "version"} or check["id"] != official["id"] or check["version"] != official["version"]:
    raise SystemExit("v2 official.check.json must contain only id/version matching official.json")

readme = (feed / "README.md").read_text(encoding="utf-8")
for url in expected_urls:
    if url not in readme:
        raise SystemExit("v2 README.md missing URL: %s" % url)
if "rules-feed-v2" not in readme:
    raise SystemExit("v2 README.md missing Release tag rules-feed-v2")

manifest = (feed / "release-assets.sha256").read_text(encoding="utf-8").strip().splitlines()
expected_names = ["official.json", "official.sha256", "official.check.json", "CHANGELOG.md", "README.md"]
if len(manifest) != len(expected_names):
    raise SystemExit("v2 release-assets.sha256 must list 5 files")
seen = []
for line in manifest:
    parts = line.split("  ", 1)
    if len(parts) != 2:
        raise SystemExit("bad v2 release-assets.sha256 line: %r" % line)
    digest, name = parts
    seen.append(name)
    actual = hashlib.sha256((feed / name).read_bytes()).hexdigest()
    if actual != digest:
        raise SystemExit("v2 release asset hash mismatch for %s" % name)
if seen != expected_names:
    raise SystemExit("v2 release asset names/order mismatch: %r" % seen)

print("rules-feed v2 local checks ok: %d apps, %d scenes, %d rules, version %d, %d bytes (%.1f KiB)" % (
    len(apps), scenes, rules, official["version"], len(official_bytes), len(official_bytes) / 1024.0
))
PY

echo "== seed asset whitelist / byte-copy / sha / marker"
"${PY_CMD[@]}" - <<'PY'
import hashlib, json, re, sys
from pathlib import Path

root = Path(".")
seed_dir = root / "app" / "assets" / "official-v2"
feed_v2 = root / "rules-feed" / "v2"

# ① 行尾保护：新增种子逐字节行存在，既有 rules-feed LF 行保留。
gitattr_lines = (root / ".gitattributes").read_text(encoding="utf-8").splitlines()
if "app/assets/official-v2/** -text" not in gitattr_lines:
    raise SystemExit("missing .gitattributes line: app/assets/official-v2/** -text")
if "rules-feed/** text eol=lf" not in gitattr_lines:
    raise SystemExit("missing existing .gitattributes line: rules-feed/** text eol=lf")

# ② pubspec 白名单：不得引用 rules-feed，flutter.assets 恰为品牌图 + 两份种子。
pubspec = (root / "app" / "pubspec.yaml").read_text(encoding="utf-8")
if "rules-feed" in pubspec:
    raise SystemExit("app/pubspec.yaml must not bundle rules-feed/**")
lines = pubspec.splitlines()
assets = []
assets_indent = None
for idx, line in enumerate(lines):
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    indent = len(line) - len(line.lstrip(" "))
    if assets_indent is None:
        if stripped == "assets:":
            assets_indent = indent
        continue
    if indent <= assets_indent:
        break
    if stripped.startswith("- "):
        assets.append(stripped[2:].strip())
expected_assets = {
    "assets/brand/app_icon.png",
    "assets/official-v2/official.json",
    "assets/official-v2/official.sha256",
}
if len(assets) != len(expected_assets) or set(assets) != expected_assets:
    raise SystemExit("app/pubspec.yaml flutter.assets must be exactly %r, got %r" % (sorted(expected_assets), assets))

# ③ 目录恰两份文件，与 rules-feed/v2 逐字节一致，sha 与清单一致。
if not seed_dir.is_dir():
    raise SystemExit("missing app/assets/official-v2 directory")
names = sorted(p.name for p in seed_dir.iterdir() if p.is_file())
if names != ["official.json", "official.sha256"]:
    raise SystemExit("app/assets/official-v2 must contain exactly two seed files, got %r" % names)
seed_json = (seed_dir / "official.json").read_bytes()
seed_sha = (seed_dir / "official.sha256").read_bytes()
if seed_json != (feed_v2 / "official.json").read_bytes():
    raise SystemExit("app/assets/official-v2/official.json differs from rules-feed/v2/official.json")
if seed_sha != (feed_v2 / "official.sha256").read_bytes():
    raise SystemExit("app/assets/official-v2/official.sha256 differs from rules-feed/v2/official.sha256")
if len(seed_sha) != 80:
    raise SystemExit("seed official.sha256 must be 80 bytes, got %d" % len(seed_sha))
expected_line = "%s  official.json\n" % hashlib.sha256(seed_json).hexdigest()
if seed_sha.decode("ascii") != expected_line:
    raise SystemExit("seed official.sha256 content does not match official.json raw bytes")
if len(seed_json) != 304862:
    raise SystemExit("seed official.json must be 304862 bytes, got %d" % len(seed_json))
seed = json.loads(seed_json.decode("utf-8"))
if seed.get("schema") != 2 or seed.get("minEngine") != 2:
    raise SystemExit("seed official.json schema/minEngine must be 2")
if seed.get("id") != "rstar.official":
    raise SystemExit("seed official.json id must be rstar.official")
if seed.get("version") != 3:
    raise SystemExit("seed official.json version must be 3, got %r" % seed.get("version"))
if seed.get("checkUpdateUrl") != "official.check.json":
    raise SystemExit("seed official.json checkUpdateUrl mismatch")
seed_apps = seed.get("apps") or []
if len(seed_apps) != 10:
    raise SystemExit("seed official.json expected 10 apps, got %d" % len(seed_apps))
seed_scenes = sum(len(app.get("scenes") or []) for app in seed_apps)
seed_rules = sum(len(app.get("rules") or []) for app in seed_apps)
if seed_scenes != 29:
    raise SystemExit("seed official.json expected 29 scenes, got %d" % seed_scenes)
if seed_rules != 38:
    raise SystemExit("seed official.json expected 38 rules, got %d" % seed_rules)

# ④ 拒绝其它规则内嵌：app/（排除 build/.dart_tool）不得有 rules-feed* 命名或其它 official*.json/*.sha256。
app_root = root / "app"
seed_pairs = {(seed_dir / "official.json").resolve(), (seed_dir / "official.sha256").resolve()}
for path in app_root.rglob("*"):
    if not path.is_file():
        continue
    rel = path.relative_to(app_root)
    if "build" in rel.parts or ".dart_tool" in rel.parts:
        continue
    name = path.name
    if "rules-feed" in name:
        raise SystemExit("APK app tree must not contain rules-feed files: %s" % path)
    if (name.startswith("official") and name.endswith(".json")) or name.endswith(".sha256"):
        if path.resolve() not in seed_pairs:
            raise SystemExit("unexpected official json/sha256 in app tree: %s" % path)
assets_root = app_root / "assets"
if assets_root.exists():
    for path in assets_root.rglob("*.json"):
        if path.resolve() in seed_pairs:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except Exception:
            continue
        if "rstar.official" in text or re.search(r'"schema"\s*:\s*2\b', text):
            raise SystemExit("embedded rule pack JSON outside seed whitelist: %s" % path)
for base in [app_root / "android" / "app" / "src" / "main"]:
    if base.exists():
        for path in base.rglob("*"):
            if path.is_file():
                try:
                    text = path.read_text(encoding="utf-8")
                except Exception:
                    continue
                if "rules-feed" in text:
                    raise SystemExit("Android app source must not bundle rules-feed/**: %s" % path)
print("seed asset whitelist ok: 10 apps, 29 scenes, 38 rules, version 3, %d bytes" % len(seed_json))
PY

echo "== v2 expressiveness audit --check"
"${PY_CMD[@]}" scripts/audit-v2-expressiveness.py --check

echo "== rule-source boundary (ADR-0101)"
"${PY_CMD[@]}" scripts/check-rule-source-boundary.py

echo "== official v2 golden replay (191 cases + ocrRows static assertion)"
cargo test -p rstar-autoparse --test official_feed_golden --quiet

if [ "$MODE" = "remote" ]; then
  echo "== remote GET-only check (fixed User-Agent, 4 mirrors + Release assets)"
  UA="Rstar-Android (SSRYLJRSS/rstar-jizhang)"
  fetch_ok() {
    local url=$1 out=$2
    local code
    code=$(curl --silent --show-error --location --max-time 30 --user-agent "$UA" --output "$out" --write-out "%{http_code}" "$url" || true)
    if [ "$code" != "200" ]; then
      echo "FAIL: GET $url -> HTTP $code"
      return 1
    fi
    if ! cmp -s "$out" "$FEED_V2_DIR/official.json"; then
      echo "FAIL: remote official.json differs from repo for $url"
      return 1
    fi
    return 0
  }
  for url in \
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json" \
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json" \
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json" \
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json"; do
    fetch_ok "$url" "$TMP/remote-official.json" || exit 1
  done
  for name in official.json official.sha256 official.check.json CHANGELOG.md README.md; do
    url="https://github.com/SSRYLJRSS/rstar-jizhang/releases/download/rules-feed-v2/$name"
    code=$(curl --silent --show-error --location --max-time 30 --user-agent "$UA" --output "$TMP/release-$name" --write-out "%{http_code}" "$url" || true)
    if [ "$code" != "200" ]; then
      echo "FAIL: GET $url -> HTTP $code"
      exit 1
    fi
    if ! cmp -s "$TMP/release-$name" "$FEED_V2_DIR/$name"; then
      echo "FAIL: Release asset $name differs from repo rules-feed/v2/$name"
      exit 1
    fi
  done
  echo "remote rules-feed check ok"
fi

echo "RULES-FEED CHECK PASS"
