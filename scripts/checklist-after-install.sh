#!/bin/bash
# 安装后检查清单。
# 第 4 项（装好以后新进库的数据）要等几分钟，单独查（scripts/install-from-main.sh 最后会打印命令）。
# 1 装好的程序 --selftest（拷到 .app 外面跑）；引擎测试 TEC_REAL_DATA=1
# 2 同一份快照（会话记录的 APFS 克隆，放在临时文件夹，跑完删掉）上回退副本和新版的 --dump-cost 逐字相同（都用临时库，同一个 --now）
# 3 库：结构版本、新建的表（只读）
# 5 真实库的只读副本上 tecli check（tecli 按仓库现在的引擎重新编）
# 6 装好的程序 --dump-windows 最后五行
# 任何一步出错就停；对比不一样时照样往下做，最后列出来、退出码 1。
# 用法：scripts/checklist-after-install.sh <结果文件夹（还不存在，放在仓库外面）> <回退副本的 .app（bench 的 installed-<提交>/ClaudeUsageBar.app）>
# 临时文件放在 CUB_WORK（不设时用 $TMPDIR），跑完删掉
set -euo pipefail
[ $# = 2 ] && [ -n "$1" ] && [ -n "$2" ] || { echo "用法：scripts/checklist-after-install.sh <结果文件夹> <回退副本的 .app>"; exit 2; }
OUTDIR="$1"; OLDAPP="$2"
case "${OUTDIR}" in /*) ;; *) OUTDIR="${PWD}/${OUTDIR}" ;; esac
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
APP="${HOME}/Applications/ClaudeUsageBar.app"
NEWBIN="${APP}/Contents/MacOS/ClaudeUsageBar"
DB="${HOME}/Library/Application Support/ClaudeUsageBar/efficiency.sqlite"
WORK="${WORKBASE}/checklist-$(date '+%H%M%S')"
[ ! -e "${OUTDIR}" ] || { echo "结果文件夹已经有了：${OUTDIR}"; exit 1; }
[ ! -e "${WORK}" ] || { echo "临时文件夹已经有了：${WORK}"; exit 1; }
[ -x "${NEWBIN}" ] || { echo "没有装好的 App：${NEWBIN}"; exit 1; }
[ -x "${OLDAPP}/Contents/MacOS/ClaudeUsageBar" ] || { echo "回退副本不是编好的 ClaudeUsageBar.app：${OLDAPP}"; exit 1; }
[ -f "${DB}" ] || { echo "没有真实库：${DB}"; exit 1; }
mkdir -p "${OUTDIR}" "${WORK}"
problems=()
echo "结果：${OUTDIR}；临时文件：${WORK}（跑完删掉，都是这个脚本建的）"

# 1. 自检、引擎测试
cp "${NEWBIN}" "${WORK}/new-bin"
if (cd "${WORK}" && "${WORK}/new-bin" --selftest > "${OUTDIR}/1-selftest.txt" 2>&1); then st=0; else st=$?; fi
pass=$(grep -c '^通过' "${OUTDIR}/1-selftest.txt" || true); fail=$(grep -c '^失败' "${OUTDIR}/1-selftest.txt" || true)
echo "1a 装好的程序 --selftest：退出码 ${st}，通过 ${pass} 项，失败 ${fail} 项"
[ "${st}" = 0 ] && [ "${fail}" = 0 ] || problems+=("自检有失败")
if (cd "${R}" && TEC_REAL_DATA=1 DEVELOPER_DIR=/Library/Developer/CommandLineTools TokenEfficiencyCore/scripts/test.sh > "${OUTDIR}/1-engine-tests.txt" 2>&1); then et=0; else et=$?; fi
echo "1b 引擎测试（TEC_REAL_DATA=1）：退出码 ${et}；$(grep -o 'Test run with [0-9]* tests in [0-9]* suites [a-z]*' "${OUTDIR}/1-engine-tests.txt" | tail -1)"
if grep -q 'GoldenBillingTests\|金额' "${OUTDIR}/1-engine-tests.txt"; then echo "   （含 GoldenBillingTests）"; fi
[ "${et}" = 0 ] || problems+=("引擎测试有失败")

# 2. 同一份快照上 --dump-cost
mkdir -p "${WORK}/snap"
cp -c -R "${HOME}/.claude/projects" "${WORK}/snap/projects"
echo "2  快照：$(find "${WORK}/snap/projects" -name '*.jsonl' | wc -l | tr -d ' ') 个会话记录文件（APFS 克隆）"
cp "${OLDAPP}/Contents/MacOS/ClaudeUsageBar" "${WORK}/old-bin"
NOW=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
"${WORK}/old-bin" --dump-cost --projects "${WORK}/snap/projects" --now "${NOW}" > "${OUTDIR}/2-dump-cost-old.txt" 2>&1
"${WORK}/new-bin" --dump-cost --projects "${WORK}/snap/projects" --now "${NOW}" > "${OUTDIR}/2-dump-cost-new.txt" 2>&1
if cmp -s "${OUTDIR}/2-dump-cost-old.txt" "${OUTDIR}/2-dump-cost-new.txt"; then
  echo "   回退副本和新版的 --dump-cost 逐字相同（$(wc -l < "${OUTDIR}/2-dump-cost-new.txt" | tr -d ' ') 行，--now ${NOW}）"
else
  echo "   --dump-cost 不一样："; diff "${OUTDIR}/2-dump-cost-old.txt" "${OUTDIR}/2-dump-cost-new.txt" | head -20 || true
  problems+=("--dump-cost 不一样")
fi

# 3. 库（只读）
echo "3  库：结构版本 $(sqlite3 -readonly "${DB}" "SELECT value FROM meta WHERE key='schema_version'")；新版建的表：$(sqlite3 -readonly "${DB}" "SELECT group_concat(name, '、') FROM sqlite_master WHERE type='table' AND name IN ('prompt_reviews','llm_call_failures','llm_cost_archive','unknown_record_types')")" | tee "${OUTDIR}/3-tables.txt"
sqlite3 -readonly "${DB}" "SELECT key, substr(value, 1, 80) FROM meta" > "${OUTDIR}/3-meta.txt"

# 5. tecli check（真实库的只读副本）
(cd "${R}/TokenEfficiencyCore" && DEVELOPER_DIR=/Library/Developer/CommandLineTools scripts/build.sh > "${OUTDIR}/5-tecli-build.txt" 2>&1)
sqlite3 -readonly "${DB}" ".backup '${WORK}/db-copy.sqlite'"
"${R}/TokenEfficiencyCore/.build/release/tecli" check --db "${WORK}/db-copy.sqlite" --no-sync > "${OUTDIR}/5-tecli-check.txt" 2>&1
echo "5  tecli check：$(head -1 "${OUTDIR}/5-tecli-check.txt")"
if grep -q '⚠' "${OUTDIR}/5-tecli-check.txt"; then problems+=("tecli check 有 ⚠"); grep '⚠' "${OUTDIR}/5-tecli-check.txt" | head -5; fi
grep -E 'PDF 块数却未知' "${OUTDIR}/5-tecli-check.txt" | head -2 | sed 's/^/   /' || true

# 6. --dump-windows
"${NEWBIN}" --dump-windows > "${OUTDIR}/6-dump-windows.txt" 2>&1
echo "6  --dump-windows 最后五行："; tail -5 "${OUTDIR}/6-dump-windows.txt" | sed 's/^/   /'
[ "$(tail -5 "${OUTDIR}/6-dump-windows.txt" | grep -c '✓')" = 5 ] || problems+=("--dump-windows 最后五行不全是 ✓")

# 收尾：删掉这个脚本建的临时文件（快照是克隆，删了不影响会话记录）；先列出删什么、多大
echo "删掉临时文件：${WORK}（$(du -sh "${WORK}" | cut -f1)：快照克隆、两个可执行文件的拷贝、库的副本）" && rm -rf "${WORK}"
if [ ${#problems[@]} = 0 ]; then echo "检查清单（第 1、2、3、5、6 项）全过；第 4 项单独查"; else echo "有问题：${problems[*]}"; exit 1; fi
