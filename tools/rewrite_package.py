#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""rewrite_package.py <new-package> <out-dir>

Produce a fully package-renamed copy of the Dialer tree so the APK installs
as a user app WITHOUT conflicting with the system dialer (com.android.dialer).

Rewritten everywhere in text sources (.java/.kt/.aidl/.xml/.flags/.properties/
.bp and extension-less config files):
    com.android.dialer     -> <new-package>            (e.g. com.axion.dialer)
    com.android.incallui   -> <parent>.incallui        (e.g. com.axion.incallui)
    com.android.voicemail  -> <parent>.voicemail       (e.g. com.axion.voicemail)
This covers package/import statements, string literals (intent actions,
provider authorities, preference & channel ids, meta-data keys), manifest
components/authorities, custom-view tags in layouts, proguard keep rules and
Android.bp (--extra-packages, module name, privapp whitelist file/module).
Java sources are also relocated into the new package directory structure.

Intentionally untouched:
    com.android.contacts.common.*   (external shared-lib namespace, kept as an
                                     --extra-packages resource package)
    com.android.phone / .settings / .internal / volley / any foreign package
    android.provider.* / android.permission.* framework constants

Usage: rewrite_package.py com.axion.dialer out/pkg-rewrite
Exits non-zero if leftover old-prefix references are found.
"""
import re
import shutil
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
OURS = ("com.android.dialer", "com.android.incallui", "com.android.voicemail")
PATTERN = re.compile(
    r"(?<![A-Za-z0-9_])(com\.android\.(?:dialer|incallui|voicemail))(?![A-Za-z0-9_])")
TEXT_EXT = {".java", ".kt", ".aidl", ".xml", ".flags", ".properties", ".bp"}
SKIP_DIRS = {".git", "out", "libs", "tools"}


def is_text_file(p: Path) -> bool:
    if p.suffix in TEXT_EXT:
        return True
    # extension-less config files (e.g. proguard.flags already has .flags;
    # catch anything small & utf-8 decodable just in case)
    if p.suffix == "" and p.stat().st_size < 512 * 1024:
        try:
            p.read_text(encoding="utf-8")
            return True
        except UnicodeDecodeError:
            return False
    return False


def make_map(new_pkg: str) -> dict:
    parent = new_pkg.rsplit(".", 1)[0]
    return {
        "com.android.dialer": new_pkg,
        "com.android.incallui": f"{parent}.incallui",
        "com.android.voicemail": f"{parent}.voicemail",
    }


def rewrite_text(text: str, m: dict) -> str:
    out = PATTERN.sub(lambda mo: m[mo.group(1)], text)
    # safety net: never corrupt framework constant namespaces
    for new in m.values():
        tail = new.rsplit(".", 1)[-1]
        out = out.replace(f"android.provider.{tail}", "android.provider.")
        out = out.replace(f"android.permission.{tail}", "android.permission.")
    return out


def rel_parts(rel: Path, m: dict):
    """Relocate java/com/android/dialer/... -> java/com/axion/dialer/..."""
    parts = list(rel.parts)
    if parts and parts[0] == "java":
        s = "/".join(parts)
        for old, new in m.items():
            oldp = old.replace(".", "/") + "/"
            if oldp in s:
                s = s.replace(oldp, new.replace(".", "/") + "/")
                break
        parts = s.split("/")
    return parts


def iter_text_files(root: Path):
    for p in root.rglob("*"):
        if not p.is_file() or not is_text_file(p):
            continue
        if any(part in SKIP_DIRS for part in p.relative_to(root).parts):
            continue
        yield p


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    new_pkg = sys.argv[1]
    out_dir = Path(sys.argv[2]).resolve()
    if not re.fullmatch(r"[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*){1,4}", new_pkg):
        print(f"invalid package name: {new_pkg}", file=sys.stderr)
        return 2
    m = make_map(new_pkg)

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True)

    changed = written = 0
    for f in iter_text_files(REPO):
        rel = f.relative_to(REPO)
        text = f.read_text(encoding="utf-8", errors="surrogateescape")
        new = rewrite_text(text, m)
        dst = out_dir.joinpath(*rel_parts(rel, m))
        dst.parent.mkdir(parents=True, exist_ok=True)
        if new != text:
            changed += 1
        dst.write_text(new, encoding="utf-8", errors="surrogateescape")
        written += 1

    # copy binary/non-text files (pngs, jars, assets...) verbatim
    others = 0
    for p in REPO.rglob("*"):
        if not p.is_file():
            continue
        rel = p.relative_to(REPO)
        if any(part in SKIP_DIRS for part in rel.parts) or is_text_file(p):
            continue
        d = out_dir / rel
        d.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(p, d)
        others += 1

    # ---- Android.bp specifics ---------------------------------------------
    bp = out_dir / "Android.bp"
    if bp.exists():
        t = bp.read_text()
        # module name: keep it unique so it can coexist with system Dialer
        t = re.sub(r'name:\s*"Dialer"', f'name: "{new_pkg}"', t)
        # priv-app whitelist: AOSP-defined module for the old package; a
        # user-app build does not install one -> drop the required: entries.
        t = re.sub(r'\n\s*"privapp_whitelist_[^"]*",', '', t)
        # remove the trailing prebuilt_etc module for the whitelist xml
        t = re.sub(r'\nprebuilt_etc \{[^}]*privapp_whitelist[^}]*\}\n', '\n', t)
        bp.write_text(t)
    # also copy the (renamed) whitelist xml for reference / future use
    wl_old = REPO / "privapp_whitelist_com.android.dialer-ext.xml"
    if wl_old.exists():
        wl_new = out_dir / f"privapp_whitelist_{new_pkg}-ext.xml"
        wl_new.write_text(rewrite_text(wl_old.read_text(), m))

    # ---- sanity checks ----------------------------------------------------
    errs = []
    manifest = (out_dir / "AndroidManifest.xml").read_text()
    if f'package="{new_pkg}"' not in manifest:
        errs.append("AndroidManifest.xml package= not rewritten")
    leftovers = []
    for f in iter_text_files(out_dir):
        t = f.read_text(encoding="utf-8", errors="surrogateescape")
        for old in OURS:
            if re.search(rf"(?<![A-Za-z0-9_]){re.escape(old)}(?![A-Za-z0-9_])", t):
                leftovers.append(str(f.relative_to(out_dir)))
    if leftovers:
        errs.append(f"{len(leftovers)} files still contain old prefixes, "
                    f"e.g. {leftovers[:5]}")
    src_manifest = (REPO / "AndroidManifest.xml").read_text()
    fw_re = re.compile(r"android\.(provider|permission)\.([A-Za-z0-9_.]+)")
    fw_before = set(fw_re.findall(src_manifest))
    fw_after = set(fw_re.findall(manifest))
    # only names starting lowercase after provider./permission. could be ours
    def suspicious(s):
        return {n for k, n in s if n.split(".")[0][:1].islower()}
    diff = suspicious(fw_after) - suspicious(fw_before)
    if diff:
        errs.append(f"framework constants possibly corrupted: {sorted(diff)[:5]}")

    if errs:
        for e in errs:
            print("FAIL:", e, file=sys.stderr)
        return 1

    n_java = sum(1 for _ in out_dir.rglob("*.java"))
    print(f"OK: rewrote {changed}/{written} text files, copied {others} binary "
          f"files, {n_java} java sources under {out_dir}")
    print(f"applicationId : {new_pkg}")
    print(f"renamed pkgs  : {', '.join(sorted(m.values()))}")
    print(f"kept pkg      : com.android.contacts.common (resource-only)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
