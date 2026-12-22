//
//  ProviderCardView.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  单平台卡片：名称 + 已用百分比 + 进度条 + 倒计时
//

import SwiftUI

public struct ProviderCardView: View {
    public let kind: ProviderKind
    public let quota: ProviderQuota?
    public let error: QuotaError?

    public init(kind: ProviderKind, quota: ProviderQuota?, error: QuotaError?) {
        self.kind = kind
        self.quota = quota
        self.error = error
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            // 标题行
            HStack {
                Text(kind.displayName)
                    .font(Typography.heading)
                Spacer()
                if let error = error {
                    // 颜色语义与状态栏一致：
                    //   橙 = 会话问题（未登录 / 登录过期，得人去重新登录）
                    //   红 = 机器故障（断连 / 限流 / 5xx，等它自己好）
                    statusBadge(text: errorShortText(error),
                               color: error.isSessionIssue ? SemanticColors.critical : SemanticColors.error)
                } else if let display = quota?.displayPercent, let raw = quota?.primaryUsedPercent {
                    Text("\(display)%")
                        .font(Typography.heading)
                        .foregroundColor(titleColor(raw: raw))
                } else {
                    Text("--")
                        .font(Typography.heading)
                        .foregroundColor(SemanticColors.secondary)
                }
            }

            // 进度条
            if let window = quota?.primaryWindow {
                QuotaProgressBar(percent: window.usedPercent)
                CountdownLabel(resetAt: window.resetAt)

                // 副窗口：7 天限额进度条（带「日均应达」参考线，参考千帆算法）
                if let weekly = quota?.weeklyWindow {
                    HStack(spacing: Spacing.xs) {
                        Text(weekly.displayName)
                            .font(Typography.caption)
                            .foregroundColor(SemanticColors.secondary)
                        QuotaProgressBar(
                            percent: weekly.usedPercent,
                            markerPercent: weekly.expectedPercentByElapsedPeriod(
                                periodSeconds: QuotaWindow.weeklyPeriodSeconds)
                        )
                        Text("\(Int(weekly.usedPercent.rounded()))%")
                            .font(Typography.caption.monospacedDigit())
                            .foregroundColor(SemanticColors.secondary)
                    }
                    // 7 天配额的重置信息：还剩多久 + 具体哪天几点重置
                    WeeklyResetInfo(resetAt: weekly.resetAt)
                }
            } else if let error = error {
                Text(error.localizedDescription)
                    .font(Typography.caption)
                    .foregroundColor(SemanticColors.secondary)
                    .lineLimit(2)
                // 会话失效（未登录 / 登录过期）→ 直接给一键重登按钮，
                // 省得用户去设置面板翻（BUG-2026-12-22-01 的落地动作）
                if kind == .gemini, isSessionProblem(error) {
                    // 用 .plain + 自绘胶囊底（不用 .link / .bordered）：
                    // 那些样式走 AppKit 控件，ImageRenderer 渲染成黄块 + 禁止符，
                    // 自绘则任何渲染路径都正常（也便于截图自查）。
                    Button {
                        GeminiSessionManager.shared.openLoginWindow()
                    } label: {
                        Text("重新登录 Google")
                            .font(Typography.caption)
                            .foregroundColor(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(emptyStateText)
                    .font(Typography.caption)
                    .foregroundColor(SemanticColors.secondary)
            }
        }
        .padding(Spacing.sm)
        .background(SemanticColors.cardBackground)
        .cornerRadius(8)
    }

    /// 是否属于「会话问题」（需要用户重新登录，而不是解析失败）
    private func isSessionProblem(_ error: QuotaError) -> Bool {
        switch error {
        case .sessionMissing, .sessionExpired: return true
        default: return false
        }
    }

    /// 无数据时的说明文案（不同形态的平台缺的东西不一样）
    private var emptyStateText: String {
        switch kind {
        case .gemini: return "未登录网页版（设置 → 登录）"
        case .agy:    return "无数据（在 AGY 里发一条消息即可刷新）"
        default:      return "未配置 API Key"
        }
    }

    /// 标题百分比数字颜色：耗尽恒红，其余按阈值分级
    private func titleColor(raw: Double) -> Color {
        if raw >= 100 { return SemanticColors.error }   // 耗尽 → 红
        return SemanticColors.color(for: raw)
    }

    @ViewBuilder
    private func statusBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(Typography.caption)
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .cornerRadius(4)
    }

    private func errorShortText(_ error: QuotaError) -> String {
        switch error {
        case .keyMissing:      return "无 Key"
        case .keyInvalid:      return "Key 错"
        case .rateLimited:     return "限流"
        case .networkUnreachable: return "离线"
        case .decodingFailed:  return "解析"
        case .serverError:     return "5xx"
        case .cancelled:       return "取消"
        case .mockDisabled:    return "mock"
        case .unknown:         return "?"
        case .sessionMissing:  return "未登录"
        case .sessionExpired:  return "登录过期"
        }
    }
}
