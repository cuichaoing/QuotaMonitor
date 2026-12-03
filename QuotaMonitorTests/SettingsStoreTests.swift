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
        store = SettingsStore(keychain: mockKeychain, defaults: defaults)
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

    // MARK: - UserDefaults 持久化

    func testEnabledProviders_persistsAcrossInstances() {
        store.enabledProviders = [.kimi, .glm]

        // 重新构造 store
        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults)
        XCTAssertEqual(newStore.enabledProviders, [.kimi, .glm])
    }

    /// 老用户升级：qm.enabledProviders 里没有 agy，也没有迁移标记 → 自动补上并打标记
    func testEnabledProviders_agyAddedForExistingUsers() {
        let suite = "qm.test.agy.legacy.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: suite)!
        defer { legacy.removePersistentDomain(forName: suite) }
        legacy.set(["kimi", "glm"], forKey: "qm.enabledProviders")

        let s = SettingsStore(keychain: mockKeychain, defaults: legacy)
        XCTAssertTrue(s.enabledProviders.contains(.agy), "老用户升级应自动补上 AGY")
        XCTAssertTrue(legacy.bool(forKey: "qm.enabledProviders.agyMigrated"), "迁移标记应打上")
    }

    /// 迁移只补一次：标记打上后，用户自己关掉 AGY 不再被强行打开
    func testEnabledProviders_agyMigrationOnlyOnce() {
        let suite = "qm.test.agy.migration.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite)!
        defer { defaults2.removePersistentDomain(forName: suite) }

        let s1 = SettingsStore(keychain: mockKeychain, defaults: defaults2)
        XCTAssertTrue(s1.enabledProviders.contains(.agy), "首次应默认启用 AGY")

        s1.enabledProviders.remove(.agy)
        let s2 = SettingsStore(keychain: mockKeychain, defaults: defaults2)
        XCTAssertFalse(s2.enabledProviders.contains(.agy), "迁移标记打过后不再补")
    }

    func testThresholds_persistAcrossInstances() {
        store.warningThreshold = 60
        store.criticalThreshold = 80
        store.dangerThreshold = 95

        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults)
        XCTAssertEqual(newStore.warningThreshold, 60, accuracy: 0.001)
        XCTAssertEqual(newStore.criticalThreshold, 80, accuracy: 0.001)
        XCTAssertEqual(newStore.dangerThreshold, 95, accuracy: 0.001)
    }

    func testIntervals_persistAcrossInstances() {
        store.activeInterval = 15
        store.normalInterval = 45
        store.idleInterval = 120

        let newStore = SettingsStore(keychain: mockKeychain, defaults: defaults)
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
