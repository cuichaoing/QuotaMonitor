//
//  GeminiCookieVaultTests.swift
//  QuotaMonitorTests
//
//  Google 会话 cookie 落盘仓（解决 App 重启丢登录）：
//   - 存取往返：字段不丢
//   - 只留 google.com 域
//   - 过期 cookie 不落盘
//   - clear() 清空
//

import XCTest
@testable import QuotaMonitor

final class GeminiCookieVaultTests: XCTestCase {

    private var tmpURL: URL!

    override func setUpWithError() throws {
        tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("qm_vault_\(UUID().uuidString)")
            .appendingPathComponent("gemini_cookies.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpURL.deletingLastPathComponent())
    }

    private func makeCookie(name: String,
                            value: String,
                            domain: String = ".google.com",
                            path: String = "/",
                            expires: Date? = Date().addingTimeInterval(86400),
                            secure: Bool = true,
                            httpOnly: Bool = true) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path
        ]
        if let expires { props[.expires] = expires }
        if secure { props[.secure] = "TRUE" }
        if httpOnly { props[HTTPCookiePropertyKey("httponly")] = "TRUE" }
        return HTTPCookie(properties: props)!
    }

    /// 存取往返：核心字段不丢
    func testSaveThenLoad_roundTrip() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "SID", value: "abc123"),
                    makeCookie(name: "SSID", value: "def456", path: "/app")])

        let loaded = vault.load()
        XCTAssertEqual(loaded.count, 2)

        let sid = loaded.first { $0.name == "SID" }
        XCTAssertEqual(sid?.value, "abc123")
        XCTAssertEqual(sid?.domain, ".google.com")
        XCTAssertTrue(sid?.isSecure ?? false)

        let ssid = loaded.first { $0.name == "SSID" }
        XCTAssertEqual(ssid?.path, "/app")
    }

    /// 非 google 域的 cookie 不落盘（别把别的站的 cookie 带进来）
    func testSave_filtersNonGoogleDomain() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "SID", value: "a", domain: ".google.com"),
                    makeCookie(name: "sid", value: "b", domain: ".example.com")])

        let loaded = vault.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.name, "SID")
    }

    /// 已过期的 cookie 不落盘（恢复出来也没用）
    func testSave_skipsExpiredCookies() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "OLD", value: "x", expires: Date().addingTimeInterval(-3600)),
                    makeCookie(name: "NEW", value: "y", expires: Date().addingTimeInterval(3600))])

        let loaded = vault.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.name, "NEW")
    }

    /// 一个有效 cookie 都没有 → **不动旧文件**（宁可留存档，也不要误删好存档）
    func testSave_emptyKeepsExistingFile() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "SID", value: "a")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpURL.path))

        vault.save([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpURL.path),
                      "空快照不应删除已有存档（load() 会按过期时间过滤）")
        XCTAssertEqual(vault.load().count, 1)
    }

    /// clear()：用户点「退出登录」时清掉落盘会话
    func testClear_removesFile() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "SID", value: "a")])
        vault.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpURL.path))
        XCTAssertTrue(vault.load().isEmpty)
    }

    /// 文件不存在 / 损坏 → 返回空数组，不崩
    func testLoad_missingOrCorruptFile() {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        XCTAssertTrue(vault.load().isEmpty)

        try? FileManager.default.createDirectory(
            at: tmpURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("{ not json".utf8).write(to: tmpURL)
        XCTAssertTrue(vault.load().isEmpty)
    }

    /// 权限：文件 0600、目录 0700（会话 cookie 不能被别人读）
    func testSave_writesRestrictivePermissions() throws {
        let vault = GeminiCookieVault(fileURL: tmpURL)
        vault.save([makeCookie(name: "SID", value: "a")])

        let attrs = try FileManager.default.attributesOfItem(atPath: tmpURL.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.int16Value, 0o600)
    }
}
