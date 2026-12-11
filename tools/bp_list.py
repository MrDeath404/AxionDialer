#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The LineageOS Project
# SPDX-License-Identifier: Apache-2.0
"""bp_list.py <Android.bp> <key> [--strip PREFIX]

Print one entry per line of the string_list `key` found in the FIRST
Soong module block (android_app) of the given .bp file. Handles nested
brackets and trailing commas. Used by build-user.sh.
"""
import re
import sys


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    path, key = sys.argv[1], sys.argv[2]
    strip = None
    if "--strip" in sys.argv:
        strip = sys.argv[sys.argv.index("--strip") + 1]

    text = open(path, encoding="utf-8").read()
    # find `key: [` ... matching `]` with depth tracking
    m = re.search(rf"\b{re.escape(key)}:\s*\[", text)
    if not m:
        return 0
    i = m.end()
    depth = 1
    start = i
    while i < len(text) and depth > 0:
        c = text[i]
        if c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
        i += 1
    body = text[start:i - 1]
    for item in re.findall(r'"((?:[^"\\]|\\.)*)"', body):
        if strip and item.startswith(strip):
            item = item[len(strip):].strip()
        if item:
            print(item)
    return 0


if __name__ == "__main__":
    sys.exit(main())
