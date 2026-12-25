#!/usr/bin/env bash
# Official rules feed gates (Item 77-A).
# - deterministic rebuild + byte compare
# - sha256sum / strict v1 validate --lint / Skill self-test
# - not v1export; APK does not bundle rules-feed/**
# - 4 URL whitelist/order/canonical constants match Dart (and Rust once 77-B adds them)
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
expected_urls = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
]
official_url = expected_urls[2]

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

# APK must not bundle rules-feed/**; only URL constants live in Dart.
pubspec = (root / "app" / "pubspec.yaml").read_text(encoding="utf-8")
if "rules-feed" in pubspec:
    raise SystemExit("app/pubspec.yaml must not bundle rules-feed/**")
for base in [root / "app" / "android" / "app" / "src" / "main"]:
    if base.exists():
        for path in base.rglob("*"):
            if path.is_file():
                try:
                    text = path.read_text(encoding="utf-8")
                except Exception:
                    continue
                if "rules-feed" in text:
                    raise SystemExit("Android app source must not bundle rules-feed/**: %s" % path)
for path in (root / "app").rglob("*"):
    if path.is_file() and "rules-feed" in path.name:
        raise SystemExit("APK app tree must not contain rules-feed files: %s" % path)

# Dart constants: exact order, exact canonical officialUrl, normalized-known whitelist set.
dart = (root / "app" / "lib" / "src" / "pages" / "auto" / "auto_feed_defaults.dart").read_text(encoding="utf-8")
def extract_url_list(text, name):
    match = re.search(r"%s\s*=\s*(?:const\s*)?<String>\[(.*?)\];" % re.escape(name), text, re.S)
    if not match:
        match = re.search(r"%s\s*=\s*(?:const\s*)?\[(.*?)\];" % re.escape(name), text, re.S)
    if not match:
        raise SystemExit("Dart constant %s not found" % name)
    return re.findall(r"https?://[^'\"\s]+", match.group(1))

if extract_url_list(dart, "kOfficialFeedUrls") != expected_urls:
    raise SystemExit("Dart kOfficialFeedUrls differs from whitelist order: %r" % extract_url_list(dart, "kOfficialFeedUrls"))
known_match = re.search(r"kKnownOfficialSourceUrls\s*=\s*(?:const\s*)?(?:<String>)?(?:\[|\{)(.*?)(?:\]|\};)", dart, re.S)
if not known_match:
    raise SystemExit("Dart kKnownOfficialSourceUrls not found")
known_urls = re.findall(r"https?://[^'\"\s]+", known_match.group(1))
if known_urls and sorted(known_urls) != sorted(expected_urls):
    raise SystemExit("Dart kKnownOfficialSourceUrls differs: %r" % known_urls)
if not re.search(r"officialUrl\s*=\s*'%s'" % re.escape(official_url), dart):
    raise SystemExit("Dart officialUrl must equal canonical raw URL")
if "Rstar-Android (SSRYLJRSS/rstar-jizhang)" not in dart:
    raise SystemExit("Dart fixed User-Agent constant missing")
if "application/json" not in dart:
    raise SystemExit("Dart Accept constant missing")

# Rust constants are added by 77-B; when present they must match order/set.
rust = root / "crates" / "rstar-bridge" / "src" / "subscription.rs"
if rust.exists():
    rtext = rust.read_text(encoding="utf-8")
    if "OFFICIAL_FEED_URLS" in rtext:
        block = re.search(r"OFFICIAL_FEED_URLS[^=]*=\s*\[(.*?)\];", rtext, re.S)
        if not block:
            raise SystemExit("Rust OFFICIAL_FEED_URLS block not found")
        urls = re.findall(r"https?://[^'\"\s]+", block.group(1))
        if urls != expected_urls:
            raise SystemExit("Rust OFFICIAL_FEED_URLS differs from Dart/whitelist: %r" % urls)
    if "KNOWN_OFFICIAL_SOURCE_URLS" in rtext:
        block = re.search(r"KNOWN_OFFICIAL_SOURCE_URLS[^=]*=\s*\[(.*?)\];", rtext, re.S)
        if not block:
            raise SystemExit("Rust KNOWN_OFFICIAL_SOURCE_URLS block not found")
        urls = re.findall(r"https?://[^'\"\s]+", block.group(1))
        if sorted(urls) != sorted(expected_urls):
            raise SystemExit("Rust KNOWN_OFFICIAL_SOURCE_URLS differs: %r" % urls)
    else:
        print("NOTE: Rust KNOWN_OFFICIAL_SOURCE_URLS not present yet (77-B adds it)")
else:
    print("NOTE: Rust subscription.rs not present yet (77-B adds official constants)")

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
    if ! cmp -s "$out" "$FEED_DIR/official.json"; then
      echo "FAIL: remote official.json differs from repo for $url"
      return 1
    fi
    return 0
  }
  for url in \
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json" \
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json" \
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json" \
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json"; do
    fetch_ok "$url" "$TMP/remote-official.json" || exit 1
  done
  for name in official.json official.sha256 official.check.json CHANGELOG.md README.md; do
    url="https://github.com/SSRYLJRSS/rstar-jizhang/releases/download/rules-feed-v1/$name"
    code=$(curl --silent --show-error --location --max-time 30 --user-agent "$UA" --output "$TMP/release-$name" --write-out "%{http_code}" "$url" || true)
    if [ "$code" != "200" ]; then
      echo "FAIL: GET $url -> HTTP $code"
      exit 1
    fi
    if ! cmp -s "$TMP/release-$name" "$FEED_DIR/$name"; then
      echo "FAIL: Release asset $name differs from repo rules-feed/v1/$name"
      exit 1
    fi
  done
  echo "remote rules-feed check ok"
fi

echo "RULES-FEED CHECK PASS"
