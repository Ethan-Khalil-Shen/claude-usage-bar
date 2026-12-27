import AppKit
import SwiftUI
import TokenEfficiencyCore

// MARK: - ③ 的评审区块（第 4 阶段“手动评审”，2026-11-08）
//
// 一轮的评审放在 ③ 右边“判定依据”下面，整个会话的评审放在 ③ 上方（可以收起）。没评审 / 正在读会话 / 正在评审 / 结果 / 出错。
// 结果整块标“推断”；同一轮以最新一条为准，评审时的 prompt_id 和这一轮现在的对不上就不显示。

struct ReviewSection: View {
    let data: DetailData
    let model: DetailModel
    let kind: ClaudeCallKind
    /// 这一轮现在的 prompt_id（整个会话是 nil）
    let promptId: String?
    /// 不能评审的原因（nil = 可以）
    let blocked: String?

    /// 这一轮（或整个会话，episode = -1）最新的一条评审；一轮的要 prompt_id 对得上
    static func latest(_ reviews: [PromptReview], episode: Int, promptId: String?) -> PromptReview? {
        guard let r = reviews.filter({ $0.episode == episode }).max(by: { $0.createdAt < $1.createdAt }) else { return nil }
        return episode < 0 || r.promptId == promptId ? r : nil
    }

    private var episode: Int { kind.episode ?? -1 }
    private var isSession: Bool { kind == .sessionReview }
    private var sessionId: String? { data.digest?.sessionId }

    var body: some View {
        let newest = data.reviews.filter { $0.episode == episode }.max { $0.createdAt < $1.createdAt }
        let current = Self.latest(data.reviews, episode: episode, promptId: promptId)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(isSession ? "评审整个会话" : "评审这一轮").font(.callout.bold())
                if current != nil { DetailBadge(text: "推断") }
                if isSession, current != nil {
                    Button(model.sessionReviewExpanded ? "收起" : "展开") { model.sessionReviewExpanded.toggle() }
                        .buttonStyle(.link).font(.caption)
                }
            }
            if let r = current {
                if !isSession || model.sessionReviewExpanded {
                    ReviewResultView(review: r, original: isSession ? nil : data.reviewPrompts[episode], isSession: isSession,
                                     onDelete: { model.onDeleteReview?(kind) })
                }
            } else if newest != nil {
                Text("这一轮的内容变了（会话重新读过），之前的评审结果不显示了；要的话点「重新评审…」").font(.callout).foregroundStyle(.secondary)
            }
            controls(hasResult: current != nil)
            if let e = model.reviewErrors[kind] { Text(e).font(.callout).foregroundStyle(Color(nsColor: .systemRed)).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func controls(hasResult: Bool) -> some View {
        if let blocked {
            Text(blocked).font(.caption).foregroundStyle(.secondary)
        } else if model.onReview != nil {
            HStack(spacing: 8) {
                if let c = model.runningCall, c.kind == kind, c.sessionId == sessionId {
                    ProgressView().controlSize(.small)
                    Text("正在评审（在后台调用 claude，最多 2 分钟；关掉窗口、换一轮也会跑完、存好）").font(.callout).foregroundStyle(.secondary)
                    Button("取消") { model.onCancelCall?() }
                } else {
                    let busy = model.busyText(sessionId: sessionId)
                    let preparingThis = model.reviewPreparing == kind
                    Button(hasResult ? "重新评审…" : (isSession ? "评审整个会话…" : "评审这一轮…")) { model.onReview?(kind) }
                        .disabled(busy != nil || model.reviewPreparing != nil || model.summaryPreparing)
                    Text(preparingThis ? "正在读会话…"
                         : busy ?? "会先告诉你要发送什么、大概花多少（Haiku 5.5），确认了才调用；花费不算进菜单栏的总额")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// 一次评审的结果
struct ReviewResultView: View {
    let review: PromptReview
    /// 被评审的 prompt 原文（读不到是 nil）
    let original: String?
    let isSession: Bool
    let onDelete: () -> Void

    var body: some View {
        let r = review
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("结论：" + ReviewAnswerParser.verdictTitle(r.verdict)).font(.callout.bold())
                    .foregroundStyle(r.verdict == "misleading" ? Color(nsColor: .systemRed) : (r.verdict == "helpful" ? Color(nsColor: .systemGreen) : .primary))
                Text("可信度 " + ReviewAnswerParser.confidenceTitle(r.confidence)).font(.callout).foregroundStyle(.secondary)
            }
            if r.issues.isEmpty {
                Text("没有指出问题").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(Array(r.issues.enumerated()), id: \.offset) { _, i in
                    Text("· " + ReviewAnswerParser.typeTitle(i.type) + (i.evidence.isEmpty ? "" : "：" + i.evidence))
                        .font(.callout).textSelection(.enabled)
                }
            }
            if !r.modelSideError.isEmpty {
                Text("是不是模型自己的失误：" + r.modelSideError).font(.callout).textSelection(.enabled)
            }
            if !r.rewrite.isEmpty {
                if isSession {
                    Text("下次怎么写：" + r.rewrite).font(.callout).textSelection(.enabled)
                } else {
                    Text("原文").font(.caption).foregroundStyle(.secondary)
                    Text(original ?? "（读不到原文）").font(.callout).textSelection(.enabled)
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.10)))
                    Text("改写").font(.caption).foregroundStyle(.secondary)
                    Text(r.rewrite).font(.callout).textSelection(.enabled)
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.10)))
                }
            }
            if !r.claudeMdSuggestion.isEmpty {
                Text("CLAUDE.md 建议：" + r.claudeMdSuggestion).font(.callout).textSelection(.enabled)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !r.rewrite.isEmpty { Button(isSession ? "复制建议" : "复制改写") { copyToPasteboard(r.rewrite) }.buttonStyle(.link).font(.caption) }
                if !r.claudeMdSuggestion.isEmpty { Button("复制 CLAUDE.md 规则") { copyToPasteboard(r.claudeMdSuggestion) }.buttonStyle(.link).font(.caption) }
                Button("删除") { onDelete() }.buttonStyle(.link).font(.caption)
            }
            Text(reviewCostLine(r)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

/// 这次评审的花费那一行（和摘要那一行同一个写法）
func reviewCostLine(_ r: PromptReview) -> String {
    let u = r.usageByModel.values.reduce(TokenUsage.zero, +)
    let cost = r.cost.map { "约 \(summaryMoneyText($0))" } ?? "金额没算出来"
    let f = DateFormatter()
    f.dateFormat = "M 月 d 日 HH:mm"
    return "\(f.string(from: r.createdAt)) 评审：输入 \(groupedNumber(u.input + u.cacheWrite + u.cacheRead))、输出 \(groupedNumber(u.output)) token，"
        + "加权 \(weightedText(r.weighted))，\(cost)（\(r.model.map(modelDisplayName) ?? "Haiku 5.5")）"
}
