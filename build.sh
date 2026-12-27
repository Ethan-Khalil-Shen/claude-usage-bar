#!/bin/bash
# 编译 ClaudeUsageBar，安装到 ~/Applications/ClaudeUsageBar.app
# 加 --out <文件夹>：编到 <文件夹>/ClaudeUsageBar.app，不动装好的 App（测试、对比用）。这份是草稿，Bundle ID 是 local.claude-usage-bar.draft（见下面）
set -euo pipefail
cd "$(dirname "$0")"

APP="$HOME/Applications/ClaudeUsageBar.app"
DRAFT=0
# 只有不带参数才装正式版；别的写法（--out=…、少了或多了参数）一律报用法，免得打错了直接覆盖装好的 App
if [ $# -gt 0 ]; then
  if [ "$1" != "--out" ] || [ $# -ne 2 ] || [ -z "$2" ]; then
    echo "用法：./build.sh            （装正式版到 ~/Applications）" >&2
    echo "      ./build.sh --out <文件夹>（编草稿到别处，不动装好的 App）" >&2
    exit 1
  fi
  OUT="$2"
  # 草稿不能编到 ~/Applications 或它里面（会把装好的 App 换成草稿，或者编进装好的 App 里、弄坏它的签名）。
  # 带 .. 的不收：文件夹还不存在时认不准。相对路径从仓库算（上面 cd 过了，和原来一样）。
  case "/$OUT/" in */../*) echo "--out 的路径里不要有 ..：$OUT" >&2; exit 1 ;; esac
  case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
  # 从 OUT 往上找到第一个已经有的文件夹，再从它往上逐级比设备号和 inode：哪一级是 ~/Applications 就拒绝。
  # 不能比路径的字符串：2026-11-10 第一版用 pwd -P 比，bash 不改大小写，~/applications/ 没拦住
  OFFICIAL_DIR=$(/usr/bin/stat -L -f '%d:%i' "$HOME/Applications" 2>/dev/null || true)
  if [ -n "$OFFICIAL_DIR" ]; then
    D="$OUT"
    while [ ! -d "$D" ]; do D=$(dirname "$D"); done
    D=$(cd "$D" && pwd -P)
    while :; do
      if [ "$(/usr/bin/stat -L -f '%d:%i' "$D")" = "$OFFICIAL_DIR" ]; then
        echo "--out 不能指到 ~/Applications 或它里面：那是正式版的位置，装正式版不带 --out" >&2; exit 1
      fi
      if [ "$D" = / ]; then break; fi
      D=$(dirname "$D")
    done
  fi
  if [ -L "$OUT/ClaudeUsageBar.app" ]; then
    echo "--out 里的 ClaudeUsageBar.app 是符号链接，不编：$OUT/ClaudeUsageBar.app" >&2; exit 1
  fi
  APP="$OUT/ClaudeUsageBar.app"
  DRAFT=1
fi
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
# 草稿（--out 编的）换一个 Bundle ID 和显示名（2026-11-10）：被登记进 LaunchServices 也不会被当成正式版；
# 当成 App 打开时，偏好设置、引擎的库、windows.json、摘要的运行目录都用自己的（App 里按是不是正式版的 Bundle ID 分）。
# 命令行（--selftest、--dump-*）本来就用临时库，不受影响。签名在最后，这里改了照样签上；签过名的可执行文件因此和正式版的不一样，
# 要核对是不是同一份代码，比去掉签名的（在拷贝上 codesign --remove-signature，不动原件）。
# 正式版（不带 --out，装到 ~/Applications）不走这里，Info.plist 和仓库里的一样
if [ "$DRAFT" = 1 ]; then
  plutil -replace CFBundleIdentifier -string local.claude-usage-bar.draft "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Claude 用量 草稿" "$APP/Contents/Info.plist"
fi
# App 按 macOS 14 编；引擎照旧按 macOS 13 编，和 TokenEfficiencyCore/Package.swift 一致
TARGET="$(uname -m)-apple-macos14.0"
CORE_TARGET="$(uname -m)-apple-macos13.0"
# 引擎（TokenEfficiencyCore）先编成模块和静态库，放在 .build/core（不进 git）
CORE=".build/core"
mkdir -p "$CORE"
swiftc -parse-as-library -O -target "$CORE_TARGET" \
  -module-name TokenEfficiencyCore -emit-library -static -emit-module -emit-module-path "$CORE/TokenEfficiencyCore.swiftmodule" \
  -o "$CORE/libTokenEfficiencyCore.a" \
  TokenEfficiencyCore/Sources/TokenEfficiencyCore/*.swift
# 金额回归基准（2026-11-07）：testdata/golden-cost 的夹具（打过码的真实记录）和标准答案编进 App，给自检「金额回归基准」用。
# 夹具拼成一份（每个文件前面一行“=== 相对路径”），gzip 以后 base64；生成的文件在 .build（不进 git），每次编译都重新生成
GOLDEN="testdata/golden-cost"
GOLDEN_SWIFT=".build/GoldenCostData.swift"
golden_archive() {
  (cd "$GOLDEN/projects" && find . -type f -name '*.jsonl' | LC_ALL=C sort | while IFS= read -r f; do
    printf '=== %s\n' "${f#./}"; cat "$f"; done)
}
# 先赋给变量：命令替换放在 printf 的参数里时，里面出错 set -e 管不到
GOLDEN_SETTINGS=$(base64 < "$GOLDEN/settings.txt" | tr -d '\n')
GOLDEN_EXPECTED=$(base64 < "$GOLDEN/expected-dump-cost.txt" | tr -d '\n')
GOLDEN_ARCHIVE=$(golden_archive | gzip -n -9 | base64 | tr -d '\n')
{
  echo "// build.sh 从 $GOLDEN 生成的，不要手改"
  printf 'let goldenCostSettingsBase64 = "%s"\n' "$GOLDEN_SETTINGS"
  printf 'let goldenCostExpectedBase64 = "%s"\n' "$GOLDEN_EXPECTED"
  printf 'let goldenCostArchiveBase64 = "%s"\n' "$GOLDEN_ARCHIVE"
} > "$GOLDEN_SWIFT"
swiftc -parse-as-library -O -target "$TARGET" \
  -I "$CORE" -L "$CORE" -lTokenEfficiencyCore -lsqlite3 \
  -o "$APP/Contents/MacOS/ClaudeUsageBar" \
  main.swift Cost.swift Windows.swift Panel.swift PanelGeometry.swift PanelAppearance.swift SettingsWindow.swift \
  TestCopy.swift CostCache.swift \
  DetailWindow.swift HistoryWindow.swift HistoryFixtures.swift PanelEfficiency.swift SummaryGenerator.swift \
  ClaudeCalls.swift ReviewUI.swift ReviewSelfTest.swift CrossSessionUI.swift CrossSessionSelfTest.swift \
  TokenRenewal.swift "$GOLDEN_SWIFT"
codesign --force --sign - "$APP"
echo "已生成：$APP"
