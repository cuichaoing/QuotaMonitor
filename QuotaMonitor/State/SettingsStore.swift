//
//  SettingsStore.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  用户配置状态：
//   - API Key 走 Keychain（KeychainStoreType 协议）
//   - 启用平台 / 阈值 / 刷新频率走 UserDefaults（@AppStorage）
//   - 单一可信源：所有读写都过这个类，避免散落各处的 UserDefaults.standard
//

import Foundation
import Combine
import os

@MainActor
public final class SettingsStore: ObservableObject {
    public static let shared = SettingsStore()

    private let keychain: KeychainStoreType
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "app.quotamonitor", category: "Settings")

    // MARK: - Published 配置

    /// 启用的平台（影响 fetchAll 的 kinds 参数）
    @Published public var enabledProviders: Set<ProviderKind> {
        didSet {
            defaults.set(enabledProviders.map(\.rawValue), forKey: Keys.enabledProviders)
            logger.info("enabled providers: \(self.enabledProviders.map(\.rawValue), privacy: .public)")
        }
    }

    /// 是否启用 Bark 推送
    @Published public var barkEnabled: Bool {
        didSet { defaults.set(barkEnabled, forKey: Keys.barkEnabled) }
    }

    /// Bark 服务器 URL（默认官方）
    @Published public var barkServer: String {
        didSet { defaults.set(barkServer, forKey: Keys.barkServer) }
    }

    /// 黄色阈值（默认 75）
    @Published public var warningThreshold: Double {
        didSet { defaults.set(warningThreshold, forKey: Keys.warningThreshold) }
    }

    /// 橙色阈值（默认 90）
    @Published public var criticalThreshold: Double {
        didSet { defaults.set(criticalThreshold, forKey: Keys.criticalThreshold) }
    }

    /// 红色阈值（默认 99）
    @Published public var dangerThreshold: Double {
        didSet { defaults.set(dangerThreshold, forKey: Keys.dangerThreshold) }
    }

    /// 开机自动启动
    @Published public var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: Keys.launchAtLogin) }
    }

    /// 刷新频率覆盖（nil = 用 ActivityLevel 默认值）
    @Published public var activeInterval: Double {
        didSet { defaults.set(activeInterval, forKey: Keys.activeInterval) }
    }
    @Published public var normalInterval: Double {
        didSet { defaults.set(normalInterval, forKey: Keys.normalInterval) }
    }
    @Published public var idleInterval: Double {
        didSet { defaults.set(idleInterval, forKey: Keys.idleInterval) }
    }

    // MARK: - Init

    public init(
        keychain: KeychainStoreType = KeychainStore.shared,
        defaults: UserDefaults = .standard,
        migrateLegacySettings: Bool = true
    ) {
        self.keychain = keychain
        self.defaults = defaults

        // 旧 bundle id 域的一次性迁移（必须在读阈值之前）
        if migrateLegacySettings {
            Self.migrateLegacySettings(to: defaults)
        }

        // 首次启动：默认启用所有平台
        let rawStored = defaults.stringArray(forKey: Keys.enabledProviders) ?? []
        let storedProviders = rawStored.compactMap(ProviderKind.init(rawValue:))
        if storedProviders.isEmpty {
            self.enabledProviders = Set(ProviderKind.allCases)
            // 全新安装：所有平台（含 AGY）本就全开 → 迁移标记直接打上，
            // 否则用户日后手动关掉 AGY，下次启动又会被「补回来」
            defaults.set(true, forKey: Keys.agyEnabledMigrated)
        } else {
            var enabled = Set(storedProviders)
            // 迁移：v1.6.0 新增的 AGY 平台，老用户的 qm.enabledProviders 里没有它。
            // 不补的话升级后状态栏不显示 AGY（用户明确要求「再加一项」）。
            // 用一次性标记：只补这一次，之后用户自己关掉 AGY 不会再被强行打开。
            if !defaults.bool(forKey: Keys.agyEnabledMigrated) {
                enabled.insert(.agy)
                defaults.set(true, forKey: Keys.agyEnabledMigrated)
            }
            self.enabledProviders = enabled
        }
        // v1.7.0：百度千帆平台已下线 → 把存档里已失效的平台项写回清理掉
        // （compactMap 已丢弃未知 rawValue，这里只是让磁盘上的列表不再留死项）
        if rawStored.count != storedProviders.count {
            defaults.set(storedProviders.map(\.rawValue), forKey: Keys.enabledProviders)
        }
        // 同理清掉百度千帆遗留的会话状态键
        defaults.removeObject(forKey: "qm.baidu.sessionState")

        self.warningThreshold = defaults.object(forKey: Keys.warningThreshold) as? Double ?? 75
        self.criticalThreshold = defaults.object(forKey: Keys.criticalThreshold) as? Double ?? 90
        self.dangerThreshold = defaults.object(forKey: Keys.dangerThreshold) as? Double ?? 99

        self.launchAtLogin = defaults.object(forKey: Keys.launchAtLogin) as? Bool ?? false

        self.activeInterval = defaults.object(forKey: Keys.activeInterval) as? Double ?? 30
        self.normalInterval = defaults.object(forKey: Keys.normalInterval) as? Double ?? 60
        self.idleInterval = defaults.object(forKey: Keys.idleInterval) as? Double ?? 300

        self.barkEnabled = defaults.bool(forKey: Keys.barkEnabled)
        self.barkServer = defaults.string(forKey: Keys.barkServer) ?? "https://api.day.app"

        // 【统一回写】init 期间给 @Published 属性赋值**不触发 didSet** →
        // 读到的配置从来不会落盘（实测：qm.enabledProviders / 阈值等键在 plist 里
        // 根本不存在，全靠每次启动重新算默认值）。这里把「当前生效的值」固化一次：
        //   - 迁移过来的旧值 → 落盘，不会再丢
        //   - 兜底默认值     → 落盘，配置显式可见
        defaults.set(self.warningThreshold, forKey: Keys.warningThreshold)
        defaults.set(self.criticalThreshold, forKey: Keys.criticalThreshold)
        defaults.set(self.dangerThreshold, forKey: Keys.dangerThreshold)
        defaults.set(self.activeInterval, forKey: Keys.activeInterval)
        defaults.set(self.normalInterval, forKey: Keys.normalInterval)
        defaults.set(self.idleInterval, forKey: Keys.idleInterval)
        defaults.set(self.barkEnabled, forKey: Keys.barkEnabled)
        defaults.set(self.barkServer, forKey: Keys.barkServer)
        defaults.set(self.launchAtLogin, forKey: Keys.launchAtLogin)
        defaults.set(self.enabledProviders.map(\.rawValue), forKey: Keys.enabledProviders)
        defaults.synchronize()
    }

    // MARK: - API Key 操作（走 Keychain）

    public enum KeyState {
        case notConfigured
        case configured
    }

    /// 查询某平台是否已配置 Key（Gemini 为网页会话型，判据是登录态而非 Keychain）
    public func keyState(for kind: ProviderKind) -> KeyState {
        if kind == .gemini {
            return GeminiSessionManager.shared.sessionState == .loggedIn ? .configured : .notConfigured
        }
        if kind == .agy {
            // AGY 无凭证（不需要 API Key / 账号 / 登录）→ 恒视为已配置。
            // 「数据源是否就绪」由 AgyUsageReader 读文件判定，不走 keyState
            // （keyState 也被 SettingsStoreTests 在隔离 defaults 下断言，不能依赖真实文件系统）。
            return .configured
        }
        if kind == .volcengine {
            // 火山需要 AK+SK 两个凭证，JSON 存 Keychain
            guard let raw = try? keychain.read(for: .volcengine),
                  let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let ak = json["ak"], let sk = json["sk"],
                  !ak.isEmpty, !sk.isEmpty else {
                return .notConfigured
            }
            return .configured
        }
        return keychain.exists(for: kind) ? .configured : .notConfigured
    }

    /// 保存火山 AK+SK（以 JSON 串存 Keychain，account="volcengine"）
    public func saveVolcengineCredentials(ak: String, sk: String) throws {
        let trimmedAk = ak.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSk = sk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAk.isEmpty, !trimmedSk.isEmpty else {
            throw QuotaError.keyMissing(.volcengine)
        }
        let json = "{\"ak\":\"\(trimmedAk)\",\"sk\":\"\(trimmedSk)\"}"
        try keychain.save(json, for: .volcengine)
        logger.info("[volcengine] AK/SK saved")
    }

    /// 读取火山 AK+SK
    public func readVolcengineCredentials() throws -> (ak: String, sk: String)? {
        guard let raw = try keychain.read(for: .volcengine),
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let ak = json["ak"], let sk = json["sk"],
              !ak.isEmpty, !sk.isEmpty else {
            return nil
        }
        return (ak, sk)
    }

    /// 删除火山 AK+SK
    public func deleteVolcengineCredentials() throws {
        try keychain.delete(for: .volcengine)
        logger.info("[volcengine] AK/SK deleted")
    }

    /// 保存 API Key（明文只在内存中，不进日志）
    public func saveKey(_ key: String, for kind: ProviderKind) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QuotaError.keyMissing(kind)
        }
        try keychain.save(trimmed, for: kind)
        logger.info("[\(kind.rawValue, privacy: .public)] API key saved")
    }

    /// 删除 API Key
    public func deleteKey(for kind: ProviderKind) throws {
        try keychain.delete(for: kind)
        logger.info("[\(kind.rawValue, privacy: .public)] API key deleted")
    }

    /// 读取已保存的 API Key（明文）。
    /// 调用方应在调用前完成身份验证（如 LAContext）。
    /// 返回 nil 表示该平台未配置 Key。
    public func readKey(for kind: ProviderKind) throws -> String? {
        return try keychain.read(for: kind)
    }

    // MARK: - Bark 操作

    public enum BarkKeyState {
        case notConfigured
        case configured
    }

    /// Bark device key（公开 token，存 UserDefaults 即可）
    public var barkDeviceKey: String {
        defaults.string(forKey: Keys.barkDeviceKey) ?? ""
    }

    public func barkKeyState() -> BarkKeyState {
        barkDeviceKey.isEmpty ? .notConfigured : .configured
    }

    public func saveBarkKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QuotaError.keyMissing(.kimi)   // 复用 .keyMissing 错误
        }
        defaults.set(trimmed, forKey: Keys.barkDeviceKey)
        logger.info("Bark device key saved")
    }

    public func deleteBarkKey() {
        defaults.removeObject(forKey: Keys.barkDeviceKey)
        logger.info("Bark device key deleted")
    }

    /// 取 Bark 配置（如未配置则返回 nil）
    public func barkConfig() -> BarkConfig? {
        guard barkEnabled else { return nil }
        let key = barkDeviceKey
        guard !key.isEmpty else { return nil }
        let server = URL(string: barkServer) ?? URL(string: "https://api.day.app")!
        return BarkConfig(server: server, deviceKey: key)
    }

    // MARK: - 派生：取当前应抓的 platforms

    /// 返回 fetchAll 需要的 kinds
    public func enabledKinds() -> [ProviderKind] {
        ProviderKind.allCases
            .filter { enabledProviders.contains($0) }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    /// 某平台是否启用且已配置 Key
    public func shouldFetch(_ kind: ProviderKind) -> Bool {
        enabledProviders.contains(kind) && keyState(for: kind) == .configured
    }

    /// 取某级别的刷新间隔（如果用户没改就返回 nil，让 Scheduler 用默认）
    public func intervalOverride(for level: ActivityLevel) -> TimeInterval? {
        switch level {
        case .active:   return activeInterval
        case .normal:   return normalInterval
        case .idle:     return idleInterval
        case .sleeping: return nil   // 休眠期不调度
        }
    }

    // MARK: - Keys

    private enum Keys {
        static let enabledProviders = "qm.enabledProviders"
        static let warningThreshold = "qm.warningThreshold"
        static let criticalThreshold = "qm.criticalThreshold"
        static let dangerThreshold = "qm.dangerThreshold"
        static let activeInterval = "qm.activeInterval"
        static let normalInterval = "qm.normalInterval"
        static let idleInterval = "qm.idleInterval"
        static let barkEnabled = "qm.barkEnabled"
        static let barkServer = "qm.barkServer"
        static let barkDeviceKey = "qm.barkDeviceKey"
        static let launchAtLogin = "qm.launchAtLogin"
        /// AGY 平台默认启用的迁移标记（只补一次，之后用户手动关掉不再复活）
        static let agyEnabledMigrated = "qm.enabledProviders.agyMigrated"

        /// 需要从**旧 bundle id 域**迁移过来的键。
        /// 只放「用户手调过、丢了就静默退回默认值」的配置 —— 阈值最典型：
        /// 拖了没反应，而且症状隐蔽（颜色分档全错，用户很难联想到域错位）。
        static let legacyMigratable = [
            "qm.warningThreshold",
            "qm.criticalThreshold",
            "qm.dangerThreshold",
        ]
    }

    // MARK: - 旧 bundle id 域的一次性迁移

    /// 历史 bundle id 是 `com.user.quotamonitor`，现在改成了 `app.quotamonitor`。
    /// bundle id 一换，`UserDefaults.standard` 就换了域 —— 旧域里**用户调过的阈值**
    /// 再也读不到 → 回落默认 75/90/99，颜色分档跟用户设的完全对不上。
    ///
    /// 迁移规则：**新域没有 + 旧域有** → 取旧值写进新域，并清掉旧域的键。
    /// （新域已有值说明用户在当前域改过 → 一律不覆盖，绝不覆盖用户的新选择）
    ///
    /// - Parameters:
    ///   - legacySuiteName: 旧域名（可注入，便于单测）
    ///   - defaults: 新域（通常是 `UserDefaults.standard`）
    public static func migrateLegacySettings(
        from legacySuiteName: String = "com.user.quotamonitor",
        to defaults: UserDefaults
    ) {
        guard let legacy = UserDefaults(suiteName: legacySuiteName) else { return }
        var movedKeys: [String] = []
        for key in Keys.legacyMigratable {
            guard defaults.object(forKey: key) == nil else { continue }   // 新域已有 → 不动
            guard let value = legacy.object(forKey: key) else { continue }
            defaults.set(value, forKey: key)
            legacy.removeObject(forKey: key)
            movedKeys.append(key)
        }
        if !movedKeys.isEmpty {
            // 【为什么要显式 synchronize】`UserDefaults.standard` 的写入是异步落盘的
            // （cfprefsd 批量刷盘），实测迁移后 plist 里**看不到**搬过去的键 →
            // 进程一退就丢。synchronize 强制刷盘（deprecated 但仍有效）。
            defaults.synchronize()
            legacy.synchronize()
            Logger(subsystem: "app.quotamonitor", category: "Settings").info(
                "migrated legacy settings from \(legacySuiteName, privacy: .public): \(movedKeys.joined(separator: ","), privacy: .public)")
        }
    }
}
