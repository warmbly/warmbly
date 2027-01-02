import Charts
import Foundation
import SwiftUI

/// The date windows a client report can cover (`models.ClientReportRanges`).
enum ClientReportRange: String, CaseIterable, Identifiable {
    case last7 = "last_7_days", last30 = "last_30_days", thisMonth = "this_month", lastMonth = "last_month"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .last7: "Last 7 days"
        case .last30: "Last 30 days"
        case .thisMonth: "This month"
        case .lastMonth: "Last month"
        }
    }

    static func title(_ raw: String) -> String { Self(rawValue: raw)?.title ?? raw.workspaceLabel }
}

/// Report sections in the order the shared page renders them.
enum ClientReportSection: String, CaseIterable {
    case overview, daily_chart, campaigns, replies, positive_replies, mailboxes

    var title: String {
        switch self {
        case .overview: "Overview"
        case .daily_chart: "Daily chart"
        case .campaigns: "Campaigns"
        case .replies: "Replies"
        case .positive_replies: "Positive replies"
        case .mailboxes: "Mailbox health"
        }
    }
}

extension SessionStore {
    /// Reports are read with view_analytics and changed only with view_analytics plus manage_campaigns, never by a restricted member.
    var canManageReports: Bool { !restricted && can(.viewAnalytics) && canAct(.manageCampaigns) }
}

/// Server limits a client report is held to (`models` and `displayname.Workspace`).
enum ClientReportLimits {
    static let nameLength = 64
    static let grantsPerKind = 500
    static let recipients = 10
    static let linkDays = 1 ... 365
    static let emailLinkDays = 90
}

/// Whether an error means this member can no longer see the report here, so nothing private may stay on screen.
enum ClientReportRefusal {
    static func matches(_ error: Error) -> Bool {
        switch error {
        case let APIError.server(status, _): status == 403 || status == 404
        case APIError.unauthorized: true
        case is RequestScopeError: true
        default: false
        }
    }
}

struct ClientReportsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var creating = false

    var body: some View {
        if !env.session.can(.viewAnalytics) || env.session.restricted {
            ContentUnavailableView("No access to reports", systemImage: "lock",
                                   description: Text(env.session.restricted
                                       ? "Client reports cover the whole workspace, which your access doesn't include."
                                       : "Client reports need the View analytics permission."))
                .navigationTitle("Client reports")
        } else {
            WorkspaceScreen("Client reports", WorkspaceQuery("reports", query: ["limit": "100"])) { page, load in
                if !env.session.canManageReports {
                    Section {
                        Label("You can open and preview reports. Creating, sharing and scheduling them needs Manage campaigns too.",
                              systemImage: "eye")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Section {
                    WorkspaceRows(page.rows, empty: "No client reports yet. A report shares campaign results with a client through a private link or a scheduled email.") { report in
                        NavigationLink {
                            ClientReportDetailView(report: report) { load.reload() }
                        } label: {
                            ClientReportRow(report: report)
                        }
                    }
                } footer: {
                    if !page.rows.isEmpty { Text("\(page.rows.count) report\(page.rows.count == 1 ? "" : "s")") }
                }
            }
            .id(env.session.currentOrgID)
            .toolbar {
                if env.session.canManageReports {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New report", systemImage: "plus") { creating = true }
                    }
                }
            }
            .sheet(isPresented: $creating) {
                NavigationStack {
                    ClientReportEditor(report: nil)
                }.environment(\.editorInSheet, true)
            }
        }
    }
}

private struct ClientReportRow: View {
    let report: WorkspaceDocument

    private var subtitle: String {
        var parts = [ClientReportRange.title(report.text("date_range"))]
        parts.append(report.object("access").text("scope") == "restricted" ? "Selected campaigns" : "Whole workspace")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack {
            WorkspaceRow(report.text("name", "Untitled report"), subtitle, symbol: "doc.text.magnifyingglass", color: WTheme.warning)
            VStack(alignment: .trailing, spacing: 4) {
                let link = report.object("link")
                if !link.isEmpty {
                    Label(link.flag("expired") ? "Link expired" : "Shared", systemImage: "link")
                        .foregroundStyle(link.flag("expired") ? WTheme.inkTertiary : WTheme.positive)
                }
                let schedule = report.object("schedule")
                if !schedule.isEmpty {
                    Label(schedule.flag("paused") ? "Paused" : schedule.text("cadence").workspaceLabel, systemImage: "calendar")
                        .foregroundStyle(schedule.flag("paused") ? WTheme.inkTertiary : WTheme.accentDeep)
                }
            }
            .font(.caption)
            .labelStyle(.titleAndIcon)
        }
    }
}

// MARK: - Share link

/// A minted share URL kept in memory per member, sign-in and report, shown only while the report names it.
struct ClientReportMintedLink: Equatable {
    let url: URL
    let hint: String
    let createdAt: String
    let expiresAt: String
    let reportID: String
    let owner: WorkspaceOwner
    let identity: Int

    /// Whether `report` still describes this link, for this member and sign-in, and it has not expired.
    @MainActor func current(for report: WorkspaceDocument, reportID: String, owner: WorkspaceOwner?, identity: Int?, now: Date = .now) -> Bool {
        let link = report.object("link")
        guard owner == self.owner, identity == self.identity, reportID == self.reportID, !link.flag("expired"),
              link.text("hint") == hint, link.text("created_at") == createdAt, link.text("expires_at") == expiresAt
        else { return false }
        if let end = ClientReportDates.parse(expiresAt), end <= now { return false }
        return true
    }

    /// The portal's report page as an iframe; the page allows any site to frame it (`frame-ancestors *`).
    var embedSnippet: String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "embed", value: "1")]
        let src = parts?.url?.absoluteString ?? url.absoluteString
        return "<iframe src=\"\(src)\" title=\"Client report\" loading=\"lazy\" referrerpolicy=\"no-referrer\" style=\"width:100%;min-height:900px;border:0\"></iframe>"
    }

    /// Accepts a minted URL only as `<origin>/r/<token>` matching the shown hint; any http(s) host, for self-hosts and portals.
    static func validated(_ raw: String, hint: String) -> URL? {
        guard !hint.isEmpty, let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count == 3, segments[0].isEmpty, segments[1] == "r",
              let token = segments[2].removingPercentEncoding, !token.isEmpty, token.hasPrefix(hint),
              token.unicodeScalars.allSatisfy({ CharacterSet.urlPathAllowed.contains($0) && $0 != "/" })
        else { return nil }
        return parts.url
    }
}

// MARK: - Detail

struct ClientReportDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var report: WorkspaceDocument
    @State private var editing = false
    @State private var scheduling = false
    @State private var sharing = false
    @State private var minted: ClientReportMintedLink?
    /// The API sign-in on screen, read on every refresh, so a minted link never outlives it.
    @State private var identity: Int?
    @State private var issue: String?
    /// The server refused this report for this member, so nothing about it is shown.
    @State private var refused = false
    /// Where the report was opened; another member or workspace sees none of it.
    @State private var openedFor: WorkspaceOwner?
    /// Bumped by every read and write, so an older read never lands over newer data.
    @State private var generation = 0
    private let id: String
    let changed: () -> Void

    init(report: WorkspaceDocument, changed: @escaping () -> Void) {
        _report = State(initialValue: report)
        id = report.recordID
        self.changed = changed
    }

    private var canManage: Bool { env.session.canManageReports }
    private var allowed: Bool { env.session.can(.viewAnalytics) && !env.session.restricted }
    private var here: Bool { openedFor == nil || openedFor == env.session.workspaceOwner }

    /// The minted link while it still matches this report, member and sign-in; nil once stale.
    private var shown: ClientReportMintedLink? {
        guard let minted, minted.current(for: report, reportID: id, owner: env.session.workspaceOwner, identity: identity) else { return nil }
        return minted
    }

    var body: some View {
        Group {
            if refused || !here || !allowed {
                ContentUnavailableView("Report unavailable", systemImage: "lock",
                                       description: Text(refused
                                           ? "This report was deleted, or your access no longer includes it."
                                           : "This report belongs to another workspace or member."))
            } else {
                detail
            }
        }
        .navigationTitle(refused || !here ? "Report" : report.text("name", "Report"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if openedFor == nil { openedFor = env.session.workspaceOwner } }
        .onChange(of: env.session.workspaceOwner) { forget() }
        .task(id: env.session.workspaceOwner) { await refresh() }
        .presenceResource(refused || !here || !allowed || id.isEmpty ? nil : "report:\(id)", action: editing ? "editing" : "viewing")
    }

    private var detail: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await refresh() } }
                } footer: {
                    Text("Showing what was last read.")
                }
            }
            Section("Report") {
                LabeledContent("Date range", value: ClientReportRange.title(report.text("date_range")))
                LabeledContent("Covers", value: ClientReportScope.summary(report.object("access")))
                LabeledContent("Reply snippets", value: report.flag("show_reply_snippets") ? "Shown" : "Hidden")
                let sections = ClientReportSection.allCases.filter { report.object("sections").flag($0.rawValue) }.map(\.title)
                LabeledContent("Sections", value: sections.isEmpty ? "None" : sections.joined(separator: ", "))
                NavigationLink {
                    ClientReportPreviewView(reportID: id, name: report.text("name"), range: report.text("date_range"))
                } label: {
                    Label("Preview", systemImage: "eye")
                }
            }
            linkSection
            scheduleSection
            Section {
                if let created = ClientReportDates.parse(report.text("created_at")) {
                    LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .shortened))
                }
                if let updated = ClientReportDates.parse(report.text("updated_at")) {
                    LabeledContent("Updated", value: updated.formatted(date: .abbreviated, time: .shortened))
                }
            }
            if canManage {
                Section {
                    WorkspaceButton("Delete report", symbol: "trash", destructive: true,
                                    confirmation: "Delete this report? Its share link and every link already emailed stop working, and scheduled emails stop.") {
                        try await env.api.change(.delete, "reports/\(id)")
                        generation += 1
                        minted = nil
                        changed()
                        dismiss()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .toolbar {
            if canManage {
                ToolbarItem(placement: .primaryAction) { Button("Edit") { editing = true } }
            }
        }
        .refreshable { await refresh() }
        .sheet(isPresented: $editing) {
            NavigationStack {
                ClientReportEditor(report: report) { saved in land(saved.record) }
            }.environment(\.editorInSheet, true)
        }
        .sheet(isPresented: $scheduling) {
            NavigationStack {
                ClientReportScheduleEditor(reportID: id, schedule: report.object("schedule")) { saved in land(saved.record) }
            }.environment(\.editorInSheet, true)
        }
        .sheet(isPresented: $sharing) {
            NavigationStack {
                ClientReportLinkEditor(reportID: id, replacing: linkState == .shared) { result in
                    await accept(result.record)
                }
            }.environment(\.editorInSheet, true)
        }
    }

    private enum LinkState { case shared, expired, off }

    private var linkState: LinkState {
        let link = report.object("link")
        if link.isEmpty { return .off }
        if link.flag("expired") { return .expired }
        if let end = ClientReportDates.parse(link.text("expires_at")), end <= .now { return .expired }
        return .shared
    }

    @ViewBuilder private var linkSection: some View {
        let link = report.object("link")
        Section {
            if let shown {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Copy this link now. It is shown only here, until you leave this report. Make a new one if you lose it.")
                        .font(.footnote).foregroundStyle(.secondary)
                    SensitiveValueText(value: shown.url.absoluteString).font(.callout.monospaced())
                    HStack {
                        ShareLink(item: shown.url) { Label("Share", systemImage: "square.and.arrow.up") }
                        Spacer()
                        Button("Copy", systemImage: "doc.on.doc") { DevClipboard.copy(shown.url.absoluteString, secret: true) }
                    }
                    .buttonStyle(.borderless)
                    if shown.url.scheme?.lowercased() == "http" {
                        Text("This server's portal address isn't encrypted (http).").font(.caption).foregroundStyle(WTheme.warning)
                    }
                }
                Button("Copy embed code", systemImage: "chevron.left.forwardslash.chevron.right") {
                    DevClipboard.copy(shown.embedSnippet, secret: true)
                }
                .buttonStyle(.borderless)
            }
            switch linkState {
            case .off:
                Text("No share link. Create one to send the report to a client.").foregroundStyle(.secondary)
            case .shared, .expired:
                LabeledContent("Link", value: link.text("hint") + "…")
                if let created = ClientReportDates.parse(link.text("created_at")) {
                    LabeledContent("Made", value: created.formatted(date: .abbreviated, time: .shortened))
                }
                if let expires = ClientReportDates.parse(link.text("expires_at")) {
                    LabeledContent(linkState == .expired ? "Expired" : "Expires", value: expires.formatted(date: .abbreviated, time: .shortened))
                }
                if linkState == .shared && shown == nil {
                    Text("The full link was shown once, when it was made. Rotate it to get a new one to copy.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if canManage {
                Button(linkState == .shared ? "Rotate link" : linkState == .expired ? "Make a new link" : "Create share link",
                       systemImage: linkState == .shared ? "arrow.triangle.2.circlepath" : "link.badge.plus") { sharing = true }
                WorkspaceButton("Turn off all links", symbol: "link.badge.minus", destructive: true, confirmation: revokeMessage) {
                    let expected = generation + 1
                    generation = expected
                    let updated = try await env.api.change(.delete, "reports/\(id)/link")
                    minted = nil
                    if !updated.record.isEmpty, generation == expected { report = updated.record }
                    changed()
                }
            }
        } header: {
            Text("Share link")
        } footer: {
            Text("Anyone with a live link sees this report without signing in. Links last at most a year; links in scheduled emails last \(ClientReportLimits.emailLinkDays) days. The embed code puts the same page on a website, so anyone who can open that page sees the report.")
        }
    }

    private var revokeMessage: String {
        var text = linkState == .off
            ? "Turn off every link already sent in this report's scheduled emails?"
            : "Turn off the share link and every link already sent in this report's scheduled emails? Anyone holding one loses access immediately."
        if !report.object("schedule").isEmpty {
            text += " The schedule keeps running, and its next email carries a new link. Stop the schedule to end emails."
        }
        return text
    }

    @ViewBuilder private var scheduleSection: some View {
        let schedule = report.object("schedule")
        Section {
            if schedule.isEmpty {
                Text("Not scheduled.").foregroundStyle(.secondary)
            } else {
                LabeledContent("Sends", value: ClientReportDates.cadence(schedule))
                LabeledContent("Recipients", value: schedule.strings("recipients").joined(separator: ", "))
                if schedule.flag("paused") { LabeledContent("Status", value: "Paused") }
                if let next = ClientReportDates.parse(schedule.text("next_run_at")), !schedule.flag("paused") {
                    LabeledContent("Next email", value: next.formatted(date: .abbreviated, time: .shortened))
                }
                if let last = ClientReportDates.parse(schedule.text("last_sent_at")) {
                    LabeledContent("Last sent", value: last.formatted(date: .abbreviated, time: .shortened))
                }
            }
            if canManage {
                Button(schedule.isEmpty ? "Schedule email" : "Edit schedule", systemImage: "calendar.badge.clock") { scheduling = true }
                if !schedule.isEmpty {
                    WorkspaceButton("Stop scheduled email", symbol: "calendar.badge.minus", destructive: true,
                                    confirmation: "Stop emailing this report? No further emails go out. Links in emails already sent keep working until they expire or you turn off all links.") {
                        let expected = generation + 1
                        generation = expected
                        let updated = try await env.api.change(.delete, "reports/\(id)/schedule")
                        if !updated.record.isEmpty, generation == expected { report = updated.record }
                        changed()
                    }
                }
            }
        } header: {
            Text("Scheduled email")
        } footer: {
            Text(schedule.flag("paused") || schedule.isEmpty ? "" : "Each email carries its own link that works for \(ClientReportLimits.emailLinkDays) days.")
        }
    }

    /// A save landed: it is the newest state, and any read still in flight is dropped.
    private func land(_ saved: WorkspaceDocument) {
        generation += 1
        if !saved.isEmpty, saved.recordID == id { report = saved }
        issue = nil
        changed()
    }

    /// A link was minted: it is shown only when its URL is a portal report page matching the hint the report now carries.
    private func accept(_ result: WorkspaceDocument) async {
        let updated = result.object("report")
        let link = result.object("link")
        land(updated)
        guard let owner = env.session.workspaceOwner, updated.recordID == id,
              let url = ClientReportMintedLink.validated(result.text("url"), hint: link.text("hint"))
        else {
            minted = nil
            if !result.text("url").isEmpty {
                issue = "The server returned a link that isn't a report page, so it isn't shown. Rotate the link to try again."
            }
            return
        }
        let current = await env.api.identity
        identity = current
        minted = ClientReportMintedLink(url: url, hint: link.text("hint"), createdAt: link.text("created_at"),
                                        expiresAt: link.text("expires_at"), reportID: id, owner: owner, identity: current)
    }

    private func forget() {
        generation += 1
        minted = nil
        identity = nil
        if openedFor != nil, openedFor != env.session.workspaceOwner {
            report = ["id": .string(id)]
        }
    }

    private func refresh() async {
        guard here, allowed, let owner = env.session.workspaceOwner else { return }
        generation += 1
        let expected = generation
        do {
            let current = await env.api.identity
            if identity != current { identity = current }
            let fresh: WorkspaceValue = try await env.api.get("reports/\(id)")
            guard expected == generation, owner == env.session.workspaceOwner else { return }
            if fresh.record.recordID == id { report = fresh.record }
            issue = nil
        } catch is CancellationError {
        } catch {
            guard expected == generation else { return }
            if ClientReportRefusal.matches(error) {
                refused = true
                minted = nil
                report = ["id": .string(id)]
                issue = nil
            } else {
                issue = error.localizedDescription
            }
        }
    }
}

enum ClientReportDates {
    static func parse(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static let weekdays = Calendar(identifier: .gregorian).weekdaySymbols

    static func cadence(_ schedule: WorkspaceDocument) -> String {
        let hour = String(format: "%02d:00", schedule.int("hour"))
        let zone = schedule.text("timezone", "UTC")
        if schedule.text("cadence") == "monthly" {
            return "Monthly on day \(max(1, schedule.int("month_day", 1))) at \(hour) \(zone)"
        }
        let day = weekdays.indices.contains(schedule.int("weekday")) ? weekdays[schedule.int("weekday")] : "Monday"
        return "Weekly on \(day) at \(hour) \(zone)"
    }
}

// MARK: - Scope

/// A report's `access` as the editor holds it; unknown keys of the stored object travel back untouched.
struct ClientReportScope: Equatable {
    var restricted: Bool
    var campaigns: [String]
    var folders: [String]
    var mailboxes: [String]

    init(_ access: WorkspaceDocument) {
        restricted = access.text("scope") == "restricted"
        campaigns = restricted ? access.strings("campaign_ids") : []
        folders = restricted ? access.strings("campaign_folder_ids") : []
        mailboxes = restricted ? access.strings("email_account_ids") : []
    }

    init(restricted: Bool, campaigns: [String], folders: [String], mailboxes: [String]) {
        self.restricted = restricted
        self.campaigns = campaigns
        self.folders = folders
        self.mailboxes = mailboxes
    }

    var grants: Int { campaigns.count + folders.count + mailboxes.count }
    var withinCaps: Bool { [campaigns, folders, mailboxes].allSatisfy { Set($0).count <= ClientReportLimits.grantsPerKind } }

    /// Same scope regardless of order or duplicates.
    func same(_ other: Self) -> Bool {
        restricted == other.restricted && (!restricted || (Set(campaigns) == Set(other.campaigns)
            && Set(folders) == Set(other.folders) && Set(mailboxes) == Set(other.mailboxes)))
    }

    /// Whether this scope shows anything `before` did not: the whole workspace, or a grant it lacked.
    func widens(_ before: Self) -> Bool {
        if !restricted { return before.restricted }
        if !before.restricted { return false }
        return !Set(campaigns).isSubset(of: before.campaigns) || !Set(folders).isSubset(of: before.folders)
            || !Set(mailboxes).isSubset(of: before.mailboxes)
    }

    func payload(keeping stored: WorkspaceDocument) -> WorkspaceValue {
        guard restricted else { return .object(["scope": .string("workspace")]) }
        var access = stored
        access["scope"] = .string("restricted")
        access["campaign_ids"] = .strings(Array(Set(campaigns)).sorted())
        access["campaign_folder_ids"] = .strings(Array(Set(folders)).sorted())
        access["email_account_ids"] = .strings(Array(Set(mailboxes)).sorted())
        return .object(access)
    }

    var summary: String {
        guard restricted else { return "Whole workspace" }
        let counts = [("campaign", campaigns.count), ("folder", folders.count), ("mailbox", mailboxes.count)]
            .filter { $0.1 > 0 }
            .map { "\($0.1) \($0.0)\($0.1 == 1 ? "" : ($0.0 == "mailbox" ? "es" : "s"))" }
        return counts.isEmpty ? "Selected items" : counts.joined(separator: ", ")
    }

    static func summary(_ access: WorkspaceDocument) -> String { Self(access).summary }
}

// MARK: - Editors

/// The fields the report editor changes, as read from a report.
private struct ClientReportFields: Equatable {
    var name: String
    var range: String
    var sections: Set<String>
    var snippets: Bool
    var scope: ClientReportScope

    init(_ report: WorkspaceDocument?) {
        let r = report ?? [:]
        name = r.text("name")
        range = report == nil ? ClientReportRange.last30.rawValue : r.text("date_range", ClientReportRange.last30.rawValue)
        let stored = r.object("sections")
        sections = report == nil ? Set(ClientReportSection.allCases.map(\.rawValue))
            : Set(ClientReportSection.allCases.map(\.rawValue).filter { stored.flag($0) })
        snippets = r.flag("show_reply_snippets")
        scope = report == nil ? ClientReportScope(restricted: false, campaigns: [], folders: [], mailboxes: [])
            : ClientReportScope(r.object("access"))
    }

    enum Field: String, CaseIterable {
        case name, range, sections, snippets, scope

        var title: String {
            switch self {
            case .name: "the name"
            case .range: "the date range"
            case .sections: "the sections"
            case .snippets: "reply snippets"
            case .scope: "what it covers"
            }
        }
    }

    func differs(_ other: Self, in field: Field) -> Bool {
        switch field {
        case .name: name.trimmedField != other.name.trimmedField
        case .range: range != other.range
        case .sections: sections != other.sections
        case .snippets: snippets != other.snippets
        case .scope: !scope.same(other.scope)
        }
    }

    mutating func take(_ field: Field, from other: Self) {
        switch field {
        case .name: name = other.name
        case .range: range = other.range
        case .sections: sections = other.sections
        case .snippets: snippets = other.snippets
        case .scope: scope = other.scope
        }
    }
}

struct ClientReportEditor: View {
    @Environment(AppEnvironment.self) private var env
    let report: WorkspaceDocument?
    let saved: (WorkspaceValue) -> Void
    /// The report as last read; a PATCH carries only what differs from it.
    @State private var base: WorkspaceDocument
    @State private var draft: ClientReportFields

    init(report: WorkspaceDocument?, saved: @escaping (WorkspaceValue) -> Void = { _ in }) {
        self.report = report
        self.saved = saved
        _base = State(initialValue: report ?? [:])
        _draft = State(initialValue: ClientReportFields(report))
    }

    private var start: ClientReportFields { ClientReportFields(report == nil ? nil : base) }
    private var changes: [ClientReportFields.Field] { ClientReportFields.Field.allCases.filter { draft.differs(start, in: $0) } }

    private var nameProblem: String? {
        let name = draft.name.trimmedField
        if name.isEmpty { return "Give the report a name." }
        if name.count > ClientReportLimits.nameLength { return "Keep the name to \(ClientReportLimits.nameLength) characters." }
        return nil
    }

    private var valid: Bool {
        nameProblem == nil && !draft.sections.isEmpty && ClientReportRange(rawValue: draft.range) != nil
            && (!draft.scope.restricted || draft.scope.grants > 0) && draft.scope.withinCaps
            && (report == nil || !changes.isEmpty)
    }

    /// Whether the report can be opened by someone outside the workspace now.
    private var live: Bool {
        guard report != nil else { return false }
        let link = base.object("link")
        let schedule = base.object("schedule")
        return (!link.isEmpty && !link.flag("expired")) || (!schedule.isEmpty && !schedule.flag("paused"))
    }

    private var confirmation: String? {
        var notes: [String] = []
        let before = start
        if draft.snippets && !before.snippets {
            notes.append("Reply snippets quote the first lines of each reply, so anyone holding a link reads what your contacts wrote.")
        }
        if live {
            if draft.scope.widens(before.scope) {
                notes.append("Anyone holding a live link will see \(draft.scope.summary.lowercased()) instead of \(before.scope.summary.lowercased()).")
            }
            let added = draft.sections.subtracting(before.sections)
            if !added.isEmpty {
                let names = ClientReportSection.allCases.filter { added.contains($0.rawValue) }.map(\.title)
                notes.append("Live links will start showing \(names.joined(separator: ", ")).")
            }
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ") + " Continue?"
    }

    var body: some View {
        WorkspaceEditor(report == nil ? "New report" : "Edit report", submit: report == nil ? "Create" : "Save",
                        valid: valid, confirmation: confirmation) {
            if let report {
                saved(try await update(report.recordID))
            } else {
                saved(try await env.api.change(.post, "reports", payload(changes: ClientReportFields.Field.allCases)))
            }
        } content: {
            Section {
                TextField("Report name", text: $draft.name)
                Picker("Date range", selection: $draft.range) {
                    ForEach(ClientReportRange.allCases) { Text($0.title).tag($0.rawValue) }
                    if ClientReportRange(rawValue: draft.range) == nil { Text(ClientReportRange.title(draft.range)).tag(draft.range) }
                }
            } footer: {
                Text((nameProblem.map { $0 + " " } ?? "") + "The client can switch between ranges on the shared page; this is the one it opens on.")
            }
            Section {
                Picker("Covers", selection: $draft.scope.restricted) {
                    Text("Whole workspace").tag(false)
                    Text("Selected").tag(true)
                }
                .pickerStyle(.segmented)
                if draft.scope.restricted {
                    WorkspaceSelection(title: "Campaigns", source: env.session.analyticsCampaignSource, multiple: true, selected: $draft.scope.campaigns)
                    WorkspaceSelection(title: "Folders", source: .folders, multiple: true, selected: $draft.scope.folders)
                    WorkspaceSelection(title: "Mailboxes", source: env.session.can(.viewCampaigns) ? .mailboxes : .analyticsMailboxes, multiple: true, selected: $draft.scope.mailboxes)
                }
            } header: {
                Text("Scope")
            } footer: {
                if draft.scope.restricted && draft.scope.grants == 0 {
                    Text("Pick at least one campaign, folder or mailbox.")
                } else if !draft.scope.withinCaps {
                    Text("A report covers at most \(ClientReportLimits.grantsPerKind) of each of campaigns, folders and mailboxes.").foregroundStyle(WTheme.negative)
                } else if draft.scope.restricted {
                    Text("Something deleted since it was picked makes the save fail; remove it here and save again.")
                }
            }
            Section {
                ForEach(ClientReportSection.allCases, id: \.self) { section in
                    Toggle(section.title, isOn: Binding(
                        get: { draft.sections.contains(section.rawValue) },
                        set: { if $0 { draft.sections.insert(section.rawValue) } else { draft.sections.remove(section.rawValue) } }
                    ))
                }
                Toggle("Show reply snippets", isOn: $draft.snippets)
            } header: {
                Text("Sections")
            } footer: {
                Text(draft.sections.isEmpty ? "Keep at least one section." : "Reply snippets quote the first lines of each reply to the client.")
            }
        }
    }

    /// Only the fields this member changed, with stored keys this build doesn't know kept as they were.
    private func payload(changes: [ClientReportFields.Field]) -> WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for field in changes {
            switch field {
            case .name: out["name"] = .string(draft.name.trimmedField)
            case .range: out["date_range"] = .string(draft.range)
            case .snippets: out["show_reply_snippets"] = .bool(draft.snippets)
            case .sections:
                var sections = base.object("sections")
                for section in ClientReportSection.allCases { sections[section.rawValue] = .bool(draft.sections.contains(section.rawValue)) }
                out["sections"] = .object(sections)
            case .scope:
                out["access"] = draft.scope.payload(keeping: base.object("access"))
            }
        }
        return out
    }

    /// Re-reads the report first: a field a teammate changed meanwhile that this member also changed is not overwritten unseen.
    private func update(_ id: String) async throws -> WorkspaceValue {
        let freshValue: WorkspaceValue = try await env.api.get("reports/\(id)")
        let fresh = freshValue.record
        let before = start
        let now = ClientReportFields(fresh)
        let theirs = ClientReportFields.Field.allCases.filter { now.differs(before, in: $0) }
        if !theirs.isEmpty {
            let clashes = theirs.filter { draft.differs(before, in: $0) && draft.differs(now, in: $0) }
            // Untouched fields follow the teammate's version, so this save never reverts them.
            for field in theirs where !draft.differs(before, in: field) { draft.take(field, from: now) }
            base = fresh
            if !clashes.isEmpty {
                throw WorkspaceIssue("A teammate changed \(clashes.map(\.title).joined(separator: ", ")) since you opened this report. Your version is still here; save again to replace theirs.")
            }
        }
        let pending = ClientReportFields.Field.allCases.filter { draft.differs(ClientReportFields(base), in: $0) }
        guard !pending.isEmpty else { return freshValue }
        return try await env.api.change(.patch, "reports/\(id)", payload(changes: pending))
    }
}

private struct ClientReportLinkEditor: View {
    @Environment(AppEnvironment.self) private var env
    let reportID: String
    let replacing: Bool
    let created: (WorkspaceValue) async -> Void
    @State private var days = 90

    var body: some View {
        WorkspaceEditor(replacing ? "Rotate link" : "Share link", submit: replacing ? "Rotate" : "Create",
                        valid: ClientReportLimits.linkDays.contains(days),
                        confirmation: replacing
                            ? "The current share link stops working as soon as the new one is made. Links in emails already sent keep working."
                            : "Anyone with the link can open this report without signing in for \(days) day\(days == 1 ? "" : "s"), unless you turn it off sooner.") {
            await created(try await env.api.change(.post, "reports/\(reportID)/link", ["expires_in_days": .integer(days)]))
        } content: {
            Section {
                Stepper("Expires in \(days) day\(days == 1 ? "" : "s")", value: $days, in: ClientReportLimits.linkDays)
                Picker("Quick pick", selection: $days) {
                    ForEach(Set([7, 30, 90, 180, 365, days]).sorted(), id: \.self) { Text("\($0) days").tag($0) }
                }
            } footer: {
                Text("The link is shown once, on this report, until you leave it. Links last at most a year.")
            }
        }
    }
}

/// The schedule fields `PUT /reports/:id/schedule` replaces as a whole.
private struct ClientReportScheduleFields: Equatable {
    var recipients: [String]
    var cadence: String
    var weekday: Int
    var monthDay: Int
    var hour: Int
    var timezone: String
    var paused: Bool

    init(_ schedule: WorkspaceDocument) {
        recipients = schedule.strings("recipients")
        cadence = schedule.text("cadence", "weekly")
        weekday = schedule.isEmpty ? 1 : schedule.int("weekday")
        monthDay = max(1, schedule.int("month_day", 1))
        hour = schedule.isEmpty ? 9 : schedule.int("hour")
        timezone = schedule.text("timezone", TimeZone.current.identifier)
        paused = schedule.flag("paused")
    }

    var addresses: Set<String> { Set(recipients.map { $0.trimmedField.lowercased() }) }
}

private struct ClientReportScheduleEditor: View {
    @Environment(AppEnvironment.self) private var env
    let reportID: String
    let saved: (WorkspaceValue) -> Void
    /// The schedule as last read, empty when there is none.
    @State private var base: WorkspaceDocument
    @State private var draft: ClientReportScheduleFields

    init(reportID: String, schedule: WorkspaceDocument, saved: @escaping (WorkspaceValue) -> Void) {
        self.reportID = reportID
        self.saved = saved
        _base = State(initialValue: schedule)
        _draft = State(initialValue: ClientReportScheduleFields(schedule))
    }

    private var existing: Bool { !base.isEmpty }
    private var cleaned: [String] {
        var seen = Set<String>()
        return draft.recipients.map { $0.trimmedField.lowercased() }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var invalidRecipients: [String] {
        cleaned.filter { address in
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count != 2 || parts[0].isEmpty || !parts[1].contains(".") || address.contains(where: \.isWhitespace)
        }
    }

    private var valid: Bool {
        !cleaned.isEmpty && cleaned.count <= ClientReportLimits.recipients && invalidRecipients.isEmpty
            && TimeZone(identifier: draft.timezone) != nil && (0 ... 23).contains(draft.hour)
            && (draft.cadence == "monthly" ? (1 ... 28).contains(draft.monthDay) : (0 ... 6).contains(draft.weekday))
            && (!existing || ClientReportScheduleFields(base) != draft)
    }

    private var when: String {
        var schedule: WorkspaceDocument = ["cadence": .string(draft.cadence), "weekday": .integer(draft.weekday),
                                           "month_day": .integer(draft.monthDay), "hour": .integer(draft.hour)]
        schedule["timezone"] = .string(draft.timezone)
        return ClientReportDates.cadence(schedule).lowercased()
    }

    private var confirmation: String? {
        let before = ClientReportScheduleFields(base)
        let added = cleaned.filter { !before.addresses.contains($0) }
        let removed = before.addresses.subtracting(cleaned).sorted()
        var notes: [String] = []
        if draft.paused {
            if !added.isEmpty { notes.append("Add \(added.joined(separator: ", ")) to the paused schedule? Nothing is sent until it resumes.") }
        } else if !existing || before.paused {
            notes.append("Email this report to \(cleaned.joined(separator: ", ")) \(when)? Each email carries a link anyone holding it can open for \(ClientReportLimits.emailLinkDays) days.")
        } else if !added.isEmpty {
            notes.append("Start emailing this report to \(added.joined(separator: ", "))? Each email carries a link that works for \(ClientReportLimits.emailLinkDays) days.")
        }
        if existing && !removed.isEmpty {
            notes.append("\(removed.joined(separator: ", ")) get no further emails; links already sent to them keep working until they expire or you turn off all links.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    var body: some View {
        WorkspaceEditor(existing ? "Edit schedule" : "Schedule email", valid: valid, confirmation: confirmation) {
            try await save()
        } content: {
            Section {
                WorkspaceStringList(title: "Recipients", values: $draft.recipients)
            } header: {
                Text("Recipients")
            } footer: {
                if !invalidRecipients.isEmpty { Text("Check \(invalidRecipients.joined(separator: ", ")).").foregroundStyle(WTheme.negative) }
                else if cleaned.count > ClientReportLimits.recipients { Text("Up to \(ClientReportLimits.recipients) addresses.").foregroundStyle(WTheme.negative) }
                else { Text("Up to \(ClientReportLimits.recipients) addresses. Each email carries a fresh link that lasts \(ClientReportLimits.emailLinkDays) days.") }
            }
            Section("When") {
                Picker("Cadence", selection: $draft.cadence) {
                    Text("Weekly").tag("weekly")
                    Text("Monthly").tag("monthly")
                }
                .pickerStyle(.segmented)
                if draft.cadence == "monthly" {
                    Picker("Day of month", selection: $draft.monthDay) {
                        ForEach(1 ... 28, id: \.self) { Text("\($0)").tag($0) }
                    }
                } else {
                    Picker("Weekday", selection: $draft.weekday) {
                        ForEach(ClientReportDates.weekdays.indices, id: \.self) { Text(ClientReportDates.weekdays[$0]).tag($0) }
                    }
                }
                Picker("Hour", selection: $draft.hour) {
                    ForEach(0 ... 23, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                }
                NavigationLink {
                    ClientReportTimeZonePicker(selection: $draft.timezone)
                } label: {
                    LabeledContent("Time zone", value: draft.timezone)
                }
                if TimeZone(identifier: draft.timezone) == nil {
                    Text("Pick a time zone from the list.").font(.caption).foregroundStyle(WTheme.negative)
                }
            }
            Section {
                Toggle("Paused", isOn: $draft.paused)
            } footer: {
                Text(draft.cadence == "monthly" ? "Monthly emails cover last month." : "Weekly emails cover the last 7 days.")
            }
        }
    }

    /// The schedule is replaced whole, so a teammate's change since this was opened is shown before it is overwritten.
    private func save() async throws {
        let fresh: WorkspaceValue = try await env.api.get("reports/\(reportID)")
        let current = fresh.record.object("schedule")
        if ClientReportScheduleFields(current) != ClientReportScheduleFields(base) || current.isEmpty != base.isEmpty {
            base = current
            throw WorkspaceIssue(current.isEmpty
                ? "A teammate stopped this schedule since you opened it. Save again to schedule it with your settings."
                : "A teammate changed this schedule since you opened it (now \(ClientReportDates.cadence(current)) to \(current.strings("recipients").joined(separator: ", "))). Save again to replace it with yours.")
        }
        saved(try await env.api.change(.put, "reports/\(reportID)/schedule", [
            "recipients": .strings(cleaned), "cadence": .string(draft.cadence), "weekday": .integer(draft.weekday),
            "month_day": .integer(draft.monthDay), "hour": .integer(draft.hour), "timezone": .string(draft.timezone),
            "paused": .bool(draft.paused),
        ]))
    }
}

private struct ClientReportTimeZonePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    @State private var search = ""

    var body: some View {
        List(TimeZone.knownTimeZoneIdentifiers.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { zone in
            Button {
                selection = zone
                dismiss()
            } label: {
                HStack {
                    Text(zone).foregroundStyle(WTheme.ink)
                    Spacer()
                    if zone == selection { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                }
            }
            .accessibilityAddTraits(zone == selection ? .isSelected : [])
        }
        .searchable(text: $search, prompt: "Search time zones")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Preview

struct ClientReportPreviewView: View {
    @Environment(AppEnvironment.self) private var env
    let reportID: String
    let name: String
    @State private var range: String
    /// The view as read, with the query it answers; shown only for that query.
    @State private var loaded: (key: Key, view: WorkspaceDocument)?
    @State private var issue: String?
    @State private var refused = false
    @State private var generation = 0

    init(reportID: String, name: String, range: String) {
        self.reportID = reportID
        self.name = name
        _range = State(initialValue: ClientReportRange(rawValue: range) == nil ? ClientReportRange.last30.rawValue : range)
    }

    private struct Key: Equatable { let range: String; let owner: WorkspaceOwner?; let report: String }

    private var key: Key { Key(range: range, owner: env.session.workspaceOwner, report: reportID) }
    private var view: WorkspaceDocument? { loaded.flatMap { $0.key == key ? $0.view : nil } }

    var body: some View {
        List {
            if refused {
                Section {
                    Label("This report was deleted, or your access no longer includes it.", systemImage: "lock")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Picker("Range", selection: $range) {
                        ForEach(ClientReportRange.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    if let view {
                        LabeledContent("Period", value: "\(view.text("from")) to \(view.text("to"))")
                        if let generated = ClientReportDates.parse(view.text("generated_at")) {
                            LabeledContent("Read", value: generated.formatted(date: .omitted, time: .shortened))
                        }
                    }
                } footer: {
                    Text("This is what the client sees on the shared page. Days are UTC days.")
                }
                if let issue {
                    Section {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                        Button("Try again") { Task { await load() } }
                    } footer: {
                        if view != nil { Text("Showing the numbers last read for this range.") }
                    }
                }
                if let view { content(view) }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if view == nil && issue == nil && !refused { ProgressView() } }
        .navigationTitle(name.isEmpty ? "Preview" : name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: key) { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private func content(_ view: WorkspaceDocument) -> some View {
        let sections = view.object("sections")
        let picked = ClientReportSection.allCases.filter { sections.flag($0.rawValue) }
        let overview = view.object("overview")
        if sections.flag("overview") || !overview.isEmpty {
            Section {
                if overview.isEmpty {
                    Text("Overview numbers aren't available for this range.").foregroundStyle(.secondary)
                } else {
                    ClientReportFigureRow("Sent", count: ClientReportFigures.count(overview, "sent"))
                    ClientReportFigureRow("Opened", count: ClientReportFigures.count(overview, "opened"),
                                          rate: ClientReportFigures.openRate(overview, sentKey: "sent"),
                                          unit: ClientReportFigures.trackedUnit(overview, sentKey: "sent"))
                    ClientReportFigureRow("Clicked", count: ClientReportFigures.count(overview, "clicked"))
                    ClientReportFigureRow("Replied", count: ClientReportFigures.count(overview, "replied"),
                                          rate: ClientReportFigures.rate(overview, "reply_rate"))
                    if overview["positive"] != nil {
                        ClientReportFigureRow("Positive", count: ClientReportFigures.count(overview, "positive"),
                                              rate: ClientReportFigures.rate(overview, "positive_rate"))
                    }
                    ClientReportFigureRow("Bounced", count: ClientReportFigures.count(overview, "bounced"),
                                          rate: ClientReportFigures.rate(overview, "bounce_rate"))
                }
            } header: {
                Text("Overview")
            } footer: {
                Text("The open rate is of sends that carried open tracking; the other rates are of all sends.")
            }
        }
        let daily = view.rows("daily")
        if sections.flag("daily_chart") || !daily.isEmpty {
            Section("Daily activity") {
                if daily.isEmpty {
                    Text("Daily numbers aren't available for this range.").foregroundStyle(.secondary)
                } else if daily.allSatisfy({ ($0.int("sent") + $0.int("opens") + $0.int("replies")) == 0 }) {
                    Text("No sends in this window.").foregroundStyle(.secondary)
                } else {
                    Chart {
                        ForEach(Array(daily.enumerated()), id: \.offset) { _, day in
                            ForEach([("Sent", "sent"), ("Opens", "opens"), ("Replies", "replies")], id: \.1) { series, key in
                                LineMark(x: .value("Date", day.text("date")), y: .value(series, day.int(key)))
                                    .foregroundStyle(by: .value("Series", series))
                            }
                        }
                    }
                    .chartXAxis(.hidden)
                    .frame(height: 180)
                    .accessibilityLabel("Daily sends, opens and replies, UTC days")
                    .accessibilityValue(daily.map { "\($0.text("date")): \($0.int("sent")) sent, \($0.int("opens")) opens, \($0.int("replies")) replies" }.joined(separator: "; "))
                }
            }
        }
        // Go omits an empty campaign list, so a selected section with no key means no activity.
        let campaigns = view.rows("campaigns")
        if sections.flag("campaigns") || !campaigns.isEmpty {
            Section {
                if campaigns.isEmpty {
                    Text("No campaign activity in this window.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(campaigns.enumerated()), id: \.offset) { _, campaign in
                        ClientReportCampaignRow(campaign: campaign)
                    }
                }
            } header: {
                Text(campaigns.isEmpty ? "Campaigns" : "Campaigns (\(campaigns.count))")
            }
        }
        let replies = view.rows("replies")
        let positiveOnly = !sections.flag("replies") && sections.flag("positive_replies")
        let snippets = view.flag("show_reply_snippets")
        if sections.flag("replies") || sections.flag("positive_replies") || !replies.isEmpty {
            Section {
                if replies.isEmpty {
                    Text(positiveOnly ? "No positive replies in this window." : "No replies in this window.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(replies.enumerated()), id: \.offset) { _, reply in
                        ClientReportReplyRow(reply: reply, snippets: snippets)
                    }
                }
            } header: {
                Text(positiveOnly ? "Positive replies" : "Replies")
            } footer: {
                if !replies.isEmpty {
                    Text("The latest \(replies.count) repl\(replies.count == 1 ? "y" : "ies") in the range." + (snippets ? " Snippets are shown to the client." : " Reply text is hidden from the client."))
                }
            }
        }
        let mailboxes = view.object("mailboxes")
        if sections.flag("mailboxes") || !mailboxes.isEmpty {
            Section("Mailboxes") {
                if mailboxes.isEmpty {
                    Text("Mailbox health isn't available for this range.").foregroundStyle(.secondary)
                } else {
                    ForEach([("Total", "total"), ("Healthy", "healthy"), ("Warning", "warning"), ("Error", "error"),
                             ("Warmup sent", "warmup_sent"), ("Warmup received", "warmup_received"),
                             ("Warmup replied", "warmup_replied")], id: \.1) { title, key in
                        ClientReportFigureRow(title, count: ClientReportFigures.count(mailboxes, key))
                    }
                }
            }
        }
        if picked.isEmpty && overview.isEmpty && daily.isEmpty && campaigns.isEmpty && replies.isEmpty && mailboxes.isEmpty {
            Section { Text("Every section of this report is turned off.").foregroundStyle(.secondary) }
        }
    }

    private func load() async {
        let asked = key
        generation += 1
        let expected = generation
        guard asked.owner != nil else { return }
        do {
            let value: WorkspaceValue = try await env.api.get("reports/\(reportID)/preview", query: ["range": asked.range])
            try Task.checkCancellation()
            guard expected == generation, asked == key else { return }
            loaded = (asked, value.record)
            issue = nil
        } catch is CancellationError {
        } catch {
            guard expected == generation, asked == key else { return }
            if ClientReportRefusal.matches(error) {
                refused = true
                loaded = nil
                issue = nil
            } else {
                issue = error.localizedDescription
            }
        }
    }
}

struct ClientReportMetric: View {
    let title: String
    let value: Int
    var rate: String?

    init(_ title: String, _ value: Int, rate: String? = nil) {
        self.title = title
        self.value = value
        self.rate = rate
    }

    /// Server rates are already percentages (0 to 100).
    nonisolated static func percent(_ raw: String) -> String {
        guard let number = Double(raw) else { return "–" }
        return number.formatted(.number.precision(.fractionLength(0 ... 1))) + "%"
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(value.formatted()).monospacedDigit()
                if let rate, !rate.isEmpty { Text(Self.percent(rate)).foregroundStyle(.secondary).monospacedDigit() }
            }
        }
    }
}

/// Report numbers as the server sent them; a missing key reads as unavailable, never as zero.
enum ClientReportFigures {
    static let unavailable = "Unavailable"

    nonisolated static func number(_ doc: WorkspaceDocument, _ key: String) -> Double? {
        switch doc[key] {
        case .number(let value)?: NSDecimalNumber(decimal: value).doubleValue
        case .string(let value)?: Double(value)
        default: nil
        }
    }

    nonisolated static func count(_ doc: WorkspaceDocument, _ key: String) -> String {
        number(doc, key).map { Int($0.rounded()).formatted() } ?? unavailable
    }

    nonisolated static func rate(_ doc: WorkspaceDocument, _ key: String) -> String {
        number(doc, key).map { ClientReportMetric.percent(String($0)) } ?? unavailable
    }

    /// `trackedRate`: an older server sends no tracked count and its rate stands; none of some sends tracked is Not tracked.
    nonisolated static func openRate(_ doc: WorkspaceDocument, sentKey: String, rateKey: String = "open_rate") -> String {
        guard let tracked = number(doc, "open_tracked_sent") else { return rate(doc, rateKey) }
        if tracked == 0, (number(doc, sentKey) ?? 0) > 0 { return "Not tracked" }
        return rate(doc, rateKey)
    }

    /// `trackedUnit`: what the open rate is of, when only some sends carried tracking.
    nonisolated static func trackedUnit(_ doc: WorkspaceDocument, sentKey: String) -> String? {
        guard let tracked = number(doc, "open_tracked_sent"), let sent = number(doc, sentKey), tracked < sent else { return nil }
        return tracked == 0 ? "tracking off" : "of \(Int(tracked).formatted()) tracked"
    }
}

/// One report figure: a count, and its rate where the report has one.
private struct ClientReportFigureRow: View {
    let title: String
    let count: String
    var rate: String?
    var unit: String?

    init(_ title: String, count: String, rate: String? = nil, unit: String? = nil) {
        self.title = title
        self.count = count
        self.rate = rate
        self.unit = unit
    }

    var body: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 8) {
                    Text(count).monospacedDigit().foregroundStyle(count == ClientReportFigures.unavailable ? .secondary : .primary)
                    if let rate {
                        Text(rate).monospacedDigit()
                            .foregroundStyle(rate == "Not tracked" ? WTheme.warning : .secondary)
                    }
                }
                if let unit { Text(unit).font(.caption2).foregroundStyle(.secondary) }
            }
        } label: {
            Text(title)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([count, rate, unit].compactMap { $0 }.joined(separator: ", "))
    }
}

/// One campaign as the client sees it, with every figure the dashboard table shows.
private struct ClientReportCampaignRow: View {
    let campaign: WorkspaceDocument

    private var figures: [(String, String)] {
        var out = [
            ("Sent", ClientReportFigures.count(campaign, "sent")),
            ("Open rate", ClientReportFigures.openRate(campaign, sentKey: "sent")),
            ("Clicks", ClientReportFigures.count(campaign, "clicks")),
            ("Replies", ClientReportFigures.count(campaign, "replies")),
            ("Reply rate", ClientReportFigures.rate(campaign, "reply_rate")),
        ]
        if campaign["positive"] != nil { out.append(("Positive", ClientReportFigures.count(campaign, "positive"))) }
        out.append(("Bounces", ClientReportFigures.count(campaign, "bounces")))
        out.append(("Bounce rate", ClientReportFigures.rate(campaign, "bounce_rate")))
        return out
    }

    var body: some View {
        let name = campaign.text("name", "Untitled campaign")
        let status = campaign.text("status").workspaceLabel
        let unit = ClientReportFigures.trackedUnit(campaign, sentKey: "sent")
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if !status.isEmpty {
                    Text(status.uppercased()).font(.caption2.weight(.semibold)).tracking(0.8).foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(figures, id: \.0) { title, value in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.caption2).foregroundStyle(.secondary)
                        Text(value).font(.callout).monospacedDigit()
                            .foregroundStyle(value == "Not tracked" ? WTheme.warning
                                : value == ClientReportFigures.unavailable ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let unit { Text("Open rate is \(unit).").font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.isEmpty ? name : "\(name), \(status)")
        .accessibilityValue((figures.map { "\($0.0) \($0.1)" } + (unit.map { ["open rate \($0)"] } ?? [])).joined(separator: ", "))
    }
}

/// One reply; its text only when the report shows snippets.
private struct ClientReportReplyRow: View {
    let reply: WorkspaceDocument
    let snippets: Bool

    var body: some View {
        let who = reply.firstText(["name", "email"])
        let classification = reply.text("classification")
        let label = classification == "unknown" ? "Other" : classification.workspaceLabel
        let when = ClientReportDates.parse(reply.text("replied_at")).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(who).font(.body.weight(.medium)).lineLimit(2)
                Spacer(minLength: 8)
                if !classification.isEmpty {
                    Text(label).font(.caption).foregroundStyle(classification == "positive" ? WTheme.positive : WTheme.accentDeep)
                }
            }
            if !reply.text("name").isEmpty, !reply.text("email").isEmpty {
                Text(reply.text("email")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text([reply.text("campaign"), reply.text("subject"), when].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if snippets, !reply.text("snippet").isEmpty { Text(reply.text("snippet")).font(.callout).lineLimit(3) }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - A campaign's own report

/// Opens the report covering one campaign, or offers to create it after review; sharing stays the member's choice.
struct CampaignClientReportSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let campaignID: String
    let campaignName: String

    private enum Phase {
        case looking
        case failed(String)
        case missing
        case open(WorkspaceDocument)
        /// More than one report covers only this campaign; the member picks.
        case several([WorkspaceDocument])
    }

    /// Who the sheet was opened for; any change stops it.
    private struct Bound: Equatable {
        let owner: WorkspaceOwner?
        let shell: String
        let origin: String
    }

    private enum Busy { case checking, saving }

    @State private var phase: Phase = .looking
    @State private var bound: Bound?
    @State private var name: String
    @State private var busy: Busy?
    @State private var createIssue: String?
    /// The confirmed request; while it may have reached the server its name and bytes are fixed.
    @State private var attempt: CampaignReportAttempt?
    /// The name waiting on the member's confirmation.
    @State private var confirming: String?
    /// The reports were read after an uncertain try and none covered this campaign.
    @State private var checkedAfterDoubt = false
    @State private var generation = 0

    init(campaignID: String, campaignName: String) {
        self.campaignID = campaignID
        self.campaignName = campaignName
        _name = State(initialValue: CampaignReportName.suggested(campaignName))
    }

    private var now: Bound { Bound(owner: env.session.workspaceOwner, shell: env.session.shellIdentity, origin: APIClient.originKey()) }
    private var readable: Bool { env.session.can(.viewAnalytics) && !env.session.restricted && env.session.workspaceOwner != nil }
    /// The name can't change while a read or save runs, or while a sent request may have made the report.
    private var nameLocked: Bool { busy != nil || attempt?.sent == true }

    var body: some View {
        NavigationStack {
            Group {
                if bound != nil && bound != now {
                    ContentUnavailableView("Access changed", systemImage: "lock",
                                           description: Text(attempt?.sent == true
                                               ? "Your workspace, role or sign-in changed while a report may have been created. Open Client reports in that workspace to check."
                                               : "Your workspace, role or sign-in changed. Close this and open the campaign again."))
                } else if !readable {
                    ContentUnavailableView("No access to reports", systemImage: "lock",
                                           description: Text(env.session.restricted
                                               ? "Client reports aren't available with access limited to selected campaigns."
                                               : "Client reports need the View analytics permission."))
                } else {
                    content
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .interactiveDismissDisabled(busy == .saving)
        .task {
            if bound == nil { bound = now }
            await look()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .looking:
            ProgressView("Looking for this campaign's report…")
                .navigationTitle("Client report")
                .navigationBarTitleDisplayMode(.inline)
        case let .failed(issue):
            List {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await look() } }
                } footer: {
                    Text("Whether a report already exists couldn't be checked, so nothing was created.")
                }
            }
            .navigationTitle("Client report")
            .navigationBarTitleDisplayMode(.inline)
        case .missing:
            missing
        case let .open(report):
            ClientReportDetailView(report: report) {}
        case let .several(reports):
            List {
                Section {
                    ForEach(reports, id: \.recordID) { report in
                        NavigationLink {
                            ClientReportDetailView(report: report) {}
                        } label: {
                            Text(report.text("name", "Untitled report"))
                        }
                    }
                } footer: {
                    Text("More than one report covers only this campaign. Pick the one to open.")
                }
            }
            .navigationTitle("Client reports")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: Create, reviewed

    private var nameProblem: String? { CampaignReportName.problem(name.trimmedField) }

    @ViewBuilder
    private var missing: some View {
        if env.session.canManageReports || attempt?.sent == true {
            Form {
                Section {
                    TextField("Report name", text: $name)
                        .disabled(nameLocked)
                        .onChange(of: name) { createIssue = nil }
                } header: {
                    Text("New report")
                } footer: {
                    Text(nameFooter)
                        .foregroundStyle(nameProblem == nil || nameLocked ? Color.secondary : WTheme.negative)
                }
                Section("What the client sees") {
                    LabeledContent("Covers", value: campaignName.isEmpty ? "This campaign only" : "Only \(campaignName)")
                    LabeledContent("Opens on", value: ClientReportRange.last30.title)
                    LabeledContent("Sections", value: ClientReportSection.allCases.map(\.title).joined(separator: ", "))
                    LabeledContent("Reply snippets", value: "Hidden")
                }
                Section {
                    if let attempt, attempt.sent {
                        Label(attempt.status, systemImage: "questionmark.circle")
                            .foregroundStyle(WTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let createIssue {
                        Label(createIssue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    actionButton
                } footer: {
                    Text(checkedAfterDoubt
                        ? "No report covering only this campaign was found. An earlier try that is still finishing may appear later; creating one now makes a new report."
                        : "Creating it makes no link and sends nothing. Share or schedule it from the report when you're ready.")
                }
            }
            .navigationTitle("Share client report")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog(
                "Create this report?",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { confirmed in
                Button("Create “\(confirmed)”") { Task { await create(confirmed) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(checkedAfterDoubt
                    ? "An earlier try may still finish on its own. This creates a new report covering only this campaign. No link is made and nothing is sent."
                    : "It covers only this campaign. No link is made and nothing is sent.")
            }
        } else {
            ContentUnavailableView("No report yet", systemImage: "doc.text.magnifyingglass",
                                   description: Text(env.session.workspaceWritable
                                       ? "No client report covers only this campaign. Creating one needs View analytics and Manage campaigns."
                                       : "No client report covers only this campaign, and this workspace is paused, so one can't be created now."))
                .navigationTitle("Client report")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var nameFooter: String {
        if attempt?.sent == true { return "The name is fixed until this try is resolved." }
        return nameProblem ?? "No report covers only this campaign yet. Review it, then create it."
    }

    @ViewBuilder
    private var actionButton: some View {
        if let attempt, attempt.sent {
            Button {
                Task { await recheck() }
            } label: {
                progressLabel(attempt.resendable ? "Check and finish" : "Check reports")
            }
            .disabled(busy != nil)
        } else {
            Button {
                guard nameProblem == nil else { return }
                confirming = name.trimmedField
            } label: {
                progressLabel("Create report…")
            }
            .disabled(busy != nil || nameProblem != nil || !env.session.canManageReports)
        }
    }

    private func progressLabel(_ title: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            if busy != nil { ProgressView() }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    // MARK: Requests

    private func scoped<T: Sendable>(_ owner: WorkspaceOwner, identity: Int, _ body: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await body() }
        }
    }

    /// The reports covering only this campaign, read under `at`.
    private func findExisting(_ at: Bound) async throws -> [WorkspaceDocument] {
        guard let owner = at.owner else { throw WorkspaceIssue("No workspace is open.") }
        let api = env.api
        let id = campaignID
        let identity = await api.identity
        return try await scoped(owner, identity: identity) { try await CampaignReportLookup.matches(api, campaign: id) }
    }

    /// Shows what was found; false when nothing covers only this campaign.
    private func show(_ found: [WorkspaceDocument]) -> Bool {
        switch found.count {
        case 0: return false
        case 1: phase = .open(found[0])
        default: phase = .several(found)
        }
        return true
    }

    private func look() async {
        guard readable, let at = bound, at == now, busy == nil else { return }
        generation += 1
        let expected = generation
        phase = .looking
        do {
            let found = try await findExisting(at)
            guard expected == generation, at == now else { return }
            if !show(found) { phase = .missing }
        } catch is CancellationError {
        } catch {
            guard expected == generation, at == now else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    /// Who and where a request is for right now, or nil when it can't be made.
    private func context() async -> CampaignReportAttempt.Context? {
        guard let at = bound, at == now, let owner = at.owner else { return nil }
        let identity = await env.api.identity
        guard at == now else { return nil }
        return CampaignReportAttempt.Context(owner: owner, shell: at.shell, origin: at.origin, identity: identity, campaignID: campaignID)
    }

    /// Creates the confirmed name, after reading the reports again so a teammate's report opens instead.
    private func create(_ confirmed: String) async {
        guard busy == nil, attempt?.sent != true, env.session.canManageReports,
              CampaignReportName.problem(confirmed) == nil else { return }
        // Claimed before the first await so a second tap can't start another create.
        busy = .checking
        createIssue = nil
        guard name.trimmedField == confirmed, let captured = await context(), let at = bound else {
            busy = nil
            createIssue = "The name or access changed before it was confirmed. Nothing was created."
            return
        }
        do {
            let found = try await findExisting(at)
            guard await context() == captured else {
                busy = nil
                return
            }
            if show(found) {
                busy = nil
                checkedAfterDoubt = false
                return
            }
            guard name.trimmedField == confirmed, env.session.canManageReports else {
                busy = nil
                createIssue = "The name or access changed while checking. Nothing was created; review it and confirm again."
                return
            }
            let fields: WorkspaceDocument = [
                "name": .string(confirmed),
                "access": .object([
                    "scope": .string("restricted"),
                    "campaign_ids": .strings([campaignID]),
                    "campaign_folder_ids": .strings([]),
                    "email_account_ids": .strings([]),
                ]),
            ]
            attempt = CampaignReportAttempt(context: captured, name: confirmed, body: try SendAttempt.encode(fields))
            checkedAfterDoubt = false
            busy = nil
            await send()
        } catch is CancellationError {
            busy = nil
        } catch {
            busy = nil
            guard bound == now else { return }
            createIssue = "Whether a report already exists couldn't be checked, so nothing was created. \(error.localizedDescription)"
        }
    }

    /// After an uncertain try, re-reads the reports first and resends only if that can't create a duplicate.
    private func recheck() async {
        guard busy == nil, let pending = attempt, pending.sent, let at = bound else { return }
        guard await context() == pending.context else {
            createIssue = "The workspace, access or sign-in changed since this was confirmed. Nothing more was sent."
            return
        }
        busy = .checking
        createIssue = nil
        do {
            let found = try await findExisting(at)
            guard await context() == pending.context else {
                busy = nil
                return
            }
            if show(found) {
                attempt = nil
                busy = nil
                return
            }
            busy = nil
            if attempt?.resendable == true {
                await send()
            } else {
                // Nothing to ask for any more: the member decides afresh, with a confirmation.
                attempt = nil
                checkedAfterDoubt = true
            }
        } catch is CancellationError {
            busy = nil
        } catch {
            busy = nil
            guard bound == now else { return }
            createIssue = "The reports couldn't be read, so nothing more was sent. \(error.localizedDescription)"
        }
    }

    /// Sends the confirmed bytes with their key, once per tap, and believes only an answer that shows the report.
    private func send() async {
        guard busy == nil, var pending = attempt, pending.resendable else { return }
        guard env.session.canManageReports else {
            createIssue = "You can no longer manage reports, so nothing more was sent."
            return
        }
        guard await context() == pending.context else {
            createIssue = "The workspace, access or sign-in changed since this was confirmed. Nothing more was sent."
            return
        }
        busy = .saving
        pending.dispatching()
        attempt = pending
        let api = env.api
        let body = pending.body
        let key = pending.key
        do {
            let created: WorkspaceValue = try await scoped(pending.context.owner, identity: pending.context.identity) {
                try await api.request(.post, "reports", bodyData: body, idempotencyKey: key)
            }
            busy = nil
            let report = created.record
            guard await context() == pending.context else {
                // Created under a context that is no longer on screen; it is checked again, never shown.
                attempt?.doubt()
                return
            }
            guard UUID(uuidString: report.recordID) != nil, CampaignReportName.coversOnly(report, campaign: campaignID) else {
                attempt?.doubt()
                createIssue = "The answer didn't show a report covering only this campaign. Check the reports before trying again."
                return
            }
            attempt = nil
            phase = .open(report)
        } catch {
            busy = nil
            var after = attempt ?? pending
            let over = after.failed(error)
            env.session.notePartnerRefusal((error as? APIError)?.code, in: pending.context.owner.orgID)
            if over {
                attempt = nil
                createIssue = "\(error.localizedDescription) Nothing was created."
            } else {
                attempt = after
                if error is CancellationError { return }
                createIssue = error.localizedDescription
            }
        }
    }
}

/// Naming and matching for a campaign's own report (`ShareCampaignReportButton`).
enum CampaignReportName {
    static let fallback = "Campaign report"

    /// The campaign's name when the server would take it, else a neutral one.
    static func suggested(_ campaign: String) -> String {
        let name = String(campaign.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(ClientReportLimits.nameLength))
            .trimmingCharacters(in: .whitespaces)
        return problem(name) == nil ? name : fallback
    }

    /// The obvious refusals of `displayname.Workspace`; the server stays the authority.
    static func problem(_ name: String) -> String? {
        if name.isEmpty { return "Give the report a name." }
        if name.count > ClientReportLimits.nameLength { return "Keep the name to \(ClientReportLimits.nameLength) characters." }
        let lower = name.lowercased()
        let markup = name.contains { "<>{}[]\\`".contains($0) || $0.isNewline }
        let link = lower.contains("@") || lower.contains("://") || lower.contains("www.")
            || lower.range(of: #"[a-z0-9-]+[.．。][a-z]{2,}"#, options: .regularExpression) != nil
        if markup || link { return "Names can't contain links, web or email addresses, or markup." }
        return nil
    }

    /// Restricted to this one campaign and nothing else, read strictly: a malformed scope never counts as a match.
    static func coversOnly(_ report: WorkspaceDocument, campaign: String) -> Bool {
        guard case let .object(access)? = report["access"], case .string("restricted")? = access["scope"],
              case let .array(campaigns)? = access["campaign_ids"], campaigns.count == 1,
              case let .string(only) = campaigns[0], let listed = UUID(uuidString: only),
              let wanted = UUID(uuidString: campaign), listed == wanted else { return false }
        return emptyList(access["campaign_folder_ids"]) && emptyList(access["email_account_ids"])
    }

    /// Absent, null (an empty Go slice) or an empty array.
    private static func emptyList(_ value: WorkspaceValue?) -> Bool {
        switch value {
        case nil, .null?: true
        case let .array(items)?: items.isEmpty
        default: false
        }
    }
}
