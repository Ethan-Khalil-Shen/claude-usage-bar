#!/bin/bash
# 安装之前的检查。不碰装好的 App 和真实库
# （只读真实的会话记录做快照）。./build.sh --out 编的是草稿（Bundle ID local.claude-usage-bar.draft），签过名的可执行文件和正式版的
# 不一样，所以最后打印“去掉签名以后”的 SHA-256 前 12 位（在拷贝上 codesign --remove-signature，不动原件），给 scripts/install-from-main.sh 用。
# 0. 仓库干净；默认要在 main 上（加 --allow-branch 可以在分支上跑，只当合并前的核对，结果不能拿去装）
# 1. 编到临时文件夹（./build.sh --out），核对它是草稿的 ID；可执行文件拷到 .app 外面跑 --selftest
# 2. 引擎测试 TEC_REAL_DATA=1
# 3. 同一份快照（会话记录的 APFS 克隆，放在临时文件夹，跑完删掉）上，装着的版本和这次编的 --dump-cost 逐字相同（都用临时库，同一个 --now）
# 4. 这次编的 --dump-windows 最后五行（只读，临时库）
# 5. 打印这次编的可执行文件：签过名的、去掉签名以后的前 12 位；装着的去掉签名以后的前 12 位（是不是同一份代码，只作参考）
# 任何一步出错就停。用法：scripts/check-before-install-unsigned.sh [--allow-branch] <结果文件夹（还不存在，放在仓库外面）>
# 临时文件放在 CUB_WORK（不设时用 $TMPDIR），跑完删掉
set -euo pipefail
ALLOW_BRANCH=0
if [ "${1:-}" = --allow-branch ]; then ALLOW_BRANCH=1; shift; fi
[ $# = 1 ] && [ -n "$1" ] || { echo "用法：scripts/check-before-install-unsigned.sh [--allow-branch] <结果文件夹>"; exit 2; }
OUTDIR="$1"
case "${OUTDIR}" in /*) ;; *) OUTDIR="${PWD}/${OUTDIR}" ;; esac  # 后面会 cd 到仓库里写结果，相对路径先变成绝对的
R="$(cd "$(dirname "$0")/.." && pwd)"
# $1（绝对路径，可以还不存在）在仓库里面（含仓库本身）就返回 0：从它往上找到第一个已经有的文件夹，再逐级比设备号和 inode，
# 大小写不同、符号链接都认得出（不比字符串：bash 的 pwd 不改大小写）。带 .. 的路径在调用之前就拒绝
in_repo() {
  # 它是在 if 里调用的，set -e 管不到里面：每一步失败都要自己退出，不然进不去的文件夹会让下面一直在 . 上打转（2026-11-11 复查实测）
  local d p repo
  repo=$(/usr/bin/stat -L -f '%d:%i' "${R}") && [ -n "${repo}" ] || { echo "读不到仓库的设备号和 inode：${R}" >&2; exit 2; }
  d="$1"
  while [ ! -d "${d}" ]; do d=$(dirname "${d}"); done
  p=$(cd -P "${d}" && /bin/pwd -P) && [ -n "${p}" ] || { echo "进不去：${d}，没法判断在不在仓库里" >&2; exit 2; }
  d="${p}"
  while :; do
    if [ "$(/usr/bin/stat -L -f '%d:%i' "${d}")" = "${repo}" ]; then return 0; fi
    if [ "${d}" = / ]; then return 1; fi
    d=$(dirname "${d}")
  done
}
case "/${OUTDIR}/" in */../*) echo "结果文件夹的路径里不要有 ..：${OUTDIR}"; exit 2 ;; esac
if in_repo "${OUTDIR}"; then echo "结果文件夹不要放在仓库里面（会让仓库有未提交的改动）：${OUTDIR}"; exit 2; fi
WORKBASE="${CUB_WORK:-${TMPDIR:-/tmp}}"
WORKBASE="${WORKBASE%/}"
[ -d "${WORKBASE}" ] || { echo "放临时文件的文件夹不存在：${WORKBASE}（设 CUB_WORK=<一个已经有的文件夹>）"; exit 1; }
case "/${WORKBASE}/" in */../*) echo "CUB_WORK 的路径里不要有 ..：${WORKBASE}"; exit 2 ;; esac
if in_repo "${WORKBASE}"; then echo "CUB_WORK 不要指到仓库里面（编译输出、几 G 的快照克隆会进仓库）：${WORKBASE}"; exit 2; fi
WORK="${WORKBASE}/before-install-$(date '+%H%M%S')"
INSTALLED="${HOME}/Applications/ClaudeUsageBar.app/Contents/MacOS/ClaudeUsageBar"
[ ! -e "${OUTDIR}" ] || { echo "结果文件夹已经有了：${OUTDIR}"; exit 1; }
[ ! -e "${WORK}" ] || { echo "临时文件夹已经有了：${WORK}"; exit 1; }
[ -x "${INSTALLED}" ] || { echo "没有装好的 App：${INSTALLED}"; exit 1; }
[ -z "$(git -C "${R}" status --porcelain)" ] || { echo "仓库有未提交的改动"; exit 1; }
BRANCH=$(git -C "${R}" rev-parse --abbrev-ref HEAD)
if [ "${BRANCH}" != main ]; then
  [ "${ALLOW_BRANCH}" = 1 ] || { echo "仓库不在 main（在 ${BRANCH}）；合并前在分支上核对要加 --allow-branch"; exit 1; }
fi
sha12() { shasum -a 256 "$1" | cut -c1-12; }
unsigned12() {  # 在拷贝上去掉签名再算 SHA-256 前 12 位，不动原件
  local tmp h
  tmp="${WORK}/unsigned-$2"
  cp "$1" "${tmp}" || return 1
  codesign --remove-signature "${tmp}" || return 1
  h=$(shasum -a 256 "${tmp}" | cut -c1-12) || return 1
  rm -f "${tmp}"
  [ "${#h}" = 12 ] || return 1
  printf '%s\n' "${h}"
}
mkdir -p "${OUTDIR}" "${WORK}"
echo "${BRANCH} $(git -C "${R}" rev-parse --short HEAD)；结果：${OUTDIR}；临时文件：${WORK}（跑完删掉，都是这个脚本建的）"
[ "${BRANCH}" = main ] || echo "（不在 main：这次的结果只当合并前的核对，不能拿去装）"

# 1. 编、自检
(cd "${R}" && DEVELOPER_DIR=/Library/Developer/CommandLineTools ./build.sh --out "${WORK}/out" > "${OUTDIR}/1-build.txt" 2>&1)
NEWAPP="${WORK}/out/ClaudeUsageBar.app"
NEWBIN="${NEWAPP}/Contents/MacOS/ClaudeUsageBar"
id=$(plutil -extract CFBundleIdentifier raw "${NEWAPP}/Contents/Info.plist")
[ "${id}" = local.claude-usage-bar.draft ] || { echo "编出来的 Bundle ID 是 ${id}，不是草稿的 local.claude-usage-bar.draft，停"; exit 1; }
cp "${NEWBIN}" "${WORK}/new-bin"
(cd "${WORK}" && "${WORK}/new-bin" --selftest > "${OUTDIR}/1-selftest.txt" 2> "${OUTDIR}/1-selftest-stderr.txt")
echo "1 编好了（Bundle ID ${id}）；自检：通过 $(grep -c '^通过' "${OUTDIR}/1-selftest.txt") 项，失败 $(grep -c '^失败' "${OUTDIR}/1-selftest.txt" || true) 项，$(grep -c '^【' "${OUTDIR}/1-selftest.txt") 组；标准错误 $(wc -l < "${OUTDIR}/1-selftest-stderr.txt" | tr -d ' ') 行"

# 2. 引擎测试
(cd "${R}" && TEC_REAL_DATA=1 DEVELOPER_DIR=/Library/Developer/CommandLineTools TokenEfficiencyCore/scripts/test.sh > "${OUTDIR}/2-engine-tests.txt" 2>&1)
echo "2 引擎测试：$(grep -o 'Test run with [0-9]* tests in [0-9]* suites [a-z]*' "${OUTDIR}/2-engine-tests.txt" | tail -1)"

# 3. 同一份快照上 --dump-cost
mkdir -p "${WORK}/snap"
cp -c -R "${HOME}/.claude/projects" "${WORK}/snap/projects"
cp "${INSTALLED}" "${WORK}/installed-bin"
NOW=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
"${WORK}/installed-bin" --dump-cost --projects "${WORK}/snap/projects" --now "${NOW}" > "${OUTDIR}/3-dump-cost-installed.txt" 2>&1
"${WORK}/new-bin" --dump-cost --projects "${WORK}/snap/projects" --now "${NOW}" > "${OUTDIR}/3-dump-cost-new.txt" 2>&1
if cmp -s "${OUTDIR}/3-dump-cost-installed.txt" "${OUTDIR}/3-dump-cost-new.txt"; then
  echo "3 --dump-cost：装着的和这次编的逐字相同（$(wc -l < "${OUTDIR}/3-dump-cost-new.txt" | tr -d ' ') 行，快照 $(find "${WORK}/snap/projects" -name '*.jsonl' | wc -l | tr -d ' ') 个文件，--now ${NOW}）"
else
  echo "3 --dump-cost 不一样，停："; diff "${OUTDIR}/3-dump-cost-installed.txt" "${OUTDIR}/3-dump-cost-new.txt" | head -20 || true
  exit 1
fi

# 4. --dump-windows（这次编的，只读）
"${WORK}/new-bin" --dump-windows > "${OUTDIR}/4-dump-windows.txt" 2>&1
echo "4 --dump-windows 最后五行："; tail -5 "${OUTDIR}/4-dump-windows.txt" | sed 's/^/   /'
[ "$(tail -5 "${OUTDIR}/4-dump-windows.txt" | grep -c '✓')" = 5 ] || { echo "最后五行不全是 ✓，停"; exit 1; }

# 5. 哈希
SIGNED=$(sha12 "${NEWBIN}")
UNSIGNED=$(unsigned12 "${NEWBIN}" new)
INSTALLED_UNSIGNED=$(unsigned12 "${INSTALLED}" installed)
[ "$(sha12 "${NEWBIN}")" = "${SIGNED}" ] || { echo "这次编的可执行文件的哈希变了（去签名应该只在拷贝上做），停"; exit 1; }
echo "5 这次编的可执行文件：签过名的 ${SIGNED}（草稿的签名，只作记录）；去掉签名以后的前 12 位：${UNSIGNED}"
if [ "${UNSIGNED}" = "${INSTALLED_UNSIGNED}" ]; then
  echo "  装着的去掉签名以后也是 ${INSTALLED_UNSIGNED}：和装着的是同一份代码"
else
  echo "  装着的去掉签名以后是 ${INSTALLED_UNSIGNED}：代码和装着的不一样（要装新代码时就是这样）"
fi
# 收尾：删掉这个脚本建的临时文件（快照是克隆，删了不影响会话记录）；先列出删什么、多大
echo "删掉临时文件：${WORK}（$(du -sh "${WORK}" | cut -f1)：编译输出、快照克隆、两个可执行文件的拷贝）" && rm -rf "${WORK}"
if [ "${BRANCH}" = main ]; then
  echo "安装前的检查全过；给 scripts/install-from-main.sh 的是去掉签名以后的 ${UNSIGNED}"
else
  echo "安装前的检查全过（在分支 ${BRANCH} 上跑的，只当合并前的核对；要装的话，合并以后在 main 上重跑这个脚本，用那次打印的哈希）"
fi
