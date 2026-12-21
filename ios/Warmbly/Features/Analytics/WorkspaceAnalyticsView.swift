import Charts
import SwiftUI

/// Deeper analytics than the Analytics tab: comparisons, per-campaign trends and the workspace-wide reports.
struct WorkspaceAnalyticsView: View {
    @Environment(AppEnvironment.self) private var env
    /// Set inside the analytics browser, which switches to its own Deliverability section instead of covering itself again.
    var openDeliverability: (() -> Void)?

    var body: some View {
        if !env.session.can(.viewAnalytics) {
            ContentUnavailableView("No access to analytics", systemImage: "lock",
                                   description: Text("Analytics need the View analytics permission."))
                .navigationTitle("Analytics")
        } else {
            List {
                Section {
                    NavigationLink { CampaignCompareView() } label: {
                        WorkspaceRow("Compare campaigns", "Up to 10 side by side", symbol: "chart.bar.xaxis", color: WTheme.accentDeep)
                    }
                    NavigationLink { CampaignTrendsView() } label: {
                        WorkspaceRow("Campaign trends", "Daily results and hour-by-hour activity", symbol: "chart.xyaxis.line", color: WTheme.accentDeep)
                    }
                } header: {
                    Text("Campaigns")
                }
                // Restricted members reach only the campaign routes; the rest read the whole workspace.
                if !env.session.restricted {
                    Section("Workspace") {
                        deliverabilityRow
                        NavigationLink { DirectMailAnalyticsView() } label: {
                            WorkspaceRow("Direct mail", "Mail sent outside campaigns", symbol: "envelope.open", color: WTheme.positive)
                        }
                        NavigationLink { WarmupPlacementView() } label: {
                            WorkspaceRow("Warmup placement", "Inbox, tabs and spam by provider", symbol: "tray.full", color: WTheme.warning)
                        }
                        NavigationLink { InboxTaggingReviewView() } label: {
                            WorkspaceRow("Inbox tagging", "How replies were classified", symbol: "tag", color: WTheme.special)
                        }
                        NavigationLink { UsageOverviewView() } label: {
                            WorkspaceRow("Usage", "Mailboxes, campaigns, contacts and API", symbol: "gauge.with.dots.needle.50percent", color: WTheme.inkSecondary)
                        }
                    }
                    Section("Related") {
                        NavigationLink { ClientReportsView() } label: {
                            WorkspaceRow("Client reports", "Share results with clients", symbol: "doc.text", color: WTheme.warning)
                        }
                        NavigationLink { AdvisorView() } label: {
                            WorkspaceRow("Advisor", "Recommendations for this workspace", symbol: "lightbulb", color: WTheme.warning)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Analytics")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var deliverabilityLabel: some View {
        WorkspaceRow("Deliverability", "Score, bounces, complaints and placement", symbol: "checkmark.shield", color: WTheme.positive)
    }

    /// The analytics browser on its Deliverability section, which brings its own stack, so it is covered rather than pushed.
    @ViewBuilder private var deliverabilityRow: some View {
        if let openDeliverability {
            Button(action: openDeliverability) { deliverabilityLabel.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
        } else {
            AppLinkButton(.deliverability) { deliverabilityLabel.contentShape(Rectangle()) }
                .buttonStyle(.plain)
        }
    }
}

// MARK: - Shared

extension SessionStore {
    /// `GET campaigns` needs View campaigns; without it the picker offers the dashboard's busiest campaigns.
    var analyticsCampaignSource: WorkspaceSource { can(.viewCampaigns) ? .campaigns : .analyticsTopCampaigns }

    var analyticsCampaignNote: String {
        can(.viewCampaigns) ? "" : " Without the View campaigns permission, only the five busiest campaigns of the last 90 days are listed."
    }
}

enum AnalyticsDates {
    /// The calendar day the member picked, so a date picker's day is the day sent whatever their offset from UTC.
    static func day(_ date: Date) -> String { date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }
    /// A server day placed on the same local day, so charts label it as the server named it.
    static func parseDay(_ raw: String) -> Date? {
        try? Date.ISO8601FormatStyle(timeZone: .current).year().month().day().parse(String(raw.prefix(10)))
    }
}

/// Server rates are already percentages.
private func percent(_ raw: String) -> String { ClientReportMetric.percent(raw) }

/// One report read at a time; an answer shows only for its own context, path and query, and stays (stale) after a passing failure.
@MainActor @Observable
final class AnalyticsFetch {
    private(set) var slot = AnalyticsSlot<WorkspaceDocument>()
    private var generation = 0
    private var task: Task<Void, Never>?

    var value: WorkspaceDocument? { slot.value }
    var issue: String? { slot.failure?.message }
    var failure: AnalyticsFailure? { slot.failure }

    /// `context` is `AnalyticsAccess.context`: the sign-in, server, workspace and role the read is made for.
    func load(_ api: APIClient, _ path: String, query: [String: String?] = [:], context: String = "") async {
        task?.cancel()
        generation += 1
        let request = generation
        let key = context + "|" + path + "?" + query.keys.sorted().map { "\($0)=\(query[$0].flatMap { $0 } ?? "")" }.joined(separator: "&")
        slot.begin(key)
        let work = Task { [weak self] in
            do {
                let result: WorkspaceValue = try await api.get(path, query: query)
                try Task.checkCancellation()
                guard let self, request == self.generation else { return }
                self.slot.succeed(key, result.record)
            } catch {
                guard let self, request == self.generation else { return }
                guard let failure = AnalyticsFailure(error) else { self.slot.cancel(); return }
                self.slot.fail(key, failure)
            }
        }
        task = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Forgets the answer and stops the read in flight.
    func reset() {
        task?.cancel()
        task = nil
        generation += 1
        slot.clear()
    }
}

private struct AnalyticsIssue: View {
    let failure: AnalyticsFailure?
    var stale = false
    let retry: () -> Void

    init(_ fetch: AnalyticsFetch, retry: @escaping () -> Void) {
        failure = fetch.failure
        stale = fetch.slot.isStale
        self.retry = retry
    }

    init(failure: AnalyticsFailure?, retry: @escaping () -> Void) {
        self.failure = failure
        self.retry = retry
    }

    var body: some View {
        if let failure {
            Section {
                Label(stale ? "Showing earlier numbers. They couldn't be refreshed: \(failure.message)" : failure.message,
                      systemImage: stale ? "clock.badge.exclamationmark" : failure.symbol)
                    .foregroundStyle(stale ? WTheme.warning : failure.isNoAccess ? WTheme.inkSecondary : WTheme.negative)
                if failure.retriable { Button("Try again", action: retry) }
            }
        }
    }
}

/// Workspace-wide reports are outside a restricted member's grants, and every report needs View analytics.
private struct AnalyticsWorkspaceGate<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        if !env.session.can(.viewAnalytics) {
            ContentUnavailableView("No access to \(title.lowercased())", systemImage: "lock",
                                   description: Text("This report needs the View analytics permission."))
                .navigationTitle(title)
        } else if env.session.restricted {
            ContentUnavailableView("No access to \(title.lowercased())", systemImage: "lock",
                                   description: Text("This report reads the whole workspace, which your access doesn't include."))
                .navigationTitle(title)
        } else {
            content()
        }
    }
}

private struct DateWindow: View {
    @Binding var from: Date
    @Binding var to: Date

    var body: some View {
        Section {
            Picker("Quick range", selection: Binding<Int>(
                get: { Int((to.timeIntervalSince(from) / 86400).rounded()) + 1 },
                set: { days in
                    to = .now
                    from = Calendar.current.date(byAdding: .day, value: -(days - 1), to: .now) ?? .now
                }
            )) {
                ForEach([7, 14, 30, 90], id: \.self) { Text("Last \($0) days").tag($0) }
                if ![7, 14, 30, 90].contains(Int((to.timeIntervalSince(from) / 86400).rounded()) + 1) {
                    Text("Custom").tag(Int((to.timeIntervalSince(from) / 86400).rounded()) + 1)
                }
            }
            DatePicker("From", selection: $from, in: ...to, displayedComponents: .date)
            DatePicker("To", selection: $to, in: from ... Date.now, displayedComponents: .date)
        } footer: {
            Text("Both days are included. Results are counted on UTC days.")
        }
    }
}

// MARK: - Compare

struct CampaignCompareView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var ids: [String] = []
    @State private var from = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var to = Date.now
    @State private var metric = "open_rate"
    @State private var fetch = AnalyticsFetch()

    private struct Key: Equatable { let ids: [String]; let from: String; let to: String; let org: String? }
    private let metrics = [("open_rate", "Open rate"), ("click_rate", "Click rate"), ("reply_rate", "Reply rate"), ("bounce_rate", "Bounce rate")]

    var body: some View {
        List {
            Section {
                WorkspaceSelection(title: "Campaigns", source: env.session.analyticsCampaignSource, multiple: true, selected: $ids)
            } footer: {
                Text((ids.count > 10 ? "Only the first 10 are compared." : "Pick two or more to compare.") + env.session.analyticsCampaignNote)
            }
            DateWindow(from: $from, to: $to)
            AnalyticsIssue(fetch) { Task { await load() } }
            if let rows = fetch.value?.rows("campaigns"), !ids.isEmpty {
                Section {
                    Picker("Metric", selection: $metric) {
                        ForEach(metrics, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.segmented)
                    let title = metrics.first { $0.0 == metric }?.1 ?? ""
                    // Only rates with a real denominator are drawn; a missing or untracked one is never a zero bar.
                    let drawn: [(name: String, value: Double)] = rows.compactMap { row in
                        CompareRate(row, metric).value.map { (name: row.text("name"), value: $0) }
                    }
                    if drawn.isEmpty {
                        Text("No campaign here has a \(title.lowercased()) to draw.").foregroundStyle(.secondary)
                    } else {
                        Chart(Array(drawn.enumerated()), id: \.offset) { _, bar in
                            BarMark(x: .value(title, bar.value), y: .value("Campaign", bar.name))
                                .foregroundStyle(WTheme.accentDeep)
                                .annotation(position: .trailing) { Text(percent(String(bar.value))).font(.caption2).monospacedDigit() }
                        }
                        .chartXAxisLabel("%")
                        .frame(height: CGFloat(drawn.count) * 44 + 24)
                        .accessibilityLabel("\(title) by campaign")
                        .accessibilityValue(rows.map { "\($0.text("name")): \(CompareRate($0, metric).spoken)" }.joined(separator: "; "))
                    }
                    let left = rows.filter { CompareRate($0, metric).value == nil }
                    if !drawn.isEmpty, !left.isEmpty {
                        Text("Not drawn: " + left.map { "\($0.text("name")) (\(CompareRate($0, metric).label))" }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Details") {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.text("name")).font(.body.weight(.medium))
                                Spacer()
                                Text(row.text("status").workspaceLabel).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(Self.details(row))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(row.text("name")), \(row.text("status").workspaceLabel). " + Self.details(row, spoken: true))
                    }
                }
            } else if ids.isEmpty {
                Section { Text("Choose campaigns to compare.").foregroundStyle(.secondary) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Compare campaigns")
        .onChange(of: env.session.currentOrgID) { ids = [] }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(ids: ids, from: AnalyticsDates.day(from), to: AnalyticsDates.day(to), org: AnalyticsAccess(session: env.session).context)) { await load() }
        .refreshable { await load() }
    }

    private static func details(_ row: WorkspaceDocument, spoken: Bool = false) -> String {
        let sent = Int(row.text("emails_sent")).map { "\($0.formatted()) sent" } ?? "Sends unknown"
        let parts = [("open_rate", "open"), ("click_rate", "click"), ("reply_rate", "reply"), ("bounce_rate", "bounce")].map { key, noun in
            let rate = CompareRate(row, key)
            return rate.value == nil ? "\(noun) \(spoken ? rate.spoken : rate.label)" : "\(spoken ? rate.spoken : rate.label) \(noun)"
        }
        return ([sent] + parts).joined(separator: spoken ? ", " : " · ")
    }

    private func load() async {
        guard !ids.isEmpty else { fetch.reset(); return }
        await fetch.load(env.api, "analytics/campaigns/compare", query: [
            "ids": ids.prefix(10).joined(separator: ","), "from": AnalyticsDates.day(from), "to": AnalyticsDates.day(to),
        ])
    }
}

/// A compare rate over its real denominator (tracked sends for opens and clicks, all sends otherwise); no denominator means no rate, never zero.
private struct CompareRate {
    let value: Double?
    let label: String
    let spoken: String

    init(_ row: WorkspaceDocument, _ metric: String) {
        let sent = Int(row.text("emails_sent"))
        let trackedKey: String? = switch metric {
        case "open_rate": "open_tracked_sent"
        case "click_rate": "click_tracked_sent"
        default: nil
        }
        // An older server sends no tracked count; its rate is then of all sends.
        let tracked = trackedKey.flatMap { Int(row.text($0)) }
        let base = tracked ?? sent
        let rate = Double(row.text(metric))
        if let base, base <= 0 {
            value = nil
            if trackedKey != nil, tracked == 0, (sent ?? 0) > 0 {
                label = "not tracked"
                spoken = "not tracked"
            } else {
                label = "–"
                spoken = "no sends"
            }
            return
        }
        guard let rate else {
            value = nil
            label = "–"
            spoken = "unknown"
            return
        }
        value = rate
        let shown = percent(String(rate))
        if let tracked, let sent, tracked < sent {
            label = "\(shown) of \(tracked.formatted()) tracked"
            spoken = "\(shown), of \(tracked.formatted()) tracked sends"
        } else {
            label = shown
            spoken = shown
        }
    }
}

// MARK: - Campaign trends

struct CampaignTrendsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var campaign: [String] = []
    @State private var from = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var to = Date.now
    @State private var hourDay = Date.now
    @State private var summary = AnalyticsFetch()
    @State private var daily = AnalyticsFetch()
    @State private var hourly = AnalyticsFetch()
    @State private var series: Set<String> = ["sent", "opens", "replies"]

    private struct Key: Equatable { let id: String; let from: String; let to: String; let org: String? }
    private struct HourKey: Equatable { let id: String; let day: String; let org: String? }
    private let allSeries = [("sent", "Sent"), ("opens", "Opens"), ("clicks", "Clicks"), ("replies", "Replies")]

    private var id: String { campaign.first ?? "" }

    var body: some View {
        List {
            Section {
                WorkspaceSelection(title: "Campaign", source: env.session.analyticsCampaignSource, selected: $campaign)
            } footer: {
                if !env.session.analyticsCampaignNote.isEmpty { Text(env.session.analyticsCampaignNote.trimmingCharacters(in: .whitespaces)) }
            }
            if !id.isEmpty {
                DateWindow(from: $from, to: $to)
                AnalyticsIssue(failure: summary.failure ?? daily.failure) { Task { await load() } }
                if let value = summary.value {
                    let totals = value.object("summary")
                    Section("Summary") {
                        WorkspaceBreakdown(record: totals)
                    }
                    let steps = value.rows("steps")
                    if !steps.isEmpty {
                        Section("Steps") {
                            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                                DisclosureGroup(step.firstText(["name", "subject", "title"], fallback: "Step \(index + 1)")) {
                                    WorkspaceBreakdown(record: step)
                                }
                            }
                        }
                    }
                }
                if let rows = daily.value?.rows("data") {
                    Section {
                        HStack {
                            ForEach(allSeries, id: \.0) { key, title in
                                Toggle(title, isOn: Binding(
                                    get: { series.contains(key) },
                                    set: { if $0 { series.insert(key) } else { series.remove(key) } }
                                ))
                                .toggleStyle(.button)
                                .font(.caption)
                            }
                        }
                        if rows.isEmpty {
                            Text("No activity in this range.").foregroundStyle(.secondary)
                        } else {
                            Chart {
                                ForEach(Array(rows.enumerated()), id: \.offset) { _, day in
                                    ForEach(allSeries.filter { series.contains($0.0) }, id: \.0) { key, title in
                                        LineMark(x: .value("Date", AnalyticsDates.parseDay(day.text("date")) ?? .now, unit: .day),
                                                 y: .value(title, day.int(key)))
                                            .foregroundStyle(by: .value("Series", title))
                                    }
                                }
                            }
                            .frame(height: 200)
                            .accessibilityLabel("Daily campaign activity")
                            .accessibilityValue(rows.map { day in
                                day.text("date") + ": " + allSeries.filter { series.contains($0.0) }.map { "\(day.int($0.0)) \($0.1.lowercased())" }.joined(separator: ", ")
                            }.joined(separator: "; "))
                        }
                    } header: {
                        Text("Daily")
                    }
                }
                Section {
                    DatePicker("Day", selection: $hourDay, in: ...Date.now, displayedComponents: .date)
                    AnalyticsIssue(hourly) { Task { await loadHourly() } }
                    if let hours = hourly.value?.rows("data") {
                        if hours.allSatisfy({ $0.int("sent") + $0.int("opens") + $0.int("replies") + $0.int("clicks") == 0 }) {
                            Text("No activity on this day.").foregroundStyle(.secondary)
                        } else {
                            Chart(Array(hours.enumerated()), id: \.offset) { _, hour in
                                BarMark(x: .value("Hour", hour.int("hour")), y: .value("Sent", hour.int("sent")))
                                    .foregroundStyle(WTheme.accentDeep.opacity(0.5))
                                BarMark(x: .value("Hour", hour.int("hour")), y: .value("Replies", hour.int("replies")))
                                    .foregroundStyle(WTheme.positive)
                            }
                            .chartXScale(domain: 0 ... 23)
                            .frame(height: 160)
                            .accessibilityLabel("Sends and replies by hour")
                            .accessibilityValue(hours.filter { $0.int("sent") + $0.int("replies") > 0 }
                                .map { "\($0.int("hour")):00, \($0.int("sent")) sent, \($0.int("replies")) replies" }.joined(separator: "; "))
                        }
                    }
                } header: {
                    Text("By hour")
                } footer: {
                    Text("Hours are in UTC.")
                }
            } else {
                Section { Text("Choose a campaign to see its trends.").foregroundStyle(.secondary) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Campaign trends")
        .onChange(of: env.session.currentOrgID) { campaign = [] }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(id: id, from: AnalyticsDates.day(from), to: AnalyticsDates.day(to), org: AnalyticsAccess(session: env.session).context)) { await load() }
        .task(id: HourKey(id: id, day: AnalyticsDates.day(hourDay), org: AnalyticsAccess(session: env.session).context)) { await loadHourly() }
        .refreshable {
            await load()
            await loadHourly()
        }
    }

    private func load() async {
        guard !id.isEmpty else { summary.reset(); daily.reset(); return }
        let range: [String: String?] = ["from": AnalyticsDates.day(from), "to": AnalyticsDates.day(to)]
        let context = AnalyticsAccess(session: env.session).context
        async let totals: Void = summary.load(env.api, "analytics/campaigns/\(id)", query: range, context: context)
        async let days: Void = daily.load(env.api, "analytics/campaigns/\(id)/daily", query: range, context: context)
        _ = await (totals, days)
    }

    private func loadHourly() async {
        guard !id.isEmpty else { hourly.reset(); return }
        await hourly.load(env.api, "analytics/campaigns/\(id)/hourly", query: ["date": AnalyticsDates.day(hourDay)], context: AnalyticsAccess(session: env.session).context)
    }
}

// MARK: - Direct mail

struct DirectMailAnalyticsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var period = "7d"
    @State private var fetch = AnalyticsFetch()

    private struct Key: Equatable { let period: String; let org: String? }

    var body: some View {
        AnalyticsWorkspaceGate(title: "Direct mail") { report }
    }

    private var report: some View {
        List {
            Section {
                Picker("Period", selection: $period) {
                    Text("7 days").tag("7d")
                    Text("30 days").tag("30d")
                    Text("90 days").tag("90d")
                }
                .pickerStyle(.segmented)
            }
            AnalyticsIssue(fetch) { Task { await load() } }
            if let value = fetch.value {
                let volume = value.object("volume")
                Section("Volume") {
                    ClientReportMetric("Sent", volume.int("sent"))
                    ClientReportMetric("Received", volume.int("received"))
                    ClientReportMetric("Threads started", volume.int("threads_started"))
                    ClientReportMetric("Replied", volume.int("replied"), rate: volume.text("reply_rate"))
                    ClientReportMetric("Bounced", volume.int("bounced"))
                    if volume.int("median_reply_minutes") > 0 {
                        LabeledContent("Median reply time", value: Duration.seconds(volume.int("median_reply_minutes") * 60)
                            .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2)))
                    }
                }
                let tracking = value.object("tracking")
                Section {
                    LabeledContent("Mailboxes tracking", value: "\(tracking.int("mailboxes_opted_in")) of \(tracking.int("mailboxes_total"))")
                    ClientReportMetric("Tracked sends", tracking.int("tracked_sent"))
                    ClientReportMetric("Opened", tracking.int("opened"), rate: tracking.text("open_rate"))
                    ClientReportMetric("Machine opens", tracking.int("machine_opened"))
                    ClientReportMetric("Clicked", tracking.int("clicked"), rate: tracking.text("click_rate"))
                } header: {
                    Text("Tracking")
                } footer: {
                    Text("Only mailboxes that opted in to direct mail tracking are counted. Machine opens are excluded from the open rate.")
                }
                let days = value.rows("daily_trend")
                if !days.isEmpty {
                    Section("Daily") {
                        Chart {
                            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                                ForEach([("sent", "Sent"), ("received", "Received")], id: \.0) { key, title in
                                    BarMark(x: .value("Date", AnalyticsDates.parseDay(day.text("date")) ?? .now, unit: .day),
                                            y: .value(title, day.int(key)))
                                        .foregroundStyle(by: .value("Series", title))
                                        .position(by: .value("Series", title))
                                }
                            }
                        }
                        .frame(height: 180)
                        .accessibilityLabel("Direct mail sent and received per day")
                        .accessibilityValue(days.map { "\($0.text("date")): \($0.int("sent")) sent, \($0.int("received")) received" }.joined(separator: "; "))
                    }
                }
                let mailboxes = value.rows("mailboxes")
                if !mailboxes.isEmpty {
                    Section("Mailboxes") {
                        ForEach(Array(mailboxes.enumerated()), id: \.offset) { _, box in
                            WorkspaceRow(box.text("email"), box.flag("track_direct_mail") ? "Tracking on" : "Tracking off",
                                         value: "\(box.int("sent")) / \(box.int("received"))")
                                .accessibilityValue("\(box.int("sent")) sent, \(box.int("received")) received")
                        }
                    }
                }
                let contacts = value.rows("top_contacts")
                if !contacts.isEmpty {
                    Section("Top contacts") {
                        ForEach(Array(contacts.enumerated()), id: \.offset) { _, contact in
                            WorkspaceRow(contact.text("email"), ClientReportDates.parse(contact.text("last_at"))
                                .map { "Last " + $0.formatted(.relative(presentation: .named)) } ?? "",
                                         value: "\(contact.int("sent")) / \(contact.int("received"))")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if fetch.value == nil && fetch.issue == nil { ProgressView() } }
        .navigationTitle("Direct mail")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(period: period, org: AnalyticsAccess(session: env.session).context)) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        await fetch.load(env.api, "analytics/direct", query: ["period": period], context: AnalyticsAccess(session: env.session).context)
    }
}

// MARK: - Warmup placement

extension WorkspaceSource {
    /// Mailboxes from the analytics health list, readable on View analytics alone (`GET emails` also needs View campaigns).
    static let analyticsMailboxes = Self(query: .init("analytics/accounts", query: ["limit": "1000"]), title: "email", lookup: "analytics/accounts")
    /// The busiest campaigns of the last 90 days, for members who can read analytics but not list campaigns.
    static let analyticsTopCampaigns = Self(query: .init("analytics/dashboard", query: ["period": "90d"], key: "top_campaigns"), title: "name")
}

/// Warmup placement for the workspace or one mailbox (`initialMailboxID`): observed partner mailboxes, not a forecast; rates are server percentages.
struct WarmupPlacementView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var mailbox: [String]
    @State private var from = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var to = Date.now
    @State private var fetch = AnalyticsFetch()
    @State private var group = "all"
    @State private var attentionOnly = false
    @State private var showAll = false

    init(initialMailboxID: String? = nil) {
        _mailbox = State(initialValue: initialMailboxID.map { [$0] } ?? [])
    }

    private struct Key: Equatable { let mailbox: String; let from: String; let to: String; let org: String? }
    private static let groups = [("google", "Google"), ("microsoft", "Microsoft"), ("yahoo", "Yahoo & AOL"), ("other", "Other providers")]
    private static let pageSize = 25

    var body: some View {
        AnalyticsWorkspaceGate(title: "Warmup placement") { list }
            .navigationTitle("Warmup placement")
            .navigationBarTitleDisplayMode(.inline)
    }

    private var list: some View {
        List {
            Section {
                WorkspaceSelection(title: "Mailbox", source: .analyticsMailboxes, selected: $mailbox)
                if !mailbox.isEmpty {
                    Button("Show every mailbox", systemImage: "tray.2") { mailbox = [] }
                }
            } footer: {
                Text(mailbox.isEmpty ? "Showing every mailbox in the workspace." : "Showing one mailbox.")
            }
            DateWindow(from: $from, to: $to)
            AnalyticsIssue(fetch) { Task { await load() } }
            if let value = fetch.value {
                let present = Self.groups.filter { g in value.rows("providers").contains { $0.text("group") == g.0 && ($0.int("observed_receipts") > 0 || $0.int("delivered") > 0) } }
                rateSection(value.object("rate"))
                if present.count > 1 {
                    Section {
                        Picker("Recipient provider", selection: $group) {
                            Text("All hosts").tag("all")
                            ForEach(present, id: \.0) { Text($0.1).tag($0.0) }
                        }
                    } footer: {
                        Text("Narrows the daily placement and totals to one recipient group. Sends are not split by provider.")
                    }
                }
                let active = present.contains { $0.0 == group } ? group : "all"
                dailySections(value.rows("daily"), group: active, rate: value.object("rate"))
                if active == "all" {
                    summarySection(value.object("summary"), title: "Every host in this range")
                } else if let provider = value.rows("providers").first(where: { $0.text("group") == active }) {
                    summarySection(provider, title: "\(Self.groupLabel(active)) in this range")
                }
                providersSection(value.rows("providers"))
                mailboxesSection(value.rows("mailboxes"), days: value.rows("daily").map { $0.text("date") })
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if fetch.value == nil && fetch.failure == nil { ProgressView() } }
        .task(id: Key(mailbox: mailbox.first ?? "", from: AnalyticsDates.day(from), to: AnalyticsDates.day(to), org: AnalyticsAccess(session: env.session).context)) { await load() }
        .onChange(of: env.session.currentOrgID) { mailbox = [] }
        .refreshable { await load() }
    }

    private static func groupLabel(_ group: String) -> String {
        groups.first { $0.0 == group }?.1 ?? group.workspaceLabel
    }

    // MARK: Metric

    /// A metric's value on the percent scale, whichever unit the server named.
    private static func metricPercent(_ raw: String, unit: String) -> Double? {
        guard let value = Double(raw) else { return nil }
        return unit == "fraction" ? value * 100 : value
    }

    private static func pct(_ value: Double?) -> String {
        guard let value else { return "–" }
        return value.formatted(.number.precision(.fractionLength(0 ... 1))) + "%"
    }

    /// The non-spam share with its numerator and denominator and, when supplied, the independence-based Wilson 95% interval.
    @ViewBuilder
    private func metricRows(_ metric: WorkspaceDocument) -> some View {
        if !metric.isEmpty {
            let unit = metric.text("unit", "percent")
            LabeledContent("Not in spam") {
                Text("\(metric.int("numerator").formatted()) of \(metric.int("denominator").formatted()) classified")
                    .monospacedDigit()
            }
            let interval = metric.object("wilson_95_independence_interval")
            if !interval.isEmpty,
               let lower = Self.metricPercent(interval.text("lower"), unit: unit),
               let upper = Self.metricPercent(interval.text("upper"), unit: unit) {
                LabeledContent("Wilson 95% interval") {
                    Text("\(Self.pct(lower)) to \(Self.pct(upper))").monospacedDigit()
                }
                .accessibilityHint("Assumes each receipt is independent. Repeated observations of the same partners are correlated, so the true uncertainty is wider.")
            }
            if metric.int("unresolved") > 0 {
                LabeledContent("Unclassified", value: metric.int("unresolved").formatted())
            }
        }
    }

    // MARK: Headline

    @ViewBuilder private func rateSection(_ rate: WorkspaceDocument) -> some View {
        let rated = !rate.text("inbox_rate").isEmpty
        Section {
            LabeledContent("Not in spam") {
                Text(rated ? percent(rate.text("inbox_rate")) : "Collecting, \(rate.int("delivered")) of \(rate.int("min_sample", 20)) needed")
                    .monospacedDigit()
                    .foregroundStyle(rated ? WTheme.ink : WTheme.inkSecondary)
            }
            if !rate.text("band").isEmpty { LabeledContent("Band", value: Self.bandLabel(rate.text("band"))) }
            ClientReportMetric("Classified receipts", rate.int("delivered"))
            ClientReportMetric("Primary inbox", rate.int("inbox"))
            ClientReportMetric("Tabs", rate.int("tabs"))
            ClientReportMetric("Spam", rate.int("spam"))
            metricRows(rate.object("metric"))
            if rate.int("other_delivered") > 0 {
                LabeledContent("Other mail hosts") {
                    Text("\(rate.int("other_delivered")) received" + (rate.text("other_inbox_rate").isEmpty ? "" : " · \(percent(rate.text("other_inbox_rate"))) not in spam"))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Last \(rate.int("window_days", 7)) days at Google, Microsoft and Yahoo")
        } footer: {
            Text("Primary inbox and tabs over classified receipts, shown once at least \(rate.int("min_sample", 20)) are verified. Other hosts run their own filters, so they are shown and never counted. The Wilson interval assumes independent receipts, which repeated partners are not. These are controlled observations of warmup mail, not where other mail will land.")
        }
    }

    private static func bandLabel(_ band: String) -> String {
        switch band {
        case "good": "Good (90% or more)"
        case "fair": "Fair"
        case "poor": "Poor"
        case "collecting": "Collecting"
        case "none": "No receipts"
        default: band.workspaceLabel
        }
    }

    // MARK: Daily

    /// One day's counts for the chosen recipient group; the whole day when no group is chosen.
    private func dayCounts(_ day: WorkspaceDocument, group: String) -> (inbox: Int, tabs: Int, spam: Int) {
        guard group != "all" else { return (day.int("inbox"), day.int("tabs"), day.int("spam")) }
        let g = day.rows("groups").first { $0.text("group") == group } ?? [:]
        return (g.int("inbox"), g.int("tabs"), g.int("spam"))
    }

    @ViewBuilder private func dailySections(_ allDays: [WorkspaceDocument], group: String, rate: WorkspaceDocument) -> some View {
        let rolling = allDays.filter { !$0.text("rolling_inbox_rate").isEmpty }
        if group == "all" {
            Section {
                if rolling.isEmpty {
                    Text("No day in this range reached the \(rate.int("min_sample", 20))-receipt floor at the major providers yet.")
                        .foregroundStyle(.secondary)
                } else {
                    Chart {
                        ForEach(Array(allDays.enumerated()), id: \.offset) { _, day in
                            if let value = Double(day.text("rolling_inbox_rate")), let date = AnalyticsDates.parseDay(day.text("date")) {
                                LineMark(x: .value("Date", date, unit: .day), y: .value("Not in spam", value))
                                    .foregroundStyle(WTheme.positive)
                                PointMark(x: .value("Date", date, unit: .day), y: .value("Not in spam", value))
                                    .foregroundStyle(WTheme.positive)
                                    .symbolSize(14)
                            }
                        }
                    }
                    .chartYScale(domain: 0 ... 100)
                    .chartYAxis { AxisMarks(values: [0, 50, 100]) { value in AxisGridLine(); AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") } } }
                    .frame(height: 160)
                    .accessibilityLabel("Trailing \(rate.int("window_days", 7))-day share not in spam, per day")
                    .accessibilityValue(allDays.map { "\($0.text("date")): " + ($0.text("rolling_inbox_rate").isEmpty ? "below the sample floor" : percent($0.text("rolling_inbox_rate"))) }.joined(separator: "; "))
                }
            } header: {
                Text("Trailing share not in spam")
            } footer: {
                Text("Each point is the trailing \(rate.int("window_days", 7)) days at the major providers ending that day. Days below the sample floor have no point.")
            }
        }
        let shown = allDays.filter { let c = dayCounts($0, group: group); return c.inbox + c.tabs + c.spam > 0 }
        Section {
            if shown.isEmpty {
                Text("No classified receipts in this range\(group == "all" ? "" : " at \(Self.groupLabel(group))"). No observations doesn't prove mail failed to arrive.")
                    .foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, day in
                        let c = dayCounts(day, group: group)
                        ForEach([("Inbox", c.inbox), ("Tabs", c.tabs), ("Spam", c.spam)], id: \.0) { title, count in
                            BarMark(x: .value("Date", AnalyticsDates.parseDay(day.text("date")) ?? .now, unit: .day),
                                    y: .value("Receipts", count))
                                .foregroundStyle(by: .value("Placement", title))
                        }
                    }
                }
                .chartForegroundStyleScale(["Inbox": WTheme.positive, "Tabs": WTheme.accentDeep, "Spam": WTheme.negative])
                .frame(height: 170)
                .accessibilityLabel("Where warmup mail landed each day")
                .accessibilityValue(shown.map { day in
                    let c = dayCounts(day, group: group)
                    return "\(day.text("date")): \(c.inbox) inbox, \(c.tabs) tabs, \(c.spam) spam"
                }.joined(separator: "; "))
            }
        } header: {
            Text(group == "all" ? "Daily placement" : "Daily placement at \(Self.groupLabel(group))")
        } footer: {
            Text("Every host, by UTC day. Days with no classified receipts are left out of the chart.")
        }
    }

    // MARK: Totals

    @ViewBuilder private func summarySection(_ summary: WorkspaceDocument, title: String) -> some View {
        Section {
            if summary["sent"] != nil { ClientReportMetric("Warmup sent", summary.int("sent")) }
            ClientReportMetric("Observed receipts", summary.int("observed_receipts", summary.int("delivered")))
            ClientReportMetric("Classified", summary.int("delivered"))
            ClientReportMetric("Primary inbox", summary.int("inbox"))
            ClientReportMetric("Tabs", summary.int("tabs"))
            ClientReportMetric("Spam", summary.int("spam"), rate: summary.text("spam_rate"))
            if !summary.text("inbox_rate").isEmpty {
                LabeledContent("Not in spam", value: percent(summary.text("inbox_rate")))
            }
            metricRows(summary.object("non_spam_metric"))
            if summary.int("unknown") > 0 { ClientReportMetric("Folder not known", summary.int("unknown")) }
            if summary.int("archived") > 0 { ClientReportMetric("Archived", summary.int("archived")) }
            if summary.int("custom") > 0 { ClientReportMetric("Other folders", summary.int("custom")) }
            if summary.int("unconfirmed") > 0 { ClientReportMetric("Not seen 24h after sending", summary.int("unconfirmed")) }
            if summary.int("rescued") > 0 {
                LabeledContent("Moved out of spam") {
                    Text("\(summary.int("rescue_confirmed")) of \(summary.int("rescued")) confirmed").monospacedDigit()
                }
                if summary.int("rescue_failed") + summary.int("rescue_missing") + summary.int("rescue_unreported") > 0 {
                    Text("\(summary.int("rescue_failed")) refused · \(summary.int("rescue_missing")) gone · \(summary.int("rescue_unreported")) not reported yet")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if summary.int("legacy_uninstrumented_receipts") > 0 {
                LabeledContent("Older receipts") {
                    Text("\(summary.int("legacy_uninstrumented_receipts")) without first-folder detail").monospacedDigit()
                }
            }
        } header: {
            Text(title)
        } footer: {
            Text("Classified receipts are those whose recipient's sync saw them land in the inbox, a tab or spam. Unclassified ones (archived, other folders, folder not known) are counted apart and left out of the share. Older receipts were classified before the first folder a message landed in was recorded. Sent mail never seen is not counted as placed.")
        }
    }

    // MARK: Providers

    @ViewBuilder private func providersSection(_ providers: [WorkspaceDocument]) -> some View {
        if !providers.isEmpty {
            Section {
                ForEach(Array(providers.enumerated()), id: \.offset) { _, provider in
                    DisclosureGroup {
                        ForEach(Array(provider.rows("hosts").enumerated()), id: \.offset) { _, host in
                            WorkspaceRow(host.text("host"), placementLine(host), value: shareText(host))
                        }
                        if provider.rows("hosts").isEmpty { Text("No host detail.").foregroundStyle(.secondary) }
                    } label: {
                        WorkspaceRow(Self.groupLabel(provider.text("group")), placementLine(provider), value: shareText(provider))
                    }
                }
            } header: {
                Text("By recipient provider")
            } footer: {
                Text("Partner selection reads these per mail host: a mailbox landing in spam at one host is sent fewer partners there until it recovers, and never cut off entirely.")
            }
        }
    }

    // MARK: Mailboxes

    @ViewBuilder private func mailboxesSection(_ boxes: [WorkspaceDocument], days: [String]) -> some View {
        if !boxes.isEmpty {
            let attention = boxes.filter { ["poor", "fair"].contains($0.object("rate").text("band")) }
            let listed = attentionOnly ? attention : boxes
            let visible = showAll ? listed : Array(listed.prefix(Self.pageSize))
            Section {
                Toggle("Below 90% only" + (attention.isEmpty ? "" : " · \(attention.count)"), isOn: $attentionOnly)
                if listed.isEmpty {
                    Text("Every mailbox is at 90% or better, or still collecting.").foregroundStyle(.secondary)
                }
                ForEach(Array(visible.enumerated()), id: \.offset) { _, box in
                    let boxRate = box.object("rate")
                    Button {
                        mailbox = [box.text("email_account_id")]
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            WorkspaceRow(box.text("email"),
                                         [Self.bandLabel(boxRate.text("band")), "\(box.int("delivered")) classified", "\(box.int("spam")) spam"].filter { !$0.isEmpty }.joined(separator: " · "),
                                         value: boxRate.text("inbox_rate").isEmpty ? "–" : percent(boxRate.text("inbox_rate")))
                            MailboxRateTrend(values: box["daily_inbox_rate"]?.items.map { Double($0.text) } ?? [], days: days)
                        }
                    }
                    .tint(WTheme.ink)
                    .disabled(box.text("email_account_id").isEmpty)
                    .accessibilityHint("Shows this mailbox only")
                }
                if listed.count > Self.pageSize {
                    Button(showAll ? "Show fewer" : "Show all \(listed.count)") { withAnimation { showAll.toggle() } }
                }
            } header: {
                Text("Mailboxes, lowest rate first")
            } footer: {
                Text("The rate is each mailbox's last 7 days at the major providers; a dash means it hasn't reached the sample floor. The line is its daily share in this range, with a gap on days it had no classified receipts.")
            }
        }
    }

    private func placementLine(_ row: WorkspaceDocument) -> String {
        "\(row.int("inbox")) inbox · \(row.int("tabs")) tabs · \(row.int("spam")) spam"
    }

    /// The server's share for the row; a dash with no classified receipts.
    private func shareText(_ row: WorkspaceDocument) -> String {
        row.text("inbox_rate").isEmpty ? "–" : percent(row.text("inbox_rate"))
    }

    private func load() async {
        var query: [String: String?] = ["from": AnalyticsDates.day(from), "to": AnalyticsDates.day(to)]
        if let id = mailbox.first { query["email_id"] = id }
        await fetch.load(env.api, "analytics/warmup/placement", query: query, context: AnalyticsAccess(session: env.session).context)
    }
}

/// A mailbox's daily share not in spam, broken at days with no classified receipts instead of drawn through them.
private struct MailboxRateTrend: View {
    let values: [Double?]
    let days: [String]

    private struct Point: Identifiable {
        let index: Int
        let segment: Int
        let value: Double
        var id: Int { index }
    }

    private var points: [Point] {
        var out: [Point] = []
        var segment = 0
        var previousPresent = false
        for (index, value) in values.enumerated() {
            if let value {
                if !previousPresent { segment += 1 }
                out.append(Point(index: index, segment: segment, value: value))
                previousPresent = true
            } else {
                previousPresent = false
            }
        }
        return out
    }

    var body: some View {
        let points = points
        if points.count > 1 {
            Chart(points) { point in
                LineMark(x: .value("Day", point.index), y: .value("Not in spam", point.value), series: .value("Run", point.segment))
                    .foregroundStyle(WTheme.positive)
                PointMark(x: .value("Day", point.index), y: .value("Not in spam", point.value))
                    .foregroundStyle(WTheme.positive)
                    .symbolSize(8)
            }
            .chartXScale(domain: 0 ... max(1, values.count - 1))
            .chartYScale(domain: 0 ... 100)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 28)
            .accessibilityLabel("Daily share not in spam")
            .accessibilityValue(values.enumerated().map { index, value in
                (days.indices.contains(index) ? days[index] : "Day \(index + 1)") + ": " + (value.map { "\(Int($0.rounded())) percent" } ?? "no receipts")
            }.joined(separator: "; "))
        } else if let only = points.first {
            Text("One day with receipts: \(Int(only.value.rounded()))%")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Inbox tagging

struct InboxTaggingReviewView: View {
    @State private var needsReview = false

    var body: some View {
        AnalyticsWorkspaceGate(title: "Inbox tagging") { report }
    }

    private var report: some View {
        WorkspaceScreen("Inbox tagging", WorkspaceQuery("analytics/inbox-tagging", query: ["limit": "50", "needs_review": needsReview ? "true" : "false"])) { page, _ in
            Section {
                Toggle("Needs review only", isOn: $needsReview)
            } footer: {
                Text("What the classifier decided, how sure it was, and what it was allowed to do. Which actions run is set under Sending.")
            }
            if !page.root.flag("enabled", true) {
                Section {
                    Label("Classification is off on this server. An operator has to turn it on, because it sends message content to the configured classifier. Follow-up labels based on timing still run.", systemImage: "tag.slash")
                        .foregroundStyle(.secondary)
                }
            }
            let summary = page.root.object("summary")
            if !summary.isEmpty {
                Section("Summary") {
                    ClientReportMetric("Classified", summary.int("total"))
                    ClientReportMetric("Needs review", summary.int("needs_review"))
                    ClientReportMetric("Decided offline", summary.int("from_offline"))
                    ClientReportMetric("Actions taken", summary.int("acted"))
                }
            }
            Section("Recent decisions") {
                WorkspaceRows(page.rows, empty: needsReview ? "Nothing needs review." : page.root.flag("enabled", true)
                    ? "Nothing classified yet. Inbound mail is labelled as it arrives; your own sends are never classified."
                    : "Nothing classified yet.") { row in
                    InboxTagDecisionRow(row: row)
                }
            }
        }
    }
}

/// One classifier verdict, in the terms the review page uses; the raw answers are never shown.
private struct InboxTagDecisionRow: View {
    let row: WorkspaceDocument

    /// Mirrors ConfFloor and ReturnDateFloor in internal/app/inboxtag/policy.go.
    private static let confidenceFloor = 0.70
    private static let returnDateFloor = 0.40
    private static let actionLabel = ["hold": "Hold the sender", "stop": "Stop the sequence", "task": "Open a task", "suppress": "Suppress the sender"]

    var body: some View {
        DisclosureGroup {
            if let when = Self.moment(row.text("created_at")) { LabeledContent("Decided", value: when) }
            if row.flag("needs_review") {
                Text(reviewReason).font(.subheadline).foregroundStyle(WTheme.warning)
            }
            LabeledContent("Kind", value: kindTitle)
            LabeledContent("Kind confidence", value: Self.confidence(row.text("kind_confidence")))
            if !row.text("intent").isEmpty {
                LabeledContent("Reply intent", value: row.text("intent").workspaceLabel)
                LabeledContent("Intent confidence", value: Self.confidence(row.text("intent_confidence")))
            }
            LabeledContent("Relevance", value: row["relevance"] == nil ? "Unknown" : "\(row.int("relevance")) of 100")
            LabeledContent("Priority", value: row.text("priority").isEmpty ? "None" : row.text("priority").workspaceLabel)
            if let back = returnDate {
                LabeledContent("Back in office", value: back.day)
                Text(back.note).font(.caption).foregroundStyle(.secondary)
            }
            if row.strings("labels").isEmpty {
                LabeledContent("Labels", value: "None")
            } else {
                ForEach(row.strings("labels"), id: \.self) { label in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.subheadline.weight(.medium))
                        if let meaning = UniboxRail.labelMeanings[label.lowercased()] {
                            Text(meaning).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if !row.strings("actions").isEmpty {
                LabeledContent("Allowed to", value: row.strings("actions").map { Self.actionLabel[$0] ?? $0.workspaceLabel }.joined(separator: ", "))
            }
            LabeledContent("Decided by", value: source)
            if row.int("input_tokens") > 0 {
                LabeledContent("Input tokens", value: row.int("input_tokens").formatted())
            }
            // The conversation by its thread key, or the message id of an unthreaded message.
            if let key = AppLinkParser.threadKey(row.text("thread_id").isEmpty ? row.text("message_id") : row.text("thread_id")) {
                AppLinkButton(.thread(key: key)) {
                    Label("Open conversation", systemImage: "bubble.left.and.bubble.right")
                }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(kindTitle).font(.body.weight(.medium))
                    Text([row.text("intent").workspaceLabel, row.text("priority").workspaceLabel,
                          row["relevance"] == nil ? "" : "Relevance \(row.int("relevance"))",
                          Self.moment(row.text("created_at")) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if row.flag("needs_review") {
                    Image(systemName: "exclamationmark.bubble").foregroundStyle(WTheme.warning).accessibilityLabel("Needs review")
                }
            }
        }
    }

    private var kindTitle: String { row.text("kind").isEmpty ? "Unknown kind" : row.text("kind").workspaceLabel }

    private var source: String {
        switch row.text("kind_source") {
        case "header": "Rules on this server, no model call"
        case "model": row.text("model").isEmpty ? "The classifier model" : "Model \(row.text("model"))"
        case "skipped": "Not classified"
        default: "Unknown"
        }
    }

    private var reviewReason: String {
        let floor = "\(Int(Self.confidenceFloor * 100))%"
        switch row.text("review_reason") {
        case "kind": return "Needs review: the classifier was less than \(floor) sure what kind of message this is, so nothing was acted on."
        case "intent": return "Needs review: the classifier was less than \(floor) sure what this reply wants, so its intent was not acted on."
        case "": return "Needs review: the classifier was not sure about this one."
        default: return "Needs review: \(row.text("review_reason").workspaceLabel)."
        }
    }

    /// The away message's return date, and whether the model read it as the day the sender is back.
    private var returnDate: (day: String, note: String)? {
        let raw = row.text("return_date")
        guard !raw.isEmpty else { return nil }
        let parsed = try? Date.ISO8601FormatStyle().year().month().day().parse(raw)
        let day = parsed?.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: TimeZone(identifier: "UTC") ?? .current)) ?? raw
        guard let sure = Double(row.object("answers").object("return_date").text("noul")) else {
            return (day, "Read from the away message.")
        }
        let percent = "\(Int((sure * 100).rounded()))%"
        return sure < Self.returnDateFloor
            ? (day, "The model doubted this is the return date (\(percent)), so a hold used the workspace's fallback instead.")
            : (day, "Read from the away message and confirmed by the model (\(percent)).")
    }

    /// A 0 to 1 confidence as a whole percentage, or Unknown when the server sent none.
    private static func confidence(_ raw: String) -> String {
        guard let value = Double(raw) else { return "Unknown" }
        return (value * 100).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private static func moment(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        return parsed?.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - Usage

struct UsageOverviewView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var period = "day"
    @State private var fetch = AnalyticsFetch()

    private struct Key: Equatable { let period: String; let org: String? }

    var body: some View {
        AnalyticsWorkspaceGate(title: "Usage") { report }
    }

    private var report: some View {
        List {
            Section {
                Picker("Period", selection: $period) {
                    Text("Today").tag("day")
                    Text("Week").tag("week")
                    Text("Month").tag("month")
                }
                .pickerStyle(.segmented)
            }
            AnalyticsIssue(fetch) { Task { await load() } }
            if let value = fetch.value {
                ForEach([("email_accounts", "Mailboxes"), ("campaigns", "Campaigns"), ("contacts", "Contacts"), ("api", "API")], id: \.0) { key, title in
                    let group = value.object(key)
                    if !group.isEmpty {
                        Section(title) { WorkspaceBreakdown(record: group) }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if fetch.value == nil && fetch.issue == nil { ProgressView() } }
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(period: period, org: AnalyticsAccess(session: env.session).context)) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        await fetch.load(env.api, "analytics/usage", query: ["period": period], context: AnalyticsAccess(session: env.session).context)
    }
}
