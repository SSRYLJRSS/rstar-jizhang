#!/usr/bin/env python3
"""Offline deterministic builder for the synthetic Rstar Skill Lab APK.

Uses only the locally installed Android SDK build-tools (aapt2, d8,
zipalign, apksigner) and the JDK (javac, java). No Gradle, no network,
no third-party dependencies. The synthetic test-only signing key is
embedded below as base64 (decoded into the temporary build stage and
removed with it) instead of being committed as a binary keystore file;
it has the public password "syntheticlab", is not a real credential and
must never be reused outside this fixture.
"""

import argparse
import base64
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True

PACKAGE = "com.rstar.skillfixture"
VERSION_NAME = "1.0.0"
VERSION_CODE = 1
MIN_SDK = 24
TARGET_SDK = 28
KEYSTORE_PASSWORD = "syntheticlab"
KEY_ALIAS = "lab"
FIXED_ZIP_TIME = (1980, 1, 1, 0, 0, 0)

HERE = os.path.dirname(os.path.abspath(__file__))
APP_DIR = os.path.join(HERE, "app")
MANIFEST = os.path.join(APP_DIR, "src", "main", "AndroidManifest.xml")
RES_DIR = os.path.join(APP_DIR, "src", "main", "res")
JAVA_SRC = os.path.join(APP_DIR, "src", "main", "java")
KEYSTORE_SHA256 = "0bbe5127d7c45c0beadcdf3b28fbcdae0d8cd3167e4fb439d3587f7ef258bbf9"
KEYSTORE_SIZE = 2674
# Base64 of the original synthetic lab-debug.keystore (byte-identical).
KEYSTORE_BASE64 = (
    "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"
)


class BuildError(Exception):
    pass


def decode_keystore_base64(encoded=None):
    if encoded is None:
        encoded = KEYSTORE_BASE64
    try:
        data = base64.b64decode(encoded.encode("ascii"), validate=True)
    except (ValueError, TypeError, UnicodeEncodeError):
        raise BuildError("synthetic lab keystore base64 is invalid")
    if len(data) != KEYSTORE_SIZE:
        raise BuildError("synthetic lab keystore size mismatch")
    if hashlib.sha256(data).hexdigest() != KEYSTORE_SHA256:
        raise BuildError("synthetic lab keystore sha256 mismatch")
    return data


def decode_keystore_bytes():
    return decode_keystore_base64()


def run(cmd, cwd=None):
    result = subprocess.run(
        cmd,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        universal_newlines=True,
    )
    if result.returncode != 0:
        raise BuildError("command failed: " + os.path.basename(cmd[0]) + "\n" + result.stdout)
    return result.stdout


def find_java_tool(name):
    exe = name + (".exe" if os.name == "nt" else "")
    home = os.environ.get("JAVA_HOME")
    if home:
        candidate = os.path.join(home, "bin", exe)
        if os.path.isfile(candidate):
            return candidate
    found = shutil.which(name)
    if found:
        return found
    raise BuildError("missing JDK tool: " + name)


def find_sdk(explicit):
    candidates = []
    if explicit:
        candidates.append(explicit)
    for env_name in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        value = os.environ.get(env_name)
        if value:
            candidates.append(value)
    if os.name == "nt":
        local = os.environ.get("LOCALAPPDATA")
        if local:
            candidates.append(os.path.join(local, "Android", "Sdk"))
    else:
        candidates.append(os.path.expanduser("~/Android/Sdk"))
        candidates.append(os.path.expanduser("~/Library/Android/sdk"))
        candidates.append("/usr/lib/android-sdk")
    for candidate in candidates:
        if os.path.isdir(candidate):
            return candidate
    raise BuildError("Android SDK not found; pass --sdk or set ANDROID_HOME")


def find_build_tools(sdk):
    root = os.path.join(sdk, "build-tools")
    if not os.path.isdir(root):
        raise BuildError("Android SDK build-tools not found")
    versions = []
    for name in os.listdir(root):
        full = os.path.join(root, name)
        if not os.path.isdir(full):
            continue
        if not os.path.isfile(os.path.join(full, "aapt2.exe" if os.name == "nt" else "aapt2")):
            if not os.path.isfile(os.path.join(full, "aapt2")):
                continue
        if not os.path.isfile(os.path.join(full, "lib", "d8.jar")):
            continue
        if not os.path.isfile(os.path.join(full, "lib", "apksigner.jar")):
            continue
        parts = []
        for piece in name.split("."):
            try:
                parts.append(int(piece))
            except ValueError:
                parts = []
                break
        if parts:
            versions.append((tuple(parts), full))
    if not versions:
        raise BuildError("no usable Android build-tools directory found")
    versions.sort()
    return versions[-1][1]


def find_android_jar(sdk):
    root = os.path.join(sdk, "platforms")
    if not os.path.isdir(root):
        raise BuildError("Android SDK platforms not found")
    names = []
    for name in os.listdir(root):
        full = os.path.join(root, name)
        if name.startswith("android-") and os.path.isfile(os.path.join(full, "android.jar")):
            try:
                level = int(name.split("-", 1)[1])
            except ValueError:
                continue
            names.append((level, os.path.join(full, "android.jar")))
    if not names:
        raise BuildError("no android.jar found in SDK platforms")
    names.sort()
    preferred = [item for item in names if item[0] == 34]
    return (preferred[-1] if preferred else names[-1])[1]


def list_java_sources(root):
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            if name.endswith(".java"):
                out.append(os.path.join(dirpath, name))
    return out


def list_class_files(root):
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            if name.endswith(".class"):
                out.append(os.path.join(dirpath, name))
    return out


def add_dex(apk_path, dex_path):
    with zipfile.ZipFile(apk_path, "a", compression=zipfile.ZIP_DEFLATED) as archive:
        info = zipfile.ZipInfo("classes.dex", FIXED_ZIP_TIME)
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o644 << 16
        with open(dex_path, "rb") as handle:
            archive.writestr(info, handle.read())


def build(out_path, sdk_arg=None):
    keystore_bytes = decode_keystore_bytes()
    sdk = find_sdk(sdk_arg)
    build_tools = find_build_tools(sdk)
    android_jar = find_android_jar(sdk)
    java = find_java_tool("java")
    javac = find_java_tool("javac")
    exe = ".exe" if os.name == "nt" else ""
    aapt2 = os.path.join(build_tools, "aapt2" + exe)
    zipalign = os.path.join(build_tools, "zipalign" + exe)
    d8_jar = os.path.join(build_tools, "lib", "d8.jar")
    apksigner_jar = os.path.join(build_tools, "lib", "apksigner.jar")
    if not os.path.isfile(aapt2):
        raise BuildError("aapt2 not found in build-tools")
    if not os.path.isfile(zipalign):
        raise BuildError("zipalign not found in build-tools")

    stage = tempfile.mkdtemp(prefix="rstar-skill-lab-build-")
    try:
        keystore = os.path.join(stage, "lab-debug.keystore")
        with open(keystore, "wb") as handle:
            handle.write(keystore_bytes)
        res_zip = os.path.join(stage, "compiled-res.zip")
        unsigned_apk = os.path.join(stage, "unsigned.apk")
        gen_dir = os.path.join(stage, "gen")
        classes_dir = os.path.join(stage, "classes")
        dex_dir = os.path.join(stage, "dex")
        aligned_apk = os.path.join(stage, "aligned.apk")
        os.makedirs(gen_dir)
        os.makedirs(classes_dir)
        os.makedirs(dex_dir)

        run([aapt2, "compile", "--dir", RES_DIR, "-o", res_zip])
        run(
            [
                aapt2,
                "link",
                "-o",
                unsigned_apk,
                "-I",
                android_jar,
                "--manifest",
                MANIFEST,
                "-R",
                res_zip,
                "--java",
                gen_dir,
                "--auto-add-overlay",
                "--min-sdk-version",
                str(MIN_SDK),
                "--target-sdk-version",
                str(TARGET_SDK),
                "--version-code",
                str(VERSION_CODE),
                "--version-name",
                VERSION_NAME,
            ]
        )
        sources = [os.path.join(gen_dir, "com", "rstar", "skillfixture", "R.java")]
        sources.extend(list_java_sources(JAVA_SRC))
        run(
            [
                javac,
                "-encoding",
                "UTF-8",
                "-source",
                "8",
                "-target",
                "8",
                "-Xlint:-options",
                "-bootclasspath",
                android_jar,
                "-d",
                classes_dir,
            ]
            + sources
        )
        classes = list_class_files(classes_dir)
        if not classes:
            raise BuildError("no compiled classes")
        run(
            [
                java,
                "-cp",
                d8_jar,
                "com.android.tools.r8.D8",
                "--release",
                "--min-api",
                str(MIN_SDK),
                "--lib",
                android_jar,
                "--output",
                dex_dir,
            ]
            + classes
        )
        dex = os.path.join(dex_dir, "classes.dex")
        if not os.path.isfile(dex):
            raise BuildError("d8 did not produce classes.dex")
        add_dex(unsigned_apk, dex)
        run([zipalign, "-f", "-p", "4", unsigned_apk, aligned_apk])
        parent = os.path.dirname(os.path.abspath(out_path))
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        tmp_out = os.path.join(stage, "signed.apk")
        run(
            [
                java,
                "-jar",
                apksigner_jar,
                "sign",
                "--ks",
                keystore,
                "--ks-key-alias",
                KEY_ALIAS,
                "--ks-pass",
                "pass:" + KEYSTORE_PASSWORD,
                "--key-pass",
                "pass:" + KEYSTORE_PASSWORD,
                "--min-sdk-version",
                str(MIN_SDK),
                "--out",
                tmp_out,
                aligned_apk,
            ]
        )
        shutil.copyfile(tmp_out, out_path)
        return out_path
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def main(argv):
    parser = argparse.ArgumentParser(
        description="Build the offline synthetic Rstar Skill Lab APK"
    )
    parser.add_argument("--out", default="work/android-rstar-skill-lab-debug.apk")
    parser.add_argument("--sdk", default=None)
    args = parser.parse_args(argv)
    try:
        out = build(args.out, args.sdk)
    except BuildError as exc:
        sys.stderr.write("error: " + str(exc))
        if not str(exc).endswith("\n"):
            sys.stderr.write("\n")
        return 1
    with open(out, "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()
    sys.stdout.write("package: " + PACKAGE + "\n")
    sys.stdout.write("versionName: " + VERSION_NAME + "\n")
    sys.stdout.write("versionCode: " + str(VERSION_CODE) + "\n")
    sys.stdout.write("sha256: " + digest + "\n")
    sys.stdout.write("wrote: " + out.replace(os.sep, "/") + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
