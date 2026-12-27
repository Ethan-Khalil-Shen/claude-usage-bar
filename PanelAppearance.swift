// PanelAppearance.swift：窗口用量面板的外观（设置窗口「外观」页，2026-11-05 加）：
// 深浅色、标题、背景透明度、圆角、曲线颜色。字号由原有的「面板显示大小」（PanelDisplaySize）控制。
// 存在 UserDefaults，每项一个键；只存和默认不同的项。没存过、存了不认识或超出范围的值都按默认，默认就是加设置窗口以前的样子。
// 文件末尾是这一组的自检（只有纯计算和一个只在内存里的存取，不建窗口、不写文件）。

import AppKit

/// 存取外观要用的三个方法：App 里就是 UserDefaults；自检用只在内存里的字典。
/// 自检不用临时的设置域（UserDefaults(suiteName:)）：清空以后 ~/Library/Preferences 里照样留下一个空的 plist（2026-11-05 实测）
protocol AppearanceStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension UserDefaults: AppearanceStore {}

/// 面板和设置窗口用浅色、深色，还是跟着系统。菜单栏圆环和它的下拉菜单不受影响，照旧跟着系统
enum PanelTheme: String, CaseIterable, Sendable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// 设给窗口的外观；跟随系统时是 nil（窗口跟着系统变）
    @MainActor var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct PanelAppearance: Equatable, Sendable {
    var theme = PanelTheme.system
    /// 标题栏左边的 emoji 和文字（emoji 在前）。原样保存，用的时候去掉首尾空白；留空的那一样不显示
    var emoji = ""
    var title = PanelAppearance.defaultTitle
    /// 只调毛玻璃背景那一层，文字和卡片不变淡
    var backgroundOpacity = PanelAppearance.defaultOpacity
    var cornerRadius = PanelAppearance.defaultCornerRadius
    /// 卡片上花费曲线的颜色 `#RRGGBB`；nil = 默认的蓝色（和下拉菜单里的柱条同一个颜色，深浅色各一档）
    var sparkColor: String?

    static let defaultTitle = "Claude 窗口"
    static let defaultOpacity = 1.0
    static let defaultCornerRadius = 12.0
    /// 设置窗口里能调的范围；存的值超出范围时，用的时候拉回范围内
    static let opacityRange = 0.3...1.0
    static let cornerRadiusRange = 0.0...24.0

    var effectiveOpacity: Double { Self.clamp(backgroundOpacity, Self.opacityRange, fallback: Self.defaultOpacity) }
    /// 取整到 1pt，边框和遮罩不发虚
    var effectiveCornerRadius: Double {
        Self.clamp(cornerRadius, Self.cornerRadiusRange, fallback: Self.defaultCornerRadius).rounded()
    }
    /// 标题栏左边显示的文字：「Claude 窗口」「🤖 Claude 窗口」；两样都留空时是空字符串（只显示合计）
    var headerText: String { Self.headerText(emoji: emoji, title: title) }
    /// 设过的曲线颜色（格式不对当作没设过）
    var customSparkColor: NSColor? { sparkColor.flatMap(Self.color(hex:)) }

    /// emoji 和标题去掉首尾空白后用空格连起来；留空的那一样不写
    static func headerText(emoji: String, title: String) -> String {
        [emoji, title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// 拉回范围内；不是有限的数（NaN、无穷）用默认值
    static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }

    /// `#RRGGBB`（# 可以不写，大小写都行）→ sRGB 颜色；格式不对返回 nil
    static func color(hex: String) -> NSColor? {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, text.allSatisfy(\.isHexDigit), let value = UInt32(text, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// 颜色 → `#RRGGBB`（按 sRGB，不含透明度）；转不了 sRGB 的（图案色这类）返回 nil
    static func hex(of color: NSColor) -> String? {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        func channel(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", channel(c.redComponent), channel(c.greenComponent), channel(c.blueComponent))
    }

    // MARK: 存取

    static let themeKey = "panelTheme"
    static let emojiKey = "panelEmoji"
    static let titleKey = "panelTitle"
    static let opacityKey = "panelBackgroundOpacity"
    static let cornerKey = "panelCornerRadius"
    static let sparkColorKey = "panelSparkColor"

    static func load(from d: AppearanceStore = UserDefaults.standard) -> PanelAppearance {
        var a = PanelAppearance()
        if let raw = d.object(forKey: themeKey) as? String, let theme = PanelTheme(rawValue: raw) { a.theme = theme }
        if let text = d.object(forKey: emojiKey) as? String { a.emoji = text }
        if let text = d.object(forKey: titleKey) as? String { a.title = text }
        if let value = (d.object(forKey: opacityKey) as? NSNumber)?.doubleValue { a.backgroundOpacity = value }
        if let value = (d.object(forKey: cornerKey) as? NSNumber)?.doubleValue { a.cornerRadius = value }
        a.sparkColor = d.object(forKey: sparkColorKey) as? String
        return a
    }

    /// 只存和默认不同的项；和默认一样的删掉键（defaults read 里只看得到改过的，回到默认就和从没改过一样）
    func save(to d: AppearanceStore = UserDefaults.standard) {
        let defaults = PanelAppearance()
        func put(_ value: Any?, _ key: String, isDefault: Bool) {
            if isDefault || value == nil { d.removeObject(forKey: key) } else { d.set(value, forKey: key) }
        }
        put(theme.rawValue, Self.themeKey, isDefault: theme == defaults.theme)
        put(emoji, Self.emojiKey, isDefault: emoji == defaults.emoji)
        put(title, Self.titleKey, isDefault: title == defaults.title)
        put(backgroundOpacity, Self.opacityKey, isDefault: backgroundOpacity == defaults.backgroundOpacity)
        put(cornerRadius, Self.cornerKey, isDefault: cornerRadius == defaults.cornerRadius)
        put(sparkColor, Self.sparkColorKey, isDefault: sparkColor == nil)
    }
}

// MARK: - 自检（--selftest）：外观设置的默认值、范围、标题、颜色、存取

func runPanelAppearanceSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }

    let a = PanelAppearance()
    check("默认就是原来的样子：跟随系统、标题「Claude 窗口」、没有 emoji、不透明 100%、圆角 12、曲线用默认的蓝色",
          a.theme == .system && a.headerText == "Claude 窗口" && a.effectiveOpacity == 1 && a.effectiveCornerRadius == 12
          && a.customSparkColor == nil)

    var out = PanelAppearance()
    out.backgroundOpacity = 0.1
    out.cornerRadius = 40
    var low = PanelAppearance()
    low.backgroundOpacity = 7
    low.cornerRadius = -3
    var nan = PanelAppearance()
    nan.backgroundOpacity = .nan
    nan.cornerRadius = .infinity
    var odd = PanelAppearance()
    odd.cornerRadius = 7.4
    check("超出范围拉回：透明度 0.1 → 30%、7 → 100%；圆角 40 → 24、−3 → 0；NaN、无穷用默认；圆角取整到 1pt（7.4 → 7）",
          out.effectiveOpacity == 0.3 && out.effectiveCornerRadius == 24 && low.effectiveOpacity == 1
          && low.effectiveCornerRadius == 0 && nan.effectiveOpacity == 1 && nan.effectiveCornerRadius == 12
          && odd.effectiveCornerRadius == 7)

    check("标题：emoji 在前、去掉首尾空白、留空的不显示；两样都空时是空字符串",
          PanelAppearance.headerText(emoji: " 🤖 ", title: " 我的窗口 ") == "🤖 我的窗口"
          && PanelAppearance.headerText(emoji: "", title: "Claude 窗口") == "Claude 窗口"
          && PanelAppearance.headerText(emoji: "🤖", title: "  ") == "🤖"
          && PanelAppearance.headerText(emoji: " ", title: "\n").isEmpty)

    let parsed = PanelAppearance.color(hex: "#2a78d6")
    check("曲线颜色：#RRGGBB ↔ 颜色来回不变（大小写、不写 # 都认）；格式不对当作没设过",
          parsed.flatMap(PanelAppearance.hex(of:)) == "#2A78D6"
          && PanelAppearance.color(hex: "FF9F0A").flatMap(PanelAppearance.hex(of:)) == "#FF9F0A"
          && PanelAppearance.color(hex: "#12345") == nil && PanelAppearance.color(hex: "#GGGGGG") == nil
          && PanelAppearance.color(hex: "+12345") == nil
          && PanelAppearance(sparkColor: "不是颜色").customSparkColor == nil)

    // 存取用只在内存里的字典：不碰 App 自己的设置，也不往 ~/Library/Preferences 写文件
    let d = MemoryAppearanceStore()
    let empty = PanelAppearance.load(from: d)
    var custom = PanelAppearance()
    custom.theme = .dark
    custom.emoji = "🤖"
    custom.title = ""
    custom.backgroundOpacity = 0.55
    custom.cornerRadius = 20
    custom.sparkColor = "#FF5C8A"
    custom.save(to: d)
    let back = PanelAppearance.load(from: d)
    let keys = Set(d.values.keys)
    PanelAppearance().save(to: d)
    let cleared = d.values
    d.set("purple", forKey: PanelAppearance.themeKey)
    d.set("很透明", forKey: PanelAppearance.opacityKey)
    let junk = PanelAppearance.load(from: d)
    check("存取：没存过时全是默认；改过的 6 项存进去再读出来一样（标题清空也记得）；改回默认就删掉键；存了不认识的值按默认",
          empty == PanelAppearance() && back == custom && keys.count == 6 && cleared.isEmpty
          && junk.theme == .system && junk.backgroundOpacity == PanelAppearance.defaultOpacity)

    print(ok ? "外观设置全部通过" : "外观设置有失败")
    return ok
}

/// 自检用的存取：只在内存里
private final class MemoryAppearanceStore: AppearanceStore {
    var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}
