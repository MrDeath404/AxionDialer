#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The LineageOS Project
# SPDX-License-Identifier: Apache-2.0
"""merge_res.py <src-root> <merged-dir> <resdir1> [resdir2 ...]

Copy resource dirs into a merged overlay tree, emulating AAPT2's last-wins
override semantics (Android.bp resource_dirs order = override order).
Same-name files in later dirs replace earlier ones; values/ XML files are
copied like any other file (AAPT2 itself merges them with last-wins, so a
plain file copy per name is correct as long as we keep only the LAST one).
"""
import shutil
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    src_root = Path(sys.argv[1])
    merged = Path(sys.argv[2])
    resdirs = sys.argv[3:]
    merged.mkdir(parents=True, exist_ok=True)
    copied = 0
    for rel in resdirs:
        d = src_root / rel
        if not d.is_dir():
            print(f"[warn ] missing res dir: {rel}", file=sys.stderr)
            continue
        for f in d.rglob("*"):
            if f.is_file():
                target = merged / f.relative_to(d)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(f, target)  # overwrite => last wins
                copied += 1
    print(f"[build] merged {copied} resource files from {len(resdirs)} dirs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
