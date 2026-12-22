import SwiftUI

/// The six Deliverability cards a member can hide, named and ordered as the web's Customize menu lists them.
enum DeliverabilitySection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case chart, totals, placement, providers, mailboxes, campaigns

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chart: "Over time"
        case .totals: "Window totals"
        case .placement: "Warmup inbox placement"
        case .providers: "Seed test placement by provider"
        case .mailboxes: "Mailboxes at risk"
        case .campaigns: "Campaigns at risk"
        }
    }

    var symbol: String {
        switch self {
        case .chart: "chart.xyaxis.line"
        case .totals: "sum"
        case .placement: "flame"
        case .providers: "tray.full"
        case .mailboxes: "envelope.badge"
        case .campaigns: "megaphone"
        }
    }
}

/// What the analytics screens draw for one member, workspace, role and server. Display only: nothing here is read or sent.
struct AnalyticsDisplayChoices: Equatable, Sendable {
    /// Overview trend series left off the chart; never all four.
    var hiddenTrend: Set<TrendChart.Metric> = []
    /// Deliverability chart series drawn; never empty.
    var deliverabilityMetrics: Set<DeliverabilityMetric> = [.bounces, .complaints, .replies]
    var hiddenSections: Set<DeliverabilitySection> = []
}

/// In-memory display choices per server, account, workspace, role and access, as the web keeps them per session; never written to disk.
@MainActor
@Observable
final class AnalyticsDisplayMemory {
    static let shared = AnalyticsDisplayMemory()

    struct Owner: Equatable {
        /// `AnalyticsAccess.context`: server, account, workspace, role, grants.
        let context: String
        let signIn: Int

        @MainActor
        init(access: AnalyticsAccess, session: SessionStore) {
            context = access.context
            signIn = session.clientPreviewSignIn
        }
    }

    private var signIn: Int?
    private var entries: [String: AnalyticsDisplayChoices] = [:]

    private init() {}

    func choices(_ owner: Owner) -> AnalyticsDisplayChoices {
        guard signIn == owner.signIn else { return AnalyticsDisplayChoices() }
        return entries[owner.context] ?? AnalyticsDisplayChoices()
    }

    func update(_ owner: Owner, _ change: (inout AnalyticsDisplayChoices) -> Void) {
        if signIn != owner.signIn {
            // Another sign-in: everything chosen under the last one goes.
            entries = [:]
            signIn = owner.signIn
        }
        var next = entries[owner.context] ?? AnalyticsDisplayChoices()
        change(&next)
        if next.hiddenTrend.count >= TrendChart.Metric.allCases.count { next.hiddenTrend.remove(.sent) }
        if next.deliverabilityMetrics.isEmpty { next.deliverabilityMetrics = [.bounces] }
        entries[owner.context] = next
    }
}
