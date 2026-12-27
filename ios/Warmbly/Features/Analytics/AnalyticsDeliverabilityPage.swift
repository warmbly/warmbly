import Charts
import SwiftUI

/// Workspace sending reputation from `GET analytics/deliverability`. Rates are server percentages (0 to 100); nothing here predicts placement.
struct AnalyticsDeliverabilityPage: View {
    let store: AnalyticsStore
    var shown: Bool
    var access: AnalyticsAccess
    /// Bumped by the parent's pull to refresh on this tab, so the Advisor line is read again once.
    var advisorRefresh = 0
    var retry: () async -> Void

    @Environment(AppEnvironment.self) private var env
    @State private var customizing = false
    @State private var selectedDay: Date?
    @State private var mailboxSort: RiskSort = .risk
    @State private var campaignSort: RiskSort = .risk
    @State private var allMailboxes = false
    @State private var allCampaigns = false
    /// The page's one Advisor read for its summary line.
    @State private var advisor = AdvisorSurfaceFindings()
    @State private var advisorRevision = 0

    private static let pageSize = 8

    private var displayOwner: AnalyticsDisplayMemory.Owner { .init(access: access, session: env.session) }
    private var choices: AnalyticsDisplayChoices { AnalyticsDisplayMemory.shared.choices(displayOwner) }
    private var metrics: Set<DeliverabilityMetric> { choices.deliverabilityMetrics }
    private func shows(_ section: DeliverabilitySection) -> Bool { !choices.hiddenSections.contains(section) }

    /// Display only, so a toggle reads nothing from the server.
    private func setMetric(_ metric: DeliverabilityMetric, on: Bool) {
        AnalyticsDisplayMemory.shared.update(displayOwner) { choices in
            if on { choices.deliverabilityMetrics.insert(metric) } else if choices.deliverabilityMetrics.count > 1 { choices.deliverabilityMetrics.remove(metric) }
        }
    }

    var body: some View {
        content
            .advisorSurfaceFindings(advisor, surface: .deliverability, revision: advisorRevision &+ advisorRefresh)
            .sheet(isPresented: $customizing) { DeliverabilityCustomizeSheet() }
    }

    @ViewBuilder
    private var content: some View {
        let slot = store.deliverabilitySlot
        if let summary = slot.value {
            VStack(alignment: .leading, spacing: 16) {
                if let failure = slot.failure {
                    AnalyticsStaleNotice(failure: failure, loadedAt: slot.loadedAt, retry: retry)
                }
                if access.canView {
                    AdvisorSurfaceBar(store: advisor, surface: .deliverability, noun: "mailbox", nounPlural: "mailboxes",
                                      inset: 0) {
                        advisorRevision += 1
                    }
                }
                scoreCard(summary).reveal(shown, 0)
                customizeBar
                rangesCard(summary).reveal(shown, 1)
                if shows(.chart) { trendCard(summary).reveal(shown, 2) }
                if shows(.totals) { totalsCard(summary).reveal(shown, 3) }
                if shows(.providers) { seedCard(summary).reveal(shown, 4) }
                if shows(.placement) { warmupHostsCard(summary).reveal(shown, 5) }
                if intentTotal(summary) > 0 {
                    intentCard(summary).reveal(shown, 6)
                }
                suppressionCard(summary).reveal(shown, 7)
                if shows(.mailboxes) { mailboxCard(summary.byMailbox ?? []).reveal(shown, 8) }
                if shows(.campaigns) { campaignCard(summary.byCampaign ?? []).reveal(shown, 9) }
                if choices.hiddenSections.count == DeliverabilitySection.allCases.count { allHiddenNotice }
                footnote(summary)
            }
            .animation(.snappy(duration: 0.3), value: choices.hiddenSections)
        } else if let failure = slot.failure {
            AnalyticsFailureCard(failure: failure, what: "deliverability", retry: retry)
        } else {
            AnalyticsLoadingCards()
        }
    }

    private func pct(_ value: Double?) -> String {
        guard let value else { return "–" }
        return String(format: "%.2f%%", value)
    }

    // MARK: Customize

    /// Which optional cards show; the score, rates, intent, suppression and warnings always do.
    private var customizeBar: some View {
        let hidden = choices.hiddenSections.count
        return HStack(spacing: 10) {
            Text(hidden == 0 ? "Showing every card" : "\(hidden) of \(DeliverabilitySection.allCases.count) cards hidden")
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button {
                customizing = true
            } label: {
                Label("Customize", systemImage: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 13)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityHint("Choose which deliverability cards are shown")
        }
        .padding(.horizontal, 4)
    }

    private var allHiddenNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            unavailableLine("Every optional card is hidden. The score, rates and warnings above stay visible.", symbol: "eye.slash")
            Button("Show all cards") {
                withAnimation(.snappy) { AnalyticsDisplayMemory.shared.update(displayOwner) { $0.hiddenSections = [] } }
            }
            .font(.system(size: 14, weight: .semibold))
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .coverCard()
    }

    // MARK: Score

    private func scoreCard(_ summary: DeliverabilitySummary) -> some View {
        let active = summary.hasActivity
        let tone = active ? AnalyticsToneMap.band(summary.band) : .slate
        let score = summary.score ?? 0
        return HStack(spacing: 18) {
            SweepRing(fraction: active ? Double(score) / 100 : 0, color: tone.color, shown: shown, lineWidth: 11) {
                VStack(spacing: -2) {
                    if active {
                        CountUpText(value: shown ? Double(score) : 0, format: { "\(Int($0.rounded()))" })
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(WTheme.ink)
                            .animation(.easeOut(duration: 1.1).delay(0.15), value: shown)
                        Text("of 100")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    } else {
                        Text("–")
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
            }
            .frame(width: 116, height: 116)
            VStack(alignment: .leading, spacing: 6) {
                StatusPill(text: active ? AnalyticsToneMap.bandLabel(summary.band) : "No activity", tone: tone)
                Text(active ? headline(summary.band) : "Nothing happened in this window to read")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text((summary.emailsSent ?? 0) > 0
                    ? "Read from \((summary.emailsSent ?? 0).formatted()) campaign \((summary.emailsSent ?? 0) == 1 ? "send" : "sends")"
                    : "No campaign sends in this window")
                    .font(.system(size: 13.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .coverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(active
            ? "Deliverability score \(score) of 100, \(AnalyticsToneMap.bandLabel(summary.band))"
            : "Deliverability score unavailable, no activity in this window")
    }

    private func headline(_ band: String?) -> String {
        switch band {
        case "healthy": "Bounces, complaints and seed spam are in range"
        case "warning": "Worth keeping an eye on"
        case "quarantine": "Above the quarantine line"
        case "blocked": "Above the block line"
        default: "Band not reported"
        }
    }

    // MARK: Ranges

    private func rangesCard(_ summary: DeliverabilitySummary) -> some View {
        let sent = (summary.emailsSent ?? 0) > 0
        let samples = summary.placementSamples ?? 0
        return VStack(alignment: .leading, spacing: 18) {
            CardTitle("Against the lines", caption: "The rates the score and band are read from")
            if sent {
                RateGauge(label: "Bounce rate", value: summary.bounceRate ?? 0, watch: 2, risk: 5,
                          note: "\((summary.bounceCount ?? 0).formatted()) of \((summary.emailsSent ?? 0).formatted()) sends · quarantine at 5%",
                          shown: shown, delay: 0.2)
                RateGauge(label: "Complaint rate", value: summary.complaintRate ?? 0, watch: 0.03, risk: 0.10,
                          note: "\((summary.complaintCount ?? 0).formatted()) complaints · watch at 0.03%, quarantine at 0.10%",
                          shown: shown, delay: 0.3)
            } else {
                unavailableLine("Bounce and complaint rates need campaign sends in this window.", symbol: "paperplane")
            }
            if samples > 0, let spam = summary.spamPlacementRate {
                RateGauge(label: "Seed test spam", value: spam, watch: 10, risk: 20,
                          note: "\(samples.formatted()) seed test \(samples == 1 ? "copy" : "copies") · \(pct(summary.inboxPlacementRate)) inbox",
                          shown: shown, delay: 0.4)
            } else {
                unavailableLine("No seed placement tests in this window, so seed spam placement isn't part of the score.", symbol: "tray.full")
            }
        }
        .coverCard()
    }

    private func unavailableLine(_ text: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Over time

    private var window: [Date] {
        let days = store.period.days
        let today = TrendDay.utc.startOfDay(for: .now)
        return (0 ..< days).reversed().compactMap { TrendDay.utc.date(byAdding: .day, value: -$0, to: today) }
    }

    /// One value per UTC day in the period; a day the server did not list had no events.
    private func points(_ summary: DeliverabilitySummary) -> [(day: Date, point: AnalyticsDeliverabilityPoint?)] {
        var byDay: [String: AnalyticsDeliverabilityPoint] = [:]
        for point in summary.timeseries ?? [] {
            if let date = point.date { byDay[String(date.prefix(10))] = point }
        }
        return window.map { ($0, byDay[AnalyticsDay.string(from: $0)]) }
    }

    private func trendCard(_ summary: DeliverabilitySummary) -> some View {
        let rows = points(summary)
        let shownMetrics = DeliverabilityMetric.allCases.filter { metrics.contains($0) }
        let picked = selectedDay.flatMap { day in rows.first { TrendDay.utc.isDate($0.day, inSameDayAs: day) } }
        let empty = rows.allSatisfy { row in DeliverabilityMetric.allCases.allSatisfy { $0.value(row.point) == 0 } }
        return VStack(alignment: .leading, spacing: 14) {
            CardTitle("Over time", caption: picked.map { Self.dayFormat.format($0.day) } ?? "UTC days · touch the chart to read a day")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(DeliverabilityMetric.allCases) { metric in
                        let on = metrics.contains(metric)
                        Button {
                            // At least one series stays drawn.
                            withAnimation(.snappy(duration: 0.25)) { setMetric(metric, on: !on) }
                        } label: {
                            HStack(spacing: 6) {
                                Circle().fill(on ? metric.color : WTheme.hairlineStrong).frame(width: 7, height: 7)
                                Text(metric.title).font(.system(size: 13, weight: .medium))
                            }
                            .foregroundStyle(on ? WTheme.ink : WTheme.inkTertiary)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 32)
                            .background(on ? WTheme.fill : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(WTheme.hairline, lineWidth: on ? 0 : 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .accessibilityHint(on ? "Hides this series" : "Shows this series")
                    }
                }
            }
            if empty {
                unavailableLine("No sends or events in this window yet.", symbol: "chart.xyaxis.line")
            } else {
                Chart {
                    ForEach(shownMetrics) { metric in
                        ForEach(rows, id: \.day) { row in
                            LineMark(x: .value("Day", row.day, unit: .day), y: .value("Count", metric.value(row.point)))
                                .foregroundStyle(by: .value("Series", metric.title))
                                .interpolationMethod(.monotone)
                        }
                    }
                    if let picked {
                        RuleMark(x: .value("Day", picked.day, unit: .day))
                            .foregroundStyle(WTheme.hairlineStrong)
                    }
                }
                .chartForegroundStyleScale(domain: shownMetrics.map(\.title), range: shownMetrics.map(\.color))
                .chartLegend(.hidden)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: Self.axisFormat)
                    }
                }
                .chartXSelection(value: $selectedDay)
                .frame(height: 190)
                .accessibilityLabel("Daily \(shownMetrics.map { $0.title.lowercased() }.joined(separator: ", "))")
                .accessibilityValue(rows.filter { row in shownMetrics.contains { $0.value(row.point) > 0 } }
                    .map { row in Self.dayFormat.format(row.day) + ": " + shownMetrics.map { "\($0.value(row.point)) \($0.title.lowercased())" }.joined(separator: ", ") }
                    .joined(separator: "; "))
                if let picked {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], alignment: .leading, spacing: 10) {
                        ForEach(DeliverabilityMetric.allCases) { metric in
                            AnalyticsMiniStat(label: metric.title, value: metric.value(picked.point).formatted())
                        }
                        AnalyticsMiniStat(label: "Clicks", value: (picked.point?.clicks ?? 0).formatted())
                        AnalyticsMiniStat(label: "Unsubscribes", value: (picked.point?.unsubscribes ?? 0).formatted())
                    }
                    .transition(.opacity)
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: selectedDay)
        .coverCard()
    }

    private static let dayFormat: Date.FormatStyle = {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC")!
        return style
    }()

    private static let axisFormat: Date.FormatStyle = {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC")!
        return style
    }()

    // MARK: Totals

    private func totalsCard(_ summary: DeliverabilitySummary) -> some View {
        let rows: [(String, Int?, Color)] = [
            ("Campaign sends", summary.emailsSent, WTheme.inkSecondary),
            ("Opens", summary.openCount, WTheme.positive),
            ("Clicks", summary.clickCount, WTheme.special),
            ("Replies", summary.replyCount, WTheme.accent),
            ("Bounces", summary.bounceCount, WTheme.negative),
            ("Complaints", summary.complaintCount, WTheme.warning),
            ("Unsubscribes", summary.unsubscribeCount, Tone.orange.color),
        ]
        return VStack(alignment: .leading, spacing: 4) {
            CardTitle("Window totals", caption: windowCaption(summary)).padding(.bottom, 8)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Hairline() }
                HStack(spacing: 10) {
                    Circle().fill(row.2).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(row.0).font(.system(size: 15)).foregroundStyle(WTheme.ink)
                    Spacer()
                    Text((row.1 ?? 0).formatted())
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
        }
        .coverCard()
    }

    private func windowCaption(_ summary: DeliverabilitySummary) -> String {
        guard let from = summary.from, let to = summary.to else { return "Last \(store.period.label)" }
        return "\(from.formatted(date: .abbreviated, time: .shortened)) to \(to.formatted(date: .abbreviated, time: .shortened))"
    }

    // MARK: Seed tests

    private func seedCard(_ summary: DeliverabilitySummary) -> some View {
        let providers = summary.byProvider ?? []
        return VStack(alignment: .leading, spacing: 12) {
            CardTitle("Seed test placement by provider", caption: "Deliberate placement tests sent to seed inboxes, not warmup")
            if providers.isEmpty {
                unavailableLine("No placement test copies were classified in this window. A test shows where one message landed at each provider: inbox, a tab, spam, or nowhere.",
                                symbol: "tray.and.arrow.down")
            } else {
                ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                    if index > 0 { Hairline() }
                    seedRow(provider)
                }
                HStack(spacing: 12) {
                    legend(WTheme.positive, "Inbox")
                    legend(WTheme.special, "Promotions")
                    legend(WTheme.negative, "Spam")
                    legend(WTheme.accent, "Other tabs")
                    legend(WTheme.hairlineStrong, "Never arrived")
                }
                .font(.system(size: 12))
            }
            if access.readsWorkspace {
                NavigationLink { PlacementTestsView() } label: {
                    linkLabel("Placement tests")
                }
                .buttonStyle(.plain)
            }
        }
        .coverCard()
    }

    private func seedRow(_ provider: AnalyticsSeedProvider) -> some View {
        let samples = max(1, provider.samples ?? 0)
        let parts: [(Int, Color)] = [
            (provider.inbox ?? 0, WTheme.positive),
            (provider.promotions ?? 0, WTheme.special),
            (provider.spam ?? 0, WTheme.negative),
            (provider.other ?? 0, WTheme.accent),
            (provider.missing ?? 0, WTheme.hairlineStrong),
        ]
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(provider.name).font(.system(size: 15, weight: .medium)).foregroundStyle(WTheme.ink)
                Spacer()
                Text("\(pct(provider.inboxRate)) inbox")
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.positive)
            }
            StackBar(parts: parts, total: samples, shown: shown)
            Text("\(pct(provider.spamRate)) spam · \((provider.samples ?? 0).formatted()) copies" + ((provider.missing ?? 0) > 0 ? " · \((provider.missing ?? 0).formatted()) never arrived" : ""))
                .font(.system(size: 12.5))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider.name): \(provider.inbox ?? 0) inbox, \(provider.promotions ?? 0) promotions, \(provider.spam ?? 0) spam, \(provider.other ?? 0) other tabs, \(provider.missing ?? 0) never arrived, of \(provider.samples ?? 0) copies")
    }

    // MARK: Warmup hosts

    private func warmupHostsCard(_ summary: DeliverabilitySummary) -> some View {
        let hosts = (summary.warmupPlacement ?? []).sorted { ($0.delivered ?? 0) > ($1.delivered ?? 0) }
        return VStack(alignment: .leading, spacing: 12) {
            CardTitle("Warmup arrivals by mail host", caption: "Warmup mail partners' mailboxes verified receiving, and how much was filed as spam")
            if hosts.isEmpty {
                unavailableLine("No verified warmup arrivals in this window. No observations doesn't prove mail failed to arrive.", symbol: "flame")
            } else {
                ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
                    if index > 0 { Hairline() }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.label?.isEmpty == false ? host.label! : (host.provider ?? "Other"))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            Text("\((host.delivered ?? 0).formatted()) arrived · \((host.spam ?? 0).formatted()) in spam")
                                .font(.system(size: 12.5))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        Spacer()
                        Text("\(pct(host.inboxRate)) not spam")
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle((host.spam ?? 0) > 0 ? WTheme.ink : WTheme.positive)
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                }
            }
            NavigationLink { WarmupPlacementView() } label: {
                linkLabel("Warmup placement report")
            }
            .buttonStyle(.plain)
        }
        .coverCard()
    }

    // MARK: Intent

    private func intents(_ summary: DeliverabilitySummary) -> [(label: String, count: Int, color: Color)] {
        [
            ("Interested", summary.intentPositive ?? 0, WTheme.positive),
            ("Question", summary.intentQuestion ?? 0, WTheme.accent),
            ("Neutral", summary.intentNeutral ?? 0, WTheme.special),
            ("Out of office", summary.intentOutOfOffice ?? 0, WTheme.paused),
            ("Not interested", summary.intentNegative ?? 0, WTheme.negative),
            ("Automated", summary.intentAutomated ?? 0, WTheme.hairlineStrong),
        ]
    }

    private func intentTotal(_ summary: DeliverabilitySummary) -> Int {
        intents(summary).reduce(0) { $0 + $1.count }
    }

    private func intentCard(_ summary: DeliverabilitySummary) -> some View {
        let rows = intents(summary).filter { $0.count > 0 }
        let total = max(1, intentTotal(summary))
        return VStack(alignment: .leading, spacing: 14) {
            CardTitle("How people replied", caption: "\(total.formatted()) \(total == 1 ? "reply" : "replies") read for intent of \((summary.replyCount ?? 0).formatted()) in the window")
            StackBar(parts: rows.map { ($0.count, $0.color) }, total: total, shown: shown, height: 12)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2.5).fill(row.color).frame(width: 9, height: 9).accessibilityHidden(true)
                    Text(row.label).font(.system(size: 14.5)).foregroundStyle(WTheme.ink)
                    Spacer()
                    Text(row.count.formatted())
                        .font(.system(size: 14.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                    Text(WFormat.percent(row.count, of: total))
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                        .frame(width: 44, alignment: .trailing)
                }
                .frame(minHeight: 32)
                .accessibilityElement(children: .combine)
            }
        }
        .coverCard()
    }

    // MARK: Suppression

    private func suppressionCard(_ summary: DeliverabilitySummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            CardTitle("Kept off your lists", caption: "Suppressed addresses are skipped by every campaign")
            HStack(spacing: 0) {
                AnalyticsMiniStat(label: "Suppressed", value: (summary.suppressedRecipients ?? 0).formatted())
                AnalyticsMiniStat(label: "Unsubscribed", value: (summary.unsubscribeCount ?? 0).formatted())
                AnalyticsMiniStat(label: "Complaints", value: (summary.complaintCount ?? 0).formatted(),
                                  tone: (summary.complaintCount ?? 0) > 0 ? .rose : nil)
            }
            Text("Suppressed is every active suppression; unsubscribes and complaints are this window's.")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
            if let pending = summary.dlqPending, pending > 0 {
                Label("\(pending.formatted()) \(pending == 1 ? "event is" : "events are") waiting to be retried, so these counts may still change.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .coverCard()
    }

    // MARK: At risk

    enum RiskSort: String, CaseIterable, Identifiable {
        case risk, bounce, complaint, sent
        var id: String { rawValue }
        var title: String {
            switch self {
            case .risk: "Band"
            case .bounce: "Bounce rate"
            case .complaint: "Complaint rate"
            case .sent: "Sends"
            }
        }
    }

    private static func bandRank(_ band: String?) -> Int {
        switch band {
        case "blocked": 0
        case "quarantine": 1
        case "warning": 2
        case "healthy": 3
        default: 4
        }
    }

    private func sorted<T>(_ rows: [T], by sort: RiskSort, band: (T) -> String?, bounce: (T) -> Double?, complaint: (T) -> Double?, sent: (T) -> Int?) -> [T] {
        rows.enumerated().sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            switch sort {
            case .risk:
                let ra = Self.bandRank(band(a)), rb = Self.bandRank(band(b))
                if ra != rb { return ra < rb }
            case .bounce:
                if (bounce(a) ?? 0) != (bounce(b) ?? 0) { return (bounce(a) ?? 0) > (bounce(b) ?? 0) }
            case .complaint:
                if (complaint(a) ?? 0) != (complaint(b) ?? 0) { return (complaint(a) ?? 0) > (complaint(b) ?? 0) }
            case .sent:
                if (sent(a) ?? 0) != (sent(b) ?? 0) { return (sent(a) ?? 0) > (sent(b) ?? 0) }
            }
            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }

    private func sortMenu(_ selection: Binding<RiskSort>) -> some View {
        Menu {
            Picker("Sort", selection: selection) {
                ForEach(RiskSort.allCases) { Text($0.title).tag($0) }
            }
        } label: {
            Label(selection.wrappedValue.title, systemImage: "arrow.up.arrow.down")
                .font(.system(size: 13, weight: .medium))
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Sort by \(selection.wrappedValue.title)")
    }

    private func mailboxCard(_ rows: [AnalyticsDeliverabilityMailbox]) -> some View {
        let ordered = sorted(rows, by: mailboxSort, band: \.band, bounce: \.bounceRate, complaint: \.complaintRate, sent: \.sent)
        let visible = allMailboxes ? ordered : Array(ordered.prefix(Self.pageSize))
        return VStack(alignment: .leading, spacing: 4) {
            CardTitle(title: "Mailboxes with bounces or complaints", caption: rows.isEmpty ? nil : "\(rows.count.formatted()) in this window") {
                if rows.count > 1 { sortMenu($mailboxSort) }
            }
            .padding(.bottom, 6)
            if rows.isEmpty {
                unavailableLine("No mailbox had a bounce or complaint in this window.", symbol: "checkmark.circle")
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Hairline().padding(.leading, 48) }
                if let account = store.account(id: row.id) {
                    NavigationLink { AnalyticsAccountDetailView(account: account) } label: {
                        mailboxRow(row).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens this mailbox's health")
                } else {
                    mailboxRow(row)
                }
            }
            showAllButton(count: rows.count, expanded: $allMailboxes)
        }
        .coverCard()
    }

    private func mailboxRow(_ row: AnalyticsDeliverabilityMailbox) -> some View {
        HStack(spacing: 12) {
            store.mailboxAvatar(id: row.id, email: row.email, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.email ?? "Mailbox")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\((row.sent ?? 0).formatted()) sent · \(pct(row.bounceRate)) bounce · \(pct(row.complaintRate)) complaint")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            StatusPill(text: AnalyticsToneMap.bandLabel(row.band), tone: AnalyticsToneMap.band(row.band))
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func campaignCard(_ rows: [AnalyticsDeliverabilityCampaign]) -> some View {
        let ordered = sorted(rows, by: campaignSort, band: \.band, bounce: \.bounceRate, complaint: \.complaintRate, sent: \.sent)
        let visible = allCampaigns ? ordered : Array(ordered.prefix(Self.pageSize))
        return VStack(alignment: .leading, spacing: 4) {
            CardTitle(title: "Campaigns with bounces or complaints", caption: rows.isEmpty ? nil : "\(rows.count.formatted()) in this window") {
                if rows.count > 1 { sortMenu($campaignSort) }
            }
            .padding(.bottom, 6)
            if rows.isEmpty {
                unavailableLine("No campaign had a bounce or complaint in this window.", symbol: "checkmark.circle")
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Hairline() }
                if access.canViewCampaigns, let id = row.campaignID, !id.isEmpty {
                    NavigationLink { FormLinkedRecord(kind: .campaign, id: id) } label: {
                        campaignRow(row, linked: true).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the campaign")
                } else {
                    campaignRow(row, linked: false)
                }
            }
            showAllButton(count: rows.count, expanded: $allCampaigns)
        }
        .coverCard()
    }

    private func campaignRow(_ row: AnalyticsDeliverabilityCampaign, linked: Bool) -> some View {
        HStack(spacing: 12) {
            Circle().fill(AnalyticsToneMap.band(row.band).color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name ?? "Campaign")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Text("\((row.sent ?? 0).formatted()) sent · \(pct(row.bounceRate)) bounce · \(pct(row.complaintRate)) complaint")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            StatusPill(text: AnalyticsToneMap.bandLabel(row.band), tone: AnalyticsToneMap.band(row.band))
            if linked {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WTheme.inkTertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func showAllButton(count: Int, expanded: Binding<Bool>) -> some View {
        if count > Self.pageSize {
            Button(expanded.wrappedValue ? "Show fewer" : "Show all \(count.formatted())") {
                withAnimation(.snappy) { expanded.wrappedValue.toggle() }
            }
            .font(.system(size: 14, weight: .medium))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    // MARK: Footnote

    private func footnote(_ summary: DeliverabilitySummary) -> some View {
        Text("Rates are of campaign sends in the window. The band takes the worst of bounce rate (quarantine at 5%, block at 10%), complaint rate (watch at 0.03%, quarantine at 0.10%, block at 0.30%) and seed test spam (watch at 10%, quarantine at 20%, block at 40%). Seed tests and warmup arrivals are observations of specific mail, not a forecast of where other mail will land.")
            .font(.system(size: 12.5))
            .foregroundStyle(WTheme.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    // MARK: Bits

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(text).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
        }
        .accessibilityHidden(true)
    }

    private func linkLabel(_ title: String) -> some View {
        HStack {
            Text(title).font(.system(size: 15, weight: .medium))
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
        }
        .foregroundStyle(WTheme.accent)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// The series the deliverability chart can draw.
enum DeliverabilityMetric: String, CaseIterable, Identifiable, Hashable {
    case bounces, complaints, opens, replies, sent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bounces: "Bounces"
        case .complaints: "Complaints"
        case .opens: "Opens"
        case .replies: "Replies"
        case .sent: "Sent"
        }
    }

    var color: Color {
        switch self {
        case .bounces: WTheme.negative
        case .complaints: WTheme.warning
        case .opens: WTheme.positive
        case .replies: WTheme.accent
        case .sent: WTheme.inkTertiary
        }
    }

    func value(_ point: AnalyticsDeliverabilityPoint?) -> Int {
        switch self {
        case .bounces: point?.bounces ?? 0
        case .complaints: point?.complaints ?? 0
        case .opens: point?.opens ?? 0
        case .replies: point?.replies ?? 0
        case .sent: point?.sent ?? 0
        }
    }
}

/// Counts laid end to end as one bar, each segment its share of `total`.
struct StackBar: View {
    let parts: [(Int, Color)]
    let total: Int
    var shown = true
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let visible = parts.filter { $0.0 > 0 }
            let gaps = CGFloat(max(0, visible.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(Array(visible.enumerated()), id: \.offset) { index, part in
                    Capsule()
                        .fill(part.1)
                        .frame(width: shown ? max(4, (proxy.size.width - gaps) * CGFloat(part.0) / CGFloat(max(1, total))) : 0)
                        .animation(.spring(response: 0.8, dampingFraction: 0.82).delay(0.15 + Double(index) * 0.06), value: shown)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Shows or hides the Deliverability page's six optional cards for this member, workspace and access until sign-out.
struct DeliverabilityCustomizeSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    private var owner: AnalyticsDisplayMemory.Owner {
        .init(access: AnalyticsAccess(session: env.session), session: env.session)
    }

    var body: some View {
        let owner = owner
        let hidden = AnalyticsDisplayMemory.shared.choices(owner).hiddenSections
        NavigationStack {
            List {
                Section {
                    ForEach(DeliverabilitySection.allCases) { section in
                        Toggle(isOn: Binding(
                            get: { !hidden.contains(section) },
                            set: { on in
                                AnalyticsDisplayMemory.shared.update(owner) { choices in
                                    if on { choices.hiddenSections.remove(section) } else { choices.hiddenSections.insert(section) }
                                }
                            }
                        )) {
                            Label(section.title, systemImage: section.symbol)
                        }
                        .frame(minHeight: 44)
                    }
                } footer: {
                    Text("The score, the rates against the lines, reply intent, suppressions and any warnings always show. Your choice lasts until you sign out and applies only to this workspace.")
                }
                Section {
                    Button("Show all cards") {
                        AnalyticsDisplayMemory.shared.update(owner) { $0.hiddenSections = [] }
                    }
                    .disabled(hidden.isEmpty)
                }
            }
            .navigationTitle("Customize")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
