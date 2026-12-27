import Foundation

// MARK: - 评审的输入（2026-11-08，开发说明“手动触发 LLM 评审”，第 4 阶段）
//
// 和摘要一样：点「评审」的那一刻现读会话文件拼出来（库里不存原文），用完就扔。宿主按开发说明第 7 节拼成输入包（上限 8k token）、
// 确认后调用 claude -p，结果用 saveReview 存进库。只读主线程的文件：工具调用只列主线程的（指标里的数字含子 agent）。

/// 一轮里主线程的一个工具调用
public struct ReviewToolLine: Sendable, Equatable {
    public enum Outcome: String, Sendable {
        case ok, error, denied
        /// 这一轮里没有它的结果（被中断、还在跑，或者结果那一行太长没读）
        case noResult
    }

    public var name: String
    /// 目标文件、命令、搜索词等的前 80 字（空白合成一个空格）；没有是空的
    public var target: String
    public var outcome: Outcome
    /// 报错、权限拒绝时结果文字的前 300 字（空白合成一个空格）
    public var errorText: String?

    public init(name: String, target: String, outcome: Outcome, errorText: String?) {
        self.name = name
        self.target = target
        self.outcome = outcome
        self.errorText = errorText
    }
}

/// 这一轮过程里的一步：一个工具调用，或者“这里被用户中断了”
public enum ReviewStep: Sendable, Equatable {
    case tool(ReviewToolLine)
    /// 用户按了中断（记录里的“[Request interrupted by user…”）
    case interrupted
    /// 引擎判出这一轮有请求被中断，但记录里没有那行字（Claude Code 2.1.310 起有的中断不留标记，开发说明规则 11）：位置不知道
    case interruptedUnmarked
}

/// 评审一轮用的材料
public struct ReviewEpisodeInput: Sendable, Equatable {
    public var sessionId: String
    public var index: Int
    public var promptId: String?
    /// 这一轮的 prompt 全文（`ReviewText.prompt` 的写法：粘贴的内容换成“[粘贴了 N 字]”、图片写“[图片 N 张]”、保留换行）
    public var prompt: String
    /// 前一轮、下一轮的 prompt（同样的写法；斜杠命令写“/命令名”）；没有是 nil
    public var previousPrompt: String?
    public var nextPrompt: String?
    /// 主线程的工具调用和中断，按先后
    public var steps: [ReviewStep]
    /// 这一轮主线程最后一段文字回复的前 500 字（空白合成一个空格；没有是空的）
    public var lastReply: String
    /// 有文字的思考块按先后拼起来的前 300 字（没有是空的）
    public var thinking: String
    /// 这一轮结束了没有：不是最后一轮；或者最后一样是文字回复、被你中断
    public var finished: Bool
    /// 会话的工作目录（宿主找项目级的 CLAUDE.md）
    public var cwd: String?

    public init(sessionId: String, index: Int, promptId: String?, prompt: String, previousPrompt: String?, nextPrompt: String?,
                steps: [ReviewStep], lastReply: String, thinking: String, finished: Bool, cwd: String?) {
        self.sessionId = sessionId
        self.index = index
        self.promptId = promptId
        self.prompt = prompt
        self.previousPrompt = previousPrompt
        self.nextPrompt = nextPrompt
        self.steps = steps
        self.lastReply = lastReply
        self.thinking = thinking
        self.finished = finished
        self.cwd = cwd
    }
}

public enum ReviewInputProblem: Error, Equatable, Sendable {
    /// 没有这个会话、没有这一轮
    case noSession, noEpisode
    /// 会话文件已被清理（只剩汇总）或读不到
    case fileGone
    /// 会话文件和库里记的对不上（这一轮那一行的 promptId 不一样：文件被改写了，引擎还没重新读）
    case fileChanged
}

/// 评审用的文字截法（引擎、宿主共用）
public enum ReviewText {
    /// prompt 全文：粘贴的内容（`<pasted_content …>…</pasted_content …>`；没有结束标签的到结尾）换成“[粘贴了 N 字]”，
    /// 去掉开头的包装标签（`PromptText.clean`），保留换行；有图片时最后一行写“[图片 N 张]”
    public static func prompt(texts: [String], images: Int) -> String {
        var t = Substring(texts.joined(separator: "\n"))
        var out = ""
        while let open = t.range(of: "<pasted_content") {
            out += t[..<open.lowerBound]
            let body = t[open.upperBound...].firstIndex(of: ">").map { t.index(after: $0) } ?? t.endIndex
            if let close = t.range(of: "</pasted_content", range: body..<t.endIndex) {
                out += "[粘贴了 \(t[body..<close.lowerBound].count) 字]"
                t = t[close.upperBound...]
                t = t.firstIndex(of: ">").map { t[t.index(after: $0)...] } ?? t[t.endIndex...]
            } else {
                out += "[粘贴了 \(t[body...].count) 字]"
                t = t[t.endIndex...]
            }
        }
        out += t
        var cleaned = PromptText.clean(out).trimmingCharacters(in: .whitespacesAndNewlines)
        if images > 0 { cleaned += (cleaned.isEmpty ? "" : "\n") + "[图片 \(images) 张]" }
        return cleaned
    }

    /// 空白合成一个空格，取前 n 个字
    public static func flat(_ s: String, _ n: Int) -> String {
        String(s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(n))
    }

    /// 工具调用的目标：按这个顺序取第一个有的字段
    static let targetKeys = ["file_path", "notebook_path", "path", "command", "pattern", "url", "query", "skill", "description", "prompt"]

    static func target(_ input: JValue?) -> String {
        guard let input else { return "" }
        for k in targetKeys {
            guard let s = input[k]?.string, !s.isEmpty else { continue }
            return k.hasSuffix("path") ? path(s, 80) : flat(s, 80)
        }
        return ""
    }

    /// 文件路径：主目录换成 ~；太长时留结尾（文件名比开头的目录有用；2026-11-08 合并前的评审指出，截前 80 字会丢掉文件名）
    static func path(_ s: String, _ n: Int) -> String {
        let home = NSHomeDirectory()
        var t = s
        if t == home { t = "~" } else if t.hasPrefix(home + "/") { t = "~" + t.dropFirst(home.count) }
        return t.count <= n ? t : "…" + String(t.suffix(n - 1))
    }
}

extension TokenEfficiencyEngine {
    /// 这几轮的 prompt 全文（`ReviewText.prompt` 的写法，和发给模型的一样；斜杠命令写“/命令名”），只读每轮的第一行。
    /// 详情窗口显示评审的“原文与改写”用；读不到的轮次没有
    public func reviewPrompts(sessionId: String, episodeIndices: Set<Int>) -> [Int: String] {
        guard !episodeIndices.isEmpty, let a = analysis(sessionId: sessionId), let path = filePath(sessionId: sessionId, agentId: nil),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return [:] }
        var out: [Int: String] = [:]
        for e in a.episodes where episodeIndices.contains(e.metrics.index) {
            if e.metrics.start == .slashCommand { out[e.metrics.index] = "/" + (e.metrics.commandName ?? ""); continue }
            guard let start = e.promptOffset, start < data.count else { continue }
            let end = data[start...].firstIndex(of: 0x0A) ?? data.count
            guard let rec = JSONParser.parse(Array(data[start..<end])), let content = rec["message"]?["content"] else { continue }
            let images = (content.array ?? []).filter { $0["type"]?.string == "image" }.count
            out[e.metrics.index] = ReviewText.prompt(texts: FileAnalyzer.texts(content), images: images)
        }
        return out
    }

    /// 评审第 episodeIndex 轮用的材料（见文件开头）。后台调用：要读这个会话的文件（几 MB 时几十毫秒）
    public func reviewInput(sessionId: String, episodeIndex: Int) -> Result<ReviewEpisodeInput, ReviewInputProblem> {
        guard let a = analysis(sessionId: sessionId) else { return .failure(.noSession) }
        let eps = a.episodes.filter { $0.metrics.start != .preamble }
        guard let i = eps.firstIndex(where: { $0.metrics.index == episodeIndex }) else { return .failure(.noEpisode) }
        guard let path = filePath(sessionId: sessionId, agentId: nil),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return .failure(.fileGone) }
        let offsets = eps.map(\.promptOffset)
        // 每轮在文件里的范围：从这一轮 prompt 那一行到下一轮 prompt 那一行（最后一轮到文件末尾），和摘要一样
        func segment(_ k: Int) -> Data.SubSequence? {
            guard k >= 0, k < eps.count, let start = offsets[k], start < data.count else { return nil }
            let end = offsets[(k + 1)...].compactMap { $0 }.first.map { min($0, data.count) } ?? data.count
            return start < end ? data[start..<end] : nil
        }
        func promptText(_ k: Int) -> String? {
            guard k >= 0, k < eps.count else { return nil }
            if eps[k].metrics.start == .slashCommand { return "/" + (eps[k].metrics.commandName ?? "") }
            guard let seg = segment(k), let first = seg.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first,
                  let rec = JSONParser.parse(Array(first)), let content = rec["message"]?["content"] else { return nil }
            let images = (content.array ?? []).filter { $0["type"]?.string == "image" }.count
            return ReviewText.prompt(texts: FileAnalyzer.texts(content), images: images)
        }
        guard let seg = segment(i), let prompt = promptText(i) else { return .failure(.fileGone) }
        // 读到的那一行要是这一轮的（文件被改写、引擎还没重新读时，偏移可能落到别的记录上）
        if let want = eps[i].metrics.promptId, let first = seg.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first,
           let rec = JSONParser.parse(Array(first)), let got = rec["promptId"]?.string, got != want {
            return .failure(.fileChanged)
        }

        var steps: [ReviewStep] = []
        var callIndex: [String: Int] = [:]
        var lastReply = "", thinking = ""
        enum Last { case none, text, tool, interrupted }
        var last = Last.none
        var stoppedAtNextInput = false
        var nextFromFile: String?
        var lines = seg.split(separator: 0x0A, omittingEmptySubsequences: true).makeIterator()
        _ = lines.next()                                   // prompt 那一行
        while let line = lines.next() {
            guard line.count < (8 << 20), let rec = JSONParser.parse(Array(line)) else { continue }
            let type = rec["type"]?.string
            if type == "assistant", rec["isSidechain"]?.bool != true, let blocks = rec["message"]?["content"]?.array {
                for b in blocks {
                    switch b["type"]?.string {
                    case "text":
                        let t = ReviewText.flat(b["text"]?.string ?? "", 500)
                        if !t.isEmpty { lastReply = t; last = .text }
                    case "thinking":
                        if let t = b["thinking"]?.string, !t.isEmpty, thinking.count < 300 {
                            thinking = String(ReviewText.flat(thinking.isEmpty ? t : thinking + " " + t, 300))
                        }
                    case "tool_use":
                        let id = b["id"]?.string ?? UUID().uuidString
                        callIndex[id] = steps.count
                        steps.append(.tool(ReviewToolLine(name: b["name"]?.string ?? "?", target: ReviewText.target(b["input"]),
                                                          outcome: .noResult, errorText: nil)))
                        last = .tool
                    default:
                        continue
                    }
                }
            } else if type == "user", let content = rec["message"]?["content"] {
                // 引擎还没读到的下一条输入（最后一轮读到文件末尾时会碰上）：到这里为止
                let source = rec["promptSource"]?.string
                // 读到了下一条输入，这一轮就结束了（不用等引擎读到它，2026-11-09 合并前复查的可选 C）
                if source == "typed" || (source == "queued" && rec["origin"]?["kind"]?.string == "human") {
                    stoppedAtNextInput = true
                    // 引擎还没把它分成下一轮：下一条就用这一条（判断是不是纠正要看它）
                    let images = (content.array ?? []).filter { $0["type"]?.string == "image" }.count
                    nextFromFile = ReviewText.prompt(texts: FileAnalyzer.texts(content), images: images)
                    break
                }
                if let blocks = content.array, blocks.contains(where: { $0["type"]?.string == "tool_result" }) {
                    let denied = rec["toolDenialKind"]?.string != nil
                    for b in blocks where b["type"]?.string == "tool_result" {
                        guard let id = b["tool_use_id"]?.string, let k = callIndex[id], case .tool(var t) = steps[k] else { continue }
                        let isError = b["is_error"]?.bool == true
                        t.outcome = denied ? .denied : (isError ? .error : .ok)
                        if denied || isError {
                            t.errorText = ReviewText.flat(FileAnalyzer.texts(b["content"] ?? .text("")).joined(separator: " "), 300)
                        }
                        steps[k] = .tool(t)
                    }
                    last = .tool
                } else if FileAnalyzer.texts(content).first?.hasPrefix("[Request interrupted by user") == true {
                    steps.append(.interrupted)
                    last = .interrupted
                }
            }
        }
        // 引擎判出被中断、记录里却没有那行字的：过程最后补一行（位置不知道），也算这一轮结束了
        if eps[i].interrupted && !steps.contains(.interrupted) { steps.append(.interruptedUnmarked) }
        let finished = i < eps.count - 1 || stoppedAtNextInput || last == .text || last == .interrupted || eps[i].interrupted
        return .success(ReviewEpisodeInput(
            sessionId: sessionId, index: episodeIndex, promptId: eps[i].metrics.promptId, prompt: prompt,
            previousPrompt: promptText(i - 1), nextPrompt: promptText(i + 1) ?? nextFromFile, steps: steps, lastReply: lastReply,
            thinking: thinking, finished: finished, cwd: session(id: sessionId)?.cwd))
    }
}
