//
//  QuotaResetFormatter.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-11.
//  配额重置时间的文案格式化（纯逻辑，可单测）。
//

import Foundation

public enum QuotaResetFormatter {

    /// 「距离重置还有多久」的中文文案
    ///
    /// - 不足 1 小时 → `45 分钟`
    /// - 不足 1 天   → `18 小时`
    /// - ≥ 1 天      → `1 天 02 小时`（小时数补零，视觉更整齐）
    public static func remainingText(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60

        if days > 0 {
            return "\(days) 天 \(String(format: "%02d", hours)) 小时"
        }
        if hours > 0 {
            return "\(hours) 小时"
        }
        return "\(minutes) 分钟"
    }

    /// 绝对时间：`12月13日 00:24`（几月几日几点几分，本地时区）
    public static func absoluteText(date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}
