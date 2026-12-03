#!/usr/bin/env python
"""按无障碍语义树定位并点按我们自己的 Flutter 包（装机验收用）。

为什么不用截图目测：截图/预览图会被显示端缩放，凭眼看坐标会错位（WP-18 验收时
连续误点就是这原因）。Flutter release 包也向 uiautomator 暴露语义树，直接拿
bounds 中心点去 tap，零猜测。

用法：
    python scripts/ui_probe.py dump                       # 打印整棵可读语义树
    python scripts/ui_probe.py find  文本                  # 只找，打印 bounds/中心点
    python scripts/ui_probe.py tap   文本                  # 找到就点中心点
    python scripts/ui_probe.py tapidx 文本 N               # 第 N 个匹配（0 起）
    python scripts/ui_probe.py shot  文件名                 # 截图到 build-cache/shots/

匹配顺序：先精确相等，再包含。可用 --serial 指定设备（默认模拟器 <emulator-serial>）。
只做 dump / screencap / tap，不做长按、滑动、输入 —— 需要输入时用 `input text`。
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
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
SHOTS = os.path.join(ROOT, "build-cache", "shots")
REMOTE = "/sdcard/ui_probe.xml"


def run(args: list[str]) -> bytes:
    env = dict(os.environ, MSYS_NO_PATHCONV="1")
    return subprocess.run([ADB, *args], capture_output=True, env=env).stdout


def dump(serial: str) -> ET.Element:
    run(["-s", serial, "shell", "rm", "-f", REMOTE])
    run(["-s", serial, "shell", "uiautomator", "dump", REMOTE])
    raw = run(["-s", serial, "shell", "cat", REMOTE]).decode("utf-8", "replace")
    start = raw.find("<?xml")
    if start < 0:
        sys.exit("uiautomator dump 失败（前台可能不是 App）")
    return ET.fromstring(raw[start:])


def label(node: ET.Element) -> str:
    return (node.get("text") or node.get("content-desc") or "").strip()


def center(node: ET.Element) -> tuple[int, int]:
    b = [int(v) for v in re.findall(r"-?\d+", node.get("bounds", ""))]
    if len(b) != 4:
        sys.exit("该节点没有 bounds")
    l, t, r, bo = b
    return ((l + r) // 2, (t + bo) // 2)


def find_all(root: ET.Element, needle: str) -> list[ET.Element]:
    exact, loose = [], []
    for node in root.iter():
        text = label(node)
        if not text:
            continue
        if text == needle:
            exact.append(node)
        elif needle in text:
            loose.append(node)
    # 精确命中优先；同层级的容器（clickable 父节点）比文字节点更适合 tap
    return exact or loose


def clickable_ancestor(node: ET.Element, root: ET.Element) -> ET.Element:
    parents = {child: parent for parent in root.iter() for child in parent}
    cur: ET.Element | None = node
    while cur is not None:
        if cur.get("clickable") == "true":
            return cur
        cur = parents.get(cur)
    return node


def print_tree(root: ET.Element) -> None:
    def walk(node: ET.Element, depth: int) -> None:
        text = label(node)
        rid = node.get("resource-id", "").rsplit("/", 1)[-1]
        click = node.get("clickable") == "true"
        if text or rid or click:
            b = node.get("bounds", "")
            print(
                f"{'  ' * depth}{'C ' if click else '  '}"
                f"{node.get('class', '').rsplit('.', 1)[-1]}  {text}  {b}"
                f"{'  #' + rid if rid else ''}"
            )
        for child in node:
            walk(child, depth + 1)

    walk(root, 0)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["dump", "find", "tap", "tapidx", "shot"])
    ap.add_argument("value", nargs="?")
    ap.add_argument("index", nargs="?", type=int, default=0)
    ap.add_argument("--serial", default="<emulator-serial>")
    a = ap.parse_args()

    if a.cmd == "shot":
        os.makedirs(SHOTS, exist_ok=True)
        name = a.value or "shot"
        path = os.path.join(SHOTS, f"{name}.png")
        with open(path, "wb") as f:
            f.write(run(["-s", a.serial, "exec-out", "screencap", "-p"]))
        print(path)
        return 0

    root = dump(a.serial)
    if a.cmd == "dump":
        print_tree(root)
        return 0

    if not a.value:
        sys.exit("需要给文本")
    hits = find_all(root, a.value)
    if not hits:
        sys.exit(f"没找到「{a.value}」")
    hit = hits[min(a.index, len(hits) - 1)]
    target = clickable_ancestor(hit, root)
    x, y = center(target)
    print(f"「{label(hit)}」 bounds={target.get('bounds')} center=({x},{y})")
    if a.cmd in ("tap", "tapidx"):
        run(["-s", a.serial, "shell", "input", "tap", str(x), str(y)])
        print("tapped")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
