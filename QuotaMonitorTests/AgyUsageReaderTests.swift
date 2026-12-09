//
//  AgyUsageReaderTests.swift
//  QuotaMonitorTests
//
//  验证 AGY（Antigravity CLI）本地快照的解析与映射。
//  关键口径：AGY 给的是**剩余**比例，状态栏要的是**已用**百分比 —— 方向不能搞反。
//

import XCTest
@testable import QuotaMonitor

final class AgyUsageReaderTests: XCTestCase {

    // MARK: - 辅助

    /// 「距今 N 秒后」的 ISO8601 UTC 时间戳。
    /// 【为什么动态生成】reset_time 一旦写成硬编码日期，测试就会随日历推移
    /// 变成「窗口已过期」→ 归零 → 断言全挂（2026-12-09 实测踩到）。
    private static func isoAfter(_ seconds: TimeInterval) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date().addingTimeInterval(seconds))
    }

    private func stateJSON(
        five: String? = nil,
        weekly: String? = nil,
        updatedEpoch: Double = Date().timeIntervalSince1970
    ) -> Data {
        let fiveBlock = five ?? """
        {"bucket_key":"gemini-5h","used_percent":15,"remaining_percent":85,
         "remaining_fraction":0.85,"reset_time":"\(Self.isoAfter(5 * 3600))"}
        """
        let weeklyBlock = weekly ?? """
        {"bucket_key":"gemini-weekly","used_percent":40,"remaining_percent":60,
         "remaining_fraction":0.60,"reset_time":"\(Self.isoAfter(7 * 24 * 3600))"}
        """
        var parts: [String] = []
        parts.append("\"schema_version\":1")
        parts.append("\"updated_at_epoch\":\(updatedEpoch)")
        parts.append("\"plan_tier\":\"Google AI Pro\"")
        parts.append("\"model_name\":\"Gemini 4 Neon\"")
        parts.append("\"model_effort\":\"medium\"")
        parts.append("\"context_used_percent\":11.8")
        parts.append("\"five_hour\":\(fiveBlock)")
        parts.append("\"weekly\":\(weeklyBlock)")
        return ("{" + parts.joined(separator: ",") + "}").data(using: .utf8)!
    }

    // MARK: - 主路径

    func testParse_mapsFiveHourAndWeekly() throws {
        let now = Date()
        let quota = try XCTUnwrap(AgyUsageReader.parse(stateJSON: stateJSON(), now: now))

        XCTAssertEqual(quota.provider, .agy)

        let primary = try XCTUnwrap(quota.primaryWindow)
        XCTAssertEqual(primary.displayName, "5h")
        XCTAssertEqual(primary.usedPercent, 15, accuracy: 0.01)
        XCTAssertEqual(primary.remainingPercent, 85, accuracy: 0.01)

        let weekly = try XCTUnwrap(quota.weeklyWindow)
        XCTAssertEqual(weekly.displayName, "7d")
        XCTAssertEqual(weekly.usedPercent, 40, accuracy: 0.01)

        XCTAssertEqual(primary.resetAt.timeIntervalSince(now), 5 * 3600, accuracy: 60,
                       "reset_time 应按 UTC 解析（默认 = now + 5h）")
    }

    /// 关键方向：AGY 给剩余 0.85 → 已用必须是 15%，不是 85%
    func testParse_remainingFractionOnly_computesUsed() throws {
        let json = """
        {"five_hour":{"bucket_key":"gemini-5h","remaining_fraction":0.85,
         "reset_time":"\(Self.isoAfter(5 * 3600))"}}
        """.data(using: .utf8)!
        let quota = try XCTUnwrap(AgyUsageReader.parse(stateJSON: json, now: Date()))
        let primary = try XCTUnwrap(quota.primaryWindow)
        XCTAssertEqual(primary.usedPercent, 15, accuracy: 0.01,
                       "剩余 85% → 已用 15%（方向不能反）")
    }

    func testParse_remainingPercentOnly_computesUsed() throws {
        let json = """
        {"five_hour":{"bucket_key":"gemini-5h","remaining_percent":60,
         "reset_time":"\(Self.isoAfter(5 * 3600))"}}
        """.data(using: .utf8)!
        let quota = try XCTUnwrap(AgyUsageReader.parse(stateJSON: json, now: Date()))
        let primary = try XCTUnwrap(quota.primaryWindow)
        XCTAssertEqual(primary.usedPercent, 40, accuracy: 0.01)
    }

    // MARK: - 过期归零

    /// AGY 闲置期间旧 5h 窗口已重置 → 归零（而不是一直留着旧百分比）
    func testParse_expiredWindow_resetsToZero() throws {
        let now = Date()
        // reset_time 在 1 小时前 → 窗口已重置
        let expiredFive = """
        {"bucket_key":"gemini-5h","used_percent":15,"remaining_fraction":0.85,
         "reset_time":"\(Self.isoAfter(-3600))"}
        """
        let quota = try XCTUnwrap(AgyUsageReader.parse(
            stateJSON: stateJSON(five: expiredFive), now: now))
        let primary = try XCTUnwrap(quota.primaryWindow)
        XCTAssertEqual(primary.usedPercent, 0, accuracy: 0.01,
                       "5h 窗口已过期 → 归零")
        XCTAssertEqual(quota.raw?["windowExpired"] as? Bool, true)
    }

    func testParse_notExpired_keepsValue() throws {
        let now = Date()
        let quota = try XCTUnwrap(AgyUsageReader.parse(stateJSON: stateJSON(), now: now))
        XCTAssertEqual(quota.raw?["windowExpired"] as? Bool, false)
    }

    // MARK: - 陈旧标记

    func testParse_stale_whenUpdatedLongAgo() throws {
        let now = Date()
        // updated_at 距今 2 小时 > 30 分钟阈值
        let quota = try XCTUnwrap(AgyUsageReader.parse(
            stateJSON: stateJSON(updatedEpoch: now.timeIntervalSince1970 - 7200), now: now))
        XCTAssertEqual(quota.raw?["stale"] as? Bool, true)
    }

    func testParse_notStale_whenFresh() throws {
        let now = Date()
        let quota = try XCTUnwrap(AgyUsageReader.parse(
            stateJSON: stateJSON(updatedEpoch: now.timeIntervalSince1970 - 60), now: now))
        XCTAssertEqual(quota.raw?["stale"] as? Bool, false)
    }

    // MARK: - 异常输入

    func testParse_invalidJSON_returnsNil() {
        let bad = "{不是 JSON".data(using: .utf8)!
        XCTAssertNil(AgyUsageReader.parse(stateJSON: bad, now: Date()))
    }

    func testParse_noQuotaFields_returnsNil() {
        let empty = """
        {"schema_version":1,"updated_at_epoch":1796301000}
        """.data(using: .utf8)!
        XCTAssertNil(AgyUsageReader.parse(stateJSON: empty, now: Date()))
    }

    // MARK: - 文件层

    func testFetchQuota_missingFile_throwsDecodingFailed() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-test-missing-\(UUID().uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path))
        XCTAssertThrowsError(try AgyUsageReader.fetchQuota(directory: tmp)) { error in
            guard case QuotaError.decodingFailed(let kind, let underlying)? =
                    error as? QuotaError else {
                return XCTFail("应抛 decodingFailed，实际：\(error)")
            }
            XCTAssertEqual(kind, .agy)
            XCTAssertTrue(underlying.contains("AGY"), "错误文案应说明是 AGY：\(underlying)")
        }
    }

    func testFetchQuota_readsSnapshotFile() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try stateJSON().write(to: tmp.appendingPathComponent("state.json"))

        let quota = try AgyUsageReader.fetchQuota(directory: tmp)
        XCTAssertEqual(quota.primaryWindow?.usedPercent ?? 0, 15, accuracy: 0.01)
    }

    // MARK: - read() 三分支

    func testRead_missingSnapshot_isUnavailable() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-read-\(UUID().uuidString)")
        guard case .unavailable = AgyUsageReader.read(directory: tmp) else {
            return XCTFail("快照不存在时应是 unavailable（无数据，不是故障）")
        }
    }

    func testRead_validSnapshot_isQuota() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try stateJSON().write(to: tmp.appendingPathComponent("state.json"))

        guard case .quota(let q) = AgyUsageReader.read(directory: tmp) else {
            return XCTFail("合法快照应是 quota")
        }
        XCTAssertEqual(q.primaryWindow?.usedPercent ?? 0, 15, accuracy: 0.01)
    }

    func testRead_brokenSnapshot_isInvalid() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("{坏文件".utf8).write(to: tmp.appendingPathComponent("state.json"))

        guard case .invalid = AgyUsageReader.read(directory: tmp) else {
            return XCTFail("坏文件应是 invalid")
        }
    }

    // MARK: - ISO8601

    func testParseISO8601_withAndWithoutFractionalSeconds() throws {
        let a = AgyUsageReader.parseISO8601("2026-12-03T18:00:00Z")
        let b = AgyUsageReader.parseISO8601("2026-12-03T18:00:00.123Z")
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        let da = try XCTUnwrap(a)
        let db = try XCTUnwrap(b)
        // 两者本就是不同时刻（一个带 .123 毫秒），只要求都能解析且落在同一秒内
        XCTAssertEqual(da.timeIntervalSince1970, db.timeIntervalSince1970, accuracy: 1.0)
    }
}
