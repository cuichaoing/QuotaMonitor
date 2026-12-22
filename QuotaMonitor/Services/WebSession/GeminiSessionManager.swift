//
//  GeminiSessionManager.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-10-29.
//  Gemini 网页会话管理：登录窗口（可见）+ 用量抓取（隐藏 WebView）+ 会话状态机。
//
//  与 API Key 型平台的本质差异（选型记录见 scripts/gemini_login_probe.swift）：
//   - 鉴权：Google 账号网页登录，cookie 持久化在 App 专属 WKWebsiteDataStore
//   - 抓取：隐藏 WKWebView 加载 gemini.google.com/usage，等 DOM 渲染出
//     [data-testid="current-usage"] 后提取（数据不在初始 HTML，必须等 JS 渲染完）
//   - UA：必须伪装完整桌面 Safari 串（裸 WKWebView UA 会被 Google 判「不安全浏览器」；
//     Chrome UA 会因缺 window.chrome / client-hints 穿帮 —— 探针实测 2026-10-29）
//   - 限频：内部 5 分钟抓取下限，不跟随三平台的智能节流高频刷 Google
//

import AppKit
import WebKit
import os

/// NetworkingService 注入用协议（测试可换 mock）
public protocol GeminiSessionProviding: Sendable {
    func fetchQuota() async throws -> ProviderQuota
}

@MainActor
public final class GeminiSessionManager: NSObject, ObservableObject {
    public static let shared = GeminiSessionManager()

    // MARK: - 常量

    static let usageURL = URL(string: "https://gemini.google.com/usage")!
    /// 完整桌面 Safari UA（与系统 Safari 同主版本，引擎/TLS 特征自洽）
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.6.2 Safari/605.1.15"
    /// 抓取频率下限（秒）。Google 页面重，别跟着 30s 智能节流打
    static let minFetchInterval: TimeInterval = 300
    /// 等待 usage 页渲染出目标元素的超时（Google SPA 冷启动可能较慢）
    static let renderTimeout: TimeInterval = 45

    // MARK: - 状态

    public enum SessionState: String {
        case notLoggedIn   // 从未登录
        case loggedIn      // 登录有效
        case expired       // 曾登录，现已过期
    }

    @Published public private(set) var sessionState: SessionState {
        didSet { defaults.set(sessionState.rawValue, forKey: Keys.sessionState) }
    }

    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "app.quotamonitor", category: "Gemini")

    /// App 专属持久化 cookie 仓（与 Safari / 其他 App 隔离）。
    /// 【懒加载】init 只碰 UserDefaults，绝不碰 WebKit —— 否则任何测试线程
    /// 经默认参数链触发 shared 构造时，WebKit 主线程断言会异步崩掉整个测试进程
    private lazy var dataStore: WKWebsiteDataStore = .default()
    /// 隐藏抓取 WebView（懒创建，常驻复用，避免每轮重建的冷启动开销）
    private var fetchWebView: WKWebView?
    private var offscreenWindow: NSWindow?
    /// 登录窗口强引用（开着期间保命）。【v1.3.0】窗口**永不释放**，只复用
    private var loginWindow: NSWindow?
    /// 登录窗里的 WebView（复用窗口时用它重新加载目标页）
    private var loginWebView: WKWebView?
    /// 自动关窗去重标志：登录流程会连续触发多次 didFinish（/app → ogs widget → …），
    /// 每次都排一个 Task 关闭窗口会导致「同一窗口被关两次」→ NSWindow 过度释放崩溃
    private var loginAutoCloseScheduled = false
    /// 登录窗的判定任务（**同一时刻只允许一个**）
    ///
    /// 【为什么必须有 · BUG-2026-12-22-03】登录流程会连续触发多次 didFinish
    ///   （/app → accounts.google.com → 落回 gemini.google.com → SPA 内部再跳一次）。
    ///   旧实现每次都 `Task { ... }` 且**先 await 再判**，于是：
    ///     Task A 判定成功 → 关窗（`window.close()` → WebKit 释放页面内部对象）
    ///     Task B 还挂在 `await evaluateJavaScript` 上 → 唤醒时访问已释放内存
    ///     → EXC_BAD_ACCESS @ objc_retain（实测 2026-12-22 14:13:18 崩在主线程）
    /// 现在：**新 didFinish 取消旧任务**，且每个 await 之后都复查
    ///   「任务是否被取消 / 窗口是否还开着 / 这个 WebView 是不是当前登录窗的」。
    private var loginCheckTask: Task<Void, Never>?

    /// Google 会话 cookie 落盘仓（重启后恢复登录用）
    private let cookieVault: GeminiCookieVault
    /// 本进程是否已恢复过落盘 cookie（只恢复一次）
    private var cookiesRestored = false

    /// 抓取节流
    private var lastFetchAt: Date?
    private var cachedQuota: ProviderQuota?
    /// 抓取并发去重（同轮多个调用共享一次页面加载）
    private var inflight: Task<ProviderQuota, Error>?

    private enum Keys {
        static let sessionState = "qm.gemini.sessionState"
    }

    // MARK: - Init

    public init(defaults: UserDefaults = .standard,
                cookieVault: GeminiCookieVault = GeminiCookieVault()) {
        self.defaults = defaults
        self.cookieVault = cookieVault
        let raw = defaults.string(forKey: Keys.sessionState)
        self.sessionState = SessionState(rawValue: raw ?? "") ?? .notLoggedIn
        super.init()
    }

    // MARK: - 登录窗口

    /// 打开可见登录窗口：用户在里面完成 Google 登录（含两步验证），
    /// 落回 gemini.google.com 域即判定会话建立，自动关窗。
    public func openLoginWindow() {
        if let win = loginWindow {
            // 【BUG-2026-11-11-01/02】窗口**复用**而不是重建：
            // 旧实现关闭后把 loginWindow 置 nil，等于 release 一个 AppKit 可能已释放的
            // NSWindow → objc_release 野指针 → EXC_BAD_ACCESS 崩主线程（实测两次）。
            // 现在永不释放窗口，只重新加载目标页（cookie 仍在同一 WKWebsiteDataStore）。
            loginCheckTask?.cancel()
            loginCheckTask = nil
            loginWebView?.load(URLRequest(url: Self.usageURL))
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            loginAutoCloseScheduled = false
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "登录 Google Gemini"
        window.center()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.customUserAgent = Self.userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.contentView?.addSubview(webView)
        window.delegate = self
        self.loginWindow = window
        self.loginWebView = webView

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        loginAutoCloseScheduled = false
        webView.load(URLRequest(url: Self.usageURL))
        logger.info("login window opened")
    }

    /// 退出登录：清空会话数据 + 状态复位
    public func logout() async {
        cookieVault.clear()
        dataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) { [weak self] in
            guard let self else { return }
            self.sessionState = .notLoggedIn
            self.cachedQuota = nil
            self.lastFetchAt = nil
        }
        logger.info("logged out, session data cleared")
    }

    // MARK: - 抓取（NetworkingService 调用入口）

    public func fetchQuota() async throws -> ProviderQuota {
        // 频率下限：5 分钟内直接回缓存（手动刷新也不打 Google）
        if let cached = cachedQuota, let last = lastFetchAt,
           Date().timeIntervalSince(last) < Self.minFetchInterval {
            return cached
        }
        // 并发去重：同轮只有一个页面加载
        if let running = inflight {
            return try await running.value
        }
        let task = Task<ProviderQuota, Error> { [weak self] in
            guard let self else { throw QuotaError.cancelled }
            return try await self.performFetch()
        }
        inflight = task
        defer { inflight = nil }
        return try await task.value
    }

    private func performFetch() async throws -> ProviderQuota {
        guard sessionState != .notLoggedIn else {
            throw QuotaError.sessionMissing(.gemini)
        }

        // 首次抓取前先恢复落盘的 Google 会话 cookie
        // （非沙盒 WKWebView 不落盘 cookie → App 一重启就掉登录，2026-12-22 实测根因）
        await restoreCookiesIfNeeded()

        let webView = ensureFetchWebView()
        webView.load(URLRequest(url: Self.usageURL))

        // 轮询：目标元素出现 / 被踢到 accounts.google.com / 落到登录墙 / 超时
        let deadline = Date().addingTimeInterval(Self.renderTimeout)
        while Date() < deadline {
            try Task.checkCancellation()

            if let url = webView.url, isLoginWall(url) {
                sessionState = .expired
                logger.error("session expired: redirected to accounts.google.com")
                throw QuotaError.sessionExpired(.gemini)
            }

            // 先看「用量元素在不在」——它在就一定是登录态（能出数），
            // 【顺序很重要】放在登录墙判定**之前**，避免已登录时被误判成过期。
            let ready = (try? await evaluateBool(
                webView, script: "!!document.querySelector('[data-testid=\"current-usage\"]')")
            ) ?? false
            if ready {
                let quota = try await extractAndBuild(webView: webView)
                await persistCookies()
                return quota
            }

            // 未登录时 usage 页会被软跳到 /app 登录墙（不跳账号域），提前收手
            //
            // 【关键 · BUG-2026-12-22-01】判据**不能**用「没有认证 cookie」：
            //   cookie 过期后仍留在 cookie jar 里（WebKit 不主动清理），
            //   而且 Google 连未登录访客都发 SID/SSID/HSID → 这条判据恒为 false，
            //   结果白等满 45s 超时 → 报成「响应解析失败」（误导性报错）。
            //   实测：2026-12-22 Gemini 连挂 7 天、177 次全是同一句解析失败，真因是会话过期。
            //
            // 【BUG-2026-12-22-02】也不能只看「URL 在 /app」——加一层**页面证据**
            //   （页面上有独立的「登录」入口才算登录墙），避免登录态被误判成过期。
            if Self.isLoginLanding(url: webView.url), await hasLoginWallMarker(webView) {
                if sessionState == .notLoggedIn {
                    throw QuotaError.sessionMissing(.gemini)
                }
                sessionState = .expired
                throw QuotaError.sessionExpired(.gemini)
            }

            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        // 超时收尾：**先抓页面真实状态再判错**
        // 【为什么要诊断】「Google 改版」与「会话失效但没跳登录墙」原本都落到同一句
        // 「usage 页渲染超时」里，光看错误无法区分（2026-12-22 实测：Gemini 连挂 7 天，
        // 177 次全是同一句话）。这里把 URL / 标题 / 全部 data-testid / 正文片段记进日志，
        // 一次就能看出是页面结构变了、还是停在登录墙、还是压根没加载出来。
        let diag = await captureTimeoutDiagnostics(webView)
        logger.error("render timeout diagnostics: \(diag, privacy: .public)")

        // 超时收尾：区分「会话问题」与「真渲染失败」
        // 未登录时 gemini.google.com/usage 会被 JS 软跳到 /app（登录墙，HTTP 200）。
        // 【BUG-2026-12-22-01】判会话问题时**先看 URL**（跳到 /app 就是登录墙），
        //   再看认证 cookie —— cookie 过期后仍留在 jar 里，不能作为「已登录」的证据。
        // 判会话问题要两条证据之一：
        //   a) 页面停在 /app **且** 页面上有独立的「登录」入口（真的登出墙）
        //   b) 完全没有 Google 认证 cookie（从没登过 / cookie 被清）
        // 单纯「URL 在 /app」不足以定罪 —— 已登录用户也可能被 Google 甩到 /app，
        // 那种情况属于页面改版/跳转异常，应报解析失败而不是让用户白重登一次。
        let landedOnLoginWall = Self.isLoginLanding(url: webView.url)
        let loginWallMarker = await hasLoginWallMarker(webView)
        let stillHasAuthCookie = await hasGoogleAuthCookies()
        if (landedOnLoginWall && loginWallMarker) || !stillHasAuthCookie {
            if sessionState == .notLoggedIn {
                throw QuotaError.sessionMissing(.gemini)
            }
            sessionState = .expired
            throw QuotaError.sessionExpired(.gemini)
        }
        throw QuotaError.decodingFailed(.gemini, underlying: "usage 页渲染超时（\(Self.renderTimeout)s）")
    }

    /// 渲染超时时的**页面快照**（纯诊断，不参与判定）
    ///
    /// 采集内容：
    ///   - 最终 URL（页面被软跳到哪了）
    ///   - document.title
    ///   - 页面上全部 `data-testid`（去重，最多 30 个）→ 改版后能直接看到新选择器名
    ///   - body 正文前 400 字（登录提示 / 「使用情况」/ 空骨架都能看出来）
    ///
    /// 【隐私】正文里可能出现登录邮箱 → 输出前脱敏。
    private func captureTimeoutDiagnostics(_ webView: WKWebView) async -> String {
        let url = webView.url?.absoluteString ?? "(nil)"
        let script = """
        (function(){
          try {
            var ids = [];
            var els = document.querySelectorAll('[data-testid]');
            for (var i = 0; i < els.length && ids.length < 30; i++) {
              var v = els[i].getAttribute('data-testid');
              if (v && ids.indexOf(v) === -1) ids.push(v);
            }
            var txt = (document.body && document.body.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 400);
            return JSON.stringify({title: document.title, ids: ids, text: txt});
          } catch (e) {
            return JSON.stringify({error: String(e)});
          }
        })()
        """
        guard let json = try? await evaluateString(webView, script: script),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "url=\(url) | diag-extract-failed"
        }
        let title = obj["title"] as? String ?? ""
        let ids = (obj["ids"] as? [String] ?? []).joined(separator: ",")
        let text = Self.redactEmails(obj["text"] as? String ?? "")
        return "url=\(url) | title=\(title) | testids=[\(ids)] | text=\(text)"
    }

    /// 日志脱敏：把邮箱换成 ***（usage 页正文一般没有，但登录墙会显示账号）
    private static func redactEmails(_ text: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}") else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.stringByReplacingMatches(in: text, range: range, withTemplate: "***@***")
    }

    /// 页面上是否出现「登录」入口（真正的登出墙标志）
    ///
    /// 【判据来源】2026-12-22 DOM 探针实测登出态 `gemini.google.com/app`：
    ///   侧边栏与页脚有**多个 `<a>` 的 innerText 恰好等于「登录」**，
    ///   另有一个 `<a aria-label="登录">`；登录成功后这些入口消失（换成账号菜单）。
    ///
    /// 【为什么不能用 cookie 判】Google 连**未登录访客**都会发 SID/SSID/HSID/APISID
    ///   （匿名会话，实测有效期到 2028 年）→ 「有没有认证 cookie」恒为 true，
    ///   既不能证明已登录，也不能证明已掉登录。
    ///   实测因此让登录窗在用户动手前 1.1 秒自己关掉（BUG-2026-12-22-02）。
    ///
    /// 【为什么不用整页正文包含「登录」】登录后的账号下拉里可能出现「登录其他账号」，
    ///   宽松包含会误判；只认「文本/aria-label **恰好**等于登录」的独立元素。
    private func hasLoginWallMarker(_ webView: WKWebView) async -> Bool {
        let labels = await loginWallLabels(webView)
        return Self.looksLikeLoginWall(labels: labels)
    }

    /// 采集登录页状态（用量元素 + 登录入口，一次 JS 拿全）
    private func loginPageState(_ webView: WKWebView) async -> LoginPageState {
        let script = """
        (function(){
          try {
            var keys = ['登录','Sign in','Log in','登录 Google','Sign in with Google'];
            var marker = false;
            var els = document.querySelectorAll('a,button,[role="button"]');
            for (var i = 0; i < els.length; i++) {
              var t = (els[i].innerText || '').trim();
              var aria = (els[i].getAttribute('aria-label') || '').trim();
              for (var k = 0; k < keys.length; k++) {
                if (t === keys[k] || aria === keys[k]) { marker = true; break; }
              }
              if (marker) break;
            }
            var usage = !!document.querySelector('[data-testid="current-usage"]');
            return JSON.stringify({usage: usage, marker: marker});
          } catch (e) { return '{\"usage\":false,\"marker\":false}'; }
        })()
        """
        guard let json = try? await evaluateString(webView, script: script),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LoginPageState(hasUsageElement: false, hasLoginMarker: false)
        }
        return LoginPageState(
            hasUsageElement: obj["usage"] as? Bool ?? false,
            hasLoginMarker: obj["marker"] as? Bool ?? false)
    }

    /// 采集页面上所有可点元素的「文本 / aria-label」（供登录墙判定用）
    private func loginWallLabels(_ webView: WKWebView) async -> [String] {
        let script = """
        (function(){
          try {
            var out = [];
            var els = document.querySelectorAll('a,button,[role="button"]');
            for (var i = 0; i < els.length; i++) {
              var t = (els[i].innerText || '').trim().replace(/\\s+/g, ' ');
              var aria = (els[i].getAttribute('aria-label') || '').trim();
              if (t && t.length <= 40) out.push(t);
              if (aria && aria.length <= 40) out.push(aria);
            }
            return JSON.stringify(out);
          } catch (e) { return '[]'; }
        })()
        """
        guard let json = try? await evaluateString(webView, script: script),
              let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }
        return arr
    }

    /// 登录页的状态快照（纯数据，可单测）
    ///
    /// 两个信号合起来才敢下结论：
    ///   - `hasUsageElement`：页面上有 `[data-testid="current-usage"]` → **一定登录态**
    ///   - `hasLoginMarker`：页面上有独立的「登录」入口 → **登出墙**
    /// 两个都没有 → 页面还在渲染 / 结构变了 → **不下结论**（继续等）
    struct LoginPageState: Equatable {
        let hasUsageElement: Bool
        let hasLoginMarker: Bool

        /// 能明确判定「已登录」
        var isSignedIn: Bool { hasUsageElement && !hasLoginMarker }
        /// 能明确判定「未登录」
        var isSignedOut: Bool { hasLoginMarker && !hasUsageElement }
        /// 是否已经能下结论（两者恰好一个成立）
        var isConclusive: Bool { hasUsageElement != hasLoginMarker }
    }

    /// 登录墙判定（纯函数，可单测）
    ///
    /// 只认「文本 / aria-label **恰好**等于登录」的独立元素：
    ///  - 登出态 `gemini.google.com/app` 侧边栏/页脚有多个这样的 `<a>`（2026-12-22 DOM 探针实测）
    ///  - 登录后它们消失（换成账号菜单）
    ///  - 宽松的「整页包含登录」会误判（登录后的账号下拉里可能有「登录其他账号」）
    nonisolated static func looksLikeLoginWall(labels: [String]) -> Bool {
        let keys: Set<String> = ["登录", "Sign in", "Log in", "登录 Google", "Sign in with Google"]
        return labels.contains { keys.contains($0) }
    }

    /// 渲染完成后从 DOM 提取并组装统一配额模型
    private func extractAndBuild(webView: WKWebView) async throws -> ProviderQuota {
        // 只取两个 <li> 块的 outerHTML，缩小解析面 + 不落整页敏感内容
        let script = """
        (function(){
          function grab(id){
            var el = document.querySelector('[data-testid="'+id+'"]');
            return el ? el.outerHTML : null;
          }
          return JSON.stringify({
            current: grab('current-usage'),
            weekly: grab('weekly-usage'),
            url: location.href
          });
        })()
        """
        guard let json = try await evaluateString(webView, script: script),
              let data = json.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaError.decodingFailed(.gemini, underlying: "DOM 提取脚本失败")
        }
        let currentHTML = obj["current"] as? String
        let weeklyHTML = obj["weekly"] as? String
        let finalURL = obj["url"] as? String ?? ""

        let current = GeminiUsageParser.parse(html: currentHTML ?? "")
        let weekly = GeminiUsageParser.parse(html: weeklyHTML ?? "")

        guard let currentPct = current.currentUsedPercent else {
            // 页面渲染了但拿不到数字：可能 Google 改版 / 账号无订阅
            throw QuotaError.decodingFailed(
                .gemini,
                underlying: "未能从 current-usage 块提取百分比（可能页面改版或账号无订阅）")
        }

        let now = Date()
        let primary = QuotaWindow(
            total: 100,
            used: currentPct,
            resetAt: current.currentResetText.flatMap { GeminiUsageParser.parseResetTime($0, now: now) } ?? now,
            displayName: "当前")
        let weeklyWindow = weekly.weeklyUsedPercent.map { pct in
            QuotaWindow(
                total: 100,
                used: pct,
                resetAt: weekly.weeklyResetText.flatMap { GeminiUsageParser.parseResetTime($0, now: now) } ?? now,
                displayName: "7d")
        }

        let quota = ProviderQuota(
            provider: .gemini,
            capturedAt: now,
            primaryWindow: primary,
            weeklyWindow: weeklyWindow,
            raw: [
                "currentUsedPercent": currentPct,
                "currentResetText": current.currentResetText ?? NSNull(),
                "weeklyUsedPercent": weekly.weeklyUsedPercent ?? NSNull(),
                "weeklyResetText": weekly.weeklyResetText ?? NSNull(),
                "finalURL": finalURL,
            ])

        sessionState = .loggedIn   // 抓取成功即自证会话有效
        cachedQuota = quota
        lastFetchAt = now
        // 抓完立刻卸载页面：Gemini 页面渲染后 WebContent 进程常驻 ~300MB，
        // 换 about:blank 释放 DOM/资源，等下一轮（5 分钟后）再重新加载
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        logger.info("fetched: current=\(currentPct, privacy: .public)% weekly=\(weekly.weeklyUsedPercent ?? -1, privacy: .public)%")
        return quota
    }

    // MARK: - 私有工具

    /// 隐藏 WebView：挂在**屏幕内**的 1x1 窗口上。
    ///
    /// [BUG-2026-11-11-05] 原实现挂在 (-2000,-2000) 的离屏窗口上，
    /// 但 **macOS 不合成屏幕外窗口 → WebKit 可能不渲染 SPA**：
    /// 实测千帆控制台同一页面 innerText 在离屏时只有 165 字符（骨架），
    /// 放屏幕内则是 1541 字符、能完整读到内容。Gemini 同样存在此风险，一并加固。
    /// 窗口：屏幕右下角、1x1 像素、alpha 0.02、orderBack 不激活、不吃鼠标事件 —— 用户无感。
    /// 注入脚本：屏蔽页面里的密码输入框。
    /// [BUG-2026-11-12-01 根治] WebKit 密码自动填充 → 钥匙串授权框（app-modal）→ MainActor 挂起
    /// → refresh 永不执行。Google 登录页必有 password input，必须屏蔽。
    private static let suppressPasswordInputs = """
    (function(){
      function scrub(){
        try {
          document.querySelectorAll('input[type="password"]').forEach(function(el){
            el.setAttribute('type', 'text');
            el.removeAttribute('autocomplete');
            el.setAttribute('data-quotamonitor-noautofill', '1');
          });
        } catch(e) {}
      }
      scrub();
      document.addEventListener('DOMContentLoaded', scrub);
      new MutationObserver(function(){ scrub(); }).observe(document.documentElement || document, {childList:true, subtree:true});
    })();
    """

    private func ensureFetchWebView() -> WKWebView {
        if let existing = fetchWebView { return existing }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.userContentController.addUserScript(
            WKUserScript(source: Self.suppressPasswordInputs, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360), configuration: config)
        webView.customUserAgent = Self.userAgent

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 窗口保持**完整尺寸**（contentView 会裁剪子视图 —— 窗口只有 2x2 时 webView 被裁到 2x2 就不渲染了），
        // 只把**位置**挪到屏幕右缘之外，屏幕内仅露出 2px 窄条
        let window = NSWindow(
            contentRect: NSRect(x: screen.maxX - 2, y: screen.minY, width: 480, height: 360),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.alphaValue = 0.02
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        offscreenWindow = window

        fetchWebView = webView
        return webView
    }

    /// 登录墙判定：usage 请求被弹回 Google 账号域 = 会话失效
    private func isLoginWall(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return host.hasSuffix("accounts.google.com")
    }

    /// 被动登录墙判定：未登录时 /usage 被 JS 软跳到 /app（HTTP 200，不跳账号域）
    /// 页面是否停在「未登录的聊天首页」= 登录墙。
    ///
    /// usage 页在登录状态下永远不会落到 /app → 「跳到 /app」本身就是登录墙的**充分条件**。
    /// 【不要】在这里加「没有认证 cookie」条件 —— cookie 过期后仍留在 cookie jar 里，
    /// 会把会话失效误判成渲染失败（见 BUG-2026-12-22-01）。
    nonisolated static func isLoginLanding(url: URL?) -> Bool {
        guard let url else { return false }
        return url.path.hasPrefix("/app")
    }

    /// 认证 cookie 判据（SID/SSID/HSID/SAPISID 等 HttpOnly，JS 读不到，只能从 cookie store 读）。
    /// 这是「是否已登录」的唯一可靠信号 —— 登录墙页面本身也在 gemini.google.com 域上，
    /// 用域名单判定会误报登录成功。
    private func hasGoogleAuthCookies() async -> Bool {
        let cookies = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            dataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        let authNames: Set<String> = ["SID", "SSID", "HSID", "APISID", "SAPISID", "ACCOUNT_CHOOSER"]
        return cookies.contains { cookie in
            authNames.contains(cookie.name) && cookie.domain.contains("google.com")
        }
    }

    /// 把 WebKit 里的 google cookie 导出落盘（下次启动恢复）
    ///
    /// 【为什么】macOS 非沙盒 app 的 WKWebView **不持久化 cookie**
    /// （`~/Library/WebKit/app.quotamonitor/WebsiteData/Default/Cookies` 恒 0 字节）
    /// → App 一重启就掉 Google 登录 → Gemini 长期显示「登录过期」。
    /// 实测：2026-12-16 重启后 Gemini 再没成功过，其余 5 个平台全部正常。
    private func persistCookies() async {
        let cookies = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            dataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        cookieVault.save(cookies)
        logger.info("persisted google cookies to vault")
    }

    /// 启动后首次抓取前，把落盘的会话 cookie 灌回 WebKit
    ///
    /// 只恢复**未过期**的 cookie；恢复后仍由服务器判定会话是否有效，
    /// 失效了会走「登录过期」分支（不会误报解析失败）。
    private func restoreCookiesIfNeeded() async {
        guard !cookiesRestored else { return }
        cookiesRestored = true
        let cookies = cookieVault.load()
        guard !cookies.isEmpty else {
            logger.info("no persisted google cookies — need login")
            return
        }
        for cookie in cookies {
            await dataStore.httpCookieStore.setCookie(cookie)
        }
        logger.info("restored \(cookies.count) google cookies from vault")
    }

    @discardableResult
    private func evaluateJS(_ webView: WKWebView, script: String) async throws -> AnyObject? {
        try await withCheckedThrowingContinuation { cont in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: result as AnyObject?)
                }
            }
        }
    }

    private func evaluateString(_ webView: WKWebView, script: String) async throws -> String? {
        try await evaluateJS(webView, script: script) as? String
    }

    private func evaluateBool(_ webView: WKWebView, script: String) async throws -> Bool {
        (try await evaluateJS(webView, script: script)) as? Bool ?? false
    }
}

// MARK: - WKNavigationDelegate（登录窗口）

extension GeminiSessionManager: WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {

    /// 登录流程落回 gemini.google.com 域后，校验认证 cookie 判定会话建立
    /// （只给登录窗口的 webview 设了 navigationDelegate，隐藏抓取 webview 不会进来）
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        guard let host = url.host, host.hasSuffix("gemini.google.com") else { return }
        // 登录墙页面也在 gemini.google.com 域上，必须用认证 cookie 复核，不能只看域名
        guard !(url.path.contains("signin")) else { return }
        // 【BUG-2026-12-22-03】新导航取消旧判定任务 —— 保证同一时刻只有一个 Task
        //   在操作这个 WebView。旧实现每次 didFinish 都排一个独立 Task，任一 Task
        //   关窗后其它 Task 仍挂在 evaluateJavaScript 上 → 唤醒时访问已释放内存
        //   → EXC_BAD_ACCESS @ objc_retain（实测 2026-12-22 14:13:18 主线程崩溃）。
        loginCheckTask?.cancel()
        loginCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }

            /// 每个 await 之后都要复查：任务没被取消 / 窗口还开着 / 还是当前登录窗的 WebView
            let stillAlive: () -> Bool = { [weak self] in
                guard let self else { return false }
                return !Task.isCancelled
                    && self.loginWindow?.isVisible == true
                    && self.loginWebView === webView
            }

            // 等 SPA 渲染 —— 页面刚 didFinish 时 DOM 可能还是空的
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard stillAlive() else { return }

                let state = await self.loginPageState(webView)
                guard stillAlive() else { return }

                // 已登录：有用量块且没有「登录」入口
                if state.isSignedIn {
                    guard await self.hasGoogleAuthCookies() else {
                        self.logger.info("signed-in UI but no auth cookie — wait for next navigation")
                        return
                    }
                    guard stillAlive() else { return }
                    // 多次 didFinish 只关一次窗
                    guard !self.loginAutoCloseScheduled else { return }
                    self.loginAutoCloseScheduled = true
                    self.sessionState = .loggedIn
                    self.logger.info("login page shows signed-in UI — session established")
                    await self.persistCookies()
                    guard stillAlive() else { return }
                    // 登录完立刻抓一次，用户不用干等下一轮刷新（最多 60s）才看到数字
                    await AppState.shared.refresh()

                    // 稍等片刻让用户看到登录成功，再自动关窗
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard stillAlive() else { return }
                    guard let window = self.loginWindow, window.isVisible else { return }
                    // 先停加载：关窗时 WebKit 仍在导航会踩 AppKit 窗口释放时序
                    webView.stopLoading()
                    window.close()
                    return
                }

                // 未登录：页面上有独立的「登录」入口 → 保持窗口打开等用户操作
                if state.isSignedOut {
                    self.logger.info("login marker present — still signed out, keep window open")
                    return
                }

                // 两个信号都没有 → 页面还在渲染 / 结构变了 → 再等一轮
                self.logger.info("login page state inconclusive — retrying")
            }
            self.logger.info("login page state never became conclusive — give up for this navigation")
        }
    }

    /// target=_blank / window.open 落回同一 webview（Google 登录流程会用到）
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    /// 窗口关闭后释放强引用。
    /// 【关键】不能在这里直接置 nil：窗口关闭动画尚未结束，NSWindow 被提前释放
    /// 会踩 AppKit 窗口释放时序（实测 v1.1.0 首启崩溃：
    /// -[_NSWindowTransformAnimation dealloc] → objc_release 过度释放）。
    /// 延迟到下一个 runloop 之后再释放，动画已收尾。
    public func windowWillClose(_ notification: Notification) {
        // 窗口没了 → 挂起的判定任务没必要继续（它醒来后也会因 stillAlive() 失败而退出）
        loginCheckTask?.cancel()
        loginCheckTask = nil
        // 【关键 · BUG-2026-11-11-01/02】这里**绝不释放窗口**：
        // 实测两次 EXC_BAD_ACCESS @ objc_release —— 崩在延迟闭包执行 `self.loginWindow = nil`
        // 时，release 的是 AppKit 可能已释放的 NSWindow（野指针）。
        // 改为：窗口保持存活，下次 openLoginWindow 复用（重新 load 目标页）。
        loginAutoCloseScheduled = false
    }
}

// MARK: - NetworkingService 注入

extension GeminiSessionManager: GeminiSessionProviding {}
