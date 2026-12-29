import SwiftUI

/// The exact choices an analysis was asked for; any difference voids its answer.
struct ContactImportReviewKey: Equatable {
    let importID: String
    let owner: WorkspaceOwner?
    let identity: Int
    let server: String
    /// The canonical `has_header` + `mapping` body sent.
    let body: String

    static func body(_ data: WorkspaceDocument) -> WorkspaceDocument {
        let mapping = data.rows("mapping").map(ContactImportMappingRules.clean).sorted { $0.int("index") < $1.int("index") }
        return ["has_header": .bool(data.flag("has_header")), "mapping": .records(mapping)]
    }

    static func canonical(_ document: WorkspaceDocument) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(document)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

/// `models.ContactImportAnalysis`, read once.
struct ContactImportAnalysisReport: Equatable {
    struct Sample: Equatable, Identifiable {
        let id: Int
        let line: Int
        let email: String
        let reason: String
    }

    struct Quality: Equatable {
        let malformed: Int
        let disposable: Int
        let role: Int
        let badShare: Double
        let flagged: Bool
        let summary: String
    }

    let rows: Int
    let new: Int
    let existing: Int
    let duplicatesInFile: Int
    let invalid: Int
    let conflicts: Int
    let samples: [Sample]
    let quality: Quality?
    let problem: String

    init(_ doc: WorkspaceDocument) {
        rows = doc.int("rows")
        new = doc.int("new")
        existing = doc.int("existing")
        duplicatesInFile = doc.int("duplicates_in_file")
        invalid = doc.int("invalid")
        conflicts = doc.int("conflicts")
        samples = doc.rows("invalid_samples").enumerated().map {
            Sample(id: $0, line: $1.int("line"), email: ContactImportColumns.safe($1.text("email")), reason: $1.text("reason"))
        }
        quality = Self.quality(doc["quality"])
        problem = doc.text("problem").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func quality(_ value: WorkspaceValue?) -> Quality? {
        guard let q = value?.record, !q.isEmpty else { return nil }
        return Quality(malformed: q.int("malformed"), disposable: q.int("disposable"), role: q.int("role"),
                       badShare: Double(q.text("bad_share_pct")) ?? 0, flagged: q.flag("flagged"), summary: q.text("summary"))
    }

    /// Rows the server reads but can't import; samples cover at most 25 of them.
    var unusable: Int { invalid + conflicts }
}

/// One analysis at a time, kept only while the choices it answered are the ones on screen.
@MainActor @Observable
final class ContactImportReviewModel {
    enum Phase {
        case idle
        case running(ContactImportReviewKey)
        case ready(ContactImportReviewKey, ContactImportAnalysisReport, Date)
        case failed(ContactImportReviewKey, String)
    }

    private(set) var phase = Phase.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var run = 0

    /// The answer for exactly these choices, however long ago it was read; the dashboard keeps it the same way.
    func report(for key: ContactImportReviewKey?) -> ContactImportAnalysisReport? {
        guard let key, case let .ready(k, report, _) = phase, k == key else { return nil }
        return report
    }

    /// When the answer for these choices was read.
    func reviewedAt(_ key: ContactImportReviewKey?) -> Date? {
        guard let key, case let .ready(k, _, at) = phase, k == key else { return nil }
        return at
    }

    func running(_ key: ContactImportReviewKey?) -> Bool {
        if case let .running(k) = phase { return k == key }
        return false
    }

    func failure(_ key: ContactImportReviewKey?) -> String? {
        if case let .failed(k, message) = phase, k == key { return message }
        return nil
    }

    /// An earlier answer for other choices, kept visible only as context.
    var outdated: Bool {
        if case .ready = phase { return true }
        return false
    }

    func invalidate() {
        task?.cancel()
        task = nil
        run += 1
        phase = .idle
    }

    func analyze(_ api: APIClient, key: ContactImportReviewKey, body: WorkspaceDocument) {
        if running(key) { return }
        task?.cancel()
        run += 1
        let mine = run
        phase = .running(key)
        task = Task {
            do {
                let value: WorkspaceValue = try await WorkspaceContext.$identity.withValue(key.identity) {
                    try await WorkspaceContext.$owner.withValue(key.owner) {
                        try await api.change(.post, "contacts/imports/\(key.importID)/analyze", body)
                    }
                }
                guard mine == run, !Task.isCancelled else { return }
                let doc = value.record
                guard doc["rows"] != nil else {
                    phase = .failed(key, "Warmbly answered without a review. Try again.")
                    return
                }
                phase = .ready(key, ContactImportAnalysisReport(doc), .now)
            } catch is CancellationError {
                return
            } catch {
                guard mine == run, !Task.isCancelled else { return }
                phase = .failed(key, Self.describe(error))
            }
            if mine == run { task = nil }
        }
    }

    static func describe(_ error: Error) -> String {
        if let api = error as? APIError {
            switch api {
            case .network: return "Couldn't reach Warmbly. Reading a large file can take up to two minutes; try again."
            case .server(409, _): return "This import has already started or was cancelled, so it can't be reviewed again."
            default: break
            }
        }
        return error.localizedDescription
    }
}

/// What the import would do, as the server read it over the whole file.
struct ContactImportAnalysisSections: View {
    let report: ContactImportAnalysisReport
    let dedup: String
    var reviewedAt: Date?

    var body: some View {
        Section {
            stat("Rows in the file", report.rows, symbol: "tablecells")
            stat("New contacts", report.new, symbol: "person.badge.plus", tint: WTheme.positive)
            stat("Already in your contacts", report.existing, symbol: "person.2", detail: existingLine)
            stat("Repeated in the file", report.duplicatesInFile, symbol: "doc.on.doc",
                 detail: report.duplicatesInFile > 0 ? "Merged into the first row with the same address." : nil)
            stat("Can't be imported", report.invalid, symbol: "xmark.circle", tint: report.invalid > 0 ? WTheme.negative : nil,
                 detail: report.invalid > 0 ? "No usable address, or a value that can't be read." : nil)
            stat("Held in another workspace", report.conflicts, symbol: "lock", tint: report.conflicts > 0 ? WTheme.warning : nil,
                 detail: report.conflicts > 0 ? "You already have these addresses as contacts in another workspace, so they can't be added here." : nil)
        } header: {
            Text("Review")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let reviewedAt {
                    Text("Read over the whole file at \(reviewedAt.formatted(date: Calendar.current.isDateInToday(reviewedAt) ? .omitted : .abbreviated, time: .shortened)). Nothing has been imported.")
                } else {
                    Text("Read over the whole file. Nothing has been imported.")
                }
                Text("New and existing counts can change as contacts are added or removed in this workspace. Review again any time.")
            }
        }
        if !report.problem.isEmpty {
            Section {
                Label(report.problem, systemImage: "hand.raised.fill").foregroundStyle(WTheme.negative)
            } header: {
                Text("Can't start yet")
            } footer: {
                Text("Fix this, then review again. You can still save the draft.")
            }
        }
        if let q = report.quality {
            Section {
                if !q.summary.isEmpty {
                    Label(q.summary, systemImage: q.flagged ? "exclamationmark.triangle.fill" : "checkmark.seal")
                        .foregroundStyle(q.flagged ? WTheme.warning : WTheme.ink)
                }
                LabeledContent("Malformed", value: q.malformed.formatted())
                LabeledContent("Disposable", value: q.disposable.formatted())
                LabeledContent("Shared inboxes (info@, sales@)", value: q.role.formatted())
                LabeledContent("Likely bad", value: (q.badShare / 100).formatted(.percent.precision(.fractionLength(0...1))))
            } header: {
                Text("Address quality")
            } footer: {
                Text(q.flagged
                     ? "Advisory: the import still runs, but campaigns refuse to launch to a list this risky until it's cleaned or verified."
                     : "Advisory only. Shared inboxes are reported, not counted as bad.")
            }
        }
        if !report.samples.isEmpty {
            Section {
                ForEach(report.samples) { sample in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: sample.email.isEmpty ? "Line \(sample.line)" : "Line \(sample.line) · \(sample.email)")
                            .font(.subheadline).lineLimit(1)
                        Text(sample.reason).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Rows that won't import")
            } footer: {
                if report.unusable > report.samples.count {
                    Text("Showing the first \(report.samples.count) of \(report.unusable.formatted()). The full list is downloadable once the import finishes.")
                }
            }
        }
    }

    private var existingLine: String? {
        guard report.existing > 0 else { return nil }
        switch dedup {
        case "update": return "Their details are filled in from the file. Blank cells never erase anything."
        case "create_duplicate": return "One address is one contact per workspace, so these are updated instead."
        default: return "Left as they are, but still added to the labels, segments and campaigns you pick."
        }
    }

    private func stat(_ title: String, _ value: Int, symbol: String, tint: Color? = nil, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(tint ?? WTheme.accentDeep).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Text(value.formatted()).font(.body.monospacedDigit()).foregroundStyle(tint ?? WTheme.ink)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A draft's settings as the server stores them, so a re-encoding or a default is never mistaken for an edit.
enum ContactImportDraft {
    static let changedCode = "contact_import_draft_changed"

    static func body(_ d: WorkspaceDocument) -> String {
        let mapping = d.rows("mapping").map(ContactImportMappingRules.clean).sorted { $0.int("index") < $1.int("index") }
        return ContactImportReviewKey.canonical([
            "mapping": .records(mapping),
            "has_header": .bool(d.flag("has_header")),
            "dedup": .string(d.text("dedup", "skip")),
            "subscribed_default": .bool(d.flag("subscribed_default", true)),
            "category_ids": .strings(d.strings("category_ids")),
            "campaign_ids": .strings(d.strings("campaign_ids")),
            "segment_ids": .strings(d.strings("segment_ids")),
            "skip_active_in_other_campaigns": .bool(d.flag("skip_active_in_other_campaigns")),
        ])
    }

    /// What the editor shows for a draft: its saved settings as saved, empties included, else the file's suggestion.
    static func initial(_ job: WorkspaceDocument) -> WorkspaceDocument {
        let preview = job.object("preview")
        let detected = preview.flag("has_header", job.flag("has_header"))
        guard case .object(var data) = job["options"] else {
            return [
                "mapping": preview["suggested_mapping"] ?? .array([]),
                "has_header": .bool(detected),
                "dedup": .string("skip"),
                "subscribed_default": .bool(true),
                "skip_active_in_other_campaigns": .bool(true),
            ]
        }
        // Both mirror what the server reads when these are unset.
        if data["subscribed_default"] == nil || data["subscribed_default"] == .null { data["subscribed_default"] = .bool(true) }
        if data["has_header"] == nil { data["has_header"] = .bool(detected) }
        if data["mapping"] == nil || data["mapping"] == .null { data["mapping"] = .array([]) }
        return data
    }

    /// The exact bytes a guarded write sends; a retry resends these, never a new encoding.
    static func encode(_ options: WorkspaceDocument, revision: String) -> Data? {
        var out = options
        out["expected_updated_at"] = revision.isEmpty ? nil : .string(revision)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(out)
    }

    /// `models.ContactImportStatus`; an answer naming anything else is not read as a state.
    static let statuses: Set<String> = ["draft", "queued", "running", "completed", "failed", "cancelled"]

    struct Unreadable: LocalizedError {
        var errorDescription: String? { "Warmbly's answer about this import couldn't be read." }
    }

    /// Whether an answer is this import, in a status this build knows. Options are not required: a fresh draft has none.
    static func readable(_ server: WorkspaceDocument, id: String) -> Bool {
        !id.isEmpty && server.recordID.caseInsensitiveCompare(id) == .orderedSame && statuses.contains(server.text("status"))
    }

    static func checked(_ server: WorkspaceDocument, id: String) throws -> WorkspaceDocument {
        guard readable(server, id: id) else { throw Unreadable() }
        return server
    }

    /// The settings a started import runs, or nil when they are missing or malformed; nil never matches anything.
    static func startedBody(_ server: WorkspaceDocument) -> String? {
        guard case let .object(options) = server["options"], case let .array(mapping) = options["mapping"], !mapping.isEmpty,
              mapping.allSatisfy({ if case .object = $0 { true } else { false } }) else { return nil }
        return body(options)
    }

    /// Whether a started import runs exactly `body`.
    static func runs(_ server: WorkspaceDocument, body: String) -> Bool { startedBody(server) == body }

    /// Why a read draft is not the one a write expected, or nil when it still is.
    static func divergence(_ server: WorkspaceDocument, expected: String) -> ContactImportDraftConflict? {
        if server.text("status") != "draft" { return .moved(server) }
        if !expected.isEmpty, server.text("updated_at") != expected { return .changed(server) }
        return nil
    }
}

enum ContactImportDraftConflict: Equatable, Sendable {
    /// Still a draft, at a revision this screen didn't write.
    case changed(WorkspaceDocument)
    /// Started, finished or cancelled.
    case moved(WorkspaceDocument)
    /// No longer in this workspace: expired or removed.
    case gone
}

/// Autosave for one draft: debounced, one write at a time, each guarded by the revision this screen owns.
@MainActor @Observable
final class ContactImportDraftSaver {
    enum Status: Equatable {
        case clean, waiting, saving, unsaved
        case failed(String)
    }

    /// Requests for one member, workspace and sign-in.
    struct Link: Equatable {
        let api: APIClient
        let path: String
        let owner: WorkspaceOwner
        let identity: Int

        static func == (a: Link, b: Link) -> Bool {
            a.api === b.api && a.path == b.path && a.owner == b.owner && a.identity == b.identity
        }

        func scoped<T: Sendable>(isolation: isolated (any Actor)? = #isolation,
                                 _ operation: () async throws -> T) async throws -> T {
            try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
            }
        }

        var importID: String { path.split(separator: "/").last.map(String.init) ?? "" }

        /// This import as Warmbly holds it; any other record or an unknown status is refused, never interpreted.
        func read() async throws -> WorkspaceDocument {
            let value: WorkspaceValue = try await api.get(path)
            return try ContactImportDraft.checked(value.record, id: importID)
        }
    }

    private enum Outcome: Sendable {
        case saved(String)
        case conflict(ContactImportDraftConflict)
        case failed(String)
    }

    var data: WorkspaceDocument {
        didSet { if !quiet { settle() } }
    }
    private(set) var status = Status.clean
    /// The revision this screen owns: the one it opened, or the one its own write produced.
    private(set) var base: String
    /// What the server holds as this screen last confirmed it.
    private(set) var savedBody: String
    private(set) var savedAt: Date?
    /// Whether the server holds settings for this draft yet.
    private(set) var stored: Bool
    private(set) var conflict: ContactImportDraftConflict?
    private(set) var resolving = false
    /// Role, workspace and sign-in allow writing here.
    var writable = false {
        didSet { if writable != oldValue { settle() } }
    }
    /// A start confirmation is open; nothing is written under it.
    var held = false {
        didSet { if !held, oldValue { settle() } }
    }

    @ObservationIgnored private var quiet = false
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    /// Bumped whenever answers already in flight stop counting.
    @ObservationIgnored private var epoch = 0

    static let delay: Duration = .milliseconds(800)

    init(job: WorkspaceDocument) {
        let data = ContactImportDraft.initial(job)
        self.data = data
        base = job.text("updated_at")
        savedBody = ContactImportDraft.body(data)
        stored = job["options"]?.record.isEmpty == false
        savedAt = nil
    }

    var dirty: Bool { ContactImportDraft.body(data) != savedBody }
    var saving: Bool { status == .saving }

    func bind(_ next: Link?) {
        guard next != link else { return }
        drop()
        link = next
        settle()
    }

    /// Stops pending and running writes from changing this screen; a write already sent may still land.
    func drop() {
        epoch += 1
        debounce?.cancel()
        debounce = nil
        writing = nil
        if status == .saving || status == .waiting { status = dirty ? .unsaved : .clean }
    }

    /// Saves now, also after a failure. Never runs on its own after one.
    func saveNow() {
        debounce?.cancel()
        debounce = nil
        write()
    }

    /// Waits for any write, then saves what is on screen. True when the server holds exactly it.
    func drain() async -> Bool {
        if let writing { await writing.value }
        var tries = 0
        while conflict == nil, dirty, tries < 2 {
            guard let task = write() else { return false }
            await task.value
            tries += 1
            if case .failed = status { return false }
        }
        return conflict == nil && !dirty && writing == nil
    }

    /// Records what another read found, such as a start that met a changed draft.
    func found(_ next: ContactImportDraftConflict) {
        debounce?.cancel()
        debounce = nil
        conflict = next
        settle()
    }

    /// Replaces the screen with the latest draft, read again so a later write since the conflict is what loads.
    func reload() async {
        guard let link, !resolving else { return }
        resolving = true
        defer { resolving = false }
        let mine = epoch
        do {
            let latest = try await link.scoped { try await link.read() }
            guard link == self.link, mine == epoch else { return }
            if case .moved = ContactImportDraft.divergence(latest, expected: "") {
                conflict = .moved(latest)
                return
            }
            adopt(latest)
        } catch {
            guard link == self.link, mine == epoch else { return }
            status = .failed(Self.notFound(error) ? "This import is no longer available." : "Couldn't load the latest draft. Try again.")
            if Self.notFound(error) { conflict = .gone }
        }
    }

    /// Writes what is on screen over the latest draft, guarded by that draft's revision.
    func keepMine() async {
        guard let link, !resolving else { return }
        resolving = true
        defer { resolving = false }
        let mine = epoch
        do {
            let latest = try await link.scoped { try await link.read() }
            guard link == self.link, mine == epoch else { return }
            if let moved = ContactImportDraft.divergence(latest, expected: ""), case .moved = moved {
                conflict = moved
                return
            }
            epoch += 1
            conflict = nil
            // The revision the member chose to replace; nothing counts as saved until the write lands.
            base = latest.text("updated_at")
            savedBody = ContactImportDraft.body(latest.object("options"))
            stored = true
            if dirty { write() } else { status = .clean }
        } catch {
            guard link == self.link, mine == epoch else { return }
            if Self.notFound(error) { conflict = .gone }
            status = .failed("Couldn't load the latest draft, so nothing was saved. Try again.")
        }
    }

    private func adopt(_ server: WorkspaceDocument) {
        epoch += 1
        debounce?.cancel()
        debounce = nil
        writing = nil
        quiet = true
        data = ContactImportDraft.initial(server)
        quiet = false
        base = server.text("updated_at")
        savedBody = ContactImportDraft.body(data)
        stored = server["options"]?.record.isEmpty == false
        savedAt = nil
        conflict = nil
        status = .clean
    }

    /// Decides what follows an edit or an ended write.
    private func settle() {
        if status == .saving { return }
        guard dirty else {
            debounce?.cancel()
            debounce = nil
            status = .clean
            return
        }
        guard conflict == nil, writable, !held, link != nil else {
            debounce?.cancel()
            debounce = nil
            if case .failed = status { return }
            status = .unsaved
            return
        }
        schedule()
    }

    private func schedule() {
        debounce?.cancel()
        status = .waiting
        let mine = epoch
        debounce = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard let self, !Task.isCancelled, mine == self.epoch else { return }
            self.debounce = nil
            self.write()
        }
    }

    @discardableResult
    private func write() -> Task<Void, Never>? {
        if let writing { return writing }
        guard conflict == nil, writable, !held, let link, dirty else {
            settle()
            return nil
        }
        debounce?.cancel()
        debounce = nil
        let sent = data
        let body = ContactImportDraft.body(sent)
        let expected = base
        let mine = epoch
        status = .saving
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.send(sent, body: body, expected: expected, link: link)
            guard mine == self.epoch else { return }
            self.writing = nil
            self.status = .clean
            switch outcome {
            case let .saved(revision):
                self.base = revision
                self.savedBody = body
                self.savedAt = .now
                self.stored = true
                self.settle()
            case let .conflict(found):
                self.conflict = found
                self.settle()
            case let .failed(message):
                self.status = .failed(message)
            }
        }
        writing = task
        return task
    }

    private func send(_ sent: WorkspaceDocument, body: String, expected: String, link: Link) async -> Outcome {
        do {
            return try await link.scoped {
                // A server that predates the guard ignores it, so the read still checks first.
                let server = try await link.read()
                if let found = ContactImportDraft.divergence(server, expected: expected) { return .conflict(found) }
                var fields = sent
                if !expected.isEmpty { fields["expected_updated_at"] = .string(expected) }
                // An answer that isn't this import is checked by reading back, never taken as a save.
                let answer = try ContactImportDraft.checked(try await link.api.change(.patch, link.path, fields).record,
                                                            id: link.importID)
                let revision = answer.text("updated_at")
                if !revision.isEmpty, answer.text("status") == "draft", ContactImportDraft.body(answer.object("options")) == body {
                    return .saved(revision)
                }
                // Someone else's later state: never taken as this write's revision.
                return .conflict(ContactImportDraft.divergence(answer, expected: "") ?? .changed(answer))
            }
        } catch {
            return await reconcile(error, body: body, expected: expected, link: link)
        }
    }

    /// After a failed or unanswered write, the draft itself says what happened.
    private func reconcile(_ error: Error, body: String, expected: String, link: Link) async -> Outcome {
        if error is CancellationError { return .failed("Saving stopped. Save again to keep these changes.") }
        if error is RequestScopeError { return .failed(error.localizedDescription) }
        if Self.notFound(error) { return .conflict(.gone) }
        var refused = false
        if let api = error as? APIError {
            switch api {
            case .server(409, _): refused = true
            case let .server(status, _) where status < 500 && status != 408 && status != 499: return .failed(api.localizedDescription)
            case .unauthorized, .rateLimited, .notConfigured: return .failed(api.localizedDescription)
            default: break
            }
        }
        let latest: WorkspaceDocument
        do {
            latest = try await link.scoped { try await link.read() }
        } catch {
            return .failed(error is ContactImportDraft.Unreadable
                           ? "Warmbly's answer couldn't be checked, so these changes may not be saved. They're still here; save again."
                           : "Couldn't reach Warmbly, so these changes may not be saved. Save again when you're back online.")
        }
        if let moved = ContactImportDraft.divergence(latest, expected: ""), case .moved = moved { return .conflict(moved) }
        let revision = latest.text("updated_at")
        if revision == expected {
            return .failed(refused ? (error as? APIError)?.localizedDescription ?? "Not saved." : "Not saved: Warmbly didn't answer. Save again.")
        }
        // An unanswered write that landed reads back as exactly what was sent.
        if !refused, ContactImportDraft.body(latest.object("options")) == body { return .saved(revision) }
        return .conflict(.changed(latest))
    }

    private static func notFound(_ error: Error) -> Bool {
        if case .server(404, _)? = error as? APIError { return true }
        return false
    }
}
