#!/usr/bin/env python
"""原版小星记账（com.cxincx.rstar）真机走查采集器——只读浏览用。

用法：
    python scripts/orig_ui_capture.py <name> [--serial 818ebed9] [--tap X Y] [--back]

每次产出三份到 build-cache/orig-ui/<name>.{png,xml,txt}：
  .png  截图（含真实账单，仅供本地分析，禁止进 docs/提交）
  .xml  uiautomator 原始层级
  .txt  可读摘要：缩进=层级，类名 文本 [bounds] clickable resource-id

安全红线：本脚本只做 screencap / dump / 可选的单次 tap 与 back，
**绝不**实现长按、滑动删除、输入等可能改动数据的动作。
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ADB = os.environ.get(
    "ADB", r"C:\Users\33887\AppData\Local\Android\Sdk\platform-tools\adb.exe"
)
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "build-cache", "orig-ui")


def run(args: list[str]) -> str:
    env = dict(os.environ, MSYS_NO_PATHCONV="1")
    return subprocess.run(
        [ADB, *args], capture_output=True, text=True, encoding="utf-8", errors="replace", env=env
    ).stdout


def dump_text(xml_path: str) -> str:
    tree = ET.parse(xml_path)
    lines: list[str] = []

    def walk(node: ET.Element, depth: int) -> None:
        cls = node.get("class", "").rsplit(".", 1)[-1]
        text = node.get("text", "")
        desc = node.get("content-desc", "")
        clickable = node.get("clickable") == "true"
        rid = node.get("resource-id", "").rsplit("/", 1)[-1]
        bounds = re.findall(r"-?\d+", node.get("bounds", ""))
        if text or desc or clickable or rid:
            label = text or desc
            b = f"[{','.join(bounds)}]" if len(bounds) == 4 else ""
            flag = "C " if clickable else "  "
            rid_s = f" #{rid}" if rid else ""
            lines.append(f"{'  ' * depth}{flag}{cls}  {label}  {b}{rid_s}")
        for child in node:
            walk(child, depth + 1)

    walk(tree.getroot(), 0)
    return "\n".join(lines) + "\n"


def foreground_pkg(serial: str) -> str:
    """读当前前台包名（用于确认截到的确实是原版 App）。"""
    out = run(["-s", serial, "shell", "dumpsys", "window"])
    for line in out.splitlines():
        if "mCurrentFocus=" in line:
            m = re.search(r"\s([\w.]+)/[\w.$]+", line)
            if m:
                return m.group(1)
    return ""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("name")
    ap.add_argument("--serial", default="818ebed9")
    ap.add_argument("--tap", nargs=2, type=int, metavar=("X", "Y"))
    ap.add_argument("--back", action="store_true")
    ap.add_argument("--settle", type=float, default=1.2, help="动作后等待秒数")
    ap.add_argument(
        "--expect-pkg",
        default="com.cxincx.rstar",
        help="前台包名必须匹配，否则本次采集标记作废（防止截到别的 App）",
    )
    a = ap.parse_args()

    os.makedirs(OUT, exist_ok=True)
    if a.back:
        run(["-s", a.serial, "shell", "input", "keyevent", "KEYCODE_BACK"])
    if a.tap:
        run(["-s", a.serial, "shell", "input", "tap", str(a.tap[0]), str(a.tap[1])])
    if a.back or a.tap:
        import time

        time.sleep(a.settle)

    # 前台校验：曾经因为坐标漂移截到了别的 App（21-more-details 实为剪贴板应用的
    # 隐私弹窗），这条防呆必须有 —— 不匹配就把本次产物改成 *.INVALID 并返回 2。
    pkg = foreground_pkg(a.serial)
    base = a.name
    invalid = bool(a.expect_pkg) and pkg != a.expect_pkg
    if invalid:
        base = f"{a.name}.INVALID"
        sys.stderr.write(
            f"!! 前台包名 {pkg!r} != 期望 {a.expect_pkg!r}，本次采集标记作废（{base}.*）\n"
        )

    png = os.path.join(OUT, f"{base}.png")
    with open(png, "wb") as f:
        f.write(
            subprocess.run(
                [ADB, "-s", a.serial, "exec-out", "screencap", "-p"], capture_output=True
            ).stdout
        )
    run(["-s", a.serial, "shell", "rm", "-f", "/sdcard/orig-ui.xml"])
    run(["-s", a.serial, "shell", "uiautomator", "dump", "/sdcard/orig-ui.xml"])
    xml = os.path.join(OUT, f"{base}.xml")
    with open(xml, "w", encoding="utf-8") as f:
        f.write(run(["-s", a.serial, "shell", "cat", "/sdcard/orig-ui.xml"]))
    txt = dump_text(xml)
    with open(os.path.join(OUT, f"{base}.txt"), "w", encoding="utf-8") as f:
        f.write(txt)
    sys.stdout.write(txt)
    return 2 if invalid else 0


if __name__ == "__main__":
    raise SystemExit(main())
