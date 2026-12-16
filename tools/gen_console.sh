#!/usr/bin/env bash
# 从桌面端控制台 HTML 生成 Android 侧 Dart 常量，保证双端 UI 单源。
# 用法：bash tools/gen_console.sh
set -u
cd "$(dirname "$0")/.." || exit 1
python3 - <<'PY'
import os
src='windows_app/ui/index.html'
dst='lib/core/console_page.g.dart'
s=open(src,encoding='utf-8').read()
assert "'''" not in s, "html 含三引号，需先处理"
hdr = ("/// 内置 Web 控制台页面（v1.8.0）。\n"
       "///\n"
       "/// ⚠️ 本文件由 tools/gen_console.sh 从 windows_app/ui/index.html 生成，请勿手改。\n"
       "/// 双端共用同一份控制台，改 UI 只改 windows_app/ui/index.html，再重新生成。\n")
open(dst,'w',encoding='utf-8').write(hdr + "const String qtConsoleHtml = r'''" + s + "''';\n")
print('generated', dst, os.path.getsize(dst), 'bytes')
PY
