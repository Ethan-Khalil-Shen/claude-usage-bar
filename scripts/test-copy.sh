#!/bin/bash
# 测试副本：Bundle ID local.claude-usage-bar.test，显示名「Claude 用量 测试版」。和装好的正式版互不影响：
#   - 设置存在它自己的 Bundle ID 下，不碰正式版的设置；
#   - 用单独的主目录运行（CFFIXED_USER_HOME=<文件夹>/home）：会话记录、窗口记录（2026-11-10 起是 windows.local.claude-usage-bar.test.json）、
#     引擎的库、开机自启都在那里，
#     读不到你真实的 Claude Code 记录，所以金额是 $0.00、面板上没有窗口；
#   - 不读钥匙串、不联网，额度是固定的假数据（5 小时 42%）。
# 用法：
#   scripts/test-copy.sh build <文件夹>          编到 <文件夹>/ClaudeUsageBarTest.app（用 ./build.sh --out，不动装好的 App）
#   scripts/test-copy.sh run <文件夹> [参数…]     用单独的主目录在后台启动，打印进程号；参数照传（例如 --test-panel hidden）。
#   scripts/test-copy.sh clean <文件夹>          退出测试副本，从系统登记里注销，删掉它的设置和这里生成的文件
#   <文件夹>不能是 ~/Applications 或它里面（大小写不同也认），路径里不能有 ..（2026-11-11 起）
# 测试副本直接在访达里双击、或者不用这个脚本启动时，它会直接退出（不碰正式版的数据）。
# 第一次点测试副本面板上的卡片时，macOS 会问「控制终端」权限（Bundle ID 和正式版不同，要单独授权）。
set -euo pipefail
cd "$(dirname "$0")/.."

TEST_ID="local.claude-usage-bar.test"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
usage() { awk '/^# 用法：/ { on = 1 } /^# 测试副本直接/ { on = 0 } on' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }
[ $# -ge 2 ] && [ -n "$2" ] || usage
CMD="$1"; DIR="${2%/}"; shift 2
[ -n "$DIR" ] || usage   # 不接受空的、或者只有 / 的文件夹
APP="$DIR/ClaudeUsageBarTest.app"
BIN="$APP/Contents/MacOS/ClaudeUsageBar"
running() { pgrep -f "^$BIN" || true; }

# <文件夹>不能是 ~/Applications 或它里面（2026-11-11 用户要的）：build 会先 rm -rf <文件夹>/ClaudeUsageBar.app，指到 ~/Applications
# 就是删掉装好的 App；run、clean 也不该在那里建、删东西。和 build.sh 的拦截一样（改一处两处一起改）：
# 带 .. 的不收；相对路径从仓库算（上面 cd 过了）；从<文件夹>往上找到第一个已经有的文件夹，再逐级比设备号和 inode（不比字符串：
# bash 的 pwd -P 不改大小写，~/applications 认不出），哪一级是 ~/Applications 就拒绝。在删、建任何东西之前做
refuse_applications() {
  local out="$1" official d
  case "/$out/" in */../*) echo "文件夹的路径里不要有 ..：$out" >&2; exit 1 ;; esac
  case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
  official=$(/usr/bin/stat -L -f '%d:%i' "$HOME/Applications" 2>/dev/null || true)
  [ -n "$official" ] || return 0
  d="$out"
  while [ ! -d "$d" ]; do d=$(dirname "$d"); done
  d=$(cd "$d" && pwd -P)
  while :; do
    if [ "$(/usr/bin/stat -L -f '%d:%i' "$d")" = "$official" ]; then
      echo "文件夹不能是 ~/Applications 或它里面：那是装正式版的地方（${out}）" >&2; exit 1
    fi
    if [ "$d" = / ]; then break; fi
    d=$(dirname "$d")
  done
}
refuse_applications "$DIR"

case "$CMD" in
  build)
    mkdir -p "$DIR"
    rm -rf "${DIR:?}/ClaudeUsageBarTest.app" "${DIR:?}/ClaudeUsageBar.app"
    ./build.sh --out "$DIR" > "$DIR/build.log" 2>&1 || { cat "$DIR/build.log" >&2; exit 1; }
    mv "$DIR/ClaudeUsageBar.app" "$APP"
    plutil -replace CFBundleIdentifier -string "$TEST_ID" "$APP/Contents/Info.plist"
    plutil -replace CFBundleName -string "ClaudeUsageBarTest" "$APP/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "Claude 用量 测试版" "$APP/Contents/Info.plist"
    codesign --force --sign - "$APP" 2>/dev/null
    echo "已生成：$APP"
    ;;
  run)
    [ -x "$BIN" ] || { echo "还没有测试副本：先运行 scripts/test-copy.sh build $DIR" >&2; exit 1; }
    [ -z "$(running)" ] || { echo "测试副本已经在运行（进程号 $(running | tr '\n' ' ')）" >&2; exit 1; }
    mkdir -p "$DIR/home"
    CFFIXED_USER_HOME="$(cd "$DIR/home" && pwd)" nohup "$BIN" "$@" > "$DIR/run.log" 2>&1 &
    echo "已启动测试副本：进程号 $!（主目录 $DIR/home）"
    ;;
  clean)
    for pid in $(running); do kill -TERM "$pid" 2>/dev/null || true; done
    for _ in $(seq 1 20); do [ -z "$(running)" ] && break; sleep 0.5; done
    for pid in $(running); do kill -KILL "$pid" 2>/dev/null || true; done
    [ -d "$APP" ] && "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
    defaults delete "$TEST_ID" >/dev/null 2>&1 || true
    rm -rf "${HOME:?}/Library/Saved Application State/${TEST_ID:?}.savedState" "${HOME:?}/Library/Caches/${TEST_ID:?}" \
           "${HOME:?}/Library/HTTPStorages/${TEST_ID:?}" "${HOME:?}/Library/HTTPStorages/${TEST_ID:?}.binarycookies"
    # 只删这个脚本生成的东西；文件夹空了再删文件夹
    rm -rf "${DIR:?}/ClaudeUsageBarTest.app" "${DIR:?}/home" "${DIR:?}/build.log" "${DIR:?}/run.log"
    rmdir "$DIR" 2>/dev/null || true
    echo "已清理测试副本（${DIR}）"
    ;;
  *) usage ;;
esac
