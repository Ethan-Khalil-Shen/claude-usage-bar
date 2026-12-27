// Panel.swift：窗口用量面板 —— 屏幕角落的半透明浮动面板。每个正在运行的 Claude Code 窗口一张卡片，
// 新开一个 claude 自动多一张；退出后收进底部的「今天已关闭」。面板按设置里的「面板刷新间隔」刷新（默认 20 秒）。
// 标题栏右边 ⚙ 打开设置窗口（SettingsWindow.swift）、▾ 折叠 / 展开；右键面板弹出常用操作。
// 卡片上的状态、花费速度和小曲线、token 构成、子代理花费可以在设置的「外观」页分别开关。
// 拖标题栏移动，拖四边和四角调整大小；宽到能放两张卡片时自动分列。位置和大小怎么算见 PanelGeometry.swift。
// 「面板显示大小」整体缩放面板内容（PanelMetrics）：这里的尺寸和字号都按标准档写，排版时再换算。
// 外观（深浅色、标题、背景透明度、圆角、曲线颜色）见 PanelAppearance.swift。
// 数据见 Windows.swift（哪些窗口开着）和 Cost.swift 末尾（每个窗口花了多少）。

import AppKit
import TokenEfficiencyCore
import QuartzCore

// MARK: - 设置和尺寸

/// 卡片上可以单独开关的几项（存在 UserDefaults，默认全开）
struct CardOptions: Equatable {
    var status = true           // 状态点和状态文字；点卡片切到对应终端
    var rate = true             // 花费速度 + 最近 30 分钟小曲线
    var tokenMix = true         // token 构成
    var subagents = true        // 子代理花费
    var efficiency = true       // 效率那一行：有效率、迷你堆叠条、可疑轮次；点这一行打开详情窗口 ①（2026-11-07，history-ui 第 6 步）

    static func load() -> CardOptions {
        let d = UserDefaults.standard
        func flag(_ key: String) -> Bool { d.object(forKey: key) as? Bool ?? true }
        return CardOptions(status: flag("panelShowStatus"), rate: flag("panelShowRate"),
                           tokenMix: flag("panelShowTokenMix"), subagents: flag("panelShowSubagents"),
                           efficiency: flag("panelShowEfficiency"))
    }

    func save() {
        let d = UserDefaults.standard
        d.set(status, forKey: "panelShowStatus")
        d.set(rate, forKey: "panelShowRate")
        d.set(tokenMix, forKey: "panelShowTokenMix")
        d.set(subagents, forKey: "panelShowSubagents")
        d.set(efficiency, forKey: "panelShowEfficiency")
    }
}

let panelWidth: CGFloat = PanelGeometry.defaultWidth            // 默认宽度，可以拖动调整
/// 外框圆角的默认值：属于窗口，不随显示大小变；设置「外观」里可以改（0–24pt）
let panelCorner = CGFloat(PanelAppearance.defaultCornerRadius)

/// 面板内容里的几个尺寸（标准档 10、26、38，其他档按比例）
extension PanelMetrics {
    var cardPad: CGFloat { pt(10) }                 // 卡片里的内容离卡片边
    var closedHeaderHeight: CGFloat { pt(26) }      // 「今天已关闭」那一行
    var closedRowHeight: CGFloat { pt(38) }         // 一个关掉的窗口
}

/// 面板里的字：和 makeLabel 一样的系统字体，字号已按显示大小换算（makeLabel 菜单栏也在用，不改它）
func panelFont(_ size: CGFloat, weight: NSFont.Weight = .regular, monospacedDigits: Bool = false) -> NSFont {
    monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
}

// MARK: - 小部件

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class SeparatorLine: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

/// 只能上下滚：拖窄时卡片列表可能比可视区宽（右边暂时被裁掉），不让触控板把它横着滚走
final class VerticalOnlyClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        rect.origin.x = 0
        return rect
    }
}

/// 标题栏右边的按钮（⚙、▾）：平时灰色图标、没有背景；鼠标移上去图标变系统强调色，
/// 加一个强调色 16% 的圆底；按下时圆底 32%。圆的直径等于按钮边长，点击范围仍是整个方块。
/// 面板不会成为活动窗口：按钮要第一下就能点；悬停用「始终跟踪」区域，App 不在前台时也会亮。
/// 不写死颜色：灰色和强调色都是系统颜色，每次画的时候按当前的深浅色和强调色取
final class PanelButton: NSButton {
    private var trackingArea: NSTrackingArea?
    /// 鼠标在按钮上：图标变强调色、画圆底
    fileprivate(set) var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            contentTintColor = hovering ? .controlAccentColor : .secondaryLabelColor
            needsDisplay = true
        }
    }
    /// 图标字号 = 按钮边长 × 0.55 取整：22pt → 12、20pt → 11、18pt → 10
    private(set) var iconPointSize: CGFloat = 0

    static func iconPointSize(forButtonSize size: CGFloat) -> CGFloat { (size * 0.55).rounded() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// NSButton 默认走图层绘制（不调用 draw），自己画的圆底就不会出现；改回用 draw 画
    override var wantsUpdateLayer: Bool { false }

    /// 按按钮边长设图标大小，semibold
    func applyIconSize(forButtonSize size: CGFloat) {
        iconPointSize = Self.iconPointSize(forButtonSize: size)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: iconPointSize, weight: .semibold)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { hovering = false }
    }

    /// 按鼠标现在的位置重新判断悬停。菜单弹出期间、按钮跟着面板动画挪开、面板被隐藏时，可能收不到「鼠标离开」，
    /// 不重新判断的话强调色会留在按钮上
    func refreshHover() {
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else {
            hovering = false
            return
        }
        hovering = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.32 : 0.16).setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        super.draw(dirtyRect)
    }
}

@MainActor
func panelButton(_ symbol: String, _ tip: String) -> PanelButton {
    let button = PanelButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
    button.applyIconSize(forButtonSize: 22)
    button.imagePosition = .imageOnly
    button.isBordered = false
    (button.cell as? NSButtonCell)?.highlightsBy = []      // 按下的样子自己画（圆底 32%），不要系统再改图标
    button.contentTintColor = .secondaryLabelColor
    button.toolTip = tip
    button.setAccessibilityLabel(tip)
    return button
}

/// 标签刚好放得下文字的宽度。intrinsicContentSize 不含文字框左右各 2pt 的内边距，按它排会被截成「Claude…」
@MainActor
func fittingWidth(_ label: NSTextField) -> CGFloat {
    ceil(label.cell?.cellSize.width ?? label.intrinsicContentSize.width + 4) + 1
}

func statusColor(_ kind: WindowStatusKind) -> NSColor {
    switch kind {
    case .working: return .systemGreen
    case .waiting: return .systemOrange
    case .shell: return .systemBlue
    case .idle, .other: return .tertiaryLabelColor
    }
}

/// 状态点：静止的实心圆，颜色表示状态
final class StatusDot: NSView {
    var color: NSColor = .tertiaryLabelColor { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// 最近 30 分钟每分钟的花费，一分钟一根柱子（最右边是当前这一分钟）。所有卡片用同一个满格，可以直接比高低
final class SparklineView: NSView {
    var values: [Double] = [] { didSet { if values != oldValue { needsDisplay = true } } }
    var scale: Double = 1 { didSet { if scale != oldValue { needsDisplay = true } } }
    /// 柱子的颜色（设置「外观」的曲线颜色）；默认和下拉菜单里的柱条一样，深浅色各一档
    var barColor: NSColor = costBarColor { didSet { if barColor != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        guard !values.isEmpty else { return }
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()      // 基线
        let gap: CGFloat = 1.5
        let count = CGFloat(values.count)
        let barWidth = max(1, (bounds.width - gap * (count - 1)) / count)
        for (i, value) in values.enumerated() where value > 0 {
            let x = (barWidth + gap) * CGFloat(i)
            let height = max(3, bounds.height * CGFloat(min(value / max(scale, 0.000_001), 1)))
            barColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: barWidth, height: height),
                         xRadius: min(1.5, barWidth / 2), yRadius: 1.5).fill()
        }
    }
}

// MARK: - 卡片

/// 一个窗口的卡片：状态点 + 标题 + 美元；文件夹 · tokens + 状态；以及可选的速度曲线、token 构成、子代理、效率那一行。
/// 「填内容」和「按宽度排版」分开：拖动调整大小时只重算横向坐标，不改文字、不量字宽
final class WindowCardView: NSView {
    var onClick: (() -> Void)?
    /// 点了效率那一行（打开详情窗口 ①）；点卡片其他地方照旧是 onClick（切到终端）
    var onEfficiencyClick: (() -> Void)?
    /// 显示大小。卡片建好后不再改：换档时整张卡片重建
    let metrics: PanelMetrics
    fileprivate let dot = StatusDot()
    fileprivate let titleLabel: NSTextField
    fileprivate let costLabel: NSTextField
    fileprivate let detailLabel: NSTextField
    fileprivate let statusLabel: NSTextField
    fileprivate let spark = SparklineView()
    fileprivate let rateLabel: NSTextField
    fileprivate let mixLabel: NSTextField
    fileprivate let agentLabel: NSTextField
    /// 跨天的卡片（2026-11-06）：第二行下面多一行“跨 N 天 · 其中今天 $X”（第一行只放标题和金额）
    fileprivate let todayLabel: NSTextField
    /// 和另一个窗口共用会话、开着的时间又重叠（做法 A）：灰色的次要文字（橙色留给“等你操作”）
    fileprivate let sharedLabel: NSTextField
    /// 效率那一行（2026-11-07）：“有效率 62%”、迷你堆叠条（有效 / 浪费 / 上下文携带）、“⚠ 2”（可疑轮次，有才显示）
    fileprivate let efficiencyLabel: NSTextField
    fileprivate let efficiencyBar = EfficiencyBarView()
    fileprivate let suspiciousLabel: NSTextField
    private var clickable = false
    private var efficiencyClickable = false
    /// 效率那一行的位置（标准档的数，排版时换算）；没有这一行是 nil
    private var efficiencyY: CGFloat?
    private var efficiencyLabelWidth: CGFloat = 0
    private var suspiciousWidth: CGFloat = 0
    // 填内容时算好、排版时用：金额和状态文字的宽度，各行的纵向位置（标准档的数，排版时换算）
    private var costWidth: CGFloat = 0
    private var statusWidth: CGFloat = 0
    private var todayY: CGFloat?
    private var sharedY: CGFloat?
    private var showsStatus = false
    private var rateY: CGFloat?
    private var mixY: CGFloat?
    private var agentY: CGFloat?
    private static let topY: CGFloat = 8
    private static let detailY: CGFloat = 30
    private static let rateWidth: CGFloat = 88

    /// 内容离卡片边、标题和金额之间这两个距离（自检也用）
    fileprivate var pad: CGFloat { metrics.cardPad }
    fileprivate var partGap: CGFloat { metrics.pt(8) }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(metrics: PanelMetrics) {
        self.metrics = metrics
        let m = metrics
        titleLabel = makeLabel("", size: m.fontSize(13), weight: .semibold)
        costLabel = makeLabel("", size: m.fontSize(15), weight: .semibold, monospacedDigits: true)
        detailLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor)
        statusLabel = makeLabel("", size: m.fontSize(11), weight: .medium, color: .secondaryLabelColor)
        rateLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor, monospacedDigits: true)
        mixLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor)
        agentLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor)
        todayLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor, monospacedDigits: true)
        sharedLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor)
        efficiencyLabel = makeLabel("", size: m.fontSize(11), color: .secondaryLabelColor, monospacedDigits: true)
        suspiciousLabel = makeLabel("", size: m.fontSize(11), color: .systemOrange, monospacedDigits: true)
        super.init(frame: NSRect(x: 0, y: 0, width: panelWidth - m.inset * 2, height: 60))
        costLabel.alignment = .right
        statusLabel.alignment = .right
        rateLabel.alignment = .right
        suspiciousLabel.alignment = .right
        for view in [dot, titleLabel, costLabel, detailLabel, statusLabel, spark, rateLabel, mixLabel, agentLabel,
                     todayLabel, sharedLabel, efficiencyLabel, efficiencyBar, suspiciousLabel] as [NSView] {
            addSubview(view)
        }
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 填内容、量好宽度、按当前宽度排好，返回卡片高度（只取决于开了哪几项、跨不跨天、共不共用会话和显示大小，和宽度无关）。
    /// others：面板上其他窗口，提示里说“和哪个窗口共用会话”用。
    /// notice：金额暂时没有（引擎还没回填完、超时、打不开库，2026-11-06）。这时 stats 都是 0（没算），各处写“读取中…”或“—”，不写 0
    /// efficiency：效率那一行的数（2026-11-07）；还没算出来是 .pending
    func update(_ row: WindowRow, options: CardOptions, sparkScale: Double, now: Date,
                others: [String: WindowRow] = [:], notice: PanelCostNotice? = nil,
                efficiency: CardEfficiency = .pending) -> CGFloat {
        let s = row.stats
        let placeholder = notice?.cardText

        // 第一行：状态点 + 标题 + 美元
        let status = options.status ? windowStatus(row.live, now: now) : nil
        clickable = options.status && row.isOpen
        showsStatus = status != nil
        dot.isHidden = status == nil
        if let status { dot.color = statusColor(status.kind) }
        costLabel.stringValue = placeholder ?? moneyText(s.total)
        let costColor: NSColor = placeholder == nil ? .labelColor : .secondaryLabelColor
        if costLabel.textColor != costColor { costLabel.textColor = costColor }   // 不变就不重设
        costWidth = fittingWidth(costLabel)
        titleLabel.stringValue = row.title

        // 第二行：文件夹 · tokens，右边状态
        statusLabel.isHidden = status == nil
        statusWidth = 0
        if let status {
            statusLabel.stringValue = status.text
            statusLabel.textColor = status.kind == .working ? .systemGreen
                : (status.kind == .waiting ? .systemOrange : .secondaryLabelColor)
            statusWidth = fittingWidth(statusLabel)
        }
        detailLabel.stringValue = placeholder == nil ? "\(row.folder) · \(tokenText(s.totalTokens)) tokens" : row.folder
        var y = Self.detailY + 17

        // 跨天（2026-11-06）：金额是从打开到现在的合计，跨了不止一天就在第二行下面多一行“跨 N 天 · 其中今天 $X”
        let span = s.spanDays
        todayLabel.isHidden = span <= 1
        todayY = nil
        if span > 1 {
            todayLabel.stringValue = "跨 \(span) 天 · 其中今天 \(moneyText(s.todayTotal(now: now)))"
            todayY = y
            y += 17
        }
        // 和另一个窗口共用会话、开着的时间又重叠（做法 A）：重叠那段的回复只算给后打开的那个，细节在鼠标提示里
        sharedLabel.isHidden = s.sharings.isEmpty
        sharedY = nil
        if !s.sharings.isEmpty {
            sharedLabel.stringValue = "与另一窗口共用会话"
            sharedY = y
            y += 17
        }

        // 花费速度 + 最近 30 分钟小曲线
        spark.isHidden = !options.rate
        rateLabel.isHidden = !options.rate
        rateY = nil
        if options.rate {
            y += 3
            let rate = s.ratePerMinute
            rateLabel.stringValue = placeholder == nil ? "\(moneyText(rate))/分钟" : "—/分钟"
            rateLabel.textColor = placeholder == nil && rate > 0 ? .secondaryLabelColor : .tertiaryLabelColor
            spark.values = placeholder == nil ? s.perMinute : []
            spark.scale = sparkScale
            rateY = y
            y += 21
        }

        // token 构成
        mixLabel.isHidden = !options.tokenMix
        mixY = nil
        if options.tokenMix {
            let t = s.tokens
            mixLabel.stringValue = placeholder == nil
                ? "输出 \(tokenText(t.output)) · 缓存写 \(tokenText(t.cacheWrite))"
                    + " · 缓存读 \(tokenText(t.cacheRead)) · 输入 \(tokenText(t.input))"
                : "token 构成：\(placeholder ?? "")"
            mixY = y
            y += 17
        }

        // 子代理花费
        agentLabel.isHidden = !options.subagents
        agentY = nil
        if options.subagents {
            if let placeholder {
                agentLabel.stringValue = "子代理：\(placeholder)"
                agentLabel.textColor = .tertiaryLabelColor
            } else if s.subagentCost > 0 {
                let share = s.total > 0 ? Int((s.subagentCost / s.total * 100).rounded()) : 0
                agentLabel.stringValue = "子代理" + (s.subagents > 0 ? " \(s.subagents) 个" : "")
                    + " · \(moneyText(s.subagentCost))（占 \(share)%）· \(tokenText(s.subagentTokens.total)) tokens"
                agentLabel.textColor = .secondaryLabelColor
            } else {
                agentLabel.stringValue = "没有用子代理"
                agentLabel.textColor = .tertiaryLabelColor
            }
            agentY = y
            y += 17
        }

        // 效率那一行（2026-11-07）：有效率、迷你堆叠条、可疑轮次。点这一行打开详情窗口 ①（金额还没有时不能点：引擎还没回填完）
        let showsEfficiency = options.efficiency
        efficiencyLabel.isHidden = !showsEfficiency
        efficiencyBar.isHidden = true
        suspiciousLabel.isHidden = true
        efficiencyY = nil
        efficiencyClickable = false
        suspiciousWidth = 0
        if showsEfficiency {
            efficiencyClickable = placeholder == nil && row.isOpen
            var tip = efficiencyTooltip(efficiency, clickable: efficiencyClickable)
            if let placeholder {
                efficiencyLabel.stringValue = "有效率：\(placeholder)"
                efficiencyLabel.textColor = .tertiaryLabelColor
                tip = "金额还没有算好，有效率也等一下"
            } else {
                switch efficiency {
                case .pending:
                    efficiencyLabel.stringValue = "有效率 …"
                    efficiencyLabel.textColor = .tertiaryLabelColor
                case .none:
                    efficiencyLabel.stringValue = "有效率 —"
                    efficiencyLabel.textColor = .tertiaryLabelColor
                case .value(let e):
                    efficiencyLabel.stringValue = "有效率 \(efficiencyPercentText(e))"
                    efficiencyLabel.textColor = .secondaryLabelColor
                    efficiencyBar.parts = (e.effectiveWeighted, e.wasteWeighted, e.carryWeighted)
                    efficiencyBar.isHidden = false
                    if e.suspiciousEpisodes > 0 {
                        suspiciousLabel.stringValue = "⚠ \(e.suspiciousEpisodes)"
                        suspiciousLabel.isHidden = false
                        suspiciousWidth = fittingWidth(suspiciousLabel)
                    }
                }
            }
            // 有效率那段字按“有效率 100%”的宽度排：几张卡片的堆叠条从同一个位置开始
            if efficiencyLabelWidth == 0 {
                let probe = efficiencyLabel.stringValue
                efficiencyLabel.stringValue = "有效率 100%"
                efficiencyLabelWidth = fittingWidth(efficiencyLabel)
                efficiencyLabel.stringValue = probe
            }
            for v in [efficiencyLabel, efficiencyBar, suspiciousLabel] as [NSView] where v.toolTip != tip { v.toolTip = tip }
            efficiencyY = y
            y += 17
        }
        y += 6

        let tip = windowTooltip(row, now: now, clickable: clickable, others: others, costNote: notice?.note)
        if toolTip != tip { toolTip = tip }         // 不变就不重设，免得正在看的提示被刷新掉
        setAccessibilityRole(clickable ? .button : .group)
        var spokenEfficiency = ""
        if showsEfficiency, placeholder == nil, case .value(let e) = efficiency {
            spokenEfficiency = "，有效率 \(efficiencyPercentText(e))" + (e.suspiciousEpisodes > 0 ? "，可疑 \(e.suspiciousEpisodes) 轮" : "")
        }
        setAccessibilityLabel("\(row.title)，\(placeholder.map { "金额\($0)" } ?? "累计 \(moneyText(s.total))")"
                              + (span > 1 ? "，跨 \(span) 天，其中今天 \(moneyText(s.todayTotal(now: now)))" : "")
                              + (s.sharings.isEmpty ? "" : "，与另一窗口共用会话")
                              + (status.map { "，\($0.text)" } ?? "") + spokenEfficiency)
        layoutParts()
        return metrics.pt(y)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.25
        super.setFrameSize(newSize)
        if widthChanged { layoutParts() }
    }

    /// 按当前宽度排横向坐标：宽度都不小于 0；金额和状态不截断，其余放不下就以「…」结尾（悬停提示里有全文）。
    /// 纵向位置和各处尺寸写的是标准档的数，用 metrics.pt 换算（标准档原样）
    private func layoutParts() {
        let m = metrics
        let width = bounds.width
        let pad = self.pad, gap = partGap
        let inner = max(0, width - pad * 2)
        let top = Self.topY
        var titleX = pad
        if showsStatus {
            dot.frame = NSRect(x: pad, y: m.pt(top + 5), width: m.pt(8), height: m.pt(8))
            titleX += m.pt(14)
        }
        costLabel.frame = NSRect(x: width - pad - costWidth, y: m.pt(top - 1), width: costWidth, height: m.pt(20))
        titleLabel.frame = NSRect(x: titleX, y: m.pt(top), width: max(0, costLabel.frame.minX - gap - titleX), height: m.pt(18))

        var detailRight = width - pad
        if showsStatus {
            statusLabel.frame = NSRect(x: width - pad - statusWidth, y: m.pt(Self.detailY), width: statusWidth, height: m.pt(15))
            detailRight = statusLabel.frame.minX - gap
        }
        detailLabel.frame = NSRect(x: pad, y: m.pt(Self.detailY), width: max(0, detailRight - pad), height: m.pt(15))

        if let y = rateY {
            let rateWidth = m.pt(Self.rateWidth)
            rateLabel.frame = NSRect(x: width - pad - rateWidth, y: m.pt(y + 2), width: rateWidth, height: m.pt(15))
            spark.frame = NSRect(x: pad, y: m.pt(y), width: max(0, rateLabel.frame.minX - m.pt(10) - pad), height: m.pt(18))
        }
        if let y = todayY { todayLabel.frame = NSRect(x: pad, y: m.pt(y), width: inner, height: m.pt(15)) }
        if let y = sharedY { sharedLabel.frame = NSRect(x: pad, y: m.pt(y), width: inner, height: m.pt(15)) }
        if let y = mixY { mixLabel.frame = NSRect(x: pad, y: m.pt(y), width: inner, height: m.pt(15)) }
        if let y = agentY { agentLabel.frame = NSRect(x: pad, y: m.pt(y), width: inner, height: m.pt(15)) }
        if let y = efficiencyY {
            // 左边“有效率 62%”，右边“⚠ 2”（有才显示），中间是堆叠条；放不下时条先变短，字不截断
            let labelWidth = min(efficiencyLabelWidth, inner)
            efficiencyLabel.frame = NSRect(x: pad, y: m.pt(y), width: labelWidth, height: m.pt(15))
            var right = width - pad
            if !suspiciousLabel.isHidden {
                suspiciousLabel.frame = NSRect(x: right - suspiciousWidth, y: m.pt(y), width: suspiciousWidth, height: m.pt(15))
                right = suspiciousLabel.frame.minX - m.pt(6)
            }
            let barX = efficiencyLabel.frame.maxX + m.pt(6)
            efficiencyBar.frame = NSRect(x: barX, y: m.pt(y + 4.5), width: max(0, right - barX), height: m.pt(6))
        }
    }

    /// 效率那一行占的地方（卡片坐标，整行宽）：点在这里面打开详情，不切终端。没有这一行是 nil
    fileprivate var efficiencyRowFrame: NSRect? {
        efficiencyY.map { NSRect(x: 0, y: metrics.pt($0 - 1), width: bounds.width, height: metrics.pt(17)) }
    }

    /// 卡片底色固定，鼠标移上去也不变（尺寸变了、深浅色切换时系统会自己重画）
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        let radius = metrics.pt(8)
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    /// 曲线颜色（设置「外观」）
    var sparkColor: NSColor {
        get { spark.barColor }
        set { spark.barColor = newValue }
    }

    /// 这一下是 ⌃点按（弹面板的菜单），松开时不算点击
    private var menuClick = false

    override func mouseDown(with event: NSEvent) {      // 不拖动面板，等松开再算点击
        menuClick = event.modifierFlags.contains(.control)
        if menuClick { rightMouseDown(with: event) }     // ⌃点按和右键一样：交给面板弹出右键菜单
    }
    override func mouseUp(with event: NSEvent) {
        guard !menuClick else {
            menuClick = false
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        if efficiencyClickable, efficiencyRowFrame?.contains(point) == true {
            onEfficiencyClick?()
            return
        }
        guard clickable else { return }
        onClick?()
    }

    /// 自检用：在卡片坐标的这一点松开鼠标，算点中了什么（效率那一行 / 卡片 / 什么都没有）
    fileprivate func clickTarget(at point: NSPoint) -> String {
        guard bounds.contains(point) else { return "没有" }
        if efficiencyClickable, efficiencyRowFrame?.contains(point) == true { return "效率那一行" }
        return clickable ? "卡片" : "没有"
    }
}

// MARK: - 今天已关闭

final class ClosedHeaderView: NSView {
    var onClick: (() -> Void)?
    /// 显示大小：变了就换字号、重新摆箭头和文字
    var metrics = PanelMetrics.standard { didSet { if metrics != oldValue { applyMetrics() } } }
    private let chevron = NSImageView()
    fileprivate let label = makeLabel("", size: 12, weight: .medium, color: .secondaryLabelColor)

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: panelWidth - PanelGeometry.inset * 2, height: 26))
        chevron.contentTintColor = .secondaryLabelColor
        addSubview(chevron)
        addSubview(label)
        applyMetrics()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 字号、箭头大小和位置按显示大小换算（标准档：箭头 10pt 放在 (4, 7, 12, 12)，文字 12pt）
    private func applyMetrics() {
        let m = metrics
        label.font = panelFont(m.fontSize(12), weight: .medium)
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: m.fontSize(10), weight: .semibold)
        chevron.frame = NSRect(x: m.pt(4), y: m.pt(7), width: m.pt(12), height: m.pt(12))
        layoutLabel()
    }

    private func layoutLabel() {
        let m = metrics
        label.frame = NSRect(x: m.pt(20), y: m.pt(5), width: max(0, bounds.width - m.pt(24)), height: m.pt(16))
    }

    func update(count: Int, total: Double, expanded: Bool) {
        label.stringValue = "今天已关闭 · \(count) 个 · 累计 \(moneyText(total))"
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        toolTip = expanded ? "点击收起" : "点击展开：今天关掉的窗口和它们的最终花费（含 Claude Code 账本补上的后台调用）"
        setAccessibilityLabel(label.stringValue)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutLabel()
    }

    /// 这一下是 ⌃点按（弹面板的菜单），松开时不算点击
    private var menuClick = false

    override func mouseDown(with event: NSEvent) {
        menuClick = event.modifierFlags.contains(.control)
        if menuClick { rightMouseDown(with: event) }     // ⌃点按和右键一样：交给面板弹出右键菜单
    }
    override func mouseUp(with event: NSEvent) {
        guard !menuClick else {
            menuClick = false
            return
        }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

/// 一个关掉的窗口：标题 + 最终花费；文件夹 · 几点关的 · 开了多久
final class ClosedRowView: NSView {
    /// 显示大小。建好后不再改：换档时整行重建
    let metrics: PanelMetrics
    fileprivate let titleLabel: NSTextField
    fileprivate let costLabel: NSTextField
    /// 第二行：文件夹（放不下就截断）+ 关闭时间和开了多久（2026-11-06 起单独一个标签，窄的时候也完整显示）
    fileprivate let detailLabel: NSTextField
    fileprivate let timeLabel: NSTextField
    /// 跨天、共用会话的（2026-11-06）：单独一行“跨 N 天 · 其中今天 $X”，原来那行不变
    fileprivate let noteLabel: NSTextField
    private var costWidth: CGFloat = 0
    private var timeWidth: CGFloat = 0
    private var folderWidth: CGFloat = 0
    private var fullFolder = ""
    /// 这一行要多高：有那一行说明时高一行
    private(set) var preferredHeight: CGFloat

    override var isFlipped: Bool { true }

    init(metrics: PanelMetrics) {
        self.metrics = metrics
        titleLabel = makeLabel("", size: metrics.fontSize(12))
        costLabel = makeLabel("", size: metrics.fontSize(12), weight: .semibold, monospacedDigits: true)
        detailLabel = makeLabel("", size: metrics.fontSize(11), color: .secondaryLabelColor)
        timeLabel = makeLabel("", size: metrics.fontSize(11), color: .secondaryLabelColor, monospacedDigits: true)
        noteLabel = makeLabel("", size: metrics.fontSize(11), color: .secondaryLabelColor, monospacedDigits: true)
        preferredHeight = metrics.closedRowHeight
        super.init(frame: NSRect(x: 0, y: 0, width: panelWidth - metrics.inset * 2, height: metrics.closedRowHeight))
        costLabel.alignment = .right
        for view in [titleLabel, costLabel, detailLabel, timeLabel, noteLabel] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func update(_ row: WindowRow, now: Date, others: [String: WindowRow] = [:]) {
        costLabel.stringValue = moneyText(row.stats.total)
        costWidth = fittingWidth(costLabel)
        titleLabel.stringValue = row.title
        fullFolder = row.folder
        detailLabel.stringValue = row.folder
        timeLabel.stringValue = row.window.endedAt.map {
            " · \(shortClock($0)) 关闭 · 开了 \(durationText($0.timeIntervalSince(row.window.startedAt)))"
        } ?? ""
        folderWidth = fittingWidth(detailLabel)
        timeWidth = fittingWidth(timeLabel)
        // 跨天的、共用会话的（2026-11-06）：单独一行，原来那行不变
        var notes: [String] = []
        if row.stats.spanDays > 1 { notes.append("跨 \(row.stats.spanDays) 天 · 其中今天 \(moneyText(row.stats.todayTotal(now: now)))") }
        if !row.stats.sharings.isEmpty { notes.append("与另一窗口共用会话") }
        noteLabel.stringValue = notes.joined(separator: " · ")
        noteLabel.isHidden = notes.isEmpty
        preferredHeight = metrics.closedRowHeight + (notes.isEmpty ? 0 : metrics.pt(16))
        let tip = windowTooltip(row, now: now, clickable: false, others: others)
        if toolTip != tip { toolTip = tip }
        layoutParts()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.25
        super.setFrameSize(newSize)
        if widthChanged { layoutParts() }
    }

    /// 标准档：标题和金额在 y 3、高 16，说明在 y 20、高 14（跨天的那一行说明在 y 36），左边缩进 20；其他档按比例。
    /// 说明那一行：关闭时间和开了多久完整显示，紧跟在文件夹后面；放不下时截断的是文件夹
    private func layoutParts() {
        let m = metrics
        let width = bounds.width
        let pad = m.cardPad, indent = m.pt(20)
        costLabel.frame = NSRect(x: width - pad - costWidth, y: m.pt(3), width: costWidth, height: m.pt(16))
        titleLabel.frame = NSRect(x: indent, y: m.pt(3), width: max(0, costLabel.frame.minX - m.pt(8) - indent),
                                  height: m.pt(16))
        let available = max(0, width - indent - pad)
        // 两个标签各自左右留了 2pt：后一个往左挪 4pt，看起来和原来一个标签时的间距一样
        let overlap = CGFloat(4)
        let time = min(timeWidth, available)
        let room = max(0, available - time + overlap)
        // 文件夹放不下：自己截成“前面一段…”（系统截断会在后面留一截空白，关闭时间就离得远了）
        var shown = fullFolder
        if folderWidth > room {
            var low = 0, high = fullFolder.count
            while low < high {
                let mid = (low + high + 1) / 2
                detailLabel.stringValue = String(fullFolder.prefix(mid)) + "…"
                if fittingWidth(detailLabel) <= room { low = mid } else { high = mid - 1 }
            }
            shown = String(fullFolder.prefix(low)) + "…"
        }
        if detailLabel.stringValue != shown { detailLabel.stringValue = shown }
        let folder = min(fittingWidth(detailLabel), room)
        detailLabel.frame = NSRect(x: indent, y: m.pt(20), width: folder, height: m.pt(14))
        timeLabel.frame = NSRect(x: indent + max(0, folder - overlap), y: m.pt(20), width: time, height: m.pt(14))
        noteLabel.frame = NSRect(x: indent, y: m.pt(36), width: available, height: m.pt(14))
    }
}

// MARK: - 面板标题栏

/// 金额暂时没有时，面板上怎么说（2026-11-06，删旧代码第 4 步 c）：引擎还没回填完、回填超时、引擎打不开库。
/// 这时快照里每个窗口的用量都是 0（没算），卡片和合计都不显示数字
enum PanelCostNotice: Equatable, Sendable {
    /// readFailed：一次都没读成过时读库出错（2026-11-10 验收 中-1；读成过的照旧显示上次的数，用不到这个）
    case loading, timedOut, unavailable, readFailed

    /// 卡片上金额那里
    var cardText: String { self == .loading ? "读取中…" : "—" }

    /// 标题栏合计那里
    func headerText(count: Int) -> String {
        switch self {
        case .loading: return "\(count) 个 · 读取中…"
        case .timedOut: return "⚠ 金额读取超时"
        case .unavailable: return "⚠ 引擎打不开库"
        case .readFailed: return "⚠ 读库出错"
        }
    }

    /// 鼠标提示里的说明
    var note: String {
        switch self {
        case .loading: return "金额读取中…：引擎在读会话记录（第一次要读一遍，1–2 分钟），读完就显示。"
        case .timedOut: return "⚠ 金额读取超时：\(costTimeoutRule)。可以退出 App 再打开；还不行，请确认磁盘有足够空间，并且 ~/.claude/projects 可以读取。"
        case .unavailable: return "⚠ 引擎打不开库，金额先不显示。原因写在菜单栏的菜单里；请确认用的是最新版 App，并检查磁盘空间。"
        case .readFailed: return "⚠ 读库出错，金额先不显示，App 每分钟再试一次。原因写在菜单栏的菜单里；一直这样的话，请检查磁盘空间后重新打开 App。"
        }
    }
}

/// 标题 + 合计；右边 ⚙ 打开设置、▾ 折叠 / 展开（2026-11-05 起；原来是 ⋯、折叠、✕）。
/// 拖动这里移动面板，双击折叠 / 展开，右键（或 ⌃点按）弹出面板的菜单
final class PanelHeaderView: NSView {
    let titleLabel = makeLabel(PanelAppearance.defaultTitle, size: 13, weight: .bold)
    let summaryLabel = makeLabel("读取中…", size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    /// ↗ 打开会话历史窗口（2026-11-07）
    let historyButton = panelButton("arrow.up.right", "会话历史")
    let settingsButton = panelButton("gearshape", "打开设置")
    let collapseButton = panelButton("chevron.down", "折叠")
    /// 从左到右：↗、⚙、▾
    var buttons: [PanelButton] { [historyButton, settingsButton, collapseButton] }
    /// ▾ 现在用的图标（自检看箭头朝哪）
    private(set) var collapseSymbol = "chevron.down"
    /// 显示大小：变了就换字号和按钮大小、重排。标题栏不重建，拖动和按钮的连线都留着
    var metrics = PanelMetrics.standard { didSet { if metrics != oldValue { applyMetrics() } } }
    /// 标题（设置「外观」：emoji 和文字连起来）。空的时候不显示，合计挪到最左边
    var titleText = PanelAppearance.defaultTitle {
        didSet {
            guard titleText != oldValue else { return }
            titleLabel.stringValue = titleText
            titleLabel.isHidden = titleText.isEmpty
            layoutParts()
        }
    }
    /// 位置和大小已锁定：只影响悬停提示，拖不动由控制器负责
    var locked = false
    var onDoubleClick: (() -> Void)?
    /// 拖动移动面板。坐标都用全局鼠标位置（用窗口内坐标拖动时会抖）；开始时返回 false 表示这次不拖
    var onDragBegan: ((NSPoint) -> Bool)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    private var dragging = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: panelWidth, height: PanelGeometry.collapsedHeight))
        for view in [titleLabel, summaryLabel] + buttons as [NSView] { addSubview(view) }
        layoutParts()
    }

    /// 标准档：标题 13pt 粗体、合计 12pt，按钮 22pt、图标 12pt；其他档按比例（图标 = 按钮边长 × 0.55）
    private func applyMetrics() {
        let m = metrics
        titleLabel.font = panelFont(m.fontSize(13), weight: .bold)
        summaryLabel.font = panelFont(m.fontSize(12), monospacedDigits: true)
        for button in buttons { button.applyIconSize(forButtonSize: m.pt(22)) }
        layoutParts()
    }

    /// 按钮按鼠标现在的位置重新判断悬停（菜单关掉、折叠展开动画结束、显示隐藏面板之后）
    func refreshButtonHover() {
        for button in buttons { button.refreshHover() }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func update(_ snapshot: WindowSnapshot?, collapsed: Bool, notice: PanelCostNotice? = nil) {
        if let snapshot, let notice {
            // 金额暂时没有（引擎还没回填完、超时、打不开库）：合计不显示数字
            summaryLabel.stringValue = notice.headerText(count: snapshot.open.count)
            let tip = "正在运行 \(snapshot.open.count) 个 Claude Code 窗口。\n" + notice.note + "\n"
                + (locked ? "位置和大小已锁定（在设置的「布局」页或右键菜单里解锁）；双击折叠 / 展开。"
                          : "拖动这里移动面板，拖面板的边和角调整大小，双击折叠 / 展开。")
                + "\n右键打开菜单：会话历史、设置、锁定、隐藏面板、退出。"
            if toolTip != tip { toolTip = tip }
        } else if let snapshot {
            summaryLabel.stringValue = "\(snapshot.open.count) 个 · 累计 \(moneyText(snapshot.openTotal))"
            let working = snapshot.open.filter { windowStatus($0.live, now: snapshot.computedAt)?.kind == .working }.count
            let tip = "正在运行 \(snapshot.open.count) 个 Claude Code 窗口（\(working) 个工作中），"
                + "从各自打开到现在累计 \(moneyText(snapshot.openTotal))（按回复算，共用会话的只算一次）；"
                + "可能跨天，菜单栏的「今天」只算今天。\n"
                + "按 API 标价折算，含子代理；运行中的窗口暂不含后台调用（约 2–5%），退出或 /clear 后补上。\n"
                + (locked ? "位置和大小已锁定（在设置的「布局」页或右键菜单里解锁）；双击折叠 / 展开。"
                          : "拖动这里移动面板，拖面板的边和角调整大小，双击折叠 / 展开。")
                + "\n右键打开菜单：会话历史、设置、锁定、隐藏面板、退出。"
            if toolTip != tip { toolTip = tip }
        } else {
            summaryLabel.stringValue = "读取中…"
        }
        // 展开时箭头朝下，折叠时朝右
        let symbol = collapsed ? "chevron.right" : "chevron.down", tip = collapsed ? "展开" : "折叠"
        if collapseButton.toolTip != tip {
            collapseSymbol = symbol
            collapseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            collapseButton.toolTip = tip
            collapseButton.setAccessibilityLabel(tip)
        }
        layoutParts()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutParts()
    }

    /// 标准档：按钮 22pt、间距 24、离右边 8、y 7；标题在 (14, 9)、高 18；合计在标题后 8、y 10、高 16，离 ↗ 按钮 6。
    /// 标题太长时截断标题（以「…」结尾），合计始终完整；没有标题时合计从标题的位置开始
    private func layoutParts() {
        let m = metrics
        let width = bounds.width
        let size = m.pt(22), step = m.pt(24), y = m.pt(7)
        collapseButton.frame = NSRect(x: width - m.pt(8) - size, y: y, width: size, height: size)
        settingsButton.frame = NSRect(x: collapseButton.frame.minX - step, y: y, width: size, height: size)
        historyButton.frame = NSRect(x: settingsButton.frame.minX - step, y: y, width: size, height: size)
        let left = m.pt(14), right = historyButton.frame.minX - m.pt(6)
        var summaryX = left
        if !titleLabel.isHidden {
            let room = right - fittingWidth(summaryLabel) - m.pt(8) - left
            titleLabel.frame = NSRect(x: left, y: m.pt(9), width: max(0, min(fittingWidth(titleLabel), room)),
                                      height: m.pt(18))
            summaryX = titleLabel.frame.maxX + m.pt(8)
        }
        summaryLabel.frame = NSRect(x: summaryX, y: m.pt(10), width: max(0, right - summaryX), height: m.pt(16))
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {     // ⌃点按和右键一样：交给面板弹出右键菜单，不拖动
            dragging = false
            rightMouseDown(with: event)
        } else if event.clickCount == 2 {
            dragging = false
            onDoubleClick?()
        } else {
            dragging = onDragBegan?(NSEvent.mouseLocation) ?? false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging { onDragMoved?(NSEvent.mouseLocation) }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        onDragEnded?()
    }
}

// MARK: - 面板内容

/// 标题栏 + 可滚动的卡片列表 + 「今天已关闭」。面板和预览图共用（缩放热区那一层只在真实面板里有）
final class PanelContentView: NSView {
    let header = PanelHeaderView()
    var onCardClick: ((WindowRow) -> Void)?
    /// 点了卡片上的效率那一行（打开详情窗口 ①，2026-11-07）
    var onEfficiencyClick: ((WindowRow) -> Void)?
    /// 每个窗口效率那一行的数（按窗口 ID）；nil = 没有（预览图、自检的假数据：都是“…”）。下一次 apply 时用上
    var efficiencyState: ((String) -> CardEfficiency)?
    var onToggleClosed: (() -> Void)?
    /// 右键（或 ⌃点按）面板任何地方弹出的菜单；卡片、标题栏、空白处都一样。nil = 没有菜单（预览图）
    var contextMenu: (() -> NSMenu?)?
    /// 右键菜单关掉以后（按钮的悬停要重新判断）
    var onContextMenuClosed: (() -> Void)?
    var drawsBorder = true
    /// 外框圆角（设置「外观」）：边框按它画；毛玻璃的遮罩由面板控制器按同一个数换
    var cornerRadius = panelCorner { didSet { if cornerRadius != oldValue { needsDisplay = true } } }
    /// 卡片上花费曲线的颜色（设置「外观」）：已有的卡片马上换，新建的卡片也用它
    var sparkColor: NSColor = costBarColor {
        didSet { for card in cards.values { card.sparkColor = sparkColor } }
    }
    /// 金额暂时没有时怎么说（nil = 照常显示金额）。下一次 apply 时用上；面板控制器按快照的 costsReady 设
    var costNotice: PanelCostNotice?
    /// 显示大小（设置「外观」）。变了就换标题栏、「今天已关闭」、空白提示的字并重排；卡片和已关闭的行先丢掉，
    /// 下一次 apply 按新的显示大小重建，所以改完要接着 apply
    var metrics: PanelMetrics {
        didSet { if metrics != oldValue { metricsChanged() } }
    }
    /// 拖动调整大小时冻结列数：松手前不重排。拖窄放不下时卡片保持最小宽度，右边暂时被裁掉
    var frozenColumns: Int? {
        didSet { if oldValue != nil && frozenColumns == nil { relayoutList() } }
    }
    /// 现在排成几列
    private(set) var columns = 1
    /// 面板想要的高度：标题栏 + 分隔线 + 列表（还没按屏幕封顶）
    private(set) var contentHeight: CGFloat
    var scrollView: NSScrollView { scroll }
    fileprivate let separator = SeparatorLine()
    fileprivate let scroll = NSScrollView()
    fileprivate let list = FlippedView()
    fileprivate let note = NSTextField(wrappingLabelWithString: "")
    fileprivate let closedHeader = ClosedHeaderView()
    fileprivate var cards: [String: WindowCardView] = [:]
    fileprivate var order: [String] = []                 // 卡片顺序，和 snapshot.open 一样（按打开先后）
    private var cardHeights: [String: CGFloat] = [:]
    private var rowsByID: [String: WindowRow] = [:]
    fileprivate var closedRows: [ClosedRowView] = []
    private var showsNote = false
    private var showsClosed = false
    private var collapsed = false

    fileprivate var cardViewsInOrder: [WindowCardView] { order.compactMap { cards[$0] } }

    override var isFlipped: Bool { true }

    init(frame frameRect: NSRect, metrics: PanelMetrics = .standard) {
        self.metrics = metrics
        self.contentHeight = metrics.headerHeight
        super.init(frame: frameRect)
        let clip = VerticalOnlyClipView()
        clip.drawsBackground = false
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 6)    // 让开右边的缩放热区
        scroll.borderType = .noBorder
        scroll.documentView = list
        note.font = .systemFont(ofSize: metrics.fontSize(12))
        note.textColor = .secondaryLabelColor
        note.isSelectable = false
        header.metrics = metrics
        closedHeader.metrics = metrics
        closedHeader.onClick = { [weak self] in self?.onToggleClosed?() }
        list.addSubview(note)
        list.addSubview(closedHeader)
        addSubview(header)
        addSubview(separator)
        addSubview(scroll)
        layoutParts()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 换了显示大小：标题栏、「今天已关闭」、空白提示换字号；卡片和已关闭的行丢掉（apply 时按新的显示大小重建）
    private func metricsChanged() {
        header.metrics = metrics
        closedHeader.metrics = metrics
        note.font = .systemFont(ofSize: metrics.fontSize(12))
        for card in cards.values { card.removeFromSuperview() }
        cards = [:]
        cardHeights = [:]
        for row in closedRows { row.removeFromSuperview() }
        closedRows = []
        if collapsed { contentHeight = metrics.headerHeight }
        layoutParts()
    }

    /// 用最新数据更新内容，按当前宽度排好，返回面板想要的高度（还没按屏幕封顶）
    func apply(_ snapshot: WindowSnapshot?, options: CardOptions, collapsed: Bool, closedExpanded: Bool,
               now: Date) -> CGFloat {
        self.collapsed = collapsed
        header.update(snapshot, collapsed: collapsed, notice: costNotice)
        separator.isHidden = collapsed
        scroll.isHidden = collapsed
        if collapsed {
            contentHeight = metrics.headerHeight
            return contentHeight
        }

        var seen = Set<String>()
        order = []
        let open = snapshot?.open ?? []
        var others: [String: WindowRow] = [:]
        for row in open + (snapshot?.closed ?? []) { others[row.window.id] = row }
        let scale = snapshot?.sparkScale ?? 1
        for row in open {
            let id = row.window.id
            seen.insert(id)
            order.append(id)
            rowsByID[id] = row
            let card: WindowCardView
            if let existing = cards[id] {
                card = existing
            } else {
                card = WindowCardView(metrics: metrics)
                card.sparkColor = sparkColor
                card.onClick = { [weak self] in
                    guard let self, let row = self.rowsByID[id] else { return }
                    self.onCardClick?(row)
                }
                card.onEfficiencyClick = { [weak self] in
                    guard let self, let row = self.rowsByID[id] else { return }
                    self.onEfficiencyClick?(row)
                }
                cards[id] = card
                list.addSubview(card)
            }
            cardHeights[id] = card.update(row, options: options, sparkScale: scale, now: now, others: others,
                                          notice: costNotice, efficiency: efficiencyState?(id) ?? .pending)
        }
        for (id, card) in cards where !seen.contains(id) {
            card.removeFromSuperview()
            cards[id] = nil
            rowsByID[id] = nil
            cardHeights[id] = nil
        }

        showsNote = open.isEmpty
        note.isHidden = !showsNote
        if showsNote {
            note.stringValue = snapshot == nil ? "正在读取会话记录…"
                : "没有正在运行的 Claude Code。\n在终端里运行 claude，这里会自动多一张卡片。"
        }

        let closed = snapshot?.closed ?? []
        showsClosed = !closed.isEmpty
        closedHeader.isHidden = !showsClosed
        let shown = closedExpanded ? closed : []
        while closedRows.count < shown.count {
            let row = ClosedRowView(metrics: metrics)
            closedRows.append(row)
            list.addSubview(row)
        }
        while closedRows.count > shown.count { closedRows.removeLast().removeFromSuperview() }
        if showsClosed {
            closedHeader.update(count: closed.count, total: snapshot?.closedTotal ?? 0, expanded: closedExpanded)
        }
        for (i, row) in shown.enumerated() { closedRows[i].update(row, now: now, others: others) }

        relayoutList()
        return contentHeight
    }

    /// 按可视区的实际宽度摆卡片。开了「始终显示滚动条」时，内容变高可能让滚动条出现、可视区变窄，就按新宽度再排一次
    func relayoutList() {
        guard !collapsed else { return }
        for _ in 0..<2 {
            let width = max(0, scroll.contentSize.width)
            placeItems(width: width)
            scroll.tile()
            if abs(scroll.contentSize.width - width) < 0.5 { break }
        }
    }

    /// 卡片按行排（从左到右，再往下），顺序和单列时一样；「今天已关闭」整宽放在最后，不参与分列。
    /// 边距、间隔、行高、分列门槛都按显示大小换算
    private func placeItems(width: CGFloat) {
        let m = metrics
        let inset = m.inset, gap = m.gap
        let n = frozenColumns ?? PanelGeometry.columns(forWidth: width, metrics: m)
        if frozenColumns == nil { columns = n }
        var cardWidth = PanelGeometry.cardWidth(forWidth: width, columns: n, metrics: m)
        if frozenColumns != nil { cardWidth = max(cardWidth, m.minCardWidth) }
        let documentWidth = max(width, inset * 2 + CGFloat(n) * cardWidth + CGFloat(n - 1) * gap)
        let fullWidth = documentWidth - inset * 2

        var y = inset
        var rowHeight: CGFloat = 0
        for (i, id) in order.enumerated() {
            guard let card = cards[id] else { continue }
            let column = i % n
            if column == 0 && i > 0 {
                y += rowHeight + gap
                rowHeight = 0
            }
            let height = cardHeights[id] ?? card.frame.height
            card.frame = NSRect(x: inset + CGFloat(column) * (cardWidth + gap), y: y, width: cardWidth, height: height)
            rowHeight = max(rowHeight, height)
        }
        if !order.isEmpty { y += rowHeight + gap }

        if showsNote {
            let noteWidth = max(0, fullWidth - m.pt(8))
            let size = note.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: noteWidth, height: 400)) ?? .zero
            note.frame = NSRect(x: inset + m.pt(4), y: y + m.pt(2), width: noteWidth, height: ceil(size.height))
            y = note.frame.maxY + m.pt(10)
        }

        if showsClosed {
            closedHeader.frame = NSRect(x: inset, y: y, width: fullWidth, height: m.closedHeaderHeight)
            y += m.closedHeaderHeight
            for row in closedRows {
                row.frame = NSRect(x: inset, y: y, width: fullWidth, height: row.preferredHeight)
                y += row.preferredHeight
            }
            y += gap
        }
        y += inset - gap
        list.frame = NSRect(x: 0, y: 0, width: documentWidth, height: y)
        contentHeight = m.headerHeight + 1 + y
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.25
        super.setFrameSize(newSize)
        layoutParts()
        if widthChanged { relayoutList() }
    }

    private func layoutParts() {
        let headerHeight = metrics.headerHeight
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
        separator.frame = NSRect(x: 0, y: headerHeight, width: bounds.width, height: 1)
        scroll.frame = NSRect(x: 0, y: headerHeight + 1, width: bounds.width,
                              height: max(0, bounds.height - headerHeight - 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard drawsBorder else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: cornerRadius, yRadius: cornerRadius)
        path.lineWidth = 1
        NSColor.labelColor.withAlphaComponent(0.14).setStroke()
        path.stroke()
    }

    /// 右键：面板里任何地方都弹出同一个菜单。卡片、标题栏、「今天已关闭」自己没有菜单，右键会一路传到这里；
    /// 它们的 ⌃点按也转成右键送过来
    override func rightMouseDown(with event: NSEvent) {
        guard let menu = contextMenu?() else {
            super.rightMouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        onContextMenuClosed?()
    }
}

// MARK: - 缩放热区

/// 面板最上面的一层透明视图：只在四边、四角的热区里接管鼠标，拖动调整大小；别处的点击穿透到下面的卡片和按钮。
/// 自己不画东西（拖动时不用每帧重画整窗大小的缓冲）；鼠标靠边时的提示线用几条细图层
final class PanelResizeOverlay: NSView {
    var collapsed = false { didSet { if collapsed != oldValue { setHover([]) } } }
    var locked = false { didSet { if locked != oldValue { setHover([]) } } }
    /// 外框圆角（设置「外观」）：提示线从圆角结束的地方画起
    var cornerRadius = panelCorner { didSet { if cornerRadius != oldValue && !hover.isEmpty { updateHints() } } }
    var onBegin: ((PanelEdges, NSPoint) -> Bool)?
    var onMove: ((NSPoint) -> Void)?
    var onEnd: (() -> Void)?
    weak var scrollTarget: NSScrollView?
    private var hover: PanelEdges = []
    private var dragging = false
    private var showsResizeCursor = false
    private var trackingArea: NSTrackingArea?
    private let hints: [(edge: PanelEdges, layer: CALayer)] =
        [(.left, CALayer()), (.right, CALayer()), (.top, CALayer()), (.bottom, CALayer())]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for hint in hints {
            hint.layer.isHidden = true
            hint.layer.cornerRadius = 1
            layer?.addSublayer(hint.layer)
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { false }      // 和 PanelGeometry.hitEdges 一样：原点左下角，y 向上
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func edges(at point: NSPoint) -> PanelEdges {
        locked ? [] : PanelGeometry.hitEdges(at: point, size: bounds.size, collapsed: collapsed)
    }

    /// 只有热区里的点算点到这一层，其余穿透到下面
    override func hitTest(_ point: NSPoint) -> NSView? {
        edges(at: convert(point, from: superview)).isEmpty ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        let found = edges(at: convert(event.locationInWindow, from: nil))
        guard !found.isEmpty, onBegin?(found, NSEvent.mouseLocation) == true else { return }
        dragging = true
        setHover(found)
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging { onMove?(NSEvent.mouseLocation) }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        onEnd?()
        track(convert(event.locationInWindow, from: nil))
    }

    /// 在热区里滚动：照常滚卡片列表
    override func scrollWheel(with event: NSEvent) {
        if let scrollTarget { scrollTarget.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) { track(convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { track(convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) {
        if !dragging { setHover([]) }
    }

    private func track(_ point: NSPoint) {
        if !dragging { setHover(edges(at: point)) }
    }

    /// 鼠标在热区里：换成缩放光标（App 不在前台时系统可能不让改），同时在那条边上显示提示线
    private func setHover(_ edges: PanelEdges) {
        if !edges.isEmpty {
            Self.cursor(for: edges).set()
            showsResizeCursor = true
        } else if showsResizeCursor {
            NSCursor.arrow.set()
            showsResizeCursor = false
        }
        guard edges != hover else { return }
        hover = edges
        updateHints()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !hover.isEmpty { updateHints() }
    }

    private func updateHints() {
        let b = bounds, thickness: CGFloat = 2, inset = cornerRadius
        var color = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for hint in hints {
            hint.layer.isHidden = !hover.contains(hint.edge)
            guard !hint.layer.isHidden else { continue }
            switch hint.edge {
            case .left: hint.layer.frame = CGRect(x: 0, y: inset, width: thickness, height: max(0, b.height - inset * 2))
            case .right: hint.layer.frame = CGRect(x: b.width - thickness, y: inset, width: thickness,
                                                   height: max(0, b.height - inset * 2))
            case .top: hint.layer.frame = CGRect(x: inset, y: b.height - thickness, width: max(0, b.width - inset * 2),
                                                 height: thickness)
            default: hint.layer.frame = CGRect(x: inset, y: 0, width: max(0, b.width - inset * 2), height: thickness)
            }
            hint.layer.backgroundColor = color
        }
        CATransaction.commit()
    }

    static func cursor(for edges: PanelEdges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch (edges.contains(.left), edges.contains(.right), edges.contains(.top), edges.contains(.bottom)) {
            case (true, _, true, _): position = .topLeft
            case (_, true, true, _): position = .topRight
            case (true, _, _, true): position = .bottomLeft
            case (_, true, _, true): position = .bottomRight
            case (true, _, _, _): position = .left
            case (_, true, _, _): position = .right
            case (_, _, true, _): position = .top
            default: position = .bottom
            }
            return .frameResize(position: position, directions: .all)
        }
        if edges.contains(.left) || edges.contains(.right) { return .resizeLeftRight }
        return .resizeUpDown
    }
}

// MARK: - 浮动面板

/// 每种窗口层级的 collectionBehavior。三种都加 fullScreenDisallowsTiling（不许被放进全屏分屏）。
/// 固定在桌面再加 fullScreenNone：只在普通桌面显示、不进全屏应用的桌面，和系统的桌面小组件一样。
/// 2026-11-05 拼全屏分屏时，原来的设置让面板也待在每个全屏桌面里：系统把它卷进分屏桌面、
/// 关掉全屏桌面时又把它拿出其他桌面，切全屏应用时就跟着主桌面滑走。
/// 总在最前、普通窗口要在全屏应用上也显示，留着 fullScreenAuxiliary（它和 fullScreenNone 只能二选一）。
func panelCollectionBehavior(for level: PanelLevel) -> NSWindow.CollectionBehavior {
    switch level {
    case .floating, .normal: return [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .fullScreenDisallowsTiling]
    case .desktop: return [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone, .fullScreenDisallowsTiling]
    }
}

/// 自检「窗口层级」：每种层级的全屏、分屏设置（2026-11-05 加，3 项）
func runPanelLevelSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    for level in [PanelLevel.floating, .normal] {
        let b = panelCollectionBehavior(for: level)
        check("\(level.rawValue)：所有桌面都显示、全屏应用上也显示、不许被放进全屏分屏",
              b.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .fullScreenDisallowsTiling])
                && !b.contains(.fullScreenNone))
    }
    let desktop = panelCollectionBehavior(for: .desktop)
    check("desktop：所有普通桌面都显示、不进全屏桌面、不许被放进全屏分屏、显示桌面时不动",
          desktop.isSuperset(of: [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone, .fullScreenDisallowsTiling])
            && !desktop.contains(.fullScreenAuxiliary))
    print(ok ? "窗口层级全部通过" : "窗口层级有失败")
    return ok
}

/// 不抢焦点：点面板不会让终端失去键盘输入
final class FloatingPanel: NSPanel {
    /// 「普通窗口」模式下点面板时自己提到最前：面板永远不会成为活动窗口，系统不会因为点了它就把它提上来
    var raisesOnClick = false
    /// 折叠、展开动画期间按下的那一组鼠标事件整组丢掉（动画结束时把 ignoreBefore 设成 systemUptime）
    var mouseGate = MouseGate()
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if mouseGate.shouldDrop(Self.phase(of: event.type), at: event.timestamp) { return }
        if raisesOnClick, event.type == .leftMouseDown || event.type == .rightMouseDown { orderFrontRegardless() }
        super.sendEvent(event)
    }

    private static func phase(of type: NSEvent.EventType) -> MouseGate.Phase {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return .down
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .dragged
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: return .up
        default: return .other
        }
    }
}

func roundedMaskImage(radius: CGFloat) -> NSImage {
    let edge = radius * 2 + 1
    let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    return image
}

/// 面板的毛玻璃背景：单独一层垫在内容下面。「背景透明度」只调这一层（alphaValue），文字和卡片不变淡；圆角变了才重画遮罩
final class PanelBackgroundView: NSVisualEffectView {
    private(set) var cornerRadius: CGFloat?

    func setCornerRadius(_ radius: CGFloat) {
        guard radius != cornerRadius else { return }
        cornerRadius = radius
        maskImage = roundedMaskImage(radius: radius)
    }
}

/// 面板窗口里的几层（2026-11-05 起；原来内容直接放在毛玻璃里面，调透明度会连字一起变淡）：
/// 最底下毛玻璃背景，上面面板内容，最上面缩放热区。面板和自检共用
@MainActor
struct PanelLayers {
    let container: NSView
    let background: PanelBackgroundView
    let content: PanelContentView
    let overlay: PanelResizeOverlay

    init(width: CGFloat, metrics: PanelMetrics) {
        container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 160))
        background = PanelBackgroundView(frame: container.bounds)
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.autoresizingMask = [.width, .height]
        content = PanelContentView(frame: container.bounds, metrics: metrics)
        content.autoresizingMask = [.width, .height]
        overlay = PanelResizeOverlay(frame: container.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.scrollTarget = content.scrollView
        container.addSubview(background)
        container.addSubview(content)
        container.addSubview(overlay)               // 放在最上面
    }

    /// 把外观设置用到这几层和窗口上：深浅色、背景透明度、圆角（遮罩、边框、提示线）、标题、曲线颜色。
    /// 只在打开面板和改设置时调用，刷新时不调用
    func apply(_ a: PanelAppearance, window: NSWindow?) {
        window?.appearance = a.theme.appearance
        background.alphaValue = CGFloat(a.effectiveOpacity)
        let radius = CGFloat(a.effectiveCornerRadius)
        background.setCornerRadius(radius)
        content.cornerRadius = radius
        overlay.cornerRadius = radius
        content.header.titleText = a.headerText
        content.sparkColor = a.customSparkColor ?? costBarColor
        window?.invalidateShadow()
    }
}

@MainActor
final class WindowsPanelController: NSObject, NSWindowDelegate, PanelSettingsHost {
    private let monitor: WindowMonitor
    private var panel: FloatingPanel?
    private var content: PanelContentView?
    private var overlay: PanelResizeOverlay?
    /// 窗口里的几层（毛玻璃背景、内容、缩放热区）；content、overlay 就是其中两层
    private var layers: PanelLayers?
    /// 外观（设置「外观」）：启动时读一次，改的时候整份换掉并保存
    private(set) var appearance = PanelAppearance.load()
    private var timer: Timer?
    private var snapshot: WindowSnapshot?
    /// 面板现在显示的快照（测试副本的实机截图 --test-snapshots 用，2026-11-07）
    var currentSnapshot: WindowSnapshot? { snapshot }
    /// 面板现在的金额提示：这次的快照没算金额（引擎还没回填完、又不许用旧代码）时，按 App 说的问题（超时、打不开库）显示，
    /// 没说就是“读取中…”；算好了是 nil
    var currentCostNotice: PanelCostNotice? { snapshot?.costsReady == false ? (costProblem ?? .loading) : nil }
    private var refreshing = false
    private var options = CardOptions.load()
    private var interaction: Interaction?
    private var pendingScreenChange = false
    private var lastShadowUpdate = Date.distantPast
    /// 想要的宽度（只有拖左右边或角才变）。显示时按所在屏幕裁到放得下
    private var desiredWidth: CGFloat
    /// 固定哪条边：内容变高变矮时另一条边跟着动。启动、屏幕变化时从记住的位置取，拖动松手、展开时重新定
    private var anchor: PanelAnchor?
    /// 折叠后那一条的位置（下落、拖动后的），只在内存里，不保存。展开时以它的底边为准往上长
    private var barFrame: CGRect?
    /// 按面板显示大小换算出的尺寸；标题栏（也就是折叠那一条）的高也从这里取。在设置里换档时更新
    private var metrics = PanelMetrics(WindowsPanelController.savedDisplaySize())
    var onVisibilityChange: (() -> Void)?
    /// 打开设置窗口（标题栏的 ⚙、右键「设置…」），由 AppDelegate 提供
    var onOpenSettings: (() -> Void)?
    /// 打开会话历史窗口（标题栏的 ↗、右键「会话历史…」，2026-11-07），由 AppDelegate 提供
    var onOpenHistory: (() -> Void)?
    /// 打开详情窗口（点卡片上的效率那一行：这个窗口的 ① 总览，2026-11-07），由 AppDelegate 提供
    var onOpenDetail: ((DetailTarget, DetailScope?, DetailTab) -> Void)?
    /// 效率那一行的数（2026-11-07，history-ui 第 6 步）：AppDelegate 在引擎打得开时设。面板每次刷新完让它看要不要看键
    /// （窗口列表变了、或离上次满 60 秒），看键和重算在它自己的后台队列上；有新的数了再排一次卡片
    var efficiency: PanelEfficiencyTracker? {
        didSet {
            efficiency?.onUpdate = { [weak self] in self?.applyCurrent() }
            content?.efficiencyState = efficiency.map { tracker in { [weak tracker] id in tracker?.state(for: id) ?? .pending } }
        }
    }

    /// 一次拖动：移动整个面板，或者拖边、角调整大小
    private struct Interaction {
        enum Kind { case move, resize(PanelEdges) }
        let kind: Kind
        let startMouse: NSPoint
        let startFrame: NSRect      // 移动：现在的左上角 + 想要的大小；调整大小：现在显示的位置和大小
        let visible: NSRect         // 调整大小时所在屏幕的可用区
        var changed = false
    }

    init(monitor: WindowMonitor) {
        self.monitor = monitor
        self.desiredWidth = Self.loadSavedFrame()?.width ?? PanelGeometry.defaultWidth
        super.init()
    }

    /// 测试用：启动参数 `--test-panel shown|hidden` 决定这次运行面板显示还是隐藏，
    /// 不读也不改保存的设置。平时不带这个参数，和原来一样。
    private static let testPanelOverride: Bool? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--test-panel"), i + 1 < args.count else { return nil }
        switch args[i + 1] {
        case "shown": return true
        case "hidden": return false
        default: return nil
        }
    }()
    private var testPanelVisible: Bool?

    private(set) var isVisible: Bool {
        get {
            if Self.testPanelOverride != nil { return testPanelVisible ?? Self.testPanelOverride! }
            return UserDefaults.standard.object(forKey: "panelVisible") as? Bool ?? true
        }
        set {
            if Self.testPanelOverride != nil { testPanelVisible = newValue; return }
            UserDefaults.standard.set(newValue, forKey: "panelVisible")
        }
    }
    private var collapsed: Bool {
        get { UserDefaults.standard.bool(forKey: "panelCollapsed") }
        set { UserDefaults.standard.set(newValue, forKey: "panelCollapsed") }
    }
    /// 窗口层级：新键 panelLevel，没有就从旧键 panelAlwaysOnTop 迁移。旧键照写（只有「总在最前」时是 true），回退旧版时也对
    private var level: PanelLevel {
        get {
            let d = UserDefaults.standard
            return PanelGeometry.level(stored: d.string(forKey: "panelLevel"),
                                       legacyOnTop: d.object(forKey: "panelAlwaysOnTop") as? Bool)
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "panelLevel")
            UserDefaults.standard.set(newValue == .floating, forKey: "panelAlwaysOnTop")
        }
    }
    /// 锁定位置和大小：拖不动、调不了大小；折叠 / 展开照常
    private var locked: Bool {
        get { UserDefaults.standard.bool(forKey: "panelLocked") }
        set { UserDefaults.standard.set(newValue, forKey: "panelLocked") }
    }
    /// 测试用（2026-11-07）：启动参数 `--test-panel-refresh <秒>` 定这次运行的面板刷新间隔，不读也不改保存的设置。
    /// 只有测试副本（.test）认，正式版和没有 Bundle ID 的草稿不认（PanelRefresh.launchOverride）。
    /// 间隔只在 scheduleTimer（显示、隐藏、改设置时）读，每次刷新的 tick 不读
    private static let testRefreshOverride = PanelRefresh.launchOverride(bundleID: Bundle.main.bundleIdentifier,
                                                                         arguments: CommandLine.arguments)
    private var testRefreshSeconds: Int?
    /// 面板刷新间隔（秒）：面板显示时按它算花费；隐藏时按同样间隔（不少于 10 秒）只记窗口开关
    private var refreshSeconds: Int {
        get {
            if let override = Self.testRefreshOverride { return testRefreshSeconds ?? override }
            return PanelRefresh.seconds(saved: UserDefaults.standard.object(forKey: "panelRefreshSeconds") as? Int)
        }
        set {
            if Self.testRefreshOverride != nil { testRefreshSeconds = newValue; return }
            UserDefaults.standard.set(newValue, forKey: "panelRefreshSeconds")
        }
    }
    private var closedExpanded: Bool {
        get { UserDefaults.standard.bool(forKey: "panelClosedExpanded") }
        set { UserDefaults.standard.set(newValue, forKey: "panelClosedExpanded") }
    }
    /// 面板显示大小（设置「外观」）：存在 panelDisplaySize；没存过、存了不认识的值都按标准
    private nonisolated static func savedDisplaySize() -> PanelDisplaySize {
        PanelGeometry.displaySize(stored: UserDefaults.standard.string(forKey: "panelDisplaySize"))
    }
    private var displaySize: PanelDisplaySize {
        get { Self.savedDisplaySize() }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "panelDisplaySize") }
    }
    /// 拖过上下边或角之后记住的高度；nil = 自动（按内容，最多占屏幕可用区的 85%）
    private var userHeight: CGFloat? {
        get { PanelGeometry.savedHeight(from: UserDefaults.standard.object(forKey: "panelUserHeight") as? Double) }
        set {
            if let newValue {
                UserDefaults.standard.set(Double(newValue), forKey: "panelUserHeight")
            } else {
                UserDefaults.standard.removeObject(forKey: "panelUserHeight")
            }
        }
    }

    /// 记住的位置：新键 panelFrame（左上角 + 宽度），没有就用旧版的 panelTopLeft；有 panelBottomLeft 说明固定底边
    private static func loadSavedFrame() -> SavedPanelFrame? {
        let d = UserDefaults.standard
        guard var saved = PanelGeometry.savedFrame(from: d.array(forKey: "panelFrame") as? [Double])
                ?? PanelGeometry.savedFrame(from: d.array(forKey: "panelTopLeft") as? [Double]) else { return nil }
        saved.bottomY = PanelGeometry.savedBottom(from: d.array(forKey: "panelBottomLeft") as? [Double])?.y
        return saved
    }

    /// 记下你拖动或调整后的位置和宽度（高度单独记在 panelUserHeight）。旧键 panelTopLeft 也写，回退旧版时位置还对。
    /// 固定底边时另记 panelBottomLeft（旧版不认这个键）；固定顶边时删掉它
    private func saveFrame() {
        guard let panel else { return }
        let f = panel.frame
        let d = UserDefaults.standard
        d.set([Double(f.minX), Double(f.maxY), Double(desiredWidth)], forKey: "panelFrame")
        d.set([Double(f.minX), Double(f.maxY)], forKey: "panelTopLeft")
        if case .bottom(let y) = anchor {
            d.set([Double(f.minX), Double(y)], forKey: "panelBottomLeft")
        } else {
            d.removeObject(forKey: "panelBottomLeft")
        }
    }

    private static func screenAreas() -> [ScreenArea] {
        NSScreen.screens.map { ScreenArea(frame: $0.frame, visible: $0.visibleFrame) }
    }

    private static func activeScreenArea() -> ScreenArea? {
        NSScreen.main.map { ScreenArea(frame: $0.frame, visible: $0.visibleFrame) }
    }

    func start() {
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(timerFired),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        if isVisible { show() } else { scheduleTimer(); tick() }
    }

    func toggle() { if isVisible { hide() } else { show() } }

    func show() {
        isVisible = true
        let panel = self.panel ?? makePanel()
        applyCurrent(force: true)
        panel.orderFrontRegardless()
        content?.header.refreshButtonHover()
        scheduleTimer()
        tick()
        onVisibilityChange?()
        SettingsRevision.shared.bump()
    }

    func hide() {
        isVisible = false
        panel?.orderOut(nil)
        content?.header.refreshButtonHover()        // 从右键菜单隐藏后可能收不到「鼠标离开」，下次显示时按钮不该还亮着
        scheduleTimer()
        onVisibilityChange?()
        SettingsRevision.shared.bump()
    }

    /// 面板所在的屏幕（设置窗口第一次打开时放在这块屏幕中间）；没显示时是 nil
    var screen: NSScreen? { panel?.isVisible == true ? panel?.screen : nil }

    // MARK: 刷新

    private func scheduleTimer() {
        timer?.invalidate()
        let seconds = isVisible ? refreshSeconds : PanelRefresh.hiddenSeconds(panel: refreshSeconds)
        let interval = TimeInterval(seconds)
        let timer = Timer(timeInterval: interval, target: self, selector: #selector(timerFired), userInfo: nil, repeats: true)
        timer.tolerance = interval * 0.15
        RunLoop.main.add(timer, forMode: .common)      // 菜单栏菜单开着时也照常刷新
        self.timer = timer
        onTimerScheduled?(timer.timeInterval, isVisible)
    }

    /// 测试用（2026-11-07）：每次排好面板的计时器，把实际的间隔和面板显示没有告诉 App；App 只在带 `--test-log` 时写进测试日志，
    /// 用来核对面板真的按 `--test-panel-refresh` 的间隔刷新（只核对参数读到了没有不够）
    var onTimerScheduled: ((TimeInterval, Bool) -> Void)?

    @objc private func timerFired() { tick() }

    /// 金额暂时没有的原因（App 设，2026-11-06）：回填超时、引擎打不开库；nil 表示没问题（还没回填完时显示“读取中…”）
    var costProblem: PanelCostNotice? {
        didSet { if costProblem != oldValue { applyCurrent() } }
    }

    /// 马上刷新一次（App 在引擎回填完时调：卡片不用等下一次定时刷新才出金额）
    func refreshNow() { tick() }

    private func tick() {
        // 漏掉了松开鼠标（例如松手时事件没送到面板）：鼠标已经没按着，就当作拖动结束
        if interaction != nil && NSEvent.pressedMouseButtons & 1 == 0 { endInteraction() }
        guard !refreshing else { return }
        refreshing = true
        let withStats = isVisible
        monitor.refresh(withStats: withStats) { snapshot in
            Task { @MainActor in
                self.refreshing = false
                guard withStats else { return }
                self.snapshot = snapshot
                self.applyCurrent()
                self.updateEfficiency()
            }
        }
    }

    /// 效率那一行：窗口列表变了、或离上次看键满 60 秒，才让后台看键（面板隐藏、开关关着、金额还没算好时不看）。
    /// 这里只比较窗口列表和时间，不碰引擎
    private func updateEfficiency(now: Date = Date()) {
        guard let efficiency, let snapshot else { return }
        // 折叠成一行时卡片不显示：和隐藏一样不看键（停顿点 4 的评审指出）
        efficiency.refresh(efficiencyQueries(snapshot.open), now: now, visible: isVisible && !collapsed,
                           enabled: options.efficiency && snapshot.costsReady)
    }

    /// 用最新数据更新面板内容，再按高度规则调整面板。拖动中先不动，松手后会再来一次
    /// force：用户自己点的操作（折叠、开关内容），鼠标还按着也立刻调整大小
    private func applyCurrent(force: Bool = false) {
        guard isVisible, interaction == nil, let panel, let content else { return }
        showContent(collapsed: collapsed)
        fitPanel(panel, content: content, force: force)
    }

    /// 只换内容、不动窗口（折叠、展开动画前先排好最终的样子）
    private func showContent(collapsed: Bool) {
        guard let content else { return }
        content.header.locked = locked
        content.costNotice = currentCostNotice
        _ = content.apply(snapshot, options: options, collapsed: collapsed, closedExpanded: closedExpanded, now: Date())
        overlay?.collapsed = collapsed
        overlay?.locked = locked
    }

    /// 这次要显示的高度：折叠时是标题栏高（标准档 36）；拖过高度用记住的；否则按内容，最多占所在屏幕可用区的 85%
    private func targetHeight(contentHeight: CGFloat, visible: CGRect) -> CGFloat {
        if collapsed { return metrics.headerHeight }
        if let userHeight { return userHeight }
        return PanelGeometry.autoHeight(content: contentHeight, visible: visible)
    }

    /// 固定的那条边不动（顶边固定往下长，底边固定往上长）、宽度用想要的宽度、高度按规则，再整块夹进所在屏幕的可用区
    /// （放不下就挪、缩小）。按记住的那条边算，不按当前位置：被推开以后内容变回来，面板也回到原处。
    /// 这种自动修正不保存。鼠标按着（不是我们自己的拖动，例如正按在卡片上）时先不动它
    private func fitPanel(_ panel: NSPanel, content: PanelContentView, force: Bool) {
        guard force || NSEvent.pressedMouseButtons & 1 == 0 else { return }
        let screens = Self.screenAreas()
        guard let screen = PanelGeometry.bestScreen(for: panel.frame, in: screens) ?? Self.activeScreenArea()
                ?? screens.first else { return }
        if collapsed, let bar = barFrame {          // 折叠着：那一条留在下落、拖动后的位置
            setPanelFrame(barDisplayFrame(bar, visible: screen.visible))
            return
        }
        var contentHeight = content.contentHeight
        for _ in 0..<2 {
            let height = targetHeight(contentHeight: contentHeight, visible: screen.visible)
            let rect = PanelGeometry.anchoredFrame(anchor: anchor ?? .top(panel.frame.maxY), x: panel.frame.minX,
                                                   size: CGSize(width: desiredWidth, height: height),
                                                   visible: screen.visible)
            setPanelFrame(rect)
            // 宽度变了列数可能跟着变，内容高度也会变：按新的内容高度再算一次
            guard abs(content.contentHeight - contentHeight) > 0.5 else { break }
            contentHeight = content.contentHeight
        }
    }

    /// 折叠那一条实际显示的位置：底边不动，宽度用想要的宽度，高度用这一档的标题栏高，夹进那块屏幕的可用区
    private func barDisplayFrame(_ bar: CGRect, visible: CGRect) -> CGRect {
        PanelGeometry.barFrame(bar, width: desiredWidth, height: metrics.headerHeight, visible: visible)
    }

    /// 折叠、展开的动画：用系统的窗口动画 setFrame(_:display:animate:)，时长、曲线都用系统默认
    /// （2026-10-28 实测：按变化最大的那一项算，约 0.04–0.35 秒，缓入缓出）。这个调用要等动画做完才返回，
    /// 期间计时器和主线程排队的任务都不跑，所以中间帧不会刷新、扫描、保存，也不会改自动高度。
    /// 开了「减少动态效果」或面板没显示时直接到位。动画中按下的那一组鼠标事件整组丢掉（见 MouseGate）：
    /// 动画结束的时刻用 systemUptime 记，和 NSEvent.timestamp 是同一个时钟
    private func animateFrame(to rect: NSRect) {
        guard let panel else { return }
        let animate = PanelGeometry.animatesFrameChange(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, panelVisible: panel.isVisible)
        if rect != panel.frame { panel.setFrame(rect, display: true, animate: animate) }
        panel.invalidateShadow()
        lastShadowUpdate = .distantPast
        if animate { panel.mouseGate.ignoreBefore = ProcessInfo.processInfo.systemUptime }
        content?.header.refreshButtonHover()        // 按钮跟着面板挪开了，鼠标不一定还在上面（可能收不到「鼠标离开」）
    }

    private func setPanelFrame(_ rect: NSRect) {
        guard let panel else { return }
        let old = panel.frame
        let resized = abs(rect.width - old.width) > 0.5 || abs(rect.height - old.height) > 0.5
        guard resized || abs(rect.minX - old.minX) > 0.5 || abs(rect.minY - old.minY) > 0.5 else { return }
        panel.setFrame(rect, display: true)
        if resized { panel.invalidateShadow() }
    }

    // MARK: 面板

    private func makePanel() -> FloatingPanel {
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: desiredWidth, height: 160),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.isMovable = false                     // 只用我们自己的拖动：系统拖动会绕过「不出屏幕」
        panel.acceptsMouseMovedEvents = true        // 缩放热区要跟着鼠标换光标
        panel.title = "Claude 窗口用量"
        panel.delegate = self

        // 窗口的内容：最底下是毛玻璃背景，上面是面板内容，最上面是缩放热区（PanelLayers）。
        // 背景单独一层，「背景透明度」只调它，文字和卡片不变淡
        let layers = PanelLayers(width: desiredWidth, metrics: metrics)
        panel.contentView = layers.container

        let content = layers.content
        content.onCardClick = { [weak self] row in self?.focus(row) }
        // 点效率那一行：打开这个窗口的详情，看整个窗口的 ① 总览（和这一行同一组数）
        content.onEfficiencyClick = { [weak self] row in
            self?.onOpenDetail?(.window(id: row.window.id, openedAt: row.window.startedAt), .whole, .overview)
        }
        content.efficiencyState = efficiency.map { tracker in { [weak tracker] id in tracker?.state(for: id) ?? .pending } }
        content.onToggleClosed = { [weak self] in
            guard let self else { return }
            self.closedExpanded.toggle()
            self.applyCurrent(force: true)
        }
        content.contextMenu = { [weak self] in self?.makeContextMenu() }
        content.onContextMenuClosed = { [weak self] in self?.content?.header.refreshButtonHover() }
        content.header.onDoubleClick = { [weak self] in self?.toggleCollapsed() }
        content.header.onDragBegan = { [weak self] mouse in self?.beginMove(at: mouse) ?? false }
        content.header.onDragMoved = { [weak self] mouse in self?.continueInteraction(at: mouse) }
        content.header.onDragEnded = { [weak self] in self?.endInteraction() }
        content.header.settingsButton.target = self
        content.header.settingsButton.action = #selector(openSettings)
        content.header.historyButton.target = self
        content.header.historyButton.action = #selector(openHistory)
        content.header.collapseButton.target = self
        content.header.collapseButton.action = #selector(toggleCollapsed)

        let overlay = layers.overlay
        overlay.onBegin = { [weak self] edges, mouse in self?.beginResize(edges: edges, at: mouse) ?? false }
        overlay.onMove = { [weak self] mouse in self?.continueInteraction(at: mouse) }
        overlay.onEnd = { [weak self] in self?.endInteraction() }

        self.panel = panel
        self.layers = layers
        self.content = content
        self.overlay = overlay
        layers.apply(appearance, window: panel)
        applyLevel(panel)
        placeFromSaved()
        return panel
    }

    /// 按窗口层级设置面板。顺序要紧：isFloatingPanel 会改写层级，所以先设它，再设层级和 collectionBehavior
    private func applyLevel(_ panel: FloatingPanel) {
        switch level {
        case .floating:         // 总在最前（和以前一样）
            panel.isFloatingPanel = true
            panel.level = .floating
        case .normal:           // 普通窗口：会被别的窗口挡住，点它回到最前
            panel.isFloatingPanel = false
            panel.level = .normal
        case .desktop:          // 固定在桌面：桌面图标层 + 1，所有普通桌面都显示；stationary：「显示桌面」时留在原位
            panel.isFloatingPanel = false
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        }
        panel.collectionBehavior = panelCollectionBehavior(for: level)
        panel.raisesOnClick = level == .normal
        if isVisible { panel.orderFrontRegardless() }
    }

    /// 全局快捷键：面板隐藏着就显示，显示着就隐藏
    func toggleFromHotkey() { toggle() }

    /// 按记住的位置和大小放面板（启动、屏幕变化时）。没有记录、或记录所在的屏幕已经不在，就放到活动屏幕右上角。
    /// 这种自动修正只改显示、不保存，所以外接屏重新接上时面板会回到原处
    private func placeFromSaved() {
        guard let panel, let content else { return }
        let height = collapsed ? metrics.headerHeight
            : (userHeight ?? max(metrics.headerHeight, min(content.contentHeight, panel.frame.height)))
        let screens = Self.screenAreas()
        guard let placed = PanelGeometry.placement(saved: Self.loadSavedFrame(), height: height,
                                                   screens: screens, active: Self.activeScreenArea())
        else { return }
        anchor = placed.anchor
        if collapsed {
            // 折叠着重启或插拔显示器：按记住的位置折成原位，再重新往下落
            let bar = PanelGeometry.droppedBar(placed.frame, screens: screens)
            barFrame = bar
            setPanelFrame(bar)
        } else {
            barFrame = nil
            setPanelFrame(placed.frame)
        }
    }

    /// 插拔显示器、改分辨率、程序坞变化：等 0.3 秒屏幕稳定了再放（合盖、唤醒的瞬间屏幕列表可能是空的或不全）
    @objc private func screensChanged() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(screensSettled), object: nil)
        perform(#selector(screensSettled), with: nil, afterDelay: 0.3)
    }

    @objc private func screensSettled() {
        guard panel != nil else { return }
        if interaction != nil {
            pendingScreenChange = true
            return
        }
        guard !NSScreen.screens.isEmpty else { return }
        placeFromSaved()
        applyCurrent(force: true)
    }

    private func focus(_ row: WindowRow) {
        guard options.status, row.isOpen else { return }
        TerminalFocus.focus(pid: row.window.pid, tty: row.window.tty)
    }

    // MARK: 拖动：移动、调整大小

    private func beginMove(at mouse: NSPoint) -> Bool {
        guard let panel, interaction == nil, !locked else { return false }
        let screens = Self.screenAreas()
        let visible = (PanelGeometry.bestScreen(for: panel.frame, in: screens) ?? Self.activeScreenArea())?.visible
            ?? panel.frame
        // 从想要的大小算起：拖到矮的屏幕会变矮，拖回来恢复
        let height = collapsed ? metrics.headerHeight : (userHeight ?? panel.frame.height)
        let start = NSRect(x: panel.frame.minX, y: panel.frame.maxY - height, width: desiredWidth, height: height)
        begin(Interaction(kind: .move, startMouse: mouse, startFrame: start, visible: visible))
        return true
    }

    private func beginResize(edges: PanelEdges, at mouse: NSPoint) -> Bool {
        guard let panel, interaction == nil, !locked, !collapsed, !edges.isEmpty else { return false }  // 折叠时不能调大小
        let screens = Self.screenAreas()
        guard let screen = PanelGeometry.bestScreen(for: panel.frame, in: screens) ?? Self.activeScreenArea()
        else { return false }
        begin(Interaction(kind: .resize(edges), startMouse: mouse, startFrame: panel.frame, visible: screen.visible))
        return true
    }

    private func begin(_ newInteraction: Interaction) {
        interaction = newInteraction
        content?.frozenColumns = content?.columns              // 拖动中不重排列数，松手再排
    }

    private func continueInteraction(at mouse: NSPoint) {
        guard var current = interaction, let panel else { return }
        let delta = CGSize(width: mouse.x - current.startMouse.x, height: mouse.y - current.startMouse.y)
        let rect: CGRect?
        switch current.kind {
        case .move:
            rect = PanelGeometry.moved(start: current.startFrame, delta: delta, pointer: mouse, screens: Self.screenAreas())
        case .resize(let edges):
            let minSize = CGSize(width: PanelGeometry.minWidth,
                                 height: collapsed ? metrics.headerHeight : PanelGeometry.minHeight)
            rect = PanelGeometry.resized(start: current.startFrame, edges: edges, delta: delta,
                                         visible: current.visible, min: minSize)
        }
        guard let rect, rect != panel.frame else { return }
        current.changed = true
        interaction = current
        panel.setFrame(rect, display: true)
        if Date().timeIntervalSince(lastShadowUpdate) > 0.1 {          // 阴影最多每 0.1 秒重算一次
            panel.invalidateShadow()
            lastShadowUpdate = Date()
        }
    }

    private func endInteraction() {
        guard let finished = interaction, let panel, let content else { return }
        interaction = nil
        content.frozenColumns = nil                                     // 松手：按新宽度重排
        if finished.changed && collapsed {
            barFrame = panel.frame                  // 折叠着拖动那一条：只记在内存里，不保存、不改锚点
        } else if finished.changed {
            if case .resize(let edges) = finished.kind {
                if edges.contains(.left) || edges.contains(.right) { desiredWidth = panel.frame.width }
                if edges.contains(.top) || edges.contains(.bottom) { userHeight = panel.frame.height }
            }
            // 底边离可用区底边 14pt 以内就固定底边（内容变高往上长），否则固定顶边
            if let screen = PanelGeometry.bestScreen(for: panel.frame, in: Self.screenAreas()) {
                anchor = PanelGeometry.anchorAfterDrag(frame: panel.frame, visible: screen.visible)
            }
            saveFrame()
        }
        panel.invalidateShadow()
        lastShadowUpdate = .distantPast
        if pendingScreenChange {
            pendingScreenChange = false
            screensSettled()
        } else {
            applyCurrent(force: true)
        }
        if finished.changed {
            tick()                                                      // 拖动松手后立刻算一次
            SettingsRevision.shared.bump()                              // 拖过上下边以后高度固定了：设置窗口开着时跟着变
        }
    }

    // MARK: 设置（设置窗口、右键菜单共用；PanelSettingsHost）

    // 读：设置窗口每次重画时来问；改：先存，再做和原来 ⋯ 菜单一样的事，最后让设置窗口重画（SettingsRevision）

    var isLocked: Bool { locked }
    var panelLevel: PanelLevel { level }
    var fixedHeight: CGFloat? { userHeight }
    var panelDisplaySize: PanelDisplaySize { displaySize }
    var cardOptions: CardOptions { options }
    var panelRefreshSeconds: Int { refreshSeconds }

    func setPanelVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        if visible { show() } else { hide() }
    }

    /// 锁定后拖不动、调不了大小；折叠 / 展开照常
    func setLocked(_ value: Bool) {
        guard value != locked else { return }
        locked = value
        applyCurrent(force: true)
        SettingsRevision.shared.bump()
    }

    func setLevel(_ value: PanelLevel) {
        guard value != level else { return }
        level = value
        if let panel { applyLevel(panel) }
        SettingsRevision.shared.bump()
    }

    /// 拖过上下边或角以后高度就固定下来；这里回到按内容自动伸缩（最高占屏幕的 85%）
    func resetAutoHeight() {
        guard userHeight != nil else { return }
        userHeight = nil
        applyCurrent(force: true)
        SettingsRevision.shared.bump()
    }

    func setCardOptions(_ value: CardOptions) {
        guard value != options else { return }
        options = value
        options.save()
        applyCurrent(force: true)
        updateEfficiency()          // 刚打开效率那一行：不用等下一次刷新才看键
        SettingsRevision.shared.bump()
    }

    /// 面板多久算一次每个窗口的花费（只认可选的那几档）；隐藏时按同样间隔（不少于 10 秒）只记窗口开关
    func setPanelRefreshSeconds(_ seconds: Int) {
        guard PanelRefresh.choices.contains(seconds), seconds != refreshSeconds else { return }
        refreshSeconds = seconds
        scheduleTimer()
        SettingsRevision.shared.bump()
    }

    /// 换外观：存起来，马上用到面板上。标题、圆角、透明度、颜色都不改面板的位置和大小
    func setAppearance(_ value: PanelAppearance) {
        guard value != appearance else { return }
        appearance = value
        value.save()
        layers?.apply(value, window: panel)
        SettingsRevision.shared.bump()
    }

    // MARK: 右键菜单

    /// 右键（或 ⌃点按）面板弹出的菜单。每次弹出时按现在的状态现做
    func makeContextMenu() -> NSMenu {
        Self.contextMenu(locked: locked, collapsed: collapsed, target: self, appearance: panel?.appearance)
    }

    /// 右键菜单：会话历史…（2026-11-07）、设置…、锁定位置和大小（打勾 = 锁定）、折叠成一行 / 展开面板、隐藏面板、退出 Claude 用量。
    /// 选了浅色 / 深色时菜单也跟着（appearance；跟随系统时是 nil）。自检直接调这个
    static func contextMenu(locked: Bool, collapsed: Bool, target: AnyObject?, appearance: NSAppearance?) -> NSMenu {
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            return item
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("会话历史…", #selector(WindowsPanelController.openHistory)))
        menu.addItem(item("设置…", #selector(WindowsPanelController.openSettings)))
        let lock = item("锁定位置和大小", #selector(WindowsPanelController.toggleLocked))
        lock.state = locked ? .on : .off
        lock.toolTip = "锁定后不能拖动、不能调大小，防止误碰；折叠 / 展开照常"
        menu.addItem(lock)
        menu.addItem(item(collapsed ? "展开面板" : "折叠成一行", #selector(WindowsPanelController.toggleCollapsed)))
        let hide = item("隐藏面板", #selector(WindowsPanelController.hideFromMenu))
        hide.toolTip = "按 \(GlobalHotkey.shared.display)、再打开一次 App，或在菜单栏圆环的菜单里重新打开"
        menu.addItem(hide)
        menu.addItem(.separator())
        menu.addItem(item("退出 Claude 用量", #selector(WindowsPanelController.quitFromMenu)))
        menu.appearance = appearance
        return menu
    }

    @objc private func openSettings() { onOpenSettings?() }
    @objc func openHistory() { onOpenHistory?() }

    @objc private func toggleLocked() { setLocked(!locked) }

    @objc private func hideFromMenu() { hide() }

    @objc private func quitFromMenu() { NSApp.terminate(nil) }

    @objc private func toggleCollapsed() {
        if collapsed { expand() } else { collapse() }
        SettingsRevision.shared.bump()
    }

    /// 折叠（锁定时也照样）：先按固定的那条边折成一条（原位），再往下落到可用区底部上方 14pt；
    /// 只往下落。这个位置不保存，记住的展开位置不变
    private func collapse() {
        guard let panel else {
            collapsed = true
            return
        }
        let screens = Self.screenAreas()
        let original = PanelGeometry.collapsedBar(of: panel.frame, anchor: anchor ?? .top(panel.frame.maxY),
                                                  height: metrics.headerHeight)
        let bar = PanelGeometry.droppedBar(original, screens: screens)
        barFrame = bar
        collapsed = true
        // 先把内容换成折叠的样子（只剩标题栏），再从展开的位置动画到落点
        showContent(collapsed: true)
        if let screen = PanelGeometry.bestScreen(for: bar, in: screens) ?? Self.activeScreenArea() ?? screens.first {
            animateFrame(to: barDisplayFrame(bar, visible: screen.visible))
        }
        applyCurrent(force: true)                                       // 到位后按折叠状态再核一遍（位置不变）
    }

    /// 展开：以那一条现在的底边为准，往上长回记住的高度（没有就按内容）和记住的宽度；碰到可用区顶 −14pt 就往下放。
    /// 展开后的位置记成新的记住位置（锁定时也一样，锁定只管拖动和调大小）。往上长时可以和其他面板重叠
    private func expand() {
        guard let panel, let content else {
            collapsed = false
            return
        }
        let bar = barFrame ?? panel.frame
        collapsed = false
        barFrame = nil
        let screens = Self.screenAreas()
        if let screen = PanelGeometry.bestScreen(for: bar, in: screens) ?? Self.activeScreenArea() ?? screens.first {
            // 先按展开后的内容排好版（宽度不变，不会重新分列），才知道自动高度是多少；再从那一条动画到最终位置
            showContent(collapsed: false)
            let height = targetHeight(contentHeight: content.contentHeight, visible: screen.visible)
            let placed = PanelGeometry.expandedFromBar(bar, size: CGSize(width: desiredWidth, height: height),
                                                       visible: screen.visible)
            anchor = placed.anchor
            animateFrame(to: placed.frame)
        }
        applyCurrent(force: true)                                       // 到位后再核一遍（位置不变）
        saveFrame()                                                     // 动画结束才保存位置和锚点
        tick()                                                          // 展开时立刻算一次
    }

    /// 换面板显示大小：马上换字号、重排，再按现有规则摆面板。自动高度按新内容重算；拖出的高度、锚点（固定哪条边）不变，
    /// 折叠着时那一条底边不动。不保存位置、不扫窗口、没有动画
    func setDisplaySize(_ choice: PanelDisplaySize) {
        guard choice != displaySize else { return }
        displaySize = choice
        metrics = PanelMetrics(choice)
        content?.metrics = metrics
        applyCurrent(force: true)
        SettingsRevision.shared.bump()
    }
}

// MARK: - 预览图用的示例数据

func sampleWindowSnapshot(now: Date) -> WindowSnapshot {
    func row(_ n: Int, title: String, folder: String, tty: String, status: String?, statusAgo: TimeInterval,
             openedAgo: TimeInterval, endedAgo: TimeInterval? = nil, output: Int, cacheWrite: Int, cacheRead: Int,
             subagentShare: Double, agents: Int, recent: [Double], waiting: String? = nil) -> WindowRow {
        let start = now.addingTimeInterval(-openedAgo)
        let window = TrackedWindow(id: "sample-\(n)", pid: Int32(40000 + n), startedAt: start, sessions: ["sample\(n)"],
                                   cwd: "/Users/me/Documents/\(folder)", tty: tty, kind: "interactive", entrypoint: "cli",
                                   name: nil, nameSource: "derived", lastSeenAt: now,
                                   endedAt: endedAgo.map { now.addingTimeInterval(-$0) })
        var stats = WindowStats()
        stats.tokens = TokenCounts(input: 40 + n * 7, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        stats.cost = CostParts(input: Double(stats.tokens.input) * 4e-6, output: Double(output) * 20e-6,
                               cacheRead: Double(cacheRead) * 4e-6 * 0.05, cacheWrite: Double(cacheWrite) * 4e-6 * 1.25)
        stats.replies = output / 900
        stats.subagentCost = stats.cost.total * subagentShare
        stats.subagentTokens = TokenCounts(cacheRead: Int(Double(cacheRead) * subagentShare))
        stats.subagents = agents
        stats.model = "claude-opus-5-5"
        stats.title = title
        stats.perMinute = Array(repeating: 0, count: WindowStats.minutes - recent.count) + recent
        stats.lastReplyAt = now
        if endedAgo != nil { stats.background = stats.cost.total * 0.03 }
        let live = endedAgo != nil ? nil : LiveSession(
            pid: window.pid, sessionID: "sample\(n)", startedAt: start, startedMillis: Int64(start.timeIntervalSince1970 * 1000),
            cwd: window.cwd, status: status, waitingFor: waiting, statusSince: now.addingTimeInterval(-statusAgo),
            name: nil, nameSource: "derived", kind: "interactive", entrypoint: "cli")
        return WindowRow(window: window, live: live, stats: stats)
    }
    let burst: [Double] = [0, 0.12, 0.35, 0.18, 0, 0.42, 0.61, 0.3, 0.05, 0.22, 0.48, 0.9, 0.55, 0.26]
    let open = [
        row(1, title: "translate-docs skill", folder: "demo-app", tty: "ttys002", status: "busy", statusAgo: 240,
            openedAgo: 6.5 * 3600, output: 1_900_000, cacheWrite: 9_000_000, cacheRead: 360_000_000,
            subagentShare: 0.61, agents: 3, recent: burst),
        row(2, title: "slides-export.pdf notes", folder: "sample-project", tty: "ttys003", status: "idle", statusAgo: 720,
            openedAgo: 6.4 * 3600, output: 880_000, cacheWrite: 4_100_000, cacheRead: 140_000_000,
            subagentShare: 0.22, agents: 1, recent: [0.2, 0.1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        row(3, title: "API design notes", folder: "example-service", tty: "ttys005", status: "busy", statusAgo: 30,
            openedAgo: 6 * 3600, output: 420_000, cacheWrite: 1_600_000, cacheRead: 61_000_000,
            subagentShare: 0, agents: 0, recent: [0, 0, 0.05, 0.08, 0.04, 0.11, 0.09]),
        row(4, title: "终端窗口 token 费用看板", folder: "~", tty: "ttys009", status: "idle", statusAgo: 90,
            openedAgo: 1.2 * 3600, output: 130_000, cacheWrite: 600_000, cacheRead: 15_000_000,
            subagentShare: 0, agents: 0, recent: [0.03, 0.06, 0.02]),
        // 标题和文件夹都很长：看窄宽度下的截断
        row(7, title: "Translate all reference documents into a bilingual PDF and check every table and chart",
            folder: "long-sample-project-folder-name-for-truncation-checks", tty: "ttys011", status: "waiting",
            statusAgo: 180, openedAgo: 2.5 * 3600, output: 640_000, cacheWrite: 2_400_000, cacheRead: 88_000_000,
            subagentShare: 0.35, agents: 2, recent: [0.1, 0.25, 0.4, 0.15, 0.05], waiting: "permission prompt"),
    ]
    let closed = [
        row(5, title: "two PDF files", folder: "demo-reports", tty: "ttys006", status: nil, statusAgo: 0,
            openedAgo: 5 * 3600, endedAgo: 1800, output: 300_000, cacheWrite: 1_200_000, cacheRead: 30_000_000,
            subagentShare: 0, agents: 0, recent: []),
        row(6, title: "Claude 使用百分比监看应用", folder: "~", tty: "ttys004", status: nil, statusAgo: 0,
            openedAgo: 7 * 3600, endedAgo: 5400, output: 260_000, cacheWrite: 1_000_000, cacheRead: 27_000_000,
            subagentShare: 0, agents: 0, recent: []),
    ]
    return WindowSnapshot(open: open, closed: closed, computedAt: now)
}

/// 预览图：跨天和共用会话（2026-11-06，--render 的 panel-labels）。在 sampleWindowSnapshot 上改：
/// 第 2 张卡片（Lecture3）前一天 20:00 就打开了，昨天花了 $44.10；第 4、5 张同时开着、用同一个会话，两个都开着时的回复
/// 算给后打开的第 4 张；「今天已关闭」第 1 个前一天就打开了、文件夹名很长。其余照旧（都只在今天）
func sampleWindowSnapshotWithLabels(now: Date) -> WindowSnapshot {
    var snap = sampleWindowSnapshot(now: now)
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
    func with(_ row: WindowRow, startedAt: Date? = nil, sessions: [String]? = nil, cwd: String? = nil,
              _ change: (inout WindowStats) -> Void) -> WindowRow {
        var stats = row.stats
        change(&stats)
        let w = row.window
        let window = TrackedWindow(id: w.id, pid: w.pid, startedAt: startedAt ?? w.startedAt, sessions: sessions ?? w.sessions,
                                   cwd: cwd ?? w.cwd, tty: w.tty, kind: w.kind, entrypoint: w.entrypoint, name: w.name,
                                   nameSource: w.nameSource, lastSeenAt: w.lastSeenAt, endedAt: w.endedAt)
        return WindowRow(window: window, live: row.live, stats: stats)
    }
    snap.open = snap.open.map { with($0) { $0.dayTotals = [today: $0.total] } }
    snap.closed = snap.closed.map { with($0) { $0.dayTotals = [today: $0.total] } }
    if snap.open.count > 1 {
        snap.open[1] = with(snap.open[1], startedAt: yesterday.addingTimeInterval(20 * 3600)) {
            $0.dayTotals = [yesterday: 44.10, today: $0.total - 44.10]
        }
    }
    if snap.open.count > 4 {
        let newer = snap.open[3], older = snap.open[4]          // 第 4 张 1.2 小时前打开，第 5 张 2.5 小时前
        let from = newer.window.startedAt.addingTimeInterval(-1)
        snap.open[3] = with(newer, sessions: ["sample-shared"]) {
            $0.sharings = [WindowSharing(otherID: older.window.id, session: "sample-shared", from: from, to: now,
                                         repliesHere: 14, repliesThere: 0)]
        }
        snap.open[4] = with(older, sessions: ["sample-shared"]) {
            $0.sharings = [WindowSharing(otherID: newer.window.id, session: "sample-shared", from: from, to: now,
                                         repliesHere: 0, repliesThere: 14)]
            $0.perMinute = Array(repeating: 0, count: WindowStats.minutes)   // 两个都开着以后的回复都算给了第 4 张
        }
    }
    if let first = snap.closed.first {
        // 文件夹名很长：看窄的时候截断的是文件夹，关闭时间和开了多久完整显示
        snap.closed[0] = with(first, startedAt: yesterday.addingTimeInterval(22 * 3600),
                              cwd: "/Users/me/Documents/demo-reports-with-a-long-folder-name") {
            $0.dayTotals = [yesterday: $0.total * 0.3, today: $0.total * 0.7]
        }
    }
    return snap
}

// MARK: - 自检（--selftest）：卡片在各种宽度下的排版

/// 最坏情况的数据：长标题、长文件夹、$999.99 和 $12,345、「等你操作 23 小时」、最长的 token 和子代理行，12 张卡片
func worstCaseWindowSnapshot(now: Date) -> WindowSnapshot {
    func row(_ n: Int, cost: Double, open: Bool) -> WindowRow {
        let start = now.addingTimeInterval(-26 * 3600)
        let cwd = "/Users/me/Documents/Example_Projects/Sample_Work/long-sample-project-folder-name-\(n)"
        let window = TrackedWindow(id: "worst-\(n)", pid: Int32(50000 + n), startedAt: start, sessions: ["worst\(n)"],
                                   cwd: cwd, tty: "ttys0\(n)", kind: "interactive", entrypoint: "cli", name: nil,
                                   nameSource: "derived", lastSeenAt: now,
                                   endedAt: open ? nil : now.addingTimeInterval(-600))
        var stats = WindowStats()
        stats.tokens = TokenCounts(input: 471_000, output: 132_000_000, cacheRead: 3_600_000_000, cacheWrite: 90_000_000)
        stats.cost = CostParts(input: 0, output: cost, cacheRead: 0, cacheWrite: 0)
        stats.replies = 9999
        stats.subagentCost = cost
        stats.subagentTokens = TokenCounts(cacheRead: 3_600_000_000)
        stats.subagents = 12
        stats.title = "Translate all reference documents in part \(n) into a bilingual PDF and check every formula and chart"
        stats.perMinute = Array(repeating: 12.34, count: WindowStats.minutes)
        let live = open ? LiveSession(pid: window.pid, sessionID: "worst\(n)", startedAt: start,
                                      startedMillis: Int64(start.timeIntervalSince1970 * 1000), cwd: cwd,
                                      status: "waiting", waitingFor: "permission prompt",
                                      statusSince: now.addingTimeInterval(-(23 * 3600 + 120)),
                                      name: nil, nameSource: "derived", kind: "interactive", entrypoint: "cli") : nil
        return WindowRow(window: window, live: live, stats: stats)
    }
    let open = (1...12).map { row($0, cost: $0 % 2 == 0 ? 999.99 : 12_345, open: true) }
    let closed = (13...14).map { row($0, cost: 999.99, open: false) }
    return WindowSnapshot(open: open, closed: closed, computedAt: now)
}

/// 在 300 / 340 / 480 / 720 / 1000pt 宽下排最坏情况的卡片：不重叠、不出界、金额和状态不截断、内容不比可视区宽；
/// 分列、拖动中冻结列数、「始终显示滚动条」。前面这些按标准档；然后每个显示大小（标准、小、更小）再核对截断、高度、
/// 字放得下、分列、按钮不在热区里，以及换档后和直接按那一档新建的一样。最后打印排版耗时（超过 16ms 只警告，不算失败）
@MainActor
func runPanelLayoutSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let now = Date()
    let snapshot = worstCaseWindowSnapshot(now: now)
    let tolerance: CGFloat = 0.5

    func problems(in card: WindowCardView) -> [String] {
        var found: [String] = []
        let width = card.bounds.width
        let parts: [(String, NSView)] = [("标题", card.titleLabel), ("金额", card.costLabel), ("文件夹", card.detailLabel),
                                         ("状态", card.statusLabel), ("曲线", card.spark), ("速度", card.rateLabel),
                                         ("token 构成", card.mixLabel), ("子代理", card.agentLabel)]
        let pad = card.pad, gap = card.partGap
        for (name, view) in parts where !view.isHidden {
            if view.frame.width < 0 { found.append("\(name)宽度为负") }
            if view.frame.minX < pad - tolerance || view.frame.maxX > width - pad + tolerance { found.append("\(name)出界") }
        }
        if card.titleLabel.frame.maxX > card.costLabel.frame.minX - gap + tolerance { found.append("标题压到金额") }
        if !card.statusLabel.isHidden, card.detailLabel.frame.maxX > card.statusLabel.frame.minX - gap + tolerance {
            found.append("文件夹压到状态")
        }
        if !card.rateLabel.isHidden, card.spark.frame.maxX > card.rateLabel.frame.minX - card.metrics.pt(10) + tolerance {
            found.append("曲线压到速度")
        }
        if card.costLabel.frame.width + tolerance < fittingWidth(card.costLabel) { found.append("金额被截断") }
        if !card.statusLabel.isHidden, card.statusLabel.frame.width + tolerance < fittingWidth(card.statusLabel) {
            found.append("状态被截断")
        }
        return found
    }
    func problems(in row: ClosedRowView) -> [String] {
        var found: [String] = []
        let width = row.bounds.width
        for (name, view) in [("已关闭的标题", row.titleLabel), ("已关闭的金额", row.costLabel),
                             ("已关闭的说明", row.detailLabel), ("已关闭的关闭时间", row.timeLabel),
                             ("已关闭的跨天说明", row.noteLabel)] as [(String, NSView)] where !view.isHidden {
            if view.frame.width < 0 { found.append("\(name)宽度为负") }
            if view.frame.maxX > width - row.metrics.cardPad + tolerance { found.append("\(name)出界") }
        }
        if row.titleLabel.frame.maxX > row.costLabel.frame.minX - row.metrics.pt(8) + tolerance {
            found.append("已关闭的标题压到金额")
        }
        return found
    }
    /// 标题栏：合计不压 ⚙ 按钮、不截断；「Claude 窗口」完整
    func headerProblems(_ header: PanelHeaderView) -> [String] {
        var found: [String] = []
        if header.summaryLabel.frame.maxX > header.settingsButton.frame.minX - header.metrics.pt(6) + tolerance {
            found.append("合计压到按钮")
        }
        if header.summaryLabel.frame.width + tolerance < fittingWidth(header.summaryLabel) { found.append("合计被截断") }
        if header.titleLabel.frame.width + tolerance < fittingWidth(header.titleLabel) { found.append("标题栏标题被截断") }
        return found
    }
    /// 卡片里各行从上到下不重叠，最后一行在卡片里
    func verticalProblems(in card: WindowCardView) -> [String] {
        let rows: [[NSView]] = [[card.titleLabel, card.costLabel], [card.detailLabel, card.statusLabel], [card.todayLabel],
                                [card.sharedLabel], [card.spark, card.rateLabel], [card.mixLabel], [card.agentLabel],
                                [card.efficiencyLabel, card.efficiencyBar, card.suspiciousLabel]]
        var found: [String] = []
        var bottom: CGFloat = 0
        for (i, row) in rows.enumerated() {
            let shown = row.filter { !$0.isHidden }
            guard let top = shown.map(\.frame.minY).min(), let rowBottom = shown.map(\.frame.maxY).max() else { continue }
            if top < bottom - tolerance { found.append("第 \(i + 1) 行压到上一行") }
            bottom = rowBottom
        }
        if bottom > card.bounds.height + tolerance { found.append("最后一行出了卡片") }
        return found
    }
    /// 看得见的标签：框高不比字需要的高度矮（不会切掉字的上下），字号不小于这一档最小的字号；速度不截断
    func fitProblems(in view: PanelContentView, minFont: CGFloat) -> [String] {
        var labels: [(String, NSTextField)] = [("标题栏标题", view.header.titleLabel), ("标题栏合计", view.header.summaryLabel),
                                               ("今天已关闭", view.closedHeader.label)]
        var found: [String] = []
        if let card = view.cardViewsInOrder.first {
            labels += [("标题", card.titleLabel), ("金额", card.costLabel), ("文件夹", card.detailLabel),
                       ("状态", card.statusLabel), ("速度", card.rateLabel), ("token 构成", card.mixLabel),
                       ("子代理", card.agentLabel), ("有效率", card.efficiencyLabel), ("可疑轮次", card.suspiciousLabel)]
            if !card.rateLabel.isHidden, card.rateLabel.frame.width + tolerance < fittingWidth(card.rateLabel) {
                found.append("速度被截断")
            }
        }
        if let row = view.closedRows.first {
            labels += [("已关闭的标题", row.titleLabel), ("已关闭的金额", row.costLabel), ("已关闭的说明", row.detailLabel)]
        }
        for (name, label) in labels where !label.isHidden {
            if label.frame.height + tolerance < (label.cell?.cellSize.height ?? 0) { found.append("\(name)框太矮") }
            if (label.font?.pointSize ?? 0) < minFont - 0.01 { found.append("\(name)字号太小") }
        }
        return found
    }
    /// 排版的「指纹」：内容高、列表、标题栏、「今天已关闭」、各卡片和已关闭行里每个部件的位置大小和字号
    func layoutSignature(_ view: PanelContentView) -> [String] {
        let header = view.header
        var parts = ["内容高 \(view.contentHeight)", "列表 \(view.list.frame)", "标题栏 \(header.frame)",
                     "今天已关闭 \(view.closedHeader.frame) \(view.closedHeader.label.frame) "
                        + "\(view.closedHeader.label.font?.pointSize ?? 0)"]
        for label in [header.titleLabel, header.summaryLabel] { parts.append("\(label.frame) \(label.font?.pointSize ?? 0)") }
        for button in header.buttons { parts.append("\(button.frame)") }
        for card in view.cardViewsInOrder {
            parts.append("卡片 \(card.frame)")
            for sub in card.subviews { parts.append("\(sub.frame)") }
            for label in [card.titleLabel, card.costLabel, card.detailLabel, card.statusLabel, card.rateLabel,
                          card.mixLabel, card.agentLabel] { parts.append("\(label.font?.pointSize ?? 0)") }
        }
        for row in view.closedRows {
            parts.append("已关闭 \(row.frame)")
            for sub in row.subviews { parts.append("\(sub.frame)") }
        }
        return parts
    }
    func num(_ value: CGFloat) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", Double(value))
    }

    for width in [300, 340, 480, 720, 1000] as [CGFloat] {
        let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        _ = content.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
        let found = Set(content.cardViewsInOrder.flatMap { problems(in: $0) } + content.closedRows.flatMap { problems(in: $0) })
        let w = Int(width)
        check("\(w)pt（\(content.columns) 列）：文字不重叠、不出界，金额和状态不截断"
              + (found.isEmpty ? "" : "：" + found.sorted().joined(separator: "、")), found.isEmpty)
        let header = content.header
        check("\(w)pt：标题栏合计不压按钮、不截断",
              header.summaryLabel.frame.maxX <= header.settingsButton.frame.minX - header.metrics.pt(6) + tolerance
              && header.summaryLabel.frame.width + tolerance >= fittingWidth(header.summaryLabel))
        check("\(w)pt：内容不比可视区宽", content.list.frame.width <= content.scroll.contentSize.width + tolerance)
    }

    let wide = PanelContentView(frame: NSRect(x: 0, y: 0, width: 720, height: 600))
    _ = wide.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    let wideCards = wide.cardViewsInOrder
    let lastCardBottom = wideCards.map(\.frame.maxY).max() ?? 0
    check("720pt：两列按行排（第 1、2 张同一行，第 3 张在下一行）；「今天已关闭」宽 704、在所有卡片下面",
          wide.columns == 2 && wideCards.count == 12
          && wideCards[0].frame.minY == wideCards[1].frame.minY && wideCards[2].frame.minY > wideCards[0].frame.minY
          && wideCards[0].frame.minX < wideCards[1].frame.minX
          && wide.closedHeader.frame.width == 704 && wide.closedHeader.frame.minY >= lastCardBottom)

    let frozen = PanelContentView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
    _ = frozen.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    let columnsBefore = frozen.columns
    frozen.frozenColumns = frozen.columns
    frozen.setFrameSize(NSSize(width: 500, height: 600))
    let firstCard = frozen.cardViewsInOrder[0]
    check("拖动中列数冻结：700pt 两列拖到 500pt 仍两列，卡片保持 284、内容宽 590（右边暂时被裁掉）",
          columnsBefore == 2 && firstCard.frame.width == 284 && frozen.list.frame.width == 590)
    frozen.frozenColumns = nil
    check("松手后重排：一列，卡片 484、内容宽 500",
          frozen.columns == 1 && firstCard.frame.width == 484 && frozen.list.frame.width == 500)

    let legacy = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 300))
    legacy.scroll.scrollerStyle = .legacy
    _ = legacy.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    check("「始终显示滚动条」时按可视区宽度排（可视区 \(Int(legacy.scroll.contentSize.width))pt，内容 \(Int(legacy.list.frame.width))pt）",
          legacy.list.frame.width <= legacy.scroll.contentSize.width + tolerance)

    let collapsedView = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 600))
    check("折叠时只剩标题栏（36pt）",
          collapsedView.apply(snapshot, options: CardOptions(), collapsed: true, closedExpanded: false, now: now) == 36)

    // 面板显示大小：小、更小两档在各宽度下的截断和标题栏（标准档就是上面那些）
    for size in [PanelDisplaySize.small, .smaller] {
        let m = PanelMetrics(size)
        for width in [300, 340, 480, 720, 1000] as [CGFloat] {
            let view = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 600), metrics: m)
            _ = view.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
            var found = Set(view.cardViewsInOrder.flatMap { problems(in: $0) } + view.closedRows.flatMap { problems(in: $0) })
            found.formUnion(headerProblems(view.header))
            if view.list.frame.width > view.scroll.contentSize.width + tolerance { found.insert("内容比可视区宽") }
            check("\(size.shortTitle) \(Int(width))pt（\(view.columns) 列）：文字不重叠、不出界，金额和状态不截断；"
                  + "标题栏标题和合计完整、不压按钮；内容不比可视区宽"
                  + (found.isEmpty ? "" : "：" + found.sorted().joined(separator: "、")), found.isEmpty)
        }
    }

    // 每一档（标准、小、更小）：高度、字放得下、分列
    let expectedHeights: [PanelDisplaySize: (full: CGFloat, bare: CGFloat, bar: CGFloat)] =
        [.standard: (111, 53, 36), .small: (100, 48, 32), .smaller: (89, 42, 29)]
    let thresholds: [PanelDisplaySize: (two: CGFloat, three: CGFloat)] =
        [.standard: (662, 988), .small: (595, 888), .smaller: (529, 790)]
    for size in PanelDisplaySize.allCases.reversed() {
        let m = PanelMetrics(size)
        func laidOut(_ width: CGFloat, options: CardOptions = CardOptions(), collapsed: Bool = false) -> PanelContentView {
            let view = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 600), metrics: m)
            _ = view.apply(snapshot, options: options, collapsed: collapsed, closedExpanded: true, now: now)
            return view
        }
        let name = size.shortTitle
        guard let e = expectedHeights[size], let t = thresholds[size] else { continue }

        // 原来的四项（效率那一行 2026-11-07 加的，另外在「效率那一行」那组测，这里关掉，高度和原来一样）
        let full = laidOut(340, options: CardOptions(efficiency: false))
        let bare = laidOut(340, options: CardOptions(status: false, rate: false, tokenMix: false, subagents: false, efficiency: false))
        let bar = laidOut(340, collapsed: true)
        let rowProblems = Set(full.cardViewsInOrder.flatMap { verticalProblems(in: $0) })
        let fullHeights = Set(full.cardViewsInOrder.map(\.frame.height)), bareHeights = Set(bare.cardViewsInOrder.map(\.frame.height))
        check("\(name)：卡片高 四项全开 \(num(e.full))、四项全关 \(num(e.bare))；各行上下不重叠、都在卡片里；"
              + "折叠时只剩标题栏 \(num(e.bar))；内容高 = 标题栏 + 1 + 列表高"
              + "（实际 \(fullHeights.map(num).sorted().joined(separator: "/"))、\(bareHeights.map(num).sorted().joined(separator: "/"))、"
              + "\(num(bar.contentHeight))）"
              + (rowProblems.isEmpty ? "" : "：" + rowProblems.sorted().joined(separator: "、")),
              fullHeights == [e.full] && bareHeights == [e.bare] && rowProblems.isEmpty
              && bar.contentHeight == e.bar && bar.header.frame.height == e.bar
              && full.contentHeight == m.headerHeight + 1 + full.list.frame.height)

        let minFont = m.fontSize(11)
        let fit = Set(fitProblems(in: laidOut(340), minFont: minFont) + fitProblems(in: laidOut(300), minFont: minFont))
        check("\(name)：每个标签的框高放得下字（不切掉字的上下），速度不截断，字号不小于 \(num(minFont))pt"
              + (fit.isEmpty ? "" : "：" + fit.sorted().joined(separator: "、")), fit.isEmpty)

        let counts = [t.two - 1, t.two, t.three - 1, t.three].map { laidOut($0).columns }
        let twoUp = laidOut(t.two)
        let cards = twoUp.cardViewsInOrder
        let lastBottom = cards.map(\.frame.maxY).max() ?? 0
        let byRows = cards.count == 12 && cards[0].frame.minY == cards[1].frame.minY
            && cards[2].frame.minY > cards[0].frame.minY && cards[0].frame.minX < cards[1].frame.minX
            && twoUp.closedHeader.frame.width == t.two - m.inset * 2 && twoUp.closedHeader.frame.minY >= lastBottom
        check("\(name)：\(num(t.two - 1)) / \(num(t.two)) / \(num(t.three - 1)) / \(num(t.three))pt → 1 / 2 / 2 / 3 列"
              + "（实际 \(counts.map(String.init).joined(separator: " / "))）；两列时按行排，「今天已关闭」整宽、在所有卡片下面",
              counts == [1, 2, 2, 3] && byRows)
    }

    // 标题栏三个按钮在每一档都不和缩放热区重叠（热区是边 6pt、角 14pt，不随显示大小变）
    var hotButtons = Set<String>()
    for size in PanelDisplaySize.allCases {
        for width in [300, 1000] as [CGFloat] {
            let view = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 400), metrics: PanelMetrics(size))
            _ = view.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
            let header = view.header
            for (name, button) in [("↗", header.historyButton), ("⚙", header.settingsButton), ("▾", header.collapseButton)] {
                let f = button.convert(button.bounds, to: view)            // 内容视图的坐标：原点左上角、y 向下
                let corners = [CGPoint(x: f.minX + 0.5, y: f.minY + 0.5), CGPoint(x: f.maxX - 0.5, y: f.minY + 0.5),
                               CGPoint(x: f.minX + 0.5, y: f.maxY - 0.5), CGPoint(x: f.maxX - 0.5, y: f.maxY - 0.5)]
                for p in corners {
                    let inPanel = CGPoint(x: p.x, y: view.bounds.height - p.y)     // 热区用原点左下角、y 向上
                    if !PanelGeometry.hitEdges(at: inPanel, size: view.bounds.size, collapsed: false).isEmpty {
                        hotButtons.insert("\(size.shortTitle) \(Int(width))pt \(name)")
                    }
                }
            }
        }
    }
    check("各档 ⚙、▾ 按钮的四角都不在缩放热区里（300、1000pt 宽）"
          + (hotButtons.isEmpty ? "" : "：" + hotButtons.sorted().joined(separator: "、")), hotButtons.isEmpty)

    // 换档：标准 → 更小，和直接按更小新建的一样；再换回标准，和原来一样
    let switched = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 600))
    _ = switched.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    let standardLayout = layoutSignature(switched)
    switched.metrics = PanelMetrics(.smaller)
    _ = switched.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    let switchedLayout = layoutSignature(switched)
    let fresh = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 600), metrics: PanelMetrics(.smaller))
    _ = fresh.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    switched.metrics = .standard
    _ = switched.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    check("换档：标准切到更小后的排版（各部件位置大小、字号、标题栏、内容高）和直接按更小新建的一样；切回标准和原来一样",
          switchedLayout == layoutSignature(fresh) && layoutSignature(switched) == standardLayout
          && switchedLayout != standardLayout)

    // 标题栏按钮的样式：每档的按钮和图标大小；平时、悬停、按下画出来的圆底和图标颜色
    var buttonProblems: [String] = []
    let buttonSizes: [(PanelDisplaySize, CGFloat, CGFloat)] = [(.standard, 22, 12), (.small, 20, 11), (.smaller, 18, 10)]
    for (size, side, icon) in buttonSizes {
        let view = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 400), metrics: PanelMetrics(size))
        _ = view.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
        let header = view.header
        for button in header.buttons {
            if button.frame.width != side || button.frame.height != side {
                buttonProblems.append("\(size.shortTitle)按钮不是 \(num(side))pt")
            }
            if button.iconPointSize != icon { buttonProblems.append("\(size.shortTitle)图标不是 \(num(icon))pt") }
        }
    }
    // 离中心 8pt 的一点（避开图标）的不透明度：平时 0、悬停 16%、按下 32%
    let probe = panelButton("gearshape", "自检")
    func circleAlpha() -> CGFloat {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 22, pixelsHigh: 22, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let aqua = NSAppearance(named: .aqua) else { return -1 }
        aqua.performAsCurrentDrawingAppearance { probe.cacheDisplay(in: probe.bounds, to: rep) }
        return rep.colorAt(x: 11, y: 3)?.alphaComponent ?? -1
    }
    let restAlpha = circleAlpha(), restGray = probe.contentTintColor == .secondaryLabelColor
    probe.hovering = true
    let hoverAlpha = circleAlpha(), hoverAccent = probe.contentTintColor == .controlAccentColor
    probe.isHighlighted = true
    let pressedAlpha = circleAlpha()
    probe.isHighlighted = false
    probe.hovering = false
    let backGray = probe.contentTintColor == .secondaryLabelColor
    if !(restAlpha >= 0 && restAlpha < 0.02) || !restGray { buttonProblems.append("平时不是灰色图标、无背景") }
    if abs(hoverAlpha - 0.16) > 0.02 || !hoverAccent { buttonProblems.append("悬停不是强调色图标、16% 圆底") }
    if abs(pressedAlpha - 0.32) > 0.02 { buttonProblems.append("按下不是 32% 圆底") }
    if !backGray { buttonProblems.append("移开后没变回灰色") }
    check("标题栏按钮：标准 / 小 / 更小 22 / 20 / 18pt、图标 12 / 11 / 10pt；平时灰色无背景，悬停强调色图标加 16% 圆底，"
          + "按下 32%，移开变回灰色（实际圆底 \(String(format: "%.2f / %.2f / %.2f", restAlpha, hoverAlpha, pressedAlpha))）"
          + (buttonProblems.isEmpty ? "" : "：" + buttonProblems.joined(separator: "、")), buttonProblems.isEmpty)

    // 排版耗时：拖动调整大小时每一帧只走这一步
    let timing = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 600))
    _ = timing.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: true, now: now)
    let widths: [CGFloat] = [300, 420, 560, 700, 840, 980, 660, 380]
    let started = DispatchTime.now().uptimeNanoseconds
    for i in 0..<100 { timing.setFrameSize(NSSize(width: widths[i % widths.count], height: 600)) }
    let average = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6 / 100
    print(String(format: "排版耗时：12 张卡片重排一次平均 %.2f ms", average)
          + (average > 16 ? "（警告：超过 16ms 一帧，拖动时可能卡顿）" : ""))

    print(ok ? "卡片排版全部通过" : "卡片排版有失败")
    return ok
}

// MARK: - 自检（--selftest）：标题栏按钮、标题、外观、右键菜单（2026-11-05 加设置窗口时）

@MainActor
func runPanelChromeSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let now = Date()
    let snapshot = worstCaseWindowSnapshot(now: now)
    let tolerance: CGFloat = 0.5

    // 标题栏右边是 ↗ ⚙ ▾ 三个按钮（↗ 是 2026-11-07 会话历史窗口做好以后加的）
    let view = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 400))
    _ = view.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    let header = view.header
    let buttonCount = header.subviews.filter { $0 is NSButton }.count
    let expanded = (header.collapseSymbol, header.collapseButton.toolTip)
    _ = view.apply(snapshot, options: CardOptions(), collapsed: true, closedExpanded: false, now: now)
    let folded = (header.collapseSymbol, header.collapseButton.toolTip)
    check("标题栏有 ↗ ⚙ ▾ 三个按钮：▾ 在最右（离右边 8pt），⚙ 在它左边，↗ 在 ⚙ 左边；提示「会话历史」「打开设置」「折叠」；"
          + "折叠后 ▾ 的箭头朝右、提示「展开」",
          buttonCount == 3 && header.collapseButton.frame.maxX == header.bounds.width - 8
          && header.settingsButton.frame.maxX < header.collapseButton.frame.minX
          && header.historyButton.frame.maxX < header.settingsButton.frame.minX
          && header.historyButton.toolTip == "会话历史"
          && header.settingsButton.toolTip == "打开设置" && expanded == ("chevron.down", "折叠")
          && folded == ("chevron.right", "展开"))

    // 标题（设置「外观」）：短的完整显示；太长时截断标题，合计始终完整、不压 ⚙；清空时合计挪到最左边。三档、两种宽度
    var titleProblems = Set<String>()
    for size in PanelDisplaySize.allCases {
        let m = PanelMetrics(size)
        for width in [300, 340] as [CGFloat] {
            let v = PanelContentView(frame: NSRect(x: 0, y: 0, width: width, height: 400), metrics: m)
            _ = v.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
            let h = v.header
            let name = "\(size.shortTitle) \(Int(width))pt"
            func summaryOK() -> Bool {
                h.summaryLabel.frame.width + tolerance >= fittingWidth(h.summaryLabel)
                    && h.summaryLabel.frame.maxX <= h.historyButton.frame.minX - m.pt(6) + tolerance
            }
            h.titleText = "🤖 我的窗口"
            // 2026-11-07 标题栏多了 ↗：标准档最窄（300pt）、合计最长时放不下短标题，按规则截断标题（合计照样完整），别的情况都完整显示
            let roomless = size == .standard && width == 300
            if (!roomless && h.titleLabel.frame.width + tolerance < fittingWidth(h.titleLabel)) || !summaryOK()
                || h.titleLabel.frame.maxX + m.pt(8) > h.summaryLabel.frame.minX + tolerance {
                titleProblems.insert("\(name) 短标题")
            }
            h.titleText = String(repeating: "很长很长的标题", count: 8)
            if h.titleLabel.frame.width >= fittingWidth(h.titleLabel) || !summaryOK()
                || h.titleLabel.frame.maxX + m.pt(8) > h.summaryLabel.frame.minX + tolerance {
                titleProblems.insert("\(name) 长标题")
            }
            h.titleText = ""
            if !h.titleLabel.isHidden || h.summaryLabel.frame.minX != m.pt(14) || !summaryOK() {
                titleProblems.insert("\(name) 没有标题")
            }
        }
    }
    check("标题：短的完整显示（标准档 300pt、合计最长时放不下，按规则截断）；太长时标题以「…」截断，窗口数和合计完整、不压 ↗；清空时合计从标题的位置开始（三档 × 300、340pt）"
          + (titleProblems.isEmpty ? "" : "：" + titleProblems.sorted().joined(separator: "、")), titleProblems.isEmpty)

    // 外观用到面板上：透明度只调背景那一层、圆角、深浅色、标题、曲线颜色；默认就是原来的样子
    let layers = PanelLayers(width: 340, metrics: .standard)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 400), styleMask: [.borderless],
                          backing: .buffered, defer: true)
    window.contentView = layers.container
    _ = layers.content.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    layers.apply(PanelAppearance(), window: window)
    let cards = layers.content.cardViewsInOrder
    check("默认外观和原来一样：背景不透明、圆角 12（遮罩 25×25）、标题「Claude 窗口」、窗口跟着系统的深浅色、曲线是默认的蓝色",
          layers.background.alphaValue == 1 && layers.background.cornerRadius == 12
          && layers.background.maskImage?.size == NSSize(width: 25, height: 25) && layers.content.cornerRadius == 12
          && layers.content.header.titleText == "Claude 窗口" && window.appearance == nil && !cards.isEmpty
          && cards.allSatisfy { $0.sparkColor == costBarColor })

    var a = PanelAppearance()
    a.backgroundOpacity = 0.4
    a.cornerRadius = 20
    a.theme = .dark
    a.emoji = "🤖"
    a.sparkColor = "#FF5C8A"
    layers.apply(a, window: window)
    let pink = PanelAppearance.color(hex: "#FF5C8A")
    let fresh = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 400))
    fresh.sparkColor = pink ?? costBarColor
    _ = fresh.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    check("透明度 40%：只有背景那一层变淡，面板内容和缩放热区不变淡、也不在背景里面（文字不变淡）；"
          + "从下到上依次是背景、内容、缩放热区",
          abs(layers.background.alphaValue - 0.4) < 0.001 && layers.content.alphaValue == 1 && layers.overlay.alphaValue == 1
          && !layers.content.isDescendant(of: layers.background)
          && layers.container.subviews == [layers.background, layers.content, layers.overlay])
    check("圆角 20：遮罩 41×41，边框和提示线也按 20；深色：窗口是深色；标题「🤖 Claude 窗口」；"
          + "曲线颜色：已有的卡片马上换、之后新建的卡片也用它",
          layers.background.cornerRadius == 20 && layers.background.maskImage?.size == NSSize(width: 41, height: 41)
          && layers.content.cornerRadius == 20 && layers.overlay.cornerRadius == 20
          && window.appearance?.name == .darkAqua && layers.content.header.titleText == "🤖 Claude 窗口"
          && pink != nil && cards.allSatisfy { $0.sparkColor == pink }
          && !fresh.cardViewsInOrder.isEmpty && fresh.cardViewsInOrder.allSatisfy { $0.sparkColor == pink })
    a.cornerRadius = 0
    a.theme = .light
    layers.apply(a, window: window)
    let square = layers.background.cornerRadius == 0 && layers.background.maskImage?.size == NSSize(width: 1, height: 1)
    let light = window.appearance?.name == .aqua
    layers.apply(PanelAppearance(), window: window)
    check("圆角 0 是直角（遮罩 1×1）；浅色：窗口是浅色；改回默认又全部恢复",
          square && light && window.appearance == nil && layers.background.alphaValue == 1
          && layers.background.cornerRadius == 12 && cards.allSatisfy { $0.sparkColor == costBarColor })

    // 右键菜单（换掉了原来的 ⋯ 菜单和 ✕）
    let plain = WindowsPanelController.contextMenu(locked: false, collapsed: false, target: nil, appearance: nil)
    let other = WindowsPanelController.contextMenu(locked: true, collapsed: true, target: nil,
                                                   appearance: NSAppearance(named: .darkAqua))
    let titles = plain.items.map { $0.isSeparatorItem ? "—" : $0.title }
    check("右键菜单：会话历史… / 设置… / 锁定位置和大小 / 折叠成一行 / 隐藏面板 / — / 退出 Claude 用量（实际 \(titles.joined(separator: " / "))）；"
          + "锁定时打勾，折叠时是「展开面板」；选了深色时菜单也是深色",
          titles == ["会话历史…", "设置…", "锁定位置和大小", "折叠成一行", "隐藏面板", "—", "退出 Claude 用量"]
          && plain.items[2].state == .off && other.items[2].state == .on && other.items[3].title == "展开面板"
          && plain.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.action != nil }
          && plain.appearance == nil && other.appearance?.name == .darkAqua)

    print(ok ? "标题栏、外观和右键菜单全部通过" : "标题栏、外观和右键菜单有失败")
    return ok
}

// MARK: - 自检：卡片上的累计、跨天和共用会话（2026-11-06）

/// 卡片、标题栏、「今天已关闭」上的“累计”“跨 N 天”“其中今天”“与另一窗口共用会话”。用示例数据，不读真实的记录
@MainActor
func runCardLabelsSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    let now = Date()
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
    let snapshot = sampleWindowSnapshot(now: now)
    guard snapshot.open.count >= 2, let closedSample = snapshot.closed.first else {
        print("失败  示例数据不够"); return false
    }
    func with(_ row: WindowRow, _ change: (inout WindowStats) -> Void) -> WindowRow {
        var stats = row.stats
        change(&stats)
        return WindowRow(window: row.window, live: row.live, stats: stats)
    }
    let base = snapshot.open[1]
    let plain = with(base) { $0.dayTotals = [today: $0.total] }
    let crossDay = with(base) { $0.dayTotals = [yesterday: $0.total * 0.6, today: $0.total * 0.4] }
    let other = snapshot.open[0]
    let shared = with(base) {
        $0.sharings = [WindowSharing(otherID: other.window.id, session: base.window.sessions.first ?? "", from: now.addingTimeInterval(-1800),
                                     to: now, repliesHere: 3, repliesThere: 0)]
    }
    let others = [other.window.id: other]

    let card = WindowCardView(metrics: .standard)
    let plainHeight = card.update(plain, options: CardOptions(), sparkScale: 1, now: now, others: others)
    let plainTitleWidth = card.titleLabel.frame.width
    check("不跨天的卡片：没有“跨 N 天 · 其中今天”那一行，也没有共用会话那一行", card.todayLabel.isHidden && card.sharedLabel.isHidden)
    let crossHeight = card.update(crossDay, options: CardOptions(), sparkScale: 1, now: now, others: others)
    check("跨两天的卡片：第一行只有标题和金额（标题和不跨天时一样宽），下面多一行“跨 2 天 · 其中今天 "
          + "\(moneyText(base.stats.total * 0.4))”，卡片高一行；提示里按天列出",
          !card.todayLabel.isHidden && card.todayLabel.stringValue == "跨 2 天 · 其中今天 \(moneyText(base.stats.total * 0.4))"
            && abs(card.titleLabel.frame.width - plainTitleWidth) < 0.01 && abs(crossHeight - plainHeight - 17) < 0.01
            && (card.toolTip ?? "").contains("跨 2 天："))
    let sharedHeight = card.update(shared, options: CardOptions(), sparkScale: 1, now: now, others: others)
    check("共用会话的卡片：多一行灰色的“与另一窗口共用会话”（橙色留给“等你操作”），提示里写另一个窗口是哪个、回复算在了哪边",
          !card.sharedLabel.isHidden && card.sharedLabel.stringValue == "与另一窗口共用会话" && abs(sharedHeight - plainHeight - 17) < 0.01
            && card.sharedLabel.textColor == .secondaryLabelColor
            && (card.toolTip ?? "").contains(windowShortLabel(other)) && (card.toolTip ?? "").contains("都算在这个窗口"))

    let header = PanelHeaderView()
    header.update(snapshot, collapsed: false)
    check("标题栏：“\(snapshot.open.count) 个 · 累计 \(moneyText(snapshot.openTotal))”",
          header.summaryLabel.stringValue == "\(snapshot.open.count) 个 · 累计 \(moneyText(snapshot.openTotal))")

    let closedHeader = ClosedHeaderView()
    closedHeader.update(count: snapshot.closed.count, total: snapshot.closedTotal, expanded: true)
    let closedRow = ClosedRowView(metrics: .standard)
    closedRow.update(with(closedSample) { $0.dayTotals = [today: $0.total] }, now: now)
    let plainDetail = closedRow.detailLabel.stringValue + closedRow.timeLabel.stringValue
    let plainRowHeight = closedRow.preferredHeight
    let plainNoteHidden = closedRow.noteLabel.isHidden
    closedRow.update(with(closedSample) { $0.dayTotals = [yesterday: $0.total * 0.5, today: $0.total * 0.5] }, now: now)
    check("今天已关闭：标题写“累计”；跨天的那一行单独多一行“跨 2 天 · 其中今天 …”，原来那行（文件夹 · 关闭时间 · 开了多久）不变；"
          + "不跨天的不加",
          closedHeader.label.stringValue == "今天已关闭 · \(snapshot.closed.count) 个 · 累计 \(moneyText(snapshot.closedTotal))"
            && plainNoteHidden && !closedRow.noteLabel.isHidden
            && closedRow.noteLabel.stringValue == "跨 2 天 · 其中今天 \(moneyText(closedSample.stats.total * 0.5))"
            && closedRow.detailLabel.stringValue + closedRow.timeLabel.stringValue == plainDetail
            && abs(closedRow.preferredHeight - plainRowHeight - 16) < 0.01)
    // 最窄的面板、很长的文件夹名：截断的是文件夹，关闭时间和开了多久完整显示
    if let longRow = worstCaseWindowSnapshot(now: now).closed.first {
        let narrow = ClosedRowView(metrics: .standard)
        narrow.update(with(longRow) { $0.dayTotals = [yesterday: 1, today: $0.total - 1] }, now: now)
        narrow.setFrameSize(NSSize(width: PanelGeometry.minWidth - PanelMetrics.standard.inset * 2, height: narrow.preferredHeight))
        let t = narrow.timeLabel.frame
        let folderShown = narrow.detailLabel.stringValue
        check("最窄的面板、很长的文件夹名：关闭时间和开了多久完整显示、紧跟在文件夹后面（截断的是文件夹：“\(folderShown)”），"
              + "跨天那一行也在行里",
              t.width + 0.5 >= fittingWidth(narrow.timeLabel) && t.maxX <= narrow.bounds.width - narrow.metrics.cardPad + 0.5
                && folderShown.hasSuffix("…") && longRow.folder.hasPrefix(String(folderShown.dropLast()))
                && abs(t.minX - (narrow.detailLabel.frame.maxX - 4)) < 0.5
                && narrow.noteLabel.frame.maxY <= narrow.bounds.height + 0.5)
    } else {
        check("最窄的面板、很长的文件夹名：没有示例数据", false)
    }
    print(ok ? "卡片上的累计和共用会话全部通过" : "卡片上的累计和共用会话有失败")
    return ok
}

// MARK: - 测试用的刷新间隔参数（2026-11-07）

extension PanelRefresh {
    /// 启动参数 `--test-panel-refresh <秒>`：这次运行的面板刷新间隔，不读也不改保存的设置。照 `--test-backfill-timeout` 的做法限定：
    /// 只有测试副本（.test）认；正式版、拷到 .app 外面跑的草稿（没有 Bundle ID）都不认。
    /// 只认设置里可选的那几档（choices）；不认的值、没写数都返回 nil，用保存的设置（没有保存的就是默认的 20 秒）。
    /// 写成带 Bundle ID 和参数的函数，自检里能换着试
    static func launchOverride(bundleID: String?, arguments: [String]) -> Int? {
        guard bundleID == TestCopy.bundleID,
              let i = arguments.firstIndex(of: "--test-panel-refresh"), i + 1 < arguments.count,
              let seconds = Int(arguments[i + 1]), choices.contains(seconds) else { return nil }
        return seconds
    }
}

/// 自检（--selftest）：测试用的刷新间隔参数只有测试副本认
func runPanelRefreshOverrideSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func override(_ id: String?, _ args: [String]) -> Int? { PanelRefresh.launchOverride(bundleID: id, arguments: args) }
    let ten = ["ClaudeUsageBar", "--test-panel", "shown", "--test-panel-refresh", "10"]
    let copies = [TestCopy.bundleID]
    check("--test-panel-refresh 10：测试副本（.test）的 launchOverride 是 10 秒（5、120 秒也认）；"
          + "正式版（local.claude-usage-bar）、没有 Bundle ID 的草稿是 nil（照旧用保存的设置，默认 20 秒）；"
          + "不在可选档位里（7、0、-5、10.5、abc、空）或没写数也是 nil",
          copies.allSatisfy { id in
              override(id, ten) == 10 && override(id, ["x", "--test-panel-refresh", "5"]) == 5
                  && override(id, ["x", "--test-panel-refresh", "120"]) == 120
                  && ["7", "0", "-5", "10.5", "abc", ""].allSatisfy { override(id, ["x", "--test-panel-refresh", $0]) == nil }
                  && override(id, ["x", "--test-panel-refresh"]) == nil && override(id, ["x", "--test-panel", "shown"]) == nil
          }
          && ["local.claude-usage-bar", nil].allSatisfy { override($0, ten) == nil })
    print(ok ? "测试用的刷新间隔参数全部通过" : "测试用的刷新间隔参数有失败")
    return ok
}

// MARK: - 自检「效率那一行」的排版部分（2026-11-07，history-ui 第 6 步；卡片的部件是 fileprivate，只能在这个文件里看）

@MainActor
func efficiencyRowLayoutChecks(_ check: (String, Bool) -> Void) {
    let tolerance: CGFloat = 0.5
    let now = Date()
    let snapshot = sampleWindowSnapshot(now: now)
    guard let row = snapshot.open.first else {
        check("示例数据", false)
        return
    }
    var others: [String: WindowRow] = [:]
    for r in snapshot.open + snapshot.closed { others[r.window.id] = r }
    let value = EfficiencySummary(analyzedWeighted: 1000, effectiveWeighted: 620, wasteWeighted: 250, carryWeighted: 130,
                                  suspiciousEpisodes: 2, episodes: 9)
    let clean = EfficiencySummary(analyzedWeighted: 1000, effectiveWeighted: 810, wasteWeighted: 90, carryWeighted: 100,
                                  suspiciousEpisodes: 0, episodes: 4)
    var off = CardOptions()
    off.efficiency = false

    // 三种显示大小：开、关，高度只差一行；这一行在最后、不压上一行、在卡片里；字放得下；条在字和 ⚠ 之间
    var heightNotes: [String] = []
    var heightsOK = true
    var problems: [String] = []
    // 标准档的高度：开了正好多 17pt；小、更小两档是标准档的高度按比例换算（换算后取整，所以差不一定正好是 17 的换算值）
    let standardOff = WindowCardView(metrics: .standard).update(row, options: off, sparkScale: 1, now: now, others: others)
    let standardOn = WindowCardView(metrics: .standard).update(row, options: CardOptions(), sparkScale: 1, now: now, others: others,
                                                               efficiency: .value(value))
    if standardOn - standardOff != 17 { heightsOK = false }
    for size in PanelDisplaySize.allCases {
        let m = PanelMetrics(size)
        let cardOff = WindowCardView(metrics: m), cardOn = WindowCardView(metrics: m)
        let hOff = cardOff.update(row, options: off, sparkScale: 1, now: now, others: others)
        let hOn = cardOn.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .value(value))
        heightNotes.append("\(size.shortTitle) \(Int(hOff)) → \(Int(hOn))")
        if hOff != m.pt(standardOff) || hOn != m.pt(standardOn) { heightsOK = false }
        for width in [PanelGeometry.minWidth, 340, 720].map({ $0 - m.inset * 2 }) {
            cardOn.setFrameSize(NSSize(width: width, height: hOn))
            let label = cardOn.efficiencyLabel.frame, bar = cardOn.efficiencyBar.frame, warn = cardOn.suspiciousLabel.frame
            let name = "\(size.shortTitle) \(Int(width))pt"
            if label.minY < cardOn.agentLabel.frame.maxY - tolerance { problems.append("\(name) 压到子代理那一行") }
            if max(label.maxY, warn.maxY) > hOn + tolerance { problems.append("\(name) 出了卡片") }
            if label.width + tolerance < fittingWidth(cardOn.efficiencyLabel) { problems.append("\(name) 有效率被截断") }
            if warn.width + tolerance < fittingWidth(cardOn.suspiciousLabel) { problems.append("\(name) ⚠ 被截断") }
            if bar.minX < label.maxX - tolerance || bar.maxX > warn.minX + tolerance || bar.width < 0 {
                problems.append("\(name) 条不在字和 ⚠ 之间")
            }
            if warn.maxX > width - cardOn.pad + tolerance { problems.append("\(name) ⚠ 出了右边") }
        }
    }
    check("卡片排版：效率那一行开、关（三种显示大小），开了只多一行（标准档多 17pt，小 / 更小是标准档的高度按比例换算；\(heightNotes.joined(separator: "，"))）",
          heightsOK)
    check("效率那一行在子代理那一行下面、在卡片里；“有效率 62%”和“⚠ 2”不截断，迷你堆叠条在两者之间（三种显示大小 × 300、340、720pt）"
          + (problems.isEmpty ? "" : "：" + problems.joined(separator: "、")), problems.isEmpty)

    // 内容：三段的比例、⚠ 只在有可疑轮次时显示、还没算出来 / 没有轮次 / 金额还没有
    let card = WindowCardView(metrics: .standard)
    _ = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .value(value))
    let parts = card.efficiencyBar.parts
    let tip = card.efficiencyLabel.toolTip ?? ""
    check("有数时：“有效率 62%”，堆叠条三段是有效、浪费、上下文携带（620 / 250 / 130），“⚠ 2”；鼠标提示写三段各多少、可疑几轮、点这一行看详情",
          card.efficiencyLabel.stringValue == "有效率 62%" && parts == (620, 250, 130) && !card.efficiencyBar.isHidden
            && card.suspiciousLabel.stringValue == "⚠ 2" && !card.suspiciousLabel.isHidden
            && tip.contains("有效 620") && tip.contains("可疑 2 轮") && tip.contains("点这一行看详情"))
    _ = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .value(clean))
    let cleanBarRight = card.efficiencyBar.frame.maxX
    check("没有可疑轮次：不显示 ⚠，堆叠条一直到右边", card.suspiciousLabel.isHidden
          && abs(cleanBarRight - (card.bounds.width - card.pad)) <= tolerance)
    _ = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .pending)
    let pendingText = card.efficiencyLabel.stringValue, pendingBar = card.efficiencyBar.isHidden
    _ = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .none)
    let noneText = card.efficiencyLabel.stringValue, noneBar = card.efficiencyBar.isHidden
    _ = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, notice: .loading, efficiency: .value(value))
    let loadingText = card.efficiencyLabel.stringValue
    let loadingRow = card.efficiencyRowFrame.map { NSPoint(x: $0.midX, y: $0.midY) } ?? .zero
    let loadingTarget = card.clickTarget(at: loadingRow)
    check("还没算出来写“有效率 …”、算过了这个窗口还没有轮次写“有效率 —”（都没有条）；金额还没算好时写“有效率：读取中…”，这一行不能点",
          pendingText == "有效率 …" && pendingBar && noneText == "有效率 —" && noneBar
            && loadingText == "有效率：读取中…" && loadingTarget != "效率那一行")

    // 点：效率那一行打开详情，卡片其他地方照旧切终端；关掉开关以后原来那块地方是卡片（卡片的高度按 update 算出的设，和面板一样）
    let hOn = card.update(row, options: CardOptions(), sparkScale: 1, now: now, others: others, efficiency: .value(value))
    card.setFrameSize(NSSize(width: 320, height: hOn))
    let effPoint = card.efficiencyRowFrame.map { NSPoint(x: $0.midX, y: $0.midY) } ?? .zero
    let titlePoint = NSPoint(x: card.titleLabel.frame.midX, y: card.titleLabel.frame.midY)
    let onRow = card.clickTarget(at: effPoint), onTitle = card.clickTarget(at: titlePoint)
    let hOff = card.update(row, options: off, sparkScale: 1, now: now, others: others, efficiency: .value(value))
    card.setFrameSize(NSSize(width: 320, height: hOff))
    let afterOff = card.clickTarget(at: NSPoint(x: effPoint.x, y: min(effPoint.y, hOff - 2)))
    check("点效率那一行打开详情（\(onRow)），点标题照旧切终端（\(onTitle)）；关掉开关以后这一行没了、卡片底部是卡片（\(afterOff)）",
          onRow == "效率那一行" && onTitle == "卡片" && afterOff == "卡片" && card.efficiencyLabel.isHidden)

    // 面板：每张卡片按窗口 ID 取自己的数
    let content = PanelContentView(frame: NSRect(x: 0, y: 0, width: 340, height: 600))
    content.efficiencyState = { id in id == row.window.id ? .value(value) : (id == snapshot.open[1].window.id ? .none : .pending) }
    _ = content.apply(snapshot, options: CardOptions(), collapsed: false, closedExpanded: false, now: now)
    let texts = content.cardViewsInOrder.map(\.efficiencyLabel.stringValue)
    check("面板上每张卡片按窗口 ID 取自己的数（\(texts.prefix(3).joined(separator: " / "))…）",
          texts.count == snapshot.open.count && texts[0] == "有效率 62%" && texts[1] == "有效率 —" && texts.dropFirst(2).allSatisfy { $0 == "有效率 …" })
}
