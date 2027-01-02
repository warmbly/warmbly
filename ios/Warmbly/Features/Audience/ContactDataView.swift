import SwiftUI
import UniformTypeIdentifiers

struct ContactDataView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    /// Drafts uploaded from this screen, by the member and workspace that uploaded them.
    @State private var uploads: [ContactImportUploaded] = []
    /// Set when a detail opened from here may have changed an import; the list re-reads on return.
    @State private var stale = false
    /// Live list updates stopped after a stretch without movement or after failed reads.
    @State private var livePaused = false

    private static let query = WorkspaceQuery("contacts/imports")
    /// Five-second list reads stop after this many in a row without any live import moving.
    private static let maxQuietPolls = 36

    private struct LivePoll: Equatable {
        let signature: String
        let active: Bool
        let owner: WorkspaceOwner?
        let access: String
    }

    var body: some View {
        WorkspaceScreen("Contact data", Self.query) { page, load in
            let owner = env.session.workspaceOwner
            let mine = Set(uploads.filter { $0.owner == owner }.map(\.id))
            let groups = ContactImportGroups(page.rows, me: env.session.user?.id, uploadedHere: mine)
            Section {
                if env.session.canAct(.manageContacts) {
                    ContactImportUpload { value in
                        if let owner, !value.recordID.isEmpty {
                            uploads.removeAll { $0.owner != owner || $0.id == value.recordID }
                            uploads.append(.init(id: value.recordID, filename: value.text("filename"), owner: owner))
                        }
                        load.reload()
                    }
                    // Only until the list itself carries the new draft, so it never shows twice or stays after it starts.
                    ForEach(uploads.filter { $0.owner == owner && !groups.contains($0.id) }) { upload in
                        NavigationLink { details(upload.id) } label: {
                            WorkspaceRow(upload.filename.isEmpty ? "Untitled file" : upload.filename, "Just uploaded · not started",
                                         symbol: "pencil.line", value: "Continue")
                        }
                    }
                    NavigationLink("Google Sheets sources") { LeadSourcesView() }
                }
                NavigationLink("Verify addresses") { ContactVerificationView() }
                NavigationLink("Export contacts") { ContactExportView() }
                if ContactResearchAccess.canRun(env.session) {
                    NavigationLink("Research a group") { ContactResearchGroupView() }
                }
            }
            if !groups.mine.isEmpty {
                Section {
                    ForEach(WorkspaceKeyedRow.key(groups.mine)) { item in
                        NavigationLink { details(item.row.recordID) } label: { ContactImportListRow(job: item.row, kind: .myDraft) }
                    }
                } header: {
                    Text("Your unfinished imports")
                } footer: {
                    Text("Nothing in these has been imported yet. A draft is removed 24 hours after its file was uploaded.")
                }
            }
            if !groups.unowned.isEmpty {
                Section {
                    ForEach(WorkspaceKeyedRow.key(groups.unowned)) { item in
                        NavigationLink { details(item.row.recordID) } label: { ContactImportListRow(job: item.row, kind: .unownedDraft) }
                    }
                } header: {
                    Text("Drafts without an uploader")
                } footer: {
                    Text("Warmbly didn't say who uploaded these drafts, so check with your team before continuing one.")
                }
            }
            Section {
                if groups.runs.isEmpty {
                    Text(page.next.isEmpty ? "No imports have started yet." : "No started imports on the pages loaded so far. Load more to look further back.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(WorkspaceKeyedRow.key(groups.runs)) { item in
                        NavigationLink { details(item.row.recordID) } label: {
                            ContactImportListRow(job: item.row, kind: .run, mine: ContactImportGroups.uploaded(item.row, by: env.session.user?.id))
                        }
                    }
                }
            } header: {
                Text("Import history")
            } footer: {
                historyFooter(groups)
            }
            .onAppear {
                guard stale else { return }
                stale = false
                Task { await load.refresh(env.api, Self.query, owner: env.session.workspaceOwner, access: env.session.shellIdentity) }
            }
            .task(id: LivePoll(signature: groups.live, active: scenePhase == .active, owner: owner, access: env.session.shellIdentity)) {
                // Follows queued and running imports while the app is open, until nothing moves for a while.
                livePaused = false
                guard !groups.live.isEmpty, scenePhase == .active, owner != nil else { return }
                var failures = 0
                for _ in 0..<Self.maxQuietPolls {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, scenePhase == .active, env.session.workspaceOwner == owner else { return }
                    await load.refresh(env.api, Self.query, owner: owner, access: env.session.shellIdentity)
                    guard !Task.isCancelled else { return }
                    failures = load.issue == nil ? 0 : failures + 1
                    if failures >= 3 { break }
                }
                livePaused = true
            }
        }
        .onChange(of: env.session.workspaceOwner) { uploads.removeAll(); stale = false; livePaused = false }
        .onChange(of: env.session.user?.id) { uploads.removeAll(); stale = false; livePaused = false }
    }

    private func details(_ id: String) -> some View {
        ContactImportDetails(id: id, changed: { stale = true })
            .onDisappear { stale = true }
    }

    @ViewBuilder
    private func historyFooter(_ groups: ContactImportGroups) -> some View {
        let hidden = [
            groups.othersDrafts > 0 ? "\(groups.othersDrafts.formatted()) teammate draft\(groups.othersDrafts == 1 ? "" : "s") not yet started" : "",
            groups.discarded > 0 ? "\(groups.discarded.formatted()) discarded draft\(groups.discarded == 1 ? "" : "s")" : "",
        ].filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 4) {
            Text("Every member's started imports show here. Open one for its progress, results and failed rows.")
            if !hidden.isEmpty {
                Text("Not listed: \(hidden.joined(separator: " and ")). Only the member who uploaded a draft continues it here.")
            }
            if livePaused, !groups.live.isEmpty {
                Text("Live updates paused. Pull to refresh.").foregroundStyle(WTheme.warning)
            }
        }
    }
}

/// A draft uploaded from Contact data, kept only until the list shows it.
private struct ContactImportUploaded: Identifiable, Equatable {
    let id: String
    let filename: String
    let owner: WorkspaceOwner
}

/// How the dashboard's recent imports sorts a row.
enum ContactImportKind: Equatable {
    case myDraft, otherDraft, unownedDraft, run, discarded
}

/// The loaded import rows split the way the dashboard shows them: your drafts apart from the workspace's runs.
struct ContactImportGroups {
    var mine: [WorkspaceDocument] = []
    var unowned: [WorkspaceDocument] = []
    var runs: [WorkspaceDocument] = []
    var othersDrafts = 0
    var discarded = 0
    private var ids: Set<String> = []

    init(_ rows: [WorkspaceDocument], me: String?, uploadedHere: Set<String> = []) {
        for row in rows {
            ids.insert(row.recordID)
            switch Self.kind(row, me: me, uploadedHere: uploadedHere) {
            case .myDraft: mine.append(row)
            case .unownedDraft: unowned.append(row)
            case .otherDraft: othersDrafts += 1
            case .discarded: discarded += 1
            case .run: runs.append(row)
            }
        }
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    /// The queued and running imports with their progress, so any movement restarts the live reads.
    var live: String {
        runs.filter { ["queued", "running"].contains($0.text("status")) }
            .map { "\($0.recordID):\($0.text("status")):\($0.int("processed"))" }
            .joined(separator: ",")
    }

    static func kind(_ row: WorkspaceDocument, me: String?, uploadedHere: Set<String> = []) -> ContactImportKind {
        let status = row.text("status")
        if status == "draft" {
            let by = row.text("created_by")
            if by.isEmpty { return uploadedHere.contains(row.recordID) ? .myDraft : .unownedDraft }
            return uploaded(row, by: me) ? .myDraft : .otherDraft
        }
        // Cancelled before it ever started: a discarded draft, not an import.
        if status == "cancelled", row.text("started_at").isEmpty, row.int("processed") == 0 { return .discarded }
        return .run
    }

    static func uploaded(_ row: WorkspaceDocument, by user: String?) -> Bool {
        guard let user, !user.isEmpty else { return false }
        return row.text("created_by").lowercased() == user.lowercased()
    }
}

/// One import in the list: what state it is in, its real counts and when.
private struct ContactImportListRow: View {
    let job: WorkspaceDocument
    let kind: ContactImportKind
    var mine = false

    var body: some View {
        let status = job.text("status")
        let total = job.int("total")
        VStack(alignment: .leading, spacing: 6) {
            WorkspaceRow(job.text("filename", "Untitled file"), subtitle,
                         symbol: kind == .myDraft ? "pencil.line" : ContactImportDetails.symbol(status),
                         color: ContactImportDetails.tint(status), value: state)
            if status == "running", total > 0 {
                ProgressView(value: Double(min(max(job.int("processed"), 0), total)), total: Double(total))
                    .accessibilityLabel("\(job.int("processed").formatted()) of \(total.formatted()) rows")
            }
        }
    }

    private var state: String {
        switch job.text("status") {
        case "draft": kind == .myDraft ? "Continue" : "Draft"
        case "queued": "Queued"
        case "running": "Importing"
        case "completed": "Completed"
        case "failed": "Failed"
        case "cancelled": "Cancelled"
        case "": "Unknown"
        case let other: other.workspaceLabel
        }
    }

    private var subtitle: String {
        let status = job.text("status")
        let rows = "\(job.int("total").formatted()) row\(job.int("total") == 1 ? "" : "s")"
        var parts: [String]
        switch status {
        case "draft":
            parts = ["Not started", rows]
            if let when = ContactImportTiming.when(job.text("updated_at")) { parts.append("saved \(when)") }
            return parts.joined(separator: " · ")
        case "queued":
            parts = ["Waiting to start", rows]
        case "running":
            parts = ["\(job.int("processed").formatted()) of \(rows)"]
        case "completed", "failed", "cancelled":
            parts = ["\(job.int("imported").formatted()) new", "\(job.int("updated").formatted()) updated"]
            if job.int("failed") > 0 { parts.append("\(job.int("failed").formatted()) failed") }
        default:
            parts = job.int("total") > 0 ? ["\(job.int("processed").formatted()) of \(rows)"] : []
        }
        if let when = ContactImportTiming.when(job.text("created_at")) { parts.append(when) }
        if mine { parts.append("by you") }
        return parts.joined(separator: " · ")
    }
}

/// Readable times for an import, from the server's own timestamps; nothing is shown for a missing or unreadable one.
enum ContactImportTiming {
    static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        // Go's zero time and other placeholders are not a real moment.
        guard let date, date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    /// "5 minutes ago" within the last week, otherwise the localized date and time.
    static func when(_ raw: String, now: Date = .now) -> String? {
        guard let date = date(raw) else { return nil }
        let age = now.timeIntervalSince(date)
        if age > -60, age < 7 * 86_400 { return date.formatted(.relative(presentation: .named)) }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func stamp(_ raw: String) -> String? {
        date(raw)?.formatted(date: .abbreviated, time: .shortened)
    }

    static func span(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 1 { return "under a second" }
        return Duration.seconds(seconds.rounded(.up))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    /// How long a finished run took, start to finish.
    static func duration(_ job: WorkspaceDocument) -> String? {
        guard let start = date(job.text("started_at")), let end = date(job.text("finished_at")), end >= start else { return nil }
        return span(end.timeIntervalSince(start))
    }

    /// Time a running import has spent, measured on the server's clock up to its last update.
    static func elapsed(_ job: WorkspaceDocument) -> String? {
        guard job.text("status") == "running", let start = date(job.text("started_at")),
              let at = date(job.text("updated_at")), at >= start else { return nil }
        return span(at.timeIntervalSince(start))
    }

    /// The rate so far and the time left at it, as the dashboard estimates; nil when there is not enough to go on.
    static func pace(_ job: WorkspaceDocument) -> (rate: String, left: String)? {
        let processed = job.int("processed"), total = job.int("total")
        guard job.text("status") == "running", processed > 0, total >= processed,
              let start = date(job.text("started_at")), let at = date(job.text("updated_at")) else { return nil }
        let elapsed = at.timeIntervalSince(start)
        guard elapsed > 1 else { return nil }
        let rate = Double(processed) / elapsed
        guard rate.isFinite, rate > 0 else { return nil }
        let perSecond = rate >= 10 ? Int(rate.rounded()).formatted() : rate.formatted(.number.precision(.fractionLength(1)))
        let left = Double(total - processed) / rate
        let leftText: String
        if left < 1 {
            leftText = "Finishing"
        } else if left < 60 {
            leftText = "About \(Int(left.rounded(.up))) s"
        } else {
            leftText = "About \(Int((left / 60).rounded(.up)).formatted()) min"
        }
        return ("\(perSecond) rows/s", leftText)
    }
}
// Internal so a CRM list import can open the draft it created.
struct ContactImportDetails: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let id: String
    /// Told when this screen started, edited, discarded or stopped the import, so the list that opened it re-reads.
    var changed: () -> Void = {}
    /// Consecutive failed reads; automatic updates stop after a few and wait for a manual refresh.
    @State private var misses = 0
    /// Slow reads of an open draft so far, so a start or discard by someone else shows without polling forever.
    @State private var draftReads = 0
    /// The teammate's draft revision this member chose to open anyway, in the workspace they chose it in.
    @State private var takenOver: String?

    private static let maxMisses = 3
    private static let maxDraftReads = 8

    private struct Poll: Equatable {
        let status: String
        let revision: Int
        let active: Bool
        let owner: WorkspaceOwner?
    }

    var body: some View {
        let path = "contacts/imports/\(id)"
        WorkspaceScreen("Contact import", .init(path), record: .root("import", id: id, presence: nil)) { page, load in
            let job = page.root
            let status = job.text("status")
            let moving = ["queued", "running"].contains(status)
            Section {
                WorkspaceRow(job.text("filename", "Contacts file"), Self.statusLine(job), symbol: Self.symbol(status),
                             color: Self.tint(status), value: Self.stateLabel(status))
                if job.int("total") > 0, status != "draft" {
                    ProgressView(value: Double(min(max(job.int("processed"), 0), job.int("total"))), total: Double(job.int("total")))
                        .accessibilityLabel("\(job.int("processed").formatted()) of \(job.int("total").formatted()) rows")
                }
                if moving, misses >= Self.maxMisses {
                    Text("Automatic updates paused after failed reads. Refresh to check again.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                Button("Refresh status", systemImage: "arrow.clockwise") { misses = 0; draftReads = 0; load.reload() }
                    .disabled(load.loading)
            }
            .task(id: Poll(status: status, revision: load.revision, active: scenePhase == .active,
                           owner: env.session.workspaceOwner)) {
                // Follows a moving import every 3 s, and re-reads an open draft a few times in case a teammate starts or discards it.
                let drafting = status == "draft" && draftReads < Self.maxDraftReads
                guard moving || drafting, scenePhase == .active, misses < Self.maxMisses, env.session.workspaceOwner != nil else { return }
                try? await Task.sleep(for: .seconds(moving ? 3 : 15))
                guard !Task.isCancelled, scenePhase == .active else { return }
                if load.issue == nil { misses = 0 } else { misses += 1 }
                guard misses < Self.maxMisses else { return }
                if !moving { draftReads += 1 }
                load.reload()
            }
            timingSection(job)
            if status == "draft" {
                draftSection(job, reload: { load.reload(); changed() })
            } else {
                resultSections(job)
            }
            if env.session.canAct(.manageContacts), ["draft", "queued", "running"].contains(status) {
                Section {
                    WorkspaceButton(status == "draft" ? "Discard draft" : "Cancel import", destructive: true,
                                    confirmation: cancelQuestion(job)) {
                        if status == "draft" {
                            // Only the draft as it was shown: one a teammate since edited or started is never discarded or stopped from here.
                            let read: WorkspaceValue = try await env.api.get(path)
                            let server = read.record
                            guard server.text("status") == "draft", server.text("updated_at") == job.text("updated_at") else {
                                load.reload()
                                changed()
                                throw WorkspaceIssue(server.text("status") == "draft"
                                    ? "Someone changed this draft after you opened it, so it wasn't discarded. Check it and try again."
                                    : "This draft is no longer waiting to start, so nothing was discarded.")
                            }
                        }
                        let answer = try await env.api.change(.post, "\(path)/cancel").record
                        changed()
                        // The import may have finished first; say what actually happened.
                        let now = answer.text("status")
                        if !now.isEmpty, now != "cancelled" {
                            load.reload()
                            throw WorkspaceIssue("This import had already \(now == "completed" ? "finished" : Self.stateLabel(now).lowercased()) before it could be stopped.")
                        }
                        load.reload()
                    }
                }
            }
            if job.int("failed") > 0 {
                ContactImportFailedRows(job: job, path: path)
                    .id("\(id)|\(env.session.workspaceOwner?.orgID ?? "")|\(env.session.user?.id ?? "")|\(env.session.shellIdentity)")
            }
        }
        .onChange(of: env.session.workspaceOwner) { misses = 0; draftReads = 0; takenOver = nil }
        .onChange(of: env.session.user?.id) { takenOver = nil }
    }

    private enum Uploader { case you, teammate, unknown }

    private func uploader(_ job: WorkspaceDocument) -> Uploader {
        if job.text("created_by").isEmpty { return .unknown }
        return ContactImportGroups.uploaded(job, by: env.session.user?.id) ? .you : .teammate
    }

    private func cancelQuestion(_ job: WorkspaceDocument) -> String {
        guard job.text("status") == "draft" else {
            return "Stop this import? Contacts already imported stay in your workspace."
        }
        return uploader(job) == .teammate
            ? "Another member uploaded this draft and may still be working on it. Discard it anyway? Nothing has been imported from it."
            : "Discard this draft? Nothing has been imported from it."
    }

    /// Identifies the exact draft revision opened anyway, so a later change by its uploader asks again.
    private func takeOverKey(_ job: WorkspaceDocument) -> String {
        "\(env.session.workspaceOwner?.orgID ?? "")|\(job.recordID)|\(job.text("updated_at"))"
    }

    @ViewBuilder
    private func timingSection(_ job: WorkspaceDocument) -> some View {
        let status = job.text("status")
        let pace = ContactImportTiming.pace(job)
        Section {
            switch uploader(job) {
            case .you: LabeledContent("Uploaded by", value: "You")
            case .teammate: LabeledContent("Uploaded by", value: "Another member")
            case .unknown: EmptyView()
            }
            if let at = ContactImportTiming.stamp(job.text("created_at")) { LabeledContent("Uploaded", value: at) }
            if status == "draft", let at = ContactImportTiming.stamp(job.text("updated_at")) { LabeledContent("Last saved", value: at) }
            if let at = ContactImportTiming.stamp(job.text("started_at")) { LabeledContent("Started", value: at) }
            if let at = ContactImportTiming.stamp(job.text("finished_at")) { LabeledContent("Finished", value: at) }
            if ["completed", "failed", "cancelled"].contains(status), let took = ContactImportTiming.duration(job) {
                LabeledContent("Took", value: took)
            }
            if let elapsed = ContactImportTiming.elapsed(job) { LabeledContent("Running for", value: elapsed) }
            if let pace {
                LabeledContent("Rate", value: pace.rate)
                LabeledContent("Time left", value: pace.left)
            }
        } header: {
            Text("Timeline")
        } footer: {
            if status == "running", let at = ContactImportTiming.stamp(job.text("updated_at")) {
                Text(pace == nil
                     ? "As of Warmbly's last update at \(at)."
                     : "As of Warmbly's last update at \(at). The time left assumes the import keeps its pace so far.")
            }
        }
    }

    @ViewBuilder
    private func draftSection(_ job: WorkspaceDocument, reload: @escaping () -> Void) -> some View {
        let owner = uploader(job)
        Section {
            Text("A draft: nothing has been imported. Map the columns, review the file and start it when ready; it's kept for 24 hours.")
                .font(.footnote).foregroundStyle(.secondary)
            if env.session.canAct(.manageContacts) {
                if job["preview"] == nil {
                    Text("This draft has no preview to map. Upload the file again.").foregroundStyle(WTheme.warning)
                } else if owner == .teammate, takenOver != takeOverKey(job) {
                    Label("Another member uploaded this draft. Their column choices and settings are theirs to finish.",
                          systemImage: "person.2.fill")
                        .foregroundStyle(WTheme.warning)
                    WorkspaceButton("Open their draft anyway", symbol: "pencil.line",
                                    confirmation: "Changes you make save over theirs, and starting it imports with your choices. Open it only if you agreed this with them.") {
                        takenOver = takeOverKey(job)
                    }
                } else {
                    if owner == .unknown {
                        Text("Warmbly didn't say who uploaded this draft. If a teammate did, check with them before changing or starting it.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    NavigationLink("Map columns and review") { ContactImportEditor(job: job, saved: reload) }
                }
            } else {
                Text("Your role can view this draft but not change or start it.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func resultSections(_ job: WorkspaceDocument) -> some View {
        Section("Rows") {
            LabeledContent("Processed", value: "\(job.int("processed").formatted()) of \(job.int("total").formatted())")
            LabeledContent("Imported", value: job.int("imported").formatted())
            LabeledContent("Updated", value: job.int("updated").formatted())
            LabeledContent("Skipped", value: job.int("skipped").formatted())
            LabeledContent("Failed", value: job.int("failed").formatted())
        }
        if !job.text("error").isEmpty || job["segments_pinned"] == .bool(false) || !job.strings("notes").isEmpty {
            Section("Notes") {
                if !job.text("error").isEmpty {
                    Label(job.text("error"), systemImage: "xmark.octagon").foregroundStyle(WTheme.negative)
                }
                if job["segments_pinned"] == .bool(false) {
                    Label("Some contacts couldn't be added to the chosen segments. The reason is below.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
                ForEach(Array(job.strings("notes").enumerated()), id: \.offset) { _, note in Text(note).font(.footnote) }
            }
        }
        if let q = ContactImportAnalysisReport.quality(job["quality"]) {
            Section("Address quality") {
                if !q.summary.isEmpty {
                    Label(q.summary, systemImage: q.flagged ? "exclamationmark.triangle.fill" : "checkmark.seal")
                        .foregroundStyle(q.flagged ? WTheme.warning : WTheme.ink)
                }
                LabeledContent("Malformed", value: q.malformed.formatted())
                LabeledContent("Disposable", value: q.disposable.formatted())
                LabeledContent("Shared inboxes", value: q.role.formatted())
            }
        }
        let options = job.object("options")
        if !options.isEmpty {
            Section("Settings used") {
                LabeledContent("Existing contacts", value: ContactImportDedup.label(options.text("dedup", "skip")))
                LabeledContent("New contacts", value: options.flag("subscribed_default", true) ? "Subscribed" : "Unsubscribed")
                LabeledContent("Labels", value: options.strings("category_ids").count.formatted())
                LabeledContent("Segments", value: options.strings("segment_ids").count.formatted())
                LabeledContent("Campaigns", value: options.strings("campaign_ids").count.formatted())
                if !options.strings("campaign_ids").isEmpty {
                    LabeledContent("Skip active elsewhere", value: options.flag("skip_active_in_other_campaigns") ? "Yes" : "No")
                }
            }
        }
    }

    private static func statusLine(_ job: WorkspaceDocument) -> String {
        switch job.text("status") {
        case "draft": "\(job.int("total").formatted()) rows · not started"
        case "queued": "Waiting to start"
        case "running": "\(job.int("processed").formatted()) of \(job.int("total").formatted()) rows"
        case "completed": "\(job.int("imported").formatted()) imported · \(job.int("updated").formatted()) updated"
        case "failed": "Stopped with an error"
        case "cancelled":
            job.text("started_at").isEmpty && job.int("processed") == 0
                ? "Discarded before it started"
                : "Stopped at \(job.int("processed").formatted()) of \(job.int("total").formatted()); rows already written stay"
        default:
            job.int("total") > 0 ? "\(job.int("processed").formatted()) of \(job.int("total").formatted()) rows" : "Status not recognised"
        }
    }

    static func stateLabel(_ status: String) -> String {
        switch status {
        case "draft": "Not started"
        case "queued": "Queued"
        case "running": "Importing"
        case "completed": "Completed"
        case "failed": "Failed"
        case "cancelled": "Cancelled"
        case "": "Unknown"
        default: status.workspaceLabel
        }
    }

    static func symbol(_ status: String) -> String {
        switch status {
        case "completed": "checkmark.circle"
        case "failed": "xmark.octagon"
        case "cancelled": "stop.circle"
        case "queued", "running": "arrow.triangle.2.circlepath"
        default: "doc.text"
        }
    }

    static func tint(_ status: String) -> Color {
        switch status {
        case "completed": WTheme.positive
        case "failed": WTheme.negative
        case "cancelled": WTheme.warning
        default: WTheme.accentDeep
        }
    }
}

/// The failed rows the import carries, filtered on this device only; the download always has every one.
private struct ContactImportFailedRows: View {
    @Environment(AppEnvironment.self) private var env
    let job: WorkspaceDocument
    let path: String
    @State private var search = ""

    private func matches(_ row: WorkspaceDocument, _ term: String) -> Bool {
        if let line = Int(term), row.int("line") == line { return true }
        return row.text("email").localizedCaseInsensitiveContains(term) || row.text("reason").localizedCaseInsensitiveContains(term)
    }

    var body: some View {
        let rows = job.rows("failures")
        let failed = job.int("failed")
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = term.isEmpty ? rows : rows.filter { matches($0, term) }
        Section {
            if env.session.can(.viewContacts) {
                WorkspaceExport(title: "Download all failed rows", path: "\(path)/failed.csv", filename: "failed-contacts.csv")
            }
            if rows.count > 1 {
                HStack {
                    TextField("Filter by line, email or reason", text: $search)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !search.isEmpty {
                        Button("Clear filter", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .frame(minHeight: 44)
            }
            if rows.isEmpty {
                Text("Download the file for details.").foregroundStyle(.secondary)
            } else if shown.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No failed rows shown here match.").foregroundStyle(.secondary)
                    Button("Clear filter") { search = "" }.buttonStyle(.borderless).frame(minHeight: 44)
                }
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                let line = row.int("line")
                let email = row.text("email")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: email.isEmpty ? "Line \(line)" : ContactImportColumns.safe(email))
                        .font(.body.weight(.medium)).lineLimit(2)
                    Text(email.isEmpty ? row.text("reason") : "Line \(line) · \(row.text("reason"))")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Failed rows (\(failed.formatted()))")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !term.isEmpty, !rows.isEmpty {
                    Text("\(shown.count.formatted()) of the \(rows.count.formatted()) rows shown here match.")
                }
                if rows.count < failed {
                    Text("This list has the first \(rows.count.formatted()) of \(failed.formatted()) failed rows. The filter only searches these. The download has every one, unfiltered, ready to fix and import again.")
                } else if !rows.isEmpty {
                    Text("The download has every failed row, unfiltered, ready to fix and import again.")
                }
            }
        }
    }
}

/// Uploads a contacts file as the same background import draft the dashboard's wizard makes, streamed from disk with progress and cancel.
private struct ContactImportUpload: View {
    @Environment(AppEnvironment.self) private var env
    let uploaded: (WorkspaceDocument) -> Void

    /// The server reads at most 50 MB per request; the form fields need a little of it.
    private static let maxBytes = 50 * 1024 * 1024 - 64 * 1024
    private static let types: [UTType] = [
        .commaSeparatedText, .tabSeparatedText, .plainText,
        UTType(filenameExtension: "xlsx") ?? .spreadsheet,
    ]

    /// One file version's upload: every attempt reuses the key and bytes (an edited file hashes differently), so a retry within the key's lifetime gets the first answer.
    private struct Intent {
        let owner: WorkspaceOwner
        let url: URL
        let size: Int
        let modified: Date?
        // The server it was chosen against; a retry never goes to another.
        let server = APIClient.originKey()
        // The sign-in its first attempt went out under, fixed then.
        var identity: Int?
        let key = UUID().uuidString
        let boundary = UUID()
        /// When the first attempt went out; `SendAttempt.keyIsLive` decides whether the key still answers.
        var first: Date?
        /// Some attempt may have made a draft.
        var mayHaveRun = false
        /// Sending it again can't tell how it ended (unknown outcome, lapsed key or a new sign-in).
        var unanswerable = false

        func matches(_ owner: WorkspaceOwner, size: Int, modified: Date?) -> Bool {
            self.owner == owner && self.size == size && self.modified == modified
        }

        var live: Bool { first.map { SendAttempt.keyIsLive(since: $0) } ?? true }
        /// The same request may go out again now.
        var resendable: Bool { !unanswerable && live }
        /// Only the import history, then a deliberately chosen new upload, settles it.
        var needsReview: Bool { mayHaveRun && !resendable }
    }

    @State private var choosing = false
    @State private var progress: Double?
    @State private var task: Task<Void, Never>?
    @State private var failure: String?
    /// The upload kept across retries; one that may have made a draft is kept until it is settled.
    @State private var intent: Intent?
    @State private var retryable = false
    /// A file chosen while an earlier upload may have made a draft; only a confirmed new upload sends it.
    @State private var changedFile: URL?
    @State private var reviewReason = ""
    /// Bumped per upload, so a late progress report from an earlier one changes nothing.
    @State private var generation = 0

    var body: some View {
        Group {
            if let progress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(progress >= 1 ? "Reading the file…" : "Uploading…")
                        Spacer()
                        Button("Cancel", role: .cancel) { cancel() }
                            .buttonStyle(.borderless)
                    }
                    ProgressView(value: min(progress, 1))
                        .accessibilityLabel("Upload progress")
                }
                .padding(.vertical, 4)
            } else {
                Button("Import a file", systemImage: "square.and.arrow.up") { choosing = true }
                if let pending = currentIntent, pending.mayHaveRun {
                    Text(pending.resendable
                        ? "An earlier upload of \(pending.url.lastPathComponent) didn't confirm. Choosing the same unchanged file asks Warmbly for that upload's answer."
                        : "An earlier upload of \(pending.url.lastPathComponent) may have made a draft. Check the imports below before uploading again.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: Self.types) { result in
            switch result {
            case let .success(url): choose(url)
            case let .failure(error): failure = error.localizedDescription
            }
        }
        .alert("Couldn't upload the file", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            if retryable, let intent, intent.resendable {
                Button("Try again") { send(intent) }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .confirmationDialog("An earlier upload may have arrived", isPresented: Binding(get: { changedFile != nil }, set: { if !$0 { changedFile = nil } }),
                            titleVisibility: .visible, presenting: changedFile) { url in
            Button("Upload as a new import") { intent = nil; choose(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(reviewReason + " Check the imports below first, so the same contacts aren't imported twice.")
        }
        // The upload keeps going when the row scrolls away; only a change of workspace or account stops it.
        .onChange(of: env.session.workspaceOwner) {
            cancel()
            // One that may have made a draft stays with its workspace, so returning still asks to check first.
            if intent?.mayHaveRun != true { intent = nil }
            retryable = false
            changedFile = nil
        }
        .onChange(of: env.session.user?.id) { cancel(); intent = nil; retryable = false; changedFile = nil }
    }

    /// The kept upload when it belongs to the open workspace and server.
    private var currentIntent: Intent? {
        guard let intent, intent.owner == env.session.workspaceOwner, intent.server == APIClient.originKey() else { return nil }
        return intent
    }

    private func cancel() {
        task?.cancel()
        task = nil
        generation += 1
        progress = nil
    }

    /// A picked file: the same version of the file the last attempt sent reuses that intent while its key is live.
    private func choose(_ url: URL) {
        guard task == nil, let owner = env.session.workspaceOwner else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info: URLResourceValues
        do {
            info = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            failure = error.localizedDescription
            return
        }
        guard let size = info.fileSize, size > 0 else { retryable = false; failure = "That file is empty."; return }
        guard size <= Self.maxBytes else {
            retryable = false
            failure = "Choose a file up to 50 MB, or split the list into smaller files."
            return
        }
        // An intent from another server is never resent; its uncertainty belongs to that server.
        if intent?.server != APIClient.originKey() { intent = nil }
        if let pending = currentIntent {
            let same = pending.url == url && pending.matches(owner, size: size, modified: info.contentModificationDate)
            if same, pending.resendable {
                send(pending)
                return
            }
            if pending.mayHaveRun {
                reviewReason = !same
                    ? (pending.url == url ? "This file changed since an earlier upload of it that didn't confirm."
                                          : "An earlier upload of \(pending.url.lastPathComponent) didn't confirm.")
                    : (pending.live ? "Warmbly couldn't tell whether the earlier upload of this file arrived."
                                    : "The earlier upload of this file was too long ago for Warmbly to ask how it ended.")
                changedFile = url
                return
            }
        }
        send(Intent(owner: owner, url: url, size: size, modified: info.contentModificationDate))
    }

    private func send(_ attempt: Intent) {
        guard task == nil else { return }
        guard env.session.workspaceOwner == attempt.owner else {
            retryable = false
            failure = "The workspace changed, so nothing was uploaded. Choose the file again."
            return
        }
        // Checked at the tap: a lapsed or unanswerable key is never resent.
        if attempt.mayHaveRun, !attempt.resendable {
            var settled = attempt
            settled.unanswerable = true
            intent = settled
            retryable = false
            failure = "Warmbly can no longer ask how the earlier upload ended, and it may have made a draft. Check the imports below; to upload anyway, choose the file again and confirm a new import."
            return
        }
        let url = attempt.url
        generation += 1
        let run = generation
        intent = attempt
        retryable = false
        progress = 0
        task = Task {
            var attempt = attempt
            let current = await env.api.identity
            guard attempt.server == APIClient.originKey(), attempt.identity == nil || attempt.identity == current else {
                if run == generation { progress = nil; task = nil }
                if attempt.mayHaveRun {
                    // Its key belongs to the earlier sign-in; the uncertainty stays until the history is checked.
                    attempt.unanswerable = true
                    intent = attempt
                    failure = "You signed in again or the server changed, so nothing was uploaded now. An earlier upload of this file may have made a draft; check the imports below before uploading it again."
                } else {
                    intent = nil
                    failure = "You signed in again or the server changed, so nothing was uploaded. Choose the file again."
                }
                retryable = false
                return
            }
            let before = attempt.mayHaveRun
            attempt.identity = current
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
                if run == generation {
                    progress = nil
                    task = nil
                }
            }
            do {
                let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .contentModificationDateKey])
                // Edited since it was chosen: these bytes are not what the key was first sent with.
                guard info.fileSize == attempt.size, info.contentModificationDate == attempt.modified else {
                    if run == generation { intent = attempt }
                    reviewReason = "This file changed since it was chosen."
                    changedFile = url
                    return
                }
                // Checked again right before it goes out, a retry included.
                if let first = attempt.first, !SendAttempt.keyIsLive(since: first) {
                    attempt.unanswerable = true
                    if run == generation { intent = attempt }
                    retryable = false
                    failure = "This upload is too old to resend under its key. Check the imports below, then choose the file again for a new import."
                    return
                }
                let file = APIClient.UploadFileURL(
                    field: "file",
                    filename: Multipart.safeFilename(url.lastPathComponent, fallback: "contacts.csv"),
                    mimeType: info.contentType?.preferredMIMEType ?? "text/csv",
                    url: url
                )
                if attempt.first == nil { attempt.first = Date() }
                // From here a draft may be made, also when the answer is lost or the upload is cancelled.
                attempt.mayHaveRun = true
                if run == generation { intent = attempt }
                let bound = attempt
                let answer: WorkspaceValue = try await WorkspaceContext.$identity.withValue(bound.identity) {
                    try await WorkspaceContext.$owner.withValue(bound.owner) {
                        try await env.api.uploadMultipartFile(
                            "contacts/imports", fields: [:], file: file, idempotencyKey: bound.key, boundaryID: bound.boundary,
                            progress: { value in Task { @MainActor in if run == generation { progress = value } } }
                        )
                    }
                }
                guard run == generation, env.session.workspaceOwner == attempt.owner else { return }
                let draft = answer.record
                guard !draft.recordID.isEmpty else {
                    attempt.unanswerable = true
                    intent = attempt
                    failure = "Warmbly answered but didn't return the import, so a draft may have been made. Check the imports below before uploading again."
                    NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
                    return
                }
                intent = nil
                uploaded(draft)
            } catch is CancellationError {
                return
            } catch {
                guard run == generation else { return }
                record(error, attempt: attempt, before: before)
            }
        }
    }

    /// Reads a failed attempt the way `SendAttempt.classify` and the server's key handling do.
    private func record(_ error: Error, attempt: Intent, before: Bool) {
        var attempt = attempt
        if error is WorkspaceIssue {
            attempt.mayHaveRun = before
            intent = attempt
            retryable = false
            failure = error.localizedDescription
            return
        }
        switch SendAttempt.classify(error) {
        case .notSent:
            if !Self.answersForKey(error) {
                // Refused before the key was read: nothing ran now, and an earlier uncertainty stays.
                attempt.mayHaveRun = before
                intent = attempt
                retryable = attempt.resendable
                failure = error.localizedDescription + (before ? " An earlier upload of this file may still have made a draft." : "")
                return
            }
            intent = nil
            retryable = false
            failure = error.localizedDescription
        case .retrySafe:
            intent = attempt
            retryable = attempt.resendable
            failure = "Warmbly didn't hear back, so this file may already have arrived. Try again to send the same unchanged upload and get that answer."
        case .processing:
            intent = attempt
            retryable = attempt.resendable
            failure = "Warmbly is still reading the earlier upload of this file. Wait a moment, then Try again to see how it ended."
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        case .unknown:
            attempt.unanswerable = true
            intent = attempt
            retryable = false
            failure = "Warmbly can't tell whether this upload made a draft. Check the imports below; to upload anyway, choose the file again and confirm a new import."
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        }
    }

    /// Sign-in, role and rate refusals free the key without running anything (middleware `classifyOutcome`).
    private static func answersForKey(_ error: Error) -> Bool {
        guard let api = error as? APIError, case let .server(status, _) = api else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }
}
