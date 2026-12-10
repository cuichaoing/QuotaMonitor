//
//  ReportRenderTests.swift
//  QuotaMonitorTests
//
//  开发用：把报表用 ImageRenderer 离线渲染成 PNG，便于在真实数据积累之前
//  自查布局/配色/坐标轴是否合理（不必等几天攒数据）。
//
//  产物：/tmp/quota_report_preview.png
//

import XCTest
import SwiftUI
import AppKit
@testable import QuotaMonitor

@MainActor
final class ReportRenderTests: XCTestCase {

    /// 合成 30 天的多平台用量（模拟真实使用节奏）
    private func syntheticSamples(days: Int = 30) -> [UsageSample] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let providers: [(ProviderKind, Double)] = [
            (.kimi, 18), (.minimax, 42), (.gemini, 12), (.glm, 8), (.volcengine, 25), (.agy, 55),
        ]
        var samples: [UsageSample] = []
        let today = cal.startOfDay(for: Date())

        for dayOffset in stride(from: days - 1, through: 0, by: -1) {
            let day = cal.date(byAdding: .day, value: -dayOffset, to: today)!
            for (index, entry) in providers.enumerated() {
                let (provider, peak) = entry
                // 每 6 个采样点一个小周期，模拟一天里几轮「涨 → 窗口重置 → 再涨」
                for cycle in 0..<3 {
                    let cycleStart = day.addingTimeInterval(Double(cycle) * 6 * 3600)
                    let resetEpoch = cycleStart.timeIntervalSince1970
                    for step in 0..<6 {
                        let t = cycleStart.addingTimeInterval(Double(step) * 3600)
                        let jitter = Double((dayOffset * 7 + index * 13 + cycle * 3 + step) % 9)
                        let pct = min(100, peak * (Double(step + 1) / 6.0) + jitter)
                        samples.append(UsageSample(
                            timestamp: t,
                            provider: provider,
                            usedPercent: pct,
                            weeklyUsedPercent: pct * 0.8,
                            resetEpoch: resetEpoch,
                            absoluteUsed: nil,
                            absoluteTotal: nil
                        ))
                    }
                }
            }
        }
        return samples
    }

    func testRenderReportPreviewPNG() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        let samples = syntheticSamples()
        let buckets = UsageAggregator.buckets(
            for: samples.filter { $0.provider == .minimax }, granularity: .day, calendar: cal)
        let shares = UsageAggregator.shareBuckets(for: samples, granularity: .day, calendar: cal)

        XCTAssertFalse(buckets.isEmpty, "合成数据应能聚合出柱状图数据")
        XCTAssertFalse(shares.isEmpty, "合成数据应能聚合出占比数据")

        let content = ReportContent(
            granularity: .constant(.day),
            selectedProvider: .constant(.minimax),
            buckets: buckets,
            shareBuckets: shares,
            isLoading: false,
            sampleCount: samples.count,
            earliestSample: samples.first?.timestamp,
            onReload: {}
        )
        .frame(width: 860, height: 720)
        .background(Color(NSColor.windowBackgroundColor))

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage, "ImageRenderer 渲染失败")
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let out = URL(fileURLWithPath: "/tmp/quota_report_preview.png")
        try png.write(to: out)
        print("✅ 报表预览已渲染：\(out.path)")
    }
}
