//
//  QuotaSnapshotExporterTests.swift
//  QuotaMonitorTests
//
//  验证对外只读快照出口（CC-Remote 消费契约）：
//    路径 ~/Library/Application Support/QuotaMonitor/quota_snapshot.json
//    载荷 {"updatedAt": <epoch ms>, "items": {"M": <0~100|null>, "G": <0~100|null>}}
//    红线：只有这三个字段；无凭据；原子替换
//

import XCTest
@testable import QuotaMonitor

final class QuotaSnapshotExporterTests: XCTestCase {

    // MARK: - Helpers

    private func quota(_ kind: ProviderKind, _ used: Double) -> ProviderQuota {
        ProviderQuota(
            provider: kind,
            primaryWindow: QuotaWindow(total: 100, used: used,
                                       resetAt: Date(timeIntervalSince1970: 1_700_000_000),
                                       displayName: "5h")
        )
    }

    private func encode(_ payload: QuotaSnapshotPayload) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func tempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quota_snapshot_tests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 载荷结构

    func testMakePayload_mapsMiniMaxAndGemini() {
        let payload = QuotaSnapshotExporter.makePayload(from: [
            .minimax: quota(.minimax, 57),
            .gemini: quota(.gemini, 17)
        ])
        XCTAssertEqual(payload.items.m, 57)
        XCTAssertEqual(payload.items.g, 17)
    }

    func testMakePayload_ignoresOtherProviders() {
        let payload = QuotaSnapshotExporter.makePayload(from: [
            .kimi: quota(.kimi, 40),
            .glm: quota(.glm, 30),
            .volcengine: quota(.volcengine, 20),
            .baidu: quota(.baidu, 10)
        ])
        XCTAssertNil(payload.items.m)
        XCTAssertNil(payload.items.g)
    }

    func testMakePayload_unknownPlatform_isNullNotMissingKey() throws {
        let json = try encode(QuotaSnapshotExporter.makePayload(from: [:]))
        let items = try XCTUnwrap(json["items"] as? [String: Any])
        // 键必须存在且值为 null（不是"键消失"）
        XCTAssertTrue(items.keys.contains("M"))
        XCTAssertTrue(items.keys.contains("G"))
        XCTAssertTrue(items["M"] is NSNull)
        XCTAssertTrue(items["G"] is NSNull)
    }

    func testPayload_topLevelHasExactlyUpdatedAtAndItems() throws {
        let json = try encode(QuotaSnapshotExporter.makePayload(from: [:]))
        XCTAssertEqual(Set(json.keys), ["updatedAt", "items"])
    }

    func testPayload_updatedAt_isEpochMilliseconds() {
        let now = Date(timeIntervalSince1970: 1_795_483_609)
        let payload = QuotaSnapshotExporter.makePayload(from: [:], now: now)
        XCTAssertEqual(payload.updatedAt, 1_795_483_609_000)
    }

    func testPayload_roundsToNearestInteger() {
        // 取整口径与状态栏完全一致（ProviderQuota.displayPercent：.toNearestOrAwayFromZero）
        // 注意别用 x.5：56.5/100*100 在二进制浮点下是 56.499999999999996，会被舍成 56
        let payload = QuotaSnapshotExporter.makePayload(from: [
            .minimax: quota(.minimax, 56.6),
            .gemini: quota(.gemini, 16.4)
        ])
        XCTAssertEqual(payload.items.m, 57)
        XCTAssertEqual(payload.items.g, 16)
    }

    func testPayload_clampsTo0To100() {
        let payload = QuotaSnapshotExporter.makePayload(from: [
            .minimax: quota(.minimax, 150),
            .gemini: quota(.gemini, -20)
        ])
        XCTAssertEqual(payload.items.m, 100)
        XCTAssertEqual(payload.items.g, 0)
    }

    // MARK: - 红线：不含凭据

    func testPayload_carriesNoCredentialMaterial() throws {
        let json = try encode(QuotaSnapshotExporter.makePayload(from: [
            .minimax: quota(.minimax, 57),
            .gemini: quota(.gemini, 17)
        ]))
        let text = String(data: try JSONEncoder().encode(
            QuotaSnapshotExporter.makePayload(from: [.minimax: quota(.minimax, 57)])
        ), encoding: .utf8) ?? ""
        for forbidden in ["apiKey", "api_key", "token", "cookie", "account", "email",
                         "sk-", "Authorization", "password"] {
            XCTAssertFalse(text.lowercased().contains(forbidden.lowercased()),
                           "载荷不应出现凭据类字段：\(forbidden)")
        }
        // 顶层只有两个键
        XCTAssertEqual(Set(json.keys), ["updatedAt", "items"])
    }

    // MARK: - 写盘

    func testFileURL_isUnderApplicationSupport() {
        let url = QuotaSnapshotExporter.fileURL()
        XCTAssertTrue(url.path.hasSuffix("/Library/Application Support/QuotaMonitor/quota_snapshot.json"),
                      "实际路径：\(url.path)")
    }

    func testWrite_createsFileWithExpectedJSON() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("quota_snapshot.json")

        let payload = QuotaSnapshotExporter.makePayload(from: [
            .minimax: quota(.minimax, 57),
            .gemini: quota(.gemini, 17)
        ], now: Date(timeIntervalSince1970: 1_795_483_609))
        try QuotaSnapshotExporter.write(payload, to: target)

        let data = try Data(contentsOf: target)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = try XCTUnwrap(json["items"] as? [String: Any])
        XCTAssertEqual(items["M"] as? Int, 57)
        XCTAssertEqual(items["G"] as? Int, 17)
        XCTAssertEqual(json["updatedAt"] as? Int64 ?? Int64(json["updatedAt"] as? Int ?? -1),
                       1_795_483_609_000)
    }

    func testWrite_isAtomicAndLeavesNoTempFiles() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("quota_snapshot.json")

        try QuotaSnapshotExporter.write(QuotaSnapshotExporter.makePayload(from: [:]), to: target)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.contains(".tmp") }
        XCTAssertTrue(leftovers.isEmpty, "原子替换不应残留临时文件：\(leftovers)")
    }

    func testWrite_overwritesExistingFileAtomically() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("quota_snapshot.json")

        try QuotaSnapshotExporter.write(
            QuotaSnapshotExporter.makePayload(from: [.minimax: quota(.minimax, 10)]), to: target)
        try QuotaSnapshotExporter.write(
            QuotaSnapshotExporter.makePayload(from: [.minimax: quota(.minimax, 88)]), to: target)

        let data = try Data(contentsOf: target)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = try XCTUnwrap(json["items"] as? [String: Any])
        XCTAssertEqual(items["M"] as? Int, 88)
        // 覆盖后目录里仍然只有目标文件
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names, ["quota_snapshot.json"])
    }

    func testWrite_createsIntermediateDirectory() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let nested = dir.appendingPathComponent("a/b/c/quota_snapshot.json")

        try QuotaSnapshotExporter.write(QuotaSnapshotExporter.makePayload(from: [:]), to: nested)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path))
    }

    // MARK: - 解码（读取方视角）

    func testPayload_decodesBackFromJSON() throws {
        let json = #"{"updatedAt":1795483609000,"items":{"M":57,"G":null}}"#
        let decoded = try JSONDecoder().decode(QuotaSnapshotPayload.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.updatedAt, 1_795_483_609_000)
        XCTAssertEqual(decoded.items.m, 57)
        XCTAssertNil(decoded.items.g)
    }
}
