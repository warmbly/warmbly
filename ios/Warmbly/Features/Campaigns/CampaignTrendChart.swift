import Charts
import SwiftUI

/// The five daily campaign metrics the web charts, each toggled on its own.
enum CampaignDailyMetric: String, CaseIterable, Identifiable {
    case sent, opens, clicks, replies, positive

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sent: "Sent"
        case .opens: "Opens"
        case .clicks: "Clicks"
        case .replies: "Replies"
        case .positive: "Positive"
        }
    }

    var color: Color {
        switch self {
        case .sent: WTheme.accent
        case .opens: WTheme.special
        case .clicks: Tone.indigo.color
        case .replies: WTheme.positive
        case .positive: Tone.orange.color
        }
    }

    func value(_ day: CampaignDayPoint) -> Int? {
        switch self {
        case .sent: day.sent
        case .opens: day.opens
        case .clicks: day.clicks
        case .replies: day.replies
        case .positive: day.positive
        }
    }
}

/// Scrubbable daily activity on the UTC calendar; a day's unsent count breaks its line and blanks the total, never a zero.
struct CampaignTrendChart: View {
    let days: [CampaignDayPoint]
    var shown: Bool
    var caption: String

    /// Hidden metrics, remembered on the device; at least one always stays on.
    @AppStorage("campaign.trend.hidden") private var hiddenRaw = ""
    @State private var selected: Date?
    @State private var drawn: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let dayFormat: Date.FormatStyle = {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()
        style.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return style
    }()

    private static let axisFormat: Date.FormatStyle = {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return style
    }()

    private var hidden: Set<CampaignDailyMetric> {
        Set(hiddenRaw.split(separator: ",").compactMap { CampaignDailyMetric(rawValue: String($0)) })
    }

    private var visible: [CampaignDailyMetric] {
        let shown = CampaignDailyMetric.allCases.filter { !hidden.contains($0) }
        return shown.isEmpty ? [.sent] : shown
    }

    private var selectedDay: CampaignDayPoint? {
        guard let selected else { return nil }
        let day = CampaignDay.utc.startOfDay(for: selected)
        return days.first { $0.date == day }
    }

    /// A metric's known days, split into runs at every missing day so no line or area bridges one.
    private func runs(_ metric: CampaignDailyMetric) -> [CampaignTrendRunPoint] {
        var run = 0
        var sizes: [Int: Int] = [:]
        var points: [(date: Date, value: Int, run: Int)] = []
        for day in days {
            if let value = metric.value(day) {
                points.append((day.date, value, run))
                sizes[run, default: 0] += 1
            } else {
                run += 1
            }
        }
        return points.map {
            CampaignTrendRunPoint(date: $0.date, value: $0.value, series: "\(metric.label) \($0.run)", isolated: sizes[$0.run] == 1)
        }
    }

    private var peak: Int {
        days.map { day in visible.compactMap { $0.value(day) }.max() ?? 0 }.max() ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            readout
            chart
            if days.contains(where: { day in CampaignDailyMetric.allCases.contains { $0.value(day) == nil } }) {
                Text("Some days came back without every count. Those show as gaps, and a count missing on any day has no period total.")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sensoryFeedback(.selection, trigger: selectedDay?.date)
        .onAppear { if shown { draw(delay: 0.25) } }
        .onChange(of: shown) { _, now in if now { draw(delay: 0.25) } }
        .onChange(of: days.first?.date) {
            selected = nil
            guard shown else { return }
            drawn = 0
            draw(delay: 0.05)
        }
    }

    private func draw(delay: Double) {
        if reduceMotion {
            drawn = 1
            return
        }
        withAnimation(.easeOut(duration: 1.1).delay(delay)) { drawn = 1 }
    }

    private func toggle(_ metric: CampaignDailyMetric) {
        var next = hidden
        if next.contains(metric) {
            next.remove(metric)
        } else {
            guard visible.count > 1 else { return }
            next.insert(metric)
        }
        hiddenRaw = CampaignDailyMetric.allCases.filter { next.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    /// A metric's figure for the selected day, or the period's total only when every day reported it and the sum fits.
    private func figure(_ metric: CampaignDailyMetric) -> Int? {
        if let day = selectedDay { return metric.value(day) }
        var known: [Int] = []
        known.reserveCapacity(days.count)
        for day in days {
            guard let value = metric.value(day) else { return nil }
            known.append(value)
        }
        return known.isEmpty ? nil : known.checkedSum
    }

    // MARK: Readout and toggles

    private var readout: some View {
        VStack(alignment: .leading, spacing: 10) {
            let columns = typeSize.isAccessibilitySize
                ? [GridItem(.flexible(), alignment: .leading)]
                : [GridItem(.adaptive(minimum: 96), spacing: 8, alignment: .leading)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(CampaignDailyMetric.allCases) { metric in
                    toggleButton(metric)
                }
            }
            Text(selectedDay.map { "\(Self.dayFormat.format($0.date)) · UTC" } ?? caption)
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
                .contentTransition(.opacity)
        }
        .animation(.snappy(duration: 0.25), value: selectedDay?.date)
    }

    private func toggleButton(_ metric: CampaignDailyMetric) -> some View {
        let on = visible.contains(metric)
        let value = figure(metric)
        return Button { withAnimation(.snappy) { toggle(metric) } } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(on ? metric.color : Color.clear)
                        .overlay(Circle().strokeBorder(metric.color, lineWidth: 1.5))
                        .frame(width: 8, height: 8)
                    Text(metric.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(on ? WTheme.inkSecondary : WTheme.inkTertiary)
                        .lineLimit(1)
                }
                Text(value.map { $0.formatted() } ?? "–")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(on ? WTheme.ink : WTheme.inkTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText(value: Double(value ?? 0)))
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(metric.label)
        .accessibilityValue("\(value.map { $0.formatted() } ?? "not available")\(selectedDay == nil ? " in this period" : ""), \(on ? "shown on the chart" : "hidden from the chart")")
        .accessibilityHint(on && visible.count == 1 ? "At least one metric stays on the chart." : "Shows or hides this line.")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Chart

    private var chart: some View {
        Chart {
            if visible.contains(.sent) {
                ForEach(runs(.sent)) { point in
                    AreaMark(
                        x: .value("Day", point.date, unit: .day, calendar: CampaignDay.utc),
                        y: .value("Count", point.value),
                        series: .value("Metric", "Area \(point.series)")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(
                        colors: [CampaignDailyMetric.sent.color.opacity(0.2), CampaignDailyMetric.sent.color.opacity(0.01)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .accessibilityHidden(true)
                }
            }
            ForEach(visible) { metric in
                ForEach(runs(metric)) { point in
                    LineMark(
                        x: .value("Day", point.date, unit: .day, calendar: CampaignDay.utc),
                        y: .value("Count", point.value),
                        series: .value("Metric", point.series)
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(metric.color)
                    .lineStyle(StrokeStyle(lineWidth: metric == .sent ? 2.5 : 2, lineCap: .round, lineJoin: .round))
                    .symbol { if point.isolated { Circle().fill(metric.color).frame(width: 5, height: 5) } }
                    .accessibilityLabel("\(Self.dayFormat.format(point.date)), \(metric.label)")
                    .accessibilityValue(point.value.formatted())
                }
            }
            if let day = selectedDay {
                RuleMark(x: .value("Day", day.date, unit: .day, calendar: CampaignDay.utc))
                    .foregroundStyle(WTheme.ink.opacity(0.16))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .accessibilityHidden(true)
                ForEach(visible) { metric in
                    if let value = metric.value(day) {
                        PointMark(
                            x: .value("Day", day.date, unit: .day, calendar: CampaignDay.utc),
                            y: .value("Count", value)
                        )
                        .symbolSize(80)
                        .foregroundStyle(metric.color)
                        .accessibilityHidden(true)
                    }
                }
            }
        }
        .chartXSelection(value: $selected)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: max(1, days.count / 4), roundLowerBound: nil, roundUpperBound: nil,
                                      calendar: CampaignDay.utc)) { _ in
                AxisValueLabel(format: Self.axisFormat, verticalSpacing: 10)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(WTheme.hairline)
                AxisValueLabel().font(.system(size: 11)).foregroundStyle(WTheme.inkTertiary)
            }
        }
        .chartYScale(domain: 0 ... max(1, Double(peak) * 1.15))
        .chartLegend(.hidden)
        .chartPlotStyle { plot in plot.padding(.top, 8) }
        .environment(\.calendar, CampaignDay.utc)
        .environment(\.timeZone, CampaignDay.utc.timeZone)
        .frame(height: 190)
        .mask(alignment: .leading) {
            GeometryReader { proxy in
                Rectangle().frame(width: proxy.size.width * drawn)
            }
        }
    }
}

/// One known day on a metric's line; `series` changes after every missing day so the line breaks there.
struct CampaignTrendRunPoint: Identifiable {
    let date: Date
    let value: Int
    let series: String
    /// Alone between two missing days, so it shows as a dot rather than a line.
    let isolated: Bool

    var id: Date { date }
}
