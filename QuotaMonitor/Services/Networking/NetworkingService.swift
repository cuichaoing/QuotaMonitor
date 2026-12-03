//
//  NetworkingService.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  三大平台配额查询的总调度器：
//   1. 并行抓取（withTaskGroup）
//   2. 智能缓存（actor 状态）
//   3. 数据平滑（防 MiniMax 被动流失）
//   4. 节流由 SmartRefreshScheduler 外部控制，本服务不感知
//

import Foundation
import os

public actor NetworkingService {
    public static let shared = NetworkingService()

    private let keychain: KeychainStoreType
    private let httpClient: HTTPClient
    private let providers: [ProviderKind: any Provider]
    /// Gemini 网页会话通道（非 API Key 型）。nil = 运行时用默认单例，
    /// 惰性解析避免在 init（任意线程）里触碰 @MainActor 单例
    private let geminiSessionOverride: GeminiSessionProviding?
    /// 百度千帆网页会话通道（非 API Key 型），同上
    private let baiduSessionOverride: BaiduSessionProviding?
    private let logger = Logger(subsystem: "app.quotamonitor", category: "Networking")
    private var lastSnapshot: [ProviderKind: ProviderQuota] = [:]

    public init(
        keychain: KeychainStoreType = KeychainStore.shared,
        httpClient: HTTPClient = .shared,
        geminiSession: GeminiSessionProviding? = nil,
        baiduSession: BaiduSessionProviding? = nil
    ) {
        self.keychain = keychain
        self.httpClient = httpClient
        self.geminiSessionOverride = geminiSession
        self.baiduSessionOverride = baiduSession
        self.providers = [
            .kimi:    KimiProvider(),
            .minimax: MiniMaxProvider(),
            .glm:     GLMProvider()
        ]
    }

    // MARK: - Public API

    /// 并行拉取所有已配置平台的最新配额。
    /// - Parameter kinds: nil = 全部 3 平台；指定则只查指定平台
    /// - Returns: 按 ProviderKind 分组的快照（含成功 / 失败）
    public func fetchAll(_ kinds: [ProviderKind]? = nil) async -> [ProviderKind: Result<ProviderQuota, QuotaError>] {
        let target = kinds ?? Array(providers.keys)

        return await withTaskGroup(of: (ProviderKind, Result<ProviderQuota, QuotaError>).self) { group in
            for kind in target {
                group.addTask { [self] in
                    let result = await fetchOne(kind)
                    return (kind, result)
                }
            }

            var results: [ProviderKind: Result<ProviderQuota, QuotaError>] = [:]
            for await (kind, result) in group {
                results[kind] = result
            }
            return results
        }
    }

    /// 拉取单个平台
    public func fetchOne(_ kind: ProviderKind) async -> Result<ProviderQuota, QuotaError> {
        do {
            // Gemini：网页会话型，不走 Keychain / HTTPClient，单独分流
            if kind == .gemini {
                // ?? 的右操作数是 autoclosure，不能直接 await → 分支取
                let session: GeminiSessionProviding
                if let override = geminiSessionOverride {
                    session = override
                } else {
                    session = await GeminiSessionManager.shared
                }
                let raw = try await session.fetchQuota()
                let smoothed = applySmoothing(raw, kind: kind)
                self.lastSnapshot[kind] = smoothed
                return .success(smoothed)
            }
            // 百度千帆：网页会话型，走百度账号登录 + 控制台「我的订阅」页抓取，不分流 Keychain/HTTPClient
            if kind == .baidu {
                let session: BaiduSessionProviding
                if let override = baiduSessionOverride {
                    session = override
                } else {
                    session = await BaiduSessionManager.shared
                }
                let raw = try await session.fetchQuota()
                let smoothed = applySmoothing(raw, kind: kind)
                self.lastSnapshot[kind] = smoothed
                return .success(smoothed)
            }
            // AGY（Antigravity CLI）：**本地快照型** —— 只读 ~/.cache/agy-usage/state.json，
            // 不走 Keychain / HTTPClient，也不做任何网络请求。
            // 【不做数据平滑】平滑是给 MiniMax 防「被动流失后回弹」用的；
            // AGY 的 5h 窗口过期后归零是**明确语义**（旧窗口已重置），
            // 被平滑判成「倒退」反而会把过期的旧值一直留着。
            if kind == .agy {
                switch AgyUsageReader.read() {
                case .quota(let quota):
                    self.lastSnapshot[kind] = quota
                    return .success(quota)
                case .unavailable:
                    // 快照还没有（用户还没在 AGY 里跑过对话）→ 「无数据」占位，
                    // **不是故障**：状态栏显示灰色 `--`，不报红（AGY 只是附加读数）。
                    let empty = ProviderQuota(provider: .agy, capturedAt: Date(), primaryWindow: nil)
                    self.lastSnapshot[kind] = empty
                    return .success(empty)
                case .invalid(let message):
                    throw QuotaError.decodingFailed(.agy, underlying: message)
                }
            }
            // 火山方舟：控制面 OpenAPI + AK/SK V4 签名，不走数据面 Bearer Key
            // AK+SK 以 JSON 串存 Keychain（account="volcengine"），最小侵入现有 KeychainStore
            if kind == .volcengine {
                guard let raw = try keychain.read(for: .volcengine),
                      let data = raw.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                      let ak = json["ak"], let sk = json["sk"],
                      !ak.isEmpty, !sk.isEmpty else {
                    throw QuotaError.keyMissing(.volcengine)
                }
                // 数据面 base_url 写死默认值（region 从中提取 = cn-beijing）
                let dataBaseURL = "https://ark.cn-beijing.volces.com/api/plan/v3"
                let rawQuota = try await VolcengineProvider.fetchQuota(
                    accessKeyId: ak,
                    secretAccessKey: sk,
                    dataBaseURL: dataBaseURL,
                    using: httpClient
                )
                let smoothed = applySmoothing(rawQuota, kind: kind)
                self.lastSnapshot[kind] = smoothed
                return .success(smoothed)
            }
            guard let key = try keychain.read(for: kind), !key.isEmpty else {
                throw QuotaError.keyMissing(kind)
            }
            guard let provider = providers[kind] else {
                throw QuotaError.mockDisabled(kind)
            }
            let raw = try await provider.fetchQuota(apiKey: key, using: httpClient)
            let smoothed = applySmoothing(raw, kind: kind)
            self.lastSnapshot[kind] = smoothed
            return .success(smoothed)
        } catch let err as QuotaError {
            logger.error("[\(kind.rawValue, privacy: .public)] fetch failed: \(err.localizedDescription, privacy: .public)")
            return .failure(err)
        } catch let urlError as URLError {
            // 传输层失败（超时 / DNS / TLS / 断网等），归因到当前 provider。
            // [BUG-2026-06-18-01] 此前 HTTPClient 把 URLError 硬编码成 networkUnreachable(.kimi)，
            // 导致 MiniMax / GLM 的网络错误挂到 Kimi 名下。underlying 携带 URLError.code 供诊断。
            logger.error("[\(kind.rawValue, privacy: .public)] transport error -> networkUnreachable")
            return .failure(.networkUnreachable(kind, underlying: "URLError: \(urlError.code.rawValue)"))
        } catch {
            logger.error("[\(kind.rawValue, privacy: .public)] unknown error: \(error.localizedDescription, privacy: .public)")
            return .failure(.unknown(kind, underlying: error.localizedDescription))
        }
    }

    /// 取最近一次成功的快照（用于 UI 启动时的初始渲染）
    public func lastQuota(for kind: ProviderKind) -> ProviderQuota? {
        lastSnapshot[kind]
    }

    /// 取所有最近快照
    public func allLastQuotas() -> [ProviderKind: ProviderQuota] {
        lastSnapshot
    }

    // MARK: - Smoothing

    /// 【数据平滑】对治 MiniMax 被动流失
    /// 规则：同窗口指纹下，curWin.used 不能 < prevWin.used
    private func applySmoothing(_ quota: ProviderQuota, kind: ProviderKind) -> ProviderQuota {
        guard let prev = lastSnapshot[kind],
              let prevWin = prev.primaryWindow,
              let curWin = quota.primaryWindow,
              prev.windowFingerprint == quota.windowFingerprint else {
            return quota   // 新窗口或首次，无需平滑
        }

        if curWin.used < prevWin.used {
            // 倒退：保留上一次（可能是被动流失后回弹）
            logger.warning("[\(kind.rawValue, privacy: .public)] smoothing: cur.used < prev.used, retaining previous value")
            return ProviderQuota(
                provider: kind,
                capturedAt: quota.capturedAt,
                primaryWindow: prevWin,
                weeklyWindow: quota.weeklyWindow,
                raw: quota.raw,
                // [v1.0.10] 标记本次展示值是被平滑保留的旧值，并记录被丢弃的真实值（curWin.used），供诊断直读
                smoothing: SmoothingInfo(applied: true, rawUsedPercent: curWin.used)
            )
        }
        return quota
    }
}
