//
//  MenuBarControllerTests.swift
//  QuotaMonitorTests
//
//  验证状态栏显示决策（MenuBarSegment.resolve）。
//  BUG-2026-06-18-01 根因 B：状态栏此前只读 snapshots、忽略 errors，
//  导致某平台失败时状态栏仍显示旧百分比或 "--"，与 Popup 的 "离线" 红标不一致。
//

import XCTest
import AppKit
import CoreText
@testable import QuotaMonitor

final class MenuBarControllerTests: XCTestCase {

    // MARK: - 显示决策优先级

    func testResolve_error_showsFailed() {
        // 有 error（本轮抓取失败）→ 显示失败标记，不显示旧百分比
        let snap = makeQuota(used: 33)
        let seg = MenuBarSegment.resolve(snapshot: snap, error: .networkUnreachable(.glm))
        XCTAssertEqual(seg, .failed, "有 error 时应显示失败标记，而非旧百分比 33")
    }

    func testResolve_success_showsValue() {
        let snap = makeQuota(used: 33)
        let seg = MenuBarSegment.resolve(snapshot: snap, error: nil)
        XCTAssertEqual(seg, .value(displayPercent: 33, rawPercent: 33))
    }

    func testResolve_noData_showsPlaceholder() {
        let seg = MenuBarSegment.resolve(snapshot: nil, error: nil)
        XCTAssertEqual(seg, .placeholder)
    }

    /// 关键：error 必须优先于 snapshot。
    /// 这是状态栏与 Popup 不一致的根因：旧 snapshot 残留 + 状态栏只看 snapshot。
    func testResolve_errorTakesPrecedenceOverSnapshot() {
        let snap = makeQuota(used: 80)
        let seg = MenuBarSegment.resolve(snapshot: snap, error: .networkUnreachable(.minimax))
        XCTAssertEqual(seg, .failed,
                       "error 必须优先于旧 snapshot，否则状态栏会显示陈旧的 80% 而 Popup 显示离线")
    }

    // MARK: - 会话问题 vs 机器故障（状态栏符号分流）

    /// 会话失效（登录过期）→ 单列一档，状态栏用橙色 ↻
    func testResolve_sessionExpired_showsSessionIssue() {
        let snap = makeQuota(used: 33)
        let seg = MenuBarSegment.resolve(snapshot: snap, error: .sessionExpired(.gemini))
        XCTAssertEqual(seg, .sessionIssue,
                       "登录过期不是机器故障，要和断连区分开（等着不会好，得人去重登）")
    }

    /// 未登录同理
    func testResolve_sessionMissing_showsSessionIssue() {
        let seg = MenuBarSegment.resolve(snapshot: nil, error: .sessionMissing(.gemini))
        XCTAssertEqual(seg, .sessionIssue)
    }

    /// 其余错误仍走故障档（红色 !）
    func testResolve_otherErrors_stayFailed() {
        XCTAssertEqual(
            MenuBarSegment.resolve(snapshot: nil, error: .networkUnreachable(.glm)),
            .failed)
        XCTAssertEqual(
            MenuBarSegment.resolve(snapshot: nil, error: .rateLimited(.kimi, retryAfter: 30)),
            .failed)
        XCTAssertEqual(
            MenuBarSegment.resolve(snapshot: nil, error: .decodingFailed(.gemini, underlying: "x")),
            .failed)
        XCTAssertEqual(
            MenuBarSegment.resolve(snapshot: nil, error: .keyMissing(.minimax)),
            .failed)
    }

    /// 两个符号必须不同，且都是单字符（状态栏每位只占一格）
    func testFailureSymbols_areDistinctAndSingleChar() {
        XCTAssertNotEqual(MenuBarTitlePlan.failureSymbol, MenuBarTitlePlan.sessionIssueSymbol)
        XCTAssertEqual(MenuBarTitlePlan.failureSymbol.count, 1)
        XCTAssertEqual(MenuBarTitlePlan.sessionIssueSymbol.count, 1)
    }

    /// 符号必须是系统等宽字体里**有字形**的字符
    /// （U+27F3 ⟳ 在 monospacedDigitSystemFont 里无字形，实测渲染成小糊块 → 只能用 U+21BB ↻）
    func testSessionIssueSymbol_hasGlyphInStatusBarFont() throws {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let scalars = MenuBarTitlePlan.sessionIssueSymbol.unicodeScalars
        XCTAssertEqual(scalars.count, 1)
        let value = try XCTUnwrap(scalars.first).value
        XCTAssertEqual(value, 0x21BB, "用的是 U+21BB (↻)；U+27F3 (⟳) 在该字体里没有字形")
        // 真实查一次字体字形覆盖
        var utf16 = Array(MenuBarTitlePlan.sessionIssueSymbol.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(font as CTFont, &utf16, &glyphs, utf16.count)
        XCTAssertTrue(ok && glyphs[0] != 0, "状态栏字体里必须有 ↻ 的字形，否则显示成豆腐块")
    }

    /// TitlePlan：会话问题也要占据一个 item（不能被当成普通失败丢掉）
    func testTitlePlan_sessionIssueProducesItem() {
        let plan = MenuBarTitlePlan(
            snapshots: [:],
            errors: [.gemini: .sessionExpired(.gemini)],
            warningThreshold: 75,
            dangerThreshold: 95)
        XCTAssertTrue(plan.items.contains { if case .sessionIssue = $0 { return true } else { return false } })
        XCTAssertFalse(plan.quiet, "有问题的平台不能进安静模式")
    }

    // MARK: - 取整一致性（复用 v1.0.6 displayPercent 四舍五入规则）

    func testResolve_usesRoundedDisplayPercent() {
        // raw=33.6 → displayPercent 四舍五入 34
        let snap = makeQuota(used: 33.6)
        let seg = MenuBarSegment.resolve(snapshot: snap, error: nil)
        XCTAssertEqual(seg, .value(displayPercent: 34, rawPercent: 33.6))
    }

    // MARK: - Helper

    private func makeQuota(used: Double) -> ProviderQuota {
        ProviderQuota(
            provider: .glm,
            primaryWindow: QuotaWindow(total: 100, used: used, resetAt: Date(), displayName: "5h")
        )
    }

    // MARK: - AGY 周用量括号（v1.7.0）

    // MARK: - AGY 周用量「实际 / 此刻极限」（v1.8.0）

    /// 固定基准时刻：now = 1_800_000_000
    /// 窗口 resetAt = now + 3.5 天 → 周期起点 = now − 3.5 天 → 已过一半 → 极限 = 50%
    private static let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
    private static func weekly(used: Double, resetAt: Date) -> QuotaWindow {
        QuotaWindow(total: 100, used: used, resetAt: resetAt, displayName: "7d")
    }

    /// 括号 = 当前周用量 / 此刻极限（状态栏形态 `38 (50/46)`）
    func testWeeklyParenthetical_formatsUsedOverLimit() {
        let w = Self.weekly(used: 50, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        XCTAssertEqual(MenuBarTitlePlan.weeklyParenthetical(weekly: w, now: Self.baseNow), "(50/50)")
    }

    func testWeeklyParenthetical_roundsToInteger() {
        let w = Self.weekly(used: 40.6, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        XCTAssertEqual(MenuBarTitlePlan.weeklyParenthetical(weekly: w, now: Self.baseNow), "(41/50)")
    }

    /// 取不到周窗口 → 不显示括号（退化成纯数字）
    func testWeeklyParenthetical_nilWhenNoWeeklyWindow() {
        XCTAssertNil(MenuBarTitlePlan.weeklyParenthetical(weekly: nil, now: Self.baseNow))
    }

    /// 极限按「周期已过的比例」线性推进：走到周期末尾 → 100%
    func testWeeklyLimitPercent_advancesWithElapsedTime() {
        let w = Self.weekly(used: 10, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        let limit = MenuBarTitlePlan.weeklyLimitPercent(weekly: w, now: Self.baseNow)
        XCTAssertEqual(limit ?? 0, 50, accuracy: 0.01)

        // 再过 3.5 天 → 周期走完 → 极限 100%
        let later = Self.baseNow.addingTimeInterval(3.5 * 86400)
        let limit2 = MenuBarTitlePlan.weeklyLimitPercent(weekly: w, now: later)
        XCTAssertEqual(limit2 ?? 0, 100, accuracy: 0.01)
    }

    /// 刚好等于极限 → 不算超
    func testIsOverWeeklyLimit_equalIsNotOver() {
        let w = Self.weekly(used: 50, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        XCTAssertFalse(MenuBarTitlePlan.isOverWeeklyLimit(weekly: w, now: Self.baseNow))
    }

    /// 实际 > 极限 → 超限（状态栏转橙）
    func testIsOverWeeklyLimit_overIsOver() {
        let w = Self.weekly(used: 60, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        XCTAssertTrue(MenuBarTitlePlan.isOverWeeklyLimit(weekly: w, now: Self.baseNow))
    }

    /// 取不到周窗口 → 不算超限
    func testIsOverWeeklyLimit_nilWhenNoWeeklyWindow() {
        XCTAssertFalse(MenuBarTitlePlan.isOverWeeklyLimit(weekly: nil, now: Self.baseNow))
    }

    // MARK: - AGY 超限后「停止使用」的追回时长

    /// 构造一个「此刻极限 = 58%」的周窗口：
    /// 周期起点 = resetAt − 7 天，要让此刻已过 58%，now 需比 baseNow 晚 48384s（13.44h）
    private static func weeklyAt58() -> (weekly: QuotaWindow, now: Date) {
        let now = Self.baseNow.addingTimeInterval(48_384)
        let weekly = Self.weekly(used: 62, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        return (weekly, now)
    }

    /// 62% vs 58% → 超限 → 括号追加「停止使用后多久追回标准线」
    func testWeeklyParenthetical_overLimit_appendsRecoveryDuration() {
        let (weekly, now) = Self.weeklyAt58()
        XCTAssertEqual(
            MenuBarTitlePlan.weeklyParenthetical(weekly: weekly, now: now),
            "(62/58) (6h43m)",
            "超限时：当前周用量/此刻极限，再跟一个「停止使用后多久追回」的括号")
    }

    /// 追回时长 = 差值% × 7 天周期 / 100
    /// 4% × 168h / 100 = 6.72h = 24192s
    func testRecoveryDuration_usesSevenDayPeriod() {
        let (weekly, now) = Self.weeklyAt58()
        let d = MenuBarTitlePlan.recoveryDuration(weekly: weekly, now: now)
        XCTAssertEqual(d ?? 0, 24_192, accuracy: 1)
    }

    /// 没超限 → 不给追回时长（括号里不出现第三层）
    func testRecoveryDuration_nilWhenNotOver() {
        let weekly = Self.weekly(used: 50, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        XCTAssertNil(MenuBarTitlePlan.recoveryDuration(weekly: weekly, now: Self.baseNow))
        XCTAssertEqual(MenuBarTitlePlan.weeklyParenthetical(weekly: weekly, now: Self.baseNow), "(50/50)")
    }

    /// 左右显示值相等 → 不显示追回时长（用户明确要求）
    func testRecoveryDuration_nilWhenDisplayValuesEqual() {
        // 实际 58.4% vs 58.4% → 显示 58/58 → 视为未超限
        let weekly = Self.weekly(used: 58.4, resetAt: Self.baseNow.addingTimeInterval(3.5 * 86400))
        let now = Self.baseNow.addingTimeInterval(48_384)
        XCTAssertNil(MenuBarTitlePlan.recoveryDuration(weekly: weekly, now: now))
    }

    /// 取不到周窗口 → 无追回时长
    func testRecoveryDuration_nilWhenNoWeeklyWindow() {
        XCTAssertNil(MenuBarTitlePlan.recoveryDuration(weekly: nil, now: Self.baseNow))
    }

    // MARK: - 状态栏分段版式（v1.6.0 · AGY）

    /// AGY 用竖线与左边的常规项分隔，其余平台仍是两个空格
    func testMenuBarSeparator_agyUsesPipeOthersUseSpaces() {
        XCTAssertEqual(ProviderKind.agy.menuBarSeparator, " | ")
        for kind in ProviderKind.allCases where kind != .agy {
            XCTAssertEqual(kind.menuBarSeparator, "  ", "\(kind) 应保持两个空格分隔")
        }
    }

    /// AGY 是竖线后的独立读数 → 只出数字，不带平台字母
    func testShowsMenuBarLetter_agyHasNoLetter() {
        XCTAssertFalse(ProviderKind.agy.showsMenuBarLetter)
        for kind in ProviderKind.allCases where kind != .agy {
            XCTAssertTrue(kind.showsMenuBarLetter, "\(kind) 应显示字母")
        }
    }

    /// AGY 排在最右（百度千帆之后）
    func testSortOrder_agyIsLast() {
        let sorted = ProviderKind.allCases.sorted { $0.sortOrder < $1.sortOrder }
        XCTAssertEqual(sorted.last, .agy)
        XCTAssertEqual(sorted[sorted.count - 2], .volcengine)
    }

    // MARK: - 标题渲染方案（v1.1.1）

    /// 全绿 → 安静模式：只显示数字，不带字母
    func testPlan_allGreen_isQuiet() {
        let plan = MenuBarTitlePlan(
            snapshots: [
                .kimi: makeQuota(used: 20, kind: .kimi),
                .minimax: makeQuota(used: 30, kind: .minimax),
                .gemini: makeQuota(used: 10, kind: .gemini),
                .glm: makeQuota(used: 5, kind: .glm),
                .volcengine: makeQuota(used: 15, kind: .volcengine),
                .agy: makeQuota(used: 8, kind: .agy),
            ],
            errors: [:], warningThreshold: 75, dangerThreshold: 99)
        XCTAssertTrue(plan.quiet, "全部绿色时应进入安静模式")
        XCTAssertEqual(plan.items.count, 6)
    }

    /// 有平台越过警告阈值 → 字母回归
    func testPlan_oneYellow_notQuiet() {
        let plan = MenuBarTitlePlan(
            snapshots: [
                .kimi: makeQuota(used: 20, kind: .kimi),
                .minimax: makeQuota(used: 80, kind: .minimax),
            ],
            errors: [:], warningThreshold: 75, dangerThreshold: 99)
        XCTAssertFalse(plan.quiet)
    }

    /// 有平台抓取失败 → 字母回归（且显示 !）
    func testPlan_hasError_notQuiet() {
        let plan = MenuBarTitlePlan(
            snapshots: [.kimi: makeQuota(used: 10, kind: .kimi)],
            errors: [.glm: .networkUnreachable(.glm)],
            warningThreshold: 75, dangerThreshold: 99)
        XCTAssertFalse(plan.quiet)
        XCTAssertTrue(plan.items.contains { if case .failed = $0 { return true } else { return false } })
    }

    /// 未配置平台（占位）→ 字母回归
    func testPlan_placeholder_notQuiet() {
        let plan = MenuBarTitlePlan(
            snapshots: [.kimi: makeQuota(used: 10, kind: .kimi)],
            errors: [:], warningThreshold: 75, dangerThreshold: 99)
        XCTAssertFalse(plan.quiet, "存在未配置平台时不算全绿")
    }

    /// 打满 100% → isExhausted = true（渲染时附括号倒计时）
    func testPlan_exhaustedFlag() {
        let plan = MenuBarTitlePlan(
            snapshots: [
                .kimi: makeQuota(used: 100, kind: .kimi),
                .glm: makeQuota(used: 10, kind: .glm),
            ],
            errors: [:], warningThreshold: 75, dangerThreshold: 99)
        var exhausted: Int?
        for item in plan.items {
            if case .value(let kind, let display, _, let isExhausted) = item, kind == .kimi {
                exhausted = isExhausted ? display : nil
            }
        }
        XCTAssertEqual(exhausted, 100)
        XCTAssertFalse(plan.quiet)
    }

    /// 倒计时文案格式
    func testCompactDuration() {
        XCTAssertEqual(MenuBarTitlePlan.compactDuration(3600 * 2 + 60 * 56), "2h56m")
        XCTAssertEqual(MenuBarTitlePlan.compactDuration(3600 * 2), "2h")
        XCTAssertEqual(MenuBarTitlePlan.compactDuration(60 * 45), "45m")
        XCTAssertEqual(MenuBarTitlePlan.compactDuration(12), "12s")
        XCTAssertEqual(MenuBarTitlePlan.compactDuration(-5), "0s")
    }

    // MARK: - Helper

    private func makeQuota(used: Double, kind: ProviderKind = .glm) -> ProviderQuota {
        ProviderQuota(
            provider: kind,
            primaryWindow: QuotaWindow(total: 100, used: used, resetAt: Date(), displayName: "5h")
        )
    }
}
