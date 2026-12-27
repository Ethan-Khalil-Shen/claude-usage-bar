#!/bin/bash
# 编译 release 版命令行工具：.build/release/tecli
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --build-system native -c release "$@" 2>&1 | grep -v "has been deprecated and will be removed"
