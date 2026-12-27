#!/bin/bash
# 从 main 装正式版。
# ./build.sh --out 编的是草稿（Bundle ID local.claude-usage-bar.draft），签过名的可执行文件和装好的正式版不一样，
# 所以“装好的和安装前检查编的是同一份”比去掉签名的可执行文件（在拷贝上 codesign --remove-signature，不动原件）。
# 另外核对装好的 Info.plist 是正式版的 ID 和显示名，偏好设置（local.claude-usage-bar 域）的键装好以后一个不少。
# 1. 核对：仓库在 main、没有未提交的改动、main 是给的提交；装着的是给的提交编的（签过名的哈希）、是正式版的 ID、正在运行；
#    名字没用过（不覆盖记录文件夹里以前的安装记录）；回退副本、备份文件夹还没有
# 2. 记下偏好设置的键（只记键名，只读）
#    （加 --dry-run 时到这里为止：只打印装着的去掉签名以后的哈希和接下来会做什么，不退出 App、不拷、不备份、不编）
# 3. 装着的那份原样拷进 bench 的 installed-<装着的提交>/（cp -pR、diff -r、签名、锁定，说明.txt 加一段）
# 4. 退出装好的 App
# 5. 备份真实库（sqlite3 -readonly .backup → ClaudeUsageBar-backups.noindex/<yymmdd>-before-<名字>/；完整性、结构版本、每张表的行数，锁定）
# 6. ./build.sh（照常编、装）；装好的 Info.plist 是正式版的 ID 和显示名、去掉签名以后和安装前检查编的那份相同、签名有效
# 7. 用干净的环境打开，核对它打开的是真实库（而且只开了它）、环境变量干净、偏好设置的键没少（三条不对都退出码 1）
# 任何一步失败就停（App 可能保持退出，看输出）。装好以后接着跑安装后检查清单（最后会打印命令）。
# 用法：scripts/install-from-main.sh [--dry-run] <记录文件夹> <名字> <main 的提交（7–40 位）> <安装前检查打印的去掉签名以后的前 12 位>
#                                    <装着的提交（7–40 位）> <装着的签过名的前 12 位>
#   记录文件夹：已经有的、在仓库外面的文件夹；日志 install-<名字>.log、安装时刻、编译输出写在这里
#   名字：只用字母、数字和 -，比如 read-error；用在日志、备份文件夹的名字里
#   装着的提交和哈希：用上次安装时记下的提交，以及装着的可执行文件的 SHA-256 前 12 位
#   （shasum -a 256 ~/Applications/ClaudeUsageBar.app/Contents/MacOS/ClaudeUsageBar | cut -c1-12）
#   回退副本和库的备份放在仓库旁边的 ClaudeUsageBar-bench.noindex/、ClaudeUsageBar-backups.noindex/
# 临时文件（去签名用的拷贝、键名清单）放在 CUB_WORK（不设时用 $TMPDIR），用完删掉
set -euo pipefail
DRY=0
if [ "${1:-}" = --dry-run ]; then DRY=1; shift; fi
[ $# = 6 ] || { echo "用法：scripts/install-from-main.sh [--dry-run] <记录文件夹> <名字> <main 的提交> <去掉签名以后的前 12 位> <装着的提交> <装着的签过名的前 12 位>"; exit 2; }
RECORDS="$1"; NAME="$2"; MAIN="$3"; EXPECT_UNSIGNED="$4"; OLDCOMMIT="$5"; OLDEXPECT="$6"
case "${NAME}" in ''|*[!A-Za-z0-9-]*) echo "名字只用字母、数字和 -：${NAME}"; exit 2 ;; esac
# 十六进制的字符逐个列出、不写成区间：bash 3.2 按区域的排序比区间，zh_CN.UTF-8 下 a 到 f 的区间会放过大写的 A–E（2026-11-10 复查实测）
for h in "${EXPECT_UNSIGNED}" "${OLDEXPECT}"; do
  case "${h}" in [0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]) ;; *) echo "哈希要 12 位小写十六进制：${h}"; exit 2 ;; esac
done
for c in "${MAIN}" "${OLDCOMMIT}"; do  # 提交会拼进回退副本的文件夹名，只收 7–40 位小写十六进制
  case "${c}" in ''|*[!0123456789abcdef]*) echo "提交要写成 7–40 位小写十六进制：${c}"; exit 2 ;; esac
  [ "${#c}" -ge 7 ] && [ "${#c}" -le 40 ] || { echo "提交要写成 7–40 位小写十六进制：${c}"; exit 2; }
done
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
case "${RECORDS}" in /*) ;; *) RECORDS="${PWD}/${RECORDS}" ;; esac
case "/${RECORDS}/" in */../*) echo "记录文件夹的路径里不要有 ..：${RECORDS}"; exit 2 ;; esac
[ -d "${RECORDS}" ] || { echo "记录文件夹不存在：${RECORDS}"; exit 2; }
RECORDS="$(cd "${RECORDS}" && pwd)"
if in_repo "${RECORDS}"; then echo "记录文件夹不要放在仓库里面（会让仓库有未提交的改动）：${RECORDS}"; exit 2; fi
if [ "${DRY}" = 1 ]; then LOG="${RECORDS}/install-${NAME}-dry-run.log"; else LOG="${RECORDS}/install-${NAME}.log"; fi
exec > >(tee -a "${LOG}") 2>&1
echo "==== $(date '+%Y-%m-%d %H:%M:%S') scripts/install-from-main.sh $*"
B="$(dirname "${R}")/ClaudeUsageBar-bench.noindex"
KBASE="$(dirname "${R}")/ClaudeUsageBar-backups.noindex"
[ -f "${B}/说明.txt" ] || { echo "仓库旁边没有 bench（${B}/说明.txt），停"; exit 1; }
[ -d "${KBASE}" ] || { echo "仓库旁边没有备份的文件夹（${KBASE}），停"; exit 1; }
WORKBASE="${CUB_WORK:-${TMPDIR:-/tmp}}"
WORKBASE="${WORKBASE%/}"
[ -d "${WORKBASE}" ] || { echo "放临时文件的文件夹不存在：${WORKBASE}（设 CUB_WORK=<一个已经有的文件夹>）"; exit 1; }
case "/${WORKBASE}/" in */../*) echo "CUB_WORK 的路径里不要有 ..：${WORKBASE}"; exit 2 ;; esac
if in_repo "${WORKBASE}"; then echo "CUB_WORK 不要指到仓库里面（编译输出、几 G 的快照克隆会进仓库）：${WORKBASE}"; exit 2; fi
WORK="${WORKBASE}/install-${NAME}-$(date '+%H%M%S')"
STAMP=$(date '+%y%m%d')
K="${KBASE}/${STAMP}-before-${NAME}"
APP="${HOME}/Applications/ClaudeUsageBar.app"
BIN="${APP}/Contents/MacOS/ClaudeUsageBar"
DB="${HOME}/Library/Application Support/ClaudeUsageBar/efficiency.sqlite"
ROLLBACK="${B}/installed-${OLDCOMMIT}"
EPOCH_FILE="${RECORDS}/install-${NAME}-epoch.txt"
BUILD_LOG="${RECORDS}/install-${NAME}-build.txt"
OFFICIAL_ID=local.claude-usage-bar
OFFICIAL_NAME="Claude 用量"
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
prefkeys() {  # 偏好设置的键，一行一个（只读，不记值）
  defaults export "${OFFICIAL_ID}" - | python3 -I -c 'import plistlib, sys; print("\n".join(sorted(plistlib.loads(sys.stdin.buffer.read()))))'
}
plist_ok() {  # Info.plist 是正式版的 ID 和显示名
  [ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" = "${OFFICIAL_ID}" ] \
    && [ "$(plutil -extract CFBundleDisplayName raw "$1/Contents/Info.plist")" = "${OFFICIAL_NAME}" ]
}

# 1. 核对
[ "$(git -C "${R}" rev-parse --abbrev-ref HEAD)" = main ] && [ -z "$(git -C "${R}" status --porcelain)" ] || { echo "仓库不在 main 或有未提交的改动"; exit 1; }
case "$(git -C "${R}" rev-parse HEAD)" in "${MAIN}"*) ;; *) echo "main 现在是 $(git -C "${R}" rev-parse --short HEAD)，不是 ${MAIN}"; exit 1 ;; esac
OLDSHA=$(sha12 "${BIN}")
[ "${OLDSHA}" = "${OLDEXPECT}" ] || { echo "装着的可执行文件是 ${OLDSHA}，不是 ${OLDCOMMIT} 编的 ${OLDEXPECT}，停"; exit 1; }
plist_ok "${APP}" || { echo "装着的 Info.plist 不是正式版的（$(plutil -extract CFBundleIdentifier raw "${APP}/Contents/Info.plist")），停"; exit 1; }
pid0=$(pgrep -f "^${BIN}\$" || true)
[ -n "${pid0}" ] || { echo "装好的 App 没在运行，停（这份脚本照常是先退出正在运行的 App 再装）"; exit 1; }
[ ! -e "${K}" ] || { echo "备份文件夹已经有了：${K}"; exit 1; }
[ ! -e "${ROLLBACK}" ] || { echo "回退副本已经有了：${ROLLBACK}"; exit 1; }
[ ! -e "${EPOCH_FILE}" ] && [ ! -e "${BUILD_LOG}" ] || { echo "这个名字用过了（${EPOCH_FILE} 或 ${BUILD_LOG} 已经有了），换一个名字"; exit 1; }
[ ! -e "${WORK}" ] || { echo "临时文件夹已经有了：${WORK}"; exit 1; }
mkdir -p "${WORK}"
OLDUNSIGNED=$(unsigned12 "${BIN}" installed)
[ "$(sha12 "${BIN}")" = "${OLDSHA}" ] || { echo "装着的可执行文件的哈希变了（去签名应该只在拷贝上做），停"; exit 1; }
echo "main ${MAIN}；装着的 ${OLDSHA}（${OLDCOMMIT}，去掉签名以后 ${OLDUNSIGNED}，正式版的 ID）；要装成的去掉签名以后是 ${EXPECT_UNSIGNED}"
if [ "${OLDUNSIGNED}" = "${EXPECT_UNSIGNED}" ]; then echo "（装着的和要装的去掉签名以后一样：代码没变，这次装只是重装同一份）"; fi

# 2. 偏好设置的键
prefkeys > "${WORK}/prefkeys-before.txt"
echo "偏好设置的键：$(wc -l < "${WORK}/prefkeys-before.txt" | tr -d ' ') 个（只记键名）"

if [ "${DRY}" = 1 ]; then
  echo "--dry-run：到这里为止。真装时接着会："
  echo "  3 把装着的拷进 ${ROLLBACK}（锁定）"
  echo "  4 退出装好的 App（现在的进程：${pid0}）"
  echo "  5 备份真实库到 ${K}（锁定）"
  echo "  6 ./build.sh；装好的要是正式版的 Info.plist、去掉签名以后是 ${EXPECT_UNSIGNED}"
  echo "  7 用干净的环境打开，核对真实库、环境变量、偏好设置的键"
  echo "删掉临时文件：${WORK}（$(du -sh "${WORK}" | cut -f1)：键名清单，都是这个脚本建的）" && rm -rf "${WORK}"
  echo "--dry-run 的核对全过"
  exit 0
fi

# 3. 回退副本
mkdir -p "${ROLLBACK}"
cp -pR "${APP}" "${ROLLBACK}/"
diff -r "${APP}" "${ROLLBACK}/ClaudeUsageBar.app" > /dev/null
codesign --verify --deep --strict "${ROLLBACK}/ClaudeUsageBar.app"
chflags -R uchg "${ROLLBACK}"
cat >> "${B}/说明.txt" <<EOF

installed-${OLDCOMMIT}/（$(date '+%Y-%m-%d %H:%M') 加）：安装 main ${MAIN}（${NAME}）之前，~/Applications/ClaudeUsageBar.app 的原样拷贝（main ${OLDCOMMIT} 的代码，可执行文件 SHA-256 前 12 位 ${OLDSHA}，去掉签名以后 ${OLDUNSIGNED}；cp -pR 拷的，diff -r 逐个文件和当时装好的相同，签名有效）。只留作回退用，不要运行它（一运行就会被登记进 LaunchServices）。回退时先退出 App，把 ~/Applications/ClaudeUsageBar.app 移到别处，再把它复制回 ~/Applications。已锁定（chflags -R uchg）；不用了要删，先 chflags -R nouchg 这个文件夹（删之前先问用户）。
EOF
echo "回退副本：${ROLLBACK}（逐个文件相同，签名有效，已锁定）"

# 4. 退出装好的 App
pid=$(pgrep -f "^${BIN}\$" || true)
[ -n "${pid}" ] || { echo "装好的 App 没在运行，停"; exit 1; }
echo "$(date '+%T') 退出装好的 App（进程 ${pid}）"
kill -TERM "${pid}"
for _ in $(seq 1 20); do kill -0 "${pid}" 2>/dev/null || break; sleep 0.5; done
if kill -0 "${pid}" 2>/dev/null; then echo "10 秒没退出，KILL"; kill -KILL "${pid}"; sleep 1; fi
! kill -0 "${pid}" 2>/dev/null || { echo "还在运行，停"; exit 1; }
echo "$(date '+%T') 已退出"

# 5. 备份真实库
mkdir -p "${K}"
sqlite3 -readonly "${DB}" ".backup '${K}/efficiency.sqlite'"
ok=$(sqlite3 -readonly "${K}/efficiency.sqlite" "PRAGMA integrity_check")
[ "${ok}" = ok ] || { echo "备份的完整性检查不是 ok：${ok}"; exit 1; }
vs=$(sqlite3 -readonly "${DB}" "SELECT value FROM meta WHERE key='schema_version'"); vb=$(sqlite3 -readonly "${K}/efficiency.sqlite" "SELECT value FROM meta WHERE key='schema_version'")
echo "备份完整性 ok；大小 $(stat -f %z "${K}/efficiency.sqlite") 字节；结构版本：源 ${vs}，备份 ${vb}"
[ "${vs}" = "${vb}" ] && [ "${vb}" = 8 ] || { echo "结构版本不对（这份脚本按结构版本 8 写的；升结构的安装要另外看）"; exit 1; }
bad=0
for t in $(sqlite3 -readonly "${DB}" "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"); do
  a=$(sqlite3 -readonly "${DB}" "SELECT COUNT(*) FROM \"${t}\""); b=$(sqlite3 -readonly "${K}/efficiency.sqlite" "SELECT COUNT(*) FROM \"${t}\"")
  printf '  %-22s 源 %8s  备份 %8s\n' "${t}" "${a}" "${b}"
  [ "${a}" = "${b}" ] || bad=1
done
[ "${bad}" = 0 ] || { echo "行数对不上"; exit 1; }
cat > "${K}/说明.txt" <<EOF
$(date '+%Y-%m-%d %H:%M') 安装 main ${MAIN}（${NAME}）之前，真实库的备份：先退出装好的 App（可执行文件 ${OLDSHA}），
sqlite3 -readonly <真实库> ".backup <这里>"。完整性 ok，结构版本 ${vb}，每张表的行数和源库相同。留作回退用（只在库坏了时用）。
已锁定（chflags -R uchg）；不用了要删，先 chflags -R nouchg 这个文件夹（删之前先问用户）。
EOF
chflags -R uchg "${K}"
echo "备份锁定了：${K}"

# 6. 编、装
date +%s > "${EPOCH_FILE}"
echo "$(date '+%T') ./build.sh（安装时刻 $(cat "${EPOCH_FILE}")）"
(cd "${R}" && DEVELOPER_DIR=/Library/Developer/CommandLineTools ./build.sh > "${BUILD_LOG}" 2>&1) || { echo "build.sh 失败"; tail -20 "${BUILD_LOG}"; exit 1; }
plist_ok "${APP}" || { echo "装好的 Info.plist 不是正式版的（$(plutil -extract CFBundleIdentifier raw "${APP}/Contents/Info.plist")），停（还没打开；回退副本在 ${ROLLBACK}）"; exit 1; }
got=$(sha12 "${BIN}")
gotu=$(unsigned12 "${BIN}" new)
[ "$(sha12 "${BIN}")" = "${got}" ] || { echo "装好的可执行文件的哈希变了（去签名应该只在拷贝上做），停（还没打开）"; exit 1; }
echo "装好的可执行文件 SHA-256 前 12 位：${got}；去掉签名以后 ${gotu}（安装前检查编的那份去掉签名以后是 ${EXPECT_UNSIGNED}）"
[ "${gotu}" = "${EXPECT_UNSIGNED}" ] || { echo "去掉签名以后和安装前检查编的那份不一样，停（新版已经装上了，还没打开；回退副本在 ${ROLLBACK}）"; exit 1; }
codesign --verify --deep --strict "${APP}" || { echo "签名无效，停（新版已经装上了，还没打开；回退副本在 ${ROLLBACK}）"; exit 1; }
echo "签名有效；$(codesign -dv "${APP}" 2>&1 | grep '^Identifier=')；Info.plist 是正式版的（${OFFICIAL_ID}、${OFFICIAL_NAME}）"

# 7. 用干净的环境打开，核对用的是真实库
env -i HOME="${HOME}" USER="${USER}" LOGNAME="${LOGNAME:-${USER}}" SHELL=/bin/zsh TMPDIR="${TMPDIR}" PATH=/usr/bin:/bin:/usr/sbin:/sbin open "${APP}"
npid=""
for _ in $(seq 1 30); do npid=$(pgrep -f "^${BIN}\$" || true); [ -n "${npid}" ] && break; sleep 0.5; done
[ -n "${npid}" ] || { echo "15 秒内没看到新进程"; exit 1; }
for _ in $(seq 1 20); do if lsof -p "${npid}" 2>/dev/null | grep -q 'efficiency.sqlite$'; then break; fi; sleep 0.5; done
echo "$(date '+%T') 新进程 ${npid}；打开的库："
lsof -p "${npid}" 2>/dev/null | grep 'efficiency' | awk '{for (i = 9; i <= NF; i++) printf "%s%s", $i, (i < NF ? " " : "\n")}' | sort -u | sed 's/^/  /'
opened=$(lsof -p "${npid}" 2>/dev/null | awk '{for (i = 9; i <= NF; i++) printf "%s%s", $i, (i < NF ? " " : "\n")}' | grep -E '/efficiency[^/]*\.sqlite$' | sort -u || true)
if envkeys=$(ps eww -o command= -p "${npid}" | tr ' ' '\n' | grep -E '^(CUB_ENGINE_DB|CLAUDE_CODE_[A-Z_]*|CLAUDE_EFFORT)=' | cut -d= -f1 | sort -u | tr '\n' ' '); then :; else envkeys=""; fi
echo "环境变量里的 CUB_ENGINE_DB / CLAUDE_CODE_* / CLAUDE_EFFORT：${envkeys:-没有}"
prefkeys > "${WORK}/prefkeys-after.txt"
missing=$(comm -23 "${WORK}/prefkeys-before.txt" "${WORK}/prefkeys-after.txt" | tr '\n' ' ')
added=$(comm -13 "${WORK}/prefkeys-before.txt" "${WORK}/prefkeys-after.txt" | tr '\n' ' ')
echo "偏好设置的键：之前 $(wc -l < "${WORK}/prefkeys-before.txt" | tr -d ' ') 个，现在 $(wc -l < "${WORK}/prefkeys-after.txt" | tr -d ' ') 个；少了：${missing:-没有}；多了：${added:-没有}"
echo "删掉临时文件：${WORK}（$(du -sh "${WORK}" | cut -f1)：两份键名清单，都是这个脚本建的）" && rm -rf "${WORK}"
problems=""
[ "${opened}" = "${DB}" ] || problems="${problems}打开的库不只是真实库（${opened:-没看到真实库}）；"
[ -z "${envkeys}" ] || problems="${problems}环境变量里有 ${envkeys}；"
[ -z "${missing}" ] || problems="${problems}偏好设置少了键；"
[ -z "${problems}" ] || { echo "不对：${problems}App 已经装好、打开了，先别跑别的，告诉用户"; exit 1; }
EPOCH=$(cat "${EPOCH_FILE}")
echo "装好了（打开的是真实库、环境变量干净、偏好设置的键没少）。接着："
echo "  安装后检查清单（第 1、2、3、5、6 项）："
echo "    \"${R}/scripts/checklist-after-install.sh\" \"${RECORDS}/安装记录-$(date '+%y%m%d-%H%M')-${NAME}\" \"${ROLLBACK}/ClaudeUsageBar.app\""
echo "  第 4 项（过几分钟，等正在用的会话写进几条新的；第一行的第二个数应为 0，第二行两个数应相等）："
echo "    sqlite3 -readonly \"${DB}\" \"SELECT COUNT(*), SUM(documents IS NULL) FROM requests WHERE ts > ${EPOCH}; SELECT COUNT(*), SUM(has_usage) FROM replies WHERE ts > ${EPOCH}\""
