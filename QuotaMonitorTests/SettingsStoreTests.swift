//
//  SettingsStoreTests.swift
//  QuotaMonitorTests
//
//  SettingsStore 单元测试：Keychain + UserDefaults 行为
//

import XCTest
@testable import QuotaMonitor

@MainActor
final class SettingsStoreTests: XCTestCase {
    var mockKeychain: InMemoryKeychainStore!
    var defaults: UserDefaults!
    var store: SettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        mockKeychain = InMemoryKeychainStore()
        // 用独立 suite 避免污染真实 UserDefaults
        defaults = UserDefaults(suiteName: "test.qm.settings.\(UUID().uuidString)")!
        defaults.removePersistentDomain(forName: defaults.dictionaryRepresentation().first?.key ?? "")
        store = SettingsStore(keychain: mockKeychain, defaults: defaults, migrateLegacySettings: false)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: "test.qm.settings")
        store = nil
        mockKeychain = nil
        try await super.tearDown()
    }

    // MARK: - 默认值

    func testDefaults_allProvidersEnabled() {
        XCTAssertEqual(store.enabledProviders, Set(ProviderKind.allCases),
                       "首次启动应默认启用所有平台")
    }

    func testDefaults_thresholdValues() {
        XCTAssertEqual(store.warningThreshold, 75, accuracy: 0.001)
        XCTAssertEqual(store.criticalThreshold, 90, accuracy: 0.001)
        XCTAssertEqual(store.dangerThreshold, 99, accuracy: 0.001)
    }

    func testDefaults_intervalValues() {
        XCTAssertEqual(store.activeInterval, 30, accuracy: 0.001)
        XCTAssertEqual(store.normalInterval, 60, accuracy: 0.001)
        XCTAssertEqual(store.idleInterval, 300, accuracy: 0.001)
    }

    // MARK: - API Key 操作

    func testKeyState_notConfigured_initially() {
        // AGY 排除：它无凭证（本地快照型），keyState 恒为 configured
        for kind in ProviderKind.allCases where kind != .agy {
            XCTAssertEqual(store.keyState(for: kind), .notConfigured)
        }
        XCTAssertEqual(store.keyState(for: .agy), .configured,
                       "AGY 不需要任何凭证")
    }

    func testSaveKey_changesStateToConfigured() throws {
        try store.saveKey("sk-test-123", for: .kimi)
        XCTAssertEqual(store.keyState(for: .kimi), .configured)
    }

    func testSaveKey_trimsWhitespace() throws {
        try store.saveKey("  sk-test-456  \n", for: .kimi)
        let stored = try XCTUnwrap(mockKeychain.read(for: .kimi))
        XCTAssertEqual(stored, "sk-test-456", "前后空白应被 trim")
    }

    func testSaveKey_empty_throwsKeyMissing() {
        XCTAssertThrowsError(try store.saveKey("", for: .kimi))
        XCTAssertThrowsError(try store.saveKey("   \n", for: .kimi))
    }

    func testDeleteKey_resetsState() throws {
        try store.saveKey("k1", for: .kimi)
        XCTAssertEqual(store.keyState(for: .kimi), .configured)

        try store.deleteKey(for: .kimi)
        XCTAssertEqual(store.keyState(for: .kimi), .notConfigured)
    }

    func testDeleteKey_notExists_isNoop() throws {
        // 删除不存在的 key 不应抛错
        XCTAssertNoThrow(try store.deleteKey(for: .kimi))
    }

    // MARK: - 启用平台

    func testToggleEnabled_addsAndRemoves() {
        store.enabledProviders.remove(.kimi)
        XCTAssertFalse(store.enabledProviders.contains(.kimi))

        store.enabledProviders.insert(.kimi)
        XCTAssertTrue(store.enabledProviders.contains(.kimi))
    }

    func testEnabledKinds_sortedBySortOrder() {
        store.enabledProviders = Set(ProviderKind.allCases)
        let kinds = store.enabledKinds()
        // 应该按 sortOrder 升序
        for i in 1..<kinds.count {
            XCTAssertLessThanOrEqual(kinds[i-1].sortOrder, kinds[i].sortOrder)
        }
    }

    func testEnabledKinds_excludesDisabled() {
        store.enabledProviders = [.kimi]
        XCTAssertEqual(store.enabledKinds(), [.kimi])
    }

    func testShouldFetch_requiresEnabledAndConfigured() throws {
        store.enabledProviders = [.kimi]
        XCTAssertFalse(store.shouldFetch(.kimi), "未配 Key")

        try store.saveKey("k1", for: .kimi)
        XCTAssertTrue(store.shouldFetch(.kimi))

        store.enabledProviders.remove(.kimi)
        XCTAssertFalse(store.shouldFetch(.kimi), "未启用")
    }

    // MARK: - 旧 bundle id 域的一次性迁移

    /// 旧域有值、新域空 → 取旧值写进新域，并清掉旧域
    func testMigrateLegacySettings_movesThresholdsFromOldDomain() {
        let legacySuite = "qm.test.legacy.\(UUID().uuidString)"
        let newSuite = "qm.test.new.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: legacySuite)
            UserDefaults.standard.removePersistentDomain(forName: newSuite)
        }
        let legacy = UserDefaults(suiteName: legacySuite)!
        let fresh = UserDefaults(suiteName: newSuite)!
        legacy.set(60.0, forKey: "qm.warningThreshold")
        legacy.set(86.0, forKey: "qm.criticalThreshold")
        legacy.set(95.0, forKey: "qm.dangerThreshold")

        SettingsStore.migrateLegacySettings(from: legacySuite, to: fresh)

        XCTAssertEqual(fresh.object(forKey: "qm.warningThreshold") as? Double, 60.0)
        XCTAssertEqual(fresh.object(forKey: "qm.criticalThreshold") as? Double, 86.0)
        XCTAssertEqual(fresh.object(forKey: "qm.dangerThreshold") as? Double, 95.0)
        XCTAssertNil(legacy.object(forKey: "qm.warningThreshold"), "旧域应被清空")
        XCTAssertNil(legacy.object(forKey: "qm.dangerThreshold"))
    }

    /// 新域已有值 → 一律不覆盖（用户在当前域改过就不能被旧值盖掉）
    func testMigrateLegacySettings_doesNotOverwriteNewDomain() {
        let legacySuite = "qm.test.legacy2.\(UUID().uuidString)"
        let newSuite = "qm.test.new2.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: legacySuite)
            UserDefaults.standard.removePersistentDomain(forName: newSuite)
        }
        let legacy = UserDefaults(suiteName: legacySuite)!
        let fresh = UserDefaults(suiteName: newSuite)!
        legacy.set(60.0, forKey: "qm.warningThreshold")
        fresh.set(75.0, forKey: "qm.warningThreshold")

        SettingsStore.migrateLegacySettings(from: legacySuite, to: fresh)

        XCTAssertEqual(fresh.object(forKey: "qm.warningThreshold") as? Double, 75.0,
                       "新域已有值 → 不能被旧域覆盖")
        XCTAssertEqual(legacy.object(forKey: "qm.warningThreshold") as? Double, 60.0,
                       "没迁走的键应留在旧域")
    }

    /// 旧域没有这些键 → 不动新域
    func testMigrateLegacySettings_noLegacyValues_isNoop() {
        let legacySuite = "qm.test.legacy3.\(UUID().uuidString)"
        let newSuite = "qm.test.new3.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: legacySuite)
            UserDefaults.standard.removePersistentDomain(forName: newSuite)
        }
        let legacy = UserDefaults(suiteName: legacySuite)!
        let fresh = UserDefaults(suiteName: newSuite)!

        SettingsStore.migrateLegacySettings(from: legacySuite, to: fresh)

        XCTAssertNil(fresh.object(forKey: "qm.warningThreshold"))
    }

    /// 迁移后，store 读到的就是旧域里用户设的阈值（而不是默认值）
    func testStore_readsMigratedThresholds() {
        let legacySuite = "qm.test.legacy4.\(UUID().uuidString)"
        let newSuite = "qm.test.new4.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: legacySuite)
            UserDefaults.standard.removePersistentDomain(forName: newSuite)
        }
        let legacy = UserDefaults(suiteName: legacySuite)!
        let fresh = UserDefaults(suiteName: newSuite)!
        legacy.set(60.0, forKey: "qm.warningThreshold")

        // 启动时的真实顺序：迁移 → 读 → 回写（迁移发生在读之前）
        SettingsStore.migrateLegacySettings(from: legacySuite, to: fresh)
        XCTAssertEqual(fresh.object(forKey: "qm.warningThreshold") as? Double, 60.0,
                       "迁移应把旧域的值写进新域")

        let s = SettingsStore(keychain: mockKeychain, defaults: fresh, migrateLegacySettings: false)
        XCTAssertEqual(s.warningThreshold, 60.0, accuracy: 0.001,
                       "store 应读到迁移后的阈值，而不是默认 75")
    }

    // MARK: - UserDefaults 持久化

    func testEnabledProviders_persistsAcrossInstances() {
        store.enabledProviders = [.kimi, .glm]

        // 重新构造 store
        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults, migrateLegacySettings: false)
        XCTAssertEqual(newStore.enabledProviders, [.kimi, .glm])
    }

    /// 老用户升级：qm.enabledProviders 里没有 agy，也没有迁移标记 → 自动补上并打标记
    func testEnabledProviders_agyAddedForExistingUsers() {
        let suite = "qm.test.agy.legacy.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: suite)!
        defer { legacy.removePersistentDomain(forName: suite) }
        legacy.set(["kimi", "glm"], forKey: "qm.enabledProviders")

        let s = SettingsStore(keychain: mockKeychain, defaults: legacy, migrateLegacySettings: false)
        XCTAssertTrue(s.enabledProviders.contains(.agy), "老用户升级应自动补上 AGY")
        XCTAssertTrue(legacy.bool(forKey: "qm.enabledProviders.agyMigrated"), "迁移标记应打上")
    }

    /// 迁移只补一次：标记打上后，用户自己关掉 AGY 不再被强行打开
    func testEnabledProviders_agyMigrationOnlyOnce() {
        let suite = "qm.test.agy.migration.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite)!
        defer { defaults2.removePersistentDomain(forName: suite) }

        let s1 = SettingsStore(keychain: mockKeychain, defaults: defaults2, migrateLegacySettings: false)
        XCTAssertTrue(s1.enabledProviders.contains(.agy), "首次应默认启用 AGY")

        s1.enabledProviders.remove(.agy)
        let s2 = SettingsStore(keychain: mockKeychain, defaults: defaults2, migrateLegacySettings: false)
        XCTAssertFalse(s2.enabledProviders.contains(.agy), "迁移标记打过后不再补")
    }

    func testThresholds_persistAcrossInstances() {
        store.warningThreshold = 60
        store.criticalThreshold = 80
        store.dangerThreshold = 95

        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults, migrateLegacySettings: false)
        XCTAssertEqual(newStore.warningThreshold, 60, accuracy: 0.001)
        XCTAssertEqual(newStore.criticalThreshold, 80, accuracy: 0.001)
        XCTAssertEqual(newStore.dangerThreshold, 95, accuracy: 0.001)
    }

    func testIntervals_persistAcrossInstances() {
        store.activeInterval = 15
        store.normalInterval = 45
        store.idleInterval = 120

        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults, migrateLegacySettings: false)
        XCTAssertEqual(newStore.activeInterval, 15, accuracy: 0.001)
        XCTAssertEqual(newStore.normalInterval, 45, accuracy: 0.001)
        XCTAssertEqual(newStore.idleInterval, 120, accuracy: 0.001)
    }

    // MARK: - 刷新间隔覆盖

    func testIntervalOverride_returnsStoredValue() {
        store.activeInterval = 15
        XCTAssertEqual(store.intervalOverride(for: .active), 15)

        store.normalInterval = 90
        XCTAssertEqual(store.intervalOverride(for: .normal), 90)
    }

    func testIntervalOverride_sleepingAlwaysNil() {
        store.idleInterval = 999
        XCTAssertNil(store.intervalOverride(for: .sleeping),
                     "休眠期永远不应该被定时器唤醒")
    }
}
