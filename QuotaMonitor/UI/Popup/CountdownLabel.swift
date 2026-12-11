//
//  CountdownLabel.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  倒计时标签：每 1s 刷新，SwiftUI relative time
//

import SwiftUI

public struct CountdownLabel: View {
    public let resetAt: Date

    @State private var now: Date = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    public init(resetAt: Date) {
        self.resetAt = resetAt
    }

    public var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
                .font(.system(size: 9))
            Text("重置于 \(resetAt, style: .relative)")
            Text("·")
            Text(resetAt, style: .time)
        }
        .font(Typography.caption)
        .foregroundColor(SemanticColors.secondary)
        .onReceive(timer) { _ in
            now = Date()
        }
    }
}

/// 周窗口（7 天配额）的重置信息：**剩余时长 + 绝对时间**。
///
/// 与主窗口的 `CountdownLabel` 区分开：主窗口只显示「重置于 x 小时后 · HH:mm」，
/// 而 7 天窗口跨天，必须说清「还剩几天几小时」和「具体哪天几点重置」。
public struct WeeklyResetInfo: View {
    public let resetAt: Date

    @State private var now: Date = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    public init(resetAt: Date) {
        self.resetAt = resetAt
    }

    public var body: some View {
        let remain = resetAt.timeIntervalSince(now)
        if remain > 0 {
            HStack(spacing: 4) {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                Text("余 \(QuotaResetFormatter.remainingText(seconds: remain))")
                Text("·")
                Text("\(QuotaResetFormatter.absoluteText(date: resetAt)) 重置")
            }
            .font(Typography.caption)
            .foregroundColor(SemanticColors.secondary)
            .onReceive(timer) { _ in
                now = Date()
            }
        }
    }
}
