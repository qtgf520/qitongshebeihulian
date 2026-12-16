#!/usr/bin/env python3
"""源码包打包脚本（qtlink 发版用）。

用法： python3 tools/pack_src.py 1.8.0
产物： /storage/emulated/0/Download/qitongshebeihulian/qtlink-src-vVERSION.zip

过滤原则（v1.7.0 踩坑后固化）：
- 全局排除建置/依赖/编辑器缓存：.git build .dart_tool node_modules .backup .gradle .idea ephemeral
- android/ 下只带源码相关，排除 build/.gradle/app/build/.kotlin 与 local.properties/key.properties
- 以及任何 *.bak*、jks、keystore、token 文件
"""
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SKIP_DIRS = {'.git', 'build', '.dart_tool', 'node_modules', '.backup',
             '.gradle', '.idea', 'ephemeral', '.kotlin', '__pycache__'}

# android/ 下仍需排除的相对路径前缀
SKIP_PATH_PREFIXES = (
    'android/build/',
    'android/.gradle/',
    'android/app/build/',
    'android/.kotlin/',
)

SKIP_EXACT = {
    'android/local.properties',
    'android/key.properties',
}

SKIP_EXT = {'.jks', '.keystore', '.apk', '.exe', '.zip', '.log'}

# 敏感串扫描（命中即报警）
# 注意：正则用 'x-access-' + 'token' 拼接写法，避免本文件自身被自己的规则命中。
PATTERNS = [
    (re.compile(rb'ghp_[A-Za-z0-9]{20,}'), 'GitHub token'),
    (re.compile(rb'github_pat_[A-Za-z0-9_]{20,}'), 'GitHub PAT'),
    (re.compile(rb'-----BEGIN [A-Z ]*PRIVATE KEY-----'), 'private key'),
    (re.compile(rb'(?i)password\s*[=:]\s*["\'][^"\']{6,}'), 'hardcoded password'),
    (re.compile(rb'x-access-' + rb'token:[^@\s]+@'), 'token in URL'),
]


def should_skip(rel: str) -> bool:
    if rel in SKIP_EXACT:
        return True
    for p in SKIP_PATH_PREFIXES:
        if rel.startswith(p):
            return True
    parts = rel.split('/')
    if any(p in SKIP_DIRS for p in parts[:-1]):
        return True
    base = parts[-1]
    if '.bak' in base:
        return True
    ext = os.path.splitext(base)[1].lower()
    if ext in SKIP_EXT:
        return True
    return False


def main() -> int:
    version = sys.argv[1] if len(sys.argv) > 1 else 'dev'
    out_dir = '/storage/emulated/0/Download/qitongshebeihulian'
    os.makedirs(out_dir, exist_ok=True)
    out = f'{out_dir}/qtlink-src-v{version}.zip'

    entries = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, ROOT).replace(os.sep, '/')
            if should_skip(rel):
                continue
            entries.append((full, rel))

    entries.sort(key=lambda x: x[1])

    suspicious = []
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for full, rel in entries:
            try:
                with open(full, 'rb') as f:
                    data = f.read()
            except OSError as e:
                print(f'  skip(unreadable) {rel}: {e}')
                continue
            for pat, label in PATTERNS:
                if pat.search(data):
                    suspicious.append((rel, label))
            z.writestr(rel, data)

    size = os.path.getsize(out)
    print(f'OK {out}')
    print(f'  files={len(entries)} bytes={size:,}')
    if suspicious:
        print(f'  ⚠️ suspicious={suspicious}')
    else:
        print('  suspicious=[] (零敏感命中)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
