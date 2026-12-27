import SwiftUI

// MARK: Rollups

/// One form's list numbers; nil means the server sent no rollup, never zero.
struct FormListMetrics {
    /// The list's sparkline window, as `formTrendDays` on the server.
    static let trendDays = 14

    let views: Int
    let submissions: Int
    let starts: Int?
    let identified: Int?
    /// Completed submissions per day, oldest first, ending today.
    let trend: [Int]?
    let lastSubmission: Date?

    init(_ form: WorkspaceDocument) {
        views = form.int("views_count")
        submissions = form.int("submissions_count")
        // The event rollups ride on `trend`; without it starts and identified are unknown, not zero.
        let rolled: Bool
        if case .array? = form["trend"] { rolled = true } else { rolled = false }
        trend = rolled ? form["trend"]?.items.map { Int($0.text) ?? 0 } : nil
        starts = rolled ? form.int("starts_count") : nil
        identified = rolled ? form.int("identified_count") : nil
        let raw = form.text("last_submission_at")
        let date = raw.isEmpty ? nil : FormSubmissionsView.date(raw)
        lastSubmission = date == .distantPast ? nil : date
    }

    /// Submissions over views, or nil with no views to divide by.
    var conversion: Double? { views > 0 ? min(1, Double(submissions) / Double(views)) : nil }
    var trendTotal: Int? { trend?.reduce(0, +) }

    static func percent(_ value: Double?) -> String {
        value.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "–"
    }

    var trendSummary: String {
        guard let total = trendTotal else { return "Daily activity unavailable" }
        let days = trend?.count ?? Self.trendDays
        return total == 0 ? "No submissions in the last \(days) days"
            : "\(total.formatted()) submission\(total == 1 ? "" : "s") in the last \(days) days"
    }

    var lastSubmissionText: String {
        guard let lastSubmission else { return submissions > 0 ? "Last submission time unknown" : "No submissions yet" }
        return "Last submission " + lastSubmission.formatted(.relative(presentation: .named))
    }

    static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }

    /// The row's numbers as shown; a dash marks a number the server didn't send.
    var shownNumbers: [String] {
        [
            Self.count(views, "view", "views"),
            starts.map { Self.count($0, "start", "starts") } ?? "– starts",
            Self.count(submissions, "submission", "submissions"),
            conversion.map { "\(Self.percent($0)) conversion" } ?? "– conversion",
            identified.map { "\($0.formatted()) identified" } ?? "– identified",
        ]
    }

    /// The same numbers as VoiceOver reads them, with no dashes.
    var spokenNumbers: [String] {
        [
            Self.count(views, "view", "views"),
            starts.map { Self.count($0, "start", "starts") } ?? "starts unavailable",
            Self.count(submissions, "submission", "submissions"),
            conversion.map { "\(Self.percent($0)) conversion" } ?? "conversion unavailable, no views yet",
            identified.map { "\($0.formatted()) identified" } ?? "identified visitors unavailable",
        ]
    }
}

/// The workspace totals above the list, as the dashboard's stat strip.
struct FormsSummaryView: View {
    let rows: [WorkspaceDocument]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let metrics = rows.map(FormListMetrics.init)
        let views = metrics.reduce(0) { $0 + $1.views }
        let subs = metrics.reduce(0) { $0 + $1.submissions }
        let rolled = metrics.compactMap(\.starts)
        let identified = metrics.compactMap(\.identified)
        let live = rows.filter { $0.text("status") == "published" }.count
        let partial = !rolled.isEmpty && rolled.count < metrics.count
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 260 : 130), alignment: .leading)],
                  alignment: .leading, spacing: 12) {
            tile("Forms", rows.count.formatted(), "\(live.formatted()) live")
            tile("Views", views.formatted(), "all time")
            tile("Starts", rolled.isEmpty ? "–" : rolled.reduce(0, +).formatted(),
                 rolled.isEmpty ? (rows.isEmpty ? "began filling" : "activity unavailable") : partial ? "some forms unavailable" : "began filling")
            tile("Submissions", subs.formatted(), "all time")
            tile("Conversion", FormListMetrics.percent(views > 0 ? min(1, Double(subs) / Double(views)) : nil),
                 views > 0 ? "submissions / views" : "no views yet")
            tile("Identified", identified.isEmpty ? "–" : identified.reduce(0, +).formatted(),
                 identified.isEmpty ? (rows.isEmpty ? "known visitors" : "activity unavailable") : partial ? "some forms unavailable" : "known visitors")
        }
        .padding(.vertical, 4)
    }

    private func tile(_ label: String, _ value: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).tracking(1).foregroundStyle(WTheme.inkSecondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(WTheme.ink)
            Text(sub).font(.caption).foregroundStyle(WTheme.inkSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Bulk changes

enum FormBulkKind: String {
    case publish, unpublish, archive, delete

    var verb: String { rawValue.workspaceLabel }
    var past: String {
        switch self {
        case .publish: "Published"
        case .unpublish: "Unpublished"
        case .archive: "Archived"
        case .delete: "Deleted"
        }
    }
    var symbol: String {
        switch self {
        case .publish: "paperplane"
        case .unpublish: "pause.circle"
        case .archive: "archivebox"
        case .delete: "trash"
        }
    }
    /// The status the PATCH sets; nil for delete.
    var target: String? {
        switch self {
        case .publish: "published"
        case .unpublish: "draft"
        case .archive: "archived"
        case .delete: nil
        }
    }
}

/// A form as it was when the confirmation was asked, so a later change asks again.
enum FormSnapshot {
    static func fingerprint(_ form: WorkspaceDocument) -> String {
        [form.text("status"), form.text("submissions_count"), form.text("updated_at"), String(form.rows("fields").count)]
            .joined(separator: "|")
    }

    /// What a member would want to re-read before deleting: status or submission count moved.
    static func materiallyChanged(_ old: WorkspaceDocument, _ new: WorkspaceDocument) -> Bool {
        old.text("status") != new.text("status") || old.int("submissions_count") != new.int("submissions_count")
    }
}

/// One confirmed bulk run; a reauth retry resumes it and never repeats a settled form.
@MainActor @Observable
final class FormBulkRun: Identifiable {
    enum Outcome: Equatable {
        case done
        /// Nothing to do: already in that state, or already gone.
        case unchanged(String)
        case skipped(String)
        case failed(String)
        /// Sent, but the answer was lost: it may or may not have applied.
        case uncertain(String)
        case notAttempted(String)

        var settled: Bool {
            switch self {
            case .done, .unchanged, .skipped, .failed, .uncertain: true
            case .notAttempted: false
            }
        }
        var needsAttention: Bool {
            switch self {
            case .failed, .uncertain, .notAttempted: true
            default: false
            }
        }
    }

    let id = UUID()
    let kind: FormBulkKind
    let forms: [WorkspaceDocument]
    let owner: WorkspaceOwner?
    private(set) var outcomes: [String: Outcome] = [:]
    private(set) var finished = false

    init(kind: FormBulkKind, forms: [WorkspaceDocument], owner: WorkspaceOwner?) {
        self.kind = kind
        self.forms = forms
        self.owner = owner
    }

    var remaining: [WorkspaceDocument] { forms.filter { !(outcomes[$0.recordID]?.settled ?? false) } }
    var changed: Set<String> { Set(outcomes.filter { $0.value == .done }.keys) }
    var attention: [WorkspaceDocument] { forms.filter { outcomes[$0.recordID]?.needsAttention ?? false } }
    var clean: Bool {
        forms.allSatisfy { form in
            switch outcomes[form.recordID] {
            case .done, .unchanged: true
            default: false
            }
        }
    }

    func outcome(_ id: String) -> Outcome? { outcomes[id] }

    /// Runs every unsettled form once; `allowed` is checked before each write.
    func perform(api: APIClient, allowed: @MainActor () -> Bool) async throws {
        for form in remaining {
            let id = form.recordID
            guard allowed() else { stop("Your access or workspace changed, so it wasn't sent."); break }
            if Task.isCancelled { stop("Stopped before it was sent."); break }
            if kind == .publish, let blocking = FormValidation.publishProblems(form.rows("fields")).blocking {
                outcomes[id] = .skipped(blocking)
                continue
            }
            if let target = kind.target, form.text("status") == target {
                outcomes[id] = .unchanged(target == "draft" ? "Already unpublished." : "Already \(target).")
                continue
            }
            if kind == .unpublish, form.text("status") == "archived" {
                outcomes[id] = .unchanged("Archived, so already offline.")
                continue
            }
            do {
                if let target = kind.target {
                    try await api.change(.patch, "forms/\(id)", ["status": .string(target)])
                } else {
                    try await api.change(.delete, "forms/\(id)")
                }
                outcomes[id] = .done
            } catch let failure as APIError where failure.code == "reauth_required" {
                // Left unsettled so the retry after signing in sends this form and the rest only.
                throw failure
            } catch is CancellationError {
                stop("Stopped before it was sent.")
                break
            } catch let scope as RequestScopeError {
                stop(scope.localizedDescription)
                break
            } catch let APIError.server(status, payload) where status == 404 {
                outcomes[id] = kind == .delete ? .unchanged("Already deleted.") : .failed(payload?.message ?? "It no longer exists.")
            } catch let failure as APIError {
                outcomes[id] = Self.uncertain(failure) ? .uncertain(failure.localizedDescription) : .failed(failure.localizedDescription)
            } catch {
                outcomes[id] = .failed(error.localizedDescription)
            }
        }
        finished = true
    }

    private func stop(_ reason: String) {
        for form in remaining { outcomes[form.recordID] = .notAttempted(reason) }
    }

    /// The request may have reached the server: a lost connection, an unreadable answer or a server fault.
    static func uncertain(_ error: APIError) -> Bool {
        switch error {
        case .network, .decoding: true
        case .server(let status, _): status >= 500 || status == 408
        default: false
        }
    }
}

/// What a bulk run did, form by form, with a way to deal with the rest.
struct FormBulkResultView: View {
    @Environment(\.dismiss) private var dismiss
    let run: FormBulkRun
    let canAct: Bool
    var reselect: ([String]) -> Void
    var open: (String) -> Void

    private struct Entry: Identifiable {
        let form: WorkspaceDocument
        let why: String
        var id: String { form.recordID }
    }

    private struct Bucket: Identifiable {
        let id: String
        let title: String
        let footer: String
        let forms: [Entry]
    }

    private var groups: [Bucket] {
        var done: [Entry] = [], same: [Entry] = [], skipped: [Entry] = []
        var failed: [Entry] = [], unsure: [Entry] = [], untried: [Entry] = []
        for form in run.forms {
            switch run.outcome(form.recordID) {
            case .done: done.append(Entry(form: form, why: ""))
            case .unchanged(let why): same.append(Entry(form: form, why: why))
            case .skipped(let why): skipped.append(Entry(form: form, why: why))
            case .failed(let why): failed.append(Entry(form: form, why: why))
            case .uncertain(let why): unsure.append(Entry(form: form, why: why))
            case .notAttempted(let why): untried.append(Entry(form: form, why: why))
            case nil: untried.append(Entry(form: form, why: "Not sent."))
            }
        }
        return [
            Bucket(id: "failed", title: "Failed", footer: "Nothing changed for these.", forms: failed),
            Bucket(id: "unsure", title: "Unconfirmed", footer: "The answer was lost, so these may or may not have changed. The list was refreshed to show where they stand.", forms: unsure),
            Bucket(id: "untried", title: "Not sent", footer: "These were never sent.", forms: untried),
            Bucket(id: "skipped", title: "Skipped", footer: run.kind == .publish ? "Open a form to add what it needs before publishing." : "", forms: skipped),
            Bucket(id: "same", title: "No change needed", footer: "", forms: same),
            Bucket(id: "done", title: run.kind.past, footer: "", forms: done),
        ].filter { !$0.forms.isEmpty }
    }

    var body: some View {
        let retry = run.attention.map(\.recordID)
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.forms) { entry in
                        let form = entry.form
                        let why = entry.why
                        Button {
                            if run.kind != .delete || run.outcome(form.recordID)?.needsAttention == true {
                                dismiss()
                                open(form.recordID)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(form.displayTitle).foregroundStyle(WTheme.ink)
                                if !why.isEmpty { Text(why).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("\(group.title) \(group.forms.count.formatted())")
                } footer: {
                    if !group.footer.isEmpty { Text(group.footer) }
                }
            }
        }
        .navigationTitle("\(run.kind.verb) results")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            if canAct && !retry.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Button("Select \(retry.count) to try again", systemImage: "checkmark.circle") {
                        dismiss()
                        reselect(retry)
                    }
                }
            }
        }
    }
}

// MARK: Copies

/// Who a copy belongs to: member, workspace, server and access. A change to any of them ends it.
struct FormCopyScope: Equatable {
    let owner: WorkspaceOwner
    let origin: String
    let access: String

    @MainActor init?(_ session: SessionStore) {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization,
              session.canAct(.manageContacts) else { return nil }
        self.owner = owner
        origin = APIClient.originKey()
        access = session.shellIdentity
    }
}

/// Duplicates started in this app run that are not finished, held in memory only for the scope they began in.
@MainActor @Observable
final class FormCopies {
    static let shared = FormCopies()

    enum Stage: Equatable {
        case notSent
        /// The create was sent and its answer lost; the same bytes and key return the first answer while the key lasts.
        case createUnknown(String)
        /// Resending the create can no longer tell whether the first one made a draft.
        case createLapsed(String)
        /// The draft exists; its content and settings are not confirmed on it.
        case contentMissing(String)
        /// The draft went live or was edited since it was made, so nothing more is written to it.
        case needsReview(String)
    }

    struct Job: Identifiable {
        let id = UUID()
        let scope: FormCopyScope
        /// The API sign-in the first run went out under; a later sign-in never continues it.
        var identity: Int?
        let sourceName: String
        let name: String
        /// The source's saved content as it was when duplicated, without its name.
        let body: WorkspaceDocument
        /// The create's exact bytes, sent unchanged with `key` on every resend.
        let create: Data
        var key = UUID().uuidString
        var startedAt = Date()
        /// The "New copy" choice that last restarted the create, so a sign-in retry never restarts twice.
        var attempt: UUID?
        var copyID: String?
        /// The new draft's `updated_at` as created, to tell a teammate's edit from a lost write of ours.
        var createdStamp = ""
        var stage: Stage = .notSent
        var running = false

        /// Until then the server still matches a resend to the first create.
        var expires: Date { startedAt.addingTimeInterval(SendAttempt.keyLifetime) }

        var canResend: Bool {
            guard copyID == nil else { return false }
            switch stage {
            case .notSent: return true
            case .createUnknown: return SendAttempt.keyIsLive(since: startedAt)
            default: return false
            }
        }

        var offersNewCopy: Bool {
            guard copyID == nil else { return false }
            switch stage {
            case .createUnknown, .createLapsed: return true
            default: return false
            }
        }
    }

    private(set) var jobs: [Job] = []
    @ObservationIgnored private weak var session: SessionStore?
    @ObservationIgnored private var watching = false

    func unfinished(_ scope: FormCopyScope?) -> [Job] {
        guard let scope else { return [] }
        // A first run in flight is not listed; it opens the copy or reports what went wrong.
        return jobs.filter { $0.scope == scope && !($0.stage == .notSent && $0.running && $0.attempt == nil) }
    }

    func job(_ id: UUID) -> Job? { jobs.first { $0.id == id } }

    func begin(_ form: WorkspaceDocument, session: SessionStore) -> UUID? {
        guard let scope = FormCopyScope(session) else { return nil }
        prune(scope)
        var body = FormEditorStore.editable(form)
        body["name"] = nil
        let source = form.text("name", "Form")
        let name = String("\(source) (copy)".prefix(FormLimits.maxName))
        guard let create = try? SendAttempt.encode(["name": WorkspaceValue.string(name)]) else { return nil }
        let job = Job(scope: scope, sourceName: source, name: name, body: body, create: create)
        jobs.append(job)
        watch(session)
        return job.id
    }

    func dismiss(_ id: UUID) { jobs.removeAll { $0.id == id } }

    /// Drops every copy that does not belong to `scope`, and all of them when nothing is open.
    func prune(_ scope: FormCopyScope?) { jobs.removeAll { $0.scope != scope } }

    /// Creates the draft once and copies the content into it; returns the new form's id once both are confirmed.
    func finish(_ id: UUID, api: APIClient, current: @escaping @MainActor () -> FormCopyScope?) async throws -> String {
        let job = try await admit(id, api: api, current: current)
        defer { update(id) { $0.running = false } }
        var copyID = job.copyID ?? ""
        let resuming = !copyID.isEmpty
        if !resuming {
            guard job.canResend else { throw WorkspaceIssue(Self.lapsedAdvice(job)) }
            let created: WorkspaceValue
            do {
                created = try await api.request(.post, "forms", bodyData: job.create, idempotencyKey: job.key)
            } catch {
                throw createFailed(id, job, error)
            }
            guard self.job(id) != nil, current() == job.scope else { throw scopeLost(id, job, sent: true) }
            let record = created.record
            copyID = record.recordID
            guard !copyID.isEmpty else {
                update(id) { $0.stage = .createUnknown("The server answered without the new form's id.") }
                throw WorkspaceIssue("The server answered without the copy's id, so it may exist as a draft named \u{201C}\(job.name)\u{201D}. Check the forms list, or use Check and finish under Unfinished copies, which resends the identical request.")
            }
            update(id) { $0.copyID = copyID; $0.createdStamp = record.text("updated_at"); $0.stage = .contentMissing("Not copied yet.") }
        } else {
            if case .needsReview(let why) = job.stage { throw WorkspaceIssue(why + " Open the draft to review it.") }
            // A write that may have landed is read back before anything is sent again.
            let now: WorkspaceDocument
            do {
                now = try await api.get("forms/\(copyID)")
            } catch {
                throw readFailed(id, job, error)
            }
            guard self.job(id) != nil, current() == job.scope else { throw scopeLost(id, job, sent: true) }
            if Self.content(now) == Self.content(job.body) {
                dismiss(id)
                return copyID
            }
            if let why = Self.drift(now, job) {
                update(id) { $0.stage = .needsReview(why) }
                throw WorkspaceIssue(why + " Nothing more was written to it; open the draft to review it.")
            }
        }
        do {
            try await api.change(.patch, "forms/\(copyID)", job.body)
        } catch {
            throw contentFailed(id, job, error)
        }
        dismiss(id)
        return copyID
    }

    /// Starts the create over with a new key and start time, once the list shows no form the first try made.
    func startOver(_ id: UUID, attempt: UUID, api: APIClient, current: @escaping @MainActor () -> FormCopyScope?) async throws {
        guard let job = job(id) else { throw WorkspaceIssue("This copy is no longer pending.") }
        guard job.attempt != attempt else { return }
        guard job.offersNewCopy else { throw WorkspaceIssue("This copy can't be started over.") }
        let held = try await admit(id, api: api, current: current)
        defer { update(id) { $0.running = false } }
        let list: WorkspaceDocument = try await api.get("forms")
        guard self.job(id) != nil, current() == held.scope else { throw scopeLost(id, held, sent: false) }
        let since = held.startedAt.addingTimeInterval(-300)
        let matches = list.rows("data").filter {
            $0.text("name") == held.name && FormSubmissionsView.date($0.text("created_at")) >= since
        }
        if !matches.isEmpty {
            let one = matches.count == 1
            throw WorkspaceIssue("\(one ? "A form" : "\(matches.count.formatted()) forms") named \u{201C}\(held.name)\u{201D} \(one ? "was" : "were") made since this copy started, so no new copy was made. Open \(one ? "it" : "them") from the forms list, then forget this entry.")
        }
        update(id) {
            $0.attempt = attempt
            $0.key = UUID().uuidString
            $0.startedAt = Date()
            $0.stage = .notSent
        }
    }

    // MARK: Guards

    /// Claims the copy for one run, only for the member, server, access, workspace and sign-in it began under.
    private func admit(_ id: UUID, api: APIClient, current: @MainActor () -> FormCopyScope?) async throws -> Job {
        guard let job = job(id) else { throw WorkspaceIssue("This copy is no longer pending.") }
        guard !job.running else { throw WorkspaceIssue("This copy is already being finished.") }
        guard current() == job.scope else { throw scopeLost(id, job, sent: job.stage != .notSent || job.copyID != nil) }
        update(id) { $0.running = true }
        let identity: Int
        if let bound = WorkspaceContext.identity { identity = bound } else { identity = await api.identity }
        guard let held = self.job(id), current() == held.scope else { throw scopeLost(id, job, sent: true) }
        if let first = held.identity, first != identity {
            dismiss(id)
            throw WorkspaceIssue("You signed in again since this copy started, so Warmbly cleared it. Check the forms list for a draft named \u{201C}\(held.name)\u{201D} before duplicating again.")
        }
        update(id) { $0.identity = identity }
        return self.job(id) ?? held
    }

    /// The copy's context is gone: its content is cleared and the member is told where to look.
    private func scopeLost(_ id: UUID, _ job: Job, sent: Bool) -> Error {
        dismiss(id)
        let look = sent ? " Check the forms list in that workspace for a draft named \u{201C}\(job.name)\u{201D}." : " Nothing was created."
        return WorkspaceIssue("Your sign-in, workspace or access changed, so Warmbly stopped this copy and cleared it." + look)
    }

    private func createFailed(_ id: UUID, _ job: Job, _ error: Error) -> Error {
        if let scope = error as? RequestScopeError {
            switch scope {
            case .signedOut, .serverChanged, .workspaceChanged: return scopeLost(id, job, sent: true)
            default: return scope
            }
        }
        if error is CancellationError {
            update(id) { $0.stage = .createUnknown("Stopped before an answer arrived.") }
            return error
        }
        guard let failure = error as? APIError else {
            update(id) { $0.stage = .createUnknown(error.localizedDescription) }
            return WorkspaceIssue(Self.unknownAdvice(job, error))
        }
        // Refused before the server looked at the key, so the same request goes out again later.
        if failure.code == "reauth_required" { return failure }
        switch failure {
        case .notConfigured, .unauthorized, .rateLimited: return failure
        case .server(let status, _) where status == 401 || status == 403 || status == 429: return failure
        default: break
        }
        if failure.code == "idempotency_outcome_unknown" {
            update(id) { $0.stage = .createLapsed("The server couldn't say how the first try ended.") }
            return WorkspaceIssue(Self.lapsedAdvice(job))
        }
        if case .server(409, let payload) = failure {
            if payload?.message?.contains("still processing") == true {
                update(id) { $0.stage = .createUnknown("The server was still working on it.") }
                return WorkspaceIssue("The server is still making the copy. Wait a moment, then use Check and finish under Unfinished copies.")
            }
            update(id) { $0.stage = .createLapsed(failure.localizedDescription) }
            return WorkspaceIssue(Self.lapsedAdvice(job))
        }
        if FormBulkRun.uncertain(failure) {
            update(id) { $0.stage = .createUnknown(failure.localizedDescription) }
            return WorkspaceIssue(Self.unknownAdvice(job, failure))
        }
        // A definite refusal made nothing, so there is nothing to finish.
        dismiss(id)
        return failure
    }

    private func readFailed(_ id: UUID, _ job: Job, _ error: Error) -> Error {
        if case APIError.server(404, _) = error {
            dismiss(id)
            return WorkspaceIssue("The draft \u{201C}\(job.name)\u{201D} was deleted, so there's nothing left to finish.")
        }
        if let scope = error as? RequestScopeError {
            switch scope {
            case .signedOut, .serverChanged, .workspaceChanged: return scopeLost(id, job, sent: true)
            default: return scope
            }
        }
        if error is CancellationError || (error as? APIError)?.code == "reauth_required" { return error }
        return WorkspaceIssue("Couldn't check the draft \u{201C}\(job.name)\u{201D} before finishing it: \(error.localizedDescription) Nothing was written. Try again from Unfinished copies.")
    }

    private func contentFailed(_ id: UUID, _ job: Job, _ error: Error) -> Error {
        if case APIError.server(404, _) = error {
            dismiss(id)
            return WorkspaceIssue("The draft \u{201C}\(job.name)\u{201D} was deleted before its content was copied.")
        }
        if let scope = error as? RequestScopeError {
            switch scope {
            case .signedOut, .serverChanged, .workspaceChanged:
                dismiss(id)
                return WorkspaceIssue("Your sign-in or workspace changed while the copy was finishing, so Warmbly cleared it. The draft \u{201C}\(job.name)\u{201D} is in that workspace; check its fields and settings there.")
            default:
                update(id) { $0.stage = .contentMissing(scope.localizedDescription) }
                return scope
            }
        }
        if (error as? APIError)?.code == "reauth_required" {
            update(id) { $0.stage = .contentMissing("Needs a recent sign-in.") }
            return error
        }
        if error is CancellationError {
            update(id) { $0.stage = .contentMissing("Stopped before the content was confirmed.") }
            return error
        }
        let message = error.localizedDescription
        update(id) { $0.stage = .contentMissing(message) }
        return WorkspaceIssue("The copy \u{201C}\(job.name)\u{201D} was created as a draft, but Warmbly couldn't confirm its fields and settings were copied: \(message) Finish it from Unfinished copies, which reads the draft before writing again. Nothing was deleted.")
    }

    // MARK: Content

    /// The comparable content of a form, without its name.
    nonisolated static func content(_ form: WorkspaceDocument) -> WorkspaceDocument {
        var out = FormEditorStore.normalized(form)
        out["name"] = nil
        return out
    }

    /// Why the draft is no longer safe to write over, or nil while it is still as it was created.
    private static func drift(_ now: WorkspaceDocument, _ job: Job) -> String? {
        let status = now.text("status", "draft")
        if status != "draft" { return "The copy \u{201C}\(job.name)\u{201D} is \(status.workspaceLabel.lowercased()) now." }
        if job.createdStamp.isEmpty || now.text("updated_at") != job.createdStamp {
            return "The copy \u{201C}\(job.name)\u{201D} was changed since it was created, and its content doesn't match the original."
        }
        return nil
    }

    static func unknownAdvice(_ job: Job, _ error: Error) -> String {
        "Couldn't confirm the copy was created (\(error.localizedDescription)). Use Check and finish under Unfinished copies \(window(job)): it resends the identical request, which the server matches to the first one, so a draft made the first time is reused."
    }

    /// How long a resend still reaches the first create, in words.
    static func window(_ job: Job) -> String {
        let hours = Int(job.expires.timeIntervalSinceNow / 3600)
        return hours < 1 ? "within the next hour" : "within about \(hours.formatted()) hour\(hours == 1 ? "" : "s")"
    }

    static func lapsedAdvice(_ job: Job) -> String {
        "Warmbly can no longer tell whether the first try made a draft. Look in the forms list for one named \u{201C}\(job.name)\u{201D}; if there's none, choose New copy."
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }

    // MARK: Context

    /// Clears copies the moment the member, access or workspace they belong to goes away, even off the Forms screen.
    private func watch(_ session: SessionStore) {
        self.session = session
        guard !watching else { return }
        watching = true
        withObservationTracking {
            _ = FormCopyScope(session)
        } onChange: {
            Task { @MainActor [weak self] in self?.recheck() }
        }
    }

    private func recheck() {
        watching = false
        guard let session else {
            jobs.removeAll()
            return
        }
        prune(FormCopyScope(session))
        if !jobs.isEmpty { watch(session) }
    }
}

/// Unfinished duplicates in this workspace, each with a way to finish, open or forget it.
struct FormCopiesSection: View {
    let jobs: [FormCopies.Job]
    let canAct: Bool
    let busy: Bool
    /// Forms in the list as last read that carry a copy's name.
    var namesakes: (FormCopies.Job) -> Int
    var finish: (UUID) -> Void
    var startOver: (UUID) -> Void
    var open: (String) -> Void
    @State private var startingOver: UUID?

    var body: some View {
        if !jobs.isEmpty {
            Section {
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.name).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                        Text(detail(job)).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) { controls(job) }
                            VStack(alignment: .leading, spacing: 0) { controls(job) }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .contain)
                }
            } header: {
                Text("Unfinished copies")
            } footer: {
                Text("Kept in memory only while you stay signed in to this workspace with the same access. Closing the app or signing out clears them. Forgetting never deletes a draft.")
            }
            .confirmationDialog("Make a new copy?", isPresented: Binding(get: { startingOver != nil }, set: { if !$0 { startingOver = nil } }),
                                titleVisibility: .visible, presenting: startingOver) { id in
                Button("Make a new copy") {
                    startingOver = nil
                    startOver(id)
                }
            } message: { id in
                Text(newCopyMessage(id))
            }
        }
    }

    @ViewBuilder private func controls(_ job: FormCopies.Job) -> some View {
        if canAct, let label = finishLabel(job) {
            Button(label) { finish(job.id) }
                .buttonStyle(.borderless).frame(minHeight: 44)
                .disabled(busy || job.running)
        }
        if let id = job.copyID {
            Button("Open draft") { open(id) }.buttonStyle(.borderless).frame(minHeight: 44)
        } else if canAct, job.offersNewCopy {
            Button("New copy") { startingOver = job.id }
                .buttonStyle(.borderless).frame(minHeight: 44)
                .disabled(busy || job.running)
        }
        Spacer(minLength: 0)
        Button("Forget", role: .destructive) { FormCopies.shared.dismiss(job.id) }
            .buttonStyle(.borderless).frame(minHeight: 44)
            .disabled(job.running)
            .accessibilityHint("Stops tracking this copy here. Nothing on the server is changed.")
    }

    private func finishLabel(_ job: FormCopies.Job) -> String? {
        if job.copyID == nil {
            guard job.canResend else { return nil }
            return job.stage == .notSent ? "Make copy" : "Check and finish"
        }
        if case .needsReview = job.stage { return nil }
        return "Finish copy"
    }

    private func newCopyMessage(_ id: UUID) -> String {
        guard let job = jobs.first(where: { $0.id == id }) else { return "" }
        let count = namesakes(job)
        let seen = count == 0
            ? "The forms list as last loaded shows no form named \u{201C}\(job.name)\u{201D}."
            : "The forms list as last loaded shows \(count.formatted()) form\(count == 1 ? "" : "s") named \u{201C}\(job.name)\u{201D}; open \(count == 1 ? "it" : "them") first if the first try may have made \(count == 1 ? "it" : "one")."
        return seen + " Warmbly reads the list again before creating and stops if a form with this name was made since the first try."
    }

    private func detail(_ job: FormCopies.Job) -> String {
        let from = "Copy of \(job.sourceName), started \(job.startedAt.formatted(.relative(presentation: .named)))."
        switch job.stage {
        case .notSent:
            return from + " Not sent yet."
        case .createUnknown(let why):
            guard job.canResend else {
                return from + " Not confirmed it was created: \(why) Too much time has passed to match a resend to the first try. Look in the forms list for a form named like this; if there's none, make a new copy."
            }
            return from + " Not confirmed it was created: \(why) Check and finish resends the identical request, which the server matches to the first one \(FormCopies.window(job))."
        case .createLapsed(let why):
            return from + " Warmbly can't tell whether it was created: \(why) Look in the forms list for a form named like this; if there's none, make a new copy."
        case .contentMissing(let why):
            return from + " The draft exists but its fields and settings aren't confirmed on it: \(why) Finishing reads the draft first and writes only if nobody changed it."
        case .needsReview(let why):
            return from + " " + why + " Open the draft to review it."
        }
    }
}
