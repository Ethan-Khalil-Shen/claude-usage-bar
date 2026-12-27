// SettingsWindow.swift：设置窗口（2026-11-05 加）。三页：布局、外观、通用，页签在窗口的工具栏里。
// 从面板标题栏的 ⚙、面板右键「设置…」、菜单栏圆环菜单的「设置…」（⌘,）打开。改了马上生效，存在 UserDefaults（和原来同一批键）。
// 设置本身由面板（WindowsPanelController）和 AppDelegate 管，这里只是界面：读的时候问它们，改的时候调它们的方法，
// 重排面板、重排计时器、重建菜单这些都在那边做，和右键菜单、菜单栏菜单走同一条路。
// 窗口不进程序坞和 ⌘Tab（App 没有图标）；关掉就释放，不留计时器和监听。
// 文件末尾是这一组的自检（假的设置，不碰 App 自己的设置）。

import AppKit
import SwiftUI
import Observation

// MARK: - 设置窗口要用到的两边的设置

/// 面板一侧（WindowsPanelController）
@MainActor protocol PanelSettingsHost: AnyObject {
    var isVisible: Bool { get }
    func setPanelVisible(_ visible: Bool)
    var isLocked: Bool { get }
    func setLocked(_ locked: Bool)
    var panelLevel: PanelLevel { get }
    func setLevel(_ level: PanelLevel)
    /// 拖出的固定高度；nil = 按内容自动
    var fixedHeight: CGFloat? { get }
    func resetAutoHeight()
    var panelDisplaySize: PanelDisplaySize { get }
    func setDisplaySize(_ size: PanelDisplaySize)
    var cardOptions: CardOptions { get }
    func setCardOptions(_ options: CardOptions)
    var panelRefreshSeconds: Int { get }
    func setPanelRefreshSeconds(_ seconds: Int)
    var appearance: PanelAppearance { get }
    func setAppearance(_ appearance: PanelAppearance)
}

/// App 一侧（AppDelegate）：额度、金额、开机自启、快捷键
@MainActor protocol AppSettingsHost: AnyObject {
    var usageRefreshMinutes: Int { get }
    func setUsageRefreshMinutes(_ minutes: Int)
    var costRefreshSeconds: Int { get }
    func setCostRefreshSeconds(_ seconds: Int)
    var showsCostInMenuBar: Bool { get }
    func setShowsCostInMenuBar(_ show: Bool)
    var launchesAtLoginEnabled: Bool { get }
    func setLaunchesAtLogin(_ enabled: Bool)
    var hotkeyDisplay: String { get }
    var hotkeyEnabledSetting: Bool { get }
    /// 开着但没注册上（这个组合被别的 App 独占）时为 false
    var hotkeyRegistered: Bool { get }
    func setHotkeyEnabled(_ enabled: Bool)
    /// 额度接口限流中：这个时间之前不能手动刷新
    var quotaRateLimitedUntil: Date? { get }
    func refreshQuotaNow()
    func openUsagePageInBrowser()
}

/// 设置变了就加一（从设置窗口、右键菜单、菜单栏菜单、拖动面板改的都算）。设置窗口开着时按它重画；没开时只是加一个数
@MainActor @Observable final class SettingsRevision {
    static let shared = SettingsRevision()
    private(set) var value = 0
    func bump() { value &+= 1 }
}

enum SettingsTab: Hashable, CaseIterable {
    case layout, appearance, general

    var title: String {
        switch self {
        case .layout: return "布局"
        case .appearance: return "外观"
        case .general: return "通用"
        }
    }
}

/// 现在在哪一页。放在窗口控制器里（不放在视图里），自检可以切换页面
@MainActor @Observable final class SettingsSelection {
    var tab: SettingsTab
    init(tab: SettingsTab) { self.tab = tab }
}

// MARK: - 窗口

/// App 没有主菜单（只在菜单栏）：窗口自己处理 ⌘W 关窗，⌘X / ⌘C / ⌘V / ⌘A / ⌘Z / ⇧⌘Z 转给正在输入的框。
/// 设置窗口、详情窗口、会话历史窗口共用（2026-11-07 抽出来：会话历史窗口的筛选框原来只转了 ⌘W、⌘C，停顿点 3 的评审指出）
enum StandardEditKeys {
    enum Action: Equatable {
        case close
        case send(Selector)
    }

    /// 这个按键要做什么；不是这几个就是 nil（交给系统）
    static func action(for event: NSEvent) -> Action? {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command || flags == [.command, .shift], let key = event.charactersIgnoringModifiers?.lowercased() else {
            return nil
        }
        let shift = flags.contains(.shift)
        switch key {
        case "w" where !shift: return .close
        case "x" where !shift: return .send(#selector(NSText.cut(_:)))
        case "c" where !shift: return .send(#selector(NSText.copy(_:)))
        case "v" where !shift: return .send(#selector(NSText.paste(_:)))
        case "a" where !shift: return .send(#selector(NSText.selectAll(_:)))
        case "z": return .send(shift ? Selector(("redo:")) : Selector(("undo:")))
        default: return nil
        }
    }

    /// 处理了就是 true；没处理（不是这几个键，或者没有谁接这个动作）交给 super
    @MainActor static func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        switch action(for: event) {
        case .close?:
            window.performClose(nil)
            return true
        case .send(let selector)?:
            return NSApp.sendAction(selector, to: nil, from: window)
        case nil:
            return false
        }
    }
}

/// 设置窗口：快捷键见 StandardEditKeys（emoji、标题的输入框要能 ⌘V）
final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        StandardEditKeys.handle(event, in: self) || super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// 内容区一般的大小：三页最高的情况都不用滚动就能看全（2026-11-05 实测：布局 523、外观 752、通用 795pt，
    /// 通用页按快捷键被占用、额度限流中算）。整个窗口还要加上标题栏和工具栏（页签在工具栏里，约 52pt）。
    /// 所在屏幕的可用高度放不下时窗口变矮，页面在窗口里滚动（fitToScreen）
    static let contentSize = NSSize(width: 500, height: 800)

    let selection: SettingsSelection
    private let panel: PanelSettingsHost
    /// 窗口关掉时（AppDelegate 在下一轮主循环里把这个控制器放掉）
    var onClose: (() -> Void)?
    private var screenObserver: NSObjectProtocol?
    private var themeApplied: PanelTheme?

    init(panel: PanelSettingsHost, app: AppSettingsHost, tab: SettingsTab = .layout) {
        self.panel = panel
        selection = SettingsSelection(tab: tab)
        let window = SettingsWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Claude 用量 · 设置"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]     // 在哪个桌面点开就在哪个桌面出现
        super.init(window: window)
        let hosting = NSHostingView(rootView: SettingsRootView(panel: panel, app: app, selection: selection))
        hosting.sizingOptions = []          // 窗口多高由 fitToScreen 决定，不让 SwiftUI 按内容撑开（撑开了屏幕放不下时缩不回来）
        window.contentView = hosting
        window.setContentSize(Self.contentSize)  // 页签放进工具栏以后窗口高度会变：内容区改回原来的大小
        window.delegate = self
        applyTheme()
        observeChanges()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refit() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var isOpen: Bool { window?.isVisible == true }

    /// 打开（已经开着就提到最前）。第一次出现时放在给的那块屏幕（面板所在的屏幕）中间偏上；App 不在前台也要能打字，所以先激活
    func show(on screen: NSScreen?) {
        guard let window else { return }
        if !window.isVisible, let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: (visible.midX - size.width / 2).rounded(),
                                          y: (visible.maxY - max(0, visible.height - size.height) / 3 - size.height).rounded()))
            fitToScreen(visibleFrame: visible)
        } else {
            fitToScreen(visibleFrame: (window.screen ?? screen ?? NSScreen.main)?.visibleFrame)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()       // 系统没让本 App 切到前台时，也放到同一层所有窗口的最前面
    }

    func windowWillClose(_ notification: Notification) {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        onClose?()
    }

    // MARK: 深浅色

    /// 外观页选了浅色 / 深色时，这个窗口也跟着变（跟随系统时不设）
    func applyTheme() {
        let theme = panel.appearance.theme
        guard theme != themeApplied else { return }
        themeApplied = theme
        window?.appearance = theme.appearance
    }

    /// 设置变了就看看深浅色要不要换。只在窗口活着时有这个监听（关掉就释放）
    private func observeChanges() {
        withObservationTracking {
            _ = SettingsRevision.shared.value
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.window != nil else { return }
                    self.applyTheme()
                    self.observeChanges()
                }
            }
        }
    }

    // MARK: 窗口高度不超过屏幕的可用高度

    /// 放得下时内容区是 contentSize 的高；放不下时整个窗口和可用高度一样高，页面内容在窗口里滚动。
    /// 上边缘不动，超出可用区域的部分推回来；keepPosition（正在拖窗口）时只改高度，免得窗口从鼠标底下跳走
    func fitToScreen(visibleFrame visible: NSRect?, keepPosition: Bool = false) {
        guard let window, let visible else { return }
        let chrome = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.contentSize)).height
            - Self.contentSize.height
        let frame = Self.fitted(window.frame, chrome: chrome, contentHeight: Self.contentSize.height, in: visible,
                                keepPosition: keepPosition)
        if frame != window.frame { window.setFrame(frame, display: window.isVisible) }
    }

    /// 窗口该放在哪、多高：高度取「内容区高度 + 标题栏和工具栏」和可用高度里小的那个；上边缘不动，再整个推回可用区域
    static func fitted(_ frame: CGRect, chrome: CGFloat, contentHeight: CGFloat, in visible: CGRect,
                       keepPosition: Bool = false) -> CGRect {
        let height = min(contentHeight + chrome, visible.height)
        let resized = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        return keepPosition ? resized : PanelGeometry.clamp(resized, into: visible)
    }

    /// 窗口开着时按它现在所在的屏幕重新算（换了屏幕、屏幕设置变了、切回这个窗口时）；鼠标按着就只改高度
    private func refit() {
        guard let window, window.isVisible, let screen = window.screen else { return }
        fitToScreen(visibleFrame: screen.visibleFrame, keepPosition: NSEvent.pressedMouseButtons & 1 != 0)
    }

    func windowDidChangeScreen(_ notification: Notification) { refit() }

    /// 切回设置窗口：重新算高度，顺便重画一次（比如在别处改了快捷键占用情况）
    func windowDidBecomeKey(_ notification: Notification) {
        refit()
        SettingsRevision.shared.bump()
    }
}

// MARK: - 页面

private func caption(_ text: String) -> some View {
    Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
}

private struct SettingsRootView: View {
    let panel: PanelSettingsHost
    let app: AppSettingsHost
    let selection: SettingsSelection

    var body: some View {
        TabView(selection: Binding(get: { selection.tab }, set: { selection.tab = $0 })) {
            LayoutSettingsPage(panel: panel)
                .tabItem { Label(SettingsTab.layout.title, systemImage: "rectangle.on.rectangle") }
                .tag(SettingsTab.layout)
            AppearanceSettingsPage(panel: panel)
                .tabItem { Label(SettingsTab.appearance.title, systemImage: "paintpalette") }
                .tag(SettingsTab.appearance)
            GeneralSettingsPage(panel: panel, app: app)
                .tabItem { Label(SettingsTab.general.title, systemImage: "gearshape") }
                .tag(SettingsTab.general)
        }
        .padding(16)
        // 填满窗口：窗口多高由 fitToScreen 决定，放不下时各页的内容在里面滚动
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 「布局」页：锁定、窗口层级、高度
private struct LayoutSettingsPage: View {
    let panel: PanelSettingsHost

    var body: some View {
        let _ = SettingsRevision.shared.value
        Form {
            Section {
                Toggle("锁定位置和大小", isOn: Binding(get: { panel.isLocked }, set: { panel.setLocked($0) }))
                caption("锁定后标题栏拖不动、边和角也调不了大小，防止误碰；折叠 / 展开照常，折叠时照样往下落。"
                    + "在面板上右键也能切换。")
            }

            Section("窗口层级") {
                Picker("窗口层级", selection: Binding(get: { panel.panelLevel }, set: { panel.setLevel($0) })) {
                    ForEach(PanelLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                caption(Self.levelNote(panel.panelLevel))
            }

            Section("高度") {
                LabeledContent("现在", value: panel.fixedHeight.map { "固定 \(Int($0.rounded())) pt（拖出来的）" }
                                                ?? "自动（按内容）")
                Button("恢复自动高度") { panel.resetAutoHeight() }
                    .disabled(panel.fixedHeight == nil)
                caption("没拖过上下边时，高度按内容自动伸缩，最多占屏幕可用高度的 85%。拖过上下边或角以后，高度固定在拖出的值："
                    + "卡片少时下面留空，多了在面板里滚动。")
            }
        }
        .formStyle(.grouped)
    }

    static func levelNote(_ level: PanelLevel) -> String {
        switch level {
        case .floating: return "总在最前：浮在所有普通窗口上面。"
        case .normal: return "普通窗口：和普通窗口一样会被别的窗口挡住；点一下面板就回到最前。"
        case .desktop: return "固定在桌面：在壁纸和桌面图标之上、所有窗口之下，所有普通桌面都显示。被窗口挡住时用「显示桌面」查看。"
        }
    }
}

/// 「外观」页：深浅色、标题、背景透明度、圆角、显示大小；卡片显示哪几项、曲线颜色
private struct AppearanceSettingsPage: View {
    let panel: PanelSettingsHost

    var body: some View {
        let _ = SettingsRevision.shared.value
        let a = panel.appearance
        Form {
            Section {
                Picker("外观", selection: binding(\.theme)) {
                    ForEach(PanelTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                caption("面板（连同它的右键菜单）和这个设置窗口跟着变；菜单栏的圆环和它的下拉菜单照旧跟着系统。")
            }

            Section("面板") {
                LabeledContent("标题") {
                    HStack(spacing: 6) {
                        TextField("Emoji", text: binding(\.emoji), prompt: Text("🤖"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.center)
                            .frame(width: 46)
                            .help("标题前面的 emoji")
                        TextField("标题文字", text: binding(\.title), prompt: Text(PanelAppearance.defaultTitle))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(width: 180)
                            .help("面板标题栏左边的文字，后面跟着窗口数和合计")
                    }
                }
                caption("留空的那一样不显示；两样都留空时只显示「N 个 · $X」。标题太长时截断标题，窗口数和合计始终完整。"
                    + "按 Ctrl+Cmd+空格 可以从表情面板里选 emoji。")
                LabeledContent("背景透明度") {
                    HStack {
                        Slider(value: binding(\.backgroundOpacity), in: PanelAppearance.opacityRange)
                        Text("\(Int((a.effectiveOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                caption("只调毛玻璃背景，文字和卡片不变淡。数值越小越透，默认 100%。")
                LabeledContent("圆角") {
                    HStack {
                        Slider(value: binding(\.cornerRadius), in: PanelAppearance.cornerRadiusRange, step: 1)
                        Text("\(Int(a.effectiveCornerRadius)) pt")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Picker("显示大小", selection: Binding(get: { panel.panelDisplaySize }, set: { panel.setDisplaySize($0) })) {
                    ForEach(PanelDisplaySize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                caption("面板里的字、行距、边距、卡片间距和标题栏一起缩放，卡片变矮、一屏看到更多；"
                    + "面板的位置、宽度和拖出的高度不变。")
            }

            Section("卡片显示") {
                Toggle("状态（点卡片切到对应终端）", isOn: option(\.status))
                Toggle("花费速度和最近 30 分钟曲线", isOn: option(\.rate))
                Toggle("token 构成", isOn: option(\.tokenMix))
                Toggle("子代理花费", isOn: option(\.subagents))
                Toggle("效率那一行（有效率、可疑轮次；点这一行看详情）", isOn: option(\.efficiency))
                LabeledContent("曲线颜色") {
                    HStack(spacing: 8) {
                        if a.sparkColor != nil {
                            Button("恢复默认") {
                                var changed = panel.appearance
                                changed.sparkColor = nil
                                panel.setAppearance(changed)
                            }
                        }
                        ColorPicker("曲线颜色", selection: sparkColor, supportsOpacity: false)
                            .labelsHidden()
                    }
                }
                caption("只改卡片上的小曲线。默认是蓝色（深浅色各一档），和下拉菜单里每天的柱条一样。")
            }
        }
        .formStyle(.grouped)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PanelAppearance, Value>) -> Binding<Value> {
        Binding(get: { panel.appearance[keyPath: keyPath] },
                set: { value in
                    var changed = panel.appearance
                    changed[keyPath: keyPath] = value
                    panel.setAppearance(changed)
                })
    }

    private func option(_ keyPath: WritableKeyPath<CardOptions, Bool>) -> Binding<Bool> {
        Binding(get: { panel.cardOptions[keyPath: keyPath] },
                set: { value in
                    var changed = panel.cardOptions
                    changed[keyPath: keyPath] = value
                    panel.setCardOptions(changed)
                })
    }

    /// 没设过时显示默认的蓝色（按现在的深浅色）；选了颜色才存成 #RRGGBB
    private var sparkColor: Binding<Color> {
        Binding(get: { Color(nsColor: panel.appearance.customSparkColor ?? costBarColor) },
                set: { color in
                    guard let hex = PanelAppearance.hex(of: NSColor(color)) else { return }
                    var changed = panel.appearance
                    changed.sparkColor = hex
                    panel.setAppearance(changed)
                })
    }
}

/// 「通用」页：面板显示和刷新、快捷键；额度、金额的刷新间隔；开机自启。
/// 退出不放在这里：面板右键菜单和菜单栏菜单里都有
private struct GeneralSettingsPage: View {
    let panel: PanelSettingsHost
    let app: AppSettingsHost

    var body: some View {
        let _ = SettingsRevision.shared.value
        Form {
            Section("面板") {
                Toggle("显示窗口用量面板", isOn: Binding(get: { panel.isVisible }, set: { panel.setPanelVisible($0) }))
                Picker("刷新间隔", selection: Binding(get: { panel.panelRefreshSeconds },
                                                   set: { panel.setPanelRefreshSeconds($0) })) {
                    ForEach(PanelRefresh.choices, id: \.self) { Text("每 \(intervalText(seconds: $0))").tag($0) }
                }
                caption("和下面「金额」的刷新间隔分开设置；打开面板、拖动松手后、展开面板时会立刻算一次。")
                Toggle("全局快捷键 \(app.hotkeyDisplay)：显示 / 隐藏面板",
                       isOn: Binding(get: { app.hotkeyEnabledSetting }, set: { app.setHotkeyEnabled($0) }))
                if app.hotkeyEnabledSetting && !app.hotkeyRegistered {
                    caption("这个组合被别的 App 占用了，没有生效。")
                        .foregroundStyle(.red)
                }
                caption("隐藏面板以后，按这个快捷键、用菜单栏圆环的菜单，或再打开一次 App 把它找回来。")
            }

            Section("额度") {
                Picker("刷新间隔", selection: Binding(get: { app.usageRefreshMinutes },
                                                   set: { app.setUsageRefreshMinutes($0) })) {
                    ForEach(usageIntervalChoices, id: \.self) { Text("每 \($0) 分钟").tag($0) }
                }
                HStack {
                    Button("立即刷新额度") { app.refreshQuotaNow() }
                        .disabled(app.quotaRateLimitedUntil != nil)
                    Button("打开 claude.ai 用量页面") { app.openUsagePageInBrowser() }
                }
                caption((app.quotaRateLimitedUntil.map { "额度接口限流中，\(shortClock($0)) 自动重试。" } ?? "")
                    + "额度要联网取，两次请求至少隔 30 秒；经常被限流就把间隔调长。")
            }

            Section("金额") {
                Picker("刷新间隔", selection: Binding(get: { app.costRefreshSeconds },
                                                   set: { app.setCostRefreshSeconds($0) })) {
                    ForEach(costIntervalChoices, id: \.self) { Text("每 \(intervalText(seconds: $0))").tag($0) }
                }
                Toggle("在菜单栏显示今天的花费",
                       isOn: Binding(get: { app.showsCostInMenuBar }, set: { app.setShowsCostInMenuBar($0) }))
                caption("金额只读本机的 Claude Code 会话记录，不联网。")
            }

            Section("开机自启") {
                Toggle("登录时自动启动",
                       isOn: Binding(get: { app.launchesAtLoginEnabled }, set: { app.setLaunchesAtLogin($0) }))
                caption("和菜单栏菜单里的「登录时自动启动」是同一个开关（~/Library/LaunchAgents 里的一个启动项）。")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 自检（--selftest）：设置窗口

/// 假的两边设置：只记在内存里，不碰 App 自己的设置
@MainActor private final class FakePanelSettings: PanelSettingsHost {
    var isVisible = true
    var isLocked = false
    var panelLevel = PanelLevel.floating
    var fixedHeight: CGFloat? = 420
    var panelDisplaySize = PanelDisplaySize.standard
    var cardOptions = CardOptions()
    var panelRefreshSeconds = PanelRefresh.defaultSeconds
    var appearance = PanelAppearance()
    func setPanelVisible(_ visible: Bool) { isVisible = visible; SettingsRevision.shared.bump() }
    func setLocked(_ locked: Bool) { isLocked = locked; SettingsRevision.shared.bump() }
    func setLevel(_ level: PanelLevel) { panelLevel = level; SettingsRevision.shared.bump() }
    func resetAutoHeight() { fixedHeight = nil; SettingsRevision.shared.bump() }
    func setDisplaySize(_ size: PanelDisplaySize) { panelDisplaySize = size; SettingsRevision.shared.bump() }
    func setCardOptions(_ options: CardOptions) { cardOptions = options; SettingsRevision.shared.bump() }
    func setPanelRefreshSeconds(_ seconds: Int) { panelRefreshSeconds = seconds; SettingsRevision.shared.bump() }
    func setAppearance(_ appearance: PanelAppearance) { self.appearance = appearance; SettingsRevision.shared.bump() }
}

@MainActor private final class FakeAppSettings: AppSettingsHost {
    var usageRefreshMinutes = defaultUsageIntervalMinutes
    var costRefreshSeconds = defaultCostIntervalSeconds
    var showsCostInMenuBar = true
    var launchesAtLoginEnabled = false
    let hotkeyDisplay = "⌃⌥⌘U"
    var hotkeyEnabledSetting = true
    var hotkeyRegistered = false            // 最高的情况：多一行「被别的 App 占用」
    var quotaRateLimitedUntil: Date? = Date().addingTimeInterval(600)
    func setUsageRefreshMinutes(_ minutes: Int) { usageRefreshMinutes = minutes }
    func setCostRefreshSeconds(_ seconds: Int) { costRefreshSeconds = seconds }
    func setShowsCostInMenuBar(_ show: Bool) { showsCostInMenuBar = show }
    func setLaunchesAtLogin(_ enabled: Bool) { launchesAtLoginEnabled = enabled }
    func setHotkeyEnabled(_ enabled: Bool) { hotkeyEnabledSetting = enabled }
    func refreshQuotaNow() {}
    func openUsagePageInBrowser() {}
}

@MainActor
func runSettingsWindowSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }

    let panel = FakePanelSettings()
    var custom = PanelAppearance()
    custom.sparkColor = "#FF5C8A"           // 最高的情况：曲线颜色那一行多一个「恢复默认」
    panel.appearance = custom
    let controller = SettingsWindowController(panel: panel, app: FakeAppSettings(), tab: .layout)
    guard let window = controller.window else {
        check("建得出设置窗口", false)
        return false
    }
    check("设置窗口：标题「Claude 用量 · 设置」，内容区 500 宽，关掉不释放窗口对象（由控制器管）",
          window.title == "Claude 用量 · 设置" && window.contentLayoutRect.width == SettingsWindowController.contentSize.width
          && !window.isReleasedWhenClosed)

    // 每一页按 500 宽排出来要多高：都放得进一般的内容区（不用滚动就能看全）
    var heights: [String] = []
    var fits = true
    for tab in SettingsTab.allCases {
        controller.selection.tab = tab
        let probe = NSHostingView(rootView: AnyView(SettingsPageProbe(tab: tab, panel: panel, app: FakeAppSettings())))
        probe.frame = NSRect(x: 0, y: 0, width: SettingsWindowController.contentSize.width - 32, height: 2000)
        probe.layoutSubtreeIfNeeded()
        let height = probe.fittingSize.height + 32
        heights.append("\(tab.title) \(Int(height.rounded()))")
        if height > SettingsWindowController.contentSize.height { fits = false }
    }
    check("三页（布局、外观、通用）最高的情况都放得进 \(Int(SettingsWindowController.contentSize.height))pt 的内容区"
          + "（实际 \(heights.joined(separator: "、"))pt）", fits)

    // 屏幕矮的时候：窗口和可用高度一样高、整个在屏幕里；拖动中只改高度、上边缘不动
    let chrome: CGFloat = 52
    let tall = CGRect(x: 0, y: 0, width: 1512, height: 949)
    let short = CGRect(x: 0, y: 0, width: 1512, height: 600)
    let start = CGRect(x: 500, y: 50, width: 500, height: SettingsWindowController.contentSize.height + chrome)
    let content = SettingsWindowController.contentSize.height
    let inTall = SettingsWindowController.fitted(start, chrome: chrome, contentHeight: content, in: tall)
    let inShort = SettingsWindowController.fitted(start, chrome: chrome, contentHeight: content, in: short)
    let dragging = SettingsWindowController.fitted(start, chrome: chrome, contentHeight: content, in: short, keepPosition: true)
    check("屏幕放得下（可用 949pt）时窗口 \(Int(content + chrome))pt 高不动；放不下（可用 600pt）时窗口 600pt 高、"
          + "整个在可用区里；拖动中只改高度、上边缘不动",
          inTall == start && inShort.height == 600 && short.contains(inShort)
          && dragging.height == 600 && dragging.maxY == start.maxY)

    // 深浅色：外观页选了深色，这个窗口也变深；改回跟随系统就不设
    controller.applyTheme()
    let before = window.appearance
    panel.appearance.theme = .dark
    controller.applyTheme()
    let dark = window.appearance?.name
    panel.appearance.theme = .system
    controller.applyTheme()
    check("深浅色：跟随系统时窗口不设外观；选深色时窗口是深色；改回跟随系统又不设",
          before == nil && dark == .darkAqua && window.appearance == nil)

    // 关掉就放掉：窗口连同里面的界面、屏幕变化的监听一起没了，不留东西在后台
    weak var released: SettingsWindowController?
    weak var releasedWindow: NSWindow?
    autoreleasepool {
        let closing = SettingsWindowController(panel: panel, app: FakeAppSettings(), tab: .general)
        released = closing
        releasedWindow = closing.window
        closing.window?.close()
    }
    check("关掉设置窗口后，窗口控制器和窗口都放掉了", released == nil && releasedWindow == nil)

    print(ok ? "设置窗口全部通过" : "设置窗口有失败")
    return ok
}

/// 自检量高度用：单独排某一页（和窗口里的是同一个视图）
private struct SettingsPageProbe: View {
    let tab: SettingsTab
    let panel: PanelSettingsHost
    let app: AppSettingsHost

    var body: some View {
        switch tab {
        case .layout: LayoutSettingsPage(panel: panel)
        case .appearance: AppearanceSettingsPage(panel: panel)
        case .general: GeneralSettingsPage(panel: panel, app: app)
        }
    }
}
