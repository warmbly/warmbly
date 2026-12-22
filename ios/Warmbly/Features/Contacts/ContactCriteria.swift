import SwiftUI

// Search criteria shared by Contacts and a campaign's Leads, mirroring models.SearchContacts and the dashboard's FilterBar.

// MARK: - Verification

/// emailverify.Status; "unknown" (or a missing field) means not verified yet, never invalid.
enum ContactVerification: String, CaseIterable, Hashable, Sendable {
    case valid, risky, invalid, unknown

    init(wire: String?) {
        self = ContactVerification(rawValue: (wire ?? "").lowercased()) ?? .unknown
    }

    /// The dashboard's badge words.
    var label: String {
        switch self {
        case .valid: "Deliverable"
        case .risky: "Risky"
        case .invalid: "Undeliverable"
        case .unknown: "Not verified yet"
        }
    }

    /// The filter's words, where "unknown" is a choice rather than a state.
    var filterLabel: String { self == .unknown ? "Unverified" : label }

    var symbol: String {
        switch self {
        case .valid: "checkmark.shield.fill"
        case .risky: "exclamationmark.triangle.fill"
        case .invalid: "xmark.shield.fill"
        case .unknown: "circle.dashed"
        }
    }

    var tone: Tone {
        switch self {
        case .valid: .emerald
        case .risky: .amber
        case .invalid: .rose
        case .unknown: .slate
        }
    }
}

/// One contact's verification as the row and the detail present it.
struct ContactVerificationState: Hashable, Sendable {
    var status: ContactVerification
    var checkedAt: Date?
    var requestedAt: Date?
    var confidence: Int?
    var subStatus: String?
    var source: String?
    var provider: String?

    /// A re-check is queued, or the address was never checked at all.
    var isPending: Bool { requestedAt != nil || (status == .unknown && checkedAt == nil) }
    var isRecheck: Bool { requestedAt != nil && checkedAt != nil }

    /// "Risky · catch-all domain · 80% sure · re-check queued".
    var summary: String {
        var parts = [status.label]
        if let sub = subStatus.flatMap(Self.subLabel) { parts.append(sub) }
        if let confidence, confidence > 0 { parts.append("\(confidence)% sure") }
        if let src = sourceLabel { parts.append(src) }
        if isRecheck { parts.append("re-check queued") } else if isPending, status == .unknown { parts.append("check queued") }
        return parts.joined(separator: " · ")
    }

    /// Short row words; nil when the badge alone says enough.
    var rowLabel: String {
        if isRecheck { return "\(status.label), re-checking" }
        if isPending, status == .unknown { return "Verification pending" }
        return status.label
    }

    var sourceLabel: String? {
        switch source {
        case "probe": "checked by Warmbly"
        case "provider": provider.map { $0.isEmpty ? "verified with a verification service" : "verified with \($0.workspaceLabel)" } ?? "verified with a verification service"
        case "imported": "imported with the list"
        case "manual": "marked by a teammate"
        default: nil
        }
    }

    static func subLabel(_ raw: String) -> String? {
        switch raw {
        case "catch_all": "catch-all domain"
        case "disposable": "disposable domain"
        case "role": "shared inbox"
        case "spamtrap": "spam trap"
        case "mailbox_full": "mailbox full"
        case "no_mx": "no mail server"
        case "syntax": "malformed"
        case "undisclosed": "provider does not disclose mailboxes"
        default: nil
        }
    }
}

/// Workspace-wide counts independent of the search; pending includes queued re-checks, so it overlaps the verdicts.
struct ContactVerificationCounts: Codable, Hashable, Sendable {
    var valid: Int?
    var risky: Int?
    var invalid: Int?
    var unknown: Int?
    var pending: Int?

    func count(_ status: ContactVerification) -> Int? {
        switch status {
        case .valid: valid
        case .risky: risky
        case .invalid: invalid
        case .unknown: unknown
        }
    }
}

/// A small verification mark for a row; "unknown" with no check is a dashed circle, never a warning.
struct ContactVerificationBadge: View {
    let state: ContactVerificationState
    var showsLabel = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: state.isPending && state.status == .unknown ? "circle.dashed" : state.status.symbol)
                .font(.system(size: 11, weight: .semibold))
                .symbolEffect(.rotate, isActive: state.isPending)
            if showsLabel {
                Text(state.rowLabel).lineLimit(1)
            }
        }
        .foregroundStyle(state.status == .unknown ? WTheme.inkTertiary : state.status.tone.color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.summary)
    }
}

// MARK: - Date bounds

/// A picked day is sent as local midnight and compared strictly, so "from" includes the day and "before" excludes it.
enum ContactDateBound {
    static func start(_ date: Date) -> Date { Calendar.current.startOfDay(for: date) }
    static func wire(_ date: Date) -> String { start(date).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: false)) }
}

// MARK: - Mail hosts

/// mailhost.Host values and their display names, in the server's stable order.
enum ContactMailHost {
    static let known: [(id: String, label: String)] = [
        ("google_workspace", "Google Workspace"), ("gmail", "Gmail"), ("microsoft365", "Microsoft 365"),
        ("outlook", "Outlook.com"), ("zoho", "Zoho Mail"), ("yahoo", "Yahoo Mail"), ("aol", "AOL Mail"),
        ("icloud", "iCloud Mail"), ("fastmail", "Fastmail"), ("godaddy", "GoDaddy"),
        ("namecheap", "Namecheap Private Email"), ("ionos", "IONOS"), ("hostinger", "Hostinger"),
        ("ovh", "OVHcloud"), ("migadu", "Migadu"), ("purelymail", "Purelymail"), ("rackspace", "Rackspace Email"),
        ("yandex", "Yandex Mail"), ("gmx", "GMX"), ("proton", "Proton Mail"), ("other", "Other provider"),
    ]
    /// The empty host: the provider check has not reached the address, or found nothing.
    static let undetected = ""
    static let undetectedLabel = "Unknown or not checked yet"

    static func label(_ id: String) -> String {
        if id.isEmpty { return undetectedLabel }
        return known.first { $0.id == id }?.label ?? id.workspaceLabel
    }
}

// MARK: - Lead criteria (exactly one campaign)

/// models.ValidLeadStatus with the dashboard's words; a status a newer server adds still reads.
enum ContactLeadCriteria {
    static let statuses: [(id: String, label: String)] = [
        ("pending", "Queued"), ("active", "Processing"), ("completed", "Done"), ("replied", "Replied"),
        ("bounced", "Bounced"), ("failed", "Failed"), ("unsubscribed", "Unsubscribed"),
        ("paused", "Paused"), ("undeliverable", "Undeliverable"),
    ]
    /// models.ValidLeadEngagement. The not_* forms only match leads sent at least one step.
    static let engagements: [(id: String, label: String)] = [
        ("opened", "Opened"), ("not_opened", "Not opened"), ("clicked", "Clicked"), ("not_clicked", "Not clicked"),
        ("replied", "Replied"), ("not_replied", "Not replied"), ("bounced", "Bounced"),
    ]

    static func statusLabel(_ id: String) -> String { statuses.first { $0.id == id }?.label ?? id.workspaceLabel }
    static func engagementLabel(_ id: String) -> String { engagements.first { $0.id == id }?.label ?? id.workspaceLabel }

    static func statusTone(_ id: String?) -> Tone {
        switch id {
        case "active": .sky
        case "replied", "completed": .emerald
        case "bounced", "failed", "undeliverable": .rose
        case "paused": .amber
        default: .slate
        }
    }
}

// MARK: - Segments and campaigns to filter by

/// A saved segment the filter can name (GET /segments).
struct ContactSegmentOption: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String?
    var color: String?
    var contactCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, color
        case contactCount = "contact_count"
    }

    var title: String { (name?.isEmpty == false ? name : nil) ?? "Untitled segment" }
}

/// Filter options loaded once per workspace; an unreadable list stays nil and hides, and chosen ids keep a placeholder name.
@MainActor
@Observable
final class ContactCriteriaOptions {
    private(set) var segments: [ContactSegmentOption]?
    private(set) var campaigns: [ContactMiniCampaign]?
    private(set) var segmentsFailed = false
    private(set) var campaignsFailed = false
    private var org: String?

    func load(_ api: APIClient, org: String?, segments wantSegments: Bool, campaigns wantCampaigns: Bool) async {
        if self.org != org {
            self.org = org
            segments = nil
            campaigns = nil
        }
        if wantSegments, segments == nil {
            let answer: ListResponse<ContactSegmentOption>? = try? await api.get("segments")
            guard self.org == org else { return }
            segments = answer?.data
            segmentsFailed = answer == nil
        }
        if wantCampaigns, campaigns == nil {
            let all = await ContactCampaignOptions.loadAll(api)
            guard self.org == org else { return }
            campaigns = all
            campaignsFailed = all == nil
        }
    }

    func segmentName(_ id: String) -> String { segments?.first { $0.id == id }?.title ?? "Segment" }
    func campaignName(_ id: String) -> String { campaigns?.first { $0.id == id }?.name ?? "Campaign" }
}

// MARK: - Readable summary

/// One removable criterion, as the list header shows it.
struct ContactFilterChip: Identifiable, Hashable {
    enum Key: Hashable {
        case customField(UUID), categories, segments, campaigns, subscribed, minCampaigns, maxCampaigns
        case createdAfter, createdBefore, updatedAfter, updatedBefore, verification, mailHosts, leadStatus, engagement
    }

    let key: Key
    let text: String
    var id: Key { key }
}

extension ContactAdvancedFilters {
    /// Every active criterion in words, in the sheet's order.
    @MainActor
    func chips(categories: [ContactCategory], options: ContactCriteriaOptions?, fixedCampaign: String?) -> [ContactFilterChip] {
        let f = normalized(fixedCampaign: fixedCampaign)
        var out: [ContactFilterChip] = []
        func names(_ ids: Set<String>, _ name: (String) -> String) -> String {
            let list = ids.map(name).sorted()
            return list.count <= 2 ? list.joined(separator: ", ") : "\(list[0]) and \(list.count - 1) more"
        }
        if let v = f.verification { out.append(.init(key: .verification, text: v.filterLabel)) }
        if !f.mailHosts.isEmpty { out.append(.init(key: .mailHosts, text: names(f.mailHosts, ContactMailHost.label))) }
        if let s = f.leadStatus { out.append(.init(key: .leadStatus, text: "Lead: \(ContactLeadCriteria.statusLabel(s))")) }
        if let e = f.engagement { out.append(.init(key: .engagement, text: ContactLeadCriteria.engagementLabel(e))) }
        if !f.campaignIDs.isEmpty {
            out.append(.init(key: .campaigns, text: "In " + names(f.campaignIDs) { options?.campaignName($0) ?? "Campaign" }))
        }
        if !f.segmentIDs.isEmpty {
            out.append(.init(key: .segments, text: names(f.segmentIDs) { options?.segmentName($0) ?? "Segment" }))
        }
        if !f.categoryIDs.isEmpty {
            out.append(.init(key: .categories, text: names(f.categoryIDs) { id in categories.first { $0.id == id }?.title ?? "Category" }))
        }
        if let s = f.subscribed { out.append(.init(key: .subscribed, text: s ? "Subscribed" : "Unsubscribed")) }
        if let n = f.minCampaigns { out.append(.init(key: .minCampaigns, text: "In \(n)+ campaigns")) }
        if let n = f.maxCampaigns { out.append(.init(key: .maxCampaigns, text: "In at most \(n) campaign\(n == 1 ? "" : "s")")) }
        let day: (Date) -> String = { $0.formatted(date: .abbreviated, time: .omitted) }
        if let d = f.createdAfter { out.append(.init(key: .createdAfter, text: "Added from \(day(d))")) }
        if let d = f.createdBefore { out.append(.init(key: .createdBefore, text: "Added before \(day(d))")) }
        if let d = f.updatedAfter { out.append(.init(key: .updatedAfter, text: "Updated from \(day(d))")) }
        if let d = f.updatedBefore { out.append(.init(key: .updatedBefore, text: "Updated before \(day(d))")) }
        for field in f.customFields where field.isComplete {
            out.append(.init(key: .customField(field.id), text: "\(field.name) \(field.type.label.lowercased()) \(field.value)"))
        }
        return out
    }

    /// The same criteria without one chip.
    func removing(_ key: ContactFilterChip.Key) -> ContactAdvancedFilters {
        var next = self
        switch key {
        case let .customField(id): next.customFields.removeAll { $0.id == id }
        case .categories: next.categoryIDs = []
        case .segments: next.segmentIDs = []
        case .campaigns:
            next.campaignIDs = []
            next.leadStatus = nil
            next.engagement = nil
        case .subscribed: next.subscribed = nil
        case .minCampaigns: next.minCampaigns = nil
        case .maxCampaigns: next.maxCampaigns = nil
        case .createdAfter: next.createdAfter = nil
        case .createdBefore: next.createdBefore = nil
        case .updatedAfter: next.updatedAfter = nil
        case .updatedBefore: next.updatedBefore = nil
        case .verification: next.verification = nil
        case .mailHosts: next.mailHosts = []
        case .leadStatus: next.leadStatus = nil
        case .engagement: next.engagement = nil
        }
        return next
    }
}

/// A horizontal row of the active criteria, each removable, with a clear-all at the end.
struct ContactFilterChipsBar: View {
    let chips: [ContactFilterChip]
    let onRemove: (ContactFilterChip.Key) -> Void
    let onClear: () -> Void
    var onEdit: () -> Void = {}

    var body: some View {
        if !chips.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(chips) { chip in
                        HStack(spacing: 4) {
                            Button(action: onEdit) {
                                Text(chip.text)
                                    .lineLimit(1)
                                    .frame(minHeight: 32)
                            }
                            .buttonStyle(.plain)
                            Button { onRemove(chip.key) } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .frame(width: 24, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(chip.text)")
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .padding(.leading, 10)
                        .padding(.trailing, 2)
                        .background(WTheme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                    }
                    if chips.count > 1 {
                        Button("Clear all", action: onClear)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WTheme.accent)
                            .frame(minHeight: 32)
                            .padding(.horizontal, 6)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 4)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}
