import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 金额回归基准的引擎这一半（2026-11-07，删旧的读文件代码之前冻结）：仓库的 testdata/golden-cost 里打过码的真实记录
/// （子代理和 fork 副本、后台调用、跨 0 点、session-owner、Haiku、非 Claude 模型、<synthetic>、几种账）读进引擎，
/// 每条回复的 token、模型、会话、子代理、归属和每本账，要和存下的 expected-billing.txt 逐行相同。
/// 金额（价格表、合并、后台调用的分摊）在 App 的 Cost.swift 里算，那一半在 App 的自检「金额回归基准」里比 --dump-cost。
/// 有意改了解析、要更新标准答案：先列出全部差异、逐条说明原因、用户确认后，再用 GOLDEN_RECORD=1 跑一次这个测试重写文件。
@Suite("金额回归基准")
struct GoldenBillingTests {
    /// 仓库根目录下的 testdata/golden-cost（这个文件在 TokenEfficiencyCore/Tests/TokenEfficiencyCoreTests/ 里）
    private static let golden = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/golden-cost")
    /// 夹具里 .jsonl 的个数（两项测试共用）
    static let fixtureFileCount = 15

    @Test("夹具读进引擎以后，每条回复和每本账和 expected-billing.txt 逐行相同")
    func billingFeedMatchesGolden() throws {
        let fm = FileManager.default
        let settings = try String(contentsOf: Self.golden.appendingPathComponent("settings.txt"), encoding: .utf8)
        let nowText = try #require(settings.split(separator: "\n").first { $0.hasPrefix("now=") }?.dropFirst(4))
        let now = try #require(ISO8601DateFormatter().date(from: String(nowText)))
        let fx = try Fixture()
        let source = Self.golden.appendingPathComponent("projects")
        for folder in try fm.contentsOfDirectory(atPath: source.path) where !folder.hasPrefix(".") {
            try fm.copyItem(at: source.appendingPathComponent(folder), to: fx.projects.appendingPathComponent(folder))
        }
        // 最后一本账后面没有带时间的记录时，写入时间按文件的修改时间算：设成固定的时刻，结果才不随哪天跑变
        var files = 0
        if let walker = fm.enumerator(at: fx.projects, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where url.pathExtension == "jsonl" {
                try fm.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
                files += 1
            }
        }
        #expect(files == Self.fixtureFileCount)
        let engine = try fx.engine()
        engine.backfillSync()

        // 文件路径换成相对夹具的（临时目录有 /var 和 /private/var 两种写法，都去掉）
        let roots = [fx.projects.path + "/", fx.projects.resolvingSymlinksInPath().path + "/"]
        func rel(_ path: String) -> String {
            for root in roots where path.hasPrefix(root) { return String(path.dropFirst(root.count)) }
            return path
        }
        func ms(_ d: Date?) -> String { d.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-" }
        var lines: [String] = []
        for b in engine.billingReplies(from: .distantPast, to: .distantFuture) {
            lines.append(["B", rel(b.filePath), b.messageId ?? "-", b.requestId ?? "-", b.model, ms(b.timestamp), String(b.input),
                          String(b.output), String(b.cacheRead), String(b.cacheWrite), String(b.cacheWrite1h), String(b.webSearches),
                          b.speed ?? "-", b.inferenceGeo ?? "-", b.hasUsage ? "1" : "0", b.family, b.isOwned ? "1" : "0",
                          b.isSidechain ? "1" : "0", b.agentId ?? "-", b.sessionId].joined(separator: "\t"))
        }
        for l in engine.ledgers(writtenSince: .distantPast) {
            let models = l.models.map { "\($0.model):\($0.input),\($0.output),\($0.cacheRead),\($0.cacheWrite),"
                + String(format: "%.10f", $0.cost) }.sorted().joined(separator: ";")
            lines.append(["L", rel(l.key), l.sessionId, String(format: "%.3f", l.startTime), String(format: "%.10f", l.totalCost),
                          ms(l.writtenBefore), models].joined(separator: "\t"))
        }
        let actual = lines.sorted().joined(separator: "\n") + "\n"
        let expectedURL = Self.golden.appendingPathComponent("expected-billing.txt")
        if ProcessInfo.processInfo.environment["GOLDEN_RECORD"] == "1" {
            try actual.write(to: expectedURL, atomically: true, encoding: .utf8)
            return
        }
        let expected = try String(contentsOf: expectedURL, encoding: .utf8)
        let a = actual.split(separator: "\n", omittingEmptySubsequences: false)
        let e = expected.split(separator: "\n", omittingEmptySubsequences: false)
        let differing = zip(a, e).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        #expect(a.count == e.count, "行数不一样：现在 \(a.count)，标准答案 \(e.count)")
        #expect(differing.isEmpty, "第 \(differing.prefix(5).map { $0 + 1 }) 行不一样，比如现在是「\(differing.first.map { a[$0] } ?? "")」")
        // 夹具里该有的情况都在
        #expect(lines.filter { $0.hasPrefix("B") }.count > 100 && lines.filter { $0.hasPrefix("L") }.count >= 5)
        #expect(lines.contains { $0.hasPrefix("B") && $0.contains("\tclaude-haiku-5-5\t") })
        #expect(lines.contains { $0.hasPrefix("B") && $0.contains("/subagents/agent-") })
    }

    /// 打码的检查（2026-11-10 验收 中-3）：原来打码以后只搜了斜杠写法的 /Users/<用户名>，漏了横杠编码的目录名和相对主目录的路径，
    /// 一行 file-history-snapshot 的键（trackedFileBackups）带着真实路径进了 git。这个测试只是兜底：新夹具还要照 README「打码」逐类看过。
    /// - 每个 .jsonl 逐行解析，看每个键和字符串值（解析以后再看，\u 转义的中文、\/ 转义的路径也看得到）：含 / 的只能是 fixture 的路径；
    ///   会话、账号、组织的 ID 只能是假的；不能有邮箱；工具定义的属性名只能是假名字的样子；非 ASCII 的只能是打码的标记。
    /// - 所有文件（README 也算）都不能有本机的主目录（斜杠、横杠两种写法）和路径、邮箱样子的本机用户名
    ///   （裸的用户名不找：可能是 user、claude 这种常见词）；标准答案和 settings.txt 另外不能有真实路径常见的几段。
    /// - 失败时只写哪个文件、第几行、哪一类，不把值和用户名打出来。访达建的 .DS_Store 不看，别的隐藏文件照样看、照样列出来。
    @Test("夹具里没有本机的用户名和真实路径，非 ASCII 的文字只有打码的标记")
    func fixturesAreRedacted() throws {
        let fm = FileManager.default
        let user = NSUserName(), home = NSHomeDirectory()
        var needles: [(text: String, label: String)] = []
        if home.count > 1 {
            let dashed = home.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
            for form in Set([home, dashed]) { needles.append((form, "本机主目录")) }
        }
        // 路径、邮箱样子的用户名要带边界（“/test” 会撞上 scripts/test.sh、“/agent” 会撞上 /subagents/agent-…）
        let userPatterns: [NSRegularExpression] = try user.isEmpty ? [] : [
            NSRegularExpression(pattern: "/" + NSRegularExpression.escapedPattern(for: user) + "(?![A-Za-z0-9._-])"),
            NSRegularExpression(pattern: "(?<![A-Za-z0-9._%+-])" + NSRegularExpression.escapedPattern(for: user) + "@")]
        let segments = ["Documents/", "Library/", "memory/", ".claude/"]
        let otherUsers = try NSRegularExpression(pattern: "[/-]Users[/-](?!fixture\\b)", options: [.caseInsensitive])
        let email = try NSRegularExpression(pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
        let fakeID = try NSRegularExpression(pattern: "^00000000-0000-4000-8000-0000000000[0-9]{2}$")
        let fakeProperty = try NSRegularExpression(pattern: "^(f|fd|fld|field|fieldno)[0-9]+$")
        let idFields: Set<String> = ["sessionId", "session_id", "parentSessionId", "continuedInSessionId", "accountUuid", "organizationUuid"]
        let allowedNonASCII: Set<String> = ["（已打码）", "子代理（已打码）", "标题（已打码）"]
        func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        var problems = Set<String>()
        func checkString(_ s: String, isKey: Bool, file: String, line: Int) {
            let at = "\(file) 第 \(line) 行"
            if s.contains("/"), !(s.hasPrefix("/Users/fixture/") || s.hasPrefix("fixture/") || s == "/Users/fixture") {
                problems.insert("\(at)：有含 / 的\(isKey ? "键" : "值")不是 fixture 的路径")
            }
            if matches(email, s) { problems.insert("\(at)：有邮箱") }
            var run = ""
            for ch in s + " " {
                if ch.isASCII {
                    if !run.isEmpty, !allowedNonASCII.contains(run) { problems.insert("\(at)：有打码标记以外的非 ASCII 文字") }
                    run = ""
                } else {
                    run.append(ch)
                }
            }
        }
        func walk(_ value: Any, inSchema: Bool, file: String, line: Int) {
            if let dict = value as? [String: Any] {
                for (k, v) in dict {
                    checkString(k, isKey: true, file: file, line: line)
                    if inSchema, k == "properties", let props = v as? [String: Any] {
                        for name in props.keys where !matches(fakeProperty, name) {
                            problems.insert("\(file) 第 \(line) 行：工具定义的属性名不是假名字的样子")
                        }
                    }
                    if inSchema, k == "required", let names = v as? [String] {
                        for name in names where !matches(fakeProperty, name) && !name.contains("已打码") {
                            problems.insert("\(file) 第 \(line) 行：工具定义的 required 里不是假名字")
                        }
                    }
                    // file-history-snapshot 的键是改过的文件（原来出事的就是这里）：只能是 fixture 的路径，光文件名也不行
                    if k == "trackedFileBackups", let files = v as? [String: Any] {
                        for name in files.keys where !name.hasPrefix("fixture/") {
                            problems.insert("\(file) 第 \(line) 行：trackedFileBackups 的键不是 fixture 的路径")
                        }
                    }
                    if idFields.contains(k), let s = v as? String, !matches(fakeID, s), !s.contains("已打码") {
                        problems.insert("\(file) 第 \(line) 行：\(k) 不是假的 ID")
                    }
                    walk(v, inSchema: inSchema || ["input_schema", "inputSchema", "parameters"].contains(k), file: file, line: line)
                }
            } else if let list = value as? [Any] {
                for v in list { walk(v, inSchema: inSchema, file: file, line: line) }
            } else if let s = value as? String {
                checkString(s, isKey: false, file: file, line: line)
            }
        }
        // 文件：15 个 .jsonl、两份标准答案、settings.txt、README.md，多了少了都列出相对路径（都是假名字）
        let base = Self.golden.resolvingSymlinksInPath().path + "/"
        let walker = try #require(fm.enumerator(at: Self.golden, includingPropertiesForKeys: [.isRegularFileKey]))
        var jsonl = 0, others: [String] = []
        for case let url as URL in walker where url.lastPathComponent != ".DS_Store" {       // 访达建的；别的隐藏文件照样看、照样列出来
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            let rel = url.resolvingSymlinksInPath().path.replacingOccurrences(of: base, with: "")
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for (needle, label) in needles where text.contains(needle) { problems.insert("\(rel)：有\(label)") }
            if userPatterns.contains(where: { matches($0, text) }) { problems.insert("\(rel)：有本机用户名") }
            if url.lastPathComponent == "README.md" { others.append(rel); continue }      // 说明文字：只查本机的用户名和主目录
            if url.pathExtension == "jsonl" {
                jsonl += 1
                for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
                        problems.insert("\(rel) 第 \(i + 1) 行：解不开"); continue
                    }
                    walk(obj, inSchema: false, file: rel, line: i + 1)
                }
                if matches(otherUsers, text) { problems.insert("\(rel)：/Users/ 或 -Users- 后面不是 fixture") }
            } else {
                others.append(rel)
                for seg in segments where text.contains(seg) { problems.insert("\(rel)：有 \(seg)") }
                if matches(otherUsers, text) { problems.insert("\(rel)：/Users/ 或 -Users- 后面不是 fixture") }
                if matches(email, text) { problems.insert("\(rel)：有邮箱") }
            }
        }
        #expect(jsonl == Self.fixtureFileCount, "夹具应该是 \(Self.fixtureFileCount) 个 .jsonl，现在 \(jsonl) 个")
        #expect(others.sorted() == ["README.md", "expected-billing.txt", "expected-dump-cost.txt", "settings.txt"],
                "除了 .jsonl 应该只有两份标准答案、settings.txt 和 README.md，现在是 \(others.sorted())")
        #expect(problems.isEmpty, "\(problems.sorted())")
    }

}
