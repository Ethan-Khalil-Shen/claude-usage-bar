#!/bin/bash
# 只有 Command Line Tools（没有 Xcode）时运行测试：用原生构建系统，并补上 swift-testing 的框架路径。
set -euo pipefail
cd "$(dirname "$0")/.."
FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
LIB=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
swift test --build-system native \
  -Xswiftc -F"$FW" -Xlinker -F"$FW" -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$LIB" "$@" 2>&1 \
  | grep -v "has been deprecated and will be removed"
