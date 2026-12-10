//
//  UsageHistoryTests.swift
//  QuotaMonitorTests
//
//  验证用量历史：消耗量换算（窗口重置感知）、时间桶聚合、SQLite 存取。
//

import XCTest
@testable import QuotaMonitor

final class UsageHistoryTests: XCTestCase {

    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(
        _ minutesAgo: Double,
        used: Double,
        resetEpoch: Double? = 1_000_000,
        provider: ProviderKind = .kimi
    ) -> UsageSample {
        UsageSample(
            timestamp: base.addingTimeInterval(-minutesAgo * 60),
            provider: provider,
            usedPercent: used,
            weeklyUsedPercent: nil,
            resetEpoch: resetEpoch,
            absoluteUsed: nil,
            absoluteTotal: nil
        )
    }

    // MARK: - 消耗量换算

    /// 同一窗口内水位递增 → 消耗量 = 差值
    func testConsumption_sameWindow_isDifference() {
        let samples = [
            sample(30, used: 10),
            sample(20, used: 18),
            sample(10, used: 25),
        ]
        XCTAssertEqual(UsageConsumption.consumption(of: samples), 15, accuracy: 0.001)
    }

    /// 窗口重置：按段结算，不能直接相减（否则重置会抹掉用量）
    func testConsumption_windowReset_splitsSegments() {
        let samples = [
            sample(40, used: 10, resetEpoch: 1_000_000),
            sample(30, used: 25, resetEpoch: 1_000_000),
            sample(20, used: 5,  resetEpoch: 2_000_000),   // 重置了
            sample(10, used: 12, resetEpoch: 2_000_000),
        ]
        // 段A: 10→25 = 15；段B: 5→12 = 7；合计 22
        XCTAssertEqual(UsageConsumption.consumption(of: samples), 22, accuracy: 0.001)
    }

    /// 被动流失（水位下降）不算消耗，钳到 0
    func testConsumption_passiveDrop_clampsToZero() {
        let samples = [
            sample(20, used: 25),
            sample(10, used: 18),
        ]
        XCTAssertEqual(UsageConsumption.consumption(of: samples), 0, accuracy: 0.001)
    }

    func testConsumption_insufficientSamples_isZero() {
        XCTAssertEqual(UsageConsumption.consumption(of: []), 0)
        XCTAssertEqual(UsageConsumption.consumption(of: [sample(10, used: 5)]), 0)
    }

    // MARK: - 时间桶聚合

    func testBuckets_groupByDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 10))!
        let samples = [
            UsageSample(timestamp: day1, provider: .kimi, usedPercent: 10, resetEpoch: 1),
            UsageSample(timestamp: day1.addingTimeInterval(3600), provider: .kimi, usedPercent: 30, resetEpoch: 1),
            UsageSample(timestamp: day2, provider: .kimi, usedPercent: 40, resetEpoch: 1),
        ]
        let buckets = UsageAggregator.buckets(for: samples, granularity: .day, calendar: cal)
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets[0].consumption, 20, accuracy: 0.001)   // 10→30
        XCTAssertEqual(buckets[1].consumption, 0, accuracy: 0.001)    // 单点
        XCTAssertEqual(buckets[0].sampleCount, 2)
    }

    /// 堆叠占比：各平台消耗份额归一化到 1
    func testShareBuckets_normalizesRatios() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let t = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!

        let samples = [
            UsageSample(timestamp: t, provider: .kimi, usedPercent: 0, resetEpoch: 1),
            UsageSample(timestamp: t.addingTimeInterval(3600), provider: .kimi, usedPercent: 20, resetEpoch: 1),
            UsageSample(timestamp: t, provider: .minimax, usedPercent: 0, resetEpoch: 1),
            UsageSample(timestamp: t.addingTimeInterval(3600), provider: .minimax, usedPercent: 10, resetEpoch: 1),
        ]
        let buckets = UsageAggregator.shareBuckets(for: samples, granularity: .day, calendar: cal)
        XCTAssertEqual(buckets.count, 1)
        let bucket = try XCTUnwrap(buckets.first)
        XCTAssertEqual(bucket.total, 30, accuracy: 0.001)
        XCTAssertEqual(bucket.items.reduce(0) { $0 + $1.ratio }, 1.0, accuracy: 0.001)
        XCTAssertEqual(bucket.items.first?.provider, .kimi)          // 消耗多的排前面
        XCTAssertEqual(bucket.items.first?.ratio ?? 0, 20.0 / 30.0, accuracy: 0.001)
    }

    // MARK: - 粒度

    func testGranularity_bucketStart() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 14, minute: 37))!

        let hour = UsageGranularity.hour.bucketStart(for: date, calendar: cal)
        XCTAssertEqual(cal.component(.minute, from: hour), 0)
        XCTAssertEqual(cal.component(.hour, from: hour), 14)

        let day = UsageGranularity.day.bucketStart(for: date, calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: day), 0)

        let month = UsageGranularity.month.bucketStart(for: date, calendar: cal)
        XCTAssertEqual(cal.component(.day, from: month), 1)
        XCTAssertEqual(cal.component(.month, from: month), 12)

        let year = UsageGranularity.year.bucketStart(for: date, calendar: cal)
        XCTAssertEqual(cal.component(.month, from: year), 1)
        XCTAssertEqual(cal.component(.day, from: year), 1)
    }

    // MARK: - SQLite 存取

    func testStore_writeAndReadBack() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usage-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = UsageHistoryStore(path: url)
        let s1 = UsageSample(timestamp: base, provider: .kimi, usedPercent: 12.5,
                            weeklyUsedPercent: 40, resetEpoch: 999, absoluteUsed: 100, absoluteTotal: 1000)
        let s2 = UsageSample(timestamp: base.addingTimeInterval(600), provider: .agy, usedPercent: 7)
        await store.write([s1, s2])

        let all = await store.samples()
        XCTAssertEqual(all.count, 2)
        let kimi = try XCTUnwrap(all.first { $0.provider == .kimi })
        XCTAssertEqual(kimi.usedPercent, 12.5, accuracy: 0.001)
        XCTAssertEqual(kimi.weeklyUsedPercent ?? 0, 40, accuracy: 0.001)
        XCTAssertEqual(kimi.resetEpoch ?? 0, 999, accuracy: 0.001)
        XCTAssertEqual(kimi.absoluteUsed ?? 0, 100, accuracy: 0.001)
        XCTAssertEqual(kimi.absoluteTotal ?? 0, 1000, accuracy: 0.001)

        let onlyKimi = await store.samples(provider: .kimi)
        XCTAssertEqual(onlyKimi.count, 1)
        XCTAssertEqual(onlyKimi.first?.provider, .kimi)
    }

    /// 降采样：同平台 5 分钟内的旧记录要被顶掉
    func testStore_downsamplesWithinInterval() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usage-ds-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = UsageHistoryStore(path: url)
        await store.write([
            UsageSample(timestamp: base, provider: .kimi, usedPercent: 10),
            UsageSample(timestamp: base.addingTimeInterval(60), provider: .kimi, usedPercent: 12),
            UsageSample(timestamp: base.addingTimeInterval(120), provider: .kimi, usedPercent: 15),
        ])
        let all = await store.samples(provider: .kimi)
        XCTAssertEqual(all.count, 1, "5 分钟内只应保留最新一条")
        XCTAssertEqual(all.first?.usedPercent ?? 0, 15, accuracy: 0.001)
    }

    /// 时间范围过滤
    func testStore_filtersByRange() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usage-range-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = UsageHistoryStore(path: url)
        await store.write([
            UsageSample(timestamp: base, provider: .kimi, usedPercent: 10),
            UsageSample(timestamp: base.addingTimeInterval(7200), provider: .kimi, usedPercent: 20),
        ])
        let recent = await store.samples(provider: .kimi, since: base.addingTimeInterval(3600))
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent.first?.usedPercent ?? 0, 20, accuracy: 0.001)
    }
}
