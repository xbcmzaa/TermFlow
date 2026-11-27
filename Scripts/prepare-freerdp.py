#!/usr/bin/env python3
"""组装 TermFlow 内置 FreeRDP 运行时。

来源：Homebrew bottle（只下载、不安装），仅取 sdl-freerdp 的精确依赖闭包，
重写为 @loader_path 相对引用，输出到 Vendor/FreeRDP/。

用法：
    python3 Scripts/prepare-freerdp.py

产物：
    Vendor/FreeRDP/sdl-freerdp
    Vendor/FreeRDP/lib/*.dylib
    Vendor/FreeRDP/LICENSE

说明：
- 需要本机可执行 brew（用于下载 bottle，不会安装到系统）。
- 中间文件在 .temp/freerdp-deps/，可安全删除。
- 依赖版本随 Homebrew 上游变化；重建后请重新确认 THIRD_PARTY_NOTICES.md。
"""

import glob
import hashlib
import os
import re
import shutil
import subprocess
import sys

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.expanduser("~/Library/Caches/Homebrew/downloads")
WORK = os.path.join(ROOT_DIR, ".temp", "freerdp-deps")
FREERDP_FORMULA = "freerdp"
FREERDP_VERSION = "3.33.0"  # 目标版本；升级需同步 Package.swift / THIRD_PARTY_NOTICES.md
OUT = os.path.join(ROOT_DIR, "Vendor", "FreeRDP")

# TF-PUBLIC-SOURCE-02：可选 bottle 校验清单（格式：<sha256>  <bottle 文件名>）。
# 未提供该文件时仅告警，不伪造上游校验值。
BOTTLE_CHECKSUM_FILE = os.path.join(ROOT_DIR, "Scripts", "freerdp-bottle.sha256")
USED_BOTTLES = {}

# sdl-freerdp 的直接依赖（其余由脚本递归发现）
FORMULAE = [
    "ffmpeg", "jansson", "libcbor", "libfido2", "libusb",
    "libx11", "libxext", "openssl@4", "sdl3", "sdl3_ttf", "uriparser",
]


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def expected_checksums():
    table = {}
    if os.path.exists(BOTTLE_CHECKSUM_FILE):
        with open(BOTTLE_CHECKSUM_FILE, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split()
                if len(parts) >= 2:
                    table[parts[-1]] = parts[0].lower()
    return table


def verify_bottle(path):
    name = os.path.basename(path)
    actual = sha256_of(path)
    expected = expected_checksums().get(name)
    if expected is None:
        print(f"  [warn] {name}: 未在 Scripts/freerdp-bottle.sha256 中找到校验值，跳过校验")
    elif actual != expected:
        sys.exit(f"校验失败：{name}\n  期望 {expected}\n  实际 {actual}")
    else:
        print(f"  [ok] {name} sha256={actual[:12]}…")


def bottle_file(formula):
    cands = glob.glob(os.path.join(CACHE, f"*--{formula}--*.bottle*.tar.gz"))
    return max(cands, key=os.path.getmtime) if cands else None


def fetch(formula):
    print(f"  fetch {formula}")
    run(["brew", "fetch", "--force", formula])


def extract(formula):
    dest = os.path.join(WORK, formula)
    if os.path.exists(os.path.join(dest, ".ok")):
        return dest
    if not bottle_file(formula):
        fetch(formula)
    bottle = bottle_file(formula)
    if not bottle:
        print(f"  [skip] {formula}: 无可用 bottle")
        return None
    USED_BOTTLES[formula] = bottle
    verify_bottle(bottle)
    os.makedirs(dest, exist_ok=True)
    subprocess.run(["tar", "-xzf", bottle, "-C", dest], check=True)
    open(os.path.join(dest, ".ok"), "w").close()
    return dest


def formula_root(formula, dest):
    subs = glob.glob(os.path.join(dest, "*", "*"))
    return subs[0] if subs else dest


def deps_of(path):
    out = run(["otool", "-L", path]).stdout
    return [line.strip().split(" (")[0] for line in out.splitlines()[1:] if line.strip()]


def main():
    if run(["which", "brew"]).returncode != 0:
        sys.exit("未找到 brew：请先安装 Homebrew")

    print("== 下载并解包依赖 ==")
    roots = {}
    queue = list(FORMULAE)
    seen = set()
    while queue:
        formula = queue.pop()
        if formula in seen:
            continue
        seen.add(formula)
        dest = extract(formula)
        if not dest:
            continue
        root = formula_root(formula, dest)
        roots[formula] = root
        for lib in glob.glob(os.path.join(root, "**", "*.dylib"), recursive=True):
            for dep in deps_of(lib):
                m = re.match(r"@@HOMEBREW_(?:PREFIX|CELLAR)@@/(?:opt/)?([^/]+)/", dep)
                if not m:
                    continue
                name = m.group(1)
                if name != FREERDP_FORMULA and name not in seen and name not in queue:
                    queue.append(name)

    freerdp_root = formula_root(FREERDP_FORMULA, extract(FREERDP_FORMULA))
    if not freerdp_root or not os.path.isdir(freerdp_root):
        sys.exit("freerdp bottle 解包失败")

    def resolve(dep):
        if dep.startswith("@rpath/"):
            name = dep.split("/", 1)[1]
            p = os.path.join(freerdp_root, "lib", name)
            if os.path.exists(p):
                return p
            hits = glob.glob(os.path.join(WORK, "**", "lib", name), recursive=True)
            return max(hits, key=os.path.getmtime) if hits else None
        if dep.startswith("@@HOMEBREW_PREFIX@@/opt/freerdp/lib/"):
            p = os.path.join(freerdp_root, "lib", dep.rsplit("/", 1)[1])
            return p if os.path.exists(p) else None
        if dep.startswith("@@HOMEBREW_CELLAR@@/freerdp/"):
            p = os.path.join(freerdp_root, dep.split("/", 3)[3])
            return p if os.path.exists(p) else None
        m = re.match(r"@@HOMEBREW_(?:PREFIX|CELLAR)@@/(?:opt/)?([^/]+)/(?:[^/]+/)?(lib/.+)$", dep)
        if not m:
            return None
        formula, rel = m.group(1), m.group(2)
        hits = glob.glob(os.path.join(WORK, formula, "**", rel), recursive=True)
        return max(hits, key=os.path.getmtime) if hits else None

    print("== 计算依赖闭包 ==")
    bin_src = os.path.join(freerdp_root, "bin", "sdl-freerdp")
    seed = [bin_src] + [os.path.join(freerdp_root, "lib", n) for n in (
        "libfreerdp-client3.3.dylib", "libfreerdp3.3.dylib", "libwinpr3.3.dylib")]
    seen_files, stack, edges = set(), [p for p in seed if os.path.exists(p)], {}
    while stack:
        path = stack.pop()
        if path in seen_files:
            continue
        seen_files.add(path)
        for dep in deps_of(path):
            if dep.startswith(("/usr/lib", "/System", "@loader_path", "@executable_path")):
                continue
            target = resolve(dep)
            if not target:
                continue
            edges.setdefault(path, []).append((dep, target))
            if target not in seen_files:
                stack.append(target)

    print("== 输出 Vendor/FreeRDP ==")
    if os.path.isdir(OUT):
        shutil.rmtree(OUT)
    os.makedirs(os.path.join(OUT, "lib"), exist_ok=True)

    shutil.copy2(bin_src, os.path.join(OUT, "sdl-freerdp"))
    os.chmod(os.path.join(OUT, "sdl-freerdp"), 0o755)

    names = {}
    for src in sorted(seen_files):
        if src == bin_src:
            continue
        name = os.path.basename(src)
        dst = os.path.join(OUT, "lib", name)
        shutil.copy2(src, dst)
        os.chmod(dst, 0o755)
        names[src] = name

    for src, name in names.items():
        dst = os.path.join(OUT, "lib", name)
        for old, target in edges.get(src, []):
            run(["install_name_tool", "-change", old, f"@loader_path/{names[target]}", dst])
        run(["install_name_tool", "-id", f"@loader_path/{name}", dst])
    for old, target in edges.get(bin_src, []):
        run(["install_name_tool", "-change", old, f"@loader_path/lib/{names[target]}",
             os.path.join(OUT, "sdl-freerdp")])

    license_src = os.path.join(freerdp_root, "LICENSE")
    if os.path.exists(license_src):
        shutil.copy2(license_src, os.path.join(OUT, "LICENSE"))

    # TF-PUBLIC-SOURCE-02：记录实际使用的 bottle 与 SHA-256，供分发审计与可复现核对
    manifest = os.path.join(OUT, "BUILD-DEPENDENCIES.txt")
    with open(manifest, "w", encoding="utf-8") as fh:
        fh.write(f"# FreeRDP runtime bottles (target FreeRDP {FREERDP_VERSION})\n")
        for formula in sorted(USED_BOTTLES):
            bottle = USED_BOTTLES[formula]
            fh.write(f"{formula}\t{os.path.basename(bottle)}\t{sha256_of(bottle)}\n")

    print("== ad-hoc 签名 ==")
    for lib in glob.glob(os.path.join(OUT, "lib", "*.dylib")):
        run(["codesign", "--force", "-s", "-", lib])
    run(["codesign", "--force", "-s", "-", os.path.join(OUT, "sdl-freerdp")])

    total = sum(os.path.getsize(p) for p in glob.glob(os.path.join(OUT, "**", "*"), recursive=True)
                if os.path.isfile(p))
    print(f"完成：{1 + len(names)} 个文件，{total / 1024 / 1024:.1f} MB → {OUT}")


if __name__ == "__main__":
    main()