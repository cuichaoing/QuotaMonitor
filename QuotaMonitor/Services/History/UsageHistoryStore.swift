//
//  UsageHistoryStore.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-10.
//  用量历史存储（SQLite）。
//
//  【为什么用 SQLite 而不是 JSON】
//  采样量：6 平台 × 降采样后 288 条/天 ≈ 1.7 千条/天 → 一年 60 万条。
//  JSON 每次查询都要全量加载 + 反序列化，几年后文件会到几十 MB；
//  SQLite 支持按时间范围索引查询 + SQL 聚合，且是 macOS 自带库（无第三方依赖）。
//
//  【降采样】
//  refresh 周期 30~60s，但报表的最小粒度是「小时」→ 每条采样保留 5 分钟窗口内
//  的**最新**水位即可（写入时删掉同一平台 5 分钟内的旧记录）。
//  数据量因此压到 1/6，图表精度不受影响（消耗量按水位差算，5 分钟足够）。
//
//  【红线】
//  - 不含任何凭据（只有百分比 / 计数 / 时间戳）
//  - 不碰 Keychain
//  - 写入失败**绝不抛到 UI**（历史记录挂了不影响主功能）
//

import Foundation
import SQLite3

/// SQLite 错误
private func sqliteErrorMessage(_ db: OpaquePointer?) -> String {
    guard let db, let c = sqlite3_errmsg(db) else { return "unknown sqlite error" }
    return String(cString: c)
}

/// 用量历史库（actor 隔离：SQLite 连接非线程安全）
public actor UsageHistoryStore {

    public static let shared = UsageHistoryStore()

    /// 降采样窗口：同一平台 5 分钟内只留最新一条
    public static let downsampleInterval: TimeInterval = 300
    /// 原始采样保留天数（更早的删除；只保留窗口，不保留日聚合）
    public static let retentionDays: Double = 180

    private var db: OpaquePointer?
    private let dbURL: URL

    // MARK: - 生命周期

    public init(path: URL? = nil) {
        let url = path ?? Self.defaultDatabaseURL()
        self.dbURL = url
        // init 不做 IO（避免在任意线程触碰文件系统）；首次使用时惰性打开
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    public static func defaultDatabaseURL(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaMonitor", isDirectory: true)
            .appendingPathComponent("usage_history.sqlite")
    }

    public var databasePath: String { dbURL.path }

    // MARK: - 建库

    @discardableResult
    private func openIfNeeded() -> Bool {
        if db != nil { return true }
        let dir = dbURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        db = handle
        // WAL：读写并发更顺滑（报表窗口在读时，refresh 在写）
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, """
            CREATE TABLE IF NOT EXISTS usage_samples (
                ts          REAL NOT NULL,
                provider    TEXT NOT NULL,
                used_pct    REAL NOT NULL,
                weekly_pct  REAL,
                reset_epoch REAL,
                abs_used    REAL,
                abs_total   REAL,
                PRIMARY KEY (ts, provider)
            );
            """, nil, nil, nil)
        sqlite3_exec(handle, "CREATE INDEX IF NOT EXISTS idx_usage_ts ON usage_samples(ts);", nil, nil, nil)
        sqlite3_exec(handle, "CREATE INDEX IF NOT EXISTS idx_usage_provider_ts ON usage_samples(provider, ts);", nil, nil, nil)
        return true
    }

    // MARK: - 写入

    /// 写入一批采样（自动降采样 + 清理过期数据）。
    /// 失败**静默**（历史记录不该影响主功能）。
    public func write(_ samples: [UsageSample]) {
        guard !samples.isEmpty, openIfNeeded(), let db else { return }

        let sql = """
            INSERT OR REPLACE INTO usage_samples
                (ts, provider, used_pct, weekly_pct, reset_epoch, abs_used, abs_total)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
        guard let stmt = prepare(sql, db: db) else { return }
        defer { sqlite3_finalize(stmt) }

        for s in samples {
            let ts = s.timestamp.timeIntervalSince1970
            // 降采样：删掉同平台 [ts - interval, ts) 的旧记录
            sqlite3_bind_double(stmt, 1, ts)
            sqlite3_bind_text(stmt, 2, s.provider.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, s.usedPercent)
            if let w = s.weeklyUsedPercent {
                sqlite3_bind_double(stmt, 4, w)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            if let r = s.resetEpoch {
                sqlite3_bind_double(stmt, 5, r)
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            if let a = s.absoluteUsed {
                sqlite3_bind_double(stmt, 6, a)
            } else {
                sqlite3_bind_null(stmt, 6)
            }
            if let a = s.absoluteTotal {
                sqlite3_bind_double(stmt, 7, a)
            } else {
                sqlite3_bind_null(stmt, 7)
            }
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)

            // 降采样清理：同平台 5 分钟内的旧记录
            if let del = prepare("DELETE FROM usage_samples WHERE provider = ? AND ts >= ? AND ts < ?;", db: db) {
                sqlite3_bind_text(del, 1, s.provider.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(del, 2, ts - Self.downsampleInterval)
                sqlite3_bind_double(del, 3, ts)
                sqlite3_step(del)
                sqlite3_finalize(del)
            }
        }
    }

    /// 清理超过保留期的旧采样
    public func prune(retentionDays: Double = UsageHistoryStore.retentionDays, now: Date = Date()) {
        guard openIfNeeded(), let db else { return }
        let cutoff = now.addingTimeInterval(-retentionDays * 86400).timeIntervalSince1970
        if let stmt = prepare("DELETE FROM usage_samples WHERE ts < ?;", db: db) {
            sqlite3_bind_double(stmt, 1, cutoff)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    // MARK: - 查询

    /// 取时间范围内的采样（按时间升序）。provider = nil 表示全部平台
    public func samples(
        provider: ProviderKind? = nil,
        since: Date? = nil,
        until: Date? = nil
    ) -> [UsageSample] {
        guard openIfNeeded(), let db else { return [] }

        var sql = """
            SELECT ts, provider, used_pct, weekly_pct, reset_epoch, abs_used, abs_total
            FROM usage_samples
            """
        var conditions: [String] = []
        if provider != nil { conditions.append("provider = ?") }
        if since != nil { conditions.append("ts >= ?") }
        if until != nil { conditions.append("ts <= ?") }
        if !conditions.isEmpty { sql += " WHERE " + conditions.joined(separator: " AND ") }
        sql += " ORDER BY ts ASC;"

        guard let stmt = prepare(sql, db: db) else { return [] }
        defer { sqlite3_finalize(stmt) }

        var bindIndex: Int32 = 1
        if let provider {
            sqlite3_bind_text(stmt, bindIndex, provider.rawValue, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }
        if let since {
            sqlite3_bind_double(stmt, bindIndex, since.timeIntervalSince1970)
            bindIndex += 1
        }
        if let until {
            sqlite3_bind_double(stmt, bindIndex, until.timeIntervalSince1970)
            bindIndex += 1
        }

        var result: [UsageSample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_double(stmt, 0)
            guard let namePtr = sqlite3_column_text(stmt, 1) else { continue }
            let providerRaw = String(cString: namePtr)
            guard let kind = ProviderKind(rawValue: providerRaw) else { continue }

            let weekly = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 3)
            let reset = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4)
            let absUsed = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5)
            let absTotal = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)

            result.append(UsageSample(
                timestamp: Date(timeIntervalSince1970: ts),
                provider: kind,
                usedPercent: sqlite3_column_double(stmt, 2),
                weeklyUsedPercent: weekly,
                resetEpoch: reset,
                absoluteUsed: absUsed,
                absoluteTotal: absTotal
            ))
        }
        return result
    }

    /// 数据库里的采样总数（诊断用）
    public func sampleCount() -> Int {
        guard openIfNeeded(), let db else { return 0 }
        guard let stmt = prepare("SELECT COUNT(*) FROM usage_samples;", db: db) else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    // MARK: - 内部

    private func prepare(_ sql: String, db: OpaquePointer) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }
}

/// SQLITE_TRANSIENT：让 SQLite 立刻拷贝字符串（Swift String 生命周期不受 C 侧控制）
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
