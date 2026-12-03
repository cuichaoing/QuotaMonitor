//
//  AgyUsageReader.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-03.
//  Google Antigravity CLI（AGY）配额读取：**本地快照型**，不发网络请求、不碰 Keychain。
//
//  【数据来源】
//  AGY 原生支持 statusLine 钩子（~/.gemini/antigravity-cli/settings.json 的 statusLine.command）。
//  每当 AGY 会话状态变化，它会把一份配额 JSON 通过 stdin 推给钩子脚本；
//  钩子脚本把结果原子落到 ~/.cache/agy-usage/：
//      - raw-latest.json  原始 payload（排障用）
//      - state.json       标准化后的指标（本文件读这个）
//  本 app 只做「读文件 → 映射成统一配额模型」，与 Gemini / 百度那两条网页会话链路完全解耦。
//
//  【为什么不用网络】
//  Google 未向个人 Google AI Pro 账号开放可由外部程序拉取 AGY 配额的 REST API；
//  AGY 与 gemini.google.com 是两套独立配额池，网页端读数不能拿来用。
//

import Foundation

public enum AgyUsageReader {

    // MARK: - 路径

    /// 快照目录：`~/.cache/agy-usage/`
    public static func directoryURL(fileManager: FileManager = .default) -> URL {
        let home = fileManager.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".cache/agy-usage", isDirectory: true)
    }

    /// 标准化状态文件：`~/.cache/agy-usage/state.json`
    public static func stateFileURL(fileManager: FileManager = .default) -> URL {
        directoryURL(fileManager: fileManager).appendingPathComponent("state.json")
    }

    /// 超过这个时长没更新就认为数据陈旧（仍展示最后已知值，仅在诊断里标记）
    public static let staleInterval: TimeInterval = 30 * 60

    // MARK: - 错误文案

    public static func missingSnapshotMessage(path: String) -> String {
        "AGY 本地快照不存在（\(path)）：请先在 AGY 里发一条消息，让 statusLine 钩子写入配额数据"
    }

    public static func unparsableSnapshotMessage(path: String) -> String {
        "AGY 本地快照解析失败（\(path)）：文件可能写了一半或格式不对"
    }

    // MARK: - 读取

    /// 读取结果三分支：**没数据** 与 **数据坏了** 是两回事，UI 表现也不同
    /// （没数据 → 灰色占位 `--`；数据坏了 → 报错）
    public enum AgyReadResult: Equatable {
        /// 读到有效配额
        case quota(ProviderQuota)
        /// 快照文件还不存在（用户还没在 AGY 里跑过对话）→ 无数据，不是故障
        case unavailable
        /// 快照存在但解析不了 → 真问题
        case invalid(String)
    }

    /// 非抛错版读取（给 NetworkingService 用）
    public static func read(
        now: Date = Date(),
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> AgyReadResult {
        let url = (directory ?? directoryURL(fileManager: fileManager))
            .appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: url) else { return .unavailable }
        guard let quota = parse(stateJSON: data, now: now) else {
            return .invalid(unparsableSnapshotMessage(path: url.path))
        }
        return .quota(quota)
    }

    /// 读取 AGY 快照并映射成统一配额模型。
    /// - Parameters:
    ///   - now: 计算「窗口是否已过期」的基准时刻
    ///   - directory: 快照目录覆盖（默认 `~/.cache/agy-usage/`；测试用临时目录）
    /// - Throws: 文件不存在 → decodingFailed；JSON 非法 → decodingFailed。
    public static func fetchQuota(
        now: Date = Date(),
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> ProviderQuota {
        let url = (directory ?? directoryURL(fileManager: fileManager))
            .appendingPathComponent("state.json")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw QuotaError.decodingFailed(.agy, underlying: missingSnapshotMessage(path: url.path))
        }
        guard let quota = parse(stateJSON: data, now: now) else {
            throw QuotaError.decodingFailed(.agy, underlying: unparsableSnapshotMessage(path: url.path))
        }
        return quota
    }

    // MARK: - 解析（纯函数，可单测）

    /// state.json 的结构（由 AGY statusLine 钩子写入）
    public struct AgyState: Decodable, Equatable {
        public struct Bucket: Decodable, Equatable {
            public let bucketKey: String?
            public let usedPercent: Double?
            public let remainingPercent: Double?
            public let remainingFraction: Double?
            public let resetTime: String?

            enum CodingKeys: String, CodingKey {
                case bucketKey = "bucket_key"
                case usedPercent = "used_percent"
                case remainingPercent = "remaining_percent"
                case remainingFraction = "remaining_fraction"
                case resetTime = "reset_time"
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                bucketKey = try c.decodeIfPresent(String.self, forKey: .bucketKey)
                usedPercent = try c.decodeIfPresent(Double.self, forKey: .usedPercent)
                remainingPercent = try c.decodeIfPresent(Double.self, forKey: .remainingPercent)
                remainingFraction = try c.decodeIfPresent(Double.self, forKey: .remainingFraction)
                resetTime = try c.decodeIfPresent(String.self, forKey: .resetTime)
            }
        }

        public let schemaVersion: Int?
        public let updatedAt: String?
        public let updatedAtEpoch: Double?
        public let planTier: String?
        public let modelName: String?
        public let modelEffort: String?
        public let contextUsedPercent: Double?
        public let fiveHour: Bucket?
        public let weekly: Bucket?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case updatedAt = "updated_at"
            case updatedAtEpoch = "updated_at_epoch"
            case planTier = "plan_tier"
            case modelName = "model_name"
            case modelEffort = "model_effort"
            case contextUsedPercent = "context_used_percent"
            case fiveHour = "five_hour"
            case weekly = "weekly"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
            updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
            updatedAtEpoch = try c.decodeIfPresent(Double.self, forKey: .updatedAtEpoch)
            planTier = try c.decodeIfPresent(String.self, forKey: .planTier)
            modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
            modelEffort = try c.decodeIfPresent(String.self, forKey: .modelEffort)
            contextUsedPercent = try c.decodeIfPresent(Double.self, forKey: .contextUsedPercent)
            fiveHour = try c.decodeIfPresent(Bucket.self, forKey: .fiveHour)
            weekly = try c.decodeIfPresent(Bucket.self, forKey: .weekly)
        }
    }

    /// 把 state.json 解析成统一配额模型。
    /// - Returns: 两个窗口都拿不到 → nil
    public static func parse(stateJSON data: Data, now: Date = Date()) -> ProviderQuota? {
        let decoder = JSONDecoder()
        guard let state = try? decoder.decode(AgyState.self, from: data) else { return nil }

        let primary = window(from: state.fiveHour, displayName: "5h", now: now)
        let weekly = window(from: state.weekly, displayName: "7d", now: now)
        guard primary != nil || weekly != nil else { return nil }

        let updatedAt = state.updatedAtEpoch.map { Date(timeIntervalSince1970: $0) }
        let stale = (updatedAt.map { now.timeIntervalSince($0) > staleInterval } ?? false)
        let expired = primary.map { $0.resetAt <= now } ?? false

        return ProviderQuota(
            provider: .agy,
            capturedAt: now,
            primaryWindow: primary,
            weeklyWindow: weekly,
            raw: [
                "updatedAt": state.updatedAt ?? NSNull(),
                "planTier": state.planTier ?? NSNull(),
                "modelName": state.modelName ?? NSNull(),
                "modelEffort": state.modelEffort ?? NSNull(),
                "contextUsedPercent": state.contextUsedPercent ?? NSNull(),
                "bucketKey": state.fiveHour?.bucketKey ?? NSNull(),
                "weeklyBucketKey": state.weekly?.bucketKey ?? NSNull(),
                "fiveHourUsedPercent": state.fiveHour?.usedPercent ?? NSNull(),
                "fiveHourResetTime": state.fiveHour?.resetTime ?? NSNull(),
                "weeklyUsedPercent": state.weekly?.usedPercent ?? NSNull(),
                "weeklyResetTime": state.weekly?.resetTime ?? NSNull(),
                "stale": stale,
                // 5h 窗口已过期 → 该窗口按 0% 计（等 AGY 下次交互刷新）
                "windowExpired": expired,
            ]
        )
    }

    /// 单个 bucket → 统一窗口。
    /// 已用百分比口径：AGY 给的是 **剩余**比例（remaining_fraction），已用 = 1 − 剩余。
    /// 窗口过期（now ≥ reset_time）→ 已用归零（AGY 闲置期间旧窗口已重置）。
    private static func window(from bucket: AgyState.Bucket?, displayName: String, now: Date) -> QuotaWindow? {
        guard let bucket else { return nil }

        // 已用百分比：优先 used_percent；没有就用 remaining_fraction 反算
        let used: Double
        if let pct = bucket.usedPercent {
            used = pct
        } else if let frac = bucket.remainingFraction {
            used = (1.0 - frac) * 100.0
        } else if let pct = bucket.remainingPercent {
            used = 100.0 - pct
        } else {
            return nil
        }

        let resetAt = bucket.resetTime.flatMap { parseISO8601($0) } ?? now
        let expired = now >= resetAt
        let clamped = max(0, min(100, used))

        return QuotaWindow(
            total: 100,
            used: expired ? 0 : clamped,
            resetAt: resetAt,
            displayName: displayName
        )
    }

    /// ISO8601 解析（带/不带毫秒都认）
    static func parseISO8601(_ text: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: text) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}
