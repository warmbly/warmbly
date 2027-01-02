import SwiftUI
import Charts

// Pushed sub-pages of the campaign hub (Leads / Sequence / Senders) plus the
// analytics store the hub's performance section reads. Each page: SkeletonRows
// on first load, stale data during reloads, ErrorStateView on failure,
// EmptyStateView when empty, and a reload on the relevant realtime pulse.

// MARK: - Analytics store (hub performance section)

/// What the overview was read for. Numbers never cross from one key to another.
struct CampaignOverviewKey: Equatable {
    let campaignID: String
    /// The configured server (`APIClient.originKey()`).
    let origin: String
    /// Member, workspace, role, grants and scope (`SessionStore.shellIdentity`).
    let shell: String
    let owner: WorkspaceOwner?
    /// `GET /analytics/campaigns/:id[/daily]` needs view_analytics and is scope-aware.
    let analytics: Bool
    /// The lead counts come from `POST /contacts/search`: view_contacts and full access.
    let leads: Bool
}

/// One independently loaded overview part; a value with an issue is the last report kept through a transient failure.
struct CampaignOverviewSection<Value> {
    var value: Value?
    var issue: String?
    var loading = false
    /// False when the member may not read it; never shown as zero.
    var allowed = true

    /// Settled: read, failed, or not readable.
    var settled: Bool { !allowed || value != nil || issue != nil }
}

/// A window of whole UTC days, both ends included.
struct CampaignTrendWindow: Equatable, Sendable {
    var from: Date
    var to: Date

    /// The longest custom window the trend draws.
    static let maxDays = 366

    var dayCount: Int {
        (CampaignDay.utc.dateComponents([.day], from: from, to: to).day ?? 0) + 1
    }

    /// "Sep 1 – Sep 27, 2026", the year on both ends when they differ.
    var label: String {
        let utc = TimeZone(identifier: "UTC") ?? .gmt
        let sameYear = CampaignDay.utc.component(.year, from: from) == CampaignDay.utc.component(.year, from: to)
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: utc)
        let short = Date.FormatStyle(timeZone: utc).month(.abbreviated).day()
        if from == to { return from.formatted(style) }
        return "\(from.formatted(sameYear ? short : style)) – \(to.formatted(style))"
    }

    /// Why a custom window can't be read, or nil when it can.
    var problem: String? {
        if from > to { return "The first day is after the last day." }
        if to > CampaignDay.today() { return "The last day can't be after today." }
        if dayCount > Self.maxDays { return "Pick a window of at most \(Self.maxDays) days." }
        return nil
    }
}

/// One period's figures, all read from the same sends so they agree with each other and the web; lead progress is current state, read separately.
@MainActor
@Observable
final class CampaignOverviewStore {
    /// The period every figure below was asked for; starts on the remembered preset, else all time.
    private(set) var period: CampaignPeriod = .preset(CampaignPeriodPreset.stored())
    private(set) var summary = CampaignOverviewSection<CampaignPeriodReport>()
    private(set) var daily = CampaignOverviewSection<CampaignDailySeries>()
    private(set) var leads = CampaignOverviewSection<CampaignLeadCounts>()
    /// The server ignored the dates asked for, so its numbers aren't shown under them.
    private(set) var periodUnconfirmed = false
    /// Why there is no daily chart for this period, when it isn't a failure a retry fixes.
    private(set) var dailyUnavailable: String?

    private(set) var key: CampaignOverviewKey?
    @ObservationIgnored private var scope: CampaignWriteScope?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var periodGeneration = 0
    /// The period read running now, so a burst of refreshes asks once and then once more.
    @ObservationIgnored private var inFlight: String?
    @ObservationIgnored private var again = false

    var analytics: CampaignAnalytics? { summary.value?.analytics }
    var leadCounts: CampaignLeadCounts? { leads.value }
    /// The headline numbers have settled, so they count up once.
    var hasLoaded: Bool { summary.settled }

    /// The figures' days have moved on: a preset past UTC midnight, or all time read before today.
    var isOutdated: Bool {
        guard let report = summary.value, case .preset = period else { return false }
        let today = CampaignDay.today()
        if period.isAllTime { return report.covered.map { $0.to < today } ?? false }
        return report.asked != period.window(today: today)
    }

    nonisolated private static func bound<T: Sendable>(_ scope: CampaignWriteScope, _ body: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(scope.identity) {
            try await WorkspaceContext.$owner.withValue(scope.owner) { try await body() }
        }
    }

    /// Reads each permitted section independently; a new campaign or context starts clean, the same one keeps its figures through a transient failure.
    func load(_ api: APIClient, campaignID: String, session: SessionStore) async {
        let access = CampaignAccess(session: session)
        let key = CampaignOverviewKey(campaignID: campaignID, origin: APIClient.originKey(), shell: session.shellIdentity,
                                      owner: session.workspaceOwner, analytics: access.readAnalytics, leads: access.readLeads)
        guard let owner = key.owner else {
            forget()
            return
        }
        generation += 1
        let gen = generation
        let identity = await api.identity
        guard gen == generation, key.owner == session.workspaceOwner, key.shell == session.shellIdentity,
              key.origin == APIClient.originKey() else { return }
        let scope = CampaignWriteScope(owner: owner, identity: identity)
        if key != self.key || scope != self.scope {
            reset()
            self.key = key
            self.scope = scope
        }
        summary.allowed = key.analytics
        daily.allowed = key.analytics
        leads.allowed = key.leads
        async let p: Void = key.analytics ? loadPeriod(api) : ()
        async let l: Void = key.leads ? loadLeads(api, scope: scope, campaignID: campaignID, gen: gen) : ()
        _ = await (p, l)
    }

    /// Reads the campaign again only when its period's days have moved on (UTC midnight, back from background).
    func refreshIfOutdated(_ api: APIClient, campaignID: String, session: SessionStore) async {
        guard isOutdated else { return }
        await load(api, campaignID: campaignID, session: session)
    }

    /// An explicit retry always asks again, even over a read already running.
    func retry(_ api: APIClient, campaignID: String, session: SessionStore) async {
        inFlight = nil
        again = false
        await load(api, campaignID: campaignID, session: session)
    }

    /// Reads every figure for another period. Presets are remembered; a custom range is not.
    func select(_ period: CampaignPeriod, api: APIClient) async {
        guard period != self.period else { return }
        if case let .preset(preset) = period { CampaignPeriodPreset.remember(preset) }
        self.period = period
        inFlight = nil
        again = false
        await loadPeriod(api)
    }

    /// Drops everything, for a sign-out or a workspace the campaign is not in.
    func forget() {
        generation += 1
        reset()
        key = nil
        scope = nil
    }

    private func reset() {
        periodGeneration += 1
        inFlight = nil
        again = false
        summary = .init()
        daily = .init()
        leads = .init()
        periodUnconfirmed = false
        dailyUnavailable = nil
    }

    // MARK: Period reads

    private func loadPeriod(_ api: APIClient) async {
        guard let key, let scope, key.analytics else { return }
        let period = self.period
        let asked = period.window(today: CampaignDay.today())
        let signature = "\(period.id)|\(asked.map { CampaignDay.string($0.from) + "_" + CampaignDay.string($0.to) } ?? "all")"
        if inFlight == signature {
            again = true
            return
        }
        periodGeneration += 1
        let gen = periodGeneration
        inFlight = signature
        // Another period's or yesterday's numbers never sit under this one's label.
        if let shown = summary.value, shown.period != period || shown.asked != asked {
            summary.value = nil
            summary.issue = nil
        }
        if let shown = daily.value, shown.period != period || (asked != nil && shown.window != asked) {
            daily.value = nil
            daily.issue = nil
        }
        periodUnconfirmed = false
        dailyUnavailable = nil
        summary.loading = true
        daily.loading = true
        if let asked {
            async let s: Void = readSummary(api, key: key, scope: scope, period: period, asked: asked, gen: gen)
            async let d: Void = readDaily(api, key: key, scope: scope, period: period, window: asked, gen: gen)
            _ = await (s, d)
        } else {
            await readSummary(api, key: key, scope: scope, period: period, asked: nil, gen: gen)
            if isCurrent(gen, key: key, scope: scope, period: period) {
                if let covered = summary.value?.covered, summary.value?.period == period {
                    if covered.dayCount > CampaignDailySeries.maxDays {
                        daily.value = nil
                        dailyUnavailable = "All time spans \(covered.dayCount.formatted()) days, more than the chart draws. Pick a shorter period to see it day by day."
                    } else {
                        await readDaily(api, key: key, scope: scope, period: period, window: covered, gen: gen)
                    }
                } else if summary.value != nil {
                    daily.value = nil
                    dailyUnavailable = "This server didn't say which days all time covers, so there is no daily chart. Pick a period to see one."
                } else if summary.issue != nil {
                    daily.issue = nil
                    daily.value = nil
                }
            }
        }

        guard isCurrent(gen, key: key, scope: scope, period: period) else { return }
        summary.loading = false
        daily.loading = false
        inFlight = nil
        if again {
            again = false
            await loadPeriod(api)
        }
    }

    /// The answer still belongs on screen: same read, campaign, server, member, access, sign-in and period.
    private func isCurrent(_ gen: Int, key: CampaignOverviewKey, scope: CampaignWriteScope, period: CampaignPeriod) -> Bool {
        gen == periodGeneration && key == self.key && scope == self.scope && period == self.period
            && key.origin == APIClient.originKey()
    }

    private func readSummary(_ api: APIClient, key: CampaignOverviewKey, scope: CampaignWriteScope, period: CampaignPeriod,
                             asked: CampaignTrendWindow?, gen: Int) async {
        let id = key.campaignID
        var query: [String: String?] = [:]
        if let asked {
            query["from"] = CampaignDay.string(asked.from)
            query["to"] = CampaignDay.string(asked.to)
        }
        let sentQuery = query
        do {
            let result: CampaignAnalytics = try await Self.bound(scope) {
                try await api.get("analytics/campaigns/\(id)", query: sentQuery)
            }
            guard isCurrent(gen, key: key, scope: scope, period: period) else { return }
            guard let answered = result.campaignID, answered.caseInsensitiveCompare(id) == .orderedSame else {
                summary.value = nil
                summary.issue = "The server answered for a different campaign."
                return
            }
            let resolved = result.dateRange?.window
            if let asked, resolved != asked {
                // An older server ignores the dates; what it sent is all time, not this period.
                summary.value = nil
                summary.issue = "This server didn't confirm these dates, so its numbers aren't shown under them."
                periodUnconfirmed = true
                return
            }
            let report = CampaignPeriodReport(period: period, asked: asked, covered: asked ?? resolved, analytics: result, readAt: .now)
            withAnimation(.snappy) { summary.value = report }
            summary.issue = nil
        } catch {
            guard isCurrent(gen, key: key, scope: scope, period: period) else { return }
            Self.fail(&summary, error)
        }
    }

    private func readDaily(_ api: APIClient, key: CampaignOverviewKey, scope: CampaignWriteScope, period: CampaignPeriod,
                           window: CampaignTrendWindow, gen: Int) async {
        let id = key.campaignID
        let query: [String: String?] = ["from": CampaignDay.string(window.from), "to": CampaignDay.string(window.to)]
        do {
            let page: CampaignDailyPage = try await Self.bound(scope) {
                try await api.get("analytics/campaigns/\(id)/daily", query: query)
            }
            guard isCurrent(gen, key: key, scope: scope, period: period) else { return }
            switch CampaignDailySeries.points(page, window: window) {
            case let .success(points):
                withAnimation(.snappy) {
                    daily.value = CampaignDailySeries(period: period, window: window, days: points, readAt: .now)
                }
                daily.issue = nil
            case let .failure(problem):
                daily.value = nil
                daily.issue = problem.message
            }
        } catch {
            guard isCurrent(gen, key: key, scope: scope, period: period) else { return }
            Self.fail(&daily, error)
        }
    }

    // MARK: Lead counts (lifetime)

    private func loadLeads(_ api: APIClient, scope: CampaignWriteScope, campaignID: String, gen: Int) async {
        leads.loading = true
        do {
            let counts = try await Self.bound(scope) { try await CampaignsStore.fetchLeadCounts(api, campaignID: campaignID) }
            guard gen == generation else { return }
            if let counts {
                withAnimation(.snappy) { leads.value = counts }
                leads.issue = nil
            } else if leads.value == nil {
                leads.issue = "The lead counts didn't come back."
            }
        } catch {
            guard gen == generation else { return }
            Self.fail(&leads, error)
        }
        leads.loading = false
    }

    /// A transient failure keeps the same report with its issue; a refusal clears it.
    private static func fail<Value>(_ section: inout CampaignOverviewSection<Value>, _ error: Error) {
        switch CampaignReadFailure.classify(error) {
        case .silent:
            return
        case .transient:
            section.issue = section.value == nil
                ? error.localizedDescription
                : "Couldn't refresh, showing the last numbers read. \(error.localizedDescription)"
        case .revoked:
            section.value = nil
            if case let .server(status, _)? = error as? APIError, status == 403 {
                section.allowed = false
                section.issue = nil
            } else {
                section.issue = error.localizedDescription
            }
        }
    }
}

// MARK: - Period picker

/// The single period control (presets, all time, custom) above every figure it governs, with the covered days beneath.
struct CampaignPeriodHeader: View {
    @Environment(AppEnvironment.self) private var env
    let store: CampaignOverviewStore
    @State private var pickingCustom = false

    private var period: CampaignPeriod { store.period }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    EyebrowLabel("Performance")
                    Spacer(minLength: 8)
                    menu
                }
                VStack(alignment: .leading, spacing: 8) {
                    EyebrowLabel("Performance")
                    menu
                }
            }
            Text(caption)
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if store.periodUnconfirmed, !period.isAllTime {
                Button("Show all time instead") { Task { await store.select(.preset(.all), api: env.api) } }
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.borderless)
            }
        }
        .sensoryFeedback(.selection, trigger: period.id)
        .sheet(isPresented: $pickingCustom) {
            CampaignTrendWindowSheet(initial: customSeed) { chosen in
                Task { await store.select(.custom(chosen), api: env.api) }
            }
        }
    }

    private var menu: some View {
        Menu {
            Picker("Period", selection: Binding(
                get: { () -> CampaignPeriodPreset? in
                    if case let .preset(preset) = period { return preset }
                    return nil
                },
                set: { chosen in if let chosen { Task { await store.select(.preset(chosen), api: env.api) } } }
            )) {
                ForEach(CampaignPeriodPreset.allCases) { preset in
                    Text(preset.label).tag(Optional(preset))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button { pickingCustom = true } label: {
                if case let .custom(window) = period {
                    Label("Custom range, \(window.label)", systemImage: "checkmark")
                } else {
                    Label("Custom range…", systemImage: "calendar")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                    .font(.system(size: 12, weight: .medium))
                Text(menuTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 13.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(WTheme.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(WTheme.fill, in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityLabel("Period")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Every figure in this section covers the period you pick.")
    }

    private var menuTitle: String {
        switch period {
        case let .preset(preset): preset.label
        case let .custom(window): window.label
        }
    }

    private var accessibilityValue: String {
        if case let .custom(window) = period { return "Custom range, \(window.label), UTC" }
        return period.name
    }

    /// The days the numbers cover as the server confirmed them, and what the cohort counting means.
    private var caption: String {
        let cohort = "Counts the emails sent on these UTC days, with every open, click and reply they earned, even after the period ended."
        guard let report = store.summary.value, report.period == period else {
            if store.summary.loading { return "Reading \(period.isAllTime ? "all time" : period.window(today: CampaignDay.today())?.label ?? period.name)…" }
            return cohort
        }
        guard let covered = report.covered else {
            return "All time. This server didn't say which days that covers."
        }
        let days = period.isAllTime ? "All time, \(covered.label) (UTC)." : "\(covered.label) (UTC)."
        return "\(days) \(cohort)"
    }

    /// The window on screen now, to prefill a custom one.
    private var customSeed: CampaignTrendWindow {
        let today = CampaignDay.today()
        if case let .custom(window) = period { return window }
        if let window = period.window(today: today) { return window }
        if let covered = store.summary.value?.covered, covered.dayCount <= CampaignTrendWindow.maxDays { return covered }
        return CampaignTrendWindow(from: CampaignDay.adding(-29, to: today) ?? today, to: today)
    }
}

// MARK: - Daily trend

/// Daily sends, opens, clicks, replies and positive replies for exactly the selected period's days.
struct CampaignTrendSection: View {
    @Environment(AppEnvironment.self) private var env
    let store: CampaignOverviewStore
    var shown: Bool

    private var section: CampaignOverviewSection<CampaignDailySeries> { store.daily }
    /// Only the series read for the period on screen.
    private var series: CampaignDailySeries? {
        guard let value = section.value, value.period == store.period else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            EyebrowLabel("Activity")
            if let series {
                // Quiet only when every count on every day is a known zero; a missing count is never read as none.
                if series.days.allSatisfy({ day in CampaignDailyMetric.allCases.allSatisfy { $0.value(day) == 0 } }) {
                    quiet(store.period.isAllTime ? "Sends, opens and replies chart here once the first emails go out."
                                                 : "Nothing was sent from \(series.window.label).")
                } else {
                    CampaignTrendChart(days: series.days, shown: shown, caption: "\(series.window.label) · UTC")
                }
                if let issue = section.issue { issueLine(issue) }
            } else if let reason = store.dailyUnavailable {
                Text(reason)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            } else if let issue = section.issue {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Activity couldn't be read. \(issue)")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Retry") { Task { await retry() } }
                        .font(.system(size: 13.5, weight: .semibold))
                        .buttonStyle(.borderless)
                }
                .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
            } else if store.summary.issue != nil, store.period.isAllTime {
                Text("Activity loads once the campaign's numbers do.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .accessibilityLabel("Loading activity")
            }
        }
    }

    private func retry() async {
        guard let id = store.key?.campaignID else { return }
        await store.retry(env.api, campaignID: id, session: env.session)
    }

    private func issueLine(_ issue: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(issue)
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry") { Task { await retry() } }
                .font(.system(size: 12.5, weight: .semibold))
                .buttonStyle(.borderless)
        }
    }

    private func quiet(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .foregroundStyle(WTheme.inkSecondary)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 150)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }
}

/// Picks a custom window of whole UTC days, explaining why one can't be used rather than only disabling Apply.
private struct CampaignTrendWindowSheet: View {
    let apply: (CampaignTrendWindow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var from: Date
    @State private var to: Date

    init(initial: CampaignTrendWindow, apply: @escaping (CampaignTrendWindow) -> Void) {
        self.apply = apply
        _from = State(initialValue: initial.from)
        _to = State(initialValue: initial.to)
    }

    private var chosen: CampaignTrendWindow {
        CampaignTrendWindow(from: CampaignDay.utc.startOfDay(for: from), to: CampaignDay.utc.startOfDay(for: to))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("From", selection: $from, in: ...Date.now, displayedComponents: .date)
                    DatePicker("To", selection: $to, in: ...Date.now, displayedComponents: .date)
                } footer: {
                    Text(chosen.problem ?? "\(chosen.dayCount.formatted()) day\(chosen.dayCount == 1 ? "" : "s"), in UTC, the calendar the server counts sends in.")
                        .foregroundStyle(chosen.problem == nil ? WTheme.inkSecondary : WTheme.negative)
                }
                .environment(\.timeZone, TimeZone(identifier: "UTC") ?? .gmt)
            }
            .navigationTitle("Custom range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        apply(chosen)
                        dismiss()
                    }
                    .disabled(chosen.problem != nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Sequence

@MainActor
@Observable
final class CampaignStepsStore {
    private(set) var steps: [CampaignStep] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false
    /// A refresh failed while older rows stay on screen.
    private(set) var refreshError: String?
    /// The campaign the rows belong to; another one starts empty.
    private var loadedCampaign: String?
    /// Only the latest started read may write, so a late overlapping answer never replaces a fresher one.
    private var generation = 0

    func load(_ api: APIClient, campaignID: String) async {
        if loadedCampaign != campaignID {
            loadedCampaign = campaignID
            steps = []
            hasLoaded = false
            refreshError = nil
        }
        generation += 1
        let mine = generation
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        defer { if mine == generation { isLoading = false } }
        do {
            // GET /campaigns/:id/steps returns a raw JSON array (no envelope).
            let result: [CampaignStep] = try await api.get("campaigns/\(campaignID)/steps")
            guard mine == generation, loadedCampaign == campaignID else { return }
            withAnimation(.snappy) {
                steps = result.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
            }
            errorMessage = nil
            refreshError = nil
            hasLoaded = true
        } catch {
            guard mine == generation, loadedCampaign == campaignID, !(error is CancellationError) else { return }
            if case APIError.server(let status, _) = error, status == 403 || status == 404 {
                // Access was revoked or the campaign is gone: rows it can no longer read are not kept.
                steps = []
                hasLoaded = false
                refreshError = nil
                errorMessage = error.localizedDescription
            } else if hasLoaded {
                refreshError = error.localizedDescription
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// The sequence as a task timeline: a hairline rail with numbered nodes,
/// each card opens an editor for managers or a preview for readers.
struct CampaignSequencePage: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let store: CampaignStepsStore
    /// The campaign as its screen has it, for the server's order lock and status; nil leaves the server to decide.
    var detail: CampaignDetailStore? = nil

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    /// Why a reorder would be refused right now, or nil when it may go through.
    private var reorderBlock: String? { detail?.campaign.reorderBlock(store.steps) }

    private func canEdit(_ step: CampaignStep) -> Bool {
        access.editSteps && (!access.restricted || step.scopeEditable)
    }

    var body: some View {
        Group {
            if store.isLoading, !store.hasLoaded {
                ScrollView { SkeletonRows(rows: 5) }
            } else if let error = store.errorMessage, store.steps.isEmpty {
                ErrorStateView(title: "Couldn't load steps", message: error) {
                    await store.load(env.api, campaignID: campaignID)
                }
            } else if store.steps.isEmpty {
                EmptyStateView(
                    title: "No steps yet",
                    message: access.editSteps ? "Tap + to write your first step." : "This campaign has no steps yet.",
                    symbol: "list.number"
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                            .padding(.bottom, 18)
                        if let refreshError = store.refreshError {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Label {
                                    Text("Couldn't refresh, so these steps may be out of date. \(refreshError)")
                                        .fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle")
                                }
                                Spacer(minLength: 0)
                                Button("Retry") { Task { await store.load(env.api, campaignID: campaignID) } }
                                    .disabled(store.isLoading)
                            }
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .padding(.bottom, 16)
                        }
                        if access.editSteps, store.steps.count > 1, let reason = reorderBlock {
                            Label {
                                Text(reason)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "lock")
                            }
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .padding(.bottom, 16)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Order locked. \(reason)")
                        }
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(store.steps.enumerated()), id: \.element.id) { index, step in
                                NavigationLink {
                                    if canEdit(step) {
                                        CampaignStepEditor(campaignID: campaignID, store: store, step: step)
                                    } else {
                                        CampaignStepReader(step: step, all: store.steps)
                                    }
                                } label: {
                                    CampaignStepRow(
                                        step: step,
                                        all: store.steps,
                                        isFirst: index == 0,
                                        isLast: index == store.steps.count - 1
                                    )
                                }
                                .buttonStyle(TapScaleStyle())
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
                .refreshable { await store.load(env.api, campaignID: campaignID) }
            }
        }
        .background(WTheme.canvas)
        .navigationTitle("Sequence")
        .toolbar {
            if store.hasLoaded {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !store.steps.isEmpty {
                        NavigationLink {
                            CampaignSequenceCanvas(campaignID: campaignID, store: store)
                        } label: { Label("Canvas", systemImage: "point.3.connected.trianglepath.dotted") }
                    }
                    if access.editSteps, store.steps.count > 1, reorderBlock == nil {
                        NavigationLink {
                            CampaignStepOrder(campaignID: campaignID, store: store, detail: detail)
                        } label: { Label("Reorder", systemImage: "arrow.up.arrow.down") }
                    }
                    if access.editSteps {
                        NavigationLink {
                            CampaignStepEditor(campaignID: campaignID, store: store)
                        } label: { Label("Add step", systemImage: "plus") }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { if !store.hasLoaded { await store.load(env.api, campaignID: campaignID) } }
        .onChange(of: env.realtime.pulse(for: .campaigns)) {
            Task { await store.load(env.api, campaignID: campaignID) }
        }
    }

    private var header: some View {
        let count = store.steps.count
        let emails = store.steps.filter(\.isEmail).count
        return VStack(alignment: .leading, spacing: 8) {
            EyebrowLabel("\(count) step\(count == 1 ? "" : "s") · \(emails) email\(emails == 1 ? "" : "s")")
            TwoToneTitle(lead: "Every touch,", title: "in order.", size: 26)
        }
    }
}

/// Read-only presentation for sequence step nodes: kind icon/tone, action
/// summaries, and human-readable branch routes (mirrors the web editor's copy).
enum StepMeta {
    static func tone(_ step: CampaignStep) -> Tone {
        switch step.stepKind {
        case "wait": return .amber
        case "action": return .indigo
        default: return .sky
        }
    }

    static func icon(_ step: CampaignStep) -> String {
        switch step.stepKind {
        case "wait": return "hourglass"
        case "action": return actionIcon(step.action?.type)
        default: return "envelope"
        }
    }

    static func title(_ step: CampaignStep) -> String {
        if let name = step.name, !name.isEmpty { return name }
        switch step.stepKind {
        case "wait": return "Wait"
        case "action": return "Action"
        default: return "Step"
        }
    }

    private static func actionIcon(_ type: String?) -> String {
        switch type {
        case "wait": return "hourglass"
        case "add_tag", "remove_tag": return "tag"
        case "label_email": return "tray.full"
        case "unsubscribe": return "person.fill.xmark"
        case "notify": return "bell"
        case "create_task": return "checklist"
        case "create_deal", "move_deal_stage": return "briefcase"
        case "run_automation": return "gearshape.2"
        case "fire_event": return "dot.radiowaves.left.and.right"
        case "end": return "stop.circle"
        default: return "bolt"
        }
    }

    /// One-line summary of what a non-email node does when a contact hits it.
    static func actionSummary(_ step: CampaignStep) -> String {
        let action = step.action
        switch action?.type {
        case "wait":
            if let minutes = action?.waitMinutes, minutes > 0 { return "Waits \(duration(minutes))" }
            return "Waits before the next step"
        case "add_tag": return "Adds a tag to the contact"
        case "remove_tag": return "Removes a tag from the contact"
        case "label_email": return "Labels the reply conversation"
        case "unsubscribe": return "Unsubscribes the contact"
        case "notify": return "Notifies your team"
        case "create_task":
            if let title = action?.taskTitle, !title.isEmpty { return "Creates task \"\(title)\"" }
            return "Creates a CRM task"
        case "create_deal":
            if let name = action?.dealName, !name.isEmpty { return "Creates deal \"\(name)\"" }
            return "Creates a CRM deal"
        case "move_deal_stage": return "Moves the contact's deal to another stage"
        case "run_automation": return "Runs an automation"
        case "fire_event":
            if let name = action?.eventName, !name.isEmpty { return "Fires event \"\(name)\"" }
            return "Fires a custom event"
        case "end": return "Ends the sequence"
        default:
            if step.stepKind == "wait" { return "Waits before the next step" }
            return "Runs an action"
        }
    }

    static func duration(_ minutes: Int) -> String {
        if minutes % 1440 == 0 {
            let days = minutes / 1440
            return "\(days) day\(days == 1 ? "" : "s")"
        }
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return "\(hours) hour\(hours == 1 ? "" : "s")"
        }
        return "\(minutes) min"
    }

    static func conditionText(_ cond: StepBranchCondition) -> String {
        let field = cond.field ?? ""
        if field == "random" {
            if let value = cond.value { return "random split (\(value)%)" }
            return "random split"
        }
        let label: String
        switch field {
        case "opened": label = "opened the email"
        case "clicked": label = "clicked a link"
        case "replied": label = "replied"
        case "not_opened": label = "didn't open"
        case "not_clicked": label = "didn't click"
        case "not_replied": label = "didn't reply"
        case "reply_positive": label = "replied: positive"
        case "reply_negative": label = "replied: negative"
        case "reply_neutral": label = "replied: neutral"
        case "reply_automated": label = "auto-reply / out of office"
        default: label = field.replacingOccurrences(of: "_", with: " ")
        }
        if cond.op == "within_days", let value = cond.value {
            return "\(label) within \(value) day\(value == 1 ? "" : "s")"
        }
        return label
    }

    /// "If opened the email within 3 days → Step 4" / "Otherwise → stops".
    static func branchText(_ branch: StepBranch, in all: [CampaignStep]) -> String {
        let conditions = (branch.conditions ?? []).map(conditionText)
        let lhs = conditions.isEmpty ? "Otherwise" : "If " + conditions.joined(separator: " and ")
        let rhs: String
        if let target = branch.targetStepID,
           let step = all.first(where: { $0.id == target }) {
            rhs = "goes to step \(step.position ?? 0)"
        } else {
            rhs = "stops the sequence"
        }
        return "\(lhs), \(rhs)"
    }
}

/// One node of the sequence timeline: the rail segment with a mono-numbered
/// node on the left, the step as a hairline card on the right.
struct CampaignStepRow: View {
    let step: CampaignStep
    let all: [CampaignStep]
    var isFirst = false
    var isLast = false

    private static let railWidth: CGFloat = 26
    /// Node centre sits on the card's first line.
    private static let nodeTop: CGFloat = 12

    private var waitLine: String? {
        guard let wait = step.waitAfter, wait > 0 else { return nil }
        return "wait \(wait)d"
    }

    var body: some View {
        card
            .padding(.leading, Self.railWidth + 12)
            .padding(.bottom, isLast ? 0 : 12)
            .background(alignment: .topLeading) { rail }
    }

    private var rail: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(isFirst ? Color.clear : WTheme.hairlineStrong)
                .frame(width: 1, height: Self.nodeTop)
            Text("\(step.position ?? 0)")
                .font(WFont.meta(11, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .frame(width: Self.railWidth, height: Self.railWidth)
                .background(WTheme.raised, in: Circle())
                .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            Rectangle()
                .fill(isLast ? Color.clear : WTheme.hairlineStrong)
                .frame(width: 1)
                .frame(maxHeight: .infinity)
        }
        .frame(width: Self.railWidth)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                StepKindChip(step: step)
                Spacer(minLength: 8)
                if let wait = waitLine {
                    Text(wait)
                        .font(WFont.meta(11))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            Text(StepMeta.title(step))
                .font(.system(size: 15.5, weight: .medium))
                .tracking(-0.2)
                .foregroundStyle(WTheme.ink)
                .lineLimit(1)
                .padding(.top, 2)
            if step.isEmail {
                if let subject = step.subject, !subject.isEmpty {
                    Text(subject)
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                let preview = step.bodyPreview
                if !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(2)
                }
            } else {
                Text(StepMeta.actionSummary(step))
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            if !step.branches.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(step.branches.enumerated()), id: \.offset) { _, branch in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(WTheme.inkTertiary)
                            Text(StepMeta.branchText(branch, in: all))
                                .font(.system(size: 12.5))
                                .foregroundStyle(WTheme.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { Hairline() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Mono kind label (email / wait / action) with a tone-colored glyph.
private struct StepKindChip: View {
    let step: CampaignStep

    private var label: String {
        switch step.stepKind {
        case "wait": "Wait"
        case "action": "Action"
        default: "Email"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: StepMeta.icon(step))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(StepMeta.tone(step).color)
            Text(label)
                .font(WFont.meta(10, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(WTheme.fill, in: Capsule())
    }
}

/// Read-only step viewer. Email nodes show the subject and the full body
/// exactly as it sends (HTML through the shared webview, plain text as a
/// fallback); action/wait nodes show what fires, and every node lists its
/// branch routes.
struct CampaignStepReader: View {
    let step: CampaignStep
    let all: [CampaignStep]

    @State private var bodyHeight: CGFloat = 120

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        StepKindChip(step: step)
                        EyebrowLabel("Step \(step.position ?? 0)")
                    }
                    if step.isEmail, let subject = step.subject, !subject.isEmpty {
                        Text(subject)
                            .displayFont(22)
                            .foregroundStyle(WTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let wait = step.waitAfter, wait > 0 {
                        Text("\(step.isEmail ? "Sends" : "Runs") \(wait) day\(wait == 1 ? "" : "s") after the previous step")
                            .font(WFont.meta(11.5))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                Hairline()
                if step.isEmail {
                    if step.bodyHTML?.isEmpty == false || step.bodyPlain?.isEmpty == false {
                        UniboxWebView(html: step.bodyHTML, plain: step.bodyPlain, height: $bodyHeight, isPreview: true)
                            .frame(height: bodyHeight)
                    } else {
                        Text("This step has no body yet.")
                            .font(.system(size: 14.5))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: StepMeta.icon(step))
                            .font(.system(size: 14))
                            .foregroundStyle(StepMeta.tone(step).color)
                            .frame(width: 36, height: 36)
                            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(StepMeta.actionSummary(step))
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            Text(step.stepKind == "wait" ? "Delay step, nothing is sent." : "Runs automatically, nothing is sent.")
                                .font(.system(size: 13))
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                if !step.branches.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        EyebrowLabel("Branching")
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(step.branches.enumerated()), id: \.offset) { index, branch in
                                if index > 0 { Hairline() }
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(WTheme.inkTertiary)
                                    Text(StepMeta.branchText(branch, in: all))
                                        .font(.system(size: 14))
                                        .foregroundStyle(WTheme.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 11)
                            }
                        }
                        .padding(.horizontal, 14)
                        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
                        )
                        Text("If no route matches, the sequence stops.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
        .background(WTheme.canvas)
        .navigationTitle(StepMeta.title(step))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Senders

@MainActor
@Observable
final class CampaignSendersStore {
    private(set) var senders: [CampaignSender] = []
    /// email_account_id -> address, resolved from GET /emails.
    private(set) var addresses: [String: CampaignSenderAccount] = [:]
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    func load(_ api: APIClient, campaignID: String) async {
        isLoading = true
        if !hasLoaded { errorMessage = nil }
        do {
            let page: CampaignSendersPage = try await api.get("campaigns/\(campaignID)/senders")
            let list = page.data ?? []
            // Resolve account ids to addresses page by page until every sender is named; best-effort.
            var lookup: [String: CampaignSenderAccount] = [:]
            var wanted = Set(list.map(\.emailAccountID))
            var cursor: String?
            var pages = 0
            while !wanted.isEmpty, pages < 50 {
                var query: [String: String?] = ["limit": "200"]
                if let cursor { query["cursor"] = cursor }
                guard let accounts: CampaignSenderAccountsPage = try? await api.get("emails", query: query) else { break }
                for account in accounts.data ?? [] where wanted.contains(account.id) {
                    lookup[account.id] = account
                    wanted.remove(account.id)
                }
                pages += 1
                guard let next = accounts.pagination?.nextCursor, !next.isEmpty, next != cursor,
                      accounts.pagination?.hasMore != false else { break }
                cursor = next
            }
            withAnimation(.snappy) {
                senders = list
                addresses = lookup
            }
            errorMessage = nil
            hasLoaded = true
        } catch {
            if !hasLoaded { errorMessage = error.localizedDescription }
        }
        isLoading = false
    }
}

struct CampaignSendersPageView: View {
    @Environment(AppEnvironment.self) private var env
    let detail: CampaignDetailStore
    let store: CampaignSendersStore
    private var campaign: Campaign { detail.campaign }

    /// Opens the mailbox's day where the server forecasts one.
    @ViewBuilder
    private func senderLink(_ sender: CampaignSender) -> some View {
        let account = store.addresses[sender.emailAccountID]
        if campaign.allocation != nil {
            NavigationLink {
                MailboxCapacityPage(accountID: sender.emailAccountID, email: account?.email ?? "Mailbox")
            } label: {
                CampaignSenderRow(sender: sender, account: account)
            }
            .accessibilityHint("Shows its capacity and queue today")
        } else {
            CampaignSenderRow(sender: sender, account: account)
        }
    }

    private var strategyLine: String {
        campaign.senderStrategy == "tags"
            ? "Sends from mailboxes matching the campaign's tags."
            : "Sends from the mailboxes listed here."
    }

    var body: some View {
        Group {
            if store.isLoading, !store.hasLoaded {
                ScrollView { SkeletonRows(rows: 5) }
            } else if let error = store.errorMessage, store.senders.isEmpty {
                ErrorStateView(title: "Couldn't load senders", message: error) {
                    await store.load(env.api, campaignID: campaign.id)
                }
            } else if store.senders.isEmpty {
                EmptyStateView(
                    title: "No senders assigned",
                    message: campaign.senderStrategy == "tags"
                        ? "This campaign uses mailbox tags. With no tags, every active mailbox is eligible."
                        : "Choose mailboxes in Manage senders.",
                    symbol: "tray.full"
                )
            } else {
                List {
                    VStack(alignment: .leading, spacing: 6) {
                        EyebrowLabel("\(store.senders.count) mailbox\(store.senders.count == 1 ? "" : "es")")
                        Text(strategyLine)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    ForEach(store.senders) { sender in
                        senderLink(sender)
                            .listRowBackground(WTheme.canvas)
                            .listRowSeparatorTint(WTheme.hairline)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 68 }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable { await store.load(env.api, campaignID: campaign.id) }
            }
        }
        .background(WTheme.canvas)
        .navigationTitle("Senders")
        .toolbar {
            if CampaignAccess(session: env.session).editSenders, store.hasLoaded {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink("Manage senders") { CampaignSenderEditor(detail: detail, store: store) }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { if !store.hasLoaded { await store.load(env.api, campaignID: campaign.id) } }
        .onChange(of: env.realtime.pulse(for: .emailAccounts)) {
            Task { await store.load(env.api, campaignID: campaign.id) }
        }
    }
}

struct CampaignSenderRow: View {
    let sender: CampaignSender
    let account: CampaignSenderAccount?

    private var title: String {
        account?.email ?? sender.emailAccountID
    }

    private var paused: Bool { sender.enabled == false }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "envelope")
                .font(.system(size: 14))
                .foregroundStyle(paused ? WTheme.inkTertiary : WTheme.ink)
                .frame(width: 36, height: 36)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(paused ? WTheme.inkSecondary : WTheme.ink)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let provider = account?.provider, !provider.isEmpty {
                        Text(provider)
                    }
                    if let sent = sender.lastSentAt {
                        if account?.provider?.isEmpty == false { Text("·") }
                        Text("last sent \(WFormat.relative(sent))")
                    }
                }
                .font(WFont.meta(11))
                .foregroundStyle(WTheme.inkTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            if paused {
                StatusPill(text: "paused", tone: .slate)
            } else if let weight = sender.weight, weight != 1 {
                Text("×\(weight)")
                    .font(WFont.meta(11.5, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(WTheme.fill, in: Capsule())
            }
        }
        .padding(.vertical, 8)
    }
}
