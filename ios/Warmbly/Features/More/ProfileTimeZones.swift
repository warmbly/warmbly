import SwiftUI

// MARK: - Records

/// A campaign or mailbox as this page shows its clock; `zone` is "" when it follows the workspace, nil when unreported.
struct ClockRecord: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case campaign, mailbox

        var noun: String { self == .campaign ? "campaign" : "mailbox" }
        var plural: String { self == .campaign ? "campaigns" : "mailboxes" }
        func count(_ n: Int) -> String { "\(n) \(n == 1 ? noun : plural)" }
        var path: String { self == .campaign ? "campaigns" : "emails" }
    }

    let kind: Kind
    let id: String
    let title: String
    let detail: String
    let status: String
    let zone: String?
    /// The campaign reads its schedule in each lead's own zone (`timezone_mode` recipient).
    let recipientTiming: Bool

    init?(_ kind: Kind, _ row: WorkspaceDocument) {
        id = row.recordID
        guard !id.isEmpty else { return nil }
        self.kind = kind
        title = kind == .campaign ? row.text("name", "Untitled campaign") : row.text("email", "Unknown address")
        detail = kind == .mailbox ? row.text("name") : ""
        status = row.text("status")
        if case .string(let value)? = row["timezone"] { zone = value } else { zone = row["timezone"] == .null ? "" : nil }
        recipientTiming = kind == .campaign && row.text("timezone_mode") == "recipient"
    }

    var completed: Bool { kind == .campaign && status == "completed" }

    /// The record's own path, only for an ID that parses as a UUID.
    var path: String? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return "\(kind.path)/\(uuid.uuidString.lowercased())"
    }

    /// Whether `answer` is this record and explicitly reports `zone`.
    func confirms(_ answer: WorkspaceDocument, zone expected: String) -> Bool {
        sameID(answer.recordID) && answer["timezone"] == .string(expected)
    }

    /// Still the record that was reviewed: same ID, the same reported zone, and not finished.
    func unchanged(in current: ClockRecord) -> Bool {
        sameID(current.id) && zone != nil && current.zone == zone && !current.completed
    }

    private func sameID(_ other: String) -> Bool { !other.isEmpty && other.lowercased() == id.lowercased() }

    var statusLabel: (String, Tone)? {
        switch status {
        case "": nil
        case "active": ("Active", .emerald)
        case "draft", "inactive": (status.capitalized, .slate)
        case _ where status.hasPrefix("paused"): ("Paused", .amber)
        default: (status.replacingOccurrences(of: "_", with: " ").capitalized, .slate)
        }
    }
}

/// One fully read list of records, or why it couldn't be read, bound to the scope it was read in.
struct ClockSet {
    var rows: [ClockRecord] = []
    var loaded = false
    var issue: String?
    var scope: WorkspaceSettingsScope?

    var own: [ClockRecord] { rows.filter { ($0.zone ?? "").isEmpty == false } }
    var following: Int { rows.filter { $0.zone == "" }.count }
    var unreported: Int { rows.filter { $0.zone == nil }.count }

    /// The last read finished and every row reported its zone, so counts can be stated as a whole.
    var settled: Bool { loaded && issue == nil && unreported == 0 }

    /// Every record is known to follow the workspace.
    var allFollow: Bool { settled && own.isEmpty }

    /// Zones with their counts, most common first; "" is following the workspace.
    var zoneCounts: [(zone: String, count: Int)] {
        Dictionary(grouping: rows.compactMap(\.zone), by: { $0 })
            .map { (zone: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.zone < $1.zone }
    }
}

struct ClockZoneOption: Identifiable, Equatable, Sendable {
    let name: String
    let label: String
    var id: String { name }
}

/// What a bulk "follow the workspace" run did, kept for the scope it ran in.
struct ClockBulkSummary: Identifiable {
    let id = UUID()
    let kind: ClockRecord.Kind
    let scope: WorkspaceSettingsScope
    var changed: [String] = []
    var already: [String] = []
    var skipped: [String] = []
    var failed: [String] = []
    var unknown: [String] = []
    var notAttempted = 0
    var stopped: String?

    var text: String {
        func names(_ list: [String]) -> String {
            list.count <= 4 ? list.joined(separator: ", ") : list.prefix(4).joined(separator: ", ") + " and \(list.count - 4) more"
        }
        var lines = ["\(kind.count(changed.count).capitalizedFirst) now follow the workspace."]
        if !already.isEmpty { lines.append("\(already.count) already did.") }
        if !skipped.isEmpty { lines.append("Skipped \(skipped.count): \(names(skipped)).") }
        if !failed.isEmpty { lines.append("Refused \(failed.count): \(names(failed)).") }
        if !unknown.isEmpty { lines.append("No clear answer for \(names(unknown)). Check \(unknown.count == 1 ? "it" : "them") before trying again; nothing was resent.") }
        if let stopped { lines.append("Stopped: \(stopped)") }
        if notAttempted > 0 { lines.append("\(kind.count(notAttempted).capitalizedFirst) were not attempted.") }
        return lines.joined(separator: "\n")
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Model

/// Every workspace clock, read in one scope and written one at a time, each bound to the scope it was reviewed in.
@MainActor @Observable
final class ProfileClocksModel {
    let settings = WorkspaceSettingsModel()
    private(set) var scope: WorkspaceSettingsScope?
    private(set) var zones: [ClockZoneOption] = []
    private(set) var zonesIssue: String?
    private(set) var campaigns = ClockSet()
    private(set) var mailboxes = ClockSet()
    private(set) var busy = false
    private(set) var loading = false
    var summary: ClockBulkSummary?
    @ObservationIgnored private var serial = 0
    /// Lists are read to the end, up to this many pages of 200.
    private static let maxPages = 250

    /// The list for `kind`, empty when it was read under another member, workspace or role than `session` has now.
    func list(_ kind: ClockRecord.Kind, _ session: SessionStore) -> ClockSet {
        let set = kind == .campaign ? campaigns : mailboxes
        return set.scope?.shell == session.shellIdentity ? set : ClockSet()
    }

    var workspaceZone: String? {
        guard let org = settings.org else { return nil }
        return org.text("timezone")
    }

    /// The zone a record without its own reads in: the workspace's, or UTC when it is blank.
    var fallback: String? { workspaceZone.map(Self.effective) }

    /// The zone a blank workspace zone means.
    static func effective(_ zone: String) -> String { zone.isEmpty ? "UTC" : zone }

    static func canRead(_ session: SessionStore) -> Bool { session.can(.viewCampaigns) }

    static func canWrite(_ kind: ClockRecord.Kind, _ session: SessionStore) -> Bool {
        kind == .campaign ? session.canAct(.manageCampaigns) : (!session.restricted && session.canAct(.manageEmails))
    }

    func load(_ env: AppEnvironment) async {
        // A write in flight reads again when it ends.
        guard !busy else { return }
        serial += 1
        let serial = serial
        guard let here = await WorkspaceSettingsScope.current(env), serial == self.serial else { return }
        if scope != here {
            campaigns = ClockSet()
            mailboxes = ClockSet()
            summary = nil
            scope = here
        }
        loading = true
        defer { if serial == self.serial { loading = false } }
        await settings.load(env)
        if zones.isEmpty || zonesIssue != nil { await readZones(env, here, serial) }
        guard Self.canRead(env.session) else {
            campaigns = ClockSet()
            mailboxes = ClockSet()
            return
        }
        for kind in [ClockRecord.Kind.campaign, .mailbox] {
            var next = ClockSet()
            do {
                let rows = try await Self.readAll(kind, env: env, scope: here)
                next.rows = kind == .campaign ? rows.filter { !$0.completed } : rows
                next.loaded = true
            } catch is CancellationError {
                return
            } catch {
                // A refusal drops what was shown; a passing failure keeps this scope's rows under a warning.
                if !Self.readRefused(error) { next = kind == .campaign ? campaigns : mailboxes }
                next.issue = error.localizedDescription
            }
            next.scope = here
            guard serial == self.serial, scope == here, !busy, await here.isCurrent(env), serial == self.serial else { return }
            if kind == .campaign { campaigns = next } else { mailboxes = next }
        }
    }

    /// The server declined to show the list to this caller, so nothing read before may stay on screen.
    private static func readRefused(_ error: Error) -> Bool {
        switch error {
        case let APIError.server(status, _): status == 401 || status == 403
        case APIError.unauthorized, is RequestScopeError: true
        default: false
        }
    }

    private func readZones(_ env: AppEnvironment, _ here: WorkspaceSettingsScope, _ serial: Int) async {
        do {
            let value: WorkspaceValue = try await here.request.run { try await env.api.get("timezones") }
            let rows = value.records.isEmpty ? value.record.rows("data") : value.records
            guard serial == self.serial else { return }
            zones = rows.compactMap { row in
                let name = row.text("name")
                return name.isEmpty ? nil : ClockZoneOption(name: name, label: row.text("display_name", name))
            }
            zonesIssue = nil
        } catch {
            guard serial == self.serial else { return }
            zonesIssue = error.localizedDescription
        }
    }

    /// Reads a list to its end; a list that can't be read completely is refused rather than shown in part.
    private static func readAll(_ kind: ClockRecord.Kind, env: AppEnvironment, scope: WorkspaceSettingsScope) async throws -> [ClockRecord] {
        let query = WorkspaceQuery(kind.path, query: ["limit": "200"])
        var cursor: String?
        var rows: [ClockRecord] = []
        var seen = Set<String>()
        for _ in 0..<maxPages {
            let at = cursor
            let page = try await scope.request.run { try await query.fetch(env.api, cursor: at) }
            if page.incomplete { throw WorkspaceQuery.incompletePage }
            for row in page.rows {
                guard let record = ClockRecord(kind, row) else {
                    throw WorkspaceIssue("A \(kind.noun) in the list came back without an ID, so the list isn't shown. Try again.")
                }
                if seen.insert(record.id.lowercased()).inserted { rows.append(record) }
            }
            if page.next.isEmpty { return rows }
            cursor = page.next
        }
        throw WorkspaceIssue("There are too many \(kind.plural) to load here completely. Change them from each \(kind.noun) instead.")
    }

    // MARK: Writes

    /// Sets the workspace zone the member reviewed as `shown`.
    func setWorkspace(_ zone: String, shown: WorkspaceValue?, reviewed: WorkspaceSettingsScope, env: AppEnvironment) async throws {
        guard !busy else { throw Self.overlapping }
        busy = true
        defer { busy = false }
        try await settings.write("timezone", .string(zone), shown: shown, reviewed: reviewed, env: env)
        await env.session.refreshCurrentOrg()
        await env.session.refreshMembership()
    }

    /// Sets or clears a record's zone, skipping it if changed since shown; `workspaceZone` must still be the workspace's.
    func setZone(_ record: ClockRecord, to zone: String, workspaceZone: String?, reviewed: WorkspaceSettingsScope,
                 env: AppEnvironment) async throws {
        guard !busy else { throw Self.overlapping }
        busy = true
        defer { busy = false }
        let moved = WorkspaceIssue("This \(record.kind.noun) changed before it was saved, so nothing was sent. Check it and try again.")
        guard Self.canWrite(record.kind, env.session) else { throw Self.noAccess(record.kind) }
        guard let path = record.path else { throw Self.unidentified(record.kind) }
        guard scope == reviewed, await reviewed.isCurrent(env) else { throw moved }
        if zone.isEmpty {
            guard let workspaceZone else { throw moved }
            try await confirmWorkspaceZone(workspaceZone, reviewed, env)
        }
        let value: WorkspaceValue = try await reviewed.request.run { try await env.api.get(path) }
        guard let current = ClockRecord(record.kind, value.record), record.unchanged(in: current) else { throw moved }
        guard Self.canWrite(record.kind, env.session), await reviewed.isCurrent(env) else { throw Self.scopeMoved }
        let answer: WorkspaceValue
        do {
            answer = try await reviewed.request.run { try await env.api.change(.patch, path, ["timezone": .string(zone)]) }
        } catch {
            if WorkspaceWriteFailure(error) == .refused || error is CancellationError { throw error }
            throw WorkspaceIssue("Warmbly couldn't confirm whether the change was saved. The list shows what the server reports now; nothing was sent again.")
        }
        guard record.confirms(answer.record, zone: zone) else {
            throw WorkspaceIssue("The server's answer didn't confirm the change. The list shows what the server reports now; nothing was sent again.")
        }
    }

    /// Clears the own zone of exactly the reviewed records, re-reading the list first and skipping any that moved.
    func followWorkspace(_ reviewed: [ClockRecord], kind: ClockRecord.Kind, workspaceZone: String,
                         scope here: WorkspaceSettingsScope, env: AppEnvironment) async throws {
        guard !busy else { throw Self.overlapping }
        busy = true
        defer { busy = false }
        guard Self.canWrite(kind, env.session) else { throw Self.noAccess(kind) }
        guard scope == here, await here.isCurrent(env) else { throw Self.scopeMoved }
        try await confirmWorkspaceZone(workspaceZone, here, env)
        let fresh = Dictionary(try await Self.readAll(kind, env: env, scope: here).map { ($0.id.lowercased(), $0) },
                               uniquingKeysWith: { a, _ in a })
        var result = ClockBulkSummary(kind: kind, scope: here)
        var publish = true
        defer { if publish, self.scope == here { summary = result } }
        for (index, record) in reviewed.enumerated() {
            guard !Task.isCancelled, Self.canWrite(kind, env.session), await here.isCurrent(env) else {
                result.stopped = "your access or the open workspace changed."
                result.notAttempted = reviewed.count - index
                return
            }
            guard let current = fresh[record.id.lowercased()] else { result.skipped.append("\(record.title) (no longer listed)"); continue }
            if current.completed { result.skipped.append("\(record.title) (finished)"); continue }
            if current.zone == "" { result.already.append(record.title); continue }
            guard record.unchanged(in: current) else { result.skipped.append("\(record.title) (its zone changed)"); continue }
            guard let path = record.path else { result.skipped.append("\(record.title) (couldn't be identified)"); continue }
            do {
                let answer = try await here.request.run { try await env.api.change(.patch, path, ["timezone": .string("")]) }
                guard record.confirms(answer.record, zone: "") else {
                    result.unknown.append(record.title)
                    result.stopped = "the server's answer didn't confirm the change, so the rest were left alone."
                    result.notAttempted = reviewed.count - index - 1
                    return
                }
                result.changed.append(record.title)
            } catch let failure as APIError where failure.code == "reauth_required" {
                result.stopped = "this needs a recent sign-in. Confirming it continues with what is left."
                result.notAttempted = reviewed.count - index
                // The fresh sign-in reruns this; already-cleared records then count as done.
                publish = false
                throw failure
            } catch {
                switch Self.outcome(error) {
                case .gone: result.skipped.append("\(record.title) (no longer exists)")
                case .refused: result.failed.append("\(record.title): \(error.localizedDescription)")
                case .stop:
                    result.stopped = error.localizedDescription
                    result.notAttempted = reviewed.count - index
                    return
                case .unknown:
                    result.unknown.append(record.title)
                    result.stopped = "the server gave no clear answer, so the rest were left alone."
                    result.notAttempted = reviewed.count - index - 1
                    return
                }
            }
        }
    }

    /// Reads the workspace again and refuses unless it explicitly reports the zone the member reviewed.
    private func confirmWorkspaceZone(_ reviewedZone: String, _ here: WorkspaceSettingsScope, _ env: AppEnvironment) async throws {
        guard let org = await settings.read(env), settings.scope == here, case .string(let now)? = org["timezone"] else {
            throw WorkspaceIssue("The workspace time zone couldn't be read just now, so nothing was changed. Try again.")
        }
        guard now == reviewedZone else {
            throw WorkspaceIssue("The workspace time zone changed to \(Self.effective(now)) since you reviewed this, so nothing was changed. Review it again.")
        }
    }

    private enum Outcome { case gone, refused, stop, unknown }

    /// A stated refusal of one record continues; losing access stops; anything unclear may have landed.
    private static func outcome(_ error: Error) -> Outcome {
        guard WorkspaceWriteFailure(error) == .refused else { return .unknown }
        switch error {
        case let APIError.server(status, _) where status == 404: return .gone
        case let APIError.server(status, _) where status == 401 || status == 403 || status == 429: return .stop
        case APIError.server: return .refused
        default: return .stop
        }
    }

    private static let overlapping = WorkspaceIssue("Another time zone change is still running, so nothing was sent. Try again when it finishes.")

    private static let scopeMoved = WorkspaceIssue("Your access or the open workspace changed, so nothing was sent. Check it and try again.")

    private static func noAccess(_ kind: ClockRecord.Kind) -> WorkspaceIssue {
        WorkspaceIssue("You can't change \(kind.plural) here right now, so nothing was sent.")
    }

    private static func unidentified(_ kind: ClockRecord.Kind) -> WorkspaceIssue {
        WorkspaceIssue("This \(kind.noun) couldn't be identified, so nothing was sent. Reload the list and try again.")
    }
}


// MARK: - Page

/// Profile > Time zones: this device's zone, the workspace's, and every campaign and mailbox clock, each editable where the role allows.
struct ProfileTimeZonesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model = ProfileClocksModel()
    @State private var action = WorkspaceAction()
    @State private var pickingWorkspace = false
    @State private var workspaceAsk: ZoneAsk?
    /// Chosen in the workspace picker; asked once the picker has closed.
    @State private var pickedWorkspace: ZoneAsk?

    private struct ZoneAsk {
        let zone: String
        let shown: WorkspaceValue?
        let scope: WorkspaceSettingsScope
    }

    private var session: SessionStore { env.session }
    private var canEditWorkspace: Bool { session.canAct(.manageSettings) && !session.restricted }
    private var device: String { TimeZone.current.identifier }

    var body: some View {
        List {
            deviceSection
            if session.workspaceOwner == nil {
                Section { Text("Open a workspace to see its time zones.").foregroundStyle(WTheme.inkSecondary) }
            } else {
                workspaceSection
                ClockSection(model: model, kind: .campaign)
                ClockSection(model: model, kind: .mailbox)
                recipientSection
                budgetSection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Time zones")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.shellIdentity) { await model.load(env) }
        .refreshable { await model.load(env) }
        .onChange(of: env.realtime.pulse(forAny: [.settings, .campaigns, .emailAccounts])) { Task { await model.load(env) } }
        .onChange(of: model.busy) { _, busy in if !busy { Task { await model.load(env) } } }
        .workspaceAction(action)
        .onChange(of: session.shellIdentity) { workspaceAsk = nil; pickedWorkspace = nil }
        .onChange(of: pickingWorkspace) { _, open in
            guard !open else { return }
            if let ask = pickedWorkspace, ask.scope == model.settings.scope, !model.busy { workspaceAsk = ask }
            pickedWorkspace = nil
        }
        .navigationDestination(isPresented: $pickingWorkspace) {
            AdminTimezonePicker(current: model.workspaceZone ?? "") { zone in pickedWorkspace = zoneAsk(zone) }
        }
        .confirmationDialog(workspaceAsk.map { $0.zone.isEmpty ? "Clear the workspace time zone?" : "Set the workspace time zone to \($0.zone)?" } ?? "",
                            isPresented: Binding(get: { workspaceAsk != nil }, set: { if !$0 { workspaceAsk = nil } }),
                            titleVisibility: .visible) {
            Button(workspaceAsk?.zone.isEmpty == true ? "Clear it" : "Set time zone") {
                guard let ask = workspaceAsk else { return }
                action.run({ try await model.setWorkspace(ask.zone, shown: ask.shown, reviewed: ask.scope, env: env) }, in: ask.scope.orgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New campaigns start their sending window in it, and every campaign and mailbox without its own zone reads its hours in it\(workspaceAsk?.zone.isEmpty == true ? ", which becomes UTC" : ""). Sends that are waiting move to match.")
        }
    }

    private func askWorkspace(_ zone: String) {
        workspaceAsk = zoneAsk(zone)
    }

    private func zoneAsk(_ zone: String) -> ZoneAsk? {
        guard let scope = model.settings.scope, zone != model.workspaceZone else { return nil }
        return ZoneAsk(zone: zone, shown: model.settings.org?["timezone"], scope: scope)
    }

    // MARK: Sections

    private var deviceSection: some View {
        Section {
            LabeledContent("This device") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(device).foregroundStyle(WTheme.ink)
                    if let name = TimeZone.current.localizedName(for: .generic, locale: .current) {
                        Text(name).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        } footer: {
            Text("Dates and times in the app are shown in it. Nothing is sent on it.")
        }
    }

    @ViewBuilder private var workspaceSection: some View {
        Section {
            if let zone = model.workspaceZone {
                let value = zone.isEmpty ? "Not set (UTC)" : zone
                if canEditWorkspace {
                    Button { pickingWorkspace = true } label: {
                        LabeledContent("Workspace", value: value).foregroundStyle(WTheme.ink).frame(minHeight: 44)
                    }
                    .disabled(model.busy)
                    .accessibilityHint("Choose the workspace time zone")
                    if zone != device {
                        Button("Use this device's zone, \(device)") { askWorkspace(device) }
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                    }
                } else {
                    LabeledContent("Workspace", value: value)
                }
            } else if let issue = model.settings.issue {
                retryRow(issue)
            } else {
                loadingRow("Loading the workspace")
            }
        } header: {
            Text("Workspace")
        } footer: {
            Text(workspaceFooter)
        }
    }

    private var workspaceFooter: String {
        let base = "Shared by everyone here. New campaigns start their sending window in it, and a mailbox without a zone of its own reads its warmup and working hours in it."
        if canEditWorkspace { return base }
        if !session.workspaceWritable { return base + " This workspace is paused by its reseller, so it can't be changed." }
        return base + " Changing it needs the Manage settings permission."
    }

    private var recipientSection: some View {
        Section {
            if WorkspaceTool.sending.available(session) {
                NavigationLink { OutreachSettingsView() } label: {
                    Label("Sending settings", systemImage: "person.2.badge.gearshape").frame(minHeight: 44, alignment: .leading)
                }
            }
        } header: {
            Text("Recipient timing")
        } footer: {
            Text("When on, each send is held for the contact's own local hours. It only ever delays a send.\(WorkspaceTool.sending.available(session) ? "" : " It's set in Sending settings, which needs the Manage settings permission.")")
        }
    }

    private var budgetSection: some View {
        Section {
            LabeledContent("Daily budgets reset", value: "Midnight UTC")
        } footer: {
            Text("Every daily counter resets at midnight UTC whatever the zones above, so a workspace far from UTC sees \u{201C}sent today\u{201D} reset partway through its own day.")
        }
    }
}

/// One of the two record kinds on the main page: counts, the most common zones, and the way into the full list.
private struct ClockSection: View {
    @Environment(AppEnvironment.self) private var env
    let model: ProfileClocksModel
    let kind: ClockRecord.Kind

    private var records: ClockSet { model.list(kind, env.session) }

    var body: some View {
        Section {
            if !ProfileClocksModel.canRead(env.session) {
                Text("Seeing \(kind.plural) needs the View campaigns permission.").foregroundStyle(WTheme.inkSecondary)
            } else if records.loaded {
                if records.rows.isEmpty {
                    Text(kind == .campaign ? "No campaigns that still send." : "No mailboxes.").foregroundStyle(WTheme.inkSecondary)
                } else {
                    NavigationLink { ClockRecordsPage(model: model, kind: kind) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(summary).foregroundStyle(WTheme.ink)
                            Text(topZones).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    }
                }
                if let issue = records.issue {
                    ClockRetry(issue: "Couldn't refresh, so this may be out of date: \(issue)") { await model.load(env) }
                }
            } else if let issue = records.issue {
                ClockRetry(issue: issue) { await model.load(env) }
            } else {
                HStack(spacing: 10) { ProgressView(); Text("Loading \(kind.plural)").foregroundStyle(WTheme.inkSecondary) }
            }
        } header: {
            Text(kind == .campaign ? "Campaign sending windows" : "Warmup and working hours")
        } footer: {
            Text(footer)
        }
    }

    private var fallback: String { model.fallback ?? "the workspace's" }

    private var summary: String {
        let total = records.rows.count
        if records.allFollow { return "\(kind.count(total).capitalizedFirst), all following the workspace" }
        var text = "\(kind.count(total).capitalizedFirst), \(records.following) following the workspace, \(records.own.count) with their own"
        if records.unreported > 0 { text += ", \(records.unreported) not reported" }
        return text
    }

    private var topZones: String {
        let counts = records.zoneCounts
        let shown = counts.prefix(3).map { "\($0.zone.isEmpty ? "Workspace (\(fallback))" : $0.zone) ×\($0.count)" }
        return shown.joined(separator: ", ") + (counts.count > 3 ? " +\(counts.count - 3) more" : "")
    }

    private var footer: String {
        let scoped = env.session.restricted ? " Only those your access covers are listed." : ""
        return kind == .campaign
            ? "Each campaign's window is read in its own zone or, with none set, the workspace's (\(fallback) now). Finished campaigns aren't listed.\(scoped)"
            : "Each mailbox's warmup window and working hours are read in its own zone. One without follows the workspace (\(fallback) now).\(scoped)"
    }
}

// MARK: - Full list

private enum ClockFilter: String, CaseIterable, Identifiable {
    case all = "All", own = "Own zone", following = "Following"
    var id: String { rawValue }
}

/// Every record of one kind, searchable, each opening a zone picker where the role can change it.
private struct ClockRecordsPage: View {
    @Environment(AppEnvironment.self) private var env
    let model: ProfileClocksModel
    let kind: ClockRecord.Kind
    @State private var action = WorkspaceAction()
    @State private var search = ""
    @State private var filter = ClockFilter.all
    @State private var editing: ClockRecord?
    @State private var opening: ClockRecord?
    @State private var single: SingleAsk?
    /// Chosen in the picker; asked once the picker has closed.
    @State private var picked: SingleAsk?
    @State private var bulk: BulkAsk?
    /// Confirmed in the review; run once the review has closed.
    @State private var confirmedBulk: BulkAsk?

    /// One record's change, frozen with the workspace zone a "follow" was shown against.
    private struct SingleAsk {
        let record: ClockRecord
        let zone: String
        let workspaceZone: String?
        let scope: WorkspaceSettingsScope
    }

    struct BulkAsk: Identifiable {
        let id = UUID()
        let records: [ClockRecord]
        let workspaceZone: String
        let scope: WorkspaceSettingsScope
    }

    private var records: ClockSet { model.list(kind, env.session) }
    private var canWrite: Bool { ProfileClocksModel.canWrite(kind, env.session) }
    private var fallback: String { model.fallback ?? "the workspace's zone" }

    private var shown: [ClockRecord] {
        records.rows.filter { record in
            switch filter {
            case .all: true
            case .own: !(record.zone ?? "").isEmpty
            case .following: record.zone == ""
            }
        }
        .filter { search.isEmpty || "\($0.title) \($0.detail) \($0.zone ?? "")".localizedCaseInsensitiveContains(search) }
    }

    private var canOpen: Bool {
        kind == .campaign ? AppRoute.campaigns.allowed(env) : AppRoute.mailboxes.allowed(env)
    }

    var body: some View {
        List {
            if let issue = records.issue {
                Section {
                    ClockRetry(issue: records.loaded ? "Couldn't refresh, so this may be out of date: \(issue)" : issue) { await model.load(env) }
                }
            }
            if canWrite, search.isEmpty, records.loaded {
                Section {
                    if records.allFollow {
                        Label("All follow the workspace", systemImage: "checkmark.circle").foregroundStyle(WTheme.positive)
                    } else if records.own.isEmpty {
                        Text("Not every \(kind.noun)'s zone could be confirmed. Refresh to check again.").foregroundStyle(WTheme.inkSecondary)
                    } else {
                        Button("Review \(records.own.count) to follow the workspace") { reviewBulk() }
                            .frame(minHeight: 44)
                            .disabled(model.busy || model.workspaceZone == nil)
                    }
                } footer: {
                    Text("Clears the own zone of every \(kind.noun) that has one, so it reads its hours in \(fallback). One whose own zone is the same as the workspace's still keeps it until cleared.")
                }
            }
            Section {
                Picker("Show", selection: $filter) {
                    ForEach(ClockFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                ForEach(shown) { record in row(record) }
                if shown.isEmpty {
                    Text(search.isEmpty ? "Nothing in this view." : "No \(kind.plural) match \u{201C}\(search)\u{201D}.").foregroundStyle(WTheme.inkSecondary)
                }
            } footer: {
                if !canWrite {
                    Text(kind == .campaign
                         ? "Changing a campaign's zone needs the Manage campaigns permission."
                         : "Changing a mailbox's zone needs the Manage mailboxes permission and full access.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Search \(kind.plural)")
        .navigationTitle(kind == .campaign ? "Campaigns" : "Mailboxes")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.load(env) }
        .workspaceAction(action)
        .onChange(of: env.session.shellIdentity) { clearReview() }
        .onChange(of: model.scope) { clearReview() }
        .navigationDestination(item: $opening) { record in
            if kind == .campaign { CampaignLinkDestination(id: record.id, section: .schedule) } else { ConnectedMailboxDestination(id: record.id) }
        }
        .sheet(item: $editing, onDismiss: presentPicked) { record in
            ClockZonePicker(record: record, fallback: fallback, zones: model.zones, issue: model.zonesIssue) { zone in
                guard let scope = model.scope, zone != record.zone else { return }
                // A follow is only offered against a workspace zone that was read.
                guard !zone.isEmpty || model.workspaceZone != nil else { return }
                picked = SingleAsk(record: record, zone: zone, workspaceZone: model.workspaceZone, scope: scope)
            }
        }
        .confirmationDialog(singleTitle, isPresented: Binding(get: { single != nil }, set: { if !$0 { single = nil } }), titleVisibility: .visible) {
            Button(single?.zone.isEmpty == true ? "Follow the workspace" : "Set time zone") {
                guard let ask = single else { return }
                action.run({
                    try await model.setZone(ask.record, to: ask.zone, workspaceZone: ask.workspaceZone, reviewed: ask.scope, env: env)
                }, in: ask.scope.orgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(kind == .campaign
                 ? "Its sending window keeps its hours and is read in the new zone from its next send. Only the time zone changes."
                 : "Its warmup hours and working hours are read in the new zone from the next send. Only the time zone changes.")
        }
        .sheet(item: $bulk, onDismiss: runConfirmedBulk) { ask in
            ClockBulkReview(ask: ask, kind: kind) {
                confirmedBulk = ask
                bulk = nil
            }
        }
        .alert("Time zones", isPresented: Binding(
            get: { model.summary?.kind == kind && model.summary?.scope == model.scope },
            set: { if !$0 { model.summary = nil } }
        )) {
            Button("OK") {}
        } message: { Text(model.summary?.text ?? "") }
    }

    private var singleTitle: String {
        guard let single else { return "" }
        guard single.zone.isEmpty else { return "Read \(single.record.title) in \(single.zone)?" }
        let target = single.workspaceZone.map(ProfileClocksModel.effective) ?? "the workspace's zone"
        return "Have \(single.record.title) follow the workspace (\(target))?"
    }

    @ViewBuilder private func row(_ record: ClockRecord) -> some View {
        let content = ClockRecordRow(record: record, fallback: fallback, editable: canWrite)
        Group {
            if canWrite, record.zone != nil {
                Button { editing = record } label: { content }
                    .buttonStyle(.borderless)
                    .disabled(model.busy)
                    .accessibilityHint("Change its time zone")
            } else {
                content
            }
        }
        .swipeActions(edge: .trailing) {
            if canOpen { Button("Open") { opening = record }.tint(WTheme.accent) }
        }
        .contextMenu {
            if canOpen { Button { opening = record } label: { Label("Open \(kind.noun)", systemImage: "arrow.up.forward") } }
        }
        .accessibilityAction(named: "Open \(kind.noun)") { if canOpen { opening = record } }
    }

    /// Drops every review opened in a scope that is no longer on screen.
    private func clearReview() {
        editing = nil
        picked = nil
        single = nil
        bulk = nil
        confirmedBulk = nil
    }

    /// Asks about the picked zone only when nothing else is on screen and it was picked in this scope.
    private func presentPicked() {
        defer { picked = nil }
        guard let ask = picked, ask.scope == model.scope, ask.scope.shell == env.session.shellIdentity,
              bulk == nil, model.summary == nil, !model.busy, !action.busy else { return }
        single = ask
    }

    private func reviewBulk() {
        guard let scope = model.scope, scope.shell == env.session.shellIdentity, let zone = model.workspaceZone,
              records.loaded, !records.own.isEmpty else { return }
        single = nil
        bulk = BulkAsk(records: records.own, workspaceZone: zone, scope: scope)
    }

    private func runConfirmedBulk() {
        guard let ask = confirmedBulk else { return }
        confirmedBulk = nil
        guard ask.scope == model.scope else { return }
        action.run({
            try await model.followWorkspace(ask.records, kind: kind, workspaceZone: ask.workspaceZone, scope: ask.scope, env: env)
        }, in: ask.scope.orgID)
    }
}

private struct ClockRecordRow: View {
    let record: ClockRecord
    let fallback: String
    let editable: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.title).foregroundStyle(WTheme.ink).lineLimit(2)
                if !record.detail.isEmpty { Text(record.detail).font(.footnote).foregroundStyle(WTheme.inkSecondary).lineLimit(1) }
                HStack(spacing: 6) {
                    if let pill = record.statusLabel { StatusPill(text: pill.0, tone: pill.1) }
                    if record.recipientTiming { StatusPill(text: "Recipient's hours", tone: .indigo) }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(zoneText).foregroundStyle(record.zone == "" ? WTheme.inkSecondary : WTheme.ink).multilineTextAlignment(.trailing)
                if let zone = record.zone, !zone.isEmpty, zone == fallback {
                    Text("Own zone, same as the workspace now").font(.caption).foregroundStyle(WTheme.inkTertiary)
                }
            }
            if editable, record.zone != nil { Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(WTheme.inkTertiary) }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var zoneText: String {
        switch record.zone {
        case nil: "Not reported"
        case ""?: "Follows workspace (\(fallback))"
        case let zone?: zone
        }
    }
}

/// The exact records a bulk change will touch, listed in full before the member confirms.
private struct ClockBulkReview: View {
    @Environment(\.dismiss) private var dismiss
    let ask: ClockRecordsPage.BulkAsk
    let kind: ClockRecord.Kind
    let confirm: () -> Void
    @State private var asking = false

    private var target: String { ask.workspaceZone.isEmpty ? "UTC" : ask.workspaceZone }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ask.records) { record in
                        LabeledContent(record.title, value: "\(record.zone ?? "") \u{2192} \(target)")
                    }
                } footer: {
                    Text(kind == .campaign
                         ? "Each sending window keeps its hours and is read in \(target), the workspace's zone, from its next send. Waiting sends move to match. Only the time zone changes, one campaign at a time; any that changed since this list loaded are skipped."
                         : "Their warmup hours and working hours are read in \(target), the workspace's zone, from the next send. Only the time zone changes, one mailbox at a time; any that changed since this list loaded are skipped.")
                }
            }
            .navigationTitle("Follow the workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Change \(ask.records.count)") { asking = true } }
            }
            .confirmationDialog("Have \(kind.count(ask.records.count)) follow \(target)?", isPresented: $asking, titleVisibility: .visible) {
                Button("Change \(kind.count(ask.records.count))") { confirm() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears each one's own time zone. It can be set again per \(kind.noun) afterwards.")
            }
        }
    }
}

/// Searchable zones for one record, with following the workspace first.
private struct ClockZonePicker: View {
    @Environment(\.dismiss) private var dismiss
    let record: ClockRecord
    let fallback: String
    let zones: [ClockZoneOption]
    let issue: String?
    let choose: (String) -> Void
    @State private var search = ""

    private var filtered: [ClockZoneOption] {
        search.isEmpty ? zones : zones.filter { "\($0.name) \($0.label)".localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let issue { Label("Couldn't load every zone: \(issue)", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
                if search.isEmpty {
                    Section {
                        option("", "Follow workspace (\(fallback))")
                        let device = TimeZone.current.identifier
                        option(device, "This device: \(device)")
                    }
                }
                Section {
                    ForEach(filtered) { option($0.name, $0.label) }
                }
            }
            .searchable(text: $search, prompt: "Search time zones")
            .navigationTitle(record.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func option(_ name: String, _ label: String) -> some View {
        Button {
            choose(name)
            dismiss()
        } label: {
            HStack {
                Text(label).foregroundStyle(WTheme.ink)
                Spacer()
                if name == record.zone { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(name == record.zone ? .isSelected : [])
    }
}

private struct ClockRetry: View {
    let issue: String
    let retry: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            Button("Try again") { Task { await retry() } }.frame(minHeight: 44)
        }
    }
}

private extension ProfileTimeZonesView {
    func retryRow(_ issue: String) -> some View {
        ClockRetry(issue: issue) { await model.load(env) }
    }

    func loadingRow(_ text: String) -> some View {
        HStack(spacing: 10) { ProgressView(); Text(text).foregroundStyle(WTheme.inkSecondary) }
    }
}
