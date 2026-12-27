# TokenEfficiencyCore

Claude Code Token 效率分析的核心部分（非界面部分）。这是一个独立的 Swift Package（最低 macOS 13），不依赖 ClaudeUsageBar 的任何代码。ClaudeUsageBar 2026-10-30 起用它算金额，2026-11-06 起记会话历史，2026-11-08 起有会话历史窗口和效率（怎么用见下面第 6 节）。

它做这些事：
- 读取 `~/.claude/projects` 下的会话记录，增量解析；
- 去重和对账；
- 切分 episode（含两类斜杠命令）；
- 还原每次请求的上下文；
- 按两种口径统计 token；
- 浪费分类、episode 指标、纠正检测和可疑标记，每个判定带依据；
- 会话历史（结构版本 8 起）：记下宿主交来的窗口（一个 claude 进程一个窗口）和它用过的会话，按窗口、按会话汇总用量、活跃时长和概要；
- 效率那一行：一次算完几个窗口的有效、浪费、携带和可疑轮次，按数据版本缓存；
- 摘要和评审：点按钮时现读会话文件给出材料，存结果和每次调用的花费（删结果不删账）；
- 跨会话（视图 ④）：近 30 天按天、按会话的汇总，现在还不认识的记录类型；
- 把结果存进 SQLite，对外提供查询和订阅接口；请求级明细保留 90 天，更早的只留汇总。

**不做**界面，也不调用 LLM：摘要、评审由宿主调 `claude -p`，引擎只给材料、存结果。具体规则以本包的源码为准。

## 目录

```
Package.swift
Sources/TokenEfficiencyCore/
  Models.swift        对外的数据类型：TokenUsage、SessionSummary、EpisodeMetrics、RequestRecord……
  Analysis.swift      浪费分析的数据类型（SessionAnalysis、WasteJudgment……）、规则参数 AnalysisRules、指纹和关键词工具
  Classifier.swift    按会话做浪费分类、实测 token 分摊、episode 指标、纠正检测
  AnalysisAPI.swift   analysis(sessionId:) 等对外接口、prompt 预览
  Retention.swift     保留策略：过期会话转成汇总
  Engine.swift        TokenEfficiencyEngine：配置、回填、刷新、订阅
  Queries.swift       查询接口和诊断
  FileAnalyzer.swift  单个文件的增量解析：去重、请求分类、上下文还原、episode、斜杠命令
  RawJSON.swift       轻量 JSON 解析：字符串和数字只记字节位置
  Canonical.swift     规范化 JSON 和 SHA-256（和 Claude Code 的消息哈希一致）、图片尺寸
  Files.swift         流式读行、找会话文件、判断会话是否在运行
  SQLite.swift / Store.swift  SQLite 封装、表结构和写入
  Keys.swift          哈希和 ID 存成 64 位整数（库的紧凑编码）
  PDFScan.swift       PDF 扫描：补上结构版本 6 留下的旧行的 PDF 块数
  History.swift       会话历史（结构版本 8 起）：记窗口，按窗口和会话汇总，摘要的存取，补文件名和第一条 prompt
  Efficiency.swift    效率那一行：一次算完几个窗口，analysisVersions() 当缓存键
  SummaryInput.swift  生成摘要的材料：点「生成摘要」时现读会话文件
  ReviewInput.swift   评审的材料：点「评审」时现读一轮
  Reviews.swift       评审的结果、没成功的 claude 调用、删掉的结果的花费（三张表）
  CrossSession.swift  跨会话（视图 ④）：近 30 天按天、按会话的汇总，未识别的记录类型
Sources/tecli/main.swift      命令行工具
Tests/TokenEfficiencyCoreTests/  单元测试（swift-testing）
scripts/build.sh  scripts/test.sh
scripts/compare_billing.py    对账（旧的读文件代码删了以后已经不适用；金额回归见 `testdata/golden-cost`）
scripts/score_corrections.py  给纠正标注清单算精确度和召回
```

## 构建和测试

两个脚本按 Command Line Tools 写。2026-11-06 起这台电脑装了 Xcode，默认的工具链换成了 Xcode 的，所以运行时前面加 `DEVELOPER_DIR=/Library/Developer/CommandLineTools`（`test.sh` 写死了 Command Line Tools 里 swift-testing 的框架路径；没在 Xcode 的工具链上试过）：
- `scripts/build.sh`：用原生构建系统编译 release 版，产物是 `.build/release/tecli`。Swift 6.4 默认的构建系统在这里初始化失败，所以要加 `--build-system native`，脚本里已经加好了。
- `scripts/test.sh`：运行全部单元测试。脚本补上了 Command Line Tools 里 swift-testing 的框架路径。
  - `TEC_REAL_DATA=1 scripts/test.sh` 会另外用本机真实的会话记录核对一遍（只看数字）。
  - 用 `TEC_REAL_ROOT=<目录>` 可以指定别的会话目录。

```bash
DEVELOPER_DIR=/Library/Developer/CommandLineTools scripts/build.sh
DEVELOPER_DIR=/Library/Developer/CommandLineTools scripts/test.sh
```

## 命令行工具 tecli

```bash
.build/release/tecli sync            # 回填 / 增量读取到最新，打印耗时、CPU、内存峰值（迁移来的库接着做 PDF 扫描、补文件名和第一条 prompt）
.build/release/tecli pdf-scan        # 只做 PDF 扫描（补上结构版本 6 留下的旧行的 PDF 块数），打印耗时、CPU 和计数
.build/release/tecli sessions        # 每个会话的 token 汇总（原始和加权，主线程 + 子 agent）
.build/release/tecli episodes 4efb   # 一个会话的 episode 指标（参数是会话 ID 前缀）
.build/release/tecli requests 4efb   # 一个会话的请求和还原出的上下文大小
.build/release/tecli reconcile       # 每个会话的对账
.build/release/tecli daily --days 7  # 按天汇总
.build/release/tecli check           # 诊断：解析是否完整、还原大小和 token 的相关系数、上下文估算准确度、文件名空着的编辑、第一条 prompt 空着的会话
.build/release/tecli watch --interval 20 --duration 600   # 定时增量读取，结束时打印 CPU 占用
.build/release/tecli report 4efb     # 浪费分类汇总、episode 指标和可疑标记、纠正、每个判定的依据（--limit N 只列前 N 条判定）
.build/release/tecli prune --days 90 # 把最后活动超过 90 天的会话换成汇总
.build/release/tecli dbstats         # 数据库文件的大小和 10 KB 以上的表、索引的大小（只读文件，不打开引擎）
.build/release/tecli history --days 7  # 会话历史：最近 N 天的窗口和不在任何窗口里的会话（加 --titles 才有标题和第一条 prompt 的开头）
.build/release/tecli history-backfill  # 只做“补文件名和第一条 prompt”（结构版本 7 迁移来的库），打印耗时、CPU 和计数
```

调试用（不在帮助里）：
- `tecli _billing --db <库> --root <目录>`：引擎的原始计费记录，每个文件里每条回复一行、每本账一行（只有 ID、路径和数字），给 `scripts/compare_billing.py` 对账用（旧的读文件代码删了以后已经不适用；金额回归见 `testdata/golden-cost`）。
- `tecli _canon <JSON 文件> <输出文件>`：把一个 JSON 文件编成规范化字节写到另一个文件，和别的实现逐字节比对。
- `tecli _verify-blobs`：重算全部 blob 的规范化哈希，看能复现多少。
- `tecli _label-corrections --sessions a,b,c --until <ISO 时间> --out <文件>`：把几个会话里亲手输入的 prompt 列成纠正标注清单（Markdown，每条前 80 个字，`--chars` 可改），只写本地文件，终端只打印条数；`--json` 只打印判定，没有原文。
- `python3 -I scripts/score_corrections.py <清单>`：标完后算正式规则、弱信号、两层合并各自的精确度和召回，只输出计数和行号。

- 除了 `prune`、`dbstats` 和 `_` 开头的调试命令（`_label-corrections` 的 `--json` 见上面），每个命令都可以加 `--json` 输出 JSON，方便和 ClaudeUsageBar 的数字逐项对比。
- 查询命令（`sessions`、`report`、`check`、`history` 这些）不带 `--no-sync` 时，会先把 `--root` 的会话记录读进 `--db`，也就是会写库；只查已有的库就加 `--no-sync`（ClaudeUsageBar 安装后查真实库的副本就是这样）。`sync` 另有 `--fresh`（先删掉数据库，从头回填）、`--qos background|utility|user`（回填优先级，默认 background）、`--no-cache`（读文件不进系统页缓存）。
- `--weights <JSON 文件>` 用另一组额度权重（`WeightTable` 格式的 JSON 文件的路径）算一遍，只用来比较，不改默认值。默认权重的缓存读取按模型区分：Opus 5.5、Sonnet 5.5 是 0.05，Fable 5.1、Mythos 5.1 是 0.025，其他 0.1（2026-10-29 按官方定价页）。
- `check` 还报“文件还在、PDF 块数却未知的行”（`Diagnostics.unknownDocumentRowsInExistingFiles`），应为 0：块数未知只该出现在文件已删的会话里。PDF 扫描还没做完时，待扫描的文件里也会有，单独列出（`unknownDocumentRowsPendingScan`）；扫过的文件里还有，就打“⚠”报出来。
- `check` 的相关系数分两种：按文件分开算和合在一起算，都只作参考。真实数据测试（`TEC_REAL_DATA=1 scripts/test.sh`）的门槛 2026-10-30 起是：
  - 还原完整：没还原的哈希不超过请求数的 0.1%，缓存断点越界 0 条；
  - 以前一条为基准的估算误差，全部请求合在一起，不含图片和 PDF、含图片或 PDF 两组（结构版本 7 起 PDF 和图片一样分组）各自中位数 ≤ 1%、90 分位 ≤ 5%；
  - 每个会话（不含图片和 PDF、样本不少于 20 条）误差中位数 ≤ 2%；
  - 另外这几样要是 0 或者都成立：解析失败的行 0、未识别的记录类型 0（ClaudeUsageBar 安装后确认有没有新类型，靠的就是这一条）、文件还在而 PDF 块数未知的行 0、对账全部成立、每个会话各类别加未分析等于加权合计。
- 默认的数据库在 `~/Library/Application Support/TokenEfficiencyCore/efficiency.sqlite`，可以用 `--db` 指定别的位置；会话目录可以用 `--root` 指定。
- 输出里只有数字、会话 ID 和目录名，没有对话内容。`report` 例外地显示每轮 prompt 的前 30 个字（回到会话文件现读；每轮的 prompt 库里只存哈希，只有第一条另存了前 60 个字，见下面「存盘内容」）和 Read / Edit / Write 的文件名；不显示 Bash 命令原文。
- `sessions` 加 `--titles` 会显示 Claude Code 自动起的会话标题；`history` 加 `--titles` 还显示第一条 prompt 的开头。

**和 ClaudeUsageBar 对比时注意口径**：
- 这里只算 Claude 回复，按 `message.id` 去重。
- fork 子 agent 带来的回复副本不重复计。
- API 报错时的占位回复和非 Claude 模型（如 DeepSeek）不计入。
- 会话结束时 `cost-state` 账本里的后台调用不在这里。
- `tecli daily --json` 的按天用量可以直接对照 ClaudeUsageBar 的 7 天明细。

## 接口设计

ClaudeUsageBar 只通过下面这些接口用它（2026-10-30 接入，见第 6 节）。

### 1. 创建引擎

```swift
import TokenEfficiencyCore

var config = TokenEfficiencyEngine.Configuration.standard()
config.databaseURL = appSupport.appendingPathComponent("efficiency.sqlite")   // 宿主自己的目录
config.liveSessions = { registry.liveSessionIDs() }   // 宿主已有的“哪些会话在运行”；不给就读 ~/.claude/sessions
let engine = try TokenEfficiencyEngine(configuration: config)
```

`Configuration` 的字段：

| 字段 | 默认值 | 说明 |
|---|---|---|
| `projectRoots` | `~/.claude/projects`（加上 `$CLAUDE_CONFIG_DIR/projects`） | 会话记录的根目录 |
| `databaseURL` | `~/Library/Application Support/TokenEfficiencyCore/efficiency.sqlite` | 统计结果存放位置 |
| `sessionsDirectory` | `~/.claude/sessions` | 判断会话是否在运行 |
| `weights` | `WeightTable.standard`（输入 1、5 分钟缓存写 1.25、1 小时缓存写 2、输出 5；缓存读按模型：Opus 5.5、Sonnet 5.5 是 0.05，Fable 5.1、Mythos 5.1 是 0.025，其他 0.1） | 额度估算的权重，可以按模型名前缀区分 |
| `backfillQoS` | `.background` | 首次回填的优先级（能效核） |
| `pauseBetweenFiles` / `pauseEveryBytes` | 0.05 秒 / 32 MB | 回填时每读完一个有新内容的文件、或每 32 MB 暂停一下（没变的文件不停，2026-10-29 起） |
| `commitEveryBytes` | 8 MB | 每处理这么多提交一次事务（结果和偏移一起提交） |
| `refreshInlineLimit` | 1 MB | 刷新时第一次见到、比这个大的文件交给后台回填 |
| `bypassPageCache` | false | 读文件不进系统页缓存（测量冷启动时用；tecli 的 `--no-cache`） |
| `liveSessions` | nil | 宿主提供正在运行的会话 ID |
| `liveSessionStates` | nil | 宿主提供正在运行的会话及其状态（busy / idle），优先于 `liveSessions` |
| `analysisRules` | `AnalysisRules.standard` | 浪费分类、纠正检测和可疑标记的阈值和关键词（见 `Sources/TokenEfficiencyCore/Analysis.swift`） |
| `detailRetentionDays` | 90 | 请求级明细保留的天数；nil 表示不删 |
| `excludedCwdPrefixes` | `[]` | 这些目录下的会话不出现在查询结果里（如评审用的临时目录） |
| `excludedProjectDirectoryPrefixes` | `[]` | 找会话文件时跳过名字以这些开头的项目目录（名字是 cwd 编码以后的）。ClaudeUsageBar 用它跳过生成摘要、评审的临时目录，会话统计和计费都在找文件这一层排除（2026-11-07） |
| `autoStartPDFScan` | true | 回填结束后自动开始 PDF 扫描（只有从结构版本 6 迁移来的库才有要扫的）；tecli 里关掉 |
| `autoStartHistoryBackfill` | true | 回填结束后自动补结构版本 7 留下的旧行的文件名和第一条 prompt；测试里可以关掉、手动调 |

### 2. 读取：回填和刷新

```swift
engine.startBackfill(progress: { p in … }, completion: { p in … })   // 启动时调用一次；已读到最新的文件会跳过
engine.refresh { changes in … }                                      // 宿主在已有的定时器里调用
engine.refreshSync(sessions: ["<会话 ID>", …])                        // 只读这几个会话的文件（窗口面板用）
```

- **引擎自己不开定时器**。空闲时 `refresh()` 只列目录、做 `stat`，不读文件，也不碰数据库。
- **`startBackfill`**：在后台优先级逐个文件处理。会话按最近活动从新到旧排；同一会话里先处理主文件，再按创建时间处理子 agent。没变的文件直接跳过、不暂停，所以平常启动时的补读很快。
- **回复归属的核对**：每读完一批新数据（回填结束、刷新读到新内容时），核对 requestRef 不在本文件的回复归谁（见下面“没有请求记录的回复”）。
- **`refresh`**：只读各文件新增的完整行。第一次见到、又比较大的文件，交给后台回填。
- **`refresh(sessions:)` / `refreshSync(sessions:)`**（2026-10-30 加）：只读这几个会话的文件——主记录和 `subagents/` 里的子 agent 记录（含 fork 出来的），找文件的规则和全量刷新一样（有测试保证两边找到的文件相同）。
  - 不列其他会话的目录，也不 stat 其他会话的文件。ClaudeUsageBar 的窗口面板每次刷新用它，金额刷新仍用全量的 `refresh`。
  - 没见过的会话（新开的窗口、/clear 后的新会话）到各个项目目录里找一次，找到后记住；还没有文件的会话跳过。
- **同步版本**：`backfillSync()`、`refreshSync()`、`refreshSync(sessions:)` 阻塞调用的线程，在后台队列上用：ClaudeUsageBar 的金额刷新用 `refreshSync()`，窗口面板用 `refreshSync(sessions:)`；命令行工具和测试也用。不要在主线程上调（见第 6 节）。
- **PDF 扫描**（结构版本 7 起，`PDFScan.swift`）：从版本 6 迁移来的库，旧行的 PDF 块数是未知（NULL）。回填结束后自动开始补扫（`Configuration.autoStartPDFScan`，默认开；tecli 里关掉，只在 `sync`、`pdf-scan` 里同步跑完）。
  - 后台低优先级：一个会话一个任务，放在读取队列上，和回填、刷新排队；优先级和回填一样。
  - 按会话判断：会话里还在的文件有一个含 PDF，就把这个会话还在的文件全部从头重新解析（fork 子 agent 继承来的 PDF 一起算对）；没有 PDF 的把旧行补成 0。文件已经被删掉的没法重新解析，块数留着未知，`files.pdf_scan` 记为 -1。
  - 一个会话的改动在一个事务里：查询的一方要么看到扫描前的，要么看到扫完的。
  - 可以中断：`stopPDFScan()`，或者退出程序；进度按文件记，下次接着扫。`pdfScanPending`、`pdfScanReport()`（累计的会话数、读了多少、耗时、CPU）可以查进度；`pdfScanSync()` 是同步版。
  - 补成 0 时丢掉这个会话缓存在内存里的解析器（不然正在写的会话之后的新请求会沿用扫描前的“未知”，2026-10-31 装好后发现）。每次开始扫描前还会检查：已经扫过的文件里如果还有块数未知的行，这些文件重新扫（会话里有已删文件的不算，那里是真的未知），`PDFScanReport.filesRescanned` 记重新扫了几个。
  - 2026-10-31 在真实库的副本上（38 个会话、146 个文件）：1 个会话有 PDF、重新解析（19 MB），37 个补成 0；找 PDF 读了 2.26 GB。后台优先级下进程 11–18 秒、CPU 4–5 秒、内存峰值 19 MB；前台优先级 3.9 秒、CPU 1.7 秒。

### 3. 查询

| 方法 | 返回 | 用途 |
|---|---|---|
| `sessions(activeSince:)` | `[SessionSummary]` | 菜单栏面板每个终端一行：会话标题、项目路径、主线程和子 agent 的用量（按模型）、加权合计、对账、episode 数、compact 次数、斜杠命令、是否在运行 |
| `session(id:)` | `SessionSummary?` | 一个会话 |
| `episodes(sessionId:)` | `[EpisodeMetrics]` | 详情窗口和 Prompt 检查器：每个 episode 的开始方式（typed / queued / 斜杠命令及命令名 / 开头）、用量（含它派生的子 agent）、请求状态计数、工具调用、报错、权限拒绝、系统触发的轮次、插话 |
| `episode(sessionId:index:)` | `EpisodeMetrics?` | 一个 episode |
| `requests(sessionId:)` | `[RequestRecord]` | 时间线：每次请求的状态、所属 episode、还原出的消息数和字符数、估算 token、图片数、缓存有效期、回复 usage、cache_miss_reason |
| `replies(from:to:)` | `[ReplyUsage]` | 时间范围内去重后的回复用量（含 speed、inference_geo、网页搜索次数），不含 API 报错的占位回复和 fork 副本 |
| `billingReplies(from:to:)` | `[BillingReply]` | 给 ClaudeUsageBar 计费：每个文件里每条回复一行，**不去重**，含 fork 副本和 API 报错的占位回复（标明 owned、family），带这一行自己的 sessionId、`cache_creation_input_tokens` 原值、是否有 usage；由宿主按它自己的规则（`message.id|requestId`）合并、计价。按（时间、文件、回复键 `mid`）排（2026-11-08 起；原来只按时间；`mid` 是 message.id 的哈希，不是文件里第几条），每行带所在文件的会话 `fileSessionId` 和位置 `fileId`、`mid` |
| `billingReplies(fileSessions:from:to:)` | `[BillingReply]?` | 同上，只要这几个会话的文件里的行（按文件所在的会话，子 agent 的文件算主会话；不按行上的 sessionId）；读不出来是 nil（2026-11-08，宿主只重取有变化的会话） |
| `ledgers(writtenSince:)` | `[LedgerRecord]` | Claude Code 的 `cost-state` 账本行（每行一条），带写入时间上界（之后第一条带时间的记录，没有时是文件修改时间） |
| `ledgers(fileSessions:writtenSince:)` | `[LedgerRecord]?` | 同上，只要这几个会话的文件里的；读不出来是 nil（2026-11-08） |
| `changedSessions(after:upTo:)` | `Set<String>?` | 第 after 次通知以后到第 upTo 次（`changeCount`）之间有新数据的会话（文件所在的会话）；引擎只记最近 256 次，记录不全、有一次没说是哪些会话、范围不对时是 nil，宿主就整个重取（2026-11-08） |
| `sessionTitles()` | `[String: String]` | 每个会话的标题（`ai-title`） |
| `dailyUsage(days:calendar:now:)` | `[(day, usageByModel)]` | 按给的日历的日期汇总（默认本机日历、现在） |
| `diagnostics()` | `Diagnostics` | 解析是否完整、还原是否可信、对账不成立的会话 |
| `analysis(sessionId:)` | `SessionAnalysis?` | 浪费分析：各类别的加权 token（各类别 + 未分析 = 会话合计）、每个判定的规则 / 依据 / 涉及的记录 / 可靠度、episode 指标（浪费占比、报错率、保留率、纠正、可疑）、纠正的弱信号（`weakSignals`，不计入纠正）、浪费最多的 3 个请求 |
| `suspicionBaseline()` | `SuspicionBaseline?` | 可疑标记的基准：你所有 episode 的 75 分位 |
| `estimateAccuracy()` | `EstimateAccuracy` | 上下文估算准确度（纯估算 vs 以前一条有回复请求为基准） |
| `promptPreview(sessionId:episodeIndex:maxCharacters:)` | `String?` | prompt 开头若干个字，回到会话文件现读；文件被清理后为 nil |
| `toolTargetName(sessionId:record:)` | `String?` | 判定里工具调用的目标文件名（只给文件类工具） |
| `pruneExpiredDetails(now:)` | `Int` | 保留期清理；引擎在回填结束后和每天第一次刷新时自动做 |
| `crossSessionSummary(days:now:calendar:project:)` | `CrossSessionData` | 跨会话（视图 ④，2026-11-08）：近 days 天（今天和前 days − 1 天，按给的日历分天）开始的轮次，每天各类别的加权、轮次数、会话数；每个会话的合计；没归到轮次的加权；未识别的记录类型。只给近 days 天有活动的会话补每轮的精简记录，不算可疑的基准（2026-11-09） |
| `unknownRecordTypes(sessionIds:)` | `[String: [String: Int]]` | 这些会话的文件里，现在的引擎还不认识的记录类型和条数（按会话；以前记下、后来认识了的不算） |

会话历史、效率、摘要和评审用的（2026-10-31 起陆续加的，ClaudeUsageBar 在用；参数和返回的类型见源文件）：

| 方法 | 用途 |
|---|---|
| `recordWindows(_:at:completion:)`、`recordWindowsSync(_:at:)` | 记下宿主交来的窗口的现状（新窗口、换会话、改名、关掉）；没有变化就不调 |
| `importWindowsOnce(_:)` | 第一次启动新版本时把宿主已有的窗口导入一次（`meta.windows_imported` 记着，之后不再导入） |
| `windowHistory(from:to:now:)` | 打开期间和这段时间有重叠的窗口，最近打开的在前（会话历史窗口） |
| `sessionsWithoutWindow(from:to:)` | 这段时间里不在任何窗口里的会话（“无窗口信息”） |
| `sessionDigest(sessionId:)` | 会话概要：第一条 prompt 的开头、按工具名的调用和报错、改过的文件名、每轮和合计的活跃时长 |
| `efficiencySummary(sessionIds:since:)`、`efficiencySummaries(_:now:)`、`efficiencyEpisodes(_:now:)`、`analysisVersions()` | 效率那一行：几个查询一次算完、算进了哪几轮；`analysisVersions()` 当缓存键，版本没变结果就不变 |
| `summaries(sessionId:)`、`saveSummary(_:)`、`deleteSummary(sessionId:createdAt:now:)`、`summaryCosts(from:to:)` | 生成的摘要；删的时候花费在同一个事务里挪进 `llm_cost_archive` |
| `summaryInput(sessionId:promptChars:replyChars:)` | 生成摘要的材料（现读会话文件；文件已被清理时各轮是 nil） |
| `reviewInput(sessionId:episodeIndex:)`、`reviewPrompts(sessionId:episodeIndices:)` | 评审一轮的材料、这几轮的 prompt 全文（现读会话文件） |
| `reviews(sessionId:)`、`latestReviews(since:)`、`saveReview(_:)`、`deleteReviews(sessionId:episode:now:)` | 评审的结果；删的时候花费同样挪进 `llm_cost_archive` |
| `recordFailedCall(_:)`、`failedCalls(from:to:)`、`llmCallTotals(from:to:)`、`llmCostsBySession(sessionIds:)` | 没成功的 claude 调用；全部调用的次数和花费（含删掉的结果） |
| `promptPreviews(sessionId:maxCharacters:)`、`compactTimes(sessionId:)` | 详情窗口：每轮 prompt 的开头（现读会话文件）、compact 的时刻 |
| `historyBackfillPending`、`historyBackfillReport()`、`startHistoryBackfill(completion:)`、`stopHistoryBackfill()`、`historyBackfillSync()` | 补结构版本 7 留下的旧行的文件名和第一条 prompt，做法和 PDF 扫描一样；前两个在调用者的线程上用只读连接 |

- **分析是按需算的**：按会话的数据版本缓存，没有新数据就不重算；第一次调用会把全部会话分析一遍算出基准（本机 28 个会话约 0.3 秒）。
- **明细过期的会话**：`sessions`、`episodes`、`analysis`（不含逐条判定）、`dailyUsage` 照常可用；`requests` 为空；`replies` 只覆盖保留期内。
- **ID**：`RequestRecord.id`、`WasteJudgment.requestId`、`EvidenceRecord.id` 是不透明的 16 位十六进制串（库里的 64 位键），只用来对应同一条记录；`ReplyUsage.messageId` / `requestId` 是原文。
- **可靠度**：`WasteJudgment.reliability` 一般等于类别的可靠度；个别判定不同时由 `reliabilityOverride` 给出。
- **被推翻的编辑**：每条带 `overturnScope`（同一 episode / 之后被整文件 Write 覆盖 / 之后被 Edit 改掉 / 混合）。全部是“之后被整文件 Write 覆盖”的单独归为 `overwrittenLater`（跨 episode 被覆盖的编辑，可靠度低，和死路探索一样不计入合计），episode 指标里是 `overwrittenLaterWeighted`。

**查询的线程**：任何线程都可以调用。查询用一个单独的只读 SQLite 连接（WAL 模式），不会被解析阻塞。

### 4. 订阅新数据

```swift
let sub = engine.subscribe(on: .main) { changes in
    // changes.sessionIds：哪些会话有新数据；changes.newReplies / newRequests：新增条数
}
sub.cancel()
```

有新数据被解析并提交后回调一次：回填时每个文件一次，刷新时每次一次。没有变化时不回调。

**约定（2026-11-08，宿主按会话增量重取以后）**：引擎凡是改了计费用的行（replies、ledgers、`files.mtime`）的地方，通知都要带上那个文件所在的会话（`changes.sessionIds`）；没说是哪些会话的通知，宿主当作“什么都可能变了”、整个重取。解析中途出错（之前可能已经提交了一部分改动）、保留期清理删明细时也通知。

### 5. 数据类型和口径

- **`TokenUsage`**：
  - `input`、`cacheWrite5m`、`cacheWrite1h`、`cacheRead`、`output`；`thinking` 已包含在 `output` 里，只作参考。
  - `raw`：原始 token，四项直接相加。
  - `weighted(_:)`：额度估算。
- **`WeightTable`**：按模型名前缀给权重；`weighted([model: usage])` 按模型分别加权后求和。
- **`RequestStatus`**：`answered`、`retry`、`apiError`、`interrupted`、`inFlight`。
  - 库里存的是 `open`（文件里最后一条、还没回复）。查询时：进程已退出算 `interrupted`；主线程看会话登记的 `status`，busy 算 `inFlight`，idle 算 `interrupted`（刚变成 idle 不到 60 秒时仍算 `inFlight`）；没有状态字段时看文件 10 分钟内有没有写入；子 agent 在 busy 或文件 10 分钟内有写入时算 `inFlight`。
- **`Reconciliation.holds`**：
  - 回复数 = 有请求记录的回复数（`repliesWithRequest`）+ 没有请求记录的回复数（`repliesWithoutRequest`）；
  - 有请求记录的回复数 = 有回复的请求数；
  - 请求数 − 有回复的请求数 = 重试 + API 报错 + 中断 + 进行中。
- **PDF**（结构版本 7 起）：base64 数据里图片以外的类型（`document` 块）单独计数，不算图片，也不计字符。PDF 的 token 按页计，从字符数估不出来，所以：
  - 一批新增内容里有 PDF 时，不含 PDF 的消息只给自己的估算，实际多出的剩下部分归 PDF，按块数分；消息里的工具结果同样处理（PDF 不在工具结果里时，剩下的留在消息里）。估算合计已经不比实际少时照旧按估算比例分。由此算出的上下文携带、冗余读取的携带判定，`WasteJudgment.estimateNote` 为“估算（含 PDF）”。
  - 被中断请求的记录外估算，估算的部分里有 PDF 时标“估算（含 PDF，PDF 部分没算）”。
  - 和图片一样：`EstimateAccuracy` 的 `…WithoutImages` 组是不含图片也不含 PDF 的，`…WithImages` 组是含图片或 PDF 的；PDF 块数未知的单独放在 `pureUnknownDocuments` / `anchoredUnknownDocuments`。诊断的相关系数不算含 PDF 的请求（未知的单独计数）。字符 / token 比值的采样、死路探索的候选也排除含 PDF 的。
- **没有请求记录的回复**（2026-10-29 起）：fork 出来的子 agent 的文件里不记 api-request，它自己的回复的 requestRef 哪个文件里都找不到。
  - 按 `message.id|requestId`（和计费同一个键）只算一次，归时间最早的一份；工具调用跟着回复。请求在别的文件里的仍是副本，不算。
  - 计入用量和会话统计；浪费分析里不归入任何类别，单独记为“未分析”：`SessionAnalysis.unanalyzedWeighted` / `unanalyzedReplies`、`EpisodeAnalysis.unanalyzedWeighted`。
  - 各类别 + 未分析 = 加权合计（`SessionAnalysis.weighted`）。浪费占比（`SessionAnalysis.wasteRatio`、`EpisodeAnalysis.wasteRatio`）的分母不含未分析。
- **`EpisodeStart`**：`typed`、`queued`、`slashCommand`（附 `commandName`）、`preamble`（文件里第一条亲手输入之前就有的活动）。
- **子 agent**：
  - 通过 `meta.json` 的 `toolUseId` 找到父会话里的 Agent 调用，归到那次调用所在的 episode。
  - 嵌套的子 agent 沿 `parentAgentId`，或上一级子 agent 里的 Agent 调用，继续往上找。

### 6. ClaudeUsageBar 怎么用它（2026-10-30 接入）

下面是 ClaudeUsageBar 实际的用法；细节见 App 的 `Cost.swift` 等源文件。

- **创建**：App 里建一个引擎（`Cost.swift` 的 `makeCostEngine`），库在 `~/Library/Application Support/ClaudeUsageBar/efficiency.sqlite`（正式版以外的 Bundle ID 用自己的库）；设了 `excludedProjectDirectoryPrefixes`（生成摘要、评审的临时目录），没设 `liveSessions`（照默认读 `~/.claude/sessions`）。
- **何时读取**：启动时调用 `startBackfill`；金额的定时刷新在后台队列上调 `refreshSync()`，窗口面板调 `refreshSync(sessions:)`，不另开定时器。
- **计费**：调 `billingReplies` 和 `ledgers` 取 31 天，由 App 按自己的规则合并、计价，不读 JSONL；有新数据时只重取 `changedSessions` 给的会话（`billingReplies(fileSessions:)`、`ledgers(fileSessions:)`）。
- **面板和窗口**：卡片上的金额由 App 按回复算，不来自 `sessions()`；会话历史、详情窗口、效率那一行、摘要、评审和 ④ 用第 3 节的接口。
- **注意**：打开菜单时，ClaudeUsageBar 会在主线程上同步等它的金额队列。所以不要把 `refreshSync()` 放在主线程上调用。

## 存盘内容（SQLite）

| 表 | 内容 |
|---|---|
| `meta` | 结构版本 `schema_version`，升级前的备份 `last_backup`，还没做完的后台任务（`pdf_scan_pending`、`history_backfill_pending`）和它们的报告，`windows_imported` |
| `files` | 路径、设备号、inode、大小、已读偏移；子 agent 的 `parent_tool_use_id` 和 `parent_agent_id`；PDF 扫描的进度 `pdf_scan`（NULL 待扫描，0 不用扫或没有 PDF，1 有 PDF、已重新解析，-1 文件已删、块数未知） |
| `file_states` | 每个文件继续解析需要的状态（二进制 plist）；会话转成汇总时删掉 |
| `sessions` | 第一条 `cwd`、项目目录名、最后一条 `ai-title`（`title`）、首次和最后活动时间；结构版本 8 起还有第一条亲手输入的前 60 个字 `first_prompt`（不含粘贴内容） |
| `replies` | 每条回复（按文件和 `message.id` 的键）的 usage、模型、是否属于本文件（fork 副本为 0）、所属 episode；`message.id` 和 `requestId` 的原文（计费对账用） |
| `requests` | 每条 `api-request` 的状态、本次新增的消息（哈希的键，一个 BLOB）、还原出的消息数、去掉的消息数、字符数、图片 token、上下文里累计的 PDF 块数、未还原数、缓存有效期、所属 episode |
| `messages` | 每个文件里出现过的消息，按哈希去重：只存大小（字符数、图片数和 token、PDF 块数、块数、工具 ID）和被多少次请求带上 |
| `shapes` | system 和 tools 的大小 |
| `episodes`、`tool_calls`、`commands`、`compacts` | episode（含 prompt 在文件里的位置、命中的纠正关键词和弱信号说法、prompt 文字的哈希）、工具调用（目标、Read 的读取范围和结果只存哈希；时间和记录在文件里的位置；探索调用后来有没有被引用）、斜杠命令（命令名）、compact |
| `edits` | Edit / Write 的行指纹（每行一个 64 位哈希）：判断编辑是否被推翻；结构版本 8 起还有改的文件的文件名 `file_name`（不含路径） |
| `ledgers` | `cost-state` 账本行：会话 ID、startTime、总花费、按模型的 token 和花费（原始模型名）、写入时间上界 |
| `session_rollups`、`usage_rollups` | 明细过期的会话的汇总（会话级、episode 级、按小时的用量）；会话级的存成压缩后的 JSON；结构版本 8 起 `session_rollups.history` 存转成汇总时冻结的会话历史数字 |
| `windows`、`window_sessions` | 结构版本 8 起：宿主交来的窗口（进程号、打开和关闭的时间、工作目录、终端设备、窗口名字、入口）和窗口先后用过的会话（会话转成汇总时冻结它在这个窗口里的用量） |
| `session_summaries` | 结构版本 8 起：生成的摘要和关键词、这次调用的用量和金额 |
| `prompt_reviews`、`llm_call_failures`、`llm_cost_archive` | 2026-11-08 起，不升结构版本：评审的结果；没成功的 claude 调用（种类、原因的提示、用量和金额）；删掉的摘要、评审的花费 |
| `unknown_record_types` | 2026-11-08 起，不升结构版本：每个文件里现在的引擎还不认识的记录类型名和条数 |

- **存了哪些文字**：大多是数字、哈希和 ID。工具调用的目标（文件路径、命令）、读取结果、编辑内容、每轮的 prompt 文字都只存哈希。存的文字有：
  - 会话标题（`sessions.title`，Claude Code 的 ai-title，常常是对话内容的概括）、工作目录和项目目录名、会话文件的完整路径、子 agent 的类型；
  - 斜杠命令名、命中的纠正说法（`episodes.correction`、`weak_signal`）、工具名、回复的模型、`message.id` 和 `requestId` 的原文（计费对账用）、未识别的记录类型名；
  - 结构版本 8 起：改过的文件名（不含路径）、每个会话第一条亲手输入的前 60 个字（不含粘贴内容）、窗口的工作目录、终端设备和名字、生成的摘要和关键词；
  - 2026-11-08 起：评审的结果（结论、问题和依据、模型自己的失误、改写、CLAUDE.md 建议；模型写的，常引用 prompt 的原文），没成功的调用的提示（`llm_call_failures.message`，可能带着模型回答或 claude 报错的开头）。
- **删除不是从磁盘抹掉**：删摘要、删评审是普通的 DELETE（同一个事务里把花费挪进 `llm_cost_archive`）。库开着 WAL、没开 `secure_delete`、删完不 VACUUM，删掉的文字还留在 `-wal`、库文件的空闲页和备份（`.bak-v<N>`、手动备份）里。
- **紧凑编码**（结构版本 4 起；5 加了计费用的字段和账本表；6 加了 `replies.ref_foreign` / `no_request` 和 `sessions.owner_gen`；7 加了 PDF 块数 `messages.documents`、`requests.documents`、`tool_calls.result_documents` 和 `files.pdf_scan`，是第一个有迁移的版本；8 加了会话历史，见下面）：哈希和 ID 存成 64 位整数（`Keys.swift`）：SHA-256 十六进制哈希取前 16 位，其他 ID 取 SHA-256 的前 8 字节。
- **体积**：10/29 的快照（2.2 GB、34 个会话、10,337 条请求）对应的库 10.2 MB，每条请求约 1.0 KB（版本 3 是 27.1 MB）；全部转成汇总后 0.41 MB，每个会话约 8.7 KB。
- **会话文件的行**：会话转成汇总时，会话文件已经不在的，`files` 表里的行一起删掉（每个会话的汇总约 4.0 KB；文件还在时约 8.3 KB）。
- **结构版本**（2026-10-30 起不再“版本不同就清空”）：库里可能有 Claude Code 已经删掉的会话（它 30 天后删会话文件），清空就永远丢了。
  - 比自己新：不读也不写，`TokenEfficiencyEngine(configuration:)` 抛 `EngineError.newerSchema`，宿主自己决定怎么办。ClaudeUsageBar 2026-11-06 起记一行日志，显示「⚠ 引擎打不开库」和原因，不显示金额（之前的版本改用旧的读文件代码算金额）。
  - 比自己旧：先用 `VACUUM INTO` 把整个库备份成 `<库>.bak-v<旧版本>`（已有同名的就加 `.2`、`.3`），只读打开备份核对完整性和结构版本，成功才动原库，备份的位置记在 `meta.last_backup`。版本 6 起逐版迁移（`Schema.migrate`，全部在一个事务里，失败就回滚、抛错，库还是旧版本）；6 之前的（只在开发时出现过）没有迁移，才重建。备份做不成就抛 `EngineError.backupFailed`，原库不动。
  - 6→7：加 PDF 块数的字段，旧行记为 NULL（未知，不是 0），`files.pdf_scan` 记为待扫描，`meta.pdf_scan_pending = 1`；已有的统计不动，之后由 PDF 扫描补上。备份加迁移约 0.1 秒（12 MB 的库）。
  - 7→8（会话历史，2026-11-06）：加 `sessions.first_prompt`、`edits.file_name`、`session_rollups.history` 三个列，`windows`、`window_sessions`、`session_summaries` 三张表，`meta.history_backfill_pending = 1`；已有的行不改，回填结束后由后台任务从还在的会话文件补上文件名和第一条 prompt（`startHistoryBackfill`）。
  - 不升版本、只加表的（每次打开库都跑建表的 SQL）：`prompt_reviews`、`llm_call_failures`、`llm_cost_archive`（`Schema.reviewSQL`）和 `unknown_record_types`（`Schema.crossSessionSQL`），2026-11-08 起。版本 8 的库不一定有这四张表：**以后升到 9 时，迁移里用到它们要先 IF NOT EXISTS；给它们加列要用 ALTER TABLE，并先查有没有这一列**。
  - 结构版本读不懂：抛 `EngineError.unreadableSchema`，不动它。
  - 所以以后改结构一律写迁移。

## 实现要点

- **增量读取**：每个文件用“路径 + 设备号 + inode + 已读偏移”做增量。
  - 流式读取，每次读 1 MiB；最后一行没写完就留到下次。
  - inode 或设备号变了、或者文件变短了，就丢掉这个文件的结果、从头解析（重启以后设备号可能变，见「已知局限」）。
  - 解析结果、偏移和状态在同一个事务里提交。
  - 重启后从“上一条请求之后”重放几条记录，恢复合并消息需要的状态（不写库）。
- **上下文还原**：消息列表 = `base` 的前 `keep` 条 + `tail`。
  - `tail` 里的哈希从这几处找：blob、合并后的 assistant 回复、user 记录、合并的 tool_result、同会话的其他文件（fork 继承的上下文）。
  - 上下文大小用前缀和计算，每条请求只算新增的 `tail`。
  - 消息写在引用它的请求之后的情况，会在消息出现时补算。
- **规范化哈希**：字符串和数字直接复制记录里的原始字节。记录本身是 `JSON.stringify` 的输出，所以转义和数字格式天然一致。
  - 这顺带避开了 `JSONSerialization` 会去掉字符串开头 BOM（U+FEFF）的问题。
  - 合并消息的哈希是流式算的（复制 SHA-256 的中间状态），不在内存里保留内容。
- **不解码大字符串**：解析时字符串只记字节位置，不把图片的 base64 转成字符串；图片尺寸直接从 base64 开头的字节读出。

## 已知局限

- **没有 usage 的请求**：被中断、重试和 API 报错的请求在本机记录里没有 usage，只计次数；compact 请求本身的消耗也看不到。
- **估算 token 的精度**：`RequestRecord.estimatedContextTokens` 是纯估算（字符数 ÷ 本文件实测比值 + 按尺寸估算的图片 token），含图片的请求合计偏高约 12%。
  - 浪费分析里不用它：被中断请求的“记录外估算”以前一条有回复请求的实际 token 为基准，只估算新增部分（含图片的请求中位误差 0.13%）；上下文携带用相邻请求的实际输入差实测。
  - 有回复的请求请直接用回复里的 usage。
- **PDF 的 token**：从字符数估不出来（要知道页数）。分摊时只能把“实际多出的、别的内容估算之外的部分”归给 PDF；被中断的请求没有实际值，记录外估算里 PDF 那部分没算，只加标注。
- **“推翻它的编辑”打平时的规则**（2026-10-31 改）：一处编辑被几处编辑改掉的行一样多时，取最早的那次（先比时间，再比所在文件和文件里的字节位置）。原来按字典的遍历顺序取，同一份数据每次运行都可能不同，“在哪里被推翻”和纠正也会跟着变。同时把按字典顺序的浮点求和改成固定顺序，同一份数据连续跑两次，整个分析结果逐字节相同。
- **纠正检测召回低**：只看下一条 prompt 的开头、中断和编辑；纠正写在编号条目里时抓不到。
- **死路探索可靠度低**：“之后没再提到”不等于“没用上”，默认不计入合计。
- **自定义命令和 skill**：“触发了模型请求的斜杠命令”这一类，本机数据里还没有实例，目前只用构造的测试数据验证过。
- **哈希复现率**：重算 blob 的哈希，能复现 99.6%。还原时 blob 用记录里存的哈希作键，不受这 0.4% 影响。
- **重启以后可能全部重读**（2026-11-09 发现）：会话记录所在卷的设备号重启后可能变，引擎认文件时比设备号，就把全部文件当成换过的、从头重读。读出来的数据和金额不变，只多花一次读文件的时间，未识别类型的累计数会清零。
- **日志格式**：Claude Code 的日志格式没有公开承诺稳定。
  - 未识别的记录类型会跳过并计数（`diagnostics().unknownRecordTypes`）。
  - 解析器状态带版本号，版本变了会自动重新解析。
