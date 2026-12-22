//
//  GeminiSessionTests.swift
//  QuotaMonitorTests
//
//  Gemini 网页会话通道的接入验证：
//   - 分流正确：走会话通道而非 Keychain（无 Key 也能出数）
//   - 错误透传：sessionMissing / sessionExpired 原样上抛
//

import XCTest
@testable import QuotaMonitor

final class GeminiSessionTests: XCTestCase {

    /// 会话通道 mock（不碰真实 WebKit）
    private struct MockGeminiSession: GeminiSessionProviding {
        let result: Result<ProviderQuota, QuotaError>
        func fetchQuota() async throws -> ProviderQuota {
            switch result {
            case .success(let q): return q
            case .failure(let e): throw e
            }
        }
    }

    private func makeQuota(percent: Double) -> ProviderQuota {
        ProviderQuota(
            provider: .gemini,
            primaryWindow: QuotaWindow(total: 100, used: percent, resetAt: Date(), displayName: "当前"),
            weeklyWindow: QuotaWindow(total: 100, used: 3, resetAt: Date(), displayName: "每周"))
    }

    /// 无 Key 也能取到数：Gemini 不走 Keychain
    func testFetchOne_gemini_worksWithoutAPIKey() async {
        let service = NetworkingService(
            keychain: InMemoryKeychainStore(),
            httpClient: MockURLProtocol.makeHTTPClient(),
            geminiSession: MockGeminiSession(result: .success(makeQuota(percent: 31))))

        let result = await service.fetchOne(.gemini)
        guard case .success(let quota) = result else {
            return XCTFail("期望成功，实际 \(result)")
        }
        XCTAssertEqual(quota.provider, .gemini)
        XCTAssertEqual(quota.primaryUsedPercent, 31)
        XCTAssertEqual(quota.weeklyWindow?.usedPercent, 3)
    }

    func testFetchOne_gemini_sessionMissing_propagates() async {
        let service = NetworkingService(
            keychain: InMemoryKeychainStore(),
            httpClient: MockURLProtocol.makeHTTPClient(),
            geminiSession: MockGeminiSession(result: .failure(.sessionMissing(.gemini))))

        let result = await service.fetchOne(.gemini)
        guard case .failure(let err) = result else {
            return XCTFail("期望失败，实际 \(result)")
        }
        XCTAssertEqual(err.localizedDescription, "Google Gemini 尚未登录网页版")
        XCTAssertTrue(err.isUserActionable)
    }

    func testFetchOne_gemini_sessionExpired_propagates() async {
        let service = NetworkingService(
            keychain: InMemoryKeychainStore(),
            httpClient: MockURLProtocol.makeHTTPClient(),
            geminiSession: MockGeminiSession(result: .failure(.sessionExpired(.gemini))))

        let result = await service.fetchOne(.gemini)
        guard case .failure(let err) = result else {
            return XCTFail("期望失败，实际 \(result)")
        }
        XCTAssertTrue(err.isUserActionable)
        XCTAssertTrue(err.isRetryable, "过期后每轮仍可重试（Google 侧可能自愈）")
    }

    // MARK: - 登录墙判据（BUG-2026-12-22-01）

    /// 未登录时 usage 页被软跳到 /app（聊天首页），这是登录墙的**充分条件**。
    /// 判据里**不能**再加「没有认证 cookie」—— cookie 过期后仍留在 cookie jar 里，
    /// WebKit 不主动清理 → 会把会话失效误判成「渲染超时/解析失败」。
    func testIsLoginLanding_appPathIsLoginWall() {
        XCTAssertTrue(GeminiSessionManager.isLoginLanding(
            url: URL(string: "https://gemini.google.com/app")))
        XCTAssertTrue(GeminiSessionManager.isLoginLanding(
            url: URL(string: "https://gemini.google.com/app/")))
    }

    /// usage 页本身不是登录墙
    func testIsLoginLanding_usagePageIsNotLoginWall() {
        XCTAssertFalse(GeminiSessionManager.isLoginLanding(
            url: URL(string: "https://gemini.google.com/usage")))
        XCTAssertFalse(GeminiSessionManager.isLoginLanding(
            url: URL(string: "https://accounts.google.com/signin")))
        XCTAssertFalse(GeminiSessionManager.isLoginLanding(url: nil))
    }

    // MARK: - 登录墙判定（页面证据 · BUG-2026-12-22-02）

    /// 登出态 /app 页的实测标签（2026-12-22 DOM 探针）→ 判为登录墙
    func testLooksLikeLoginWall_signedOutLabels() {
        let labels = ["Gemini", "side_nav", "发起新对话", "Agent", "图片",
                      "登录", "关于 Gemini", "企业版", "订阅", "设置",
                      "登录", "下载应用", "登录", "对话", "任务"]
        XCTAssertTrue(GeminiSessionManager.looksLikeLoginWall(labels: labels))
    }

    /// 登录后的账号菜单：没有「登录」独立入口 → 不是登录墙
    func testLooksLikeLoginWall_signedInLabels() {
        let labels = ["Gemini", "发起新对话", "Agent", "图片", "关于 Gemini",
                      "企业版", "订阅", "设置", "下载应用", "对话", "任务",
                      "主菜单", "user_account_circle 我的账号"]
        XCTAssertFalse(GeminiSessionManager.looksLikeLoginWall(labels: labels))
    }

    /// 「登录其他账号」这种**非独立**的登录文案不算登录墙（否则登录后也会误判）
    func testLooksLikeLoginWall_ignoresLongerLabels() {
        XCTAssertFalse(GeminiSessionManager.looksLikeLoginWall(labels: ["登录其他账号"]))
        XCTAssertFalse(GeminiSessionManager.looksLikeLoginWall(labels: ["使用其他账号登录"]))
    }

    /// 英文界面：独立的「Sign in」也算登录墙
    func testLooksLikeLoginWall_englishLabels() {
        XCTAssertTrue(GeminiSessionManager.looksLikeLoginWall(labels: ["Sign in"]))
        XCTAssertTrue(GeminiSessionManager.looksLikeLoginWall(labels: ["Log in"]))
        XCTAssertTrue(GeminiSessionManager.looksLikeLoginWall(labels: ["Sign in with Google"]))
    }

    /// 空标签 → 不是登录墙
    func testLooksLikeLoginWall_emptyLabels() {
        XCTAssertFalse(GeminiSessionManager.looksLikeLoginWall(labels: []))
    }

    // MARK: - 登录页状态判定（BUG-2026-12-22-03 配套）

    /// 有用量块、无登录入口 → 已登录
    func testLoginPageState_signedIn() {
        let state = GeminiSessionManager.LoginPageState(hasUsageElement: true, hasLoginMarker: false)
        XCTAssertTrue(state.isSignedIn)
        XCTAssertFalse(state.isSignedOut)
        XCTAssertTrue(state.isConclusive)
    }

    /// 有登录入口、无用量块 → 未登录（登录墙）
    func testLoginPageState_signedOut() {
        let state = GeminiSessionManager.LoginPageState(hasUsageElement: false, hasLoginMarker: true)
        XCTAssertFalse(state.isSignedIn)
        XCTAssertTrue(state.isSignedOut)
        XCTAssertTrue(state.isConclusive)
    }

    /// 两个信号都没有 → 页面还在渲染 / 结构变了 → **不能下结论**
    func testLoginPageState_inconclusive() {
        let state = GeminiSessionManager.LoginPageState(hasUsageElement: false, hasLoginMarker: false)
        XCTAssertFalse(state.isSignedIn)
        XCTAssertFalse(state.isSignedOut)
        XCTAssertFalse(state.isConclusive, "页面还没渲染出来时不能下结论，要继续等")
    }

    /// 两个信号都有 → 也别急着下结论（用量块可能是残留）
    func testLoginPageState_bothPresent() {
        let state = GeminiSessionManager.LoginPageState(hasUsageElement: true, hasLoginMarker: true)
        XCTAssertFalse(state.isConclusive)
    }

    /// 状态栏字母：K=Kimi M=MiniMax G=Google Gemini Z=智谱 GLM
    func testProviderKind_lettersAndOrder() {
        let sorted = ProviderKind.allCases.sorted { $0.sortOrder < $1.sortOrder }
        XCTAssertEqual(sorted, [.kimi, .minimax, .gemini, .glm, .volcengine, .agy])
        XCTAssertEqual(ProviderKind.kimi.shortName, "K")
        XCTAssertEqual(ProviderKind.minimax.shortName, "M")
        XCTAssertEqual(ProviderKind.gemini.shortName, "G")
        XCTAssertEqual(ProviderKind.glm.shortName, "Z")
        XCTAssertEqual(ProviderKind.volcengine.shortName, "V")
        XCTAssertEqual(ProviderKind.agy.shortName, "A")
        XCTAssertEqual(ProviderKind.gemini.displayName, "Google Gemini")
        XCTAssertEqual(ProviderKind.volcengine.displayName, "火山引擎")
    }
}
