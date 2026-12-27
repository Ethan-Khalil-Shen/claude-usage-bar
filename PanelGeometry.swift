// PanelGeometry.swift：窗口用量面板的位置和大小怎么算 —— 纯计算，只用 CoreGraphics，--selftest 直接核对。
// 坐标都是 AppKit 的屏幕坐标：原点在主屏左下角，y 向上。「可用区」是去掉菜单栏和程序坞之后的区域（NSScreen.visibleFrame）。
//
// 规则（用户定的）：
//   · 任何时候面板都完整留在所在屏幕的可用区里，顶边不压菜单栏；放不下就缩小，但移动和自动修正从不把面板放大。
//   · 拖动调整大小时才套最小尺寸，而且只套正在拖的那个方向。
//   · 记住的是「想要的」位置和大小；显示时按所在屏幕裁到放得下。
//   · 拖动和调整大小照指针的位移原样计算，只保证面板完整留在可用区里。
//   · 面板固定一条边（锚点）：底边离可用区底边 14pt 以内，就固定底边、内容变高往上长，否则固定顶边往下长。
//   · 折叠后下落：折成一条后，往下落到可用区底部上方 14pt；只往下落。
//     展开时以那一条的底边为准往上长回，碰到可用区顶 −14pt 就往下放。
//   · 面板显示大小（更小 80% / 小 90% / 标准 100%）只缩面板内容：字号、行距、边距、卡片间距、标题栏（也就是折叠那一条）
//     和分列门槛按比例变；面板的位置、宽、拖出的高度、最小尺寸、默认宽、缩放热区不变。没有比标准大的档。

import CoreGraphics

/// 一块屏幕：整块区域和可用区
struct ScreenArea: Equatable, Sendable {
    var frame: CGRect
    var visible: CGRect
}

/// 调整大小时拖的是哪几条边
struct PanelEdges: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let left = PanelEdges(rawValue: 1 << 0)
    static let right = PanelEdges(rawValue: 1 << 1)
    static let top = PanelEdges(rawValue: 1 << 2)
    static let bottom = PanelEdges(rawValue: 1 << 3)
}

/// 记住的面板位置：左上角和想要的宽度；固定底边时还有底边的 y（panelBottomLeft）
struct SavedPanelFrame: Equatable, Sendable {
    var topLeft: CGPoint
    var width: CGFloat
    var bottomY: CGFloat? = nil
}

/// 面板固定哪条边：内容变高、变矮时动的是另一条边
enum PanelAnchor: Equatable, Sendable {
    case top(CGFloat)           // 顶边的 y，往下长
    case bottom(CGFloat)        // 底边的 y，往上长
}

/// 启动、屏幕变化时算出的位置，和这次该固定哪条边
struct PanelPlacement: Equatable, Sendable {
    var frame: CGRect
    var anchor: PanelAnchor
}

/// 折叠、展开动画期间按下的鼠标，整组丢掉：那次按下、之后的拖动和松开都丢，直到动画结束后再按下为止，
/// 免得按动画后的新位置点到别的东西，也不会出现没有按下的拖动。时间都是开机以来的秒数
/// （NSEvent.timestamp 和 ProcessInfo.systemUptime 是同一个时钟）
struct MouseGate: Equatable, Sendable {
    enum Phase: Sendable { case down, dragged, up, other }
    /// 最近一次动画结束的时刻；在它之前按下的那一组要丢
    var ignoreBefore: Double = 0
    /// 正在丢一组（这组的按下发生在动画结束前）
    private(set) var dropping = false

    init(ignoreBefore: Double = 0) { self.ignoreBefore = ignoreBefore }

    /// 这个鼠标事件要不要丢，顺便记下这一组的状态。移动、滚动这类不分组的事件不丢
    mutating func shouldDrop(_ phase: Phase, at time: Double) -> Bool {
        switch phase {
        case .down:
            dropping = time < ignoreBefore
            return dropping
        case .dragged, .up:
            return dropping
        case .other:
            return false
        }
    }
}

/// 面板的窗口层级（设置「布局」页的「窗口层级」）
enum PanelLevel: String, CaseIterable, Sendable {
    case floating       // 总在最前
    case normal         // 普通窗口
    case desktop        // 固定在桌面：壁纸和桌面图标之上、所有普通窗口之下

    var title: String {
        switch self {
        case .floating: return "总在最前"
        case .normal: return "普通窗口"
        case .desktop: return "固定在桌面"
        }
    }
}

/// 面板显示大小（设置「外观」页的「显示大小」）：面板内容整体缩放。最小档 80%：最小的字 9pt，就是 macOS 迷你控件的字号。
/// 没有比标准大的档：大于 100% 时 300pt 宽放不下标题栏的标题和合计，164pt 高放不下一张完整卡片
enum PanelDisplaySize: String, CaseIterable, Sendable {
    case smaller        // 更小 80%
    case small          // 小 90%
    case standard       // 标准 100%：原来的样子

    var scale: CGFloat {
        switch self {
        case .smaller: return 0.8
        case .small: return 0.9
        case .standard: return 1
        }
    }

    /// 子菜单里的名字
    var title: String {
        switch self {
        case .smaller: return "更小（80%）"
        case .small: return "小（90%）"
        case .standard: return "标准（100%）"
        }
    }

    /// 菜单项「面板显示大小：标准」和自检里用的短名字
    var shortTitle: String {
        switch self {
        case .smaller: return "更小"
        case .small: return "小"
        case .standard: return "标准"
        }
    }
}

/// 按显示大小换算出的面板内容尺寸。尺寸 = 标准档的数 × 比例，取整到 1pt（文字不发虚）；
/// 字号 = 标准档的字号 × 比例，取到 0.5pt，不小于 9pt。标准档的每个数都和原来一样
struct PanelMetrics: Equatable, Sendable {
    let scale: CGFloat
    static let standard = PanelMetrics(scale: 1)
    static let minFontSize: CGFloat = 9

    init(scale: CGFloat) { self.scale = scale }
    init(_ size: PanelDisplaySize) { self.scale = size.scale }

    func pt(_ base: CGFloat) -> CGFloat { (base * scale).rounded() }
    func fontSize(_ base: CGFloat) -> CGFloat { max(Self.minFontSize, (base * scale * 2).rounded() / 2) }

    /// 标题栏的高，也是折叠那一条的高
    var headerHeight: CGFloat { pt(PanelGeometry.collapsedHeight) }
    var inset: CGFloat { pt(PanelGeometry.inset) }
    var gap: CGFloat { pt(PanelGeometry.gap) }
    var minColumnWidth: CGFloat { pt(PanelGeometry.minColumnWidth) }
    /// 最窄的卡片 = 最小宽度（各档一样）− 两边边距：拖动中冻结列数时卡片不比它窄
    var minCardWidth: CGFloat { PanelGeometry.minWidth - inset * 2 }
}

enum PanelGeometry {
    static let minWidth: CGFloat = 300          // 标题栏放得下最坏情况的合计；卡片里标题、文件夹各有 165pt 以上（实测）。各档一样
    static let minHeight: CGFloat = 164         // 标准档：标题栏 36 + 分隔线 1 + 上下边距 8×2 + 一张完整卡片 111。各档一样
    static let defaultWidth: CGFloat = 340
    static let collapsedHeight: CGFloat = 36    // 折叠后只剩标题栏（标准档；其他档见 PanelMetrics.headerHeight）
    static let margin: CGFloat = 14             // 放到右上角时离屏幕边的距离
    static let autoHeightShare: CGFloat = 0.85  // 自动高度最多占可用区的比例
    static let inset: CGFloat = 8               // 卡片离面板左右边的距离（标准档）
    static let gap: CGFloat = 6                 // 卡片之间的间隔（标准档）
    static let minColumnWidth: CGFloat = 320    // 分列时每列卡片至少这么宽（标准档）：两列从 662pt 起，三列从 988pt 起
    static let edgeBand: CGFloat = 6            // 四边的缩放热区
    static let cornerReach: CGFloat = 14        // 角的热区沿边延伸的长度
    static let edgeMargin: CGFloat = margin     // 14：折叠落下、固定底边时离可用区边的距离

    // MARK: 屏幕

    /// 两个矩形重叠部分的面积
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let r = a.intersection(b)
        return r.isNull || r.isEmpty ? 0 : r.width * r.height
    }

    /// 和面板重叠最多的屏幕（按整块屏幕算，一样多取前一块）；和哪块都不重叠返回 nil
    static func bestScreen(for rect: CGRect, in screens: [ScreenArea]) -> ScreenArea? {
        var best: ScreenArea?
        var bestArea: CGFloat = 0
        for screen in screens {
            let area = overlap(rect, screen.frame)
            if area > bestArea {
                best = screen
                bestArea = area
            }
        }
        return best
    }

    /// 指针所在的屏幕。CGRect.contains 不含上边和右边，指针在最上一行、最右一列时会落空，这时取最近的那块
    static func screen(atPointer point: CGPoint, in screens: [ScreenArea]) -> ScreenArea? {
        if let hit = screens.first(where: { $0.frame.contains(point) }) { return hit }
        return screens.min { distance(point, to: $0.frame) < distance(point, to: $1.frame) }
    }

    static func distance(_ p: CGPoint, to r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    // MARK: 夹进屏幕

    /// 把面板完整放进可用区：放不下先缩小，再推进去。不会放大
    static func clamp(_ rect: CGRect, into area: CGRect) -> CGRect {
        var r = rect.standardized
        r.size.width = min(r.width, area.width)
        r.size.height = min(r.height, area.height)
        r.origin.x = min(max(r.minX, area.minX), area.maxX - r.width)
        r.origin.y = min(max(r.minY, area.minY), area.maxY - r.height)
        return r
    }

    /// 对齐到整点，文字不发虚
    static func pixelAligned(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX.rounded(), y: rect.minY.rounded(), width: rect.width.rounded(), height: rect.height.rounded())
    }

    /// 左上角固定、给定大小的矩形
    static func anchoredAtTop(_ topLeft: CGPoint, size: CGSize) -> CGRect {
        CGRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
    }

    // MARK: 放在哪

    /// 启动、屏幕变化时面板放在哪。有记录且和某块屏幕重叠：按记住的那条边放（固定底边就按底边），夹进重叠最多的那块；
    /// 没有记录、或哪块屏幕都不沾（例如那块屏幕断开了）：放到活动屏幕右上角，宽度仍用记录里的，这次固定顶边。
    /// height 是这次要显示的高度（折叠、固定或自动）。屏幕列表为空（合盖、唤醒的瞬间）返回 nil，调用方什么都不做
    static func placement(saved: SavedPanelFrame?, height: CGFloat, screens: [ScreenArea],
                          active: ScreenArea?) -> PanelPlacement? {
        guard !screens.isEmpty else { return nil }
        let width = max(minWidth, saved?.width ?? defaultWidth)
        let size = CGSize(width: width, height: height)
        if let saved {
            let anchor: PanelAnchor = saved.bottomY.map { .bottom($0) } ?? .top(saved.topLeft.y)
            let rect = saved.bottomY.map { CGRect(x: saved.topLeft.x, y: $0, width: width, height: height) }
                ?? anchoredAtTop(saved.topLeft, size: size)
            if let screen = bestScreen(for: rect, in: screens) {
                return PanelPlacement(frame: anchoredFrame(anchor: anchor, x: saved.topLeft.x, size: size,
                                                           visible: screen.visible), anchor: anchor)
            }
        }
        let area = (active ?? screens[0]).visible
        let topLeft = CGPoint(x: area.maxX - width - margin, y: area.maxY - margin)
        let frame = clamp(pixelAligned(anchoredAtTop(topLeft, size: size)), into: area)
        return PanelPlacement(frame: frame, anchor: .top(frame.maxY))
    }

    // MARK: 拖动和调整大小

    /// 拖标题栏移动：每一步都从拖动开始时的位置和（想要的）大小算起，再夹进指针所在屏幕的可用区。
    /// 所以任何时刻都不出屏幕、不压菜单栏；拖到矮的屏幕会变矮，拖回来恢复。不会放大
    static func moved(start: CGRect, delta: CGSize, pointer: CGPoint, screens: [ScreenArea]) -> CGRect? {
        guard let screen = screen(atPointer: pointer, in: screens) else { return nil }
        let raw = start.offsetBy(dx: delta.width, dy: delta.height)
        return clamp(pixelAligned(raw), into: screen.visible)
    }

    /// 拖边或角调整大小：对边不动；最小尺寸只约束正在拖的方向。
    /// 先算出被拖的边（还没挡回屏幕），再把被拖的边挡在可用区里
    static func resized(start: CGRect, edges: PanelEdges, delta: CGSize, visible: CGRect,
                        min minSize: CGSize) -> CGRect {
        var minX = start.minX, maxX = start.maxX, minY = start.minY, maxY = start.maxY
        if edges.contains(.left) {
            minX = min(start.minX + delta.width, maxX - minSize.width)
        } else if edges.contains(.right) {
            maxX = max(start.maxX + delta.width, minX + minSize.width)
        }
        if edges.contains(.bottom) {
            minY = min(start.minY + delta.height, maxY - minSize.height)
        } else if edges.contains(.top) {
            maxY = max(start.maxY + delta.height, minY + minSize.height)
        }
        var r = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        if edges.contains(.left) {
            let right = r.maxX
            let x = min(max(r.minX, visible.minX), right - minSize.width)
            r.origin.x = x
            r.size.width = right - x
        } else if edges.contains(.right) {
            let right = max(min(r.maxX, visible.maxX), r.minX + minSize.width)
            r.size.width = right - r.minX
        }
        if edges.contains(.bottom) {
            let top = r.maxY
            let y = min(max(r.minY, visible.minY), top - minSize.height)
            r.origin.y = y
            r.size.height = top - y
        } else if edges.contains(.top) {
            let top = max(min(r.maxY, visible.maxY), r.minY + minSize.height)
            r.size.height = top - r.minY
        }
        return clamp(pixelAligned(r), into: visible)
    }

    // MARK: 固定哪条边

    /// 松手时定锚点：底边离可用区底边不超过 edgeMargin 时固定底边，其余固定顶边
    static func anchorAfterDrag(frame: CGRect, visible: CGRect) -> PanelAnchor {
        frame.minY - visible.minY <= edgeMargin ? .bottom(frame.minY) : .top(frame.maxY)
    }

    /// 按锚点放面板：固定顶边往下长；固定底边往上长，顶边最多到「可用区顶 − edgeMargin」，再高就整体往下放。
    /// 最后夹进可用区（放不下就缩小）
    static func anchoredFrame(anchor: PanelAnchor, x: CGFloat, size: CGSize, visible: CGRect) -> CGRect {
        var r: CGRect
        switch anchor {
        case .top(let top):
            r = CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
        case .bottom(let bottom):
            r = CGRect(x: x, y: bottom, width: size.width, height: size.height)
            let ceiling = visible.maxY - edgeMargin
            if r.maxY > ceiling { r.origin.y = ceiling - r.height }
        }
        return clamp(pixelAligned(r), into: visible)
    }

    // MARK: 折叠后下落

    /// 折叠、展开要不要做动画：系统开了「减少动态效果」、或者面板没显示，就直接到位
    static func animatesFrameChange(reduceMotion: Bool, panelVisible: Bool) -> Bool {
        !reduceMotion && panelVisible
    }

    /// 折成一条时的原位：固定顶边在面板顶部，固定底边在面板底部。宽度不变，高度是这一档的标题栏高
    static func collapsedBar(of expanded: CGRect, anchor: PanelAnchor, height: CGFloat = collapsedHeight) -> CGRect {
        switch anchor {
        case .top: return CGRect(x: expanded.minX, y: expanded.maxY - height, width: expanded.width, height: height)
        case .bottom: return CGRect(x: expanded.minX, y: expanded.minY, width: expanded.width, height: height)
        }
    }

    /// 折叠那一条实际显示的位置：底边不动（落点按底边算），宽度用想要的宽度，高度用这一档的标题栏高，再夹进可用区。
    /// 所以折叠着换显示大小时，那一条只变高矮，底边留在原处
    static func barFrame(_ bar: CGRect, width: CGFloat, height: CGFloat, visible: CGRect) -> CGRect {
        clamp(pixelAligned(CGRect(x: bar.minX, y: bar.minY, width: width, height: height)), into: visible)
    }

    /// 折叠后那一条落到哪：落到所在屏幕可用区底边上方 edgeMargin（14）。
    /// 只往下落：算出来不比原位低就留在原位
    static func droppedBar(_ bar: CGRect, screens: [ScreenArea]) -> CGRect {
        guard let screen = bestScreen(for: bar, in: screens) else { return bar }
        var target = bar
        target.origin.y = screen.visible.minY + edgeMargin
        guard target.minY < bar.minY else { return bar }
        return clamp(pixelAligned(target), into: screen.visible)
    }

    /// 展开：以那一条的底边为准往上长回 size（记住的宽度，记住的或按内容的高度）。
    /// 没碰到「可用区顶 − edgeMargin」→ 固定底边（就是那一条的底边）；碰到了 → 顶边停在那里、整体往下放，改成固定顶边。
    /// 比屏幕还高就缩到放得下
    static func expandedFromBar(_ bar: CGRect, size: CGSize, visible: CGRect) -> PanelPlacement {
        let ceiling = visible.maxY - edgeMargin
        let anchor: PanelAnchor = bar.minY + size.height <= ceiling ? .bottom(bar.minY) : .top(ceiling)
        return PanelPlacement(frame: anchoredFrame(anchor: anchor, x: bar.minX, size: size, visible: visible), anchor: anchor)
    }

    /// 鼠标在哪个缩放热区（面板自己的坐标：原点左下角，y 向上）。四边各 edgeBand 宽；
    /// 角是 L 形：在一条边的热区里、离另一条边不超过 cornerReach（避开右上角的按钮）。折叠时没有热区（不能拉宽）
    static func hitEdges(at p: CGPoint, size: CGSize, collapsed: Bool) -> PanelEdges {
        guard !collapsed, p.x >= 0, p.y >= 0, p.x <= size.width, p.y <= size.height else { return [] }
        let nearLeft = p.x <= edgeBand, nearRight = p.x >= size.width - edgeBand
        let nearBottom = p.y <= edgeBand, nearTop = p.y >= size.height - edgeBand
        let inHorizontalBand = nearTop || nearBottom
        let inVerticalBand = nearLeft || nearRight
        var edges: PanelEdges = []
        if nearLeft || (inHorizontalBand && p.x <= cornerReach) {
            edges.insert(.left)
        } else if nearRight || (inHorizontalBand && p.x >= size.width - cornerReach) {
            edges.insert(.right)
        }
        if nearBottom || (inVerticalBand && p.y <= cornerReach) {
            edges.insert(.bottom)
        } else if nearTop || (inVerticalBand && p.y >= size.height - cornerReach) {
            edges.insert(.top)
        }
        return edges
    }

    // MARK: 高度和分列

    /// 自动高度：按内容，最多占可用区的 85%
    static func autoHeight(content: CGFloat, visible: CGRect) -> CGFloat {
        min(content, max(collapsedHeight, (visible.height * autoHeightShare).rounded()))
    }

    /// 这个宽度放几列（每列卡片至少 minColumnWidth；边距、间隔、每列最小宽度都按显示大小换算）
    static func columns(forWidth width: CGFloat, metrics m: PanelMetrics = .standard) -> Int {
        let usable = width - m.inset * 2
        return max(1, Int(((usable + m.gap) / (m.minColumnWidth + m.gap)).rounded(.down)))
    }

    /// 分 columns 列时每张卡片的宽度（对齐到半点）
    static func cardWidth(forWidth width: CGFloat, columns: Int, metrics m: PanelMetrics = .standard) -> CGFloat {
        let n = CGFloat(max(1, columns))
        return max(0, ((width - m.inset * 2 - m.gap * (n - 1)) / n * 2).rounded(.down) / 2)
    }

    // MARK: 读设置

    /// 记住的位置：新格式 [左上角 x, 左上角 y, 宽度]，旧格式 [左上角 x, 左上角 y]（宽度用默认值）。宽度不小于最小宽度
    static func savedFrame(from values: [Double]?) -> SavedPanelFrame? {
        guard let v = values, v.count >= 2, v[0].isFinite, v[1].isFinite else { return nil }
        let width = v.count >= 3 && v[2].isFinite ? max(minWidth, CGFloat(v[2])) : defaultWidth
        return SavedPanelFrame(topLeft: CGPoint(x: v[0], y: v[1]), width: width)
    }

    /// 记住的底边（panelBottomLeft = [左下角 x, 底边 y]）：有这一项说明固定底边。少于两个数、不是正常的数就当没有
    static func savedBottom(from values: [Double]?) -> CGPoint? {
        guard let v = values, v.count >= 2, v[0].isFinite, v[1].isFinite else { return nil }
        return CGPoint(x: v[0], y: v[1])
    }

    /// 记住的固定高度：没有、或不是正常的数就是自动高度；比最小高度小按最小高度
    static func savedHeight(from value: Double?) -> CGFloat? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return max(minHeight, CGFloat(value))
    }

    /// 读窗口层级：新键 panelLevel。没有这个键时从旧键 panelAlwaysOnTop 迁移：false → 普通窗口，没存过 → 总在最前。
    /// 存了不认识的值也按总在最前
    static func level(stored: String?, legacyOnTop: Bool?) -> PanelLevel {
        if let stored { return PanelLevel(rawValue: stored) ?? .floating }
        return legacyOnTop == false ? .normal : .floating
    }

    /// 读面板显示大小（panelDisplaySize）：没存过、存了不认识的值都按标准
    static func displaySize(stored: String?) -> PanelDisplaySize {
        stored.flatMap(PanelDisplaySize.init(rawValue:)) ?? .standard
    }

}

/// 面板刷新间隔：设置「通用」页里选，默认 20 秒。和菜单栏的「金额刷新间隔」分开设置、分开保存（panelRefreshSeconds）
enum PanelRefresh {
    static let choices = [5, 10, 20, 30, 60, 120]      // 秒
    static let defaultSeconds = 20

    /// 读设置：没设过、或不在可选范围里，就用默认的 20 秒
    static func seconds(saved: Int?) -> Int {
        guard let saved, choices.contains(saved) else { return defaultSeconds }
        return saved
    }

    /// 面板隐藏时只记窗口开关：和面板间隔一样，但不少于 10 秒（免得隐藏时比显示时刷得还勤）
    static func hiddenSeconds(panel seconds: Int) -> Int { max(seconds, 10) }
}

// MARK: - 自检（--selftest）：位置和大小的计算

/// 两块屏：MacBook 1512×982（可用区去掉 33pt 菜单栏、程序坞自动隐藏）；外接 1920×1080 居中放在它上方
func runPanelGeometrySelfTest() -> Bool {
    let mac = ScreenArea(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                         visible: CGRect(x: 0, y: 0, width: 1512, height: 949))
    let ext = ScreenArea(frame: CGRect(x: -204, y: 982, width: 1920, height: 1080),
                         visible: CGRect(x: -204, y: 982, width: 1920, height: 1055))
    let both = [mac, ext]
    let minSize = CGSize(width: PanelGeometry.minWidth, height: PanelGeometry.minHeight)
    typealias G = PanelGeometry

    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    func same(_ a: CGRect?, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> Bool {
        guard let a else { return false }
        return abs(a.minX - x) < 0.01 && abs(a.minY - y) < 0.01 && abs(a.width - w) < 0.01 && abs(a.height - h) < 0.01
    }
    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

    // 放在哪
    let gone = G.placement(saved: SavedPanelFrame(topLeft: CGPoint(x: 100, y: 1500), width: 340), height: 400,
                           screens: [mac], active: mac)
    check("记录在已断开的屏幕上 → 活动屏幕右上角，离边 14：左上角 (1158, 935)",
          gone.map { $0.frame.minX == 1158 && $0.frame.maxY == 935 && $0.frame.width == 340 } == true)
    check("记录 (3000, 500, 420, 500) 的屏幕已断开 → (1078, 435, 420, 500)，宽度保留",
          same(G.placement(saved: SavedPanelFrame(topLeft: CGPoint(x: 3000, y: 1000), width: 420), height: 500,
                           screens: [mac], active: mac)?.frame, 1078, 435, 420, 500))
    check("折叠：记录左上角 (1160, 937)、宽 340 → (1160, 901, 340, 36)",
          same(G.placement(saved: SavedPanelFrame(topLeft: CGPoint(x: 1160, y: 937), width: 340), height: 36,
                           screens: both, active: mac)?.frame, 1160, 901, 340, 36))
    check("没有记录 → 活动屏幕右上角，宽 340",
          same(G.placement(saved: nil, height: 400, screens: both, active: mac)?.frame, 1158, 535, 340, 400))
    check("屏幕列表为空 → 不处理",
          G.placement(saved: nil, height: 400, screens: [], active: nil) == nil)

    // 夹进屏幕
    check("(1300, 300, 340, 400) 越出右边 → x 推回 1172",
          same(G.clamp(rect(1300, 300, 340, 400), into: mac.visible), 1172, 300, 340, 400))
    check("顶边 980 压到菜单栏 → 顶边改为 949",
          G.clamp(rect(100, 580, 340, 400), into: mac.visible).maxY == 949)
    check("高 1200 放在 MacBook 上 → 高缩到 949，y = 0",
          same(G.clamp(rect(100, 100, 340, 1200), into: mac.visible), 100, 0, 340, 949))
    check("自动高度：内容 2000 → 807（85% 封顶）；内容 300 → 300",
          G.autoHeight(content: 2000, visible: mac.visible) == 807 && G.autoHeight(content: 300, visible: mac.visible) == 300)
    check("(100.4, 99.6, 340.4, 400.2) 对齐到 (100, 100, 340, 400)",
          same(G.pixelAligned(rect(100.4, 99.6, 340.4, 400.2)), 100, 100, 340, 400))

    // 移动
    let tall = rect(100, 1000, 340, 1000)
    check("外接屏上高 1000 的面板拖到 MacBook → 高变 949",
          same(G.moved(start: tall, delta: CGSize(width: 0, height: -700), pointer: CGPoint(x: 200, y: 500), screens: both),
               100, 0, 340, 949))
    check("同一次拖动拖回外接屏 → 恢复高 1000，位置不变",
          same(G.moved(start: tall, delta: .zero, pointer: CGPoint(x: 200, y: 1500), screens: both), 100, 1000, 340, 1000))
    check("外接屏上 (100, 1200, 340, 400) 左移 400，指针 (−150, 1300) → (−204, 1200, 340, 400)",
          same(G.moved(start: rect(100, 1200, 340, 400), delta: CGSize(width: -400, height: 0),
                       pointer: CGPoint(x: -150, y: 1300), screens: both), -204, 1200, 340, 400))
    check("平移 (10, 10)：(100, 100, 340, 120) → (110, 110, 340, 120)，高度不被撑大",
          same(G.moved(start: rect(100, 100, 340, 120), delta: CGSize(width: 10, height: 10),
                       pointer: CGPoint(x: 300, y: 300), screens: both), 110, 110, 340, 120))

    // 调整大小
    check("拖右边 +50：(100, 100, 340, 120) → (100, 100, 390, 120)，没拖的方向不套最小尺寸",
          same(G.resized(start: rect(100, 100, 340, 120), edges: .right, delta: CGSize(width: 50, height: 0),
                         visible: mac.visible, min: minSize), 100, 100, 390, 120))
    check("拖左边 −300：(100, 100, 340, 400) → (0, 100, 440, 400)，挡在屏幕左边",
          same(G.resized(start: rect(100, 100, 340, 400), edges: .left, delta: CGSize(width: -300, height: 0),
                         visible: mac.visible, min: minSize), 0, 100, 440, 400))
    check("宽 340 时拖右边向左 200 → 宽停在 300",
          same(G.resized(start: rect(100, 100, 340, 400), edges: .right, delta: CGSize(width: -200, height: 0),
                         visible: mac.visible, min: minSize), 100, 100, 300, 400))
    check("拖上边超过菜单栏 → 顶边停在 949",
          same(G.resized(start: rect(100, 500, 340, 400), edges: .top, delta: CGSize(width: 0, height: 200),
                         visible: mac.visible, min: minSize), 100, 500, 340, 449))
    check("拖下边往上 300 → 高停在 164，顶边不动",
          same(G.resized(start: rect(100, 100, 340, 400), edges: .bottom, delta: CGSize(width: 0, height: 300),
                         visible: mac.visible, min: minSize), 100, 336, 340, 164))
    check("拖左下角 → 宽高一起变，右上角不动",
          same(G.resized(start: rect(500, 300, 340, 400), edges: [.left, .bottom], delta: CGSize(width: -60, height: -50),
                         visible: mac.visible, min: minSize), 440, 250, 400, 450))
    check("高 36 的面板拖右边（最小高度按 36）→ 高度保持 36，只有宽度变",
          same(G.resized(start: rect(100, 300, 340, 36), edges: .right, delta: CGSize(width: 40, height: -50),
                         visible: mac.visible, min: CGSize(width: PanelGeometry.minWidth, height: 36)), 100, 300, 380, 36))
    check("折叠后展开 600，底部放不下 → 整体上移到 y = 0，高 600",
          same(G.clamp(G.anchoredAtTop(CGPoint(x: 100, y: 336), size: CGSize(width: 340, height: 600)), into: mac.visible),
               100, 0, 340, 600))

    // 靠近屏幕边时照原样移动、调整大小，不自动挪位置
    check("靠近左边：x 2、0 照原样；拖出屏幕（x −12）→ 推回屏幕边 0",
          same(G.moved(start: rect(100, 300, 340, 400), delta: CGSize(width: -98, height: 0),
                       pointer: CGPoint(x: 50, y: 400), screens: both), 2, 300, 340, 400)
          && same(G.moved(start: rect(100, 300, 340, 400), delta: CGSize(width: -100, height: 0),
                          pointer: CGPoint(x: 50, y: 400), screens: both), 0, 300, 340, 400)
          && same(G.moved(start: rect(100, 300, 340, 400), delta: CGSize(width: -112, height: 0),
                          pointer: CGPoint(x: 50, y: 400), screens: both), 0, 300, 340, 400))
    check("跨屏：指针在外接屏时按外接屏放，靠近左边照原样（x −186）",
          same(G.moved(start: rect(100, 1300, 340, 400), delta: CGSize(width: -286, height: 0),
                       pointer: CGPoint(x: -100, y: 1500), screens: both), -186, 1300, 340, 400))
    check("调整大小靠近右边：拖右边到 1495 → 停在 1495；左边不动",
          same(G.resized(start: rect(18, 100, 340, 400), edges: .right, delta: CGSize(width: 1137, height: 0),
                         visible: mac.visible, min: minSize), 18, 100, 1477, 400))

    // 固定哪条边
    check("松手时定锚点：底边离可用区底 14pt、0pt → 固定底边；15pt → 固定顶边",
          G.anchorAfterDrag(frame: rect(100, 14, 340, 400), visible: mac.visible) == .bottom(14)
          && G.anchorAfterDrag(frame: rect(100, 0, 340, 400), visible: mac.visible) == .bottom(0)
          && G.anchorAfterDrag(frame: rect(100, 15, 340, 400), visible: mac.visible) == .top(415))
    check("固定底边：内容 300 → 600 往上长、底边不动；底边 500 长到 600 顶边超过 935 → 整体下移到 335；变回 300 → 回到底边 500",
          same(G.anchoredFrame(anchor: .bottom(14), x: 100, size: CGSize(width: 340, height: 300), visible: mac.visible),
               100, 14, 340, 300)
          && same(G.anchoredFrame(anchor: .bottom(14), x: 100, size: CGSize(width: 340, height: 600), visible: mac.visible),
                  100, 14, 340, 600)
          && same(G.anchoredFrame(anchor: .bottom(500), x: 100, size: CGSize(width: 340, height: 600), visible: mac.visible),
                  100, 335, 340, 600)
          && same(G.anchoredFrame(anchor: .bottom(500), x: 100, size: CGSize(width: 340, height: 300), visible: mac.visible),
                  100, 500, 340, 300))
    check("固定顶边：顶边 300、内容 400 放不下 → 推到 y 0；内容变回 200 → 回到顶边 300",
          same(G.anchoredFrame(anchor: .top(300), x: 100, size: CGSize(width: 340, height: 400), visible: mac.visible),
               100, 0, 340, 400)
          && same(G.anchoredFrame(anchor: .top(300), x: 100, size: CGSize(width: 340, height: 200), visible: mac.visible),
                  100, 100, 340, 200))
    let bottomSaved = SavedPanelFrame(topLeft: CGPoint(x: 100, y: 900), width: 340, bottomY: 10)
    check("按记住的底边放：底边 10（不自动挪到 14）、高 500 → (100, 10, 340, 500)，固定底边；"
          + "底边那块屏已断开 → 仍放活动屏右上角，固定顶边",
          G.placement(saved: bottomSaved, height: 500, screens: both, active: mac)
              == PanelPlacement(frame: rect(100, 10, 340, 500), anchor: .bottom(10))
          && G.placement(saved: SavedPanelFrame(topLeft: CGPoint(x: 100, y: 3000), width: 340, bottomY: 2600),
                         height: 400, screens: [mac], active: mac)
              == PanelPlacement(frame: rect(1158, 535, 340, 400), anchor: .top(935)))
    check("记住的底边：[100, 10] → (100, 10)；[100] → 没有；[100, NaN] → 没有",
          G.savedBottom(from: [100, 10]) == CGPoint(x: 100, y: 10) && G.savedBottom(from: [100]) == nil
          && G.savedBottom(from: [100, .nan]) == nil)

    // 折叠后下落（MacBook 测试屏可用区 0…949；另一块同尺寸、程序坞占 58pt 的屏）
    let docked = ScreenArea(frame: rect(0, 0, 1512, 982), visible: rect(0, 58, 1512, 891))
    let strip = rect(100, 800, 340, 36)                 // 折成一条后的原位，底边 800
    check("折叠后落到可用区底边上方 14pt：(100, 14)",
          same(G.droppedBar(strip, screens: [mac]), 100, 14, 340, 36))
    check("那一条在外接屏（底边 1500）→ 落到外接屏可用区底上方 14pt（996）",
          same(G.droppedBar(rect(100, 1500, 340, 36), screens: both), 100, 996, 340, 36))
    check("只往下落：原位已经在底部（14）或更低（5）→ 不动",
          same(G.droppedBar(rect(100, 14, 340, 36), screens: [mac]), 100, 14, 340, 36)
          && same(G.droppedBar(rect(100, 5, 340, 36), screens: [mac]), 100, 5, 340, 36))
    check("有程序坞时（可用区底 58）落到 72；菜单栏和刘海已经从可用区里扣掉，不用另算",
          same(G.droppedBar(strip, screens: [docked]), 100, 72, 340, 36))
    check("折成原位：面板 (100, 300, 340, 400) 固定顶边 → (100, 664, 340, 36)；固定底边 → (100, 300, 340, 36)",
          same(G.collapsedBar(of: rect(100, 300, 340, 400), anchor: .top(700)), 100, 664, 340, 36)
          && same(G.collapsedBar(of: rect(100, 300, 340, 400), anchor: .bottom(300)), 100, 300, 340, 36))
    check("展开：那一条底边 553、高 300 → (100, 553, 340, 300)，固定底边；高 400 → 顶边会超过 935，往下放到 (100, 535, 340, 400)，固定顶边",
          G.expandedFromBar(rect(100, 553, 340, 36), size: CGSize(width: 340, height: 300), visible: mac.visible)
              == PanelPlacement(frame: rect(100, 553, 340, 300), anchor: .bottom(553))
          && G.expandedFromBar(rect(100, 553, 340, 36), size: CGSize(width: 340, height: 400), visible: mac.visible)
              == PanelPlacement(frame: rect(100, 535, 340, 400), anchor: .top(935)))
    // 折叠、展开的动画
    check("动画：平时做；开了「减少动态效果」或面板没显示 → 直接到位",
          G.animatesFrameChange(reduceMotion: false, panelVisible: true)
          && !G.animatesFrameChange(reduceMotion: true, panelVisible: true)
          && !G.animatesFrameChange(reduceMotion: false, panelVisible: false))
    var gate = MouseGate(ignoreBefore: 10)              // 动画在第 10 秒结束
    let groupDuring = [gate.shouldDrop(.down, at: 9), gate.shouldDrop(.dragged, at: 11), gate.shouldDrop(.up, at: 12)]
    let groupAfter = [gate.shouldDrop(.down, at: 13), gate.shouldDrop(.dragged, at: 14), gate.shouldDrop(.up, at: 15)]
    check("动画结束前按下的那一组整组丢：按下 9 → 拖动 11 → 松开 12 都丢；动画结束后按下 13 → 之后的拖动、松开照常",
          groupDuring == [true, true, true] && groupAfter == [false, false, false])
    var trigger = MouseGate()
    let triggerPassed = !trigger.shouldDrop(.down, at: 9)          // 引起动画的那次按下（动画还没开始）
    trigger.ignoreBefore = 10                                       // 动画在第 10 秒结束
    check("引起动画的那次点击，动画中才到的松开照常；移动、滚动这类不分组的事件不丢",
          triggerPassed && !trigger.shouldDrop(.up, at: 9.5) && !trigger.shouldDrop(.other, at: 9.6)
          && trigger.shouldDrop(.down, at: 9.7) && trigger.shouldDrop(.up, at: 11))

    // 面板显示大小（更小 80% / 小 90% / 标准 100%）
    let smaller = PanelMetrics(.smaller), small = PanelMetrics(.small), standard = PanelMetrics.standard
    check("显示大小读取：没设过 / \"small\" / \"smaller\" / \"乱值\" → 标准 / 小 / 更小 / 标准",
          G.displaySize(stored: nil) == .standard && G.displaySize(stored: "small") == .small
          && G.displaySize(stored: "smaller") == .smaller && G.displaySize(stored: "乱值") == .standard)
    func fonts(_ m: PanelMetrics) -> [CGFloat] { [11, 12, 13, 15, 10].map { m.fontSize($0) } }
    check("各档字号（标准 11 / 12 / 13 / 15 / 箭头 10）：小 10 / 11 / 11.5 / 13.5 / 9；更小 9 / 9.5 / 10.5 / 12 / 9（不小于 9）",
          fonts(standard) == [11, 12, 13, 15, 10] && fonts(small) == [10, 11, 11.5, 13.5, 9]
          && fonts(smaller) == [9, 9.5, 10.5, 12, 9])
    check("标准档的尺寸和原来一样：标题栏 36、边距 8、间隔 6、每列最小 320、最窄卡片 284；小、更小档标题栏 32、29",
          standard.headerHeight == 36 && standard.inset == 8 && standard.gap == 6 && standard.minColumnWidth == 320
          && standard.minCardWidth == 284 && small.headerHeight == 32 && smaller.headerHeight == 29)
    func columnsAt(_ widths: [CGFloat], _ m: PanelMetrics) -> [Int] { widths.map { G.columns(forWidth: $0, metrics: m) } }
    check("各档分列门槛：更小 528 / 529 / 789 / 790pt、小 594 / 595 / 887 / 888pt、标准 661 / 662 / 987 / 988pt → 1 / 2 / 2 / 3 列",
          columnsAt([528, 529, 789, 790], smaller) == [1, 2, 2, 3] && columnsAt([594, 595, 887, 888], small) == [1, 2, 2, 3]
          && columnsAt([661, 662, 987, 988], standard) == [1, 2, 2, 3])
    check("更小档折叠条高 29：(100, 300, 340, 400) 固定顶边 → 原位 (100, 671, 340, 29)，固定底边 → (100, 300, 340, 29)；"
          + "落到可用区底边上方 14pt，底边同样是 14",
          same(G.collapsedBar(of: rect(100, 300, 340, 400), anchor: .top(700), height: smaller.headerHeight), 100, 671, 340, 29)
          && same(G.collapsedBar(of: rect(100, 300, 340, 400), anchor: .bottom(300), height: smaller.headerHeight),
                  100, 300, 340, 29)
          && same(G.droppedBar(rect(100, 807, 340, 29), screens: [mac]), 100, 14, 340, 29))
    check("换档时折叠条底边不动：(100, 551, 300, 36) 换到更小 → (100, 551, 300, 29)；再换回标准 → (100, 551, 300, 36)",
          same(G.barFrame(rect(100, 551, 300, 36), width: 300, height: 29, visible: mac.visible), 100, 551, 300, 29)
          && same(G.barFrame(rect(100, 551, 300, 29), width: 300, height: 36, visible: mac.visible), 100, 551, 300, 36))

    // 屏幕判断
    check("指针在外接屏最上一行 (500, 2062) → 外接屏",
          G.screen(atPointer: CGPoint(x: 500, y: 2062), in: both) == ext)
    check("指针 (−500, 500) 不在任何屏幕上 → 最近的 MacBook",
          G.screen(atPointer: CGPoint(x: -500, y: 500), in: both) == mac)
    check("和两块屏重叠一样多的 (100, 932, 340, 100) → MacBook（平局取前一块）",
          G.bestScreen(for: rect(100, 932, 340, 100), in: both) == mac)
    check("和哪块屏都不重叠 → 没有",
          G.bestScreen(for: rect(5000, 5000, 340, 100), in: both) == nil)

    // 缩放热区（面板自己的坐标，原点左下角）
    let box = CGSize(width: 340, height: 400)
    check("热区 340×400：(330, 385) 是 ▾ 按钮 → 不算热区",
          G.hitEdges(at: CGPoint(x: 330, y: 385), size: box, collapsed: false).isEmpty)
    check("热区 340×400：(337, 390) → 右上角",
          G.hitEdges(at: CGPoint(x: 337, y: 390), size: box, collapsed: false) == [.right, .top])
    check("热区 340×400：(10, 398) → 左上角",
          G.hitEdges(at: CGPoint(x: 10, y: 398), size: box, collapsed: false) == [.left, .top])
    check("热区 340×400：(170, 200) 中间 → 不算热区",
          G.hitEdges(at: CGPoint(x: 170, y: 200), size: box, collapsed: false).isEmpty)
    let bar = CGSize(width: 340, height: 36)
    check("折叠 340×36：(170, 34) 上边 → 不算热区；(170, 2) 下边 → 不算热区",
          G.hitEdges(at: CGPoint(x: 170, y: 34), size: bar, collapsed: true).isEmpty
          && G.hitEdges(at: CGPoint(x: 170, y: 2), size: bar, collapsed: true).isEmpty)
    check("折叠 340×36：(3, 18) 左边、(337, 18) 右边、(3, 2) 左下角 → 都不算热区（折叠时不能拉宽）",
          G.hitEdges(at: CGPoint(x: 3, y: 18), size: bar, collapsed: true).isEmpty
          && G.hitEdges(at: CGPoint(x: 337, y: 18), size: bar, collapsed: true).isEmpty
          && G.hitEdges(at: CGPoint(x: 3, y: 2), size: bar, collapsed: true).isEmpty)

    // 分列
    check("分列：300 / 661 / 662 / 987 / 988pt → 1 / 1 / 2 / 2 / 3 列",
          ([300, 661, 662, 987, 988] as [CGFloat]).map { G.columns(forWidth: $0) } == [1, 1, 2, 2, 3])
    check("卡片宽：720pt 两列 → 349；1000pt 三列 → 324；340pt 一列 → 324",
          G.cardWidth(forWidth: 720, columns: 2) == 349 && G.cardWidth(forWidth: 1000, columns: 3) == 324
          && G.cardWidth(forWidth: 340, columns: 1) == 324)

    // 读设置
    let legacy = G.savedFrame(from: [10, 900])
    check("旧位置 [10, 900] → 左上角 (10, 900)、宽 340",
          legacy == SavedPanelFrame(topLeft: CGPoint(x: 10, y: 900), width: 340))
    check("位置 [10] → 无效；宽 250 → 按 300；宽 500 → 500",
          G.savedFrame(from: [10]) == nil && G.savedFrame(from: [10, 900, 250])?.width == 300
          && G.savedFrame(from: [10, 900, 500])?.width == 500)
    check("固定高度：没有 → 自动；100 → 按 164；500 → 500",
          G.savedHeight(from: nil) == nil && G.savedHeight(from: 100) == 164 && G.savedHeight(from: 500) == 500)

    // 窗口层级、刷新方式
    check("窗口层级迁移：(无, 无) / (无, true) / (无, false) / (\"desktop\", false) / (\"乱值\", 无)"
          + " → 总在最前 / 总在最前 / 普通窗口 / 固定在桌面 / 总在最前",
          G.level(stored: nil, legacyOnTop: nil) == .floating && G.level(stored: nil, legacyOnTop: true) == .floating
          && G.level(stored: nil, legacyOnTop: false) == .normal && G.level(stored: "desktop", legacyOnTop: false) == .desktop
          && G.level(stored: "乱值", legacyOnTop: nil) == .floating)
    check("面板刷新间隔：没设过 / 存了 7 / 存了 60 → 20 / 20 / 60 秒",
          PanelRefresh.seconds(saved: nil) == 20 && PanelRefresh.seconds(saved: 7) == 20 && PanelRefresh.seconds(saved: 60) == 60)
    check("面板隐藏时只记窗口开关的间隔：面板 5 / 10 / 20 / 120 秒 → 10 / 10 / 20 / 120 秒（不少于 10 秒）",
          [5, 10, 20, 120].map { PanelRefresh.hiddenSeconds(panel: $0) } == [10, 10, 20, 120])

    print(ok ? "面板几何全部通过" : "面板几何有失败")
    return ok
}
