//
//  QuotaSnapshotExporter.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-11-24.
//  对外只读快照出口：把内存里已有的配额读数写成极简 JSON，供外部进程消费
//  （2026-11-24 · CC-Remote 安卓顶栏消费 M / G 两个读数）。
//
//  【红线】载荷里只有两个数值 + 一个时间戳：
//    - 不含账号名 / API Key / Token / Cookie
//    - 不触碰 Keychain（只用 App 内存里已经拿到的 ProviderQuota）
//    - 不依赖任何第三方库（纯 Foundation + POSIX rename）
//

import Foundation
import Darwin

/// 对外快照载荷：`{"updatedAt": 1795483609000, "items": {"M": 57, "G": 17}}`
///
/// 未知值一律写 `null`（键必须存在，不能整个消失）——用显式 `encode` 而非
/// 合成 Codable 的 `encodeIfPresent`，后者会把 nil 字段整个键丢掉。
public struct QuotaSnapshotPayload: Codable, Equatable, Sendable {
    public struct Items: Codable, Equatable, Sendable {
        /// MiniMax 5 小时窗口已用百分比（整数 0~100）
        public let m: Int?
        /// Google Gemini 主限额已用百分比（整数 0~100）
        public let g: Int?

        enum CodingKeys: String, CodingKey {
            case m = "M"
            case g = "G"
        }

        public init(m: Int?, g: Int?) {
            self.m = m
            self.g = g
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            m = try c.decodeIfPresent(Int.self, forKey: .m)
            g = try c.decodeIfPresent(Int.self, forKey: .g)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            // 显式 encode：nil 要落成 null 而不是把键整个省掉
            try c.encode(m, forKey: .m)
            try c.encode(g, forKey: .g)
        }
    }

    /// 写盘时刻（epoch 毫秒）
    public let updatedAt: Int64
    public let items: Items

    public init(updatedAt: Int64, items: Items) {
        self.updatedAt = updatedAt
        self.items = items
    }
}

/// 快照写盘器（原子替换：同目录临时文件 + `rename(2)`）
public enum QuotaSnapshotExporter {

    public static let directoryName = "QuotaMonitor"
    public static let fileName = "quota_snapshot.json"
    private static let errorDomain = "QuotaSnapshotExporter"

    /// `~/Library/Application Support/QuotaMonitor/`
    public static func directoryURL(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// `~/Library/Application Support/QuotaMonitor/quota_snapshot.json`
    public static func fileURL(fileManager: FileManager = .default) -> URL {
        directoryURL(fileManager: fileManager).appendingPathComponent(fileName)
    }

    /// 从内存快照构造载荷（纯函数，不读文件、不碰 Keychain）
    ///
    /// 只取 MiniMax 与 Gemini 的主窗口已用百分比；其他平台一律不进载荷。
    public static func makePayload(
        from snapshots: [ProviderKind: ProviderQuota],
        now: Date = Date()
    ) -> QuotaSnapshotPayload {
        QuotaSnapshotPayload(
            updatedAt: Int64((now.timeIntervalSince1970 * 1000).rounded()),
            items: .init(
                m: percent(snapshots[.minimax]),
                g: percent(snapshots[.gemini])
            )
        )
    }

    /// 统一取整 + 夹紧到 0~100
    private static func percent(_ quota: ProviderQuota?) -> Int? {
        guard let q = quota, let p = q.displayPercent else { return nil }
        return min(100, max(0, p))
    }

    /// 原子写盘：先写同目录临时文件，再 `rename(2)` 覆盖目标。
    /// 同文件系统下 rename 是原子操作 → 读取方永远看不到半截 JSON。
    @discardableResult
    public static func write(
        _ payload: QuotaSnapshotPayload,
        to target: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let url = target ?? fileURL(fileManager: fileManager)
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)

        let tmp = dir.appendingPathComponent(".\(fileName).tmp.\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)

        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            try? fileManager.removeItem(at: tmp)
            throw NSError(
                domain: errorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey:
                    "快照原子替换失败（rename errno=\(code) \(String(cString: strerror(code))))"]
            )
        }
        return url
    }
}
