//
//  UsageAggregator.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-10.
//  采样 → 图表数据 的聚合（纯逻辑，可单测）。
//
//  【借鉴 CC Switch 的做法】
//  cc-switch 的 `usage_daily_rollups` 表按「日期 + 维度键」预聚合，
//  查询时直接 GROUP BY，避免每次扫原始行。本文件是同一思路的内存版：
//  采样 → 按时间桶分组 → 每桶算消耗量 / 均值 / 峰值。
//
//  【与 cc-switch 的根本差异】
//  cc-switch 代理请求，能拿到**每次请求的精确 token 数**；
//  本 app 只有各平台的**配额水位**，只能把水位差换算成消耗量
//  （见 UsageConsumption，窗口重置会打断差分）。
//

import Foundation

/// 一个时间桶（X 轴上的一个点）
public struct UsageBucket: Identifiable, Sendable, Equatable {
    public let start: Date
    public let end: Date
    /// 消耗量（百分点）
    public let consumption: Double
    /// 平均水位（%）
    public let averageLevel: Double
    /// 峰值水位（%）
    public let peakLevel: Double
    /// 采样条数
    public let sampleCount: Int

    public var id: Date { start }

    public init(
        start: Date,
        end: Date,
        consumption: Double,
        averageLevel: Double,
        peakLevel: Double,
        sampleCount: Int
    ) {
        self.start = start
        self.end = end
        self.consumption = consumption
        self.averageLevel = averageLevel
        self.peakLevel = peakLevel
        self.sampleCount = sampleCount
    }
}

/// 堆叠占比桶里的一项（某平台在某桶内的份额）
public struct ShareItem: Identifiable, Sendable, Equatable {
    public let provider: ProviderKind
    /// 该桶内该平台的消耗量（百分点）
    public let consumption: Double
    /// 占该桶总消耗的比例（0~1）
    public let ratio: Double

    public var id: ProviderKind { provider }

    public init(provider: ProviderKind, consumption: Double, ratio: Double) {
        self.provider = provider
        self.consumption = consumption
        self.ratio = ratio
    }
}

/// 堆叠占比桶
public struct ShareBucket: Identifiable, Sendable, Equatable {
    public let start: Date
    public let items: [ShareItem]

    public var id: Date { start }
    /// 该桶总消耗
    public var total: Double { items.reduce(0) { $0 + $1.consumption } }
}

public enum UsageAggregator {

    /// 单平台按粒度聚合
    public static func buckets(
        for samples: [UsageSample],
        granularity: UsageGranularity,
        calendar: Calendar = .current
    ) -> [UsageBucket] {
        guard !samples.isEmpty else { return [] }
        let grouped = groupByBucket(samples, granularity: granularity, calendar: calendar)
        return grouped.map { start, items in
            UsageBucket(
                start: start,
                end: nextBucket(after: start, granularity: granularity, calendar: calendar),
                consumption: UsageConsumption.consumption(of: items),
                averageLevel: UsageConsumption.averageLevel(of: items),
                peakLevel: UsageConsumption.peakLevel(of: items),
                sampleCount: items.count
            )
        }
        .sorted { $0.start < $1.start }
    }

    /// 多平台堆叠占比（每个桶内各平台的消耗份额）
    public static func shareBuckets(
        for samples: [UsageSample],
        granularity: UsageGranularity,
        calendar: Calendar = .current
    ) -> [ShareBucket] {
        guard !samples.isEmpty else { return [] }

        // 先按 provider + 桶分组，算出每组的消耗量
        var consumptionByBucketProvider: [Date: [ProviderKind: Double]] = [:]
        let byProvider = Dictionary(grouping: samples, by: \.provider)
        for (provider, providerSamples) in byProvider {
            let grouped = groupByBucket(providerSamples, granularity: granularity, calendar: calendar)
            for (start, items) in grouped {
                let c = UsageConsumption.consumption(of: items)
                consumptionByBucketProvider[start, default: [:]][provider] = c
            }
        }

        return consumptionByBucketProvider.keys.sorted().map { start in
            let map = consumptionByBucketProvider[start] ?? [:]
            let total = map.values.reduce(0, +)
            let items = map.map { provider, consumption in
                ShareItem(
                    provider: provider,
                    consumption: consumption,
                    ratio: total > 0 ? consumption / total : 0
                )
            }
            .sorted { $0.consumption > $1.consumption }
            return ShareBucket(start: start, items: items)
        }
    }

    // MARK: - 内部

    /// 按时间桶分组（保持桶内按时间升序）
    private static func groupByBucket(
        _ samples: [UsageSample],
        granularity: UsageGranularity,
        calendar: Calendar
    ) -> [Date: [UsageSample]] {
        var result: [Date: [UsageSample]] = [:]
        for sample in samples {
            let key = granularity.bucketStart(for: sample.timestamp, calendar: calendar)
            result[key, default: []].append(sample)
        }
        for key in result.keys {
            result[key]?.sort { $0.timestamp < $1.timestamp }
        }
        return result
    }

    /// 下一个桶的起点
    private static func nextBucket(
        after start: Date,
        granularity: UsageGranularity,
        calendar: Calendar
    ) -> Date {
        switch granularity {
        case .hour:
            return calendar.date(byAdding: .hour, value: 1, to: start) ?? start
        case .day:
            return calendar.date(byAdding: .day, value: 1, to: start) ?? start
        case .week:
            return calendar.date(byAdding: .day, value: 7, to: start) ?? start
        case .month:
            return calendar.date(byAdding: .month, value: 1, to: start) ?? start
        case .year:
            return calendar.date(byAdding: .year, value: 1, to: start) ?? start
        }
    }
}
