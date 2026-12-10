//
//  UsageSample.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-10.
//  用量历史采样 + 「消耗量」计算（报表的数据基础）。
//
//  【为什么要有这一层】
//  各平台的 API 只返回**当前窗口**的用量，没有历史查询接口 → 历史只能靠本 App
//  自己每轮刷新采样一份。采样点是「水位」（已用百分比），不是「增量」，
//  要得到「某段时间用了多少」必须自己把水位换算成消耗量。
//
//  【水位 → 消耗量的换算】
//  5 小时窗口会重置：重置后水位跳回 0，直接对相邻采样做差会得到负数，
//  简单 diff 会把一次重置前后的用量整个抹掉。
//  正确做法是**按窗口分段**：每段内用水位差累加，段与段之间不直接相减。
//  例：10 → 25 →(重置) 5 → 12
//     段A(10→25) 消耗 15，段B(5→12) 消耗 7，合计 22（而不是 25 或 12）
//

import Foundation

/// 一条用量采样（某平台在某时刻的水位）
public struct UsageSample: Sendable, Equatable {
    public let timestamp: Date
    public let provider: ProviderKind
    /// 主窗口（5h）已用百分比，0-100
    public let usedPercent: Double
    /// 周窗口已用百分比（平台提供才有）
    public let weeklyUsedPercent: Double?
    /// 主窗口的重置时刻（epoch 秒）。**用来判定窗口是否切换过**；nil = 未知
    public let resetEpoch: Double?
    /// 绝对用量（如 token 数 / 次数）。平台不提供时为 nil
    public let absoluteUsed: Double?
    /// 绝对配额总量。平台不提供时为 nil
    public let absoluteTotal: Double?

    public init(
        timestamp: Date,
        provider: ProviderKind,
        usedPercent: Double,
        weeklyUsedPercent: Double? = nil,
        resetEpoch: Double? = nil,
        absoluteUsed: Double? = nil,
        absoluteTotal: Double? = nil
    ) {
        self.timestamp = timestamp
        self.provider = provider
        self.usedPercent = usedPercent
        self.weeklyUsedPercent = weeklyUsedPercent
        self.resetEpoch = resetEpoch
        self.absoluteUsed = absoluteUsed
        self.absoluteTotal = absoluteTotal
    }

    /// 从 ProviderQuota 构造采样（能从窗口里取到的都取）
    public init?(quota: ProviderQuota) {
        guard let pct = quota.primaryUsedPercent else { return nil }
        // 百分比模式下 total 恒为 100 → 不是真实绝对量，不采
        let isAbsolute = quota.primaryWindow.map { $0.total > 0 && $0.total != 100 } ?? false
        self.init(
            timestamp: quota.capturedAt,
            provider: quota.provider,
            usedPercent: pct,
            weeklyUsedPercent: quota.weeklyWindow?.usedPercent,
            resetEpoch: quota.primaryWindow?.resetAt.timeIntervalSince1970,
            absoluteUsed: isAbsolute ? quota.primaryWindow?.used : nil,
            absoluteTotal: isAbsolute ? quota.primaryWindow?.total : nil
        )
    }
}

/// 消耗量计算（纯逻辑，可单测）
public enum UsageConsumption {

    /// 一段采样序列的**消耗量**（百分点）。
    ///
    /// 按窗口分段，段内用水位差累加（见文件头说明）。
    /// - Returns: 消耗的百分点数；样本不足时返回 0
    public static func consumption(of samples: [UsageSample]) -> Double {
        guard samples.count >= 2 else { return 0 }

        var total = 0.0
        var segmentStartUsed = samples[0].usedPercent
        var segmentLastUsed = samples[0].usedPercent
        var segmentReset = samples[0].resetEpoch

        for sample in samples.dropFirst() {
            if sample.resetEpoch == segmentReset {
                segmentLastUsed = sample.usedPercent
            } else {
                // 窗口切换：结算上一段，开新段
                total += max(0, segmentLastUsed - segmentStartUsed)
                segmentStartUsed = sample.usedPercent
                segmentLastUsed = sample.usedPercent
                segmentReset = sample.resetEpoch
            }
        }
        total += max(0, segmentLastUsed - segmentStartUsed)
        return total
    }

    /// 一段采样序列的**平均水位**（百分比）—— 「配额占用水平」视角
    public static func averageLevel(of samples: [UsageSample]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0) { $0 + $1.usedPercent } / Double(samples.count)
    }

    /// 一段采样序列的**峰值水位**（百分比）
    public static func peakLevel(of samples: [UsageSample]) -> Double {
        samples.map(\.usedPercent).max() ?? 0
    }
}

// MARK: - 时间粒度

/// 报表的时间粒度（X 轴的一个桶 = 一段时间）
public enum UsageGranularity: String, CaseIterable, Identifiable, Sendable {
    case hour
    case day
    case week
    case month
    case year

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hour:  return "小时"
        case .day:   return "日"
        case .week:  return "周"
        case .month: return "月"
        case .year:  return "年"
        }
    }

    /// 桶起点（把时间戳归到所属桶的起点）
    public func bucketStart(for date: Date, calendar: Calendar = .current) -> Date {
        // 【注意】统一用 dateComponents + date(from:) 构造，
        // 不用 `date(bySetting:value:of:)` —— 后者在某些 Foundation 版本里
        // 会把「设置 minute=0」进位到下一小时（实测 14:37 → 15:00）。
        switch self {
        case .hour:
            let comps = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            return calendar.date(from: comps) ?? date
        case .day:
            let comps = calendar.dateComponents([.year, .month, .day], from: date)
            return calendar.date(from: comps) ?? date
        case .week:
            // 周一为一周之始（对齐 ISO）
            var cal = calendar
            cal.firstWeekday = 2
            let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            return cal.date(from: comps) ?? calendar.startOfDay(for: date)
        case .month:
            let comps = calendar.dateComponents([.year, .month], from: date)
            return calendar.date(from: comps) ?? date
        case .year:
            let comps = calendar.dateComponents([.year], from: date)
            return calendar.date(from: comps) ?? date
        }
    }
}
