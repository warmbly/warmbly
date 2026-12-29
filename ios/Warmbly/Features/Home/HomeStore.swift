import SwiftUI

/// Totals over a run of days, with the rates the KPIs show.
struct HomeWindow {
    var sent = 0
    var opens = 0
    var clicks = 0
    var replies = 0

    init(_ days: some Sequence<TrendDay>) {
        for day in days {
            sent += day.sent
            opens += day.opens
            clicks += day.clicks
            replies += day.replies
        }
    }

    var openRate: Double? { sent > 0 ? Double(opens) / Double(sent) * 100 : nil }
    var replyRate: Double? { sent > 0 ? Double(replies) / Double(sent) * 100 : nil }
    var clickRate: Double? { sent > 0 ? Double(clicks) / Double(sent) * 100 : nil }
}

/// What Home may read, resolved from the session for each load.
struct HomeAccess: Equatable {
    /// Workspace analytics (`/analytics/*`, View analytics).
    var analytics: Bool
    /// `GET /emails` takes View campaigns beside Manage mailboxes.
    var mailboxList: Bool
    /// Manage mailboxes: the allowance (and its connected count) and the way to connect one.
    var manageMailboxes: Bool
    var crm: Bool
    var advisor: Bool
}

/// Home pulse: the week's dashboard, a two-week daily trend for the deltas,
/// the mailbox fleet, and what is due today. Sections degrade when a
/// permission is missing, and say so when a read fails rather than showing zero.
///
/// Connected and health totals are workspace-wide; warming and flagged rows cover the first page only, and say so.
@MainActor
@Observable
final class HomeStore {
    private(set) var dashboard: DashboardAnalytics?
    private(set) var days: [TrendDay] = []
    /// The first page of mailboxes, newest first.
    private(set) var accounts: [EmailAccount] = []
    /// Health for the loaded mailboxes only.
    private(set) var statuses: [String: AccountAnalytics] = [:]
    /// The server's total for `GET /emails`.
    private(set) var accountTotal: Int?
    /// More mailboxes exist than the first page holds.
    private(set) var accountsPartial = false
    /// Every loaded mailbox's health was read.
    private(set) var statusesComplete = false
    /// Connected mailboxes from the allowance, for a member who manages mailboxes but may not list them.
    private(set) var allowanceUsed: Int?
    private(set) var tasks: [CRMTask] = []
    private(set) var meetings: [CRMMeeting] = []
    private(set) var hasLoaded = false
    /// Open Advisor recommendations at high or critical severity.
    private(set) var advisorUrgent = 0
    /// Section reads that failed on the last load; the figures they feed are shown as unknown.
    private(set) var mailboxError: String?
    private(set) var analyticsError: String?
    private(set) var crmError: String?
    /// The member and workspace the figures were read for.
    private(set) var owner: WorkspaceOwner?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var access: HomeAccess?

    private static let pageSize = 200

    // MARK: Mailbox figures

    /// Connected mailboxes in the workspace, or nil when no read covered it.
    var mailboxTotal: Int? {
        if let accountTotal { return accountTotal }
        guard access?.mailboxList == true else { return allowanceUsed }
        // Without a server total the loaded rows are the count only when they are the whole list.
        return hasLoaded && mailboxError == nil && !accountsPartial ? accounts.count : nil
    }

    /// The mailbox list read in full or in part; false while unknown (failed or not allowed).
    var mailboxesRead: Bool { access?.mailboxList == true && hasLoaded && (mailboxError == nil || !accounts.isEmpty) }

    /// Warming among the loaded rows; a floor while `accountsPartial`.
    var warmingCount: Int { accounts.filter(\.isWarmingActive).count }

    /// Health split from the dashboard summary, or from loaded rows when they are the whole fleet; nil is unknown, never healthy.
    var healthCounts: (healthy: Int, watch: Int, failing: Int)? {
        if let health = dashboard?.accountHealth, health.totalAccounts != nil {
            return (health.healthyAccounts ?? 0, health.warningAccounts ?? 0, health.errorAccounts ?? 0)
        }
        guard access?.analytics == true, mailboxError == nil, !accountsPartial, statusesComplete else { return nil }
        let all = accounts.compactMap { statuses[$0.id]?.health?.status }
        return (all.count { $0 != "warning" && $0 != "error" }, all.count { $0 == "warning" }, all.count { $0 == "error" })
    }

    /// Mailboxes needing attention across the workspace, or nil when unknown.
    var issueCount: Int? { healthCounts.map { $0.watch + $0.failing } }

    /// Flagged mailboxes among the loaded rows, with health, worst first.
    var flaggedAccounts: [EmailAccount] {
        accounts
            .filter { statuses[$0.id]?.health?.hasIssue == true }
            .sorted { (statuses[$0.id]?.health?.score ?? 100) < (statuses[$1.id]?.health?.score ?? 100) }
    }

    /// Mailboxes with problems first, so the short list shows what matters.
    var accountsByUrgency: [EmailAccount] {
        accounts.sorted { a, b in
            let ia = statuses[a.id]?.health?.hasIssue == true
            let ib = statuses[b.id]?.health?.hasIssue == true
            if ia != ib { return ia }
            return (statuses[a.id]?.health?.score ?? 100) < (statuses[b.id]?.health?.score ?? 100)
        }
    }

    /// The last seven days and the seven before them.
    var thisWeek: HomeWindow { HomeWindow(days.suffix(7)) }
    var lastWeek: HomeWindow { HomeWindow(days.prefix(max(0, days.count - 7))) }
    var hasTrend: Bool { days.contains { $0.sent > 0 || $0.replies > 0 } }

    // MARK: Loading

    /// Forgets everything read for another member, workspace or set of permissions.
    func reset() {
        generation += 1
        dashboard = nil
        days = []
        accounts = []
        statuses = [:]
        accountTotal = nil
        accountsPartial = false
        statusesComplete = false
        allowanceUsed = nil
        tasks = []
        meetings = []
        advisorUrgent = 0
        mailboxError = nil
        analyticsError = nil
        crmError = nil
        hasLoaded = false
        access = nil
    }

    /// Reads each permitted section for its starting workspace; stale loads are discarded and disallowed sections cleared.
    func load(_ api: APIClient, access: HomeAccess, owner: WorkspaceOwner?) async {
        if owner != self.owner {
            reset()
            self.owner = owner
        } else if let previous = self.access, previous != access {
            reset()
        }
        guard let owner else { return }
        generation += 1
        let gen = generation

        async let advisorTask: Result<WorkspaceValue, Error>? = access.advisor
            ? Self.attempt(owner) { try await api.get("advisor/summary") } : nil
        async let dashboardTask: Result<DashboardAnalytics, Error>? = access.analytics
            ? Self.attempt(owner) { try await api.get("analytics/dashboard", query: ["period": "7d"]) } : nil
        async let monthTask: Result<DashboardAnalytics, Error>? = access.analytics
            ? Self.attempt(owner) { try await api.get("analytics/dashboard", query: ["period": "30d"]) } : nil
        async let fleetTask: HomeFleetRead? = access.mailboxList
            ? Self.readFleet(api, owner: owner, statuses: access.analytics) : nil
        async let allowanceTask: Result<MailboxAllowance, Error>? = access.manageMailboxes && !access.mailboxList
            ? Self.attempt(owner) { try await api.get("emails/allowance") } : nil
        async let tasksTask: Result<CRMPage<CRMTask>, Error>? = access.crm
            ? Self.attempt(owner) {
                try await api.post("crm/tasks/search", body: CRMTaskSearchBody(sortBy: "due_date"), query: ["limit": "100"])
            } : nil
        async let meetingsTask: Result<CRMPage<CRMMeeting>, Error>? = access.crm
            ? Self.attempt(owner) { try await api.get("meetings", query: ["limit": "30", "timeframe": "upcoming"]) } : nil

        let (dash, month, fleet, allowance) = await (dashboardTask, monthTask, fleetTask, allowanceTask)
        let (taskPage, meetingPage, advisorResult) = await (tasksTask, meetingsTask, advisorTask)
        guard gen == generation, owner == self.owner else { return }

        // Local days: the next midnight by the calendar, so a DST change never shifts it by an hour.
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: .now)
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday.addingTimeInterval(86400)
        withAnimation(.snappy) {
            self.access = access
            // Analytics: the week, the fortnight trend and the workspace health summary.
            if access.analytics {
                switch dash {
                case let .success(value)?:
                    dashboard = value
                    analyticsError = nil
                case let .failure(error)?:
                    if !Self.isCancellation(error) { analyticsError = error.localizedDescription }
                case nil:
                    break
                }
                if case let .success(value)? = month {
                    days = Self.lastFourteenDays(value.dailyTrend ?? [])
                } else if let dashboard {
                    days = Self.lastFourteenDays(dashboard.dailyTrend ?? [])
                }
            } else {
                dashboard = nil
                days = []
                analyticsError = nil
            }

            // Mailboxes: the first page with its health, or the allowance's count without the list.
            if access.mailboxList, let fleet {
                switch fleet.page {
                case let .success(page):
                    accounts = page.data
                    accountTotal = page.pagination?.total.map(Int.init)
                    accountsPartial = page.pagination?.nextCursor != nil || page.pagination?.hasMore == true
                    statuses = fleet.statuses
                    statusesComplete = access.analytics && fleet.statusesComplete
                    mailboxError = nil
                case let .failure(error):
                    if !Self.isCancellation(error) {
                        mailboxError = (error as? APIError)?.httpStatusForMailbox == 403
                            ? "Your role here can't list mailboxes."
                            : error.localizedDescription
                    }
                }
                allowanceUsed = nil
            } else {
                accounts = []
                statuses = [:]
                accountTotal = nil
                accountsPartial = false
                statusesComplete = false
                if access.manageMailboxes, let allowance {
                    switch allowance {
                    case let .success(value):
                        allowanceUsed = value.used
                        mailboxError = nil
                    case let .failure(error):
                        if !Self.isCancellation(error) { mailboxError = error.localizedDescription }
                    }
                } else if !access.manageMailboxes {
                    allowanceUsed = nil
                    mailboxError = nil
                }
            }

            // Today: tasks due by the end of the local day, and today's meetings.
            if access.crm {
                var failed: Error?
                switch taskPage {
                case let .success(page)?:
                    tasks = page.items
                        .filter { !$0.isDone && ($0.dueDate ?? .distantFuture) < endOfToday }
                        .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
                case let .failure(error)?:
                    failed = error
                case nil:
                    break
                }
                switch meetingPage {
                case let .success(page)?:
                    meetings = page.items
                        .filter { $0.isToday && $0.status != "canceled" }
                        .sorted { ($0.scheduledFor ?? .distantFuture) < ($1.scheduledFor ?? .distantFuture) }
                case let .failure(error)?:
                    failed = failed ?? error
                case nil:
                    break
                }
                if let failed {
                    if !Self.isCancellation(failed) { crmError = failed.localizedDescription }
                } else {
                    crmError = nil
                }
            } else {
                tasks = []
                meetings = []
                crmError = nil
            }

            if access.advisor {
                if case let .success(value)? = advisorResult {
                    let summary = value.record
                    advisorUrgent = summary.int("critical") + summary.int("high")
                }
            } else {
                advisorUrgent = 0
            }
            hasLoaded = true
        }
    }

    /// The first mailbox page with health for exactly those rows (one `email_ids` call, max 200 ids).
    private static func readFleet(_ api: APIClient, owner: WorkspaceOwner, statuses wantsStatuses: Bool) async -> HomeFleetRead {
        let page = await attempt(owner) {
            try await api.get("emails", query: ["limit": "\(pageSize)"]) as ListResponse<EmailAccount>
        }
        guard wantsStatuses, case let .success(list) = page, !list.data.isEmpty else {
            return HomeFleetRead(page: page, statuses: [:], statusesComplete: true)
        }
        let ids = list.data.prefix(pageSize).map(\.id)
        let result = await attempt(owner) {
            try await api.get(
                "analytics/accounts",
                query: ["email_ids": ids.joined(separator: ","), "limit": "\(ids.count)"]
            ) as ListResponse<AccountAnalytics>
        }
        guard case let .success(statusPage) = result else {
            return HomeFleetRead(page: page, statuses: [:], statusesComplete: false)
        }
        let map = Dictionary(statusPage.data.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return HomeFleetRead(page: page, statuses: map, statusesComplete: true)
    }

    private static func attempt<T: Sendable>(_ owner: WorkspaceOwner, _ operation: () async throws -> T) async -> Result<T, Error> {
        do {
            return .success(try await WorkspaceContext.$owner.withValue(owner) { try await operation() })
        } catch {
            return .failure(error)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let scope = error as? RequestScopeError, scope != .serverChanged { return true }
        return (error as? URLError)?.code == .cancelled
    }

    /// The trend only lists days with data; fill a continuous fortnight.
    private static func lastFourteenDays(_ points: [AnalyticsTrendPoint]) -> [TrendDay] {
        var values: [String: TrendDay] = [:]
        for point in points {
            guard let raw = point.date else { continue }
            values[String(raw.prefix(10))] = TrendDay(
                date: .now,
                sent: point.sent ?? 0,
                opens: point.opens ?? 0,
                clicks: point.clicks ?? 0,
                replies: point.replies ?? 0
            )
        }
        return TrendDay.lastDays(14, values: values)
    }
}

/// The mailbox half of a Home load: the first page and the health read for it.
struct HomeFleetRead: Sendable {
    var page: Result<ListResponse<EmailAccount>, Error>
    var statuses: [String: AccountAnalytics]
    var statusesComplete: Bool
}

// MARK: - Pieces

/// A smooth line through the values that draws itself in, with a soft fill.
struct Sparkline: View {
    let values: [Double]
    var color: Color = WTheme.accent
    var fill = true
    var lineWidth: CGFloat = 1.7
    var delay: Double = 0

    @State private var drawn: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let line = Self.path(values, in: proxy.size)
            ZStack {
                if fill {
                    Self.area(line, in: proxy.size)
                        .fill(LinearGradient(colors: [color.opacity(0.22), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: proxy.size.width * drawn)
                        }
                }
                line
                    .trim(from: 0, to: drawn)
                    .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.0).delay(delay)) { drawn = 1 }
        }
        .accessibilityHidden(true)
    }

    static func area(_ line: Path, in size: CGSize) -> Path {
        var area = line
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        return area
    }

    static func path(_ values: [Double], in size: CGSize) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let maxV = max(values.max() ?? 0, 0.0001)
        let minV = min(values.min() ?? 0, 0)
        let span = max(maxV - minV, 0.0001)
        let inset: CGFloat = 2
        let points = values.enumerated().map { i, v in
            CGPoint(
                x: size.width * CGFloat(i) / CGFloat(values.count - 1),
                y: inset + (size.height - inset * 2) * (1 - CGFloat((v - minV) / span))
            )
        }
        path.move(to: points[0])
        for i in 1 ..< points.count {
            let p0 = points[i - 1], p1 = points[i]
            let mid = (p1.x - p0.x) / 2
            path.addCurve(to: p1, control1: CGPoint(x: p0.x + mid, y: p0.y), control2: CGPoint(x: p1.x - mid, y: p1.y))
        }
        return path
    }
}

/// Week-over-week change: green when it moved the right way.
struct DeltaLabel: View {
    /// Percent change for counts, points for rates.
    let change: Double?
    var points = false
    var lowerIsBetter = false

    var body: some View {
        if let change, change.isFinite {
            let up = change >= 0
            let good = abs(change) < 0.05 ? nil : (up != lowerIsBetter)
            HStack(spacing: 2) {
                Image(systemName: up ? "arrow.up.right" : "arrow.down.right")
                    .font(.system(size: 9, weight: .bold))
                Text(points ? String(format: "%.1f pts", abs(change)) : String(format: "%.0f%%", abs(change)))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(good == nil ? WTheme.inkTertiary : (good! ? WTheme.positive : WTheme.negative))
        } else {
            Text("new")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
        }
    }

    static func percent(_ now: Int, _ before: Int) -> Double? {
        guard before > 0 else { return now > 0 ? nil : 0 }
        return (Double(now) - Double(before)) / Double(before) * 100
    }

    static func points(_ now: Double?, _ before: Double?) -> Double? {
        guard let now, let before else { return nil }
        return now - before
    }
}
