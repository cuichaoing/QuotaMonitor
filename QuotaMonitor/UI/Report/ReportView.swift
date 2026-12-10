//
//  ReportView.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-12-10.
//  用量报表窗口：两张图
//    1. 单平台使用情况（柱形图，可切平台 / 时间粒度）
//    2. 各平台占比汇总（堆叠面积图，Y 轴 0~100%）
//
//  【口径说明（重要）】
//  各平台的 API 只给**当前配额水位**（已用百分比），没有历史查询接口，
//  也没有统一的绝对量（Kimi 给 token、MiniMax 给次数、GLM/Gemini/AGY 只有百分比）。
//  所以 Y 轴统一用**配额百分点**：
//    - 消耗量 = 该时间段内水位上涨的总量（窗口重置会分段结算，见 UsageConsumption）
//    - 占比   = 各平台在该桶内消耗量之和归一化
//

import SwiftUI
import Charts

public struct ReportView: View {
    /// 时间粒度
    @State private var granularity: UsageGranularity = .day
    /// 图1 选中的平台
    @State private var selectedProvider: ProviderKind = .kimi
    /// 图1 数据
    @State private var buckets: [UsageBucket] = []
    /// 图2 数据
    @State private var shareBuckets: [ShareBucket] = []
    /// 正在加载
    @State private var isLoading = false
    /// 库里的采样总数（提示"从哪天开始有数据"）
    @State private var sampleCount = 0
    /// 数据覆盖的最早日期（提示用）
    @State private var earliestSample: Date?

    public init() {}

    public var body: some View {
        ReportContent(
            granularity: $granularity,
            selectedProvider: $selectedProvider,
            buckets: buckets,
            shareBuckets: shareBuckets,
            isLoading: isLoading,
            sampleCount: sampleCount,
            earliestSample: earliestSample,
            onReload: { Task { await load() } }
        )
        .padding(Spacing.md)
        .frame(width: 860, height: 720)
        .task { await load() }
    }

    // MARK: - 加载

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        let store = UsageHistoryStore.shared
        let samples = await store.samples(since: rangeStart)
        sampleCount = await store.sampleCount()
        earliestSample = samples.first?.timestamp

        buckets = UsageAggregator.buckets(
            for: samples.filter { $0.provider == selectedProvider },
            granularity: granularity
        )
        shareBuckets = UsageAggregator.shareBuckets(for: samples, granularity: granularity)
    }

    /// 按粒度决定回看多久
    private var rangeStart: Date {
        let days: Double = switch granularity {
        case .hour:  2
        case .day:   90
        case .week:  400
        case .month: 1200
        case .year:  4000
        }
        return Date().addingTimeInterval(-days * 86400)
    }
}

/// 报表的**纯展示层**（不含数据加载）。
///
/// 拆出来是为了：
///   - 能用 ImageRenderer 离线渲染成图做自查（不用等真实数据积累）
///   - 展示逻辑与 IO 解耦，未来可单测
public struct ReportContent: View {
    @Binding var granularity: UsageGranularity
    @Binding var selectedProvider: ProviderKind
    let buckets: [UsageBucket]
    let shareBuckets: [ShareBucket]
    let isLoading: Bool
    let sampleCount: Int
    let earliestSample: Date?
    let onReload: () -> Void

    public init(
        granularity: Binding<UsageGranularity>,
        selectedProvider: Binding<ProviderKind>,
        buckets: [UsageBucket],
        shareBuckets: [ShareBucket],
        isLoading: Bool,
        sampleCount: Int,
        earliestSample: Date?,
        onReload: @escaping () -> Void
    ) {
        self._granularity = granularity
        self._selectedProvider = selectedProvider
        self.buckets = buckets
        self.shareBuckets = shareBuckets
        self.isLoading = isLoading
        self.sampleCount = sampleCount
        self.earliestSample = earliestSample
        self.onReload = onReload
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            header
            granularityPicker

            singleModelSection
            shareSection

            if sampleCount == 0 {
                emptyHint
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack {
            Text("用量报表")
                .font(Typography.title)
            Spacer()
            if isLoading {
                ProgressView().controlSize(.small).scaleEffect(0.6)
            } else {
                Button {
                    onReload()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("重新读取")
            }
        }
    }

    private var granularityPicker: some View {
        HStack(spacing: Spacing.xs) {
            Text("时间粒度")
                .font(Typography.caption)
                .foregroundColor(SemanticColors.secondary)
            // 【为什么不用 segmented Picker】它在离屏渲染（ImageRenderer）里画不出来，
            // 且样式不可控。改用自定义按钮组：外观统一、点击区明确。
            HStack(spacing: 4) {
                ForEach(UsageGranularity.allCases) { g in
                    Button {
                        granularity = g
                    } label: {
                        Text(g.displayName)
                            .font(Typography.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(granularity == g
                                          ? Color.accentColor.opacity(0.18)
                                          : Color.secondary.opacity(0.08))
                            )
                            .foregroundColor(granularity == g ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .onChange(of: granularity) { _ in onReload() }

            if let earliestSample {
                Text("数据自 \(earliestSample, format: .dateTime.year().month().day()) 起")
                    .font(Typography.caption)
                    .foregroundColor(SemanticColors.secondary)
            }
        }
    }

    // MARK: - 图1：单平台使用情况

    private var singleModelSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                Text("单平台使用情况")
                    .font(.headline)
                Picker("", selection: $selectedProvider) {
                    ForEach(ProviderKind.allCases.sorted { $0.sortOrder < $1.sortOrder }, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
                .onChange(of: selectedProvider) { _ in onReload() }
                Spacer()
                Text("Y 轴：消耗量（配额百分点）")
                    .font(Typography.caption)
                    .foregroundColor(SemanticColors.secondary)
            }

            if buckets.isEmpty {
                placeholder("该平台暂无数据")
            } else {
                Chart(buckets) { bucket in
                    BarMark(
                        x: .value("时间", bucket.start, unit: xUnit),
                        y: .value("消耗量", bucket.consumption)
                    )
                    .foregroundStyle(selectedProvider.chartColor)
                    .cornerRadius(2)
                }
                .chartYAxisLabel("消耗量")
                .chartYAxis { AxisMarks(position: .leading) }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: xAxisFormat)
                    }
                }
                .chartYScale(domain: 0...maxY)
                .frame(height: 220)
            }
        }
        .padding(Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.controlBackgroundColor))
        )
    }

    // MARK: - 图2：占比汇总

    private var shareSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                Text("平台占比汇总")
                    .font(.headline)
                Spacer()
                Text("Y 轴：占比 0~100%")
                    .font(Typography.caption)
                    .foregroundColor(SemanticColors.secondary)
            }

            if shareBuckets.isEmpty {
                placeholder("暂无数据")
            } else {
                Chart(shareBuckets) { bucket in
                    ForEach(bucket.items) { item in
                        AreaMark(
                            x: .value("时间", bucket.start, unit: xUnit),
                            y: .value("占比", item.ratio * 100)
                        )
                        .foregroundStyle(by: .value("平台", item.provider.displayName))
                        .interpolationMethod(.monotone)
                    }
                }
                .chartForegroundStyleScale(
                    domain: ProviderKind.allCases.map(\.displayName),
                    range: ProviderKind.allCases.sorted { $0.sortOrder < $1.sortOrder }.map(\.chartColor)
                )
                .chartYScale(domain: 0...100)
                .chartYAxisLabel("占比 %")
                .chartYAxis { AxisMarks(position: .leading) }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: xAxisFormat)
                    }
                }
                .frame(height: 220)
            }
        }
        .padding(Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.controlBackgroundColor))
        )
    }

    private var emptyHint: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Label("还没有历史数据", systemImage: "tray")
                .font(.subheadline.weight(.medium))
                .foregroundColor(SemanticColors.warning)
            Text("用量历史从本版本开始积累（各平台 API 只提供当前配额，没有历史可回填）。App 每轮刷新会采样一次，越用越久图表越完整。")
                .font(Typography.caption)
                .foregroundColor(SemanticColors.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.1))
        )
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(Typography.caption)
            .foregroundColor(SemanticColors.secondary)
            .frame(maxWidth: .infinity, minHeight: 220)
    }

    // MARK: - 坐标轴细节

    private var xUnit: Calendar.Component {
        switch granularity {
        case .hour:  return .hour
        case .day:   return .day
        case .week:  return .weekOfYear
        case .month: return .month
        case .year:  return .year
        }
    }

    private var xAxisFormat: Date.FormatStyle {
        switch granularity {
        case .hour:  return .dateTime.hour()
        case .day:   return .dateTime.month(.abbreviated).day()
        case .week:  return .dateTime.month(.abbreviated).day()
        case .month: return .dateTime.year(.twoDigits).month(.abbreviated)
        case .year:  return .dateTime.year()
        }
    }

    /// Y 轴上限（至少 10，给个好看的刻度）
    private var maxY: Double {
        let m = buckets.map(\.consumption).max() ?? 0
        return max(10, (m / 5).rounded(.up) * 5)
    }
}

// MARK: - 平台配色

extension ProviderKind {
    /// 图表配色（固定映射，保证两张图、多次打开颜色一致）
    public var chartColor: Color {
        switch self {
        case .kimi:       return .blue
        case .minimax:    return .purple
        case .gemini:     return .teal
        case .glm:        return .green
        case .volcengine: return .orange
        case .agy:        return .pink
        }
    }
}
