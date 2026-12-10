//
//  AppState.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  应用顶层状态：编排 NetworkingService + SmartRefreshScheduler + QuotaStore
//

import Foundation
import SwiftUI
import AppKit
import os

@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    public let store = QuotaStore.shared
    public let settings: SettingsStore
    public let scheduler: SmartRefreshScheduler

    private let networking = NetworkingService.shared
    private let alertStateMachine = AlertStateMachine()
    private lazy var notifications = NotificationManager.shared
    private let bark = BarkClient()
    private let logger = Logger(subsystem: "app.quotamonitor", category: "AppState")

    /// 诊断轨迹 ring buffer（refresh 时追加，exportDiagnostics 时读取）
    public let diagHistory = DiagHistoryStore()

    /// 对外快照的周期性写盘任务（每 60s 一次，与抓取链路解耦）
    private var snapshotWriterTask: Task<Void, Never>?
    /// 用量历史周期写入任务（与抓取链路解耦）
    private var usageHistoryTask: Task<Void, Never>?

    public init(settings: SettingsStore = .shared) {
        self.settings = settings
        let monitor = SystemActivityMonitor.shared
        self.scheduler = SmartRefreshScheduler(networking: networking, activityMonitor: monitor)
        scheduler.onTick = { [weak self] in
            await self?.refresh()
        }
    }

    // MARK: - Lifecycle

    /// 应用启动时调用一次
    public func bootstrap() {
        logger.info("AppState bootstrap")
        scheduler.start()

        // 异步：请求通知权限 + 第一次刷新
        // [BUG-2026-11-12-02] 通知权限请求**不能挡在刷新前面**：
        // UNUserNotificationCenter.requestAuthorization 在用户未决定时会**一直挂起**
        // 等系统弹窗响应（没人点就永远不返回）→ 首次 refresh 永不执行，
        // 结果是 app 启动了却一个平台都没数据（网页型平台连抓取 WebView 都不会创建）。
        // → 权限请求放到独立 Task 里，不阻塞刷新。
        Task {
            Task { _ = await notifications.requestPermission() }
            await refresh()
        }

        startSnapshotWriter()
        startUsageHistoryWriter()
    }

    /// 周期写对外快照（60s）。
    ///
    /// 【为什么要独立于抓取】`refresh()` 要等所有平台（含 WKWebView 网页会话型）都返回才落 store；
    /// 任何一个平台卡住（WebView 渲染慢 / 钥匙串授权弹窗待确认）都会让整轮 refresh 悬空，
    /// 快照就永远写不出来。→ 周期任务独立跑，写的是 store 里**当前显示着的**那组值
    /// （与状态栏完全一致），不阻塞也不依赖抓取。
    private func startSnapshotWriter() {
        snapshotWriterTask?.cancel()
        snapshotWriterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC)
                guard !Task.isCancelled else { break }
                self?.writeExternalSnapshot()
            }
        }
    }

    /// 周期写用量历史（60s）。
    ///
    /// 【为什么要独立于抓取 —— 同 startSnapshotWriter 的理由】
    /// `refresh()` 要等所有平台都返回才落 store；任何一个平台卡住
    /// （钥匙串授权弹窗待确认 / WebView 渲染慢 / 网络超时）都会让整轮 refresh 悬空。
    /// 若历史采样只挂在 refresh 后面 → **卡住时报表一条数据都写不进去**。
    /// → 周期任务独立跑，写的是 store 里当前显示着的那组水位（与状态栏一致）。
    ///
    /// 【与 refresh 后的即时写入不冲突】
    /// 存储层有 5 分钟降采样（同平台只留最新一条），两处写入最终收敛成 5 分钟一条。
    private func startUsageHistoryWriter() {
        usageHistoryTask?.cancel()
        usageHistoryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC)
                guard !Task.isCancelled else { break }
                self?.recordUsageHistory(self?.store.snapshots ?? [:])
            }
        }
    }

    /// 优雅停机
    public func shutdown() {
        logger.info("AppState shutdown")
        scheduler.stop()
        snapshotWriterTask?.cancel()
        snapshotWriterTask = nil
        usageHistoryTask?.cancel()
        usageHistoryTask = nil
    }

    // MARK: - Refresh

    /// 主动触发一次刷新（UI 手动按钮 + 智能节流回调共用）
    public func refresh() async {
        store.setRefreshing(true)
        defer { store.setRefreshing(false) }

        // 从 SettingsStore 读取用户启用的平台（默认全部）
        let target = settings.enabledKinds()
        let results = await networking.fetchAll(target)
        var newSnapshots: [ProviderKind: ProviderQuota] = [:]
        var newErrors: [ProviderKind: QuotaError] = [:]

        for (kind, result) in results {
            switch result {
            case .success(let quota):
                newSnapshots[kind] = quota
            case .failure(let err):
                newErrors[kind] = err
            }
        }

        store.update(snapshots: newSnapshots, errors: newErrors)

        // 对外只读快照出口（CC-Remote 等外部消费者）：写内存里已有的读数，不碰凭据
        writeExternalSnapshot()

        // 用量历史采样（报表的数据源）：把当前各平台的配额水位落一份
        // 【注意】各平台 API 只给「当前窗口」用量，没有历史可回填 → 只能从现在开始积累。
        // 写入是异步的、失败静默（历史挂了不影响主功能）。
        recordUsageHistory(newSnapshots)

        // Gemini 会话异常首报：提醒用户去设置重新登录（节流：1 小时最多一次）
        await notifyGeminiSessionIssueIfNeeded(newErrors: newErrors)

        // 写诊断轨迹（精简：每平台 ok(pct) / err(type)）
        var outcomes: [ProviderKind: DiagProviderOutcome] = [:]
        for kind in target {
            if let q = newSnapshots[kind], let pct = q.primaryUsedPercent {
                outcomes[kind] = .ok(usedPercent: pct)
            } else if newErrors[kind] != nil {
                outcomes[kind] = .error(type: Self.diagErrorType(newErrors[kind]!))
            }
        }
        diagHistory.append(DiagEntry(at: Date(), results: outcomes))

        // 跑告警状态机
        let events = alertStateMachine.evaluate(
            snapshots: newSnapshots,
            thresholds: (
                warning: settings.warningThreshold,
                critical: settings.criticalThreshold,
                danger: settings.dangerThreshold
            )
        )

        // 本机系统通知
        if !events.isEmpty {
            await notifications.sendAll(events)
        }

        // Bark 推送（如果启用且已配置）
        if !events.isEmpty, let config = settings.barkConfig() {
            for event in events {
                let payload = BarkPayload(
                    title: "QuotaMonitor - \(event.provider.displayName)",
                    body: "已用 \(Int(event.usedPercent))%（\(event.level.displayName)）",
                    level: event.level
                )
                do {
                    try await bark.push(payload, using: config)
                } catch {
                    logger.error("Bark push failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        logger.info("refresh done: \(newSnapshots.count) ok, \(newErrors.count) failed, alerts=\(events.count)")
    }

    // MARK: - External Snapshot

    /// 写对外快照：`~/Library/Application Support/QuotaMonitor/quota_snapshot.json`
    ///
    /// 内容只有 `updatedAt` + `items.M` + `items.G` 三个字段，**不含**账号名 / Key / Token / Cookie。
    /// 数据直接取自 `store.snapshots`（App 内存里已抓好的读数），**不碰 Keychain**。
    /// 写盘失败不影响主流程（配额展示 / 告警照常），只记日志。
    private func writeExternalSnapshot() {
        let payload = QuotaSnapshotExporter.makePayload(from: store.snapshots)
        do {
            let url = try QuotaSnapshotExporter.write(payload)
            logger.info("quota snapshot written: \(url.path, privacy: .public)")
        } catch {
            logger.error("quota snapshot write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Gemini 会话异常（过期/未登录）首次进入错误态时发系统通知
    private func notifyGeminiSessionIssueIfNeeded(newErrors: [ProviderKind: QuotaError]) async {
        guard let err = newErrors[.gemini], err.isUserActionable else { return }
        let now = Date()
        if let last = lastGeminiSessionNoticeAt, now.timeIntervalSince(last) < 3600 { return }
        lastGeminiSessionNoticeAt = now
        await notifications.sendPlain(
            title: "QuotaMonitor - Gemini 登录状态异常",
            body: err.localizedDescription + "。点状态栏图标 → 设置 → 登录 Gemini。")
    }
    private var lastGeminiSessionNoticeAt: Date?

    // MARK: - 用量历史

    /// 把本轮刷新拿到的各平台快照采样进历史库（报表的数据源）
    private func recordUsageHistory(_ snapshots: [ProviderKind: ProviderQuota]) {
        let samples = snapshots.values.compactMap { UsageSample(quota: $0) }
        guard !samples.isEmpty else { return }
        Task {
            await UsageHistoryStore.shared.write(samples)
            await UsageHistoryStore.shared.prune()
        }
    }

    // MARK: - Diagnostics Export

    /// 一键导出当前诊断快照：JSON 写文件 + 复制剪贴板（供 AI 诊断）。
    public func exportDiagnostics() -> DiagExportResult {
        let now = Date()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let config = DiagConfig(
            enabled: settings.enabledKinds(),
            keyConfigured: Dictionary(uniqueKeysWithValues:
                ProviderKind.allCases.map { ($0, settings.keyState(for: $0) == .configured) }),
            warningThreshold: settings.warningThreshold,
            criticalThreshold: settings.criticalThreshold,
            dangerThreshold: settings.dangerThreshold
        )
        do {
            let data = try DiagnosticsExporter.export(
                snapshots: store.snapshots,
                errors: store.errors,
                history: diagHistory.recent(since: now.addingTimeInterval(-300)),
                config: config,
                appVersion: version,
                now: now,
                lastRefreshAt: store.lastRefreshAt)

            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("QuotaMonitor-diag-\(df.string(from: now)).json")
            try data.write(to: url, options: .atomic)

            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(String(data: data, encoding: .utf8) ?? "", forType: .string)

            logger.info("diag exported to \(url.path, privacy: .public)")
            return DiagExportResult(url: url, copiedToPasteboard: true, error: nil)
        } catch {
            logger.error("diag export failed: \(error.localizedDescription, privacy: .public)")
            return DiagExportResult(url: nil, copiedToPasteboard: false, error: error.localizedDescription)
        }
    }

    /// QuotaError → 诊断轨迹用的类型字符串
    private static func diagErrorType(_ err: QuotaError) -> String {
        switch err {
        case .networkUnreachable: return "networkUnreachable"
        case .keyMissing: return "keyMissing"
        case .keyInvalid: return "keyInvalid"
        case .rateLimited: return "rateLimited"
        case .serverError: return "serverError"
        case .decodingFailed: return "decodingFailed"
        case .unknown: return "unknown"
        case .mockDisabled: return "mockDisabled"
        case .cancelled: return "cancelled"
        case .sessionMissing: return "sessionMissing"
        case .sessionExpired: return "sessionExpired"
        }
    }
}

/// 诊断导出结果（供 UI 提示）
public struct DiagExportResult: Sendable {
    public let url: URL?
    public let copiedToPasteboard: Bool
    public let error: String?

    public init(url: URL?, copiedToPasteboard: Bool, error: String?) {
        self.url = url
        self.copiedToPasteboard = copiedToPasteboard
        self.error = error
    }
}
