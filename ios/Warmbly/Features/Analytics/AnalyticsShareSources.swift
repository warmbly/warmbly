import Foundation

/// Share cards from on-screen numbers, refused while a read is running or failed, the scope is unconfirmed, or the dates differ.
@MainActor
enum AnalyticsShareSources {
    // MARK: Analytics overview

    static func overview(store: AnalyticsStore, access: AnalyticsAccess) -> ShareCardAvailability {
        guard access.canView, store.context == access.context else {
            return .unavailable("These numbers belong to another sign-in, workspace or access.")
        }
        let slot = store.dashboardSlot
        if slot.loading { return .unavailable("The overview is still loading.") }
        if let failure = slot.failure {
            return .unavailable(slot.value == nil ? "The overview couldn't be read." : "The last refresh failed (\(failure.message)), so these numbers may be out of date.")
        }
        guard let dashboard = slot.value, let key = slot.key, let readAt = slot.loadedAt else {
            return .unavailable("The overview hasn't loaded yet.")
        }
        let period = store.period
        let filter = store.campaignFilter
        // The answer on screen must be the one asked for this period and filter, the way the store keys its reads.
        guard key == AnalyticsStore.dashboardKey(context: access.context, period: period, filter: filter) else {
            return .unavailable("The period or campaign filter changed since these numbers were read.")
        }
        guard dashboard.period == nil || dashboard.period == period.rawValue else {
            return .unavailable("The overview answered for a different period.")
        }
        if let problem = scopeProblem(dashboard.scope, filter: filter, unrecognised: store.unrecognisedFilter) {
            return .unavailable(problem)
        }
        let series: ShareCardSeries
        switch Self.series(days: period.days, readAt: readAt, trend: dashboard.dailyTrend) {
        case let .success(read): series = read
        case let .failure(refusal): return .unavailable(refusal.message)
        }
        let window = ShareCardFormat.window(series.days.first ?? readAt, series.days.last ?? readAt)
        let title: String = if filter.isEmpty {
            access.restricted ? "Campaign performance" : "Workspace performance"
        } else {
            // Only names the server confirmed; anything else is a count.
            store.scopeLabel { _ in nil }
        }
        let stats = dashboard.overallStats
        let sent = ShareCardFormat.validCount(stats?.totalEmailsSent)
        var bounce = ShareCardFormat.rate("Bounce rate", stats?.bounceRate, sent: sent, detail: "hard + soft")
        if bounce.tone == .normal, let bounces = ShareCardFormat.validCount(stats?.totalBounces) {
            bounce.detail = "\(bounces.formatted()) \(bounces == 1 ? "bounce" : "bounces")"
        }
        let content = ShareCardContent(
            eyebrow: "Last \(period.days) days · \(window) · UTC",
            title: title,
            metrics: [
                ShareCardFormat.sent(sent),
                ShareCardFormat.openRate(stats?.openRate, tracked: stats?.openTrackedSent, sent: sent),
                ShareCardFormat.rate("Reply rate", stats?.replyRate, sent: sent, detail: "incl. positive"),
                bounce,
            ],
            trend: series.checked(against: sent),
            trendCaption: "Sends per day",
            note: stats == nil ? "Totals weren't in this answer." : nil,
            fileStem: "analytics-\(period.rawValue)"
        )
        return .ready(ShareCardSnapshot(content: content, binding: "analytics|\(APIClient.originKey())|\(key)|\(window)", readAt: readAt))
    }

    /// Why the server's echo of the filter doesn't prove the card covers exactly the picked campaigns and folders.
    private static func scopeProblem(_ scope: AnalyticsDashboardScope?, filter: AnalyticsCampaignFilter,
                                     unrecognised: AnalyticsCampaignFilter) -> String? {
        guard !filter.isEmpty else {
            return scope == nil ? nil : "The overview answered for a campaign filter that isn't picked."
        }
        // The server's echo of the filter is what confirms the scope; without it the label could be wrong.
        guard let scope else { return "The campaign filter couldn't be confirmed." }
        if !unrecognised.isEmpty { return "Part of the campaign filter is no longer available." }
        let campaigns = (scope.campaigns ?? []).map(\.id)
        let folders = (scope.folders ?? []).map(\.id)
        guard Set(campaigns).count == campaigns.count, Set(folders).count == folders.count,
              Set(campaigns) == filter.campaigns, Set(folders) == filter.folders else {
            return "The overview answered for different campaigns or folders than the ones picked."
        }
        guard let count = scope.campaignCount, count >= 0 else { return "The overview didn't say how many campaigns it covers." }
        if count == 0 { return "The picked campaigns and folders cover no campaigns you can see." }
        return nil
    }

    private enum SeriesRefusal: Error {
        case outside

        var message: String { "The daily numbers fall outside the dates they were asked for." }
    }

    /// The period's UTC days up to the read day: omitted is 0, countless is unknown; a day outside refuses the card, a malformed list drops the daily numbers.
    private static func series(days count: Int, readAt: Date, trend: [AnalyticsTrendPoint]?) -> Result<ShareCardSeries, SeriesRefusal> {
        let window = AnalyticsWindow.utcDays(count, now: readAt)
        guard count > 0, let start = CampaignDay.parse(window.from) else { return .failure(.outside) }
        let days = (0 ..< count).compactMap { CampaignDay.adding($0, to: start) }
        guard days.count == count else { return .failure(.outside) }
        let unreadable = ShareCardSeries(days: days, values: days.map { _ in nil },
                                         unavailable: "The daily numbers in this answer couldn't be read, so they're left off.")
        guard let trend else {
            return .success(ShareCardSeries(days: days, values: days.map { _ in nil }, unavailable: "This answer had no daily numbers."))
        }
        var byDay: [Date: Int?] = [:]
        for point in trend {
            guard let raw = point.date, let day = CampaignDay.parse(raw) else { return .success(unreadable) }
            guard day >= start, let last = days.last, day <= last else { return .failure(.outside) }
            guard byDay[day] == nil else { return .success(unreadable) }
            if let sent = point.sent, sent < 0 { return .success(unreadable) }
            byDay[day] = .some(point.sent)
        }
        return .success(ShareCardSeries(days: days, values: days.map { byDay[$0] ?? 0 }))
    }

    // MARK: Campaign

    /// Period results plus daily sends over the same days; refused while either is loading or failed, or when their days differ.
    static func campaign(_ campaign: Campaign, store: CampaignOverviewStore, session: SessionStore) -> ShareCardAvailability {
        guard let key = store.key, key.campaignID == campaign.id, key.shell == session.shellIdentity,
              key.owner == session.workspaceOwner, key.origin == APIClient.originKey(), key.analytics,
              session.can(.viewAnalytics) else {
            return .unavailable("These numbers belong to another server, sign-in, workspace or access.")
        }
        let period = store.period
        let summarySection = store.summary
        if summarySection.loading { return .unavailable("The campaign's numbers are still loading.") }
        if let issue = summarySection.issue { return .unavailable("The campaign's numbers couldn't be refreshed. \(issue)") }
        guard let report = summarySection.value, report.period == period, let summary = report.analytics.summary else {
            return .unavailable("The campaign's numbers haven't loaded yet.")
        }
        guard let covered = report.covered else {
            return .unavailable("This server didn't say which days these numbers cover, so they can't go on a card.")
        }
        if store.isOutdated { return .unavailable("The period has moved on to a new UTC day. Refresh to share it.") }
        let dailySection = store.daily
        if dailySection.loading { return .unavailable("The campaign's activity is still loading.") }
        if let reason = store.dailyUnavailable { return .unavailable(reason) }
        if let issue = dailySection.issue { return .unavailable("The campaign's activity couldn't be refreshed. \(issue)") }
        guard let series = dailySection.value, series.period == period else {
            return .unavailable("The campaign's activity hasn't loaded yet.")
        }
        guard series.window == covered, series.days.count == covered.dayCount,
              series.days.first?.date == covered.from, series.days.last?.date == covered.to else {
            return .unavailable("The activity answered for different dates than the numbers.")
        }
        let window = ShareCardFormat.window(covered.from, covered.to)
        let sent = summary.emailsSent
        var positive = ShareCardFormat.rate("Positive rate", summary.positiveReplyRate, sent: sent, detail: nil)
        if positive.tone == .normal {
            positive.detail = summary.positiveReplies.map { "\($0.formatted()) positive" } ?? "count unavailable"
        }
        let eyebrow: String = switch period {
        case .preset(.all): "Campaign · All time · \(window) · UTC"
        case let .preset(preset): "Campaign · \(preset.label) · \(window) · UTC"
        case .custom: "Campaign · \(window) · UTC"
        }
        let content = ShareCardContent(
            eyebrow: eyebrow,
            title: campaign.name.isEmpty ? "Campaign" : campaign.name,
            metrics: [
                ShareCardFormat.sent(sent),
                ShareCardFormat.openRate(summary.openRate, tracked: summary.openTrackedSent, sent: sent),
                ShareCardFormat.rate("Reply rate", summary.replyRate, sent: sent, detail: "incl. positive"),
                positive,
            ],
            trend: ShareCardSeries(days: series.days.map(\.date), values: series.days.map(\.sent)).checked(against: sent),
            trendCaption: "Sends per day · \(window) · UTC",
            note: series.days.contains { $0.sent == nil } ? "Some days came back without a send count." : nil,
            fileStem: "campaign-\(period.isAllTime ? "all-time" : CampaignDay.string(covered.from) + "-" + CampaignDay.string(covered.to))"
        )
        return .ready(ShareCardSnapshot(
            content: content,
            binding: "campaign|\(key.origin)|\(session.shellIdentity)|\(campaign.id)|\(period.id)|\(CampaignDay.string(covered.from))|\(CampaignDay.string(covered.to))",
            readAt: min(report.readAt, series.readAt)
        ))
    }
}
