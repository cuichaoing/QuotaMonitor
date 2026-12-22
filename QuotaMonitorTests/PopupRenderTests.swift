//
//  PopupRenderTests.swift
//  QuotaMonitorTests
//
//  开发用：把 Popup 的平台卡片离线渲染成 PNG，自查排版（尤其周窗口那行
//  新增的「剩余时长 + 绝对时间」放不放得下）。
//
//  产物：/tmp/quota_popup_card.png
//

import XCTest
import SwiftUI
import AppKit
@testable import QuotaMonitor

final class QuotaResetFormatterTests: XCTestCase {

    func testRemainingText_lessThanOneHour() {
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 45 * 60), "45 分钟")
    }

    func testRemainingText_lessThanOneDay() {
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 18 * 3600), "18 小时")
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 5 * 3600), "5 小时")
    }

    func testRemainingText_daysAndHours() {
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 26 * 3600), "1 天 02 小时")
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 42 * 3600), "1 天 18 小时")
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: 50 * 3600), "2 天 02 小时")
    }

    func testRemainingText_expired_clampsToZero() {
        XCTAssertEqual(QuotaResetFormatter.remainingText(seconds: -100), "0 分钟")
    }

    func testAbsoluteText_formatsMonthDayHourMinute() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 0, minute: 24))!
        XCTAssertEqual(QuotaResetFormatter.absoluteText(date: date), "12月13日 00:24")
    }
}

@MainActor
final class PopupRenderTests: XCTestCase {

    /// 渲染 AGY 卡片（5h 倒计时 + 7d 行 + 新的周重置信息）
    func testRenderAgyCardPreviewPNG() throws {
        let now = Date()
        let quota = ProviderQuota(
            provider: .agy,
            capturedAt: now,
            primaryWindow: QuotaWindow(
                total: 100, used: 49,
                resetAt: now.addingTimeInterval(3 * 3600), displayName: "5h"),
            weeklyWindow: QuotaWindow(
                total: 100, used: 41,
                resetAt: now.addingTimeInterval(42 * 3600), displayName: "7d")
        )

        let card = ProviderCardView(kind: .agy, quota: quota, error: nil)
            .padding(Spacing.sm)
            .frame(width: 320)
            .background(Color(NSColor.windowBackgroundColor))

        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage, "ImageRenderer 渲染失败")
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let out = URL(fileURLWithPath: "/tmp/quota_popup_card.png")
        try png.write(to: out)
        print("✅ Popup 卡片预览已渲染：\(out.path)")
    }

    /// 渲染「Gemini 登录过期」态：应显示「登录过期」徽标 + 「重新登录 Google」按钮
    /// （BUG-2026-12-22-01 的落地验收：会话失效不再显示成「解析」，且能一键重登）
    func testRenderGeminiSessionExpiredCardPreviewPNG() throws {
        let card = ProviderCardView(kind: .gemini, quota: nil, error: .sessionExpired(.gemini))
            .padding(Spacing.sm)
            .frame(width: 320)
            .background(Color(NSColor.windowBackgroundColor))

        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage, "ImageRenderer 渲染失败")
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let out = URL(fileURLWithPath: "/tmp/quota_popup_gemini_expired.png")
        try png.write(to: out)
        print("✅ Gemini 登录过期卡片预览已渲染：\(out.path)")
    }
}
