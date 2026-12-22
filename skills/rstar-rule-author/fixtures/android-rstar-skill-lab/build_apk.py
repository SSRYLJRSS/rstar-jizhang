#!/usr/bin/env python3
"""Offline deterministic builder for the synthetic Rstar Skill Lab APK.

Uses only the locally installed Android SDK build-tools (aapt2, d8,
zipalign, apksigner) and the JDK (javac, java). No Gradle, no network,
no third-party dependencies. The committed lab-debug.keystore is a
synthetic test-only signing key with the public password "syntheticlab";
it is not a real credential and must never be reused outside this fixture.
"""

import argparse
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
KEYSTORE = os.path.join(HERE, "lab-debug.keystore")


class BuildError(Exception):
    pass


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
    if not os.path.isfile(KEYSTORE):
        raise BuildError("missing synthetic lab keystore")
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
                KEYSTORE,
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
    import hashlib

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
