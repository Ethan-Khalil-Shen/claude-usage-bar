// 正式版的 Bundle ID 和测试副本（local.claude-usage-bar.test，用 scripts/test-copy.sh 生成和运行）：
//   - 不读钥匙串、不联网，额度用固定的假数据；
//   - 必须用单独的主目录（环境变量 CFFIXED_USER_HOME）启动。这样它的会话记录、窗口记录（2026-11-10 起是 windows.<Bundle ID>.json）、
//     引擎的库、开机自启都在那个目录里，
//     不碰正式版的数据；设置存在它自己的 Bundle ID 下，也不碰正式版的设置。

import Foundation

enum AppIdentity {
    static let officialBundleID = "local.claude-usage-bar"
}

enum TestCopy {
    static let bundleID = "local.claude-usage-bar.test"
    static let isActive = Bundle.main.bundleIdentifier == bundleID
    /// 菜单头部套餐名的位置显示这个，一看就知道是假数据
    static let planName = "测试版 · 假数据"

    /// 测试副本没用单独的主目录启动时，不运行（直接在访达里双击、或者没用 scripts/test-copy.sh 时会这样）。
    static func requireSeparateHome() {
        guard isActive else { return }
        let fake = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        let real = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
        let standardized = { (path: String) in URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path }
        let sharesRealHome = fake.isEmpty || (!real.isEmpty && standardized(fake) == standardized(real))
        guard sharesRealHome else { return }
        FileHandle.standardError.write(Data(("测试版（\(bundleID)）要用单独的主目录运行，免得碰正式版的数据。"
            + "请用 scripts/test-copy.sh run 启动。\n").utf8))
        exit(2)
    }

    /// 固定的假额度：5 小时窗口 42%、本周全部模型 23%、本周 Opus 61%。重置时间按现在往后推，取的时间就是现在，
    /// 所以圆环和菜单上的显示和真的一样（颜色、「还剩多久」都正常）。
    static func fakeSnapshot(now: Date = Date()) -> Snapshot {
        Snapshot(session: Meter(title: "5 小时窗口", percent: 42, resetsAt: now.addingTimeInterval(2 * 3600 + 15 * 60)),
                 weekly: [Meter(title: "本周 · 全部模型", percent: 23, resetsAt: now.addingTimeInterval(3 * 86400)),
                          Meter(title: "本周 · Opus", percent: 61, resetsAt: now.addingTimeInterval(3 * 86400))],
                 fetchedAt: now)
    }
}

// MARK: - 自检

/// 正式版的 Bundle ID 和测试副本的假数据（--selftest 的一组）。
func runTestCopySelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ condition: Bool) {
        print((condition ? "通过  " : "失败  ") + name)
        if !condition { ok = false }
    }
    check("正式版的 Bundle ID 是 local.claude-usage-bar，和测试副本不同",
          AppIdentity.officialBundleID == "local.claude-usage-bar" && TestCopy.bundleID != AppIdentity.officialBundleID)
    let now = Date(timeIntervalSince1970: 1_793_000_000)
    let fake = TestCopy.fakeSnapshot(now: now)
    check("测试副本的假额度：5 小时 42%、2 小时 15 分后重置，本周两项，取的时间就是现在",
          fake.session.percent == 42 && fake.session.resetsAt == now.addingTimeInterval(8100)
              && fake.weekly.map(\.percent) == [23, 61] && fake.fetchedAt == now)
    return ok
}
