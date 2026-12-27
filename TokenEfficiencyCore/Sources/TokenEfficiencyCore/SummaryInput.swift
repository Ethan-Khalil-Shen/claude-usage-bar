import Foundation

// MARK: - 生成摘要的输入（2026-11-07，history-ui 第 7 步）
//
// 点“生成摘要”的那一刻现读会话文件拼出来（库里不存原文），用完就扔。宿主按计划第三节第 5 条的截断规则拼成输入包、
// 调用 claude -p，结果和这次调用的用量用 saveSummary 存进库。

/// 一轮：prompt 的开头和这一轮主线程最后一段回复的开头
public struct SummaryInputEpisode: Sendable, Equatable {
    public var index: Int
    /// prompt 的前 promptChars 个字：粘贴的内容整段去掉，空白合成一个空格（和库里存的第一条 prompt 同一个截法）；
    /// 斜杠命令写“/命令名”；会话文件已被清理、读不到时是 nil
    public var prompt: String?
    /// 这一轮主线程最后一条有文字的回复的前 replyChars 个字（空白合成一个空格）；这一轮没有文字回复是空的，读不到是 nil
    public var reply: String?

    public init(index: Int, prompt: String?, reply: String?) {
        self.index = index
        self.prompt = prompt
        self.reply = reply
    }
}

/// 一个会话的输入（固定部分 + 逐轮部分）
public struct SummaryInput: Sendable {
    public var sessionId: String
    public var title: String?
    /// 改过的文件名 → 次数；按工具名的调用、报错次数（会话概要里的，主线程加子 agent）
    public var editedFiles: [String: Int]
    public var tools: [String: ToolStat]
    /// 每轮（“开头”那一轮不算），按先后
    public var episodes: [SummaryInputEpisode]
    /// 这个会话主线程文件实测的字符 / token；没有是 nil（宿主按 2.8）
    public var charactersPerToken: Double?

    public init(sessionId: String, title: String?, editedFiles: [String: Int], tools: [String: ToolStat],
                episodes: [SummaryInputEpisode], charactersPerToken: Double?) {
        self.sessionId = sessionId
        self.title = title
        self.editedFiles = editedFiles
        self.tools = tools
        self.episodes = episodes
        self.charactersPerToken = charactersPerToken
    }
}

extension TokenEfficiencyEngine {
    /// Claude Code 存会话记录的项目目录名：cwd 里 ASCII 字母、数字以外的字符都换成 `-`（`/`、`.`、`_`、中文都是）
    public static func projectDirectoryName(forPath path: String) -> String {
        String(path.unicodeScalars.map { s -> Character in
            s.isASCII && (CharacterSet.alphanumerics.contains(s)) ? Character(s) : "-"
        })
    }

    /// 生成摘要用的输入（见文件开头）。会话不存在是 nil；会话文件已被清理时各轮的 prompt、reply 是 nil
    public func summaryInput(sessionId: String, promptChars: Int = 200, replyChars: Int = 200) -> SummaryInput? {
        guard let a = analysis(sessionId: sessionId), let digest = sessionDigest(sessionId: sessionId) else { return nil }
        let title = session(id: sessionId)?.title
        let path = filePath(sessionId: sessionId, agentId: nil)
        let ratio = (try? withReader { reader -> Double? in
            var out: Double?
            try reader.db.prepare("SELECT ratio FROM files WHERE session_id = ? AND kind = 'main'").bind(sessionId).rows { r in
                out = r.optDouble(0)
            }
            return out
        }) ?? nil
        let data = path.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0), options: .mappedIfSafe) }
        let eps = a.episodes.filter { $0.metrics.start != .preamble }
        // 每轮在文件里的范围：从这一轮 prompt 那一行到下一轮 prompt 那一行（最后一轮到文件末尾）
        let offsets = eps.map(\.promptOffset)
        let assistant = Array("\"assistant\"".utf8)
        var out: [SummaryInputEpisode] = []
        for (i, e) in eps.enumerated() {
            var prompt: String? = e.metrics.start == .slashCommand ? "/" + (e.metrics.commandName ?? "") : nil
            var reply: String?
            if let data, let start = offsets[i], start < data.count {
                let end = offsets[(i + 1)...].compactMap { $0 }.first.map { min($0, data.count) } ?? data.count
                if start < end {
                    var lines = data[start..<end].split(separator: 0x0A, omittingEmptySubsequences: true).makeIterator()
                    if let first = lines.next(), prompt == nil, let rec = JSONParser.parse(Array(first)),
                       let content = rec["message"]?["content"] {
                        prompt = FirstPrompt.extract(FileAnalyzer.texts(content), maxCharacters: promptChars)
                    }
                    var last = ""
                    while let line = lines.next() {
                        // 先粗看一眼有没有 "assistant"，省得每行都解析；很长的行（大段工具结果）跳过
                        guard line.count < (8 << 20), line.firstRange(of: assistant) != nil,
                              let rec = JSONParser.parse(Array(line)), rec["type"]?.string == "assistant",
                              let content = rec["message"]?["content"] else { continue }
                        let text = FileAnalyzer.texts(content).joined(separator: " ")
                            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                        if !text.isEmpty { last = text }
                    }
                    reply = String(last.prefix(replyChars))
                }
            }
            out.append(SummaryInputEpisode(index: e.metrics.index, prompt: prompt, reply: reply))
        }
        return SummaryInput(sessionId: sessionId, title: title, editedFiles: digest.editedFiles, tools: digest.tools,
                            episodes: out, charactersPerToken: ratio)
    }
}
