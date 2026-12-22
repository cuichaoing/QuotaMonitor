//
//  MenuBarController.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  状态栏控制器：NSStatusItem + NSPopover + NSHostingView 桥接 SwiftUI
//

import AppKit
import SwiftUI
import Combine
import os

/// 状态栏单个平台的显示决策（纯逻辑，无 AppKit / actor 依赖，可单测）。
/// 修复 BUG-2026-06-18-01 根因 B：状态栏此前只读 snapshots、忽略 errors，
/// 导致某平台失败时状态栏仍显示旧百分比或 "--"，与 Popup 的 "离线" 红标不一致。
public enum MenuBarSegment: Equatable {
    /// 本轮抓取失败（网络 / 限流 / 5xx / 解析失败等机器故障）→ 状态栏显示 "!"（红色）
    case failed
    /// 会话失效（未登录 / 登录过期）→ 状态栏显示 "↻"（橙色）
    /// 【与 failed 分开】会话问题**等着不会好**，必须人去重新登录；
    /// 机器故障则自己会恢复。混成一个符号，用户只能逐个点开 Popup 才知道原因。
    case sessionIssue
    /// 成功 → 显示百分比（displayPercent 四舍五入；rawPercent 原始值用于配色阈值判定）
    case value(displayPercent: Int, rawPercent: Double)
    /// 无数据 → 显示 "--"
    case placeholder

    /// 决策优先级：error > 成功快照 > 占位
    public static func resolve(snapshot: ProviderQuota?, error: QuotaError?) -> MenuBarSegment {
        if let error {
            // 会话问题单列一档（状态栏用 ↻ 橙色），其余故障仍用 ! 红色
            return error.isSessionIssue ? .sessionIssue : .failed
        }
        if let snap = snapshot, let raw = snap.primaryUsedPercent {
            return .value(displayPercent: snap.displayPercent ?? 0, rawPercent: raw)
        }
        return .placeholder
    }
}

/// 状态栏标题的渲染方案（纯逻辑，无 AppKit 依赖，可单测）。
/// [v1.1.1] 用户需求：
///   1. 全部配额都是绿色时 → 状态栏只显示绿色的数字（安静模式，去掉 K/M/G/Z 字母）
///   2. 有平台进入红色档（≥ 危险阈值，通常是打满 100%）→ 该数字后加括号倒计时
///      （例：`K 100 (1h56m)`），倒计时由该平台的窗口重置时刻算出
public struct MenuBarTitlePlan: Equatable {
    public enum Item: Equatable {
        /// 正常数值（isExhausted = 进入红色档，需要附倒计时）
        case value(kind: ProviderKind, displayPercent: Int, rawPercent: Double, isExhausted: Bool)
        /// 抓取失败（机器故障）→ 红色 "!"
        case failed(kind: ProviderKind)
        /// 会话失效（未登录 / 登录过期）→ 橙色 "↻"
        case sessionIssue(kind: ProviderKind)
        /// 无数据
        case placeholder(kind: ProviderKind)
    }

    public let items: [Item]
    /// 安静模式：全部平台都是绿色 → 只渲染数字
    public let quiet: Bool

    public init(
        snapshots: [ProviderKind: ProviderQuota],
        errors: [ProviderKind: QuotaError],
        warningThreshold: Double,
        dangerThreshold: Double
    ) {
        let sorted = ProviderKind.allCases.sorted { $0.sortOrder < $1.sortOrder }
        var built: [Item] = []
        for kind in sorted {
            let segment = MenuBarSegment.resolve(snapshot: snapshots[kind], error: errors[kind])
            switch segment {
            case .value(let display, let raw):
                built.append(.value(
                    kind: kind,
                    displayPercent: display,
                    rawPercent: raw,
                    isExhausted: raw >= dangerThreshold))
            case .failed:
                built.append(.failed(kind: kind))
            case .sessionIssue:
                built.append(.sessionIssue(kind: kind))
            case .placeholder:
                built.append(.placeholder(kind: kind))
            }
        }
        self.items = built

        // 全绿才安静：任何失败 / 占位 / 非绿数值都会让字母回归
        self.quiet = built.allSatisfy { item in
            if case .value(_, _, let raw, let exhausted) = item {
                return raw < warningThreshold && !exhausted
            }
            return false
        }
    }

    // MARK: - 状态栏失败标记符号

    /// 机器故障（断连 / 超时 / 限流 / 5xx / 解析失败）的符号
    public static let failureSymbol = "!"
    /// 会话失效（未登录 / 登录过期）的符号
    ///
    /// 【为什么是 U+21BB (↻) 而不是 U+27F3 (⟳)】2026-12-22 字形实测：
    /// 状态栏用 `NSFont.monospacedDigitSystemFont`，⟳ 在该字体里**没有字形**
    /// （CTFontGetGlyphsForCharacters 返回 0，实际绘制落回 fallback 变成小糊块）；
    /// ↻ 造型几乎一致（圆弧箭头）且字形完好。
    public static let sessionIssueSymbol = "↻"

    /// 紧凑倒计时文案：1h56m / 45m / 12s
    public static func compactDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h\(String(format: "%02d", minutes))m" : "\(hours)h"
        }
        if minutes > 0 { return "\(minutes)m" }
        return "\(secs)s"
    }

    // MARK: - AGY 周用量「实际 / 此刻极限」

    /// 周窗口的「此刻应该用到多少」（线性匀速假设）。
    /// 与 Popup 进度条上那条参考线**同一个算法**（7 天周期）→ 两边数值始终一致。
    public static func weeklyLimitPercent(weekly: QuotaWindow?, now: Date = Date()) -> Double? {
        guard let weekly else { return nil }
        return weekly.expectedPercentByElapsedPeriod(
            periodSeconds: QuotaWindow.weeklyPeriodSeconds, now: now)
    }

    /// 是否**超了**「此刻应该用到」的线。
    /// 超了 → 状态栏转橙，提醒「按平均速度本来不该用这么多」。
    ///
    /// 判定用**四舍五入后的显示值**（与用户看到的数字一致）：
    /// 显示成 62/58 就是超限，显示成 62/62 就没超。
    public static func isOverWeeklyLimit(weekly: QuotaWindow?, now: Date = Date()) -> Bool {
        guard let weekly, let limit = weeklyLimitPercent(weekly: weekly, now: now) else { return false }
        return Int(weekly.usedPercent.rounded()) > Int(limit.rounded())
    }

    /// 超限后「停止使用」还要多久，周已用% 才会回落到此刻极限%（两者相等）。
    ///
    /// 推理：停止使用 → 周已用% **冻结**在当前值；极限% 按周期匀速线性上涨
    ///   （d(limit)/dt = 100 / 周期长度 %/秒）
    /// → 追平所需时间 = 差值% ÷ (100 / 周期长度)
    /// 例：62% vs 58%，7 天周期 → 4% × 168h / 100 = 6.72h ≈ 6h43m
    ///
    /// - Returns: 没超限（或取不到周窗口）时返回 nil —— 此时不显示这个时长
    public static func recoveryDuration(weekly: QuotaWindow?, now: Date = Date()) -> TimeInterval? {
        guard let weekly, let limit = weeklyLimitPercent(weekly: weekly, now: now) else { return nil }
        let usedDisplay = Int(weekly.usedPercent.rounded())
        let limitDisplay = Int(limit.rounded())
        guard usedDisplay > limitDisplay else { return nil }
        let gapPercent = Double(usedDisplay - limitDisplay)
        return gapPercent / 100.0 * QuotaWindow.weeklyPeriodSeconds
    }

    /// AGY 主数字右侧的括号内容：**当前周用量 / 此刻的极限**，超限时追加追回时长。
    ///
    /// 形态：
    ///   - 没超限 → `(46/47)`
    ///   - 超限   → `(62/58 (6h43m))` —— 内层括号是「停止使用后多久追回标准线」
    /// 取不到周窗口时返回 nil（不显示括号，退化成纯数字）。
    public static func weeklyParenthetical(weekly: QuotaWindow?, now: Date = Date()) -> String? {
        guard let weekly, let limit = weeklyLimitPercent(weekly: weekly, now: now) else { return nil }
        var text = "(\(Int(weekly.usedPercent.rounded()))/\(Int(limit.rounded())))"
        if let recovery = recoveryDuration(weekly: weekly, now: now) {
            text += " (\(compactDuration(recovery)))"
        }
        return text
    }
}

@MainActor
public final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let appState: AppState
    private var eventMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    private let logger = Logger(subsystem: "app.quotamonitor", category: "MenuBar")

    public init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        setupStatusItem()
        setupPopover()
        setupEventMonitor()
        observeState()
    }

    deinit {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Setup

    private func setupStatusItem() {
        guard let button = statusItem.button else { return }
        // 状态栏图标：使用 SF Symbol 作为模板图，保持与系统状态栏一致的单色风格。
        // 左侧图标提供应用识别入口，右侧 K/M/G 数字保留数据密度。
        if let icon = NSImage(
            systemSymbolName: "chart.bar.fill",
            accessibilityDescription: "QuotaMonitor"
        ) {
            icon.isTemplate = true
            button.image = icon
            button.imagePosition = .imageLeft
        }
        button.toolTip = "QuotaMonitor - 点击查看"
        button.target = self
        button.action = #selector(handleClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        // 立刻渲染一次初始 title（让用户看到 app 已就位 + K M G 占位）
        refreshStatusItemTitle()
    }

    private func setupPopover() {
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 480)
        popover.contentViewController = NSHostingController(
            rootView: PopupView(appState: appState)
        )
    }

    private func setupEventMonitor() {
        // 点击 popover 外部自动关闭
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            guard let self = self else { return }
            if self.popover.isShown {
                self.popover.performClose(nil)
            }
        }
    }

    private func observeState() {
        // 用 Combine 监听 QuotaStore 变化，触发状态栏文本刷新。
        // [关键 v1.0.6] 用 $snapshots 而不是 objectWillChange：
        //   objectWillChange 在 @Published 的 willSet 触发，此时 snapshots 新值尚未写入，
        //   导致状态栏读到上一周期的旧快照、与 popup 显示不一致（状态栏滞后一个刷新周期）。
        //   $snapshots 在 didSet 后 send，读到的是当前快照。
        appState.store.$snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStatusItemTitle()
            }
            .store(in: &cancellables)

        // 监听 SettingsStore 的 3 个阈值属性。
        // 【关键】用 $publisher 而不是 objectWillChange：
        //   objectWillChange 在 willSet 触发，新值还没写入；
        //   $publisher 在 didSet 后 send，新值已稳定。
        // slider 拖动时立即重绘，无 1 帧滞后。
        let s = appState.settings
        Publishers.Merge3(
            s.$warningThreshold.dropFirst().map { _ in () },
            s.$criticalThreshold.dropFirst().map { _ in () },
            s.$dangerThreshold.dropFirst().map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshStatusItemTitle()
        }
        .store(in: &cancellables)
    }

    // MARK: - Actions

    @objc private func handleClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else { return }

        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.becomeKey()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "手动刷新", action: #selector(menuRefresh), keyEquivalent: "r")
        menu.addItem(withTitle: "用量报表...", action: #selector(menuOpenReport), keyEquivalent: "u")
        menu.addItem(withTitle: "设置...", action: #selector(menuOpenSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "导出诊断日志", action: #selector(menuExportDiag), keyEquivalent: "d")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(menuQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil   // 恢复左键 popover
    }

    @objc private func menuRefresh() {
        Task { await appState.refresh() }
    }

    @objc private func menuOpenReport() {
        ReportWindowController.shared.show()
    }

    @objc private func menuOpenSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func menuQuit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func menuExportDiag() {
        // 导出脱敏诊断 JSON 到 ~/Downloads + 剪贴板，并在 Finder 定位文件
        if let url = appState.exportDiagnostics().url {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: - Title Refresh

    private func refreshStatusItemTitle() {
        guard let button = statusItem.button else { return }
        let snapshots = appState.store.snapshots

        // 紧凑格式："K 35 M 60 G 12"
        // 任一平台缺失时显示 "--"
        //
        // 设计：
        //   - 字母 K/M/G 用 .labelColor（dark mode 白 / light mode 黑），永远清晰
        //   - 数字用语义色（绿/黄/橙/红）传达风险等级
        //   - 数字用等宽字体，避免宽度抖动
        //   - 不用 contentTintColor：它会同时染 image 和 title，无法分开控制
        let labelColor = NSColor.labelColor
        let monoFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let monoBoldFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

        let attributed = NSMutableAttributedString()
        attributed.append(NSAttributedString(
            string: "  ",
            attributes: [.foregroundColor: labelColor]
        ))

        // [v1.1.1] 渲染方案（纯逻辑，见 MenuBarTitlePlan）：
        //   - 全绿 → 安静模式：只显示绿色数字，不带 K/M/G/Z 字母
        //   - 非全绿 → 字母 + 数字；红色档数字后附括号倒计时（还有多久重置）
        let plan = MenuBarTitlePlan(
            snapshots: snapshots,
            errors: appState.store.errors,
            warningThreshold: appState.settings.warningThreshold,
            dangerThreshold: appState.settings.dangerThreshold)

        for (i, item) in plan.items.enumerated() {
            let kind = kindOf(item)
            if i > 0 {
                // 分隔符：常规平台两个空格；AGY 用「竖线」把它与左边的常规项切开
                attributed.append(NSAttributedString(
                    string: kind.menuBarSeparator,
                    attributes: [.foregroundColor: labelColor]
                ))
            }
            // 字母 K/M/G/Z（安静模式下省略；AGY 是竖线后的独立读数，也不要字母）
            if !plan.quiet && kind.showsMenuBarLetter {
                let letter = " " + kind.shortName
                attributed.append(NSAttributedString(
                    string: letter,
                    attributes: [.foregroundColor: labelColor, .font: monoBoldFont]
                ))
            }
            // 数字 / "!" / "--"（语义色，等宽字重）
            // [BUG-2026-06-18-01 根因 B] 用 MenuBarSegment.resolve 统一决策：
            // error 优先 → "!" 红色（与 Popup "离线" 红标对齐），不再只看 snapshot
            //   而显示陈旧的旧百分比，杜绝状态栏与 Popup 的成功/失败状态分裂。
            // 【AGY】前面不加空格 —— 竖线右侧紧跟数字（用户指定的版式）
            let lead = kind.showsMenuBarLetter ? " " : ""
            switch item {
            case .failed:
                attributed.append(NSAttributedString(
                    string: "\(lead)\(MenuBarTitlePlan.failureSymbol)",
                    attributes: [.foregroundColor: NSColor.systemRed, .font: monoFont]
                ))
            case .sessionIssue:
                // 会话失效（未登录 / 登录过期）→ 橙色 "↻"
                // 【符号选择】U+27F3 (⟳) 在系统等宽字体里**没有字形**（实测渲染成小糊块），
                //   改用 U+21BB (↻) —— 同一个圆弧箭头造型，字形完好（2026-12-22 字形实测）。
                // 【颜色语义】红色 = 机器故障（等它自己好）；橙色 = 要人去处理（重新登录）。
                attributed.append(NSAttributedString(
                    string: "\(lead)\(MenuBarTitlePlan.sessionIssueSymbol)",
                    attributes: [.foregroundColor: NSColor.systemOrange, .font: monoFont]
                ))
            case .value(let kind, let display, let raw, let isExhausted):
                // 【Antigravity】周用量对比：实际 vs 「此刻应该用到」的极限
                //   状态栏形态 `38 (50/46)` —— 5 小时 38%，周已用 50%，此刻不该超过 46%
                //   超了线 → 主数字和括号一起转橙，一眼看出「用超了」
                //   （极限算法与 Popup 进度条上那条参考线完全一致）
                let isAgy = kind == .agy
                let weekly = isAgy ? snapshots[kind]?.weeklyWindow : nil
                let overLimit = isAgy && MenuBarTitlePlan.isOverWeeklyLimit(weekly: weekly)

                let numberColor: NSColor = overLimit
                    ? .systemOrange
                    : Self.nsColor(for: raw, settings: appState.settings)
                attributed.append(NSAttributedString(
                    string: "\(lead)\(display)",
                    attributes: [.foregroundColor: numberColor, .font: monoFont]
                ))

                if isAgy, let parenthetical = MenuBarTitlePlan.weeklyParenthetical(weekly: weekly) {
                    attributed.append(NSAttributedString(
                        string: " \(parenthetical)",
                        attributes: [
                            .foregroundColor: overLimit ? NSColor.systemOrange : NSColor.systemGreen,
                            .font: monoFont,
                        ]
                    ))
                } else if isExhausted, let resetAt = snapshots[kind]?.primaryWindow?.resetAt {
                    // 其他平台打满 → 附重置倒计时
                    let remain = resetAt.timeIntervalSinceNow
                    if remain > 0 {
                        attributed.append(NSAttributedString(
                            string: " (\(MenuBarTitlePlan.compactDuration(remain)))",
                            attributes: [.foregroundColor: numberColor, .font: monoFont]
                        ))
                    }
                }
            case .placeholder:
                attributed.append(NSAttributedString(
                    string: "\(lead)--",
                    attributes: [.foregroundColor: NSColor.tertiaryLabelColor, .font: monoFont]
                ))
            }
        }
        button.attributedTitle = attributed
        // 状态栏标题进日志：「屏幕上到底显示了啥」有据可查
        // （排查显示问题时不必再靠截图 —— 截图还要屏幕录制权限）
        logger.info("title: \(attributed.string, privacy: .public)")
    }

    /// 取 item 对应的平台
    private func kindOf(_ item: MenuBarTitlePlan.Item) -> ProviderKind {
        switch item {
        case .value(let kind, _, _, _): return kind
        case .failed(let kind): return kind
        case .sessionIssue(let kind): return kind
        case .placeholder(let kind): return kind
        }
    }

    /// 把 SwiftUI SemanticColors 映射到 NSColor。
    /// 用 .systemGreen/.systemYellow 等系统色，让 macOS 在 dark/light 模式下都自动调整亮度。
    /// 阈值从 SettingsStore 读取，用户在设置面板拖动 slider 立即生效。
    /// - Parameters:
    ///   - usedPercent: 平台已用百分比（0-100）
    ///   - settings: SettingsStore（提供 warning/critical/danger 阈值）
    private static func nsColor(for usedPercent: Double, settings: SettingsStore) -> NSColor {
        let warn = settings.warningThreshold
        let crit = settings.criticalThreshold
        let dang = settings.dangerThreshold
        switch usedPercent {
        case ..<warn:       return .systemGreen
        case warn..<crit:   return .systemYellow
        case crit..<dang:   return .systemOrange
        default:            return .systemRed
        }
    }
}

// MARK: - Notification helper (deprecated, kept for future use)

public extension Notification.Name {
    static let quotamonitorStateChanged = Notification.Name("quotamonitor.stateChanged")
}
