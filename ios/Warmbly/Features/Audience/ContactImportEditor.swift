import SwiftUI

enum ContactImportDedup {
    static let options: [(id: String, label: String, hint: String)] = [
        ("skip", "Skip existing", "Existing contacts keep their details. They still join the labels, segments and campaigns you pick."),
        ("update", "Update existing", "Existing contacts get their details filled in from the file. Blank cells never erase anything."),
        ("create_duplicate", "Create duplicates",
         "One address is one contact per workspace, so an existing contact is updated instead."),
    ]

    static func hint(_ id: String) -> String { options.first { $0.id == id }?.hint ?? options[0].hint }
    static func label(_ id: String) -> String { options.first { $0.id == id }?.label ?? options[0].label }
}

struct ContactImportOptions: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument
    var source = false

    var body: some View {
        let dedup = data.text("dedup", "skip")
        let subscribed = data.flag("subscribed_default", true)
        let mapsSubscribed = data.rows("mapping").contains { $0.text("target") == "subscribed" }
        Section {
            Picker("Existing contacts", selection: $data.string("dedup", default: "skip")) {
                ForEach(ContactImportDedup.options, id: \.id) { Text($0.label).tag($0.id) }
            }
            Toggle("Subscribe new contacts", isOn: $data.flag("subscribed_default", default: true))
            WorkspaceFields(data: $data, fields: [.init("category_ids", "Labels", .many(.labels))])
            if env.session.can(.viewContacts) {
                WorkspaceFields(data: $data, fields: [.init("segment_ids", "Segments", .many(.segments))])
            } else if !data.strings("segment_ids").isEmpty {
                kept("segment_ids", noun: "segment", why: "Your role can't see segments.")
            }
        } header: {
            Text("Contact settings")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(ContactImportDedup.hint(dedup))
                Text(mapsSubscribed
                     ? "The Subscribed column decides for each row; a blank cell uses this default."
                     : subscribed ? "New contacts can be emailed by campaigns. Only subscribe people who agreed to hear from you."
                     : "New contacts start unsubscribed, so campaigns won't email them.")
                Text("Suppressed addresses stay suppressed whatever you pick.")
            }
        }
        if env.session.can(.manageCampaigns) {
            Section {
                if source {
                    WorkspaceSelection(title: "Campaign", source: .campaigns, selected: $data.singleID("target_campaign_id"))
                } else {
                    WorkspaceFields(data: $data, fields: [.init("campaign_ids", "Enroll in campaigns", .many(.campaigns))])
                    Toggle(isOn: $data.flag("skip_active_in_other_campaigns")) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Skip contacts active in other campaigns")
                            Text("Existing contacts still in another campaign's sequence aren't enrolled. Their row is still imported.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(data.strings("campaign_ids").isEmpty)
                }
            } header: {
                Text("Campaigns")
            } footer: {
                Text("An active campaign starts emailing new leads on its own schedule. Unsubscribed and suppressed contacts are never emailed.")
            }
        } else if !source, !data.strings("campaign_ids").isEmpty {
            Section("Campaigns") {
                kept("campaign_ids", noun: "campaign", why: "Your role can't change campaigns.")
            }
        }
    }

    /// A choice someone else made that this member can't see; it stays unless they drop it.
    private func kept(_ key: String, noun: String, why: String) -> some View {
        let n = data.strings(key).count
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(n) \(noun)\(n == 1 ? "" : "s") chosen earlier stay selected. \(why)")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Don't use them", role: .destructive) { data[key] = .strings([]) }
                .buttonStyle(.borderless).frame(minHeight: 44)
        }
    }
}

/// Mapping, settings, review and start for one draft import. Edits save on their own; starting never does.
struct ContactImportEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let job: WorkspaceDocument
    let saved: () -> Void

    @State private var draft: ContactImportDraftSaver
    @State private var review = ContactImportReviewModel()
    @State private var action = WorkspaceAction()
    @State private var identity: Int?
    @State private var owner: WorkspaceOwner?
    @State private var plan: StartPlan?
    @State private var intent: StartIntent?
    @State private var preparing = false
    @State private var leaving = false
    @State private var replacing = false
    @State private var finished = false
    /// Settings a start from this screen may already have carried to Warmbly.
    @State private var dispatched: Set<String> = []

    /// One start, sent as one set of bytes under one key, so a retry after a lost answer is the identical request.
    private struct StartIntent {
        let key = UUID().uuidString
        let bytes: Data
        let body: String
        let revision: String
        /// When this key first went out; past `SendAttempt.keyLifetime` it no longer stands for that attempt.
        var first: Date?
    }

    private enum StartState {
        case started
        case draft
        case changed(WorkspaceDocument)
        case moved(WorkspaceDocument)
    }

    struct StartPlan: Identifiable {
        let id = UUID()
        let key: ContactImportReviewKey
        let options: WorkspaceDocument
        let body: String
        /// The saved draft revision these options are; the start is refused against any other.
        let revision: String
        let report: ContactImportAnalysisReport
        let reviewedAt: Date?
        let ask: WorkspaceAsk<Void>
    }

    init(job: WorkspaceDocument, saved: @escaping () -> Void) {
        self.job = job
        self.saved = saved
        _draft = State(initialValue: ContactImportDraftSaver(job: job))
    }

    private var path: String { "contacts/imports/\(job.recordID)" }
    private var orphaned: Bool { owner != nil && owner != env.session.workspaceOwner }
    private var canWrite: Bool { env.session.canAct(.manageContacts) && !orphaned && !finished }
    private var blocking: [String] { ContactImportMappingRules.blocking(draft.data.rows("mapping")) }
    private var unsettled: Bool { draft.dirty || draft.saving }

    private var key: ContactImportReviewKey? {
        guard let identity else { return nil }
        return ContactImportReviewKey(importID: job.recordID, owner: env.session.workspaceOwner, identity: identity,
                                      server: APIClient.originKey(),
                                      body: ContactImportReviewKey.canonical(ContactImportReviewKey.body(draft.data)))
    }

    var body: some View {
        let key = key
        let report = review.report(for: key)
        Form {
            if orphaned {
                Section {
                    Label(dispatched.isEmpty
                          ? "The workspace or account changed. Open this import again from its own workspace."
                          : "The workspace or account changed after a start was sent from here, so it may have gone through. Open this import from its own workspace and check its status before starting it again.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
            if let conflict = draft.conflict {
                conflictSection(conflict)
            }
            Section {
                LabeledContent("File", value: job.text("filename", "Contacts file"))
                LabeledContent("Rows", value: job.int("total").formatted())
                saveRow
            } footer: {
                Text(lifetime)
            }
            ContactColumnMapping(data: $draft.data, preview: job.object("preview"), columns: job["columns"]?.items.map(\.text) ?? [])
            ContactImportOptions(data: $draft.data)
            reviewSections(key: key, report: report)
        }
        .disabled(preparing)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Review import")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(unsettled || action.busy || preparing)
        .toolbar {
            if unsettled && !action.busy && !preparing {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { leaving = true } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { draft.saveNow() }
                    .disabled(!canWrite || !draft.dirty || draft.saving || draft.conflict != nil || preparing)
            }
        }
        .confirmationDialog("Keep your changes?", isPresented: $leaving, titleVisibility: .visible) {
            Button("Save and close") { closeSaving() }.disabled(!canWrite || draft.conflict != nil)
            Button("Discard unsaved changes", role: .destructive) { draft.drop(); dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text(draft.saving
                 ? "A save is still on its way. Discarding keeps whatever Warmbly already has."
                 : "Changes not yet saved are lost if you discard them. The draft keeps its last saved settings.")
        }
        .confirmationDialog("Load the latest version?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Load it and discard mine", role: .destructive) { Task { await draft.reload() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved column and setting changes are replaced by what is saved on Warmbly now.")
        }
        .sheet(item: $plan, onDismiss: { draft.held = false }) { plan in
            ContactImportStartSheet(plan: plan, start: { confirm(plan) })
        }
        .workspaceAction(action)
        .interactiveDismissDisabled(unsettled || action.busy || preparing)
        .task(id: env.session.user?.id) {
            identity = await env.api.identity
            link()
        }
        .onAppear {
            if owner == nil { owner = env.session.workspaceOwner }
            link()
            WorkspaceActivity.shared.editorOpened()
        }
        .onDisappear { WorkspaceActivity.shared.editorClosed() }
        .onChange(of: canWrite, initial: true) { draft.writable = canWrite }
        // Any change to the mapping or headings voids the answer it had.
        .onChange(of: ContactImportReviewKey.canonical(ContactImportReviewKey.body(draft.data))) { review.invalidate(); plan = nil }
        .onChange(of: env.session.workspaceOwner) {
            review.invalidate()
            plan = nil
            intent = nil
            link()
        }
    }

    // MARK: Draft state

    @ViewBuilder private var saveRow: some View {
        switch draft.status {
        case .waiting, .saving:
            HStack(spacing: 8) {
                ProgressView()
                Text("Saving…").foregroundStyle(.secondary)
            }
            .font(.footnote)
        case .clean:
            if let at = draft.savedAt {
                Label("Draft saved at \(at.formatted(date: .omitted, time: .shortened))", systemImage: "checkmark.icloud")
                    .font(.footnote).foregroundStyle(WTheme.positive)
            } else {
                Label(draft.stored ? "Draft saved" : "Changes you make here save on their own.", systemImage: "icloud")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .unsaved:
            Label(unsavedReason, systemImage: "exclamationmark.icloud")
                .font(.footnote).foregroundStyle(WTheme.warning)
        case let .failed(message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Not saved", systemImage: "exclamationmark.icloud").foregroundStyle(WTheme.negative)
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("Try saving again") { draft.saveNow() }
                    .buttonStyle(.borderless).frame(minHeight: 44)
                    .disabled(!canWrite || draft.conflict != nil)
            }
        }
    }

    private var unsavedReason: String {
        if draft.conflict != nil { return "Not saved: the draft changed on Warmbly. Choose a version above." }
        if orphaned { return "Not saved: open this import from its own workspace to keep changes." }
        if !env.session.canAct(.manageContacts) { return "Your role can't save import drafts, so changes here aren't kept." }
        if draft.held { return "Not saved yet. Saving resumes when the start confirmation closes." }
        return "Not saved yet."
    }

    /// The real lifetime: a draft is removed a day after its upload, saved or not.
    private var lifetime: String {
        let raw = job.text("created_at")
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let created = (try? fractional.parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        guard let created else {
            return "Nothing is imported until you start it. Drafts are removed 24 hours after the file was uploaded."
        }
        let until = created.addingTimeInterval(24 * 3600)
        return "Nothing is imported until you start it. This draft is removed \(until.formatted(date: .abbreviated, time: .shortened)), 24 hours after the upload."
    }

    @ViewBuilder
    private func conflictSection(_ conflict: ContactImportDraftConflict) -> some View {
        switch conflict {
        case .changed:
            Section {
                Label("Someone else changed this draft", systemImage: "person.2.fill").foregroundStyle(WTheme.warning)
                Text("Your changes on this screen are kept here but not saved. Save yours over the other version, or load the latest version instead.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Keep mine and save") { Task { await draft.keepMine() } }
                    .frame(minHeight: 44)
                    .disabled(!canWrite || draft.resolving)
                Button("Load the latest version…", role: .destructive) { replacing = true }
                    .frame(minHeight: 44)
                    .disabled(draft.resolving)
            }
        case let .moved(server):
            Section {
                Label(movedMessage(server), systemImage: "arrow.right.circle").foregroundStyle(WTheme.warning)
                Button("View status") { draft.drop(); saved(); dismiss() }.frame(minHeight: 44)
            }
        case .gone:
            Section {
                Label("This import is no longer available. Drafts are removed 24 hours after the file was uploaded.",
                      systemImage: "clock.badge.xmark")
                    .foregroundStyle(WTheme.warning)
                Button("Close") { draft.drop(); saved(); dismiss() }.frame(minHeight: 44)
            }
        }
    }

    // MARK: Review and start

    @ViewBuilder
    private func reviewSections(key: ContactImportReviewKey?, report: ContactImportAnalysisReport?) -> some View {
        let problems = blocking
        Section {
            ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative) }
            Button {
                if let key { review.analyze(env.api, key: key, body: ContactImportReviewKey.body(draft.data)) }
            } label: {
                HStack {
                    Label(report == nil ? "Review the whole file" : "Review again", systemImage: "doc.text.magnifyingglass")
                    if review.running(key) { Spacer(); ProgressView() }
                }
            }
            .disabled(key == nil || !problems.isEmpty || review.running(key) || !canWrite)
            .frame(minHeight: 44)
            if let message = review.failure(key) {
                Text(message).font(.footnote).foregroundStyle(WTheme.negative)
            }
            if review.running(key) {
                Text("Reading every row. Large files can take up to two minutes.").font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Before you start")
        } footer: {
            Text(problems.isEmpty
                 ? "The review counts new, existing and unusable rows without importing anything. Changing a column or heading clears it."
                 : "Fix these to review and start. Your changes are still saved as a draft.")
        }
        if let report {
            ContactImportAnalysisSections(report: report, dedup: draft.data.text("dedup", "skip"), reviewedAt: review.reviewedAt(key))
        }
        Section {
            Button {
                askStart()
            } label: {
                HStack {
                    Label(preparing ? "Saving your latest changes…" : "Start import…", systemImage: "play.fill")
                    if preparing { ProgressView() }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!startable(key: key, report: report))
        } footer: {
            Text(startHint(key: key, report: report))
        }
    }

    private func startable(key: ContactImportReviewKey?, report: ContactImportAnalysisReport?) -> Bool {
        canWrite && !action.busy && !finished && !preparing && draft.conflict == nil && key != nil && blocking.isEmpty
            && report != nil && report?.problem.isEmpty == true
    }

    private func startHint(key: ContactImportReviewKey?, report: ContactImportAnalysisReport?) -> String {
        if !env.session.canAct(.manageContacts) { return "Your role can't import contacts." }
        if draft.conflict != nil { return "Settle the draft change above first." }
        if !blocking.isEmpty { return "Map an Email column and fix the columns above first." }
        if let report, !report.problem.isEmpty { return "This import would be refused as a whole. Fix the problem above first." }
        if report == nil { return "Review the file with these columns first. You'll confirm the final settings before anything is imported." }
        return "Your latest changes are saved first. You'll confirm the final settings before anything is imported."
    }

    /// Requests for the member, sign-in and workspace this screen opened under, or nil once any of them changed.
    private func scope() -> ContactImportDraftSaver.Link? {
        guard let owner, let identity, owner == env.session.workspaceOwner else { return nil }
        return .init(api: env.api, path: path, owner: owner, identity: identity)
    }

    private func link() { draft.bind(scope()) }

    private func closeSaving() {
        preparing = true
        Task {
            defer { preparing = false }
            if await draft.drain() { dismiss() }
        }
    }

    /// Saves what is on screen, then asks, checking everything again after the wait.
    private func askStart() {
        guard startable(key: key, report: review.report(for: key)) else { return }
        preparing = true
        Task {
            defer { preparing = false }
            guard await draft.drain() else {
                if draft.conflict == nil {
                    action.error = "Your latest changes couldn't be saved, so nothing was started. Save them, then start again."
                }
                return
            }
            guard let key = self.key, let report = review.report(for: key), report.problem.isEmpty, blocking.isEmpty, canWrite,
                  draft.conflict == nil, !draft.dirty, !draft.saving else {
                action.error = "The columns, settings or review changed while saving, so nothing was started. Check them and start again."
                return
            }
            draft.held = true
            plan = StartPlan(key: key, options: draft.data, body: ContactImportDraft.body(draft.data), revision: draft.base,
                             report: report, reviewedAt: review.reviewedAt(key),
                             ask: WorkspaceAsk((), message: "Start import", session: env.session))
        }
    }

    /// A late or repeated confirmation runs only what is still on screen, saved, reviewed, here.
    private func confirm(_ chosen: StartPlan) {
        plan = nil
        guard chosen.ask.current(env.session), !orphaned, canWrite, let link = scope() else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        guard chosen.key == key, chosen.body == ContactImportDraft.body(draft.data), chosen.revision == draft.base,
              !draft.dirty, !draft.saving, draft.conflict == nil, review.report(for: chosen.key) != nil else {
            action.error = "The columns, settings or review changed after you were asked, so nothing was started. Review them and start again."
            return
        }
        if intent?.body != chosen.body || intent?.revision != chosen.revision {
            guard let bytes = ContactImportDraft.encode(chosen.options, revision: chosen.revision) else {
                action.error = "These settings couldn't be prepared, so nothing was started."
                return
            }
            intent = StartIntent(bytes: bytes, body: chosen.body, revision: chosen.revision)
        }
        guard let current = intent else { return }
        let origin = chosen.key.server
        action.run({ try await start(current.key, link: link, origin: origin) }, in: link.owner.orgID)
    }

    /// Reads the job, sends this intent's exact bytes only while it is still this draft, then reads what happened.
    private func start(_ key: String, link: ContactImportDraftSaver.Link, origin: String) async throws {
        // A server that predates the guard ignores it, so the read still checks first.
        let before = try await link.scoped { try await link.read() }
        guard let current = intent, current.key == key, link == scope() else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        let state = Self.state(before, current, sent: dispatched.contains(current.body))
        guard case .draft = state else { return apply(state) }
        // Checked after the read, right before sending: a lapsed key no longer stands for the first attempt.
        if let first = current.first, !SendAttempt.keyIsLive(since: first) {
            intent = nil
            throw WorkspaceIssue("This import is still a draft, so it hasn't started. The earlier request is too old to repeat safely; start it again to send a new one.")
        }
        guard APIClient.originKey() == origin else { throw RequestScopeError.serverChanged }
        let earlier = current.first
        let known = dispatched.contains(current.body)
        if earlier == nil { intent?.first = .now }
        dispatched.insert(current.body)
        let answer: WorkspaceDocument
        do {
            let value: WorkspaceValue = try await link.scoped {
                try await link.api.request(.post, "\(link.path)/start", bodyData: current.bytes, idempotencyKey: current.key)
            }
            answer = value.record
        } catch let error as APIError where error.code == ContactImportDraft.changedCode {
            intent = nil
            let after = try await link.scoped { try await link.read() }
            if after.text("status") == "draft" { draft.found(.changed(after)) } else { apply(Self.state(after, current, sent: true)) }
            return
        } catch {
            let outcome = SendAttempt.classify(error)
            if outcome == .notSent {
                try await refused(error, current: current, earlier: earlier, known: known, link: link)
            } else {
                try await settle(outcome, current: current, link: link)
            }
            return
        }
        // A success this build can't read, or one that still says draft, is checked like a lost answer.
        guard ContactImportDraft.readable(answer, id: link.importID), answer.text("status") != "draft" else {
            return try await settle(.unknown, current: current, link: link)
        }
        apply(Self.state(answer, current, sent: true))
    }

    /// A refusal: either Warmbly's answer for this key, or a stop on the way (sign-in, role, rate, switch) that keeps bytes and key.
    private func refused(_ error: Error, current: StartIntent, earlier: Date?, known: Bool,
                         link: ContactImportDraftSaver.Link) async throws {
        if case let .server(status, _)? = error as? APIError, status != 401, status != 403, status != 428, status != 429 {
            if intent?.key == current.key { intent = nil }
            if status == 404 { return draft.found(.gone) }
            if status == 409, let after = try? await link.scoped({ try await link.read() }), after.text("status") != "draft" {
                return apply(Self.state(after, current, sent: true))
            }
            throw error
        }
        if intent?.key == current.key { intent?.first = earlier }
        if !known { dispatched.remove(current.body) }
        if earlier == nil || (error as? APIError)?.code == "reauth_required" { throw error }
        throw WorkspaceIssue(error.localizedDescription + " An earlier attempt may already have started it; check its status before starting again.")
    }

    /// A start that may have landed: only this job's status and settings, read for the same member and workspace, say so.
    private func settle(_ outcome: SendAttempt.Outcome, current: StartIntent, link: ContactImportDraftSaver.Link) async throws {
        let after: WorkspaceDocument
        do {
            after = try await link.scoped { try await link.read() }
        } catch {
            if outcome == .unknown, intent?.key == current.key { intent = nil }
            throw WorkspaceIssue(Self.unconfirmed)
        }
        let state = Self.state(after, current, sent: true)
        guard case .draft = state else { return apply(state) }
        // Repeating this key can't tell after an unknown outcome, so the next start is a fresh decision.
        if outcome == .unknown, intent?.key == current.key { intent = nil }
        throw WorkspaceIssue(outcome == .processing
                             ? "Warmbly is still working on the start. Check the import's status in a moment before starting it again."
                             : Self.unconfirmed)
    }

    private static let unconfirmed =
        "Warmbly couldn't confirm whether the import started. Check its status in your imports before starting it again."

    /// What a read job says about this intent; a run counts as this start only with its exact settings.
    private static func state(_ server: WorkspaceDocument, _ current: StartIntent, sent: Bool) -> StartState {
        switch server.text("status") {
        case "draft": server.text("updated_at") == current.revision ? .draft : .changed(server)
        case "queued", "running", "completed": sent && ContactImportDraft.runs(server, body: current.body) ? .started : .moved(server)
        default: .moved(server)
        }
    }

    private func apply(_ state: StartState) {
        switch state {
        case .started: complete()
        case .draft: break
        case let .changed(server):
            intent = nil
            draft.found(.changed(server))
        case let .moved(server):
            intent = nil
            draft.found(.moved(server))
        }
    }

    private func complete() {
        finished = true
        intent = nil
        draft.drop()
        saved()
        dismiss()
    }

    private func movedMessage(_ server: WorkspaceDocument) -> String {
        let settings = ContactImportDraft.startedBody(server)
        let ours = settings.map { dispatched.contains($0) } ?? false
        switch server.text("status") {
        case "cancelled": return "This import was cancelled, so it can't start. Upload the file again to import it."
        case "failed":
            return ours ? "This import started with your settings but stopped with an error. Its status shows what was written."
                : "This import already ran and stopped with an error. Your changes here weren't used; its status shows what was written."
        default:
            if settings == nil {
                return "This import has already started, but Warmbly didn't say with which settings. Check its status before importing the file again."
            }
            if server.text("status") == "completed" {
                return "This import already finished with the settings it was started with. Your changes here weren't used."
            }
            return "Another member already started this import with the settings they chose. Nothing was started twice, and your changes here weren't used."
        }
    }
}

/// The final settings and what they do, confirmed before anything is written.
private struct ContactImportStartSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let plan: ContactImportEditor.StartPlan
    let start: () -> Void
    @State private var labels = WorkspaceNameBook()
    @State private var segments = WorkspaceNameBook()
    @State private var campaigns: [String: WorkspaceDocument] = [:]
    @State private var unseen: Set<String> = []
    @State private var campaignIssue = false
    @State private var campaignsRead = false

    private var options: WorkspaceDocument { plan.options }
    private var mapping: [WorkspaceDocument] { options.rows("mapping") }
    private static let lookups = 25

    var body: some View {
        NavigationStack {
            List {
                let r = plan.report
                Section {
                    LabeledContent("New contacts", value: r.new.formatted())
                    LabeledContent("Existing contacts", value: r.existing.formatted())
                    LabeledContent("Skipped (repeated, unusable or elsewhere)", value: (r.duplicatesInFile + r.unusable).formatted())
                    Text("Existing contacts: \(ContactImportDedup.label(options.text("dedup", "skip"))). \(ContactImportDedup.hint(options.text("dedup", "skip")))")
                        .font(.footnote)
                } header: {
                    Text("What happens")
                } footer: {
                    Text(reviewedLine)
                }
                Section("Settings") {
                    ForEach(lines, id: \.self) { Text($0).font(.subheadline) }
                }
                let labelIDs = options.strings("category_ids")
                if !labelIDs.isEmpty {
                    namedSection("Labels for every contact", ids: labelIDs, book: labels, readable: true, noun: "label")
                }
                let segmentIDs = options.strings("segment_ids")
                if !segmentIDs.isEmpty {
                    namedSection("Pinned into segments", ids: segmentIDs, book: segments, readable: env.session.can(.viewContacts), noun: "segment")
                }
                if let q = r.quality, q.flagged {
                    Section {
                        Label(q.summary.isEmpty ? "Many of these addresses look risky." : q.summary, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(WTheme.warning)
                    }
                }
                if !options.strings("campaign_ids").isEmpty {
                    campaignSection
                }
                Section {
                    Button {
                        dismiss()
                        start()
                    } label: {
                        Text("Import \(r.rows.formatted()) rows").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                } footer: {
                    Text("Contacts are written in the background. Cancelling later keeps what was already imported.")
                }
            }
            .navigationTitle("Start import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { await loadNames() }
            .onChange(of: env.session.workspaceOwner) { dismiss() }
            .onChange(of: env.session.user?.id) { dismiss() }
        }
    }

    private var reviewedLine: String {
        guard let at = plan.reviewedAt else { return "Counts from the review of these exact columns." }
        let when = at.formatted(date: Calendar.current.isDateInToday(at) ? .omitted : .abbreviated, time: .shortened)
        return "Counts from the review at \(when). Existing matches can differ by the time rows are written if contacts changed since."
    }

    private var lines: [String] {
        var out: [String] = []
        let mapsSubscribed = mapping.contains { $0.text("target") == "subscribed" }
        if mapsSubscribed {
            out.append("Subscription is read from its column; blank cells use “\(options.flag("subscribed_default", true) ? "subscribed" : "unsubscribed")”.")
        } else {
            out.append(options.flag("subscribed_default", true)
                       ? "New contacts are subscribed, so campaigns can email them."
                       : "New contacts are unsubscribed, so campaigns won't email them.")
        }
        if mapping.contains(where: { $0.text("target") == "verification_status" }) {
            out.append("Verification verdicts are read from the file. Values nobody recognises leave a contact unverified.")
        }
        if mapping.contains(where: { $0.text("target") == "categories" }) {
            out.append("Label names in the file are applied, and missing labels are created.")
        }
        if mapping.contains(where: { $0.text("target").hasSuffix(".consent") }) {
            out.append("Social outreach consent is read from the file; unrecognised values grant none.")
        }
        let custom = Set(mapping.map(ContactImportMappingRules.customKey).filter { !$0.isEmpty })
        if !custom.isEmpty { out.append("Custom fields: \(custom.sorted().joined(separator: ", ")).") }
        let n = options.strings("campaign_ids").count
        if n > 0 {
            out.append("Enrolled in \(n) campaign\(n == 1 ? "" : "s")."
                       + (options.flag("skip_active_in_other_campaigns") ? " Contacts active in another campaign are left out."
                          : " Contacts already in another campaign's sequence are enrolled too."))
        } else {
            out.append("Not enrolled in any campaign.")
        }
        return out
    }

    private func namedSection(_ title: String, ids: [String], book: WorkspaceNameBook, readable: Bool, noun: String) -> some View {
        Section {
            if readable {
                ForEach(ids, id: \.self) { id in
                    Text(book.title(id)).foregroundStyle(book.name(id) == nil ? .secondary : WTheme.ink)
                }
            } else {
                Text("\(ids.count) \(noun)\(ids.count == 1 ? "" : "s") chosen earlier. Your role can't see their names.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("\(title) (\(ids.count))")
        }
    }

    @ViewBuilder private var campaignSection: some View {
        let ids = options.strings("campaign_ids")
        Section {
            if !env.session.can(.viewCampaigns) {
                Text("\(ids.count) campaign\(ids.count == 1 ? "" : "s") chosen earlier. Your role can't see them; any that are active start emailing new leads on schedule.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            } else if campaignsRead {
                ForEach(ids, id: \.self) { id in
                    let c = campaigns[id]
                    LabeledContent(c.map { WorkspaceSource.campaigns.name($0) }
                                   ?? (unseen.contains(id) ? "A campaign you can't see or that was deleted" : "Campaign name not loaded"),
                                   value: (c?.text("status") ?? "").workspaceLabel)
                }
                let active = ids.filter { campaigns[$0]?.text("status") == "active" }.count
                if active > 0 {
                    Label("\(active) active campaign\(active == 1 ? "" : "s") will start emailing new leads on schedule.", systemImage: "paperplane")
                        .foregroundStyle(WTheme.warning)
                }
                if campaignIssue || ids.count > Self.lookups {
                    Text("Some campaigns couldn't be loaded. Any that are active start emailing new leads on schedule.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            } else {
                ProgressView()
            }
        } header: {
            Text("Campaigns (\(ids.count))")
        }
    }

    /// Names for the chosen ids, read for this member, workspace and sign-in only.
    private func loadNames() async {
        let session = env.session
        await labels.resolve(options.strings("category_ids"), source: .labels, readList: true, session: session, api: env.api)
        if session.can(.viewContacts) {
            await segments.resolve(options.strings("segment_ids"), source: .segments, readList: true, session: session, api: env.api)
        }
        await loadCampaigns()
    }

    private func loadCampaigns() async {
        let ids = options.strings("campaign_ids")
        guard !campaignsRead, !ids.isEmpty, env.session.can(.viewCampaigns), let owner = env.session.workspaceOwner else { return }
        let identity = await env.api.identity
        var found: [String: WorkspaceDocument] = [:]
        var hidden: Set<String> = []
        var failed = false
        for id in ids.prefix(Self.lookups) where id.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#%")) == nil {
            do {
                let row: WorkspaceValue = try await WorkspaceContext.$identity.withValue(identity) {
                    try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("campaigns/\(id)") }
                }
                found[id] = row.record
            } catch let error as APIError {
                switch error {
                case .server(404, _), .server(403, _): hidden.insert(id)
                default: failed = true
                }
            } catch {
                if error is CancellationError || error is RequestScopeError { return }
                failed = true
            }
        }
        guard env.session.workspaceOwner == owner, !Task.isCancelled else { return }
        campaigns = found
        unseen = hidden
        campaignIssue = failed
        campaignsRead = true
    }
}
