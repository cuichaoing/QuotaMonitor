//
//  ReportWindowController.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-10.
//  用量报表窗口的宿主（NSWindow + NSHostingView）。
//
//  【为什么不用 SwiftUI 的 WindowGroup】
//  本 app 是 LSUIElement 菜单栏应用，AppDelegate 手动管理窗口。
//  这里沿用 SettingsWindowController 的做法（单例 + 复用窗口）。
//
//  【注意】窗口必须**强引用**持有：NSWindow 被释放后再用会触发野指针
//  （项目里在 BaiduSessionManager / MenuBarController 都踩过 EXC_BAD_ACCESS）。
//

import AppKit
import SwiftUI

@MainActor
public final class ReportWindowController {
    public static let shared = ReportWindowController()

    private var window: NSWindow?

    private init() {}

    public func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "QuotaMonitor 用量报表"
        window.contentViewController = NSHostingController(rootView: ReportView())
        window.setContentSize(NSSize(width: 860, height: 720))
        window.minSize = NSSize(width: 700, height: 520)
        window.center()
        window.isReleasedWhenClosed = false

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
