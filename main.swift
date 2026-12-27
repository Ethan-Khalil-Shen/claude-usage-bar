// ClaudeUsageBar：在 macOS 菜单栏显示 Claude 订阅额度（5 小时窗口、本周）的已用百分比，
// 以及本机 Claude Code 用掉的 token 按官方 API 标价折算成多少美元（今天 + 最近 7 天每天）。
//
// 额度数据：和 Claude Code 里 /usage 命令同一个官方接口
//     GET https://api.anthropic.com/api/oauth/usage
// 登录令牌每次从钥匙串条目 "Claude Code-credentials" 只读取出，只发给 api.anthropic.com，不写进任何文件。
// 花费数据：见 Cost.swift，只读本机 ~/.claude/projects 里的会话记录，不联网。
// 窗口用量面板：每个正在运行的 Claude Code 窗口一张卡片，见 Windows.swift（哪些窗口开着）、Panel.swift（面板）
// 和 PanelGeometry.swift（面板的位置和大小怎么算）。
//
// 构建：./build.sh                    生成 ~/Applications/ClaudeUsageBar.app
// 调试：ClaudeUsageBar --dump         打印一次额度后退出
//       ClaudeUsageBar --dump-cost    打印最近 7 天的花费（含和 Claude Code 账本的核对）后退出
//       ClaudeUsageBar --dump-windows 打印每个正在运行的窗口花了多少（和今天关掉的）后退出
//       ClaudeUsageBar --selftest     核对窗口统计（临时目录里的假记录）、面板位置和大小的计算、卡片排版、
//                                     测试副本的假数据、引擎的库位置、窗口层级、外观设置、标题栏和右键菜单、
//                                     设置窗口，全部通过返回 0
//       ClaudeUsageBar --render 目录  把菜单栏图标、下拉菜单和窗口面板（窄、默认、宽、折叠）画成 PNG 后退出
//                                     （加 --live 用本机真实数据）
//
// 打开窗口用量面板：菜单栏圆环的菜单；圆环被菜单栏挤掉时，按 ⌃⌥⌘U，或再打开一次 App（聚焦搜索、访达、open）。
// 所有设置都在设置窗口里（SettingsWindow.swift）：面板标题栏的 ⚙、面板右键「设置…」、菜单栏菜单的「设置…」（⌘,）。
// 测试副本（scripts/test-copy.sh）不联网，额度用假数据，见 TestCopy.swift。

import AppKit
import Carbon.HIToolbox
import SQLite3
import TokenEfficiencyCore

// MARK: - 设置

// 额度接口有频率限制（Claude Code 自己被限流后默认等 5 分钟），所以默认 5 分钟取一次，可在菜单里改
let usageIntervalChoices = [2, 5, 10, 15, 30]   // 可选的额度刷新间隔（分钟）
let defaultUsageIntervalMinutes = 5
let usageIntervalDefaultsKey = "usageRefreshMinutes"
let usageTick: TimeInterval = 30                 // 每 30 秒检查一次是否到了该取的时间
let minimumRequestGap: TimeInterval = 30         // 两次请求至少隔 30 秒（含手动刷新）
// 金额只读本机文件、不联网，多快都不会被限流；默认 30 秒，可在菜单里改。打开菜单时也会更新一次
let costIntervalChoices = [5, 15, 30, 60, 300]   // 可选的金额刷新间隔（秒）
let defaultCostIntervalSeconds = 30
let costIntervalDefaultsKey = "costRefreshSeconds"
let showCostDefaultsKey = "showCostInMenuBar"

/// 5 秒 / 30 秒 / 1 分钟 / 5 分钟
func intervalText(seconds: Int) -> String { seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分钟" }
let usageEndpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
let usagePage = URL(string: "https://claude.ai/settings/usage")!
let keychainService = "Claude Code-credentials"
let agentLabel = "local.claude-usage-bar"

// MARK: - 数据

struct Meter: Codable {
    let title: String
    let percent: Double
    let resetsAt: Date?
}

struct Snapshot: Codable {
    let session: Meter       // 5 小时窗口
    let weekly: [Meter]      // 本周额度（全部模型 + 各专项额度）
    let fetchedAt: Date
}

struct Credentials {
    let token: String
    let expiresAt: Date?
    let plan: String?
}

enum UsageError: Error {
    case noCredentials, tokenExpired, rateLimited(retryAfter: TimeInterval?), http(Int), network(String), badResponse

    var message: String {
        switch self {
        case .noCredentials: return "没找到 Claude Code 的登录信息。请在终端运行 claude，用 Pro/Max 账号登录。"
        case .tokenExpired: return "登录令牌已过期。在终端打开一次 claude 会自动续期，这里随后恢复。"
        case .rateLimited: return "额度接口暂时限流（请求太频繁），稍后自动重试。"
        case .http(let code): return "用量接口返回错误（HTTP \(code)）。"
        case .network(let text): return "网络错误：\(text)"
        case .badResponse: return "用量接口返回的数据看不懂，接口格式可能变了。"
        }
    }
}

// MARK: - 读取登录令牌（只读）

func readCredentials() -> Credentials? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    proc.arguments = ["find-generic-password", "-s", keychainService, "-w"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0,
          let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let oauth = root["claudeAiOauth"] as? [String: Any],
          let token = oauth["accessToken"] as? String, !token.isEmpty
    else { return nil }
    let expiresAt = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    let plan = planName(tier: oauth["rateLimitTier"] as? String, type: oauth["subscriptionType"] as? String)
    return Credentials(token: token, expiresAt: expiresAt, plan: plan)
}

func planName(tier: String?, type: String?) -> String? {
    let tier = tier?.lowercased() ?? ""
    if tier.contains("max_20x") { return "Max 20x" }
    if tier.contains("max_5x") { return "Max 5x" }
    guard let type, !type.isEmpty else { return nil }
    return type.prefix(1).uppercased() + type.dropFirst()
}

// MARK: - 请求与解析

let urlSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 15
    return URLSession(configuration: config)
}()

/// 在后台线程取一次用量；completion 也在后台线程调用。
func fetchSnapshot(_ completion: @escaping (Result<Snapshot, UsageError>, String?) -> Void) {
    if TestCopy.isActive {  // 测试副本：不读钥匙串、不联网，用固定的假数据
        DispatchQueue.global(qos: .utility).async { completion(.success(TestCopy.fakeSnapshot()), TestCopy.planName) }
        return
    }
    DispatchQueue.global(qos: .utility).async {
        guard let creds = readCredentials() else { return completion(.failure(.noCredentials), nil) }
        if let expiry = creds.expiresAt, expiry <= Date() { return completion(.failure(.tokenExpired), creds.plan) }
        var request = URLRequest(url: usageEndpoint)
        request.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        urlSession.dataTask(with: request) { data, response, error in
            if let error { return completion(.failure(.network(error.localizedDescription)), creds.plan) }
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200:
                if let data, let snapshot = parseSnapshot(data) {
                    completion(.success(snapshot), creds.plan)
                } else {
                    completion(.failure(.badResponse), creds.plan)
                }
            case 401: completion(.failure(.tokenExpired), creds.plan)
            case 429:
                let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                completion(.failure(.rateLimited(retryAfter: parseRetryAfter(header))), creds.plan)
            case let code: completion(.failure(.http(code)), creds.plan)
            }
        }.resume()
    }
}

func parseSnapshot(_ data: Data) -> Snapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    let limits = root["limits"] as? [[String: Any]] ?? []
    guard root["five_hour"] != nil || !limits.isEmpty else { return nil }

    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    func window(_ key: String, _ title: String) -> Meter? {
        guard let w = root[key] as? [String: Any], let p = number(w["utilization"]) else { return nil }
        return Meter(title: title, percent: p, resetsAt: parseDate(w["resets_at"]))
    }
    func limit(_ kind: String, _ title: String) -> Meter? {
        guard let l = limits.first(where: { $0["kind"] as? String == kind }),
              let p = number(l["percent"]) else { return nil }
        return Meter(title: title, percent: p, resetsAt: parseDate(l["resets_at"]))
    }

    // 5 小时窗口还没开始时接口返回 null，按 0% 处理
    let session = window("five_hour", "5 小时窗口") ?? limit("session", "5 小时窗口")
        ?? Meter(title: "5 小时窗口", percent: 0, resetsAt: nil)

    var weekly: [Meter] = []
    if let all = window("seven_day", "本周 · 全部模型") ?? limit("weekly_all", "本周 · 全部模型") {
        weekly.append(all)
    }
    let scoped = limits.filter { $0["kind"] as? String == "weekly_scoped" }
    if scoped.isEmpty {
        // 旧版接口只有这两个专项字段
        if let m = window("seven_day_opus", "本周 · Opus") { weekly.append(m) }
        if let m = window("seven_day_sonnet", "本周 · Sonnet") { weekly.append(m) }
    } else {
        for l in scoped {
            guard let p = number(l["percent"]) else { continue }
            let scope = l["scope"] as? [String: Any]
            let name = displayName(scope?["model"]) ?? displayName(scope?["surface"]) ?? "专项额度"
            weekly.append(Meter(title: "本周 · \(name)", percent: p, resetsAt: parseDate(l["resets_at"])))
        }
    }
    return Snapshot(session: session, weekly: weekly, fetchedAt: Date())
}

/// Retry-After 可能是秒数，也可能是 HTTP 日期
func parseRetryAfter(_ value: String?) -> TimeInterval? {
    guard let text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
    if let seconds = Double(text) { return max(0, seconds) }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text).map { max(0, $0.timeIntervalSinceNow) }
}

/// 被限流后等多久：服务器给了 Retry-After 就照办（1 分钟到 1 小时之间）；
/// 没给就 5、10、20、30 分钟逐次加长
func rateLimitDelay(retryAfter: TimeInterval?, consecutive: Int) -> TimeInterval {
    if let retryAfter, retryAfter > 0 { return min(max(retryAfter, 60), 3600) }
    return min(300 * pow(2, Double(max(consecutive, 1) - 1)), 1800)
}

func displayName(_ value: Any?) -> String? {
    if let s = value as? String, !s.isEmpty { return s }
    if let d = value as? [String: Any] { return (d["display_name"] as? String) ?? (d["id"] as? String) }
    return nil
}

/// 接口时间形如 2026-10-26T19:00:00.092950+00:00，先去掉小数秒再解析。
func parseDate(_ value: Any?) -> Date? {
    guard var text = value as? String, !text.isEmpty else { return nil }
    if let fraction = text.range(of: #"\.\d+"#, options: .regularExpression) { text.removeSubrange(fraction) }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
}

// MARK: - 文字

func percentText(_ p: Double) -> String { "\(Int(p.rounded()))%" }

func levelColor(_ p: Double) -> NSColor {
    p >= 80 ? .systemRed : (p >= 50 ? .systemOrange : .systemGreen)
}

func durationText(_ seconds: TimeInterval) -> String {
    let minutes = max(1, Int((seconds / 60).rounded(.up)))
    let d = minutes / 1440, h = minutes % 1440 / 60, m = minutes % 60
    if d > 0 { return h > 0 ? "\(d) 天 \(h) 小时" : "\(d) 天" }
    if h > 0 { return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时" }
    return "\(m) 分钟"
}

func resetText(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "窗口还没开始，发第一条消息后开始计时" }
    let left = date.timeIntervalSince(now)
    guard left > 0 else { return "已到重置时间，等待刷新…" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
        formatter.dateFormat = "HH:mm"
    } else if calendar.isDateInTomorrow(date) {
        formatter.dateFormat = "明天 HH:mm"
    } else {
        formatter.dateFormat = "M月d日 EEE HH:mm"
    }
    return "\(formatter.string(from: date)) 重置 · 还剩 \(durationText(left))"
}

func clockText(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter.string(from: date)
}

func shortClock(_ date: Date) -> String {
    cachedDateFormatter("HH:mm").string(from: date)
}

// MARK: - 菜单栏圆环

/// 从 12 点方向顺时针填充；颜色随用量从绿到橙到红。
func ringImage(percent: Double?, color: NSColor) -> NSImage {
    let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
        let lineWidth: CGFloat = 2.5
        let radius = (min(rect.width, rect.height) - lineWidth) / 2 - 0.5
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        NSColor.labelColor.withAlphaComponent(0.25).setStroke()
        track.stroke()
        if let percent, percent > 0 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                          endAngle: 90 - 360 * CGFloat(min(percent, 100) / 100), clockwise: true)
            arc.lineWidth = lineWidth
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
        }
        return true
    }
    image.isTemplate = false
    return image
}

// MARK: - 下拉菜单里的自定义行

let menuWidth: CGFloat = 320
let paddingLeft: CGFloat = 20
let paddingRight: CGFloat = 18
let innerWidth: CGFloat = menuWidth - paddingLeft - paddingRight

@MainActor
func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor = .labelColor, monospacedDigits: Bool = false) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                                  : .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    return label
}

final class BarView: NSView {
    var percent: Double = 0
    var color: NSColor = .systemGreen

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let fraction = CGFloat(min(max(percent, 0), 100) / 100)
        guard fraction > 0 else { return }
        let width = max(bounds.height, bounds.width * fraction)
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
                     xRadius: radius, yRadius: radius).fill()
    }
}

/// 一行用量：标题 + 百分比 + 进度条 + 重置时间
final class MeterRow: NSView {
    init(_ meter: Meter, dimmed: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 58))
        let title = makeLabel(meter.title, size: 13, weight: .medium)
        title.frame = NSRect(x: paddingLeft, y: 35, width: innerWidth - 64, height: 17)
        let value = makeLabel(percentText(meter.percent), size: 13, weight: .semibold,
                              color: dimmed ? .secondaryLabelColor : .labelColor, monospacedDigits: true)
        value.alignment = .right
        value.frame = NSRect(x: menuWidth - paddingRight - 64, y: 35, width: 64, height: 17)
        let bar = BarView(frame: NSRect(x: paddingLeft, y: 25, width: innerWidth, height: 6))
        bar.percent = meter.percent
        bar.color = dimmed ? .tertiaryLabelColor : levelColor(meter.percent)
        let detail = makeLabel(resetText(meter.resetsAt), size: 11, color: .secondaryLabelColor)
        detail.frame = NSRect(x: paddingLeft, y: 5, width: innerWidth, height: 15)
        for view in [title, value, bar, detail] as [NSView] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 一段的标题：左边粗体标题，右边一小段说明（套餐名、7 天合计）
final class HeaderRow: NSView {
    init(title: String = "Claude 用量", detail: String?) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 28))
        let titleLabel = makeLabel(title, size: 13, weight: .bold)
        titleLabel.frame = NSRect(x: paddingLeft, y: 5, width: 160, height: 18)
        addSubview(titleLabel)
        if let detail {
            let badge = makeLabel(detail, size: 12, color: .secondaryLabelColor)
            badge.alignment = .right
            badge.frame = NSRect(x: menuWidth - paddingRight - 140, y: 6, width: 140, height: 16)
            addSubview(badge)
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 一段可以换行的小字（提示、更新时间）
final class NoteRow: NSView {
    init(_ text: String, color: NSColor = .secondaryLabelColor, size: CGFloat = 11) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.isSelectable = false
        label.font = .systemFont(ofSize: size)
        label.textColor = color
        label.preferredMaxLayoutWidth = innerWidth
        let fitting = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: innerWidth, height: 1000))
        let height = ceil(fitting?.height ?? 16)
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: height + 8))
        label.frame = NSRect(x: paddingLeft, y: 4, width: innerWidth, height: height)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

@MainActor
func viewItem(_ view: NSView) -> NSMenuItem {
    let item = NSMenuItem()
    item.view = view
    return item
}

// MARK: - 下拉菜单里的花费部分

/// 柱条颜色：参考调色板第 1 槽的蓝色，浅色 / 深色各一档。绿、橙、红留给额度状态。
let costBarColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(srgbRed: 0x39 / 255.0, green: 0x87 / 255.0, blue: 0xE5 / 255.0, alpha: 1)
        : NSColor(srgbRed: 0x2A / 255.0, green: 0x78 / 255.0, blue: 0xD6 / 255.0, alpha: 1)
}

/// 起点（基线）方角、末端圆角的柱条
func barPath(_ rect: NSRect, radius: CGFloat) -> NSBezierPath {
    let r = min(radius, rect.height / 2, rect.width / 2)
    let path = NSBezierPath()
    path.move(to: NSPoint(x: rect.minX, y: rect.minY))
    path.line(to: NSPoint(x: rect.maxX - r, y: rect.minY))
    path.appendArc(withCenter: NSPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: 270, endAngle: 360)
    path.line(to: NSPoint(x: rect.maxX, y: rect.maxY - r))
    path.appendArc(withCenter: NSPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: 90)
    path.line(to: NSPoint(x: rect.minX, y: rect.maxY))
    path.close()
    return path
}

final class CostBarView: NSView {
    var fraction: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        guard fraction > 0 else { return }
        let width = max(2, (bounds.width * min(fraction, 1)).rounded())   // 很小的花费也留 2px，看得出“有”
        costBarColor.setFill()
        barPath(NSRect(x: 0, y: 0, width: width, height: bounds.height), radius: 4).fill()
    }
}

/// 今天的花费：大号数字 + tokens、回复数。
/// 回填期间（2026-11-06，删旧代码第 4 步 b、c）：pending 是“更新中”或“读取中…”；today 是存下的摘要里今天的数，
/// 没有（存的不是今天的、从没存过）就不显示数字，大字写 pending
final class CostTodayRow: NSView {
    convenience init(_ today: DayCost) { self.init(today.figures, pending: nil) }

    init(_ today: DayFigures?, pending: String?) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 52))
        let captionText = today != nil && pending != nil ? "今天 · \(pending ?? "")" : "今天"
        let caption = makeLabel(captionText, size: 11, color: .secondaryLabelColor)
        caption.frame = NSRect(x: paddingLeft, y: 34, width: 200, height: 14)
        addSubview(caption)
        guard let today else {
            let value = makeLabel(pending ?? "—", size: 17, weight: .semibold, color: .secondaryLabelColor)
            value.frame = NSRect(x: paddingLeft, y: 8, width: innerWidth, height: 22)
            addSubview(value)
            return
        }
        let value = makeLabel(moneyText(today.total), size: 24, weight: .semibold,
                              color: pending == nil ? .labelColor : .secondaryLabelColor)
        value.frame = NSRect(x: paddingLeft, y: 4, width: 170, height: 30)
        let tokens = makeLabel("\(tokenText(today.tokens)) tokens", size: 11, color: .secondaryLabelColor)
        tokens.alignment = .right
        tokens.frame = NSRect(x: menuWidth - paddingRight - 140, y: 19, width: 140, height: 14)
        let replies = makeLabel("\(today.replies) 次回复", size: 11, color: .secondaryLabelColor)
        replies.alignment = .right
        replies.frame = NSRect(x: menuWidth - paddingRight - 140, y: 5, width: 140, height: 14)
        for view in [value, tokens, replies] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 最近 7 天里的一天：日期 + 柱条 + 美元 + tokens。
/// 回填期间：day 是存下的摘要里这一天的数；没有就不显示数字（今天写 missingToday，“更新中”或超时后的“—”；别的天写“—”）
final class DayCostRow: NSView {
    convenience init(_ day: DayCost, maxTotal: Double, now: Date) {
        self.init(day.figures, date: day.day, maxTotal: maxTotal, now: now)
    }

    init(_ day: DayFigures?, date: Date, maxTotal: Double, now: Date, missingToday: String = "—") {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 22))
        let isToday = Calendar.current.isDate(date, inSameDayAs: now)
        let total = day?.total ?? 0
        let empty = total <= 0
        let label = makeLabel(dayLabel(date, now: now), size: 12, weight: isToday ? .semibold : .regular,
                              monospacedDigits: true)
        label.frame = NSRect(x: paddingLeft, y: 3, width: 70, height: 16)
        let tokens = makeLabel(empty ? "—" : tokenText(day?.tokens ?? 0), size: 11, color: .secondaryLabelColor,
                               monospacedDigits: true)
        tokens.alignment = .right
        tokens.frame = NSRect(x: menuWidth - paddingRight - 48, y: 4, width: 48, height: 15)
        let valueText = day.map { moneyText($0.total) } ?? (isToday ? missingToday : "—")
        let value = makeLabel(valueText, size: 12, weight: isToday ? .semibold : .regular,
                              color: empty ? .tertiaryLabelColor : .labelColor, monospacedDigits: true)
        value.alignment = .right
        value.frame = NSRect(x: tokens.frame.minX - 6 - 60, y: 3, width: 60, height: 16)
        let barX = label.frame.maxX + 6
        let bar = CostBarView(frame: NSRect(x: barX, y: 7, width: value.frame.minX - 10 - barX, height: 8))
        bar.fraction = maxTotal > 0 ? CGFloat(total / maxTotal) : 0
        for view in [label, bar, value, tokens] as [NSView] { addSubview(view) }
        if let day, !empty {
            toolTip = "\(dayDateText(date, format: "M月d日 EEEE"))：\(moneyText(day.total))"
                + (day.background > 0 ? "（其中后台调用 \(moneyText(day.background))）" : "")
                + "\n\(groupedNumber(day.tokens)) tokens · \(day.replies) 次回复"
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 明细里的小标题
final class CaptionRow: NSView {
    init(_ text: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 20))
        let label = makeLabel(text, size: 11, weight: .medium, color: .secondaryLabelColor)
        label.frame = NSRect(x: paddingLeft, y: 2, width: innerWidth, height: 14)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 明细里的一行：左边名称，右边金额
final class KeyValueRow: NSView {
    init(_ key: String, _ value: String, indent: CGFloat = 0, bold: Bool = false) {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 20))
        let weight: NSFont.Weight = bold ? .semibold : .regular
        let valueLabel = makeLabel(value, size: 12, weight: weight, monospacedDigits: true)
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: menuWidth - paddingRight - 90, y: 2, width: 90, height: 16)
        let keyLabel = makeLabel(key, size: 12, weight: weight)
        keyLabel.frame = NSRect(x: paddingLeft + indent, y: 2,
                                width: valueLabel.frame.minX - 8 - paddingLeft - indent, height: 16)
        addSubview(keyLabel)
        addSubview(valueLabel)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// 下拉菜单里的花费部分（菜单和预览图共用）
@MainActor
func costSectionRows(_ cost: CostSummary, now: Date, refreshEvery: String) -> [NSView] {
    var rows: [NSView] = [HeaderRow(title: "API 等值花费", detail: "近 7 天 \(moneyText(cost.weekTotal))"),
                          CostTodayRow(cost.today)]
    let maxTotal = cost.maxDayTotal
    rows += cost.days.reversed().map { DayCostRow($0, maxTotal: maxTotal, now: now) as NSView }
    var note = "按官方 API 标价折算，每 \(refreshEvery)更新，打开菜单时也会更新。"
        + "只含本机 Claude Code，claude.ai 网页和 App 里的聊天不在内；生成摘要的花费也不在内（在会话历史里看）。"
    if !cost.excluded.isEmpty {
        let count = cost.excluded.values.reduce(0, +)
        note += "\n未计入非 Claude 模型（" + cost.excluded.keys.sorted().joined(separator: "、") + "）的 \(count) 次回复。"
    }
    rows.append(NoteRow(note))
    if !cost.unpriced.isEmpty {
        rows.append(NoteRow("⚠️ 价格表里还没有 " + cost.unpriced.keys.sorted().joined(separator: "、")
                            + "，这些回复暂未计入。", color: .labelColor, size: 12))
    }
    return rows
}

/// 某一天的明细（nil 表示分隔线）
@MainActor
func dayDetailRows(_ d: DayCost) -> [NSView?] {
    var rows: [NSView?] = [KeyValueRow(dayDateText(d.day, format: "M月d日 EEEE"), moneyText(d.total), bold: true),
                           nil, CaptionRow("按模型")]
    for (model, value) in d.byModel.sorted(by: { $0.value > $1.value }) {
        rows.append(KeyValueRow(modelDisplayName(model), moneyText(value), indent: 10))
    }
    rows.append(CaptionRow("按计费项"))
    let items: [(String, Int, Double)] = [("输出", d.replyTokens.output, d.replyCost.output),
                                         ("缓存写入", d.replyTokens.cacheWrite, d.replyCost.cacheWrite),
                                         ("缓存读取", d.replyTokens.cacheRead, d.replyCost.cacheRead),
                                         ("输入（未缓存）", d.replyTokens.input, d.replyCost.input)]
    for (name, tokens, value) in items {
        rows.append(KeyValueRow("\(name) · \(tokenText(tokens)) tokens", moneyText(value), indent: 10))
    }
    if d.webSearches > 0 {
        rows.append(KeyValueRow("网页搜索 · \(d.webSearches) 次", moneyText(d.replyCost.webSearch), indent: 10))
    }
    if d.background > 0 {
        rows.append(KeyValueRow("后台调用 · \(tokenText(d.backgroundTokens.total)) tokens",
                                moneyText(d.background), indent: 10))
    }
    rows.append(nil)
    rows.append(NoteRow("共 \(d.replies) 次回复。后台调用是 Claude Code 账本里有、会话记录里没有的部分"
                        + "（auto 模式的权限判断、网页搜索等），会话结束后计入。"))
    return rows
}

// MARK: - 登录时自动启动（~/Library/LaunchAgents 里的一个 plist）

let agentURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")

var launchesAtLogin: Bool { FileManager.default.fileExists(atPath: agentURL.path) }

func setLaunchAtLogin(_ enabled: Bool) {
    guard enabled else {
        try? FileManager.default.removeItem(at: agentURL)
        return
    }
    guard let executable = Bundle.main.executablePath else { return }
    let plist: [String: Any] = [
        "Label": agentLabel,
        "ProgramArguments": [executable],
        "RunAtLoad": true,
        "LimitLoadToSessionType": "Aqua",
        "ProcessType": "Interactive",
    ]
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
    try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: agentURL, options: .atomic)
}

// MARK: - 菜单栏应用

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, AppSettingsHost {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var snapshot: Snapshot?
    private var failure: UsageError?
    private var plan: String?
    private var isFetching = false
    private var lastAttempt: Date?
    private var consecutiveRateLimits = 0
    /// 令牌过期时让 Claude Code 自己续期（2026-12-17，TokenRenewal.swift）；只在正式版里做
    private let tokenRenewal = TokenRenewalController()
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    /// 计费数据由引擎解析（库在 Application Support/ClaudeUsageBar）。
    /// 引擎打不开（比如库是更新的版本建的，引擎不读也不改它）时记一行日志，金额这一段显示“⚠ 引擎打不开库”和原因
    /// （没有别的来源：旧的读文件代码和隐藏开关 costLegacyReader 2026-11-07 删掉了）
    private let costEngineResult: (engine: TokenEfficiencyEngine?, error: String?) = {
        do {
            return (try makeCostEngine(roots: CostTracker.defaultRoots(), databaseURL: costEngineDatabaseURL()), nil)
        } catch {
            NSLog("ClaudeUsageBar：引擎没打开（%@），金额先不显示", String(describing: error))
            return (nil, String(describing: error))
        }
    }()
    private var costEngine: TokenEfficiencyEngine? { costEngineResult.engine }
    /// 引擎回填完之前不算金额、不算窗口用量
    private lazy var costTracker = CostTracker(engine: costEngine)
    private var costSummary: CostSummary?
    /// 读库出错的原因（2026-11-10 验收 中-1）：出错时 costSummary 设成 nil、这里记原因，金额那一段显示 ⚠ 和原因。
    /// 下次刷新读得出来时 applyCost 照常设 costSummary，costDisplay 先看 costSummary，这里留着的旧原因就不再用（不用另外清）
    private var costReadError: String?
    /// 一次都没读成过时读库出错：每 60 秒重新试一次，读成了就停（只在这种时候有）
    private var readRetryTimer: Timer?
    private var isScanningCost = false
    /// 存下的金额摘要（CostCache.swift）：回填期间先显示它；每次引擎算完金额，变了才写
    private lazy var costCacheStore = CostCacheStore()
    /// 引擎回填超时（2026-11-07 用户定，原来是从启动算起 3 分钟）：连续 60 秒没读完任何文件、或者 5 分钟还没读完
    /// （BackfillLimits），就醒目提示，不一直显示“更新中”“读取中…”
    private var backfillTimedOut = false
    /// 这次启动的时长：正式版一律 60 秒 / 5 分钟；只有测试副本认启动参数 `--test-backfill-timeout <秒>`（BackfillLimits.forLaunch）
    private static let backfillLimits = BackfillLimits.forLaunch(bundleID: Bundle.main.bundleIdentifier,
                                                                arguments: CommandLine.arguments)
    private var backfillWatchdog: Timer?
    private var backfillStartedAt = Date()                       // 日志里写“N 分钟后完成”用
    private var backfillStartedUptime: TimeInterval = 0          // 这个和下一个是开机以来醒着的秒数（systemUptime），睡眠不算
    private var lastBackfillProgressUptime: TimeInterval?        // 最近一次读完一个文件的时候
    private var lastBackfillProgress: BackfillProgress?
    /// 测试副本的实机截图（只给测试副本，2026-11-07）：带 `--test-snapshots <文件夹>` 启动时才有；正式版和别的副本不认
    private static let testSnapshotDir = testSnapshotDirectory(bundleID: Bundle.main.bundleIdentifier,
                                                               arguments: CommandLine.arguments)
    private var testSnapshotTimer: Timer?
    private var lastTestSnapshotKey = ""
    private var testSnapshotCount = 0

    /// 金额这一段现在显示什么：算好的；引擎还在回填（存下的摘要 / 读取中 / 超时）；引擎打不开库
    private var costDisplay: CostDisplay {
        if let costSummary { return .fresh(costSummary) }
        if let costReadError { return .readFailed(reason: costReadError) }
        if costEngine == nil { return .unavailable(reason: costEngineResult.error ?? "原因不明") }
        return .pending(cache: costCacheStore.cache, timedOut: backfillTimedOut)
    }
    /// 测试用：启动参数 `--test-log <文件>` 时，每次金额算完，把“来源 + 和 --dump-cost 同样格式的报告”
    /// 覆盖写进这个文件；第一次算出金额时（来源一律是引擎）、引擎回填完，就在“<文件>.events”里追加一行时间。
    /// 只有数字和日期。
    /// 平时不带这个参数，什么都不写。
    private static let testLogURL: URL? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--test-log"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }()
    private var testLogSource: String?
    private var costTimer: Timer?
    private var isMenuOpen = false
    private lazy var windowsPanel = WindowsPanelController(
        monitor: WindowMonitor(tracker: costTracker, store: WindowStore(fileURL: WindowStore.appFileURL()),   // 副本写自己的（中-2）
                               history: costEngine.map { WindowHistoryRecorder(engine: $0) }))   // 会话历史：有变化时写库
    /// 设置窗口：打开时才建，关掉就放掉
    private var settingsWindow: SettingsWindowController?
    /// 详情窗口（history-ui，2026-11-07）：打开时才建，关掉就放掉
    private var detailWindow: DetailWindowController?
    /// 会话历史窗口（history-ui 第 5 步）：打开时才建，关掉就放掉
    private var historyWindow: HistoryWindowController?
    /// 效率那一行和菜单里今天的有效率（history-ui 第 6 步）：同一个后台队列（低优先级），各用各的缓存
    private let efficiencyWorker = EfficiencyWorker()
    private lazy var todayEfficiency: TodayEfficiencyTracker? = costEngine.map { TodayEfficiencyTracker(engine: $0, worker: efficiencyWorker) }
    /// 菜单开着时今天的有效率那一行（算完了直接换它，不重建菜单）
    private weak var todayEfficiencyRow: TodayEfficiencyRow?
    /// 测试副本带 `--test-open-detail <会话 ID>` 时：引擎回填完就打开这个会话的详情（只给测试副本）
    private static let testDetailSession = testOpenDetailSession(bundleID: Bundle.main.bundleIdentifier,
                                                                 arguments: CommandLine.arguments)

    private var showCostInMenuBar: Bool {
        get { UserDefaults.standard.object(forKey: showCostDefaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: showCostDefaultsKey) }
    }

    /// 额度刷新间隔（分钟），在菜单里选
    private var usageIntervalMinutes: Int {
        get {
            let saved = UserDefaults.standard.integer(forKey: usageIntervalDefaultsKey)
            return usageIntervalChoices.contains(saved) ? saved : defaultUsageIntervalMinutes
        }
        set { UserDefaults.standard.set(newValue, forKey: usageIntervalDefaultsKey) }
    }
    private var usageInterval: TimeInterval { TimeInterval(usageIntervalMinutes * 60) }

    /// 金额刷新间隔（秒），在菜单里选
    private var costIntervalSeconds: Int {
        get {
            let saved = UserDefaults.standard.integer(forKey: costIntervalDefaultsKey)
            return costIntervalChoices.contains(saved) ? saved : defaultCostIntervalSeconds
        }
        set { UserDefaults.standard.set(newValue, forKey: costIntervalDefaultsKey) }
    }

    /// 被限流后在这个时间之前不再请求；存起来，重启应用也不会马上又去请求
    private var backoffUntil: Date? {
        get { UserDefaults.standard.object(forKey: "usageBackoffUntil") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "usageBackoffUntil") }
    }
    private var rateLimitedUntil: Date? { backoffUntil.flatMap { $0 > Date() ? $0 : nil } }

    /// 记住上次取到的额度：重启应用时先显示它，并按它的时间接着排，不因为重启多请求一次
    private func saveSnapshot() {
        guard let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: "lastUsageSnapshot")
        UserDefaults.standard.set(plan, forKey: "lastPlan")
    }

    private func restoreSnapshot() {
        guard let data = UserDefaults.standard.data(forKey: "lastUsageSnapshot"),
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
              Date().timeIntervalSince(saved.fetchedAt) < 6 * 3600 else { return }
        snapshot = saved
        plan = UserDefaults.standard.string(forKey: "lastPlan")
        lastAttempt = saved.fetchedAt
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        restoreSnapshot()
        render()
        refresh(force: false)   // 上次的数据还没到刷新间隔就先显示它，到期再请求

        // 不让系统把定时刷新“打盹”推迟；不影响电脑正常睡眠
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "定时刷新 Claude 用量")
        timer = Timer.scheduledTimer(timeInterval: usageTick, target: self,
                                     selector: #selector(timerFired), userInfo: nil, repeats: true)
        timer?.tolerance = 5
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)

        // 令牌续上了就重新取额度（两次请求至少隔 30 秒：不够就等够了再取）；没续上只重画提示
        tokenRenewal.onFinish = { [weak self] outcome in
            guard let self else { return }
            self.render()
            guard outcome.renewed else { return }
            let gap = self.lastAttempt.map { Date().timeIntervalSince($0) } ?? minimumRequestGap
            let wait = max(0, minimumRequestGap - gap) + 1
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                MainActor.assumeIsolated { self?.refresh(force: true) }
            }
        }

        // 读库出错时（只在出错时调用，2026-11-10 验收 中-1）：金额那一段显示 ⚠ 和原因
        costTracker.onLoadFailure = { [weak self] reason in Task { @MainActor in self?.costReadFailed(reason) } }
        refreshCost()
        scheduleCostTimer()
        SummaryWorkspace.cleanLeftovers()   // 上次生成摘要中途退出留下的运行目录（App 自己的临时目录）
        // 引擎首次回填（后台低优先级）。回填完之前不算金额（2026-11-06 起不用旧代码），显示存下的摘要或“读取中…”；
        // 卡住了（60 秒没读完任何文件、或者 5 分钟还没读完）就醒目提示。回填完马上算一次金额，面板也马上刷新
        if let engine = costEngine {
            backfillStartedAt = Date()
            backfillStartedUptime = ProcessInfo.processInfo.systemUptime
            checkBackfillWatchdog()
            engine.startBackfill(progress: { [weak self] p in
                let at = ProcessInfo.processInfo.systemUptime            // 读完一个文件的时候（在回填的线程上取）
                Task { @MainActor in
                    self?.lastBackfillProgress = p
                    self?.lastBackfillProgressUptime = at
                }
            }, completion: { [weak self] p in
                Task { @MainActor in
                    guard let self else { return }
                    self.appendTestEvent(String(format: "回填完 %d 个文件 %.2f 秒", p.filesTotal, p.elapsed))
                    self.backfillFinished()
                }
            })
        } else {
            windowsPanel.costProblem = .unavailable      // 引擎打不开库：面板上马上提示
        }

        windowsPanel.onVisibilityChange = { [weak self] in self?.render() }
        windowsPanel.onOpenSettings = { [weak self] in self?.openSettings() }
        windowsPanel.onOpenHistory = { [weak self] in self?.openHistory() }
        // 效率那一行（history-ui 第 6 步）：引擎打得开才有；点它打开详情窗口 ①
        windowsPanel.onOpenDetail = { [weak self] target, scope, tab in self?.openDetail(target, scope: scope, tab: tab) }
        if let engine = costEngine { windowsPanel.efficiency = PanelEfficiencyTracker(engine: engine, worker: efficiencyWorker) }
        todayEfficiency?.onUpdate = { [weak self] in
            guard let self, let value = self.todayEfficiency?.value else { return }
            self.todayEfficiencyRow?.update(value)      // 菜单开着时直接换；没开着时下次重建菜单就用上新的数
        }
        // 测试用的刷新间隔（--test-panel-refresh，只有测试副本认，2026-11-07）：记进测试日志
        if let seconds = PanelRefresh.launchOverride(bundleID: Bundle.main.bundleIdentifier, arguments: CommandLine.arguments) {
            appendTestEvent("面板刷新间隔 \(seconds) 秒（--test-panel-refresh）")
        }
        // 面板每次排好计时器时记下实际的间隔（只在带 --test-log 时写）：核对的是这一行，不只是参数读到了没有
        windowsPanel.onTimerScheduled = { [weak self] interval, visible in
            self?.appendTestEvent("面板计时器 \(Int(interval.rounded())) 秒（面板\(visible ? "显示" : "隐藏")）")
        }
        windowsPanel.start()
        GlobalHotkey.shared.action = { [weak self] in self?.windowsPanel.toggleFromHotkey() }
        GlobalHotkey.shared.setEnabled(hotkeyEnabled)
        startTestSnapshotsIfAsked()
    }

    /// 按设定的间隔定时读金额；改了间隔就重新排
    private func scheduleCostTimer() {
        costTimer?.invalidate()
        let interval = TimeInterval(costIntervalSeconds)
        costTimer = Timer.scheduledTimer(timeInterval: interval, target: self,
                                         selector: #selector(costTimerFired), userInfo: nil, repeats: true)
        costTimer?.tolerance = min(5, interval * 0.2)
    }

    @objc private func timerFired() { refresh(force: false) }
    @objc private func refreshNow() { refresh(force: true) }
    @objc private func didWake() {
        // 刚唤醒时网络可能还没连上，等几秒再看要不要取（照样遵守间隔和限流）
        perform(#selector(timerFired), with: nil, afterDelay: 5)
    }
    @objc private func chooseUsageInterval(_ sender: NSMenuItem) {
        setUsageRefreshMinutes(sender.tag / 60)     // 菜单项的 tag 以秒计
    }
    @objc private func openUsagePage() { openUsagePageInBrowser() }
    @objc private func toggleLaunchAtLogin() { setLaunchesAtLogin(!launchesAtLogin) }
    @objc private func quit() { quitApp() }
    @objc private func openSettingsFromMenu() { openSettings() }

    /// 打开设置窗口（菜单栏菜单的「设置…」、面板标题栏的 ⚙、面板右键「设置…」）；开着就提到最前。
    /// 第一次出现时放在面板所在的屏幕中间偏上（面板没显示时放在当前屏幕）
    func openSettings() {
        let controller = settingsWindow ?? SettingsWindowController(panel: windowsPanel, app: self)
        if settingsWindow == nil {
            controller.onClose = { [weak self] in
                // 等这次关窗处理完再放掉，不在关窗的过程中释放窗口
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.settingsWindow = nil } }
            }
            settingsWindow = controller
        }
        controller.show(on: windowsPanel.screen)
    }

    /// 再打开一次 App（聚焦搜索、访达里双击、open 命令）：显示窗口用量面板
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 设置窗口开着：把它提到最前
        if let settingsWindow, settingsWindow.isOpen {
            settingsWindow.show(on: nil)
            return false
        }
        windowsPanel.show()
        return false
    }

    /// 全局快捷键 ⌃⌥⌘U 显示 / 隐藏面板，默认开；设置「通用」页里可以关掉
    private var hotkeyEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "panelHotkeyEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "panelHotkeyEnabled") }
    }

    @objc private func toggleHotkey() { setHotkeyEnabled(!hotkeyEnabled) }

    // MARK: 设置（设置窗口、菜单栏菜单共用；AppSettingsHost）

    var usageRefreshMinutes: Int { usageIntervalMinutes }
    var costRefreshSeconds: Int { costIntervalSeconds }
    var showsCostInMenuBar: Bool { showCostInMenuBar }
    var launchesAtLoginEnabled: Bool { launchesAtLogin }
    var hotkeyDisplay: String { GlobalHotkey.shared.display }
    var hotkeyEnabledSetting: Bool { hotkeyEnabled }
    var hotkeyRegistered: Bool { GlobalHotkey.shared.registered }
    var quotaRateLimitedUntil: Date? { rateLimitedUntil }

    func setUsageRefreshMinutes(_ minutes: Int) {
        guard usageIntervalChoices.contains(minutes) else { return }
        usageIntervalMinutes = minutes
        rebuildMenu()
        refresh(force: false)   // 改短以后如果已经到期，就取一次
        SettingsRevision.shared.bump()
    }

    func setCostRefreshSeconds(_ seconds: Int) {
        guard costIntervalChoices.contains(seconds) else { return }
        costIntervalSeconds = seconds
        scheduleCostTimer()
        rebuildMenu()
        SettingsRevision.shared.bump()
    }

    func setShowsCostInMenuBar(_ show: Bool) {
        showCostInMenuBar = show
        updateStatusItem()
        rebuildMenu()
        SettingsRevision.shared.bump()
    }

    func setLaunchesAtLogin(_ enabled: Bool) {
        setLaunchAtLogin(enabled)
        rebuildMenu()
        SettingsRevision.shared.bump()
    }

    func setHotkeyEnabled(_ enabled: Bool) {
        hotkeyEnabled = enabled
        GlobalHotkey.shared.setEnabled(enabled)
        SettingsRevision.shared.bump()
    }

    func refreshQuotaNow() { refresh(force: true) }
    func openUsagePageInBrowser() { NSWorkspace.shared.open(usagePage) }
    func quitApp() { NSApp.terminate(nil) }

    @objc private func costTimerFired() { refreshCost() }
    @objc private func chooseCostInterval(_ sender: NSMenuItem) { setCostRefreshSeconds(sender.tag) }
    @objc private func toggleCostInMenuBar() { setShowsCostInMenuBar(!showCostInMenuBar) }
    @objc private func toggleWindowsPanel() {
        windowsPanel.toggle()
        rebuildMenu()
    }

    /// 读 Claude Code 会话记录的新增部分，更新花费。引擎还没回填完时不算，显示存下的摘要或“读取中…”
    private func refreshCost() {
        guard !isScanningCost, costTracker.canCompute else { return }
        isScanningCost = true
        costTracker.refresh { summary in
            Task { @MainActor in self.handleCost(summary) }
        }
    }

    private func handleCost(_ summary: CostSummary?) {
        isScanningCost = false
        guard let summary else { return }
        applyCost(summary)
        if let url = Self.testLogURL { writeTestLog(summary, to: url) }
    }

    /// 引擎第一次回填完：切到引擎的数据，马上算一次金额、刷新面板；超时的提示去掉
    private func backfillFinished() {
        backfillWatchdog?.invalidate()
        backfillWatchdog = nil
        if backfillTimedOut {
            NSLog("ClaudeUsageBar：引擎回填在 %.1f 分钟后完成", Date().timeIntervalSince(backfillStartedAt) / 60)
            backfillTimedOut = false
        }
        costTracker.markEngineReady()
        windowsPanel.costProblem = nil
        refreshCost()
        windowsPanel.refreshNow()
        if let sid = Self.testDetailSession { openDetail(.session(sid), scope: nil, tab: .digest) }
    }

    /// 打开详情窗口（会话历史、卡片上效率那一行）；开着就换内容、提到最前。第一次出现时放在面板所在的屏幕中间偏上。
    /// 引擎打不开库时没有数据可看，什么都不做
    func openDetail(_ target: DetailTarget, scope: DetailScope?, tab: DetailTab) {
        guard let engine = costEngine else { return }
        let controller = detailWindow ?? DetailWindowController(engine: engine, target: target, scope: scope, tab: tab)
        if detailWindow == nil {
            controller.onClose = { [weak self] in
                // 等这次关窗处理完再放掉，不在关窗的过程中释放窗口
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.detailWindow = nil } }
            }
            detailWindow = controller
        }
        controller.show(target: target, scope: scope, tab: tab, on: windowsPanel.screen)
    }

    /// ④ 跨会话模式（会话历史底部的「跨会话模式…」，2026-11-08 第 5 阶段）：详情窗口里没有打开的会话，只看近 30 天所有会话
    func openCrossSession() {
        guard let engine = costEngine else { return }
        let controller = detailWindow ?? DetailWindowController(engine: engine, target: .session(""), scope: nil, tab: .crossSession)
        if detailWindow == nil {
            controller.onClose = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.detailWindow = nil } }
            }
            detailWindow = controller
        }
        controller.showCrossOnly(on: windowsPanel.screen)
    }

    /// 打开会话历史窗口（菜单栏「会话历史…」、面板标题栏的 ↗、面板右键「会话历史…」）；开着就提到最前
    func openHistory() {
        guard let engine = costEngine else { return }
        let controller = historyWindow ?? HistoryWindowController(engine: engine, tracker: costTracker)
        if historyWindow == nil {
            controller.onClose = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.historyWindow = nil } }
            }
            controller.onOpenDetail = { [weak self] target, scope in self?.openDetail(target, scope: scope, tab: .digest) }
            controller.onOpenCrossSession = { [weak self] in self?.openCrossSession() }
            historyWindow = controller
        }
        controller.show(on: windowsPanel.screen)
    }

    @objc private func openHistoryFromMenu() { openHistory() }

    /// 回填的看门狗：到时候看一次，没超时就约下一次（“上次读完一个文件 + 60 秒”和“开始 + 5 分钟”里早的那个）。
    /// 不轮询：回填期间最多每 60 秒醒一次，回填完就停（平常启动的补读不到 1 秒就完）。计时器按墙上的时间走，
    /// 判断用 systemUptime：合上盖子睡了一会儿、醒来计时器马上响时，睡眠的时间不算，不会误报
    private func checkBackfillWatchdog() {
        backfillWatchdog?.invalidate()
        backfillWatchdog = nil
        guard !costTracker.usesEngine, !backfillTimedOut else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let verdict = Self.backfillLimits.verdict(startedAt: backfillStartedUptime, lastProgressAt: lastBackfillProgressUptime,
                                                  now: now)
        if let reason = verdict.reason { backfillDidTimeOut(reason); return }
        backfillWatchdog = Timer.scheduledTimer(timeInterval: max(verdict.nextCheck - now, 1), target: self,
                                                selector: #selector(backfillWatchdogFired), userInfo: nil, repeats: false)
    }

    @objc private func backfillWatchdogFired() { checkBackfillWatchdog() }

    /// 测试副本带 `--test-snapshots <文件夹>` 启动时：每秒看一次菜单栏的文字、金额的状态和面板的标题栏，变了就按当时的真实状态
    /// 画一张图（--render 同一套代码 costStateCanvas：菜单栏、下拉菜单的金额那一段、面板），文字另记在 snapshots.txt。
    /// 我截不了屏（要屏幕录制权限），实机检查时用它代替截图。正式版和别的副本没有这个计时器
    private func startTestSnapshotsIfAsked() {
        guard let dir = Self.testSnapshotDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeTestSnapshotIfChanged()
        testSnapshotTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeTestSnapshotIfChanged() }
        }
    }

    private func writeTestSnapshotIfChanged() {
        guard let dir = Self.testSnapshotDir, let button = statusItem.button else { return }
        let now = Date(), display = costDisplay
        let snapshot = windowsPanel.currentSnapshot, notice = windowsPanel.currentCostNotice
        let state: String
        switch display {
        case .fresh: state = "算好的"
        case .pending(let cache, let timedOut): state = timedOut ? "超时" : (cache == nil ? "读取中" : "更新中")
        case .unavailable: state = "打不开库"
        case .readFailed: state = "读库出错"
        }
        let header = snapshot.map { notice?.headerText(count: $0.open.count) ?? "\($0.open.count) 个 · 累计 \(moneyText($0.openTotal))" }
            ?? "（面板还没有快照）"
        let key = [button.title, state, header].joined(separator: " | ")
        guard key != lastTestSnapshotKey else { return }
        lastTestSnapshotKey = key
        testSnapshotCount += 1
        let name = String(format: "%02d", testSnapshotCount) + "-" + cachedDateFormatter("HHmmss", locale: Locale(identifier: "en_US_POSIX"))
            .string(from: now) + "-" + state
        let canvas = costStateCanvas(title: button.title, ring: button.image ?? ringImage(percent: nil, color: .secondaryLabelColor),
                                          display: display, snapshot: snapshot ?? WindowSnapshot(open: [], closed: [], computedAt: now),
                                          notice: notice, dark: false, now: now)
        savePNG(canvas, appearance: NSAppearance(named: .aqua) ?? NSApp.effectiveAppearance,
                to: dir.appendingPathComponent(name + ".png"))
        let tip = (button.toolTip ?? "").replacingOccurrences(of: "\n", with: " / ")
        let line = "\(name)：菜单栏「\(button.title)」；金额「\(state)」；面板标题栏「\(header)」；菜单栏的鼠标提示「\(tip)」\n"
        let url = dir.appendingPathComponent("snapshots.txt")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// 回填卡住了：菜单栏、下拉菜单、面板都醒目提示，日志里记一行（哪种、读了几个文件）
    private func backfillDidTimeOut(_ reason: BackfillLimits.Reason) {
        backfillTimedOut = true
        let progress = lastBackfillProgress
        NSLog("ClaudeUsageBar：引擎回填 %@（已读 %d / %d 个文件），金额先不显示",
              Self.backfillLimits.logText(reason), progress?.filesDone ?? 0, progress?.filesTotal ?? 0)
        appendTestEvent("回填超时")
        windowsPanel.costProblem = .timedOut
        render()
    }

    private func writeTestLog(_ summary: CostSummary, to url: URL) {
        let source = "引擎"                  // 旧的读文件代码删掉以后只有这一个来源
        try? ("来源 \(source)\n" + costReport(summary) + "\n").write(to: url, atomically: true, encoding: .utf8)
        guard source != testLogSource else { return }
        testLogSource = source
        appendTestEvent("来源 \(source)")
    }

    /// 在测试日志的“<文件>.events”里追加一行：时间 + 事件。没带 `--test-log` 时什么都不做。
    private func appendTestEvent(_ text: String) {
        guard let url = Self.testLogURL else { return }
        let events = URL(fileURLWithPath: url.path + ".events")
        let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(text)\n".utf8)
        if let h = try? FileHandle(forWritingTo: events) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: events)
        }
    }

    /// 读库出错（CostTracker 在 cost 队列上告诉的，2026-11-10 验收 中-1）：菜单栏、下拉菜单显示 ⚠ 和原因，不显示 $0，
    /// 也不存摘要（这次没有 applyCost）。面板照旧显示内存里上次读到的数（CostTracker 出错时不清掉它们）。
    /// 下次刷新读得出来时，handleCost → applyCost 照常设 costSummary，菜单栏就换回数字
    private func costReadFailed(_ reason: String) {
        costSummary = nil
        costReadError = reason
        updateStatusItem()
        // 一次都没读成过（CostTracker 把自己标成了“还不能算”，内存里没有数）：面板也显示 ⚠；每 60 秒在后台再试一次
        if !costTracker.canCompute {
            windowsPanel.costProblem = .readFailed
            // 面板这一次的快照可能是在“还能算”的时候开始取的（取到一半才出错），带着 $0：1 秒后再画一次
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in MainActor.assumeIsolated { self?.windowsPanel.refreshNow() } }
            if readRetryTimer == nil {
                let timer = Timer(timeInterval: 60, target: self, selector: #selector(readRetryFired), userInfo: nil, repeats: true)
                timer.tolerance = 5
                RunLoop.main.add(timer, forMode: .common)       // 菜单开着时也照常触发
                readRetryTimer = timer
            }
        }
    }

    /// 一次都没读成过时的重试（readRetryTimer，只在出错以后有）：读成了（applyCost 设了 costSummary）就停、去掉面板上的 ⚠
    @objc private func readRetryFired() {
        if costSummary != nil || costTracker.canCompute {
            // 读成了；或者已经标成能算了（读成过以后再出错的，定时刷新自己会再试，这里不用管）
            stopReadRetry()
            return
        }
        costTracker.retryFirstLoad { [weak self] ok in
            guard ok else { return }            // 还读不出来：出错的回调照样会来，下一分钟再试
            Task { @MainActor in
                self?.stopReadRetry()
                self?.refreshCost()
            }
        }
    }

    private func stopReadRetry() {
        readRetryTimer?.invalidate()
        readRetryTimer = nil
        if windowsPanel.costProblem == .readFailed { windowsPanel.costProblem = nil }
        windowsPanel.refreshNow()
    }

    /// 菜单栏数字马上更新；下拉菜单在打开时重建。不让较旧的结果盖掉较新的
    private func applyCost(_ summary: CostSummary) {
        if let current = costSummary, current.computedAt > summary.computedAt { return }
        costSummary = summary
        // 存一份摘要，下次回填期间先显示它（只存引擎算的；和上次写的一样就不写）
        if costTracker.usesEngine { costCacheStore.save(summary, now: Date()) }
        updateStatusItem()
    }

    /// 到了间隔才取；force（手动刷新）不等间隔。两种情况都不会绕过限流，两次请求也至少隔 30 秒
    private func refresh(force: Bool) {
        guard !isFetching, rateLimitedUntil == nil else { return }
        let now = Date()
        if let last = lastAttempt {
            let gap = now.timeIntervalSince(last)
            if gap < minimumRequestGap || (!force && gap < usageInterval) { return }
        }
        lastAttempt = now
        isFetching = true
        fetchSnapshot { result, plan in
            Task { @MainActor in self.handle(result, plan: plan) }
        }
    }

    private func handle(_ result: Result<Snapshot, UsageError>, plan: String?) {
        isFetching = false
        if let plan { self.plan = plan }
        switch result {
        case .success(let fresh):
            snapshot = fresh
            failure = nil
            backoffUntil = nil
            consecutiveRateLimits = 0
            saveSnapshot()
        case .failure(let error):
            failure = error
            if case .rateLimited(let retryAfter) = error {
                consecutiveRateLimits += 1
                let delay = rateLimitDelay(retryAfter: retryAfter, consecutive: consecutiveRateLimits)
                backoffUntil = Date().addingTimeInterval(delay)
            }
            // 令牌过期（到期时间已过或接口回 401）：让 Claude Code 自己续期（没在跑、过了间隔才开始）
            if case .tokenExpired = error { tokenRenewal.tokenExpired() }
        }
        render()
    }

    /// 数据太旧时圆环变灰：至少 10 分钟，间隔调长后相应放宽
    private var isStale: Bool {
        guard let snapshot else { return true }
        return Date().timeIntervalSince(snapshot.fetchedAt) > max(10 * 60, usageInterval * 2.5)
    }

    /// 出错提示；限流时写清楚几点重试、现在显示的是几点的数据
    private func failureText(_ error: UsageError) -> String {
        if case .tokenExpired = error { return tokenRenewal.expiredText() }
        guard case .rateLimited = error, let until = rateLimitedUntil else { return error.message }
        var text = "额度接口暂时限流（请求太频繁），\(shortClock(until)) 自动重试。"
        if let snapshot { text += "下面是 \(shortClock(snapshot.fetchedAt)) 的数据。" }
        return text
    }

    /// 当前 5 小时用量；没有数据，或刷新失败且窗口已经重置时返回 nil
    private var sessionPercent: Double? {
        guard let session = snapshot?.session else { return nil }
        if failure != nil, let reset = session.resetsAt, reset <= Date() { return nil }
        return session.percent
    }

    private func render() {
        updateStatusItem()
        if !isMenuOpen { rebuildMenu() }    // 菜单开着时不重建，免得闪动或收起子菜单
        SettingsRevision.shared.bump()      // 设置窗口开着时跟着变（限流状态、面板显示与否）；没开时只是加一个数
    }

    /// 菜单栏：圆环 + 5 小时用量百分比 + 今天的 API 等值花费
    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let percent = sessionPercent
        var title = percent.map(percentText) ?? (failure == nil && rateLimitedUntil == nil ? "…" : "--")
        var tip: String
        if let percent {
            button.image = ringImage(percent: percent, color: isStale ? .secondaryLabelColor : levelColor(percent))
            tip = "Claude 5 小时窗口已用 \(percentText(percent))\n\(resetText(snapshot?.session.resetsAt))"
        } else {
            button.image = ringImage(percent: nil, color: .secondaryLabelColor)
            tip = failure.map(failureText)
                ?? rateLimitedUntil.map { "额度接口限流中，\(shortClock($0)) 自动重试" }
                ?? "正在获取 Claude 用量…"
        }
        var spoken = "Claude 5 小时用量 \(percent.map(percentText) ?? "未知")"
        // 金额：算好的照常；引擎还在回填时是存下的数加“…”或只有“…”；超时、引擎打不开库是“⚠”（CostCache.swift）
        let now = Date(), display = costDisplay
        if showCostInMenuBar { title += menuBarCostText(display, now: now) }
        tip += "\n" + costTooltipText(display, now: now)
        spoken += costSpokenText(display, now: now)
        if button.title != title { button.title = title }
        button.toolTip = tip
        button.setAccessibilityLabel(spoken)
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        menu.addItem(viewItem(HeaderRow(detail: plan)))
        if let failure {
            menu.addItem(viewItem(NoteRow("⚠️ " + failureText(failure), color: .labelColor, size: 12)))
        } else if snapshot == nil, let until = rateLimitedUntil {
            menu.addItem(viewItem(NoteRow("⚠️ 额度接口限流中，\(shortClock(until)) 自动重试。", color: .labelColor, size: 12)))
        }
        if let snapshot {
            let dimmed = isStale
            menu.addItem(.separator())
            menu.addItem(viewItem(MeterRow(snapshot.session, dimmed: dimmed)))
            for meter in snapshot.weekly {
                menu.addItem(viewItem(MeterRow(meter, dimmed: dimmed)))
            }
            menu.addItem(viewItem(NoteRow("更新于 \(clockText(snapshot.fetchedAt)) · 每 \(usageIntervalMinutes) 分钟自动刷新")))
        } else if failure == nil && rateLimitedUntil == nil {
            menu.addItem(viewItem(NoteRow("正在获取…")))
        }
        let now = Date()
        menu.addItem(.separator())
        switch costDisplay {
        case .fresh(let cost):
            for row in costSectionRows(cost, now: now, refreshEvery: intervalText(seconds: costIntervalSeconds)) {
                menu.addItem(viewItem(row))
            }
            menu.addItem(dailyDetailItem(cost, now: now))
            // 今天的有效率（history-ui 第 6 步）：只显示上次算的数；打开菜单时在后台看要不要重算（menuNeedsUpdate），不在这里取引擎
            if let today = todayEfficiency {
                let row = TodayEfficiencyRow(today.value)
                todayEfficiencyRow = row
                menu.addItem(viewItem(row))
            }
        case .pending(let cache, let timedOut):
            // 引擎还在回填：先显示存下的摘要（标“更新中”），没有就“读取中…”；每日明细（按模型、按计费项）回填完才有
            for row in pendingCostSectionRows(cache: cache, timedOut: timedOut, now: now) { menu.addItem(viewItem(row)) }
            let detail = NSMenuItem(title: pendingDetailTitle(hasCache: cache != nil, timedOut: timedOut), action: nil, keyEquivalent: "")
            detail.isEnabled = false
            menu.addItem(detail)
        case .unavailable(let reason):
            for row in unavailableCostSectionRows(reason: reason) { menu.addItem(viewItem(row)) }
        case .readFailed(let reason):
            for row in readFailedCostSectionRows(reason: reason) { menu.addItem(viewItem(row)) }
        }
        let panelItem = actionItem("窗口用量面板（每个终端花了多少）", #selector(toggleWindowsPanel))
        panelItem.state = windowsPanel.isVisible ? .on : .off
        menu.addItem(panelItem)
        let historyItem = actionItem("会话历史…", #selector(openHistoryFromMenu))
        historyItem.isEnabled = costEngine != nil
        menu.addItem(historyItem)
        menu.addItem(.separator())
        let refreshItem = actionItem("立即刷新额度", #selector(refreshNow), key: "r")
        if let until = rateLimitedUntil {
            refreshItem.title = "立即刷新额度（限流中，\(shortClock(until)) 后可用）"
            refreshItem.isEnabled = false
        }
        menu.addItem(refreshItem)
        menu.addItem(actionItem("打开 claude.ai 用量页面", #selector(openUsagePage)))
        menu.addItem(.separator())
        menu.addItem(intervalItem("额度刷新间隔", choices: usageIntervalChoices.map { $0 * 60 },
                                  current: usageIntervalMinutes * 60, action: #selector(chooseUsageInterval(_:))))
        menu.addItem(intervalItem("金额刷新间隔", choices: costIntervalChoices,
                                  current: costIntervalSeconds, action: #selector(chooseCostInterval(_:))))
        let showCost = actionItem("在菜单栏显示今天的花费", #selector(toggleCostInMenuBar))
        showCost.state = showCostInMenuBar ? .on : .off
        menu.addItem(showCost)
        let login = actionItem("登录时自动启动", #selector(toggleLaunchAtLogin))
        login.state = launchesAtLogin ? .on : .off
        menu.addItem(login)
        menu.addItem(actionItem("设置…", #selector(openSettingsFromMenu), key: ","))
        menu.addItem(.separator())
        menu.addItem(actionItem("退出", #selector(quit), key: "q"))
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// 「xx 刷新间隔：当前值」，子菜单里勾选（值都以秒计，存在菜单项的 tag 里）
    private func intervalItem(_ title: String, choices: [Int], current: Int, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: "\(title)：\(intervalText(seconds: current))", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for seconds in choices {
            let choice = actionItem("每 \(intervalText(seconds: seconds))", action)
            choice.tag = seconds
            choice.state = seconds == current ? .on : .off
            submenu.addItem(choice)
        }
        item.submenu = submenu
        return item
    }

    /// 每日明细：每天一个子菜单，按模型、按计费项拆开
    private func dailyDetailItem(_ cost: CostSummary, now: Date) -> NSMenuItem {
        let item = NSMenuItem(title: "每日明细", action: nil, keyEquivalent: "")
        let days = NSMenu()
        days.autoenablesItems = false
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: 150)]
        for d in cost.days.reversed() {
            let dayItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            var attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: style,
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            ]
            if d.total > 0 {
                let detail = NSMenu()
                detail.autoenablesItems = false
                for row in dayDetailRows(d) { detail.addItem(row.map { viewItem($0) } ?? .separator()) }
                dayItem.submenu = detail
            } else {
                dayItem.isEnabled = false
                attributes[.foregroundColor] = NSColor.tertiaryLabelColor
            }
            dayItem.attributedTitle = NSAttributedString(string: "\(dayLabel(d.day, now: now))\t\(moneyText(d.total))",
                                                         attributes: attributes)
            days.addItem(dayItem)
        }
        item.submenu = days
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 打开菜单时金额总是最新的：只读文件新增的部分，通常几毫秒（正在后台读就用现有结果）
        if !isScanningCost && costTracker.canCompute {
            if let summary = costTracker.refreshNow() { applyCost(summary) }
            else if let reason = costTracker.loadFailureReason() { costReadFailed(reason) }   // 读库出错：这次打开的菜单就显示 ⚠
        }
        rebuildMenu()           // 让“还剩多久”和花费是最新的
        refresh(force: false)   // 额度只有间隔到期才会真的请求；打开菜单本身不额外请求
        // 今天的有效率：离上次看满 60 秒才在后台看键、需要时重算，算完换掉菜单里那一行（金额算好以后才算：引擎回填完）
        if case .fresh = costDisplay { todayEfficiency?.menuOpened() }
    }

    func menuWillOpen(_ menu: NSMenu) { isMenuOpen = true }
    func menuDidClose(_ menu: NSMenu) { isMenuOpen = false }
}

// MARK: - 全局快捷键

/// ⌃⌥⌘U 显示 / 隐藏窗口用量面板。用 Carbon 的 RegisterEventHotKey 独占注册：不需要辅助功能权限；
/// 同一个组合已被别的 App 独占时注册失败，设置「通用」页里会注明
@MainActor
final class GlobalHotkey {
    static let shared = GlobalHotkey()
    let display = "⌃⌥⌘U"
    var action: (() -> Void)?
    private(set) var registered = false
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func setEnabled(_ enabled: Bool) {
        if enabled { register() } else { unregister() }
    }

    private func register() {
        guard ref == nil else { return }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            // 热键事件在主线程上送来
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                MainActor.assumeIsolated { GlobalHotkey.shared.action?() }
                return noErr
            }, 1, &type, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x4355_4248), id: 1)       // 'CUBH'
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_U), UInt32(controlKey | optionKey | cmdKey), id,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &newRef)
        ref = status == noErr ? newRef : nil
        registered = status == noErr
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        registered = false
    }
}

// MARK: - 调试：打印一次 / 渲染预览图

func printUsageOnce() {
    let done = DispatchSemaphore(value: 0)
    fetchSnapshot { result, plan in
        print("套餐：\(plan ?? "未知")")
        switch result {
        case .success(let s):
            for m in [s.session] + s.weekly {
                print("\(m.title)：\(percentText(m.percent))  —  \(resetText(m.resetsAt))")
            }
        case .failure(let error):
            print("出错：\(error.message)")
        }
        done.signal()
    }
    done.wait()
}

final class BackgroundView: NSView {
    var color: NSColor = .windowBackgroundColor
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

@MainActor
func savePNG(_ view: NSView, appearance: NSAppearance, to url: URL) {
    view.appearance = appearance
    let scale: CGFloat = 2
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: Int(view.bounds.width * scale),
                                     pixelsHigh: Int(view.bounds.height * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
    rep.size = view.bounds.size
    appearance.performAsCurrentDrawingAppearance {
        view.cacheDisplay(in: view.bounds, to: rep)
    }
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
}

/// 命令行用的临时库放在哪：系统临时目录下的 cub-engine-<进程号>-<UUID>（2026-11-10 验收复查：带上进程号，自检只认、只删
/// 自己子进程的；人工排查时也看得出是哪个进程留下的）
func cliEngineDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("cub-engine-\(getpid())-\(UUID().uuidString)")
}

/// 只读地看一个库的结构版本（meta.schema_version）。打不开、没有这一行是 nil。--dump-cross-session --db 打开之前用
func databaseSchemaVersion(_ url: URL) -> String? {
    func read(_ path: String, flags: Int32) -> String? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'schema_version'", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }
    if let version = read(url.path, flags: SQLITE_OPEN_READONLY) { return version }
    // WAL 模式、旁边没有 -wal 的单文件副本（sqlite3 .backup 做出来的就是这样）：系统的 libsqlite3 只读打不开（SQLITE_CANTOPEN；
    // 命令行的 sqlite3 版本旧，能读，所以在终端里试不出来。2026-11-10 验收复查发现）。没有 -wal 时主文件就是全部内容，用 immutable=1 再读
    guard !FileManager.default.fileExists(atPath: url.path + "-wal"),
          let encoded = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
    return read("file:" + encoded + "?immutable=1", flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
}

/// 命令行出错退出：先删掉这次建的临时库再退出（exit 不执行 defer。2026-11-10 验收 轻-22：原来会话 ID 写错一次，
/// 临时库就留在 TMPDIR 里，里面是全部会话的解析结果，含标题、第一条 prompt 的开头）
func cliFail(_ message: String, code: Int32 = 1, removing dir: URL? = nil) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    if let dir { try? FileManager.default.removeItem(at: dir) }
    exit(code)
}

/// --dump-cross-session --db 不收哪些库，返回原因（收就是 nil）：App 自己的库（比文件本身：APFS 默认不分大小写，换个大小写、
/// 硬链接都是同一个文件；第 5 步复查指出），以及 App 数据文件夹里的任何文件（2026-11-10 验收 轻-21：这个命令可写地打开给的库，
/// 版本旧时会原地迁移；把回退用的 efficiency.sqlite.bak-v7 传进来，它就被升到 8，以后回退到结构 7 的版本就打不开了）
func crossSessionDBRefusal(_ url: URL, own: [URL]) -> String? {
    func fileID(_ u: URL) -> (NSCopying & NSSecureCoding & NSObjectProtocol)? {
        try? u.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    }
    let path = url.path.lowercased()
    if own.contains(where: { o in
        o.path.lowercased() == path || (fileID(o).map { a in fileID(url).map { a.isEqual($0) } ?? false } ?? false)
    }) {
        return "--db 不能是 App 自己的库：先 sqlite3 -readonly <库> \".backup <副本>\"，再给副本"
    }
    if own.contains(where: { path.hasPrefix($0.deletingLastPathComponent().path.lowercased() + "/") }) {
        return "--db 不能是 App 数据文件夹里的文件（比如回退用的 .bak-v7：这个命令会原地迁移旧版本的库）：先拷到别处，再给拷贝"
    }
    return nil
}

/// --write-detail-fixture 不能写进真实的会话记录（2026-11-10 验收 轻-23：写成 ~/.claude 的话，假会话就进了今天的金额和真实库）。
/// 返回不写的原因
func detailFixtureRefusal(_ projects: URL, realRoots: [URL]) -> String? {
    let target = projects.resolvingSymlinksInPath().path.lowercased()
    let hit = realRoots.map { $0.resolvingSymlinksInPath().path.lowercased() }.contains { target == $0 || target.hasPrefix($0 + "/") }
    return hit ? "--write-detail-fixture 不能写进真实的会话记录（\(projects.path)），换一个临时文件夹" : nil
}

/// 自检：命令行出错和误用（2026-11-10 验收 轻-21、轻-22、轻-23、隐私 3-3；复查以后补了调用处的接线）。只用临时目录：
/// 起自己这个程序时，库（CUB_ENGINE_DB）、会话记录（--projects、CLAUDE_CONFIG_DIR）、主目录（CFFIXED_USER_HOME）都指到这里的临时目录，
/// 这几处以后要是回退了，碰到的也只是临时文件。子进程的临时库在系统临时目录（它不认 TMPDIR），按子进程的进程号认
func runCLIGuardSelfTest() -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cub-selftest-cli-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    /// 起自己这个程序跑一次命令行（最多 60 秒，超时就停掉），标准输出、标准错误写进临时文件再读；起不来是 nil
    func runSelf(_ args: [String], env: [String: String] = [:]) -> (status: Int32, out: String, err: String, pid: Int32)? {
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        e["CUB_ENGINE_DB"] = nil
        for (k, v) in env { e[k] = v }
        p.environment = e
        let outURL = root.appendingPathComponent("out-\(UUID().uuidString)"), errURL = root.appendingPathComponent("err-\(UUID().uuidString)")
        guard fm.createFile(atPath: outURL.path, contents: nil), fm.createFile(atPath: errURL.path, contents: nil),
              let outH = try? FileHandle(forWritingTo: outURL), let errH = try? FileHandle(forWritingTo: errURL) else { return nil }
        defer { try? outH.close(); try? errH.close() }
        p.standardOutput = outH
        p.standardError = errH
        guard (try? p.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning {
            p.terminate()
            let killAt = Date().addingTimeInterval(3)
            while p.isRunning && Date() < killAt { Thread.sleep(forTimeInterval: 0.05) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            p.waitUntilExit()
        }
        return (p.terminationStatus, (try? String(contentsOf: outURL, encoding: .utf8)) ?? "",
                (try? String(contentsOf: errURL, encoding: .utf8)) ?? "", p.processIdentifier)
    }
    /// 这个子进程留在系统临时目录里的临时库（cub-engine-<它的进程号>-…）：数完替它删掉
    func leftovers(of pid: Int32) -> Int {
        let names = ((try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("cub-engine-\(pid)-") }
        for n in names { try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(n)) }
        return names.count
    }
    /// 建一个只有 meta 表、结构版本是 version 的库
    func makeDatabase(_ url: URL, version: String) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return false }
        return sqlite3_exec(db, "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES('schema_version', '\(version)')",
                            nil, nil, nil) == SQLITE_OK
    }
    let emptyProjects = root.appendingPathComponent("projects")
    try? fm.createDirectory(at: emptyProjects, withIntermediateDirectories: true)

    // 1. --db 的判断：自己的库、它的硬链接、数据文件夹里的 .bak-v7、换了大小写的都不收，别处的副本收
    let appDir = root.appendingPathComponent("ClaudeUsageBar"), copies = root.appendingPathComponent("copies")
    try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: copies, withIntermediateDirectories: true)
    let own = appDir.appendingPathComponent("efficiency.sqlite")
    try? Data().write(to: own)
    let hard = copies.appendingPathComponent("hard.sqlite")
    let linked = link(own.path, hard.path) == 0
    let refused = [own, hard, appDir.appendingPathComponent("efficiency.sqlite.bak-v7"),
                   root.appendingPathComponent("CLAUDEUSAGEBAR/efficiency.sqlite")].map { crossSessionDBRefusal($0, own: [own]) }
    check("--dump-cross-session --db：App 自己的库、它的硬链接、App 数据文件夹里的 .bak-v7、换了大小写的都不收，别处的副本收",
          linked && refused.allSatisfy { $0 != nil } && refused[2]?.contains("数据文件夹") == true
            && crossSessionDBRefusal(copies.appendingPathComponent("efficiency.sqlite"), own: [own]) == nil)
    // 2. --db 的接线：库指到这里的临时目录，给它数据文件夹里的 .bak-v7：退出码 1，什么都没打开、没建
    let bak = appDir.appendingPathComponent("efficiency.sqlite.bak-v7")
    try? Data().write(to: bak)
    let refusedRun = runSelf(["--dump-cross-session", "--db", bak.path], env: ["CUB_ENGINE_DB": own.path])
    let appDirFiles = Set((try? fm.contentsOfDirectory(atPath: appDir.path)) ?? [])
    check("--dump-cross-session --db 给 App 数据文件夹里的 .bak-v7：不打开，退出码 1，提示是数据文件夹，旁边没多出文件",
          refusedRun?.status == 1 && refusedRun?.err.contains("数据文件夹") == true
            && appDirFiles == ["efficiency.sqlite", "efficiency.sqlite.bak-v7"])
    // 3. --db 给别处一个结构版本旧的库：打开之前就拒绝，不会被原地迁移（旁边不会多出 .bak-v7、版本照旧）
    let old = copies.appendingPathComponent("old.sqlite")
    let made = makeDatabase(old, version: "7")
    let oldRun = runSelf(["--dump-cross-session", "--db", old.path], env: ["CUB_ENGINE_DB": own.path])
    let copyFiles = ((try? fm.contentsOfDirectory(atPath: copies.path)) ?? []).filter { $0.hasPrefix("old.sqlite") }
    check("--dump-cross-session --db 给别处一个结构版本 7 的库：打开之前就拒绝（退出码 1，提示结构版本），没被迁移（\(copyFiles.sorted())）",
          made && oldRun?.status == 1 && oldRun?.err.contains("结构版本") == true && copyFiles == ["old.sqlite"]
            && databaseSchemaVersion(old) == "7")
    // 3b. WAL 模式、旁边没有 -wal 的单文件副本（sqlite3 .backup 做出来的就是这样）：读得出版本，--db 收它
    let walCopy = copies.appendingPathComponent("wal-copy.sqlite")
    var walMade = false
    do {
        var db: OpaquePointer?
        if sqlite3_open(walCopy.path, &db) == SQLITE_OK {
            walMade = sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); "
                                   + "INSERT INTO meta VALUES('schema_version', '\(TokenEfficiencyEngine.schemaVersion)'); "
                                   + "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK
        }
        sqlite3_close(db)
        for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: walCopy.path + suffix) }   // 这个自检自己建的
    }
    let header = (try? FileHandle(forReadingFrom: walCopy)).map { h -> [UInt8] in defer { try? h.close() }; return [UInt8](h.readData(ofLength: 20)) } ?? []
    let walRun = runSelf(["--dump-cross-session", "--db", walCopy.path], env: ["CUB_ENGINE_DB": own.path])
    check("WAL 模式、旁边没有 -wal 的单文件副本（sqlite3 .backup 做出来的那种）：读得出结构版本，--dump-cross-session --db 收它（退出码 \(walRun.map { String($0.status) } ?? "起不来")）",
          walMade && header.count == 20 && header[18] == 2 && header[19] == 2
            && databaseSchemaVersion(walCopy) == String(TokenEfficiencyEngine.schemaVersion)
            && walRun?.status == 0 && walRun?.err.contains("结构版本") == false)
    // 4. --write-detail-fixture 的判断和接线：会话记录的根指到这里（CLAUDE_CONFIG_DIR），往它写：退出码 2，没写
    let roots = [root.appendingPathComponent("cfg/projects"), root.appendingPathComponent("home/.claude/projects")]
    let cfg = root.appendingPathComponent("cfg")
    let fixtureRun = runSelf(["--write-detail-fixture", cfg.path], env: ["CLAUDE_CONFIG_DIR": cfg.path])
    check("--write-detail-fixture：不写进会话记录的根和它下面，别处的照写；往 CLAUDE_CONFIG_DIR 的根写时退出码 2、没写",
          detailFixtureRefusal(roots[1], realRoots: roots) != nil
            && detailFixtureRefusal(roots[0].appendingPathComponent("sub"), realRoots: roots) != nil
            && detailFixtureRefusal(root.appendingPathComponent("fixture/projects"), realRoots: roots) == nil
            && fixtureRun?.status == 2 && !fm.fileExists(atPath: roots[0].path))
    // 5. --dump-detail 的会话 ID 写错：退出码 1，临时库删掉了（按子进程的进程号认）
    let detailRun = runSelf(["--dump-detail", "00000000-0000-4000-8000-00000000dead", "--projects", emptyProjects.path])
    let left = detailRun.map { leftovers(of: $0.pid) } ?? -1
    check("--dump-detail 的会话 ID 写错：提示找不到、退出码 1，临时库删掉了（留下 \(left) 个）",
          detailRun?.status == 1 && detailRun?.err.contains("找不到会话") == true && left == 0)
    // 6. --dump-windows 的输出：开着的、今天关掉的窗口都只打窗口 ID；加 --titles 才打标题和文件夹
    let now = Date()
    let open = TrackedWindow(id: "4321-1700000000000", pid: 4321, startedAt: now.addingTimeInterval(-600), sessions: ["s-1"],
                             cwd: "/Users/me/示例项目", tty: "ttys009", kind: nil, entrypoint: nil, name: "示例标题",
                             nameSource: nil, lastSeenAt: now, endedAt: nil)
    let closed = TrackedWindow(id: "4322-1700000000001", pid: 4322, startedAt: now.addingTimeInterval(-900), sessions: ["s-2"],
                               cwd: "/Users/me/另一个项目", tty: "ttys010", kind: nil, entrypoint: nil, name: "关掉的标题",
                               nameSource: nil, lastSeenAt: now.addingTimeInterval(-300), endedAt: now.addingTimeInterval(-300))
    let snapshot = WindowSnapshot(open: [WindowRow(window: open, live: nil, stats: WindowStats())],
                                  closed: [WindowRow(window: closed, live: nil, stats: WindowStats())], computedAt: now)
    let plain = windowsReport(snapshot, now: now), titled = windowsReport(snapshot, now: now, titles: true)
    check("--dump-windows 的输出：开着的、今天关掉的都只打窗口 ID，不打标题和文件夹；加 --titles 才打",
          plain.contains("4321-1700000000000") && plain.contains("4322-1700000000001")
            && !["示例标题", "示例项目", "关掉的标题", "另一个项目"].contains(where: plain.contains)
            && titled.contains("示例标题 · 示例项目") && titled.contains("关掉的标题 · 另一个项目"))
    // 7. --dump-windows 的接线：主目录指到这里（没有 windows.json、没有登记文件），默认的表头是窗口 ID，加 --titles 是标题
    let home = root.appendingPathComponent("home")
    try? fm.createDirectory(at: home, withIntermediateDirectories: true)
    let fakeHome = ["CFFIXED_USER_HOME": home.path, "CLAUDE_CONFIG_DIR": ""]
    let windowsRun = runSelf(["--dump-windows", "--projects", emptyProjects.path], env: fakeHome)
    let windowsTitled = runSelf(["--dump-windows", "--titles", "--projects", emptyProjects.path], env: fakeHome)
    let windowLeft = (windowsRun.map { leftovers(of: $0.pid) } ?? -1) + (windowsTitled.map { leftovers(of: $0.pid) } ?? -1)
    check("--dump-windows 的接线：默认的表头是“窗口 ID”，加 --titles 是“标题 · 文件夹”；临时库都删了（留下 \(windowLeft) 个）",
          windowsRun?.status == 0 && windowsRun?.out.contains("窗口 ID（加 --titles 打标题和文件夹）") == true
            && windowsTitled?.status == 0 && windowsTitled?.out.contains("标题 · 文件夹") == true && windowLeft == 0)
    print(ok ? "命令行出错和误用全部通过" : "命令行出错和误用有失败")
    return ok
}

/// 命令行、--render --live 用：在系统临时目录建一个库，引擎从头读一遍（正常优先级），返回能算金额的 CostTracker 和库所在的文件夹
/// （用完删掉）。keepsAllDetails：不做 90 天的清理（--now 时）
func makeTemporaryEngineTracker(roots: [URL], keepsAllDetails: Bool = false)
    -> (tracker: CostTracker, directory: URL, engine: TokenEfficiencyEngine)? {
    let dir = cliEngineDirectory()
    guard let engine = try? makeCostEngine(roots: roots, databaseURL: dir.appendingPathComponent("efficiency.sqlite"),
                                           foreground: true, keepsAllDetails: keepsAllDetails) else {
        try? FileManager.default.removeItem(at: dir)
        return nil
    }
    engine.backfillSync()
    engine.refreshSync()
    let tracker = CostTracker(engine: engine)
    tracker.markEngineReady()
    return (tracker, dir, engine)
}

@MainActor
func renderPreviews(to directory: String) {
    _ = NSApplication.shared
    let dir = URL(fileURLWithPath: directory, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let now = Date()
    let session = Meter(title: "5 小时窗口", percent: 63, resetsAt: now.addingTimeInterval(2 * 3600 + 13 * 60))
    let weekly = [Meter(title: "本周 · 全部模型", percent: 41, resetsAt: now.addingTimeInterval(86400 * 1.3)),
                  Meter(title: "本周 · Fable", percent: 86, resetsAt: now.addingTimeInterval(86400 * 1.3))]

    // 默认用示例数据；加 --live 用本机真实数据（引擎用临时库从头读一遍，和 --dump-cost 一样；2026-11-07 以前用旧的读文件代码）
    // --only <名字>：只画这一组（detail = 详情窗口，history-ui 2026-11-07 加）。不带时画全部
    let only: String? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--only"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()
    if only == nil || only == "detail" {
        let files = renderDetailPreviews(to: dir)
        if only != nil { print("详情窗口的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    if only == nil || only == "history" {
        let files = renderHistoryPreviews(to: dir)
        if only != nil { print("会话历史窗口的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    if only == nil || only == "efficiency" {
        let files = renderEfficiencyPreviews(to: dir)
        if only != nil { print("效率那一行的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    if only == nil || only == "summary" {
        let files = renderSummaryPreviews(to: dir)
        if only != nil { print("摘要的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    if only == nil || only == "cross" {
        let files = renderCrossSessionPreviews(to: dir, timing: only == "cross")
        if only != nil { print("跨会话的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    if only == nil || only == "review" {
        let files = renderReviewPreviews(to: dir)
        if only != nil { print("评审的图已输出到 \(dir.path)：" + files.joined(separator: "、")); return }
    }
    let live = CommandLine.arguments.contains("--live")
    let made = live ? makeTemporaryEngineTracker(roots: CostTracker.defaultRoots()) : nil
    defer { if let made { try? FileManager.default.removeItem(at: made.directory) } }
    if live && made == nil {
        FileHandle.standardError.write("引擎打不开（临时库），画不了 --live 的图\n".data(using: .utf8)!)
        return
    }
    let cost = made.flatMap { $0.tracker.refreshNow() } ?? sampleCostSummary(now: now)
    let windows = made.map {
        WindowMonitor(tracker: $0.tracker, store: WindowStore(fileURL: WindowStore.defaultFileURL(), readOnly: true)).refreshNow(now: now)
    } ?? sampleWindowSnapshot(now: now)

    for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        guard let appearance = NSAppearance(named: appearanceName) else { continue }

        // 下拉菜单
        var rows: [NSView] = [HeaderRow(detail: "Max 5x"),
                              NoteRow("⚠️ " + UsageError.tokenExpired.message, color: .labelColor, size: 12),
                              MeterRow(session, dimmed: false)]
        rows += weekly.map { MeterRow($0, dimmed: false) as NSView }
        rows.append(NoteRow("更新于 \(clockText(now)) · 每 5 分钟自动刷新"))
        rows.append(SeparatorView())
        rows += costSectionRows(cost, now: now, refreshEvery: intervalText(seconds: defaultCostIntervalSeconds))
        savePNG(stackPanel(rows), appearance: appearance, to: dir.appendingPathComponent("menu-\(name).png"))

        // 每日明细（今天）
        let detail = dayDetailRows(cost.today).map { $0 ?? SeparatorView() }
        savePNG(stackPanel(detail), appearance: appearance, to: dir.appendingPathComponent("detail-\(name).png"))

        // 菜单栏：几种用量和花费下的样子
        let samples: [(Double?, Double?)] = [(nil, nil), (0, 0), (35, 103.8), (63, 9.42), (88, 1234)]
        let strip = BackgroundView(frame: NSRect(x: 0, y: 0, width: CGFloat(samples.count) * 128 + 8, height: 24))
        strip.color = name == "light" ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.16, alpha: 1)
        for (i, sample) in samples.enumerated() {
            let (p, dollars) = sample
            let title = (p.map(percentText) ?? "--") + (dollars.map { " · " + moneyText($0) } ?? "")
            let button = NSButton(title: title,
                                  image: ringImage(percent: p, color: p.map(levelColor) ?? .secondaryLabelColor),
                                  target: nil, action: nil)
            button.isBordered = false
            button.imagePosition = .imageLeading
            button.alignment = .left
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
            button.frame = NSRect(x: 8 + CGFloat(i) * 128, y: 2, width: 124, height: 20)
            strip.addSubview(button)
        }
        savePNG(strip, appearance: appearance, to: dir.appendingPathComponent("menubar-\(name).png"))

        // 窗口用量面板：最窄、默认、宽（两列）三种宽度（全部内容打开、展开「今天已关闭」），全部关掉，折叠成一行
        let variants: [(String, CGFloat, CardOptions, Bool, Bool)] = [
            ("panel-narrow", PanelGeometry.minWidth, CardOptions(), false, true),
            ("panel-default", panelWidth, CardOptions(), false, true),
            ("panel-wide", 720, CardOptions(), false, true),
            ("panel-basic", panelWidth, CardOptions(status: false, rate: false, tokenMix: false, subagents: false, efficiency: false), false, false),
            ("panel-collapsed", panelWidth, CardOptions(), true, false),
        ]
        for (file, width, options, collapsed, closedExpanded) in variants {
            let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            let height = content.apply(windows, options: options, collapsed: collapsed, closedExpanded: closedExpanded, now: now)
            content.setFrameSize(NSSize(width: width, height: height))
            content.layoutSubtreeIfNeeded()
            let background = BackgroundView(frame: content.frame)
            background.color = .windowBackgroundColor
            background.addSubview(content)
            savePNG(background, appearance: appearance, to: dir.appendingPathComponent("\(file)-\(name).png"))
        }

        // 引擎回填期间金额怎么显示（2026-11-06，删旧代码第 4 步 a–c）
        renderCostStates(to: dir, appearance: appearance, name: name, now: now)
        // 跨天和共用会话（2026-11-06）：示例数据里第 2 张卡片前一天就打开了，第 4、5 张同时开着、用同一个会话；
        // 「今天已关闭」展开，第 1 个跨天。默认宽度和最窄各一张
        let labeled = live ? windows : sampleWindowSnapshotWithLabels(now: now)
        for (file, width) in [("panel-labels", panelWidth), ("panel-labels-narrow", PanelGeometry.minWidth)] {
            let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            let height = content.apply(labeled, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
            content.setFrameSize(NSSize(width: width, height: height))
            content.layoutSubtreeIfNeeded()
            let background = BackgroundView(frame: content.frame)
            background.color = .windowBackgroundColor
            background.addSubview(content)
            savePNG(background, appearance: appearance, to: dir.appendingPathComponent("\(file)-\(name).png"))
        }
        // 鼠标提示画不进图里：写成文字，一起看
        if name == "light" {
            var others: [String: WindowRow] = [:]
            for row in labeled.open + labeled.closed { others[row.window.id] = row }
            let tips = (labeled.open.map { ("卡片", $0) } + labeled.closed.map { ("今天已关闭", $0) }).map { kind, row in
                "【\(kind)】\(row.title)\n" + windowTooltip(row, now: now, clickable: kind == "卡片", others: others)
            }
            try? (tips.joined(separator: "\n\n") + "\n").write(to: dir.appendingPathComponent("panel-labels-tooltips.txt"),
                                                                atomically: true, encoding: .utf8)
        }
    }
    print("预览图已输出到 \(dir.path)")
}

/// 预览图：引擎回填期间的几种情况，每种一张图，从上到下是菜单栏、下拉菜单的金额那一段、窗口用量面板（示例数据）。
@MainActor
func renderCostStates(to dir: URL, appearance: NSAppearance, name: String, now: Date) {
    let calendar = Calendar.current
    let identity = CostCacheIdentity.current
    let earlierToday = max(calendar.startOfDay(for: now), now.addingTimeInterval(-2 * 3600))
    let yesterday = (calendar.date(byAdding: .day, value: -1, to: now) ?? now).addingTimeInterval(-3600)
    let fresh = sampleCostSummary(now: now)
    // 今天早些时候存的那一份：今天的金额比现在少一点（之后又有了新回复）
    var earlier = sampleCostSummary(now: earlierToday)
    let last = earlier.days.count - 1
    earlier.days[last].replyCost = CostParts(input: earlier.days[last].replyCost.input * 0.9,
                                             output: earlier.days[last].replyCost.output * 0.9,
                                             cacheRead: earlier.days[last].replyCost.cacheRead * 0.9,
                                             cacheWrite: earlier.days[last].replyCost.cacheWrite * 0.9)
    earlier.days[last].replies = max(0, earlier.days[last].replies - 12)
    let todayCache = CostCache(summary: earlier, identity: identity, timeZone: .current, now: earlierToday)
    let oldCache = CostCache(summary: sampleCostSummary(now: yesterday), identity: identity, timeZone: .current, now: yesterday)
    let windows = sampleWindowSnapshot(now: now)
    var notReady = windows          // 回填期间：每个窗口的用量没算，“今天已关闭”也没有
    notReady.costsReady = false
    notReady.closed = []
    let reason = "库结构版本 9 比这个程序支持的 8 新（是更新的版本建的），不打开、也不改它"
    let states: [(String, CostDisplay, WindowSnapshot, PanelCostNotice?)] = [
        ("1-全新安装-读取中", .pending(cache: nil, timedOut: false), notReady, .loading),
        ("2-回填中-用存的摘要", .pending(cache: todayCache, timedOut: false), notReady, .loading),
        ("3-回填完", .fresh(fresh), windows, nil),
        ("4-回填超时", .pending(cache: todayCache, timedOut: true), notReady, .timedOut),
        ("5-回填中-存的是昨天的", .pending(cache: oldCache, timedOut: false), notReady, .loading),
        ("6-引擎打不开库", .unavailable(reason: reason), notReady, .unavailable),
        // 读库出错（2026-11-10 验收 中-1）：面板照旧显示上次读到的数，菜单栏和下拉菜单是 ⚠ 和原因
        ("7-读库出错", .readFailed(reason: "disk I/O error（示例）"), windows, nil),
    ]
    for (file, display, snapshot, notice) in states {
        let ring = ringImage(percent: 63, color: levelColor(63))
        let canvas = costStateCanvas(title: percentText(63) + menuBarCostText(display, now: now), ring: ring,
                                               display: display, snapshot: snapshot, notice: notice, dark: name != "light", now: now)
        savePNG(canvas, appearance: appearance, to: dir.appendingPathComponent("cost-state-\(file)-\(name).png"))
    }
}

/// 一种情况画成一张图：从上到下是菜单栏、下拉菜单的金额那一段、窗口用量面板。--render（示例数据）和测试副本的实机截图
/// （--test-snapshots，按当时的真实状态）共用（2026-11-07 从 renderCostStates 里提出来，画法没变）
@MainActor
func costStateCanvas(title: String, ring: NSImage, display: CostDisplay, snapshot: WindowSnapshot, notice: PanelCostNotice?,
                     dark: Bool, now: Date) -> NSView {
    // 菜单栏：圆环 + 百分比 + 金额那一段
    let button = NSButton(title: title, image: ring, target: nil, action: nil)
    button.isBordered = false
    button.imagePosition = .imageLeading
    button.alignment = .left
    button.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
    button.frame = NSRect(x: 8, y: 2, width: 200, height: 20)
    let bar = BackgroundView(frame: NSRect(x: 0, y: 0, width: 216, height: 24))
    bar.color = dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)
    bar.addSubview(button)

    // 下拉菜单的金额那一段
    let rows: [NSView]
    switch display {
    case .fresh(let summary):
        rows = costSectionRows(summary, now: now, refreshEvery: intervalText(seconds: defaultCostIntervalSeconds))
    case .pending(let cache, let timedOut):
        rows = pendingCostSectionRows(cache: cache, timedOut: timedOut, now: now)
    case .unavailable(let why):
        rows = unavailableCostSectionRows(reason: why)
    case .readFailed(let why):
        rows = readFailedCostSectionRows(reason: why)
    }
    let menuPart = stackPanel(rows)

    // 窗口用量面板
    let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 400))
    content.costNotice = notice
    let height = content.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    content.setFrameSize(NSSize(width: panelWidth, height: height))
    content.layoutSubtreeIfNeeded()
    let panelPart = BackgroundView(frame: content.frame)
    panelPart.color = .windowBackgroundColor
    panelPart.addSubview(content)

    // 拼成一张：上下各隔 12pt
    let parts: [NSView] = [bar, menuPart, panelPart]
    let width = (parts.map(\.frame.width).max() ?? menuWidth) + 24
    let total = parts.reduce(CGFloat(12)) { $0 + $1.frame.height + 12 }
    let canvas = BackgroundView(frame: NSRect(x: 0, y: 0, width: width, height: total))
    canvas.color = dark ? NSColor(white: 0.08, alpha: 1) : NSColor(white: 0.86, alpha: 1)
    var y = total - 12
    for part in parts {
        y -= part.frame.height
        part.frame.origin = NSPoint(x: 12, y: y)
        canvas.addSubview(part)
        y -= 12
    }

    return canvas
}

/// 把几行竖着排成一块面板（只用于预览图）
@MainActor
func stackPanel(_ rows: [NSView]) -> NSView {
    let height = rows.reduce(CGFloat(12)) { $0 + $1.frame.height }
    let panel = BackgroundView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: height))
    var y = height - 6
    for row in rows {
        y -= row.frame.height
        row.frame.origin = NSPoint(x: 0, y: y)
        panel.addSubview(row)
    }
    return panel
}

/// 预览图里代替菜单分隔线
final class SeparatorView: NSView {
    init() { super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 11)) }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 14, y: 5, width: menuWidth - 28, height: 1).fill()
    }
}

/// 预览图用的示例花费
func sampleCostSummary(now: Date) -> CostSummary {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    let totals: [Double] = [0, 12.4, 38.9, 0, 5.2, 1.19, 103.8]
    var days: [DayCost] = []
    for (i, v) in totals.enumerated() {
        var d = DayCost(day: calendar.date(byAdding: .day, value: i - 6, to: today) ?? today)
        d.replyCost = CostParts(input: v * 0.0001, output: v * 0.25, cacheRead: v * 0.46, cacheWrite: v * 0.2699)
        d.background = v * 0.02
        d.replyTokens = TokenCounts(input: Int(v * 9), output: Int(v * 12_000),
                                    cacheRead: Int(v * 1_230_000), cacheWrite: Int(v * 34_000))
        d.backgroundTokens = TokenCounts(cacheRead: Int(v * 60_000))
        d.replies = Int(v * 5.4)
        if v > 0 { d.byModel = ["claude-opus-5-5": v * 0.997, "claude-haiku-5-5": v * 0.003] }
        days.append(d)
    }
    return CostSummary(days: days, excluded: ["deepseek-v4-flash": 6, "deepseek-v4-pro": 4], unpriced: [:],
                       ledgers: [], lastActivity: now, computedAt: now)
}

// MARK: - 入口

@main
struct ClaudeUsageBarApp {
    @MainActor static func main() {
        TestCopy.requireSeparateHome()   // 测试副本没用单独的主目录启动时直接退出；正式版什么都不做
        let args = CommandLine.arguments
        if args.contains("--dump") { printUsageOnce(); return }
        // 旧的读文件代码 2026-11-07 删掉了：--legacy 明确报错退出，不悄悄改走引擎（还在用它的脚本会变成引擎对引擎、永远“一致”）
        if args.contains("--legacy") {
            FileHandle.standardError.write("--legacy 已经去掉了：旧的读文件代码 2026-11-07 删掉了，金额只由引擎算。\n".data(using: .utf8)!)
            exit(2)
        }
        // 测试用：--projects <文件夹> 只读这个会话文件夹（如 ~/.claude/projects 的快照），不读默认位置。只给命令行用
        let projectRoots: [URL] = {
            guard let i = args.firstIndex(of: "--projects"), i + 1 < args.count else { return CostTracker.defaultRoots() }
            return [URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath, isDirectory: true)]
        }()
        // 测试用（2026-11-07）：--now <ISO 8601 的时刻> 让 --dump-cost 按这个时刻算（哪 7 天、哪些账本），金额回归基准用；只给命令行。
        // 带 --now 时引擎不做 90 天的清理（清理按真实的日期算）
        var fixedNow: Date?
        if let i = args.firstIndex(of: "--now") {
            guard i + 1 < args.count, let date = ISO8601DateFormatter().date(from: args[i + 1]) else {
                FileHandle.standardError.write("--now 后面要跟 ISO 8601 的时刻，比如 2026-11-06T23:59:00Z\n".data(using: .utf8)!)
                exit(2)
            }
            fixedNow = date
        }
        // 命令行用引擎：临时库，从头读一遍（正常优先级）再算，算完删掉
        var engineDir: URL?
        func cliTracker() -> CostTracker {
            guard let made = makeTemporaryEngineTracker(roots: projectRoots, keepsAllDetails: fixedNow != nil) else {
                FileHandle.standardError.write("引擎打不开（临时库）\n".data(using: .utf8)!)
                exit(1)
            }
            engineDir = made.directory
            return made.tracker
        }
        defer { if let engineDir { try? FileManager.default.removeItem(at: engineDir) } }
        // 详情窗口的数字（history-ui 第 3 步）：--dump-detail <会话 ID>（只读，临时库从头读一遍）。默认只打数字和 ID，
        // 加 --titles 才打标题和第一条 prompt。① 那一节和 tecli report 第一节同一个写法
        if let i = args.firstIndex(of: "--dump-detail") {
            guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                FileHandle.standardError.write("--dump-detail 后面要跟会话 ID\n".data(using: .utf8)!)
                exit(2)
            }
            let dir = cliEngineDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            guard let engine = try? makeCostEngine(roots: projectRoots, databaseURL: dir.appendingPathComponent("efficiency.sqlite"),
                                                   foreground: true) else {
                cliFail("引擎打不开（临时库）", removing: dir)
            }
            engine.backfillSync()
            engine.refreshSync()
            guard let data = DetailLoader.load(engine: engine, target: .session(args[i + 1]), scope: nil) else {
                cliFail("找不到会话 \(args[i + 1])", removing: dir)
            }
            print(detailDumpText(data, titles: args.contains("--titles")))
            return
        }
        // 跨会话模式的数字（2026-11-08 第 5 阶段）：--dump-cross-session（只读，临时库从头读一遍）。读完以后在同一个库上新开一个引擎
        // （缓存是空的）取一次（冷），再取一次（热），各量用时：验收“30 天汇总在 1 秒内打开”。最后再新开一个引擎量原来的做法
        // （冷缓存时把库里全部会话分析一遍）要多久。
        // 加 --db <库的副本>：直接在这个库上量，不读会话文件（2026-11-09 第 5 步评审中 1：临时库只读得到 ~/.claude/projects 里还在的会话，
        // 库里 30–90 天前的部分量不到）。不能是 App 自己的库（先 sqlite3 -readonly <库> ".backup <副本>"）；会在副本上建缺的表
        if args.contains("--dump-cross-session") {
            func measure(cleanup: URL? = nil, _ make: () -> TokenEfficiencyEngine?) {
                guard let cold = make() else { cliFail("引擎打不开", removing: cleanup) }
                let t0 = Date()
                _ = CrossSessionReport.build(engine: cold, project: nil)
                let coldSeconds = Date().timeIntervalSince(t0)
                let report = CrossSessionReport.build(engine: cold, project: nil)
                print(crossSessionDumpText(report))
                let all = make()
                let t1 = Date()
                _ = all?.suspicionBaseline()
                print(String(format: "冷（新引擎、缓存空）%.3f 秒，热 %.3f 秒；原来的做法（冷缓存时全部会话都分析）%.3f 秒",
                             coldSeconds, report.loadSeconds, Date().timeIntervalSince(t1)))
            }
            if let i = args.firstIndex(of: "--db") {
                guard i + 1 < args.count else {
                    FileHandle.standardError.write("--db 后面要写库的路径\n".data(using: .utf8)!)
                    exit(1)
                }
                let url = URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath).resolvingSymlinksInPath()
                let own = [costEngineDatabaseURL(), costEngineDatabaseURL(environment: [:], bundleID: AppIdentity.officialBundleID)]
                    .map { $0.resolvingSymlinksInPath() }
                if let why = crossSessionDBRefusal(url, own: own) {
                    FileHandle.standardError.write((why + "\n").data(using: .utf8)!)
                    exit(1)
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    FileHandle.standardError.write("--db 给的文件不存在：先 sqlite3 -readonly <库> \".backup <副本>\"，再给副本\n".data(using: .utf8)!)
                    exit(1)
                }
                // 只收现在这个结构版本的副本（2026-11-10 验收复查：数据文件夹以外的旧版本库、硬链接照样会被原地迁移，
                // 比如 backups 里结构 7 的备份；打开之前只读地看一眼版本，不对就不开）
                let version = databaseSchemaVersion(url)
                guard version == String(TokenEfficiencyEngine.schemaVersion) else {
                    FileHandle.standardError.write(("--db 的库结构版本是 \(version ?? "读不出来")：这一版只收结构版本 "
                        + "\(TokenEfficiencyEngine.schemaVersion) 的副本（别的版本会被原地迁移，或者打不开）\n").data(using: .utf8)!)
                    exit(1)
                }
                measure { try? makeCostEngine(roots: [], databaseURL: url, foreground: true) }
                return
            }
            let dir = cliEngineDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let db = dir.appendingPathComponent("efficiency.sqlite")
            do {
                guard let engine = try? makeCostEngine(roots: projectRoots, databaseURL: db, foreground: true) else {
                    cliFail("引擎打不开（临时库）", removing: dir)
                }
                engine.backfillSync()
                engine.refreshSync()
            }
            measure(cleanup: dir) { try? makeCostEngine(roots: projectRoots, databaseURL: db, foreground: true) }
            return
        }
        // 会话历史的数字（history-ui 第 5 步）：--dump-history（只读，临时库从头读一遍；windows.json 只读，导入临时库）。
        // 默认只打数字和 ID，加 --titles 才打标题。最后一行核对今天的窗口：会话历史的金额和卡片（同一时刻）逐个相同
        if args.contains("--dump-history") {
            let dir = cliEngineDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            guard let engine = try? makeCostEngine(roots: projectRoots, databaseURL: dir.appendingPathComponent("efficiency.sqlite"),
                                                   foreground: true) else {
                cliFail("引擎打不开（临时库）", removing: dir)
            }
            engine.backfillSync()
            engine.refreshSync()
            let tracker = CostTracker(engine: engine)
            tracker.markEngineReady()
            let now = Date()
            let monitor = WindowMonitor(tracker: tracker, store: WindowStore(fileURL: WindowStore.defaultFileURL(), readOnly: true),
                                        history: WindowHistoryRecorder(engine: engine))
            let snapshot = monitor.refreshNow(now: now)       // 先导入 windows.json 里的窗口（只进临时库），再算卡片
            _ = engine.refreshSync()                          // 等记录窗口的异步写库做完（同一个队列）
            let data = HistoryLoader.load(engine: engine, tracker: tracker, range: .week, now: now)
            print(historyDumpText(data, snapshot: snapshot, titles: args.contains("--titles")))
            return
        }
        // 写出详情窗口自检用的假会话（只有编的内容），给 tecli 和 --dump-detail 逐项对数字用：--write-detail-fixture <文件夹>
        if let i = args.firstIndex(of: "--write-detail-fixture"), i + 1 < args.count {
            let projects = URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath).appendingPathComponent("projects")
            if let why = detailFixtureRefusal(projects, realRoots: CostTracker.defaultRoots()) {
                FileHandle.standardError.write((why + "\n").data(using: .utf8)!)
                exit(2)
            }
            let base = Date().timeIntervalSince1970 - 3 * 3600
            do {
                try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
                let first = try writeDetailFixtureSession(projects: projects, start: base)
                try writeDetailFixtureSubagent(projects: projects, start: base + 30)
                let second = try writeDetailFixtureSecondSession(projects: projects, start: base + 1800)
                print("写好了：\(projects.path)\n会话 \(first)\n会话 \(second)")
            } catch {
                FileHandle.standardError.write("写不出来：\(error)\n".data(using: .utf8)!)
                exit(1)
            }
            return
        }
        if args.contains("--dump-cost") {
            guard let summary = cliTracker().refreshNow(now: fixedNow ?? Date()) else { cliFail("读库出错，金额读不出来", removing: engineDir) }
            print(costReport(summary))
            return
        }
        // 对账用：合并好的每条回复和每行账本（只有 ID 和数字）
        if args.contains("--dump-replies") { print(repliesReport(cliTracker())); return }
        if args.contains("--dump-windows") {
            // 用应用记下的窗口历史（只读，不改它），这样 /clear 前的会话和今天关掉的窗口也在
            guard let made = makeTemporaryEngineTracker(roots: projectRoots, keepsAllDetails: fixedNow != nil) else {
                FileHandle.standardError.write("引擎打不开（临时库）\n".data(using: .utf8)!)
                exit(1)
            }
            engineDir = made.directory
            let tracker = made.tracker
            // windows.json 里的窗口也导入临时库（只进临时库）：第五行“效率那一行”按“算给后打开的窗口”分时要用库里的窗口
            // （停顿点 4 的评审指出：原来临时库里没有窗口，第五行从不走这条路）。前四行只看 windows.json 和回复，不受影响
            let monitor = WindowMonitor(tracker: tracker,
                                        store: WindowStore(fileURL: WindowStore.defaultFileURL(), readOnly: true),
                                        history: WindowHistoryRecorder(engine: made.engine))
            let snapshot = monitor.refreshNow()
            _ = made.engine.refreshSync()                     // 等记录窗口的异步写库做完（同一个队列）
            print(windowsReport(snapshot, titles: args.contains("--titles")))
            // 核对（2026-11-06）：同一条回复没有算进两个窗口，每天各窗口加起来不超过那天的总额
            let queries = (snapshot.open + snapshot.closed).map(\.window.query)
            print("\n" + windowAttributionText(tracker.windowAttributionCheck(queries, now: snapshot.computedAt)))
            // 第五行（2026-11-07，history-ui 第 6 步）：卡片上效率那一行的缓存与重算（开着的窗口）
            print(efficiencyCacheCheckText(efficiencyCacheCheck(engine: made.engine, queries: efficiencyQueries(snapshot.open))))
            return
        }
        if args.contains("--selftest") {
            _ = NSApplication.shared                // 卡片排版那组要用 AppKit
            // 各组都跑完再汇总：前一组失败，后面的照样跑
            // 2026-11-07 删旧的读文件代码以前，窗口统计和窗口金额不重复两组在旧代码上也各跑一遍、逐项比较两边；现在只剩引擎
            print("【窗口统计】")
            let windowsOK = runWindowSelfTest().ok
            // 窗口金额不重复（2026-11-06）：共用同一个会话的几个窗口，每条回复只算进它发生时开着的那个窗口
            print("\n【窗口金额不重复】")
            let attributionOK = runWindowAttributionSelfTest()
            print(attributionOK ? "窗口金额不重复全部通过" : "窗口金额不重复有失败")
            print("\n【面板位置和大小】")
            let geometryOK = runPanelGeometrySelfTest()
            print("\n【卡片排版】")
            let layoutOK = runPanelLayoutSelfTest()
            print("\n【测试副本】")
            let testCopyOK = runTestCopySelfTest()
            print("\n【引擎的库位置】")
            let dbOK = runEngineDatabaseSelfTest()
            print("\n【窗口层级】")
            let levelOK = runPanelLevelSelfTest()
            print("\n【外观设置】")
            let appearanceOK = runPanelAppearanceSelfTest()
            print("\n【标题栏、外观和右键菜单】")
            let chromeOK = runPanelChromeSelfTest()
            print("\n【设置窗口】")
            let settingsOK = runSettingsWindowSelfTest()
            print("\n【会话历史记录】")
            let historyOK = runWindowHistorySelfTest()
            print("\n【卡片上的累计和共用会话】")
            let cardLabelsOK = runCardLabelsSelfTest()
            print("\n【回填期间的金额显示】")
            let costCacheOK = runCostCacheSelfTest()
            // 金额回归基准（2026-11-07）：打过码的真实记录，--dump-cost 和删旧代码之前存的标准答案逐字相同
            print("\n【金额回归基准】")
            let goldenOK = runGoldenCostSelfTest()
            // 窗口金额的缓存（2026-11-07，分支 panel-idle-cpu）：放在最后，前面各组的输出和以前逐行相同
            print("\n【窗口金额的缓存】")
            let windowCacheOK = runWindowCacheSelfTest()
            // 测试用的刷新间隔参数（2026-11-07）：也放在最后
            print("\n【测试用的刷新间隔参数】")
            let refreshOverrideOK = runPanelRefreshOverrideSelfTest()
            // 详情窗口（2026-11-07，分支 history-ui 第 3 步）：假会话进临时库，窗口里的数字和引擎逐项相同
            print("\n【详情窗口】")
            let detailOK = runDetailWindowSelfTest()
            // 会话历史窗口（history-ui 第 5 步）：按天分组、金额和卡片同一个函数、筛选
            print("\n【会话历史窗口】")
            let historyWindowOK = runHistoryWindowSelfTest()
            // 效率那一行（history-ui 第 6 步）：卡片排版开关、三种显示大小，缓存（照「窗口金额的缓存」），和详情窗口 ① 一样
            print("\n【效率那一行】")
            let efficiencyOK = runEfficiencySelfTest()
            // 生成摘要（history-ui 第 7 步）：截断规则、假的 claude（参数、超时、取消、坏的回答）、存库和显示、两处排除
            print("\n【生成摘要】")
            let summaryOK = runSummarySelfTest()
            // 金额的增量重取（2026-11-08，开发笔记 2.10）：只重取有变化的会话，和整个重取逐条相同
            print("\n【金额的增量重取】")
            let incrementalOK = runIncrementalLoadSelfTest()
            // 评审（第 4 阶段，2026-11-08 分支 llm-review）：输入包、回答的核对、详情窗口里的流程（假的 claude）
            print("\n【评审】")
            let reviewOK = runReviewSelfTest()
            // 跨会话模式（第 5 阶段，2026-11-08 分支 cross-session）：报告的计数和合并、按项目筛、跨会话模式的入口
            print("\n【跨会话】")
            let crossOK = runCrossSessionSelfTest()
            // 副本不碰正式版的文件（2026-11-10 验收）：windows.json、摘要的运行目录各用各的；读不出来的 windows.json 改名留着
            print("\n【副本不碰正式版的文件】")
            let copyFilesOK = runCopyFilesSelfTest()
            // 命令行出错和误用（2026-11-10 验收）：出错退出不留临时库、--db 和 --write-detail-fixture 的防护、--dump-windows 默认不打标题
            print("\n【命令行出错和误用】")
            let cliOK = runCLIGuardSelfTest()
            // 读库出错时的金额（2026-11-10 验收 中-1）：显示 ⚠ 和原因、不显示 $0、不存摘要；内存里原来的数留着；改回来就恢复
            print("\n【读库出错时的金额】")
            let readErrorOK = runReadErrorSelfTest()
            // 令牌自动续期（2026-12-17，分支 auto-renew-token）：间隔、两步的先后、假的 claude、记录和提示
            print("\n【令牌自动续期】")
            let renewalOK = runTokenRenewalSelfTest()
            let ok = windowsOK && geometryOK && layoutOK && testCopyOK && dbOK && levelOK && appearanceOK && chromeOK && settingsOK
                && historyOK && attributionOK && cardLabelsOK && costCacheOK && goldenOK && windowCacheOK
                && refreshOverrideOK && detailOK && historyWindowOK && efficiencyOK && summaryOK && incrementalOK && reviewOK && crossOK
                && copyFilesOK && cliOK && readErrorOK && renewalOK
            print(ok ? "\n自检全部通过" : "\n自检有失败")
            exit(ok ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count { renderPreviews(to: args[i + 1]); return }
        if args.contains("--enable-login-item") { setLaunchAtLogin(true); return }

        let app = NSApplication.shared
        // 已经在运行就不再开第二个
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            return
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
