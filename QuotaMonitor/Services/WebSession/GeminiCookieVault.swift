//
//  GeminiCookieVault.swift
//  QuotaMonitor
//
//  Google 会话 cookie 的导出 / 恢复（解决「App 一重启就掉登录」）。
//
//  【为什么需要它】macOS **非沙盒** app 的 WKWebView 不落盘 cookie：
//  `~/Library/WebKit/app.quotamonitor/WebsiteData/Default/Cookies` 恒为 0 字节。
//  实测（2026-12-22 排障）：Gemini 12-10 ~ 12-15 正常取数（App 一直未重启），
//  12-16 App 重启后 Gemini **再也没成功过**（其余 5 个平台全部正常）→
//  根因是重启丢 cookie，不是 Google 改版、也不是解析逻辑坏了。
//
//  【做法】登录成功 / 每次抓取成功后，把 google.com 域的 cookie 导出成 JSON，
//  下次启动时再灌回 `WKHTTPCookieStore`。
//
//  【安全】文件落在 `~/Library/Application Support/QuotaMonitor/`（用户家目录，非 iCloud），
//  权限 0600、目录 0700。内容等价于浏览器里的会话 cookie —— 本机单用户使用，
//  与 Safari 的做法同量级（Safari 还有钥匙串加密，本文件没有）。
//

import Foundation

/// Google 会话 cookie 的落盘仓
public struct GeminiCookieVault: Sendable {

    /// 单条 cookie 的落盘格式
    struct Record: Codable, Sendable {
        let name: String
        let value: String
        let domain: String
        let path: String
        /// 秒级时间戳（nil = 会话 cookie）
        let expires: Date?
        let secure: Bool
        let httpOnly: Bool
    }

    /// 落盘格式（带版本号，将来换存储方式不破坏老文件）
    private struct Payload: Codable, Sendable {
        let version: Int
        let savedAt: Date
        let cookies: [Record]
    }

    /// 只保留 Google 域的 cookie
    static let domainFilter = "google.com"

    private let fileURL: URL

    public init(fileManager: FileManager = .default) {
        let dir = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaMonitor", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("gemini_cookies.json")
    }

    /// 自定义路径（测试用）
    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public var storagePath: String { fileURL.path }

    // MARK: - 导出

    /// 导出 google.com 域的 cookie（已过期的不导）
    public func save(_ cookies: [HTTPCookie], now: Date = Date()) {
        let now = now.timeIntervalSince1970
        let records = cookies
            .filter { $0.domain.lowercased().contains(Self.domainFilter) }
            .filter { cookie in
                // 过期 cookie 恢复也没用，直接不导
                guard let expires = cookie.expiresDate else { return true }
                return expires.timeIntervalSince1970 > now
            }
            .map {
                Record(name: $0.name,
                       value: $0.value,
                       domain: $0.domain,
                       path: $0.path,
                       expires: $0.expiresDate,
                       secure: $0.isSecure,
                       httpOnly: $0.isHTTPOnly)
            }
        guard !records.isEmpty else {
            // 一个都没有 → **不动旧文件**。
            // 宁可留一份「会被过期过滤掉」的旧存档，也不要在这里把好存档删了
            // （load() 本身会按过期时间过滤，陈旧存档无害）；
            // 用户主动「退出登录」时由 clear() 明确清空。
            return
        }

        let payload = Payload(version: 1, savedAt: Date(timeIntervalSince1970: now), cookies: records)
        guard let data = try? JSONEncoder().encode(payload) else { return }

        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try? data.write(to: fileURL, options: Data.WritingOptions.atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    // MARK: - 恢复

    /// 读回 cookie（过期的自动跳过）
    public func load(now: Date = Date()) -> [HTTPCookie] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return [] }
        guard payload.version == 1 else { return [] }

        return payload.cookies.compactMap { record in
            if let expires = record.expires, expires <= now { return nil }
            return Self.makeCookie(from: record)
        }
    }

    /// 清空落盘会话（用户点「退出登录」时调用）
    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - 转换

    private static func makeCookie(from record: Record) -> HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: record.name,
            .value: record.value,
            .domain: record.domain,
            .path: record.path
        ]
        if let expires = record.expires {
            props[.expires] = expires
        }
        if record.secure {
            props[.secure] = "TRUE"
        }
        if record.httpOnly {
            props[HTTPCookiePropertyKey("httponly")] = "TRUE"
        }
        return HTTPCookie(properties: props)
    }
}
