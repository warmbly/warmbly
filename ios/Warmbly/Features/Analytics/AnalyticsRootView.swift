import SwiftUI

// MARK: - Scopes

/// Drawer sections of the analytics browser.
enum AnalyticsScope: String, CaseIterable, Identifiable {
    case overview, deliverability, warmup, accounts

    static func available(restricted: Bool) -> [Self] {
        restricted ? [.overview, .accounts] : allCases
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .deliverability: "Deliverability"
        case .warmup: "Warmup"
        case .accounts: "Mailboxes"
        }
    }

    var icon: String {
        switch self {
        case .overview: "chart.bar.fill"
        case .deliverability: "checkmark.shield.fill"
        case .warmup: "flame.fill"
        case .accounts: "envelope.fill"
        }
    }

    var tone: Tone {
        switch self {
        case .overview: .sky
        case .deliverability: .emerald
        case .warmup: .orange
        case .accounts: .indigo
        }
    }
}

extension AnalyticsPeriod {
    var label: String {
        switch self {
        case .week: "7 days"
        case .month: "30 days"
        case .quarter: "90 days"
        }
    }
}

// MARK: - View

/// Analytics browser, presented full screen from Home or Settings: a glass
/// header with the drawer of sections, the period and campaign scope, and the
/// selected section as cards on the grouped page. Owns its NavigationStack;
/// dismissal goes through `onClose`.
struct AnalyticsRootView: View {
    /// Nil where the browser is a tab of its own (a restricted member's phone tab, the iPad sidebar): no close button is drawn.
    var onClose: (() -> Void)?

    @Environment(AppEnvironment.self) private var env
    @Environment(\.isSidebarDestination) private var isSidebarDestination
    @State private var store = AnalyticsStore()
    @State private var scope: AnalyticsScope
    @State private var sidebarOpen = false
    @State private var sidebarDrag: CGFloat = 0
    @State private var filterOpen = false
    @State private var shown = false
    @State private var wide = false
    /// The share card being previewed, with the numbers it was opened for.
    @State private var shareRequest: ShareCardRequest?
    @State private var shareRefusal: String?
    /// Pull to refresh on the Deliverability tab bumps this so its Advisor line is read again.
    @State private var deliverabilityAdvisorRefresh = 0

    private static let sidebarWidth: CGFloat = 300

    /// `opening` is the section shown first; one the member can't reach falls back to the overview.
    init(onClose: (() -> Void)? = nil, opening: AnalyticsScope = .overview) {
        self.onClose = onClose
        _scope = State(initialValue: opening)
    }

    var body: some View {
        NavigationStack {
            if env.session.can(.viewAnalytics) {
                browser
            } else {
                noAccess
            }
        }
    }

    // MARK: No access

    private var noAccess: some View {
        VStack(spacing: 0) {
            CoverHeader(title: "Analytics", onClose: onClose ?? {})
                .environment(\.isSidebarDestination, isSidebarDestination || onClose == nil)
            Spacer()
            CoverEmptyState(
                symbol: "lock.fill",
                color: WTheme.inkSecondary,
                title: "No access",
                message: "Ask a workspace admin for the view analytics permission."
            )
            Spacer()
        }
        .background(GroupedSurface.page)
        .toolbarVisibility(.hidden, for: .navigationBar)
    }

    // MARK: Browser shell

    private var browser: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                mainPane
                    .scaleEffect(sidebarOpen ? 0.97 : 1, anchor: .trailing)
                if sidebarOpen {
                    Color.black.opacity(0.32)
                        .ignoresSafeArea()
                        .transition(.opacity)
                        .onTapGesture { closeSidebar() }
                }
                drawer(topInset: geo.safeAreaInsets.top)
            }
        }
        .toolbarVisibility(.hidden, for: .navigationBar)
        .task {
            keepScopeAvailable()
            #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_ANALYTICS"], let debug = AnalyticsScope(rawValue: raw),
               AnalyticsScope.available(restricted: env.session.restricted).contains(debug) {
                scope = debug
            }
            #endif
            await reload()
            shown = true
        }
        .onChange(of: env.realtime.pulse(for: .analytics)) {
            Task { await reload() }
        }
        .onChange(of: store.period) {
            Task { await reloadPeriod() }
        }
        .onChange(of: store.campaignFilter) {
            Task { await store.reloadDashboard(env.api, access: access) }
        }
        .onChange(of: access.context) {
            // Another sign-in, server, workspace, role or grant set: nothing loaded under the last one may show.
            store.reset()
            shareRequest = nil
            keepScopeAvailable()
            Task { await reload() }
        }
        .onChange(of: env.session.restricted) { keepScopeAvailable() }
        .sheet(isPresented: $filterOpen) {
            AnalyticsCampaignFilterSheet(initial: store.campaignFilter) { picked in
                store.campaignFilter = picked
            }
        }
        .sheet(item: $shareRequest) { request in
            ShareCardSheet(snapshot: request.snapshot, live: overviewShare)
        }
        .alert("Can't share yet", isPresented: Binding(get: { shareRefusal != nil }, set: { if !$0 { shareRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(shareRefusal ?? "")
        }
        .sensoryFeedback(.selection, trigger: scope)
        .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
    }

    private var access: AnalyticsAccess { AnalyticsAccess(session: env.session) }

    /// The overview as a share card, or why it can't be one right now.
    private var overviewShare: ShareCardAvailability { AnalyticsShareSources.overview(store: store, access: access) }

    private func openShare() {
        switch overviewShare {
        case let .ready(snapshot): shareRequest = ShareCardRequest(snapshot: snapshot)
        case let .unavailable(reason): shareRefusal = reason
        }
    }

    private func reload() async {
        await store.load(env.api, access: access)
    }

    /// Pull to refresh: everything on screen, plus the Deliverability tab's Advisor line when that tab is open.
    private func pulled() async {
        if scope == .deliverability { deliverabilityAdvisorRefresh += 1 }
        await reload()
    }

    /// Mailbox health does not depend on the period, so a period change leaves it alone.
    private func reloadPeriod() async {
        let access = access
        async let dashboard: Void = store.reload(.dashboard, env.api, access: access)
        async let deliverability: Void = store.reload(.deliverability, env.api, access: access)
        async let warmup: Void = store.reload(.warmup, env.api, access: access)
        _ = await (dashboard, deliverability, warmup)
    }

    private func keepScopeAvailable() {
        if !AnalyticsScope.available(restricted: env.session.restricted).contains(scope) { scope = .overview }
    }

    /// The campaign filter lists campaigns with `GET campaigns`, which needs View campaigns.
    private var canFilterCampaigns: Bool { env.session.can(.viewCampaigns) }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            CoverHeader(
                title: scope == .overview ? "Analytics" : scope.title,
                subtitle: scope == .accounts
                    ? "\(store.accounts.count)\(store.accountsExtent.isComplete ? "" : "+") \(store.accounts.count == 1 ? "mailbox" : "mailboxes")"
                    : "Last \(store.period.label)",
                onMenu: openSidebar,
                onClose: onClose ?? {}
            )
            .environment(\.isSidebarDestination, isSidebarDestination || onClose == nil)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    controls
                    Group {
                        switch scope {
                        case .overview: overview
                        case .deliverability:
                            AnalyticsDeliverabilityPage(store: store, shown: shown, access: access,
                                                        advisorRefresh: deliverabilityAdvisorRefresh) {
                                await store.reload(.deliverability, env.api, access: access)
                            }
                        case .warmup:
                            AnalyticsWarmupPage(store: store, shown: shown) {
                                await store.reload(.warmup, env.api, access: access)
                            }
                        case .accounts:
                            AnalyticsAccountsPage(store: store, shown: shown) {
                                await store.reload(.accounts, env.api, access: access)
                            } loadMore: {
                                await store.loadMoreAccounts(env.api, access: access)
                            }
                        }
                    }
                    .id(scope)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 14)),
                        removal: .opacity
                    ))
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 60)
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(SettingsDebug.anchor)
            .refreshable { await pulled() }
            .readableMargins(wide && scope == .overview ? 1180 : 900)
        }
        .background(GroupedSurface.page)
        .onGeometryChange(for: Bool.self) { $0.size.width >= SplitMetrics.detailMinContentWidth } action: { wide = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    if !sidebarOpen, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    // MARK: Controls

    private var scopeLabel: String {
        store.scopeLabel { id in env.session.user?.folders?.first { $0.id == id }?.name }
    }

    @ViewBuilder
    private var controls: some View {
        if wide {
            // One row: the campaign scope leads, the period sits trailing at a fixed width.
            HStack(spacing: 12) {
                if scope == .overview, canFilterCampaigns {
                    filterChip
                } else {
                    Spacer(minLength: 0)
                }
                if scope == .overview { ShareCardButton(action: openShare) }
                if scope != .accounts {
                    PillSwitcher(
                        options: AnalyticsPeriod.allCases,
                        selection: Binding(get: { store.period }, set: { store.period = $0 }),
                        label: \.label
                    )
                    .frame(width: 340)
                }
            }
        } else {
            narrowControls
        }
    }

    private var narrowControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if scope != .accounts {
                PillSwitcher(
                    options: AnalyticsPeriod.allCases,
                    selection: Binding(get: { store.period }, set: { store.period = $0 }),
                    label: \.label
                )
            }
            if scope == .overview {
                HStack(spacing: 8) {
                    if canFilterCampaigns { filterChip } else { Spacer(minLength: 0) }
                    ShareCardButton(action: openShare)
                }
            }
        }
    }

    private var filterChip: some View {
        let scoped = !store.campaignFilter.isEmpty
        return HStack(spacing: 8) {
            Button {
                filterOpen = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(scoped ? WTheme.accent : WTheme.inkSecondary)
                    Text(scopeLabel)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                .padding(.horizontal, 13)
                .frame(height: 34)
                .background(scoped ? AnyShapeStyle(WTheme.accentSoft) : AnyShapeStyle(GroupedSurface.card), in: Capsule())
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel("Campaign filter: \(scopeLabel)")
            if scoped {
                Button {
                    withAnimation(.snappy) { store.campaignFilter = AnalyticsCampaignFilter() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(width: 34, height: 34)
                        .surfaceCard(in: Circle())
                }
                .buttonStyle(TapScaleStyle())
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("Show all campaigns")
            }
            Spacer(minLength: 0)
        }
        .animation(.snappy, value: scoped)
    }

    // MARK: Overview

    @ViewBuilder
    private var overview: some View {
        let slot = store.dashboardSlot
        if store.dashboard != nil {
            VStack(alignment: .leading, spacing: 16) {
                if let failure = slot.failure {
                    AnalyticsStaleNotice(failure: failure, loadedAt: slot.loadedAt) {
                        await store.reloadDashboard(env.api, access: access)
                    }
                }
                filterNotice
                if wide {
                    wideOverview
                } else {
                    trendCard.reveal(shown, 0)
                    kpiCard().reveal(shown, 1)
                    funnelCard().reveal(shown, 2)
                    engagementCard().reveal(shown, 3)
                    if let capacity = store.dashboard?.capacityToday {
                        capacityCard(capacity).reveal(shown, 3)
                    }
                    if !(store.dashboard?.topCampaigns ?? []).isEmpty {
                        campaignsCard().reveal(shown, 4)
                    }
                    if !(store.dashboard?.recentActivity ?? []).isEmpty {
                        activityCard().reveal(shown, 5)
                    }
                }
            }
        } else if let failure = slot.failure {
            AnalyticsFailureCard(failure: failure, what: "the overview") {
                await store.reloadDashboard(env.api, access: access)
            }
            if !store.campaignFilter.isEmpty, failure.isNoAccess || failure.isNotFound {
                Button("Show all campaigns") { store.campaignFilter = AnalyticsCampaignFilter() }
                    .font(.system(size: 15, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } else {
            AnalyticsLoadingCards()
        }
    }

    /// Picks the server no longer recognises: named, and removed only when the member says so, so a narrowed view never widens on its own.
    @ViewBuilder
    private var filterNotice: some View {
        let gone = store.unrecognisedFilter
        if !gone.isEmpty {
            let count = gone.campaigns.count + gone.folders.count
            VStack(alignment: .leading, spacing: 10) {
                Label("\(count) \(count == 1 ? "pick" : "picks") in this filter \(count == 1 ? "is" : "are") no longer available, so \(count == 1 ? "it isn't" : "they aren't") counted.",
                      systemImage: "questionmark.folder")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Remove from filter") { store.dropUnrecognisedFilter() }
                    .font(.system(size: 14, weight: .semibold))
                    .frame(minHeight: 44)
            }
            .coverCard()
        }
    }

    /// The dashboard grid: the trend across the top, then the cards in pairs of equal height.
    private var wideOverview: some View {
        let hasCampaigns = !(store.dashboard?.topCampaigns ?? []).isEmpty
        let hasActivity = !(store.dashboard?.recentActivity ?? []).isEmpty
        return VStack(alignment: .leading, spacing: 16) {
            trendCard.reveal(shown, 0)
            HStack(alignment: .top, spacing: 16) {
                kpiCard(fill: true).reveal(shown, 1)
                funnelCard(fill: true).reveal(shown, 2)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 16) {
                engagementCard(fill: true).reveal(shown, 3)
                if let capacity = store.dashboard?.capacityToday {
                    capacityCard(capacity, fill: true).reveal(shown, 3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if hasCampaigns || hasActivity {
                HStack(alignment: .top, spacing: 16) {
                    if hasCampaigns { campaignsCard(fill: true).reveal(shown, 3) }
                    if hasActivity { activityCard(fill: true).reveal(shown, 4) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var trendDays: [TrendDay] {
        var values: [String: TrendDay] = [:]
        for point in store.dashboard?.dailyTrend ?? [] {
            guard let raw = point.date else { continue }
            values[String(raw.prefix(10))] = TrendDay(
                date: .now,
                sent: point.sent ?? 0,
                opens: point.opens ?? 0,
                clicks: point.clicks ?? 0,
                replies: point.replies ?? 0
            )
        }
        return TrendDay.lastDays(store.period.days, values: values)
    }

    private var trendCard: some View {
        TrendChart(days: trendDays, shown: shown, caption: "Last \(store.period.label), drag to see a day", hidden: hiddenTrend)
            .coverCard()
    }

    /// The overview's series toggles, remembered for this member, workspace and access until sign-out; a toggle reads nothing.
    private var hiddenTrend: Binding<Set<TrendChart.Metric>> {
        let owner = AnalyticsDisplayMemory.Owner(access: access, session: env.session)
        return Binding(
            get: { AnalyticsDisplayMemory.shared.choices(owner).hiddenTrend },
            set: { hidden in AnalyticsDisplayMemory.shared.update(owner) { $0.hiddenTrend = hidden } }
        )
    }

    // MARK: KPIs

    private struct KPI {
        let label: String
        let value: Double
        let format: (Double) -> String
        let delta: Double?
        let points: Bool
        var lowerIsBetter = false
        let series: [Double]
        let tint: Color
        /// False where the earlier period's rate can't be read on the same footing, so no change is claimed.
        var comparable = true
        /// False when there is nothing to take the rate over; `unavailable` says why instead of a 0.
        var available = true
        var unavailable = ""
    }

    private var current: AnalyticsTotals {
        let stats = store.dashboard?.overallStats
        return AnalyticsTotals(
            sent: stats?.totalEmailsSent ?? 0,
            opens: stats?.totalOpens ?? 0,
            clicks: stats?.totalClicks ?? 0,
            replies: stats?.totalReplies ?? 0
        )
    }

    /// The earlier period's rates are over every send (the trend has no tracked counts), so they compare only when this period was fully tracked.
    private func fullyTracked(_ tracked: Int?) -> Bool {
        guard let tracked else { return false }
        return tracked == store.dashboard?.overallStats?.totalEmailsSent
    }

    private var kpis: [KPI] {
        let now = current
        let before = store.previous
        let days = trendDays
        func rate(_ part: (TrendDay) -> Int) -> [Double] {
            days.map { $0.sent > 0 ? Double(part($0)) / Double($0.sent) * 100 : 0 }
        }
        let pct: (Double) -> String = { String(format: "%.1f%%", $0) }
        let stats = store.dashboard?.overallStats
        let sent = now.sent > 0
        // A rate over nothing is not 0%: it is unknown, and says so.
        let openTracked = (stats?.openTrackedSent ?? 0) > 0
        let clickTracked = (stats?.clickTrackedSent ?? 0) > 0
        return [
            KPI(label: "Sent", value: Double(now.sent), format: { WFormat.compact(Int($0.rounded())) },
                delta: before.flatMap { DeltaLabel.percent(now.sent, $0.sent) }, points: false,
                series: days.map { Double($0.sent) }, tint: WTheme.accent),
            KPI(label: "Open rate", value: stats?.openRate ?? 0, format: pct,
                delta: DeltaLabel.points(stats?.openRate, before?.openRate), points: true,
                series: rate(\.opens), tint: WTheme.special, comparable: fullyTracked(stats?.openTrackedSent),
                available: openTracked, unavailable: sent ? "Not tracked" : "No sends"),
            KPI(label: "Reply rate", value: stats?.replyRate ?? 0, format: pct,
                delta: DeltaLabel.points(stats?.replyRate, before?.replyRate), points: true,
                series: rate(\.replies), tint: WTheme.positive, available: sent, unavailable: "No sends"),
            KPI(label: "Click rate", value: stats?.clickRate ?? 0, format: pct,
                delta: DeltaLabel.points(stats?.clickRate, before?.clickRate), points: true,
                series: rate(\.clicks), tint: Tone.orange.color, comparable: fullyTracked(stats?.clickTrackedSent),
                available: clickTracked, unavailable: sent ? "Not tracked" : "No sends"),
        ]
    }

    private func kpiCard(fill: Bool = false) -> some View {
        let items = kpis
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(0 ..< 2, id: \.self) { row in
                HStack(spacing: 0) {
                    kpiCell(items[row * 2], index: row * 2)
                        .padding(.trailing, 16)
                    Rectangle().fill(WTheme.hairline).frame(width: 1)
                    kpiCell(items[row * 2 + 1], index: row * 2 + 1)
                        .padding(.leading, 16)
                }
                .fixedSize(horizontal: false, vertical: true)
                if row == 0 { Hairline() }
            }
            Hairline().padding(.top, 2)
            factsLine
                .padding(.top, 14)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
        .surfaceCard(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func kpiCell(_ kpi: KPI, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(kpi.tint).frame(width: 6, height: 6)
                Text(kpi.label)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if kpi.available {
                    CountUpText(value: shown ? kpi.value : 0, format: kpi.format)
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .animation(.easeOut(duration: 1).delay(Double(index) * 0.05), value: shown)
                        .animation(.easeOut(duration: 0.6), value: kpi.value)
                } else {
                    Text("–")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .foregroundStyle(WTheme.inkTertiary)
                        .accessibilityLabel(kpi.unavailable)
                    Text(kpi.unavailable)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if store.previous != nil, kpi.comparable, kpi.available {
                    DeltaLabel(change: kpi.delta, points: kpi.points, lowerIsBetter: kpi.lowerIsBetter)
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity)
                }
            }
            Sparkline(values: kpi.series, color: kpi.tint, delay: 0.25 + Double(index) * 0.08)
                .frame(height: 30)
                .id("\(store.period.rawValue)-\(index)")
        }
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var factsLine: some View {
        let stats = store.dashboard?.overallStats
        let campaigns = stats?.activeCampaigns ?? 0
        let mailboxes = stats?.activeAccounts ?? 0
        let bounce = stats?.bounceRate ?? 0
        let sent = (stats?.totalEmailsSent ?? 0) > 0
        let bold: (String) -> Text = { Text($0).foregroundStyle(WTheme.ink).fontWeight(.semibold) }
        let bounceText = sent
            ? Text(AnalyticsFmt.rate(bounce))
                .foregroundStyle(bounce >= 5 ? WTheme.negative : bounce >= 2 ? WTheme.warning : WTheme.ink)
                .fontWeight(.semibold)
            : Text("–").foregroundStyle(WTheme.inkTertiary)
        // Active mailboxes are the workspace's (or a restricted member's grants), whatever the campaign filter says.
        let mailboxScope = store.campaignFilter.isEmpty ? "" : env.session.restricted ? " you can see" : " in the workspace"
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(bold("\(campaigns)")) active \(campaigns == 1 ? "campaign" : "campaigns")  ·  \(bounceText) bounced")
            Text("\(bold("\(mailboxes)")) active \(mailboxes == 1 ? "mailbox" : "mailboxes")\(mailboxScope)")
        }
        .font(.system(size: 13.5))
        .foregroundStyle(WTheme.inkSecondary)
        .lineSpacing(3)
        .accessibilityElement(children: .combine)
    }

    // MARK: Engagement

    /// People against automated fetchers: machine opens and machine-only clicks are counted apart and left out of the rates.
    private func engagementCard(fill: Bool = false) -> some View {
        let stats = store.dashboard?.overallStats
        let human = stats?.totalOpens ?? 0
        let machine = stats?.machineOpens ?? 0
        let clicks = stats?.totalClicks ?? 0
        let machineClicks = stats?.machineClicks ?? 0
        let openTracked = stats?.openTrackedSent ?? 0
        let clickTracked = stats?.clickTrackedSent ?? 0
        return VStack(alignment: .leading, spacing: 14) {
            CardTitle("People or machines", caption: "Opens and clicks from automated fetchers are kept out of the rates")
            engagementRow("Opens", symbol: "envelope.open.fill", people: human, machines: machine,
                          machineNote: "machine opens (Apple Mail Privacy and image proxies)")
            engagementRow("Clicks", symbol: "cursorarrow.click", people: clicks, machines: machineClicks,
                          machineNote: "emails clicked only by link scanners")
            Text(trackedLine(openTracked: openTracked, clickTracked: clickTracked, sent: stats?.totalEmailsSent ?? 0))
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
        .coverCard()
    }

    private func trackedLine(openTracked: Int, clickTracked: Int, sent: Int) -> String {
        guard sent > 0 else { return "Nothing was sent in this period." }
        return "Open rate is over \(openTracked.formatted()) of \(sent.formatted()) sends that carried an open pixel; click rate over \(clickTracked.formatted()) with tracked links."
    }

    private func engagementRow(_ title: String, symbol: String, people: Int, machines: Int, machineNote: String) -> some View {
        let total = people + machines
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WTheme.special)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title).font(.system(size: 15)).foregroundStyle(WTheme.ink)
                Spacer()
                Text("\(people.formatted()) people")
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    if people > 0 {
                        Capsule().fill(WTheme.special)
                            .frame(width: max(4, proxy.size.width * CGFloat(people) / CGFloat(max(1, total))))
                    }
                    if machines > 0 {
                        Capsule().fill(WTheme.hairlineStrong)
                    }
                    if total == 0 { Capsule().fill(WTheme.fill) }
                }
            }
            .frame(height: 6)
            .padding(.leading, 26)
            Text(machines > 0
                ? "\(machines.formatted()) \(machineNote)\(total > 0 ? " · \(WFormat.percent(machines, of: total)) of all" : "")"
                : "No automated \(title.lowercased()) in this period")
                .font(.system(size: 12.5))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkSecondary)
                .padding(.leading, 26)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(people) from people, \(machines) \(machineNote)")
    }

    // MARK: Capacity

    /// The workspace's whole day, never narrowed by the campaign filter, so it is labelled as the workspace's.
    private func capacityCard(_ capacity: AnalyticsSendCapacity, fill: Bool = false) -> some View {
        let total = capacity.capacity ?? 0
        let remaining = capacity.remainingToday ?? 0
        let used = max(0, total - remaining)
        return VStack(alignment: .leading, spacing: 14) {
            CardTitle("Workspace sending today", caption: store.campaignFilter.isEmpty
                ? "Cold sends every mailbox can make today"
                : "For the whole workspace, not only the filtered campaigns")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(remaining.formatted())
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
                Text("of \(total.formatted()) left")
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .monospacedDigit()
            }
            GrowBar(fraction: total > 0 ? Double(used) / Double(total) : 0, color: WTheme.accent, shown: shown, delay: 0.2, height: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text("\((capacity.mailboxes ?? 0).formatted()) sending \((capacity.mailboxes ?? 0) == 1 ? "mailbox" : "mailboxes")" +
                    ((capacity.held ?? 0) > 0 ? " · \((capacity.held ?? 0).formatted()) held today" : ""))
                if let ceiling = capacity.configuredCeiling, ceiling > total {
                    Text("Their own caps add up to \(ceiling.formatted()); ramps and holds keep today lower.")
                }
            }
            .font(.system(size: 12.5))
            .monospacedDigit()
            .foregroundStyle(WTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
        .coverCard()
        .accessibilityElement(children: .combine)
    }

    // MARK: Funnel

    private func funnelCard(fill: Bool = false) -> some View {
        let now = current
        let steps: [(label: String, symbol: String, value: Int, color: Color)] = [
            ("Sent", "paperplane.fill", now.sent, WTheme.accent),
            ("Opened", "envelope.open.fill", now.opens, WTheme.special),
            ("Clicked", "cursorarrow.click", now.clicks, Tone.orange.color),
            ("Replied", "arrowshape.turn.up.left.fill", now.replies, WTheme.positive),
        ]
        let base = max(1, now.sent)
        return VStack(alignment: .leading, spacing: 16) {
            CardTitle("From send to reply", caption: "How far each email got")
            VStack(spacing: 14) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            Image(systemName: step.symbol)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(step.color)
                                .frame(width: 18)
                            Text(step.label)
                                .font(.system(size: 15))
                                .foregroundStyle(WTheme.ink)
                            Spacer()
                            CountUpText(value: shown ? Double(step.value) : 0, format: { WFormat.compact(Int($0.rounded())) })
                                .font(.system(size: 15, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.ink)
                                .animation(.easeOut(duration: 0.9).delay(0.2 + Double(index) * 0.1), value: shown)
                            Text(index == 0 ? "100%" : WFormat.percent(step.value, of: now.sent))
                                .font(.system(size: 13))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.inkTertiary)
                                .frame(width: 46, alignment: .trailing)
                        }
                        GrowBar(
                            fraction: Double(step.value) / Double(base),
                            color: step.color,
                            shown: shown,
                            delay: 0.2 + Double(index) * 0.12,
                            height: 8
                        )
                        .padding(.leading, 26)
                    }
                }
            }
        }
        .frame(maxHeight: fill ? .infinity : nil, alignment: .top)
        .coverCard()
    }

    // MARK: Campaigns

    private func campaignsCard(fill: Bool = false) -> some View {
        let campaigns = Array((store.dashboard?.topCampaigns ?? []).prefix(5))
        return VStack(alignment: .leading, spacing: 4) {
            CardTitle("Top campaigns", caption: "Ranked by sends this period")
                .padding(.bottom, 8)
            ForEach(Array(campaigns.enumerated()), id: \.element.id) { index, campaign in
                if index > 0 { Hairline().padding(.leading, 52) }
                // Opening a campaign reads `GET campaigns/:id`, which needs View campaigns.
                if access.canViewCampaigns, let id = campaign.campaignID, !id.isEmpty {
                    NavigationLink { FormLinkedRecord(kind: .campaign, id: id) } label: {
                        AnalyticsCampaignRow(campaign: campaign, rank: index + 1, shown: shown).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the campaign")
                } else {
                    AnalyticsCampaignRow(campaign: campaign, rank: index + 1, shown: shown)
                }
            }
        }
        .frame(maxHeight: fill ? .infinity : nil, alignment: .top)
        .coverCard()
    }

    // MARK: Activity

    private func activityCard(fill: Bool = false) -> some View {
        let items = Array((store.dashboard?.recentActivity ?? []).prefix(8))
        return VStack(alignment: .leading, spacing: 4) {
            CardTitle("Latest from your recipients")
                .padding(.bottom, 8)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 { Hairline().padding(.leading, 52) }
                // The recipient when contacts are readable, else the campaign when campaigns are; otherwise not a link.
                if access.canViewContacts, let id = item.linkedContactID {
                    NavigationLink { FormLinkedRecord(kind: .contact, id: id) } label: {
                        AnalyticsActivityRow(item: item).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the contact")
                } else if access.canViewCampaigns, let id = item.linkedCampaignID {
                    NavigationLink { FormLinkedRecord(kind: .campaign, id: id) } label: {
                        AnalyticsActivityRow(item: item).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the campaign")
                } else {
                    AnalyticsActivityRow(item: item)
                }
            }
        }
        .frame(maxHeight: fill ? .infinity : nil, alignment: .top)
        .coverCard()
    }

    // MARK: Drawer

    private func drawer(topInset: CGFloat) -> some View {
        AnalyticsSidebar(
            store: store,
            selection: scope,
            topInset: topInset,
            revealed: sidebarOpen
        ) { newScope in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { scope = newScope }
            Task {
                try? await Task.sleep(for: .milliseconds(280))
                closeSidebar()
            }
        }
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Color(.systemBackground))
        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 26, topTrailingRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(sidebarOpen ? 0.22 : 0), radius: 30, x: 6, y: 0)
        .ignoresSafeArea()
        .offset(x: drawerOffset)
        .gesture(
            DragGesture()
                .onChanged { value in
                    sidebarDrag = min(0, value.translation.width)
                }
                .onEnded { value in
                    if value.translation.width < -80 || value.predictedEndTranslation.width < -160 {
                        closeSidebar()
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { sidebarDrag = 0 }
                    }
                }
        )
    }

    private var drawerOffset: CGFloat {
        (sidebarOpen ? 0 : -Self.sidebarWidth - 40) + sidebarDrag
    }

    private func openSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarOpen = true }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            sidebarOpen = false
            sidebarDrag = 0
        }
    }
}

// MARK: - Rows

/// A ranked campaign: its status, sends, and reply rate as a small ring.
struct AnalyticsCampaignRow: View {
    let campaign: AnalyticsTopCampaign
    let rank: Int
    var shown: Bool

    var body: some View {
        let status = CampaignStatusInfo.from(campaign.status)
        let reply = campaign.replyRate ?? 0
        let sent = (campaign.emailsSent ?? 0) > 0
        // The open rate is over sends that carried a pixel; with none, there is no rate to show.
        let opened = campaign.openTrackedSent == 0 ? "opens not tracked" : "\(AnalyticsFmt.rate(campaign.openRate)) opened"
        return HStack(spacing: 12) {
            Text("\(rank)")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(rank == 1 ? WTheme.accent : WTheme.inkSecondary)
                .frame(width: 34, height: 34)
                .background(rank == 1 ? WTheme.accentSoft : WTheme.fill, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(campaign.name ?? "Untitled campaign")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    StatusPill(text: status.label.prefix(1).uppercased() + status.label.dropFirst(), tone: status.tone)
                        .fixedSize()
                }
                Text("\(WFormat.compact(campaign.emailsSent ?? 0)) sent  ·  \(opened)")
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            SweepRing(fraction: sent ? min(1, reply / 100) : 0, color: WTheme.positive, shown: shown, lineWidth: 4, delay: 0.3 + Double(rank) * 0.08) {
                Text(sent ? "\(Int(reply.rounded()))%" : "–")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
            }
            .frame(width: 40, height: 40)
            .accessibilityLabel(sent ? "\(AnalyticsFmt.rate(reply)) replied" : "No sends in this period")
        }
        .padding(.vertical, 10)
    }
}

/// One thing a recipient did, with what it was and when.
struct AnalyticsActivityRow: View {
    let item: AnalyticsActivityItem

    private var kind: (verb: String, symbol: String, color: Color) {
        switch item.type {
        case "opened": ("opened", "envelope.open.fill", WTheme.special)
        case "clicked": ("clicked a link", "cursorarrow.click", Tone.orange.color)
        case "replied": ("replied", "arrowshape.turn.up.left.fill", WTheme.positive)
        case "bounced": ("bounced", "exclamationmark.triangle.fill", WTheme.negative)
        default: ("was sent an email", "paperplane.fill", WTheme.accent)
        }
    }

    private var name: String {
        let email = item.contactEmail ?? "Someone"
        let local = email.split(separator: "@").first.map(String.init) ?? email
        return local.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    var body: some View {
        let kind = kind
        return HStack(spacing: 12) {
            WAvatar(name: name, seed: item.contactID ?? item.contactEmail ?? "", size: 38)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(kind.color, in: Circle())
                        .overlay(Circle().stroke(GroupedSurface.card, lineWidth: 2))
                        .offset(x: 4, y: 4)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text("\(Text(name).fontWeight(.semibold).foregroundStyle(WTheme.ink)) \(kind.verb)")
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
                Text(item.campaignName ?? item.contactEmail ?? "")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let timestamp = item.timestamp {
                Text(WFormat.ago(timestamp))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

/// Grey placeholder cards with a shimmer, while the first load runs.
struct AnalyticsLoadingCards: View {
    var body: some View {
        VStack(spacing: 16) {
            ForEach([240.0, 190, 170], id: \.self) { height in
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(GroupedSurface.card)
                    .frame(height: height)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 12) {
                            RoundedRectangle(cornerRadius: 6).fill(WTheme.fill).frame(width: 120, height: 14)
                            RoundedRectangle(cornerRadius: 6).fill(WTheme.fill).frame(width: 80, height: 26)
                        }
                        .padding(18)
                    }
            }
        }
        .skeletonShimmer()
    }
}
