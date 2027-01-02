import SwiftUI

// MARK: - Browse model

/// Every derived lead status the server filters on (models.ValidLeadStatus), answered by `lead_status` and counted by `lead_counts`.
enum CampaignLeadBrowse: String, CaseIterable, Identifiable, Hashable {
    case all, active, pending, paused, replied, completed, bounced, failed, unsubscribed, undeliverable, skipped

    var id: String { rawValue }

    /// The wire `lead_status`; nil is every lead.
    var leadStatus: String? { self == .all ? nil : rawValue }

    var title: String { self == .all ? "All leads" : ContactLeadCriteria.statusLabel(rawValue) }

    var icon: String {
        switch self {
        case .all: "person.2.fill"
        case .active: "paperplane.fill"
        case .pending: "hourglass"
        case .paused: "pause.circle.fill"
        case .replied: "arrowshape.turn.up.left.fill"
        case .completed: "checkmark.circle.fill"
        case .bounced: "exclamationmark.arrow.circlepath"
        case .failed: "exclamationmark.triangle.fill"
        case .unsubscribed: "bell.slash.fill"
        case .undeliverable: "xmark.shield.fill"
        case .skipped: "forward.end.fill"
        }
    }

    var tone: Tone { self == .all ? .sky : ContactLeadCriteria.statusTone(rawValue) }

    func count(_ c: CampaignLeadFunnelCounts?) -> Int? {
        guard let c else { return nil }
        switch self {
        case .all: return c.total
        case .active: return c.processing
        case .pending: return c.queued
        case .paused: return c.paused
        case .replied: return c.replied
        case .completed: return c.completed
        case .bounced: return c.bounced
        case .failed: return c.failed
        case .unsubscribed: return c.unsubscribed
        case .undeliverable: return c.undeliverable
        case .skipped: return c.skipped
        }
    }

    /// The scope rows always shown; the rest appear once the campaign has any.
    var alwaysShown: Bool { [.all, .active, .pending, .replied].contains(self) }

    var emptyTitle: String {
        switch self {
        case .all: "No leads yet"
        case .active: "Nothing sending right now"
        case .pending: "Nothing queued"
        case .paused: "No paused leads"
        case .replied: "No replies yet"
        case .completed: "No finished leads"
        case .bounced: "No bounces"
        case .failed: "No failed leads"
        case .unsubscribed: "Nobody unsubscribed"
        case .undeliverable: "No undeliverable leads"
        case .skipped: "No skipped leads"
        }
    }

    var emptyMessage: String {
        switch self {
        case .all: "Leads added to this campaign show up here."
        case .active: "Leads mid-sequence show up here while the campaign is active."
        case .pending: "Leads waiting for their first send appear here."
        case .paused: "Leads held by an out-of-office reply, your CRM, a review or a teammate show up here."
        case .replied: "Leads who reply land here."
        case .completed: "Leads sent every step without a reply show up here."
        case .bounced: "Hard-bounced leads show up here."
        case .failed: "Leads whose sends kept failing show up here."
        case .unsubscribed: "Unsubscribed leads show up here."
        case .undeliverable: "Leads whose address failed verification, so the campaign skips them, show up here."
        case .skipped: "Leads on an email provider this campaign's rules skip show up here."
        }
    }
}

/// models.CampaignLeadCounts: campaign-wide status and engagement totals, independent of the request's filters.
struct CampaignLeadFunnelCounts: Decodable, Sendable, Equatable {
    var total: Int?
    var queued: Int?
    var processing: Int?
    var completed: Int?
    var replied: Int?
    var bounced: Int?
    var failed: Int?
    var unsubscribed: Int?
    var paused: Int?
    var undeliverable: Int?
    var skipped: Int?
    var contacted: Int?
    var opened: Int?
    var clicked: Int?
    var repliedAny: Int?

    enum CodingKeys: String, CodingKey {
        case total, queued, processing, completed, replied, bounced, failed, unsubscribed, paused, undeliverable, skipped
        case contacted, opened, clicked
        case repliedAny = "replied_any"
    }

    /// The engagement drill-downs with a campaign total behind them.
    var engagementRows: [(id: String, label: String, count: Int?)] {
        [("opened", "Opened", opened), ("clicked", "Clicked", clicked), ("replied", "Replied", repliedAny)]
    }

    /// Takes leads out of their status bucket and the total after a confirmed removal.
    mutating func remove(status: String?) {
        func dec(_ v: inout Int?) { if let n = v { v = max(0, n - 1) } }
        dec(&total)
        switch status {
        case "active": dec(&processing)
        case "replied": dec(&replied)
        case "bounced": dec(&bounced)
        case "unsubscribed": dec(&unsubscribed)
        case "completed": dec(&completed)
        case "failed": dec(&failed)
        case "paused": dec(&paused)
        case "undeliverable": dec(&undeliverable)
        case "skipped": dec(&skipped)
        default: dec(&queued)
        }
    }
}

/// What a lead row carries beyond CampaignLead: the live hold and the address verdict.
struct CampaignLeadExtra: Decodable, Sendable {
    struct Hold: Decodable, Sendable, Hashable {
        var since: Date?
        var until: Date?
        var reason: String?
        var source: String?
    }

    struct Progress: Decodable, Sendable {
        var status: String?
        var hold: Hold?
        var machineOpened: Int?

        enum CodingKeys: String, CodingKey {
            case status, hold
            case machineOpened = "machine_opened"
        }
    }

    var id: String
    var progress: Progress?
    var verificationStatus: String?
    var verificationCheckedAt: Date?
    var verificationRequestedAt: Date?
    var verificationConfidence: Int?
    var verificationSubStatus: String?
    var verificationSource: String?
    var verificationProvider: String?

    enum CodingKeys: String, CodingKey {
        case id
        case progress = "campaign_lead"
        case verificationStatus = "verification_status"
        case verificationCheckedAt = "verification_checked_at"
        case verificationRequestedAt = "verification_requested_at"
        case verificationConfidence = "verification_confidence"
        case verificationSubStatus = "verification_sub_status"
        case verificationSource = "verification_source"
        case verificationProvider = "verification_provider"
    }

    var verification: ContactVerificationState {
        ContactVerificationState(
            status: ContactVerification(wire: verificationStatus),
            checkedAt: verificationCheckedAt,
            requestedAt: verificationRequestedAt,
            confidence: verificationConfidence,
            subStatus: verificationSubStatus,
            source: verificationSource,
            provider: verificationProvider
        )
    }

    /// The row's status words: a held lead says why it waits, whatever bucket it is in.
    var statusLabel: String {
        let status = progress?.status ?? "pending"
        if let hold = progress?.hold, status != "replied", status != "bounced", status != "unsubscribed" {
            switch hold.source {
            case "review": return "Waiting for review"
            case "out_of_office": return "Out of office"
            case "cc": return "Copied on another lead"
            case "crm": return "Held by CRM"
            default: return "Paused"
            }
        }
        return ContactLeadCriteria.statusLabel(status)
    }

    var statusTone: Tone {
        if progress?.hold != nil, !["replied", "bounced", "unsubscribed"].contains(progress?.status ?? "") { return .amber }
        return ContactLeadCriteria.statusTone(progress?.status)
    }
}

/// One search page as the Leads tab reads it: rows, their extras, and the full lead counts.
struct CampaignLeadsSearchPage: Decodable, Sendable {
    var data: [CampaignLead]
    var extras: [CampaignLeadExtra]
    var pagination: Pagination?
    var leadCounts: CampaignLeadCounts?
    var funnel: CampaignLeadFunnelCounts?

    enum CodingKeys: String, CodingKey {
        case data, pagination
        case leadCounts = "lead_counts"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try c.decodeIfPresent([CampaignLead].self, forKey: .data) ?? []
        // The extras ride the same rows; a row that does not decode costs its extras, never the page.
        extras = (try? c.decodeIfPresent([CampaignLeadExtra].self, forKey: .data)) ?? []
        pagination = try c.decodeIfPresent(Pagination.self, forKey: .pagination)
        leadCounts = try c.decodeIfPresent(CampaignLeadCounts.self, forKey: .leadCounts)
        funnel = try? c.decodeIfPresent(CampaignLeadFunnelCounts.self, forKey: .leadCounts)
    }
}

// MARK: - Drawer

/// Leads drawer: each status and engagement total from `lead_counts`, campaign-wide rather than for the filtered list.
struct CampaignLeadsSidebar: View {
    let store: CampaignLeadsStore
    let campaignName: String
    let selection: CampaignLeadBrowse
    let topInset: CGFloat
    let revealed: Bool
    let onSelect: (CampaignLeadBrowse) -> Void
    /// Drills into one engagement bucket over every lead.
    var onEngagement: (String) -> Void = { _ in }

    @Namespace private var activeNS

    private var statuses: [CampaignLeadBrowse] {
        CampaignLeadBrowse.allCases.filter { $0.alwaysShown || ($0.count(store.funnel) ?? 0) > 0 || $0 == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hero
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sectionLabel("Status")
                    ForEach(Array(statuses.enumerated()), id: \.element) { index, scope in
                        row(
                            index: index,
                            icon: scope.icon,
                            title: scope.title,
                            count: scope.count(store.funnel),
                            tone: scope.tone,
                            live: scope == .active,
                            selected: selection == scope && store.filters.engagement == nil
                        ) { onSelect(scope) }
                    }
                    if let funnel = store.funnel, (funnel.contacted ?? 0) > 0 {
                        sectionLabel("Engagement")
                        ForEach(Array(funnel.engagementRows.enumerated()), id: \.element.id) { offset, item in
                            row(
                                index: statuses.count + offset,
                                icon: icon(item.id),
                                title: item.label,
                                count: item.count,
                                tone: .indigo,
                                live: false,
                                selected: selection == .all && store.filters.engagement == item.id
                            ) { onEngagement(item.id) }
                        }
                        Text("Out of \((funnel.contacted ?? 0).formatted()) leads sent at least one email.")
                            .font(.system(size: 12))
                            .foregroundStyle(WTheme.inkTertiary)
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .opacity(revealed ? 1 : 0)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
        }
        .background(WTheme.canvas)
    }

    private func icon(_ engagement: String) -> String {
        switch engagement {
        case "opened": "envelope.open.fill"
        case "clicked": "cursorarrow.click.2"
        default: "arrowshape.turn.up.left.fill"
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Leads")
                .displayFont(28, weight: .semibold)
                .foregroundStyle(WTheme.ink)
            if !campaignName.isEmpty {
                Text(campaignName)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, topInset + 14)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionLabel(_ text: String) -> some View {
        EyebrowLabel(text)
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    // MARK: Rows

    private func row(index: Int, icon: String, title: String, count: Int?, tone: Tone, live: Bool, selected: Bool, action: @escaping () -> Void) -> some View {
        let pulsing = live && (count ?? 0) > 0
        return Button(action: action) {
            HStack(spacing: 13) {
                Group {
                    if pulsing {
                        Circle()
                            .fill(tone.color)
                            .frame(width: 8, height: 8)
                            .modifier(PingEffect(active: true, color: tone.color))
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(selected ? WTheme.ink : WTheme.inkTertiary)
                    }
                }
                .frame(width: 24)
                Text(title)
                    .font(.system(size: 14.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? WTheme.ink : WTheme.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let count, count > 0 {
                    Text(WFormat.compact(count))
                        .font(WFont.meta(11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(selected ? WTheme.ink : WTheme.inkTertiary)
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background {
                if selected {
                    Capsule()
                        .fill(WTheme.fill)
                        .matchedGeometryEffect(id: "leaddrawer-active", in: activeNS)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(TapScaleStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .opacity(revealed ? 1 : 0)
        .offset(x: revealed ? 0 : -18)
        .animation(
            .spring(response: 0.42, dampingFraction: 0.82)
                .delay(revealed ? 0.03 + min(Double(index), 14) * 0.024 : 0),
            value: revealed
        )
    }
}
