// tecli：TokenEfficiencyCore 的命令行工具。只输出数字、会话 ID 和目录名，不输出对话内容。
import Darwin
import Foundation
import TokenEfficiencyCore

let usageText = """
用法：tecli <命令> [选项]

命令：
  sync                 回填 / 增量读取到最新，打印耗时、CPU 和内存峰值（从结构版本 6 迁移来的库接着做 PDF 扫描）
  pdf-scan             只做 PDF 扫描（补上结构版本 6 留下的旧行的 PDF 块数），打印耗时、CPU 和各项计数
  sessions             每个会话的 token 汇总（原始和加权，主线程 + 子 agent）
  episodes <会话前缀>   一个会话的 episode 指标
  requests <会话前缀>   一个会话的请求和还原出的上下文大小
  reconcile            每个会话的对账（回复 vs api-request）
  daily [--days N]     按天汇总（默认 7 天）
  check                诊断：解析是否完整、还原大小和 token 的相关系数、上下文估算的准确度
  watch                定时增量读取（--interval 秒，默认 20；--duration 秒，默认 600），结束时打印 CPU 占用
  report <会话前缀>     浪费分类汇总、每个 episode 的指标和可疑标记、每个判定的依据和估算标注（prompt 只显示前 30 个字）
  prune [--days N]     把最后活动超过 N 天（默认 90）的会话换成汇总，删掉请求级明细
  dbstats              数据库各表的行数和大小
  history [--days N]   会话历史：最近 N 天（默认 7）的窗口和不在任何窗口里的会话；只输出数字、会话 ID 和目录名，
                       标题和第一条 prompt 的开头要加 --titles
  history-backfill     只做“补文件名和第一条 prompt”（结构版本 7 迁移来的库），打印耗时、CPU 和各项计数

选项：
  --db PATH            数据库路径（默认 ~/Library/Application Support/TokenEfficiencyCore/efficiency.sqlite）
  --root PATH          会话根目录，可重复（默认 ~/.claude/projects）
  --json               输出 JSON
  --no-sync            查询前不读取新数据
  --fresh              （sync）先删掉数据库，从头回填
  --qos Q              （sync）回填优先级：background（默认）/ utility / user
  --no-cache           （sync）读文件不进系统页缓存
  --titles             （sessions、history）显示会话标题；history 还显示第一条 prompt 的开头
  --weights PATH       用另一组额度权重（JSON，WeightTable 的格式）算一遍，只用来比较，不改默认值
"""

// MARK: 参数

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, !command.hasPrefix("-") else {
    print(usageText)
    exit(args.isEmpty ? 0 : 1)
}
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }
func options(_ name: String) -> [String] {
    var out: [String] = []
    for (i, a) in args.enumerated() where a == name && i + 1 < args.count { out.append(args[i + 1]) }
    return out
}
var positional: [String] {
    var out: [String] = []
    var skip = false
    for a in args {
        if skip { skip = false; continue }
        if ["--db", "--root", "--qos", "--days", "--interval", "--duration", "--limit", "--sessions", "--chars", "--until",
            "--out", "--weights"].contains(a) { skip = true; continue }
        if a.hasPrefix("--") { continue }
        out.append(a)
    }
    return out
}

var config = TokenEfficiencyEngine.Configuration.standard()
if let db = option("--db") { config.databaseURL = URL(fileURLWithPath: (db as NSString).expandingTildeInPath) }
let roots = options("--root")
if !roots.isEmpty { config.projectRoots = roots.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }
switch option("--qos") ?? "background" {
case "utility": config.backfillQoS = .utility
case "user": config.backfillQoS = .userInitiated
default: config.backfillQoS = .background
}
config.bypassPageCache = flag("--no-cache")
// PDF 扫描只在 sync 和 pdf-scan 里做（同步跑完再退出）；其他命令不扫
config.autoStartPDFScan = false
if let w = option("--weights") {
    guard let data = FileManager.default.contents(atPath: (w as NSString).expandingTildeInPath),
          let table = try? JSONDecoder().decode(WeightTable.self, from: data) else {
        FileHandle.standardError.write("读不了权重文件：\(w)\n".data(using: .utf8)!)
        exit(1)
    }
    config.weights = table
}
if command == "sync" && flag("--fresh") {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: config.databaseURL.path + suffix) }
}

// dbstats 只读文件，不打开引擎（打开引擎时，旧版本的库会先备份再迁移）
if command == "dbstats" {
    runDBStats()
    exit(0)
}

let engine: TokenEfficiencyEngine
do { engine = try TokenEfficiencyEngine(configuration: config) } catch {
    FileHandle.standardError.write("无法打开数据库：\(error)\n".data(using: .utf8)!)
    exit(1)
}

// MARK: 输出工具

func fmt(_ n: Int) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f.string(from: NSNumber(value: n)) ?? String(n)
}
func fmt(_ x: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", x) }
func pad(_ s: String, _ w: Int, left: Bool = false) -> String {
    let width = s.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
    let fill = String(repeating: " ", count: max(0, w - width))
    return left ? s + fill : fill + s
}
let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
}()
func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    if let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) { print(s) }
}
func folder(_ s: SessionSummary) -> String { s.cwd.map { ($0 as NSString).lastPathComponent } ?? s.projectDirectory }
func findSession(_ prefix: String) -> SessionSummary? {
    let all = engine.sessions().filter { $0.sessionId.hasPrefix(prefix) }
    if all.count != 1 {
        FileHandle.standardError.write("会话前缀 \(prefix) 匹配到 \(all.count) 个会话\n".data(using: .utf8)!)
        return nil
    }
    return all[0]
}

struct ProcessStats {
    var cpu: Double
    var maxRSS: UInt64
    var peakFootprint: UInt64
    static func now() -> ProcessStats {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let cpu = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec)
            + Double(ru.ru_stime.tv_usec) / 1e6
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return ProcessStats(cpu: cpu, maxRSS: UInt64(ru.ru_maxrss),
                            peakFootprint: rc == 0 ? info.ri_lifetime_max_phys_footprint : 0)
    }
}

// MARK: 命令

func runSync() {
    let start = Date()
    let before = ProcessStats.now()
    let quiet = flag("--json")
    var lastPrint = Date.distantPast
    let p = engine.backfillSync { p in
        if !quiet && Date().timeIntervalSince(lastPrint) > 2 {
            lastPrint = Date()
            FileHandle.standardError.write(String(format: "  回填 %d/%d 个文件，%.0f/%.0f MB\n", p.filesDone, p.filesTotal,
                                                  Double(p.bytesDone) / 1e6, Double(p.bytesTotal) / 1e6).data(using: .utf8)!)
        }
    }
    let changes = engine.refreshSync()
    let scan: PDFScanReport? = engine.pdfScanPending ? engine.pdfScanSync() : nil
    let history: HistoryBackfillReport? = engine.historyBackfillPending ? engine.historyBackfillSync() : nil
    let wall = Date().timeIntervalSince(start)
    let after = ProcessStats.now()
    struct Out: Encodable {
        var files: Int, megabytes: Double, wallSeconds: Double, cpuSeconds: Double, maxRSSMegabytes: Double
        var peakFootprintMegabytes: Double, qos: String, bypassPageCache: Bool, refreshAfterwards: Int
    }
    let out = Out(files: p.filesTotal, megabytes: Double(p.bytesTotal) / 1e6, wallSeconds: wall,
                  cpuSeconds: after.cpu - before.cpu, maxRSSMegabytes: Double(after.maxRSS) / 1e6,
                  peakFootprintMegabytes: Double(after.peakFootprint) / 1e6, qos: option("--qos") ?? "background",
                  bypassPageCache: config.bypassPageCache, refreshAfterwards: changes.filesProcessed)
    if flag("--json") { printJSON(out); return }
    print("回填完成：\(out.files) 个文件，\(fmt(out.megabytes, 0)) MB")
    print("  耗时 \(fmt(wall)) 秒，CPU \(fmt(out.cpuSeconds)) 秒（优先级 \(out.qos)\(out.bypassPageCache ? "，不进页缓存" : "")）")
    print("  内存峰值：最大常驻 \(fmt(out.maxRSSMegabytes)) MB，物理占用峰值 \(fmt(out.peakFootprintMegabytes)) MB")
    if let scan { printPDFScan(scan) }
    if let history { printHistoryBackfill(history) }
}

func printHistoryBackfill(_ r: HistoryBackfillReport) {
    print("补文件名和第一条 prompt\(r.isFinished ? "完成" : "没补完（下次接着补）")：开始时要补的会话 \(r.sessionsAtStart) 个，"
          + "处理了 \(r.sessionsDone) 个，跑了 \(r.runs) 次")
    print("  文件名：补上 \(fmt(r.editsFilled)) 条，补不上 \(fmt(r.editsMissing)) 条（会话文件已删，或那一行里找不到这次调用）")
    print("  第一条 prompt：补上 \(r.promptsFilled) 个会话，补不上 \(r.promptsMissing) 个")
    print("  读了 \(fmt(r.linesRead)) 行、\(fmt(Double(r.bytesRead) / 1e6, 2)) MB；出错 \(r.errors) 次")
    print("  补本身：耗时 \(fmt(r.wallSeconds, 3)) 秒，CPU \(fmt(r.cpuSeconds, 3)) 秒（所在线程）")
}

func runHistoryBackfill() {
    let start = Date()
    let before = ProcessStats.now()
    let pending = engine.historyBackfillPending
    let r = engine.historyBackfillSync()
    let after = ProcessStats.now()
    struct Out: Encodable {
        var pendingBefore: Bool, report: HistoryBackfillReport, processWallSeconds: Double, processCPUSeconds: Double
    }
    let out = Out(pendingBefore: pending, report: r, processWallSeconds: Date().timeIntervalSince(start),
                  processCPUSeconds: after.cpu - before.cpu)
    if flag("--json") { printJSON(out); return }
    if !pending && r.startedAt == nil { print("没有要补的（库不是从结构版本 7 迁移来的）"); return }
    printHistoryBackfill(r)
    print("  这个进程：耗时 \(fmt(out.processWallSeconds, 3)) 秒，CPU \(fmt(out.processCPUSeconds, 3)) 秒")
}

/// 会话历史：只输出数字、会话 ID、目录名；--titles 才输出标题和第一条 prompt 的开头。
func runHistory() {
    let days = Double(option("--days") ?? "7") ?? 7
    let now = Date()
    let from = now.addingTimeInterval(-days * 86_400)
    let started = Date()
    let windows = engine.windowHistory(from: from, to: now, now: now)
    let loose = engine.sessionsWithoutWindow(from: from, to: now)
    let elapsed = Date().timeIntervalSince(started)
    let titles = flag("--titles")
    func dir(_ cwd: String?) -> String { cwd.map { ($0 as NSString).lastPathComponent } ?? "" }
    struct SessionOut: Encodable {
        var session: String, position: Int?, weighted: Double, raw: Int, input: Int, output: Int, cacheWrite: Int, cacheRead: Int
        var activeSeconds: Double, rollup: Bool, folder: String?, title: String?, firstPrompt: String?
    }
    struct WindowOut: Encodable {
        var id: String, opened: Date, closed: Date?, closeObserved: Bool, imported: Bool, durationSeconds: Double
        var activeSeconds: Double, weighted: Double, raw: Int, primaryModel: String?, folder: String, kind: String?
        var entrypoint: String?, tty: String?, sessions: [SessionOut], title: String?
    }
    struct Out: Encodable { var days: Double, querySeconds: Double, windows: [WindowOut], sessionsWithoutWindow: [SessionOut] }
    func sessionOut(_ id: String, _ pos: Int?, _ u: TokenUsage, _ weighted: Double, _ active: Double, _ rollup: Bool,
                    _ folder: String?, _ title: String?, _ prompt: String?) -> SessionOut {
        SessionOut(session: id, position: pos, weighted: weighted, raw: u.raw, input: u.input, output: u.output,
                   cacheWrite: u.cacheWrite5m + u.cacheWrite1h, cacheRead: u.cacheRead, activeSeconds: active, rollup: rollup,
                   folder: folder, title: titles ? title : nil, firstPrompt: titles ? prompt : nil)
    }
    let wOut = windows.map { w in
        WindowOut(id: w.id, opened: w.openedAt, closed: w.closedAt, closeObserved: w.closeObserved, imported: w.imported,
                  durationSeconds: w.duration, activeSeconds: w.activeSeconds, weighted: w.weighted,
                  raw: w.usageByModel.values.reduce(TokenUsage.zero, +).raw, primaryModel: w.primaryModel, folder: dir(w.cwd),
                  kind: w.kind, entrypoint: w.entrypoint, tty: w.tty,
                  sessions: w.sessions.map { s in
                      sessionOut(s.sessionId, s.position, s.usageByModel.values.reduce(TokenUsage.zero, +), s.weighted,
                                 s.activeSeconds, s.isRollup, nil, s.title, s.firstPrompt)
                  }, title: titles ? w.title : nil)
    }
    let lOut = loose.map { s in
        sessionOut(s.sessionId, nil, s.usageByModel.values.reduce(TokenUsage.zero, +), s.weighted, s.activeSeconds, s.isRollup,
                   dir(s.cwd), s.title, s.firstPrompt)
    }
    if flag("--json") {
        printJSON(Out(days: days, querySeconds: elapsed, windows: wOut, sessionsWithoutWindow: lOut))
        return
    }
    let tf = DateFormatter()
    tf.dateFormat = "MM-dd HH:mm"
    func dur(_ s: Double) -> String { String(format: "%d:%02d:%02d", Int(s) / 3600, Int(s) % 3600 / 60, Int(s) % 60) }
    print("最近 \(fmt(days, 0)) 天：窗口 \(windows.count) 个，不在任何窗口里的会话 \(loose.count) 个（查询 \(fmt(elapsed, 3)) 秒）")
    print([pad("打开", 11, left: true), pad("关掉", 11, left: true), pad("总时长", 9), pad("活跃", 9), pad("会话", 4),
           pad("加权 token", 14), pad("原始 token", 16), "  目录"].joined(separator: " "))
    for w in wOut {
        let closed = w.closed.map { tf.string(from: $0) + (w.closeObserved ? "" : "?") } ?? "进行中"
        print([pad(tf.string(from: w.opened), 11, left: true), pad(closed, 11, left: true), pad(dur(w.durationSeconds), 9),
               pad(dur(w.activeSeconds), 9), pad(String(w.sessions.count), 4), pad(fmt(Int(w.weighted)), 14), pad(fmt(w.raw), 16),
               "  " + w.folder + (w.imported ? "（导入）" : "") + (w.entrypoint.map { $0 == "cli" ? "" : "（\($0)）" } ?? "")]
            .joined(separator: " "))
        for sx in w.sessions {
            var line = "    会话 \(sx.session.prefix(8))：加权 \(fmt(Int(sx.weighted)))，活跃 \(dur(sx.activeSeconds))"
            if sx.rollup { line += "（汇总）" }
            if let t = sx.title { line += "，\(t)" }
            if let p = sx.firstPrompt { line += "，「\(p)」" }
            print(line)
        }
    }
    if !lOut.isEmpty { print("不在任何窗口里的会话：") }
    for sx in lOut {
        var line = "  \(sx.session.prefix(8))  \(sx.folder ?? "")：加权 \(fmt(Int(sx.weighted)))，活跃 \(dur(sx.activeSeconds))"
        if sx.rollup { line += "（汇总）" }
        if let t = sx.title { line += "，\(t)" }
        if let p = sx.firstPrompt { line += "，「\(p)」" }
        print(line)
    }
}

func printPDFScan(_ r: PDFScanReport) {
    print("PDF 扫描\(r.isFinished ? "完成" : "没扫完（下次接着扫）")：开始时待扫描 \(r.pendingFilesAtStart) 个文件，跑了 \(r.runs) 次")
    print("  会话 \(r.sessions) 个：有 PDF、重新解析 \(r.sessionsReparsed) 个（\(r.filesReparsed) 个文件，\(fmt(Double(r.bytesReparsed) / 1e6)) MB），"
          + "没有 PDF \(r.sessionsWithoutDocuments) 个，已转成汇总 \(r.sessionsPruned) 个")
    print("  找 PDF 读了 \(r.filesRead) 个文件、\(fmt(Double(r.bytesRead) / 1e6)) MB；含 PDF 的文件 \(r.filesWithDocuments) 个")
    print("  已删除、PDF 块数记为未知的文件 \(r.filesMissing) 个（在 \(r.sessionsWithMissingFiles) 个会话里）；出错 \(r.errors) 次")
    print("  扫描本身：耗时 \(fmt(r.wallSeconds, 2)) 秒，CPU \(fmt(r.cpuSeconds, 2)) 秒（扫描所在线程）")
}

func runPDFScan() {
    let start = Date()
    let before = ProcessStats.now()
    let pending = engine.pdfScanPending
    let r = engine.pdfScanSync()
    let after = ProcessStats.now()
    struct Out: Encodable {
        var pendingBefore: Bool, report: PDFScanReport, processWallSeconds: Double, processCPUSeconds: Double
        var peakFootprintMegabytes: Double
    }
    let out = Out(pendingBefore: pending, report: r, processWallSeconds: Date().timeIntervalSince(start),
                  processCPUSeconds: after.cpu - before.cpu, peakFootprintMegabytes: Double(after.peakFootprint) / 1e6)
    if flag("--json") { printJSON(out); return }
    if !pending && r.startedAt == nil { print("没有要扫的（库不是从结构版本 6 迁移来的）"); return }
    printPDFScan(r)
    print("  这个进程：耗时 \(fmt(out.processWallSeconds, 2)) 秒，CPU \(fmt(out.processCPUSeconds, 2)) 秒，物理占用峰值 \(fmt(out.peakFootprintMegabytes)) MB")
}

func runSessions() {
    let list = engine.sessions()
    if flag("--json") { printJSON(list); return }
    let w = engine.configuration.weights
    let header = [pad("会话", 9, left: true), pad("目录", 18, left: true), pad("最后活动", 16, left: true), pad("回复", 6),
                  pad("请求", 6), pad("输入", 9), pad("缓存写5m", 12), pad("缓存写1h", 12), pad("缓存读", 14),
                  pad("输出", 11), pad("原始合计", 14), pad("加权", 13), pad("子agent占", 9)]
    print(header.joined(separator: " "))
    var total = TokenUsage.zero
    var weighted = 0.0
    for s in list {
        let u = s.totalUsage
        total += u
        weighted += s.weighted
        let subShare = u.raw > 0 ? Double(s.subagents.usage.raw) / Double(u.raw) * 100 : 0
        var cols = [pad(String(s.sessionId.prefix(8)), 9, left: true), pad(String(folder(s).prefix(18)), 18, left: true),
                    pad(s.lastActivity.map { dateFormatter.string(from: $0) } ?? "-", 16, left: true),
                    pad(fmt(s.reconciliation.claudeReplies), 6), pad(fmt(s.reconciliation.requests.total), 6),
                    pad(fmt(u.input), 9), pad(fmt(u.cacheWrite5m), 12), pad(fmt(u.cacheWrite1h), 12),
                    pad(fmt(u.cacheRead), 14), pad(fmt(u.output), 11), pad(fmt(u.raw), 14), pad(fmt(s.weighted), 13),
                    pad(fmt(subShare, 0) + "%", 9)]
        if flag("--titles") { cols.append(s.title ?? "") }
        print(cols.joined(separator: " "))
        _ = w
    }
    print([pad("合计", 9, left: true), pad("\(list.count) 个会话", 18, left: true), pad("", 16), pad("", 6), pad("", 6),
           pad(fmt(total.input), 9), pad(fmt(total.cacheWrite5m), 12), pad(fmt(total.cacheWrite1h), 12),
           pad(fmt(total.cacheRead), 14), pad(fmt(total.output), 11), pad(fmt(total.raw), 14), pad(fmt(weighted), 13)]
        .joined(separator: " "))
    print("（原始合计 = 输入 + 缓存写 + 缓存读 + 输出；加权 = 额度估算，以普通输入 token 为 1；只计 Claude 回复，fork 副本不重复计）")
}

func runEpisodes() {
    guard let prefix = positional.first, let s = findSession(prefix) else { exit(1) }
    let list = engine.episodes(sessionId: s.sessionId)
    if flag("--json") { printJSON(list); return }
    print("会话 \(s.sessionId.prefix(8))（\(folder(s))）：\(list.count) 个 episode")
    print([pad("#", 4), pad("开始方式", 14, left: true), pad("开始时间", 16, left: true), pad("请求", 5), pad("中断", 4),
           pad("API重试", 7), pad("工具", 5), pad("报错", 4), pad("子agent", 7), pad("原始合计", 13), pad("加权", 12)]
        .joined(separator: " "))
    for e in list {
        let kind = e.start == .slashCommand ? "/\(e.commandName ?? "")" : e.start.rawValue
        print([pad(String(e.index), 4), pad(String(kind.prefix(14)), 14, left: true),
               pad(e.startTime.map { dateFormatter.string(from: $0) } ?? "-", 16, left: true),
               pad(String(e.requests.total), 5), pad(String(e.requests.interrupted), 4), pad(String(e.requests.apiRetry), 7),
               pad(String(e.toolCalls), 5), pad(String(e.toolErrors), 4), pad(String(e.subagents.count), 7),
               pad(fmt((e.usage + e.subagents.usage).raw), 13), pad(fmt(e.weighted), 12)].joined(separator: " "))
    }
}

func runRequests() {
    guard let prefix = positional.first, let s = findSession(prefix) else { exit(1) }
    let list = engine.requests(sessionId: s.sessionId)
    if flag("--json") { printJSON(list); return }
    print([pad("序号", 5), pad("agent", 8, left: true), pad("状态", 12, left: true), pad("消息", 5), pad("去掉", 4),
           pad("字符", 10), pad("图片", 4), pad("估算token", 10), pad("实际输入", 10), pad("未还原", 6)].joined(separator: " "))
    for q in list {
        let actual = q.usage.map { $0.input + $0.cacheRead + $0.cacheWrite }
        print([pad(String(q.sequence), 5), pad(String((q.agentId ?? "main").prefix(8)), 8, left: true),
               pad(q.status.rawValue, 12, left: true), pad(String(q.messageCount), 5), pad(String(q.droppedFromBase), 4),
               pad(fmt(q.contextCharacters), 10), pad(String(q.imageCount), 4), pad(fmt(q.estimatedContextTokens), 10),
               pad(actual.map(fmt) ?? "-", 10), pad(String(q.unresolvedMessages), 6)].joined(separator: " "))
    }
}

func runReconcile() {
    let list = engine.sessions()
    if flag("--json") {
        struct Row: Encodable { var session: String; var reconciliation: Reconciliation; var holds: Bool }
        printJSON(list.map { Row(session: $0.sessionId, reconciliation: $0.reconciliation, holds: $0.reconciliation.holds) })
        return
    }
    print([pad("会话", 9, left: true), pad("Claude回复", 10), pad("对上请求", 8), pad("无请求记录", 10), pad("请求", 6), pad("有回复", 6),
           pad("重试", 5), pad("API报错", 7), pad("中断", 5), pad("进行中", 6), pad("副本", 5), pad("非Claude", 8), pad("公式", 6)]
        .joined(separator: " "))
    var ok = 0
    for s in list {
        let r = s.reconciliation, q = r.requests
        if r.holds { ok += 1 }
        print([pad(String(s.sessionId.prefix(8)), 9, left: true), pad(String(r.claudeReplies), 10),
               pad(String(r.repliesWithRequest), 8), pad(String(r.repliesWithoutRequest), 10), pad(String(q.total), 6),
               pad(String(q.answered), 6), pad(String(q.retry), 5),
               pad(String(q.apiError), 7), pad(String(q.interrupted), 5), pad(String(q.inFlight), 6),
               pad(String(s.copiedReplies), 5), pad(String(s.nonClaudeReplies), 8), pad(r.holds ? "成立" : "不成立", 6)]
            .joined(separator: " "))
    }
    print("对账公式成立：\(ok)/\(list.count) 个会话（回复数 = 对上请求的 + 无请求记录的；对上请求的回复数 = 有回复的请求数；"
          + "请求数 − 有回复的请求数 = 重试 + API 报错 + 中断 + 进行中）")
    print("无请求记录：fork 出来的子 agent 自己的回复（它的文件里不记 api-request），按 message.id|requestId 只算一次；计入用量，不做浪费分类")
}

func runDaily() {
    let days = Int(option("--days") ?? "7") ?? 7
    let rows = engine.dailyUsage(days: days)
    let w = engine.configuration.weights
    if flag("--json") {
        struct Row: Encodable { var day: Date; var usageByModel: [String: TokenUsage]; var raw: Int; var weighted: Double }
        printJSON(rows.map { Row(day: $0.day, usageByModel: $0.usageByModel, raw: $0.usageByModel.values.reduce(.zero, +).raw,
                                 weighted: w.weighted($0.usageByModel)) })
        return
    }
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd"
    print([pad("日期", 10, left: true), pad("输入", 10), pad("缓存写5m", 12), pad("缓存写1h", 12), pad("缓存读", 14), pad("输出", 11),
           pad("原始合计", 14), pad("加权", 13)].joined(separator: " "))
    for r in rows {
        let u = r.usageByModel.values.reduce(TokenUsage.zero, +)
        print([pad(df.string(from: r.day), 10, left: true), pad(fmt(u.input), 10), pad(fmt(u.cacheWrite5m), 12),
               pad(fmt(u.cacheWrite1h), 12), pad(fmt(u.cacheRead), 14), pad(fmt(u.output), 11), pad(fmt(u.raw), 14),
               pad(fmt(w.weighted(r.usageByModel)), 13)].joined(separator: " "))
    }
}

func runCheck() {
    let d = engine.diagnostics()
    if flag("--json") { printJSON(d); return }
    defer { printAccuracy() }
    print("文件 \(d.files) 个，记录 \(fmt(d.lines)) 行；解析失败 \(d.badLines) 行，超长跳过 \(d.longLinesSkipped) 行，未识别类型 \(d.unknownRecordTypes) 条")
    print("请求 \(fmt(d.requests)) 条；还原时有哈希对不上的请求 \(d.requestsWithUnresolvedMessages) 条（共 \(d.unresolvedMessages) 个哈希）；缓存断点越界 \(d.requestsWithInvalidCacheBreakpoints) 条")
    print("上下文里有 PDF 的请求 \(fmt(d.requestsWithDocuments)) 条；PDF 块数未知的请求 \(fmt(d.requestsWithUnknownDocuments)) 条")
    // 文件还在、PDF 块数却未知的行应为 0（只有文件已删的会话才该是未知）；PDF 扫描还没做完时，待扫描的文件里也会有
    let stale = d.unknownDocumentRowsInExistingFiles - d.unknownDocumentRowsPendingScan
    var line = "文件还在、PDF 块数却未知的行：\(fmt(d.unknownDocumentRowsInExistingFiles))（应为 0）"
    if d.unknownDocumentRowsPendingScan > 0 { line += "，其中 \(fmt(d.unknownDocumentRowsPendingScan)) 行在还没扫完的文件里（PDF 扫描做完后应为 0）" }
    print(stale > 0 ? "⚠ " + line + "：扫过的文件里还有 \(fmt(stale)) 行，不正常" : line)
    // 会话历史（结构版本 8）：文件还在、却没补上的文件名和第一条 prompt，补完后应为 0
    let missing = d.editsWithoutFileNameInExistingFiles + d.sessionsWithoutFirstPromptInExistingFiles
    let hline = "文件还在、文件名却是空的编辑：\(fmt(d.editsWithoutFileNameInExistingFiles))；主文件还在、第一条 prompt 却是空的会话："
        + "\(d.sessionsWithoutFirstPromptInExistingFiles)（都应为 0）"
    if d.historyBackfillPending { print(hline + "，后台还没补完") }
    else { print(missing > 0 ? "⚠ " + hline + "：已经补过，不正常" : hline) }
    if let m = d.perFileCorrelationMinimum {
        print("还原出的上下文字符数 vs 实际输入 token，按文件分开算（样本不少于 \(d.perFileMinimumSamples) 条的 \(d.perFileCorrelationFiles) 个文件）："
              + "最低 \(fmt(m, 4))，加权平均 \(fmt(d.perFileCorrelationMean ?? 0, 4))")
    }
    if let r = d.sizeTokenCorrelation {
        print("  全部请求合在一起算（只作参考）：相关系数 \(fmt(r, 4))（\(d.sizeTokenSamples) 条不含图片和 PDF 的请求），中位数 \(fmt(d.charactersPerToken ?? 0, 2)) 字符/token")
    }
    if d.sizeTokenUnknownDocuments > 0 {
        print("  不含图片、PDF 块数未知的请求 \(d.sizeTokenUnknownDocuments) 条，没算进相关系数")
    }
    print(d.sessionsWithBrokenReconciliation.isEmpty ? "对账公式：全部会话成立"
          : "对账公式不成立的会话：\(d.sessionsWithBrokenReconciliation.map { String($0.prefix(8)) }.joined(separator: ", "))")
    // 浪费分类的对账：各类别 + 未分析 = 加权合计（会话统计算出的加权合计）
    var broken: [String] = []
    var unanalyzedSessions = 0, unanalyzedReplies = 0
    for s in engine.sessions() {
        guard let a = engine.analysis(sessionId: s.sessionId) else { continue }
        let sum = a.byCategory.values.reduce(0, +) + a.unanalyzedWeighted
        if abs(sum - s.weighted) > max(1e-6, s.weighted * 1e-9) { broken.append(String(s.sessionId.prefix(8))) }
        if a.unanalyzedReplies > 0 { unanalyzedSessions += 1; unanalyzedReplies += a.unanalyzedReplies }
    }
    print(broken.isEmpty ? "各类别 + 未分析 = 加权合计：全部会话成立" : "各类别 + 未分析 ≠ 加权合计的会话：\(broken.joined(separator: ", "))")
    print("未分析（没有请求记录）的回复：\(unanalyzedReplies) 条，在 \(unanalyzedSessions) 个会话里")
}

func runWatch() {
    let interval = Double(option("--interval") ?? "20") ?? 20
    let duration = Double(option("--duration") ?? "600") ?? 600
    engine.backfillSync()
    let start = Date()
    let before = ProcessStats.now()
    var ticks = 0, filesTouched = 0, bytes: UInt64 = 0
    while Date().timeIntervalSince(start) < duration {
        let c = engine.refreshSync()
        ticks += 1
        filesTouched += c.filesProcessed
        bytes += c.bytesRead
        Thread.sleep(forTimeInterval: interval)
    }
    let wall = Date().timeIntervalSince(start)
    let after = ProcessStats.now()
    let cpu = after.cpu - before.cpu
    struct Out: Encodable {
        var wallSeconds: Double, cpuSeconds: Double, cpuPercentOfOneCore: Double, ticks: Int, filesProcessed: Int
        var bytesRead: UInt64, maxRSSMegabytes: Double
    }
    let out = Out(wallSeconds: wall, cpuSeconds: cpu, cpuPercentOfOneCore: cpu / wall * 100, ticks: ticks,
                  filesProcessed: filesTouched, bytesRead: bytes, maxRSSMegabytes: Double(after.maxRSS) / 1e6)
    if flag("--json") { printJSON(out); return }
    print("定时刷新 \(ticks) 次（每 \(fmt(interval, 0)) 秒），共 \(fmt(wall, 0)) 秒：CPU \(fmt(cpu, 3)) 秒，平均 \(fmt(out.cpuPercentOfOneCore, 3))% 单核")
    print("  期间处理了 \(filesTouched) 个文件的新数据，共 \(fmt(Double(bytes) / 1e3, 1)) KB；最大常驻内存 \(fmt(out.maxRSSMegabytes)) MB")
}

/// 全部会话合在一起的上下文估算准确度：纯估算 vs 以前一条有回复请求为基准。
func printAccuracy() {
    let acc = engine.estimateAccuracy()
    print("上下文估算 vs 实际输入（有回复的请求；误差 = |估算 − 实际| ÷ 实际；合计比 = 估算合计 ÷ 实际合计）：")
    func line(_ name: String, _ g: EstimateAccuracy.Group) {
        print("  \(pad(name, 26, left: true)) \(pad(fmt(g.samples), 7)) 条  中位误差 \(fmt((g.medianError ?? 0) * 100, 2))%  90 分位 \(fmt((g.p90Error ?? 0) * 100, 2))%  合计比 \(fmt(g.aggregateRatio ?? 0, 3))")
    }
    line("纯估算·不含图片和PDF", acc.pureWithoutImages)
    line("以前一条为基准·不含图片和PDF", acc.anchoredWithoutImages)
    line("纯估算·含图片或PDF", acc.pureWithImages)
    line("以前一条为基准·含图片或PDF", acc.anchoredWithImages)
    if let g = acc.pureUnknownDocuments, g.samples > 0 { line("纯估算·PDF未知", g) }
    if let g = acc.anchoredUnknownDocuments, g.samples > 0 { line("以前一条为基准·PDF未知", g) }
}

func shortRule(_ s: String) -> String { String(s.split(separator: "：").first ?? Substring(s)) }

func recordText(_ sid: String, _ r: EvidenceRecord) -> String {
    var s = r.role
    switch r.kind {
    case .request: s += " 请求#\(r.sequence ?? 0)"
    case .toolUse:
        s += r.sequence.map { " （请求#\($0) 的回复里）" } ?? ""
        if let name = engine.toolTargetName(sessionId: sid, record: r) { s += " 文件 \(name)" }
    case .prompt: s += ""
    default: s += " \(r.id.prefix(12))"
    }
    if let a = r.agentId { s += " [子agent \(a.prefix(8))]" }
    return s
}

func runReport() {
    guard let prefix = positional.first, let s = findSession(prefix) else { exit(1) }
    guard let a = engine.analysis(sessionId: s.sessionId) else {
        FileHandle.standardError.write("没有分析结果\n".data(using: .utf8)!)
        exit(1)
    }
    let previews = Dictionary(uniqueKeysWithValues: a.episodes.map {
        ($0.metrics.index, engine.promptPreview(sessionId: s.sessionId, episodeIndex: $0.metrics.index, maxCharacters: 30) ?? "")
    })
    if flag("--json") {
        struct Target: Encodable { var record: String; var file: String }
        struct Out: Encodable {
            var session: String; var folder: String; var analysis: SessionAnalysis; var promptPreviews: [String: String]
            var targets: [Target]
        }
        var targets: [Target] = []
        for r in a.judgments.flatMap(\.records) + a.corrections.flatMap(\.records) where r.kind == .toolUse {
            if let n = engine.toolTargetName(sessionId: s.sessionId, record: r) { targets.append(Target(record: r.id, file: n)) }
        }
        printJSON(Out(session: s.sessionId, folder: folder(s), analysis: a,
                      promptPreviews: Dictionary(uniqueKeysWithValues: previews.map { (String($0.key), $0.value) }),
                      targets: targets))
        return
    }
    print("会话 \(s.sessionId.prefix(8))（\(folder(s))）\(a.isRollup ? "  [明细已过保留期，只有汇总]" : "")")
    print("加权合计 \(fmt(a.weighted, 0))（额度估算，以普通输入 token 为 1）")
    print("")
    print("一、浪费分类汇总（各类别 + 未分析 = 加权合计；占比都以加权合计为分母）")
    print([pad("类别", 14, left: true), pad("加权", 12), pad("占比", 7), pad("判定数", 6), pad("可靠度", 6)].joined(separator: " "))
    for c in WasteCategory.allCases where c != .deadEnd && c != .overwrittenLater {
        let v = a.byCategory[c] ?? 0
        let n = a.judgmentCounts[c] ?? 0
        guard v > 0 || n > 0 else { continue }
        print([pad(c.title, 14, left: true), pad(fmt(v, 0), 12), pad(fmt(a.weighted > 0 ? v / a.weighted * 100 : 0, 1) + "%", 7),
               pad(c == .effective ? "-" : String(n), 6), pad(c == .effective ? "-" : c.reliability, 6)].joined(separator: " "))
    }
    if a.unanalyzedWeighted > 0 || a.unanalyzedReplies > 0 {
        print([pad("未分析（无请求记录）", 14, left: true), pad(fmt(a.unanalyzedWeighted, 0), 12),
               pad(fmt(a.weighted > 0 ? a.unanalyzedWeighted / a.weighted * 100 : 0, 1) + "%", 7),
               pad("\(a.unanalyzedReplies) 条回复", 6), pad("-", 6)].joined(separator: " "))
    }
    let sumCheck = a.byCategory.values.reduce(0, +)
    print("  浪费合计 \(fmt(a.wasteWeighted, 0))，浪费占比 \(fmt(a.wasteRatio * 100, 1))%（分母是加权合计减去未分析：\(fmt(a.analyzedWeighted, 0))），"
          + "各类别之和 \(fmt(sumCheck, 0))，加上未分析 \(fmt(sumCheck + a.unanalyzedWeighted, 0))")
    if a.unanalyzedReplies > 0 {
        print("  未分析：fork 出来的子 agent 自己的回复，它的文件里不记 api-request，还原不了上下文，所以不归入任何类别")
    }
    let later = a.judgments.filter { $0.category == .overwrittenLater }
    print("  跨 episode 被整文件覆盖的编辑（可能是需求变化，可靠度低，不计入合计）：\(later.count) 条，涉及 \(fmt(later.reduce(0) { $0 + $1.weighted }, 0)) 加权")
    let dead = a.judgments.filter { $0.category == .deadEnd }
    print("  死路探索（可靠度低，不计入合计）：\(dead.count) 条，涉及 \(fmt(dead.reduce(0) { $0 + $1.weighted }, 0)) 加权")
    print("  被中断请求的记录外估算（不计入合计）：输入约 \(fmt(a.offRecordTokens)) token")
    let noted = Dictionary(grouping: a.judgments.compactMap(\.estimateNote), by: { $0 }).mapValues(\.count)
    if !noted.isEmpty {
        print("  带估算标注的判定：" + noted.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value) 条" }.joined(separator: "，"))
    }
    if let b = a.baseline {
        print("  可疑标记基准（你所有 \(b.episodes) 个 episode）：浪费占比 75 分位 \(fmt(b.wasteRatioPercentile * 100, 1))%，加权 75 分位 \(fmt(b.weightedPercentile, 0))")
    }
    print("")
    print("二、episode 指标（prompt 只显示前 30 个字）")
    print([pad("#", 4), pad("prompt", 32, left: true), pad("加权", 10), pad("浪费%", 6), pad("携带", 8), pad("请求", 5), pad("工具", 5),
           pad("报错率", 6), pad("中断", 4), pad("API重试", 7), pad("插话", 4), pad("保留率", 6), pad("纠正", 4), "可疑"].joined(separator: " "))
    for e in a.episodes {
        let m = e.metrics
        print([pad(String(m.index), 4), pad(String((previews[m.index] ?? "").prefix(30)), 32, left: true), pad(fmt(m.weighted, 0), 10),
               pad(fmt(e.wasteRatio * 100, 0), 6), pad(fmt(e.carryWeighted, 0), 8), pad(String(m.requests.total + m.subagents.requests.total), 5),
               pad(String(m.toolCalls + m.subagents.toolCalls), 5), pad(e.toolErrorRate.map { fmt($0 * 100, 0) + "%" } ?? "-", 6),
               pad(String(m.requests.interrupted + m.subagents.requests.interrupted), 4),
               pad(String(m.requests.apiRetry + m.subagents.requests.apiRetry), 7), pad(String(m.interjections), 4),
               pad(e.retention.map { fmt($0 * 100, 0) + "%" } ?? "-", 6), pad(e.corrected ? "是" : "", 4),
               e.suspiciousReasons.joined(separator: "；")].joined(separator: " "))
    }
    print("")
    print("三、纠正判定")
    for c in a.corrections {
        print("  episode \(c.correctedEpisode) 被 episode \(c.correctingEpisode) 的 prompt 纠正：\(c.detail)")
        print("    prompt：\(previews[c.correctingEpisode] ?? "")")
    }
    if a.corrections.isEmpty { print("  （没有）") }
    print("  弱信号（整条 prompt 里的强纠正说法；不计入纠正，也不触发可疑标记）：")
    for w in a.weakSignals {
        print("  episode \(w.correctingEpisode) 的 prompt 含“\(w.phrases.joined(separator: "”“"))”"
              + (w.alsoCorrected ? "（正式规则也判为纠正）" : "") + "：\(previews[w.correctingEpisode] ?? "")")
    }
    if a.weakSignals.isEmpty { print("    （没有）") }
    print("")
    let limit = Int(option("--limit") ?? "0") ?? 0
    let list = limit > 0 ? Array(a.judgments.prefix(limit)) : a.judgments
    print("四、判定依据（共 \(a.judgments.count) 条\(limit > 0 && a.judgments.count > limit ? "，只列前 \(limit) 条" : "")）")
    for (n, j) in list.enumerated() {
        let where_ = j.requestSequence.map { "请求#\($0)" } ?? "-"
        print("  [\(n + 1)] \(j.category.title)（\(j.reliability)）\(where_)\(j.agentId.map { " [子agent \($0.prefix(8))]" } ?? "") episode \(j.episodeIndex.map(String.init) ?? "-")  计入 \(fmt(j.weighted, 0)) 加权\(j.countedInTotals ? "" : "（不计入合计）")")
        print("      规则：\(j.rule)")
        print("      依据：\(j.detail)")
        if let note = j.estimateNote { print("      标注：\(note)") }
        print("      记录：\(j.records.map { recordText(s.sessionId, $0) }.joined(separator: "；"))")
    }
}

func runPrune() {
    let days = Int(option("--days") ?? "90") ?? 90
    var c = config
    c.detailRetentionDays = days
    guard let e = try? TokenEfficiencyEngine(configuration: c) else { exit(1) }
    let n = e.pruneExpiredDetails()
    print("转成汇总的会话：\(n) 个（最后活动早于 \(days) 天）")
}

func runDBStats() {
    let path = config.databaseURL.path
    var sizes: [(String, Int)] = []
    for suffix in ["", "-wal"] {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path + suffix)
        sizes.append((suffix.isEmpty ? "数据库" : "WAL", (attrs?[.size] as? NSNumber)?.intValue ?? 0))
    }
    for (k, v) in sizes { print("\(k)：\(fmt(Double(v) / 1e6, 2)) MB") }
    let tables = TokenEfficiencyDebug.tableSizes(databaseURL: config.databaseURL)
    if !tables.isEmpty {
        print("各表和索引：")
        for t in tables where t.bytes >= 10_000 { print("  \(pad(t.name, 28, left: true)) \(pad(fmt(Double(t.bytes) / 1e6, 2), 8)) MB") }
    }
}

// MARK: 计费对账（调试用，不在帮助里）

/// 和 ClaudeUsageBar 的 --dump-replies 对账：每条计费记录、每行账本、每个文件的修改时间，制表符分隔（只有 ID 和数字）。
func runBillingDump() {
    func ms(_ d: Date?) -> String { d.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-" }
    var lines: [String] = []
    for b in engine.billingReplies(from: .distantPast, to: .distantFuture) {
        lines.append(["B", b.filePath, b.messageId ?? "-", b.requestId ?? "-", b.model, ms(b.timestamp), String(b.input),
                      String(b.output), String(b.cacheRead), String(b.cacheWrite), String(b.cacheWrite1h), String(b.webSearches),
                      b.speed ?? "-", b.inferenceGeo ?? "-", b.hasUsage ? "1" : "0", b.family, b.isOwned ? "1" : "0",
                      b.isSidechain ? "1" : "0", b.agentId ?? "-", b.sessionId].joined(separator: "\t"))
    }
    for l in engine.ledgers(writtenSince: .distantPast) {
        let models = l.models.map { "\($0.model):\($0.input),\($0.output),\($0.cacheRead),\($0.cacheWrite),"
            + String(format: "%.10f", $0.cost) }.joined(separator: ";")
        lines.append(["L", l.key, l.sessionId, String(format: "%.3f", l.startTime), String(format: "%.10f", l.totalCost),
                      ms(l.writtenBefore), models].joined(separator: "\t"))
    }
    print(lines.joined(separator: "\n"))
}

// MARK: 纠正标注清单（调试用，不在帮助里）

/// 把几个会话里亲手输入的 prompt 列成标注清单（Markdown），写到 --out 指定的本地文件，不进库。
/// 每条给前 --chars 个字（默认 80）、正式规则和弱信号的判定，留一列给人工标注。只在终端打印条数。
/// --until 时间（ISO 8601）之前的进正文，之后的放附录。--json：只打印判定（没有原文），给打分脚本用。
func runLabelCorrections() {
    let prefixes = (option("--sessions") ?? "").split(separator: ",").map(String.init)
    let chars = Int(option("--chars") ?? "80") ?? 80
    let until = option("--until").flatMap { ISO8601DateFormatter().date(from: $0) }
    struct Row: Encodable {
        var session: String; var episode: Int; var time: Date?; var formal: Bool; var formalText: String
        var weak: Bool; var weakText: String; var main: Bool
    }
    var rows: [(row: Row, preview: String)] = []
    for p in prefixes {
        guard let s = findSession(p), let a = engine.analysis(sessionId: s.sessionId) else { continue }
        let byIndex = Dictionary(uniqueKeysWithValues: a.episodes.map { ($0.metrics.index, $0) })
        for e in a.episodes where e.metrics.start == .typed || e.metrics.start == .queued {
            let i = e.metrics.index
            var formal = false, formalText = "否", weak = false, weakText = "否"
            if let prev = byIndex[i - 1] {
                if let c = a.corrections.first(where: { $0.correctingEpisode == i }) {
                    formal = true
                    var why: [String] = []
                    if let kw = c.keyword { why.append("开头关键词“\(kw)”") }
                    if c.reasons.contains(.editsOverturned) { why.append("编辑被推翻") }
                    if c.reasons.contains(.afterInterrupt) { why.append("紧随中断") }
                    formalText = "是：" + why.joined(separator: "、")
                } else if prev.interrupted {
                    formalText = "否（上一轮有中断，单独不算）"
                }
                if let w = a.weakSignals.first(where: { $0.correctingEpisode == i }) {
                    weak = true
                    weakText = "是：" + w.phrases.map { "“\($0)”" }.joined()
                }
            } else {
                formalText = "—（会话第一条）"
                weakText = "—"
            }
            let main = until.map { (e.metrics.startTime ?? .distantFuture) <= $0 } ?? true
            let preview = engine.promptPreview(sessionId: s.sessionId, episodeIndex: i, maxCharacters: chars) ?? "（会话文件已清理）"
            rows.append((Row(session: String(s.sessionId.prefix(8)), episode: i, time: e.metrics.startTime, formal: formal,
                             formalText: formalText, weak: weak, weakText: weakText, main: main), preview))
        }
    }
    if flag("--json") {
        printJSON(rows.map(\.row))
        return
    }
    guard let out = option("--out") else {
        FileHandle.standardError.write("要用 --out 指定输出文件\n".data(using: .utf8)!)
        exit(1)
    }
    let df = DateFormatter()
    df.dateFormat = "MM-dd HH:mm"
    func cell(_ s: String) -> String {
        s.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }
    func table(_ list: [(row: Row, preview: String)], start: Int) -> [String] {
        var lines = ["| # | 会话 | episode | 时间 | 前 \(chars) 个字 | 现有规则 | 弱信号 | 你的标注（是 / 否纠正） |",
                     "|---|---|---|---|---|---|---|---|"]
        for (n, x) in list.enumerated() {
            lines.append("| \(start + n) | \(x.row.session) | \(x.row.episode) | \(x.row.time.map(df.string) ?? "-") | "
                         + "\(cell(x.preview)) | \(cell(x.row.formalText)) | \(cell(x.row.weakText)) |  |")
        }
        return lines
    }
    let mainRows = rows.filter(\.row.main), extra = rows.filter { !$0.row.main }
    var md: [String] = []
    md.append("# 纠正标注清单")
    md.append("")
    md.append("生成于 \(ISO8601DateFormatter().string(from: Date()))。只在本机，不进库；内容是你亲手输入的 prompt 的开头 \(chars) 个字。")
    md.append("")
    md.append("**怎么填**：在最后一列写“是”或“否”。“是”= 这条 prompt 在纠正上一轮的结果（指出做错了、没按要求做、要改回等）；"
              + "只是提新需求、确认通过、继续下一步，填“否”。拿不准可以写“?”，打分时不计。")
    md.append("")
    md.append("**两列判定**：")
    md.append("- 现有规则：开头 40 个字里的纠正关键词，或上一轮的编辑一半以上在这一轮被推翻（这次改过：紧随中断单独不再算）。")
    md.append("- 弱信号：整条 prompt 里的强纠正说法，如“不一致”“没有按”“不对”“和计划不一”（引号里只是提到这个词的不算）。不计入纠正。")
    md.append("")
    md.append("## 正文（\(mainRows.count) 条\(until.map { "，截至 \(df.string(from: $0))" } ?? "")）")
    md.append("")
    md += table(mainRows, start: 1)
    if !extra.isEmpty {
        md.append("")
        md.append("## 附录：之后新增的 \(extra.count) 条（可选，标了也会一起算）")
        md.append("")
        md += table(extra, start: mainRows.count + 1)
    }
    md.append("")
    do {
        try md.joined(separator: "\n").write(toFile: (out as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
    } catch {
        FileHandle.standardError.write("写文件失败\n".data(using: .utf8)!)
        exit(1)
    }
    print("写了 \(rows.count) 条：正文 \(mainRows.count) 条，附录 \(extra.count) 条；现有规则判为纠正 \(rows.filter(\.row.formal).count) 条，"
          + "弱信号 \(rows.filter(\.row.weak).count) 条")
}

// MARK: 入口

// 调试用（不在帮助里）：把一个 JSON 文件编成规范化字节写到另一个文件，用来和其他实现逐字节比对。
if command == "_canon", positional.count == 2 {
    let data = FileManager.default.contents(atPath: positional[0]) ?? Data()
    let bytes = TokenEfficiencyDebug.canonicalBytes(jsonLine: [UInt8](data)) ?? []
    FileManager.default.createFile(atPath: positional[1], contents: Data(bytes))
    exit(bytes.isEmpty ? 1 : 0)
}

// 调试用：重算全部 blob 的规范化哈希，看能复现多少
if command == "_verify-blobs" {
    let r = TokenEfficiencyDebug.verifyBlobHashes(roots: config.projectRoots)
    print("blob 哈希复现：\(r.matched)/\(r.checked)（\(fmt(r.checked > 0 ? Double(r.matched) / Double(r.checked) * 100 : 0, 3))%）")
    exit(0)
}

if !["sync", "watch", "_canon", "prune", "dbstats", "pdf-scan", "history-backfill"].contains(command) && !flag("--no-sync") {
    engine.backfillSync()
    engine.refreshSync()
}
switch command {
case "sync": runSync()
case "pdf-scan": runPDFScan()
case "sessions": runSessions()
case "episodes": runEpisodes()
case "requests": runRequests()
case "reconcile": runReconcile()
case "daily": runDaily()
case "check": runCheck()
case "watch": runWatch()
case "report": runReport()
case "prune": runPrune()
case "dbstats": runDBStats()
case "history": runHistory()
case "history-backfill": runHistoryBackfill()
case "_label-corrections": runLabelCorrections()
case "_billing": runBillingDump()
default:
    print(usageText)
    exit(1)
}
