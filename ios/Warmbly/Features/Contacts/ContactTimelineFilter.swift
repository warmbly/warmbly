import SwiftUI

// MARK: - Filter model (web ActivityTab FILTERS and applyFilters)

/// The dashboard's nine activity groups, matched on the event's `type`.
enum ContactTimelineGroup: String, CaseIterable, Identifiable, Hashable {
    case all, emails, replies, deliverability, notes, meetings, campaigns, lifecycle, website

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .emails: "Emails"
        case .replies: "Replies"
        case .deliverability: "Deliverability"
        case .notes: "Notes"
        case .meetings: "Meetings"
        case .campaigns: "Campaigns"
        case .lifecycle: "Lifecycle"
        case .website: "Website"
        }
    }

    private static let campaignTypes: Set<String> = ["campaign_added", "campaign_removed"]

    private var types: Set<String>? {
        switch self {
        case .all: nil
        case .emails: ["email_sent", "email_opened", "email_clicked", "email_bounced"]
        case .replies: ["email_replied", "reply_received", "external_reply", "external_reply_undone"]
        case .deliverability: ["deliverability", "suppressed"]
        case .notes: ["note"]
        case .meetings: ["meeting_booked", "meeting_rescheduled", "meeting_canceled"]
        case .campaigns: Self.campaignTypes
        case .lifecycle: Self.campaignTypes.union(["contact_created", "category_added", "category_removed", "form_submitted"])
        case .website: ["page_hit"]
        }
    }

    func contains(_ type: String?) -> Bool {
        guard let types else { return true }
        return type.map { types.contains($0) } ?? false
    }
}

/// A local calendar day, so a range keeps meaning the same days whatever the clock does in between.
struct ContactTimelineDay: Hashable {
    var year: Int
    var month: Int
    var day: Int

    init(_ date: Date, calendar: Calendar = .current) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        year = parts.year ?? 1970
        month = parts.month ?? 1
        day = parts.day ?? 1
    }

    /// The first instant of this day here, which a DST change can move off midnight.
    func start(_ calendar: Calendar = .current) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day)).map { calendar.startOfDay(for: $0) }
    }

    /// The first instant of the following day.
    func end(_ calendar: Calendar = .current) -> Date? {
        start(calendar).flatMap { calendar.date(byAdding: .day, value: 1, to: $0) }.map { calendar.startOfDay(for: $0) }
    }

    var label: String {
        start().map { $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
    }
}

/// What the member narrowed the timeline to; held in memory for one contact only.
struct ContactTimelineFilter: Hashable {
    var group: ContactTimelineGroup = .all
    var query = ""
    var from: ContactTimelineDay?
    var to: ContactTimelineDay?

    var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { group != .all || !needle.isEmpty || from != nil || to != nil }

    var dateLabel: String? {
        switch (from, to) {
        case let (from?, to?) where from == to: from.label
        case let (from?, to?): "\(from.label) to \(to.label)"
        case let (from?, nil): "From \(from.label)"
        case let (nil, to?): "Until \(to.label)"
        default: nil
        }
    }

    /// The active filters in words, for the summary line and VoiceOver.
    var activeLabels: [String] {
        var out: [String] = []
        if group != .all { out.append(group.title) }
        if let dateLabel { out.append(dateLabel) }
        if !needle.isEmpty { out.append("“\(needle)”") }
        return out
    }

    /// Filters rows before they are grouped, so one matching page view is never hidden inside a visit.
    func apply(_ rows: [ContactTimelineEntry], calendar: Calendar = .current) -> [ContactTimelineEntry] {
        guard isActive else { return rows }
        let lower = from.flatMap { $0.start(calendar) }
        let upper = to.flatMap { $0.end(calendar) }
        let needle = needle
        return rows.filter { entry in
            guard group.contains(entry.type) else { return false }
            if lower != nil || upper != nil {
                guard let at = entry.at else { return false }
                if let lower, at < lower { return false }
                if let upper, at >= upper { return false }
            }
            if !needle.isEmpty {
                return Self.haystack(entry).contains {
                    $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
                }
            }
            return true
        }
    }

    /// Only words the timeline shows for an event; no ids, user agents or hidden device details.
    static func haystack(_ e: ContactTimelineEntry) -> [String] {
        let type = e.type ?? ""
        var out: [String?] = [
            ContactTimelineWords.title(e), ContactTimelineWords.summary(e),
            e.subject, e.content, e.campaignName, e.stepName, e.emailAccountEmail, e.emailAccountName,
            e.categoryTitle, e.formName, e.sourceDetail, e.reason, e.intent?.workspaceLabel,
            e.meetingState?.workspaceLabel, ContactTimelineWords.bounceCause(e.bounceCause),
        ]
        if type == "contact_created" { out.append(ContactTimelineWords.source(e.source)) }
        if type == "deliverability" || type == "suppressed" { out.append(e.source?.workspaceLabel) }
        if let hit = e.pageHit {
            out += [hit.url, hit.path, hit.title, hit.referrer, hit.referrerDomain, hit.utmSource, hit.utmCampaign, hit.city, hit.region]
        }
        if let link = e.link {
            out += [link.url, link.label, link.utmContent, link.utmCampaign, link.utmSource]
        }
        if let origin = e.origin {
            out += [ContactOriginWords.summary(origin, click: type == "email_clicked"), origin.city, origin.region, origin.countryCode]
        }
        return out.compactMap { ContactTimelineWords.nonEmpty($0) }
    }
}

// MARK: - Filter bar

/// Search, the nine groups as chips, an optional day range, and the match count.
struct ContactTimelineFilterBar: View {
    @Binding var filter: ContactTimelineFilter
    let shown: Int
    let loaded: Int
    let hasMore: Bool

    @State private var editingDates = false
    @FocusState private var searching: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            search
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ContactTimelineGroup.allCases) { group in
                        chip(group)
                    }
                }
                .padding(.vertical, 1)
            }
            .scrollClipDisabled()
            HStack(spacing: 10) {
                Button {
                    editingDates = true
                } label: {
                    Label(filter.dateLabel ?? "Any date", systemImage: "calendar")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(filter.dateLabel == nil ? WTheme.raised : WTheme.accentSoft, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .foregroundStyle(filter.dateLabel == nil ? WTheme.ink : WTheme.accent)
                .accessibilityLabel(filter.dateLabel.map { "Dates, \($0)" } ?? "Dates, any")
                .accessibilityHint("Narrows the timeline to a range of days")
                if filter.isActive {
                    Button("Clear") {
                        searching = false
                        withAnimation(.snappy) { filter = ContactTimelineFilter() }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .frame(minHeight: 32)
                    .accessibilityLabel("Clear filters")
                    .buttonStyle(.borderless)
                }
                Spacer(minLength: 6)
                Text(countText)
                    .font(WFont.meta(11))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            if filter.isActive {
                Text("Showing \(filter.activeLabels.joined(separator: " · "))")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(2)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 4)
        .sheet(isPresented: $editingDates) {
            ContactTimelineDatesSheet(from: filter.from, to: filter.to) { from, to in
                withAnimation(.snappy) {
                    filter.from = from
                    filter.to = to
                }
            }
        }
    }

    private var countText: String {
        let more = hasMore ? "+" : ""
        if filter.isActive {
            return "\(shown) of \(loaded)\(more) loaded"
        }
        return loaded == 1 && !hasMore ? "1 event" : "\(loaded)\(more) events"
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
            TextField("Search subject, content, campaign", text: $filter.query)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searching)
                .accessibilityLabel("Search this contact's activity")
            if !filter.query.isEmpty {
                Button {
                    filter.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(WTheme.inkTertiary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(minHeight: 38)
        .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func chip(_ group: ContactTimelineGroup) -> some View {
        let selected = filter.group == group
        return Button {
            withAnimation(.snappy) { filter.group = group }
        } label: {
            Text(group.title)
                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? WTheme.accent : WTheme.inkSecondary)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(selected ? WTheme.accentSoft : WTheme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? WTheme.accent.opacity(0.35) : WTheme.hairlineStrong, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Optional first and last day, both inclusive, applied only on Done.
private struct ContactTimelineDatesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let apply: (ContactTimelineDay?, ContactTimelineDay?) -> Void

    @State private var useFrom: Bool
    @State private var useTo: Bool
    @State private var fromDate: Date
    @State private var toDate: Date

    init(from: ContactTimelineDay?, to: ContactTimelineDay?, apply: @escaping (ContactTimelineDay?, ContactTimelineDay?) -> Void) {
        self.apply = apply
        let today = Calendar.current.startOfDay(for: .now)
        _useFrom = State(initialValue: from != nil)
        _useTo = State(initialValue: to != nil)
        _fromDate = State(initialValue: from?.start() ?? Calendar.current.date(byAdding: .day, value: -30, to: today) ?? today)
        _toDate = State(initialValue: to?.start() ?? today)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("From a day", isOn: $useFrom.animation(.snappy))
                    if useFrom {
                        DatePicker("First day", selection: $fromDate, in: ...(useTo ? toDate : .distantFuture), displayedComponents: .date)
                    }
                    Toggle("Until a day", isOn: $useTo.animation(.snappy))
                    if useTo {
                        DatePicker("Last day", selection: $toDate, in: (useFrom ? fromDate : .distantPast)..., displayedComponents: .date)
                    }
                } footer: {
                    Text("Both days are included, in your device's time zone.")
                }
            }
            .navigationTitle("Dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var from = useFrom ? ContactTimelineDay(fromDate) : nil
                        var to = useTo ? ContactTimelineDay(toDate) : nil
                        if let f = from?.start(), let t = to?.start(), f > t { swap(&from, &to) }
                        apply(from, to)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Sent copy from a timeline row

extension ContactTimelineEntry {
    /// The Emails tab's row for this send, when it names a task the sent-copy route can read.
    var sentCopyActivity: ContactEmailActivity? {
        guard type == "email_sent", let raw = taskID, let task = AppLinkParser.uuid(raw) else { return nil }
        return ContactEmailActivity(
            taskID: task,
            subject: subject,
            sentAtRaw: atRaw,
            emailAccountID: emailAccountID,
            emailAccountEmail: emailAccountEmail,
            emailAccountName: emailAccountName,
            campaignID: campaignID,
            campaignName: campaignName,
            stepID: stepID,
            stepName: stepName
        )
    }
}
