import SwiftUI
import UIKit

// MARK: - Access and limits

/// AI contact research: history needs View contacts; a run needs Manage contacts in a workspace its reseller hasn't paused.
enum ContactResearchAccess {
    /// `research.MaxBatch`: one batch request queues at most this many contacts.
    static let maxBatch = 500

    @MainActor static func canView(_ session: SessionStore) -> Bool { ContactAccess.canView(session) }
    @MainActor static func canRun(_ session: SessionStore) -> Bool { ContactAccess.canManage(session) }

    /// Charged on save at what the run actually cost; a failed run saves nothing and is not charged.
    @MainActor static func costNote(_ metered: Bool?) -> String {
        WorkspaceAICost.confirm(metered, "a run is charged to the workspace's AI balance at what it actually cost (model use and web searches) once its findings are saved, including when it finds nothing. A run that fails is not charged.")
    }
    static let privacyNote = "Warmbly searches the public web for cited facts about this person and their company. Nothing is sent to the contact."
}

// MARK: - Models (models.ContactResearchRun)

enum ContactResearchStatus: String, Sendable {
    case queued, running, succeeded, failed
    case nothingFound = "nothing_found"
    case other

    init(wire: String?) { self = ContactResearchStatus(rawValue: wire ?? "") ?? .other }

    var label: String {
        switch self {
        case .queued: "Queued"
        case .running: "Researching"
        case .succeeded: "Found"
        case .failed: "Failed"
        case .nothingFound: "Nothing found"
        case .other: "Unknown"
        }
    }

    var tone: Tone {
        switch self {
        case .queued, .running: .sky
        case .succeeded: .emerald
        case .failed: .rose
        case .nothingFound, .other: .slate
        }
    }

    var active: Bool { self == .queued || self == .running }
    /// A finished run whose findings were saved (and charged).
    var saved: Bool { self == .succeeded || self == .nothingFound }
}

struct ContactResearchRun: Decodable, Identifiable, Sendable {
    var id: String
    var contactID: String?
    var statusRaw: String?
    var objective: String?
    var result: ContactResearchResult?
    var error: String?
    var chargedUSD: Double?
    var modelUsed: String?
    var tokensUsed: Int?
    var createdAt: Date?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, objective, result, error
        case contactID = "contact_id"
        case statusRaw = "status"
        case chargedUSD = "charged_usd"
        case modelUsed = "model_used"
        case tokensUsed = "tokens_used"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var status: ContactResearchStatus { ContactResearchStatus(wire: statusRaw) }
    var nothingFound: Bool { status == .nothingFound || result?.nothingFound == true }

    /// "Model · 12,400 tokens · $0.084", only what the server recorded.
    var usageLine: String? {
        var parts: [String] = []
        if let model = modelUsed?.trimmingCharacters(in: .whitespaces), !model.isEmpty { parts.append(model) }
        if let tokens = tokensUsed, tokens > 0 { parts.append("\(tokens.formatted()) tokens") }
        if let charged = chargedUSD, charged > 0 { parts.append("charged \(WFormat.usd(charged, precise: true))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct ContactResearchResult: Decodable, Sendable {
    var company: Company?
    var person: Person?
    var signals: [Signal]?
    var hooks: [Hook]?
    var customFieldUpdates: [String: String]?
    var researchNotes: String?
    var nothingFound: Bool?

    enum CodingKeys: String, CodingKey {
        case company, person, signals, hooks
        case customFieldUpdates = "custom_field_updates"
        case researchNotes = "research_notes"
        case nothingFound = "nothing_found"
    }

    struct Company: Decodable, Sendable {
        var summary: String?
        var industry: String?
        var sizeEstimate: String?
        var sellsTo: String?
        var techOrStackSignals: [String]?

        enum CodingKeys: String, CodingKey {
            case summary, industry
            case sizeEstimate = "size_estimate"
            case sellsTo = "sells_to"
            case techOrStackSignals = "tech_or_stack_signals"
        }

        var isEmpty: Bool {
            [summary, industry, sizeEstimate, sellsTo].allSatisfy { ($0 ?? "").isBlank } && (techOrStackSignals ?? []).isEmpty
        }
    }

    struct Person: Decodable, Sendable {
        var roleConfirmed: Bool?
        var title: String?
        var publicArtifacts: [Artifact]?

        enum CodingKeys: String, CodingKey {
            case title
            case roleConfirmed = "role_confirmed"
            case publicArtifacts = "public_artifacts"
        }
    }

    struct Artifact: Decodable, Sendable {
        var what: String?
        var `where`: String?
        var when: String?
        var url: String?
    }

    struct Signal: Decodable, Sendable {
        var type: String?
        var fact: String?
        var when: String?
        var url: String?
        var confidence: String?
    }

    struct Hook: Decodable, Sendable {
        var basedOn: String?
        var whyRelevant: String?
        var openerLine: String?

        enum CodingKeys: String, CodingKey {
            case basedOn = "based_on"
            case whyRelevant = "why_relevant"
            case openerLine = "opener_line"
        }
    }
}

private struct ContactResearchList: Decodable, Sendable {
    var data: [ContactResearchRun]?
}

private struct ContactResearchRunBody: Encodable {
    var objective: String
}

/// POST /contacts/research/batch: the selection's own keys plus the objective.
struct ContactResearchBatchBody: Encodable {
    var selection: ContactSelection
    var objective: String

    enum CodingKeys: String, CodingKey { case objective }

    func encode(to encoder: Encoder) throws {
        try selection.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(objective, forKey: .objective)
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// How a billable research request ended, so an unknown outcome is never shown as done or as nothing.
enum ContactResearchOutcome: Equatable {
    /// Refused; nothing ran or was charged. The next attempt is a new request.
    case refused(String)
    /// The answer was lost; it may have run. The same request with its key asks Warmbly for the first answer.
    case lost(String)
    /// It reached Warmbly and its outcome is not known yet; check the history before anything else.
    case unknown(String)
    /// The workspace, member, access or server changed, so it was stopped.
    case moved(String)

    var message: String {
        switch self {
        case let .refused(text), let .lost(text), let .unknown(text), let .moved(text): text
        }
    }

    var keepsIntent: Bool {
        switch self {
        case .lost, .unknown: true
        case .refused, .moved: false
        }
    }

    var resendable: Bool { if case .lost = self { return true }; return false }

    static let lostText = "Warmbly didn't answer, so it isn't known whether research ran or was charged. Check the history, or send the same request again to ask Warmbly for the first answer."

    static func classify(_ error: Error) -> Self {
        switch error as? APIError {
        case let .server(status, _)? where status == 402:
            return .refused("The workspace's AI balance is too low, so nothing ran and nothing was charged. A workspace owner can add funds.")
        case .rateLimited?:
            return .refused("The AI usage limit or request rate was reached, so nothing ran. Try again later.")
        case let .server(status, _)? where status == 429:
            return .refused("The AI usage limit was reached, so nothing ran. Try again later.")
        case let .server(status, payload)? where status == 503:
            // A 503 can also follow a run that started, so it is never read as nothing ran.
            return .unknown("\(payload?.message ?? "AI research isn't available right now.") If it had started, it may have run; check the history before trying again.")
        default:
            break
        }
        switch ContactKeyedPost.classify(error, lostText: lostText) {
        case let .moved(text): return .moved(text)
        case let .refused(text): return .refused(text)
        case let .lost(text): return .lost(text)
        case let .unknown(text): return .unknown(text)
        }
    }

    /// A refusal of a resend that came before the key was read keeps the earlier uncertainty.
    static func after(_ error: Error, retrying: Bool) -> Self {
        let result = classify(error)
        guard retrying, !result.keepsIntent, !ContactKeyedPost.answersForKey(error) else { return result }
        return .unknown("\(result.message) \(ContactKeyedPost.earlier) Check the history first.")
    }
}

// MARK: - One contact's research

/// GET and POST /contacts/:id/research for one contact in one workspace and session.
@MainActor
@Observable
final class ContactResearchStore {
    let contactID: String
    private(set) var runs: [ContactResearchRun] = []
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var issue: String?
    /// The server refused the history for good (role, contact gone).
    private(set) var unavailable: String?

    /// A run this screen started and is waiting on.
    private(set) var running = false
    private(set) var startedAt: Date?
    /// The confirmed request whose answer was lost; a retry sends exactly it.
    private(set) var pending: ContactKeyedPost?
    private(set) var pendingObjective = ""
    private(set) var outcome: ContactResearchOutcome?
    /// The run this screen's last request answered with, shown even when it failed.
    private(set) var lastRun: ContactResearchRun?

    private var generation = 0

    init(contactID: String) { self.contactID = contactID }

    var path: String { "contacts/\(contactID)/research" }
    /// The newest run whose findings were saved.
    var latest: ContactResearchRun? { runs.first { $0.status.saved } }
    /// Queued or running anywhere (this screen, a batch, a teammate).
    var active: ContactResearchRun? { runs.first { $0.status.active } }
    var busy: Bool { running || active != nil }

    func load(_ env: AppEnvironment) async {
        guard ContactResearchAccess.canView(env.session) else { return }
        generation += 1
        let mine = generation
        loading = true
        defer { if mine == generation { loading = false } }
        guard let scope = await UniboxActionScope.current(env) else { return }
        let path = path
        do {
            let list: ContactResearchList = try await scope.run { try await env.api.get(path, query: ["limit": "50"]) }
            guard await scope.isCurrent(env), mine == generation else { return }
            withAnimation(.snappy) { runs = list.data ?? [] }
            loaded = true
            issue = nil
            unavailable = nil
        } catch {
            guard !ContactAccess.isAbandoned(error), await scope.isCurrent(env), mine == generation else { return }
            if ContactAccess.isDefinitive(error) {
                runs = []
                lastRun = nil
                unavailable = "You can no longer see research for this contact."
            } else {
                issue = error.localizedDescription
            }
        }
    }

    /// The earlier request can be sent again with its key to ask for its answer.
    var canResend: Bool {
        guard let pending, pending.fresh else { return false }
        if case .unknown? = outcome { return false }
        return true
    }

    /// Runs research once. `retry` resends the uncertain request with its key; a new one needs `forgetPending()` first.
    func run(_ env: AppEnvironment, objective: String, retry: Bool) async {
        guard !running, ContactResearchAccess.canRun(env.session) else { return }
        running = true
        startedAt = .now
        defer { running = false; startedAt = nil }
        let body = ContactResearchRunBody(objective: objective.trimmingCharacters(in: .whitespacesAndNewlines))
        let intent: ContactKeyedPost
        let retrying = pending != nil
        if let pending {
            // An uncertain request is never silently replaced by a changed or expired one.
            guard retry, pending.matches(path, body) else {
                outcome = .unknown(ContactKeyedError.changed.localizedDescription)
                return
            }
            guard pending.fresh else {
                outcome = .unknown(ContactKeyedError.expired.localizedDescription)
                return
            }
            intent = pending
        } else {
            let identity = await env.api.identity
            do {
                intent = try ContactKeyedPost.make(path, body, session: env.session, identity: identity)
            } catch {
                outcome = .moved(error.localizedDescription)
                return
            }
        }
        pending = intent
        pendingObjective = body.objective
        outcome = nil
        do {
            // A run searches and reads several pages before it saves; the dashboard waits as long.
            let finished: ContactResearchRun = try await intent.send(env.session, timeout: 300)
            guard env.session.workspaceOwner == intent.owner else { return }
            guard finished.contactID.map({ $0 == contactID }) ?? true else {
                outcome = .unknown(ContactKeyedPost.unreadable)
                return
            }
            pending = nil
            lastRun = finished
            withAnimation(.snappy) {
                runs.removeAll { $0.id == finished.id }
                runs.insert(finished, at: 0)
            }
        } catch {
            // A late answer after a switch belongs to a store that is being replaced.
            guard env.session.workspaceOwner == intent.owner else { return }
            let result = ContactResearchOutcome.after(error, retrying: retrying)
            outcome = result
            if !result.keepsIntent { pending = nil }
        }
        await load(env)
    }

    /// Drops the lost request, so the next run is a new (and separately billable) one.
    func forgetPending() {
        pending = nil
        if case .lost = outcome { outcome = nil }
        if case .unknown = outcome { outcome = nil }
    }

    func dismissOutcome() { outcome = nil }
}

/// One contact's research history, findings and runs, rebuilt per member, workspace and contact.
struct ContactResearchView: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String
    var contactName: String = "this contact"

    var body: some View {
        let owner = env.session.workspaceOwner
        ContactResearchContent(contactID: contactID, contactName: contactName)
            .id("\(owner?.userID ?? "")|\(owner?.orgID ?? "")|\(contactID)|\(ContactResearchAccess.canView(env.session))")
    }
}

private struct ContactResearchContent: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store: ContactResearchStore
    @State private var objective = ""
    @State private var confirmRun = false
    @State private var confirmNew = false
    let contactName: String

    init(contactID: String, contactName: String) {
        _store = State(initialValue: ContactResearchStore(contactID: contactID))
        self.contactName = contactName
    }

    private var canRun: Bool { ContactResearchAccess.canRun(env.session) }

    var body: some View {
        List {
            if !ContactResearchAccess.canView(env.session) {
                ContentUnavailableView("Needs View contacts", systemImage: "lock",
                                       description: Text("Your role can't see research for contacts in this workspace."))
            } else if let unavailable = store.unavailable {
                ContentUnavailableView("Research unavailable", systemImage: "lock", description: Text(unavailable))
            } else {
                if canRun { runSection } else { readOnlyNote }
                progressSection
                outcomeSection
                findingsSection
                historySection
            }
        }
        .navigationTitle("Research")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load(env) }
        .task { await store.load(env) }
        .task(id: store.active?.id) {
            // Batch runs finish in the background; while one is queued or running, a live socket announces each finish, so only a slow fallback read runs.
            guard store.active != nil else { return }
            for _ in 0..<40 {
                let live = env.realtime.connectionState == .connected
                try? await Task.sleep(for: .seconds(live ? 30 : 6))
                guard !Task.isCancelled, store.active != nil else { return }
                await store.load(env)
            }
        }
        // AI_RESEARCH_PROGRESS: a run finished somewhere in the workspace, so the shown history and findings re-read.
        .onChange(of: env.realtime.pulse(for: .research)) {
            guard store.loaded, !store.loading, store.unavailable == nil else { return }
            Task { await store.load(env) }
        }
        .confirmationDialog("Research \(contactName)?", isPresented: $confirmRun, titleVisibility: .visible) {
            Button("Run research") { start(retry: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(ContactResearchAccess.privacyNote) \(ContactResearchAccess.costNote(env.session.aiMetered)) It can take a minute or two.")
        }
        .confirmationDialog("Start a separate run?", isPresented: $confirmNew, titleVisibility: .visible) {
            Button("Start a new run") { store.forgetPending(); start(retry: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(env.session.aiMetered == false ? "The earlier request may already have run. Check the history first. A new run is separate." : "The earlier request may already have run and been charged. Check the history first. A new run is charged separately.")
        }
    }

    // MARK: Run

    private var runSection: some View {
        Section {
            TextField("Optional focus, e.g. recent funding or hiring", text: $objective, axis: .vertical)
                .lineLimit(1...4)
                .disabled(store.running)
            if store.pending != nil, !store.running {
                Label(env.session.aiMetered == false ? "An earlier request didn't confirm. It may already have run." : "An earlier request didn't confirm. It may already have run and been charged.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                Button("Check history", systemImage: "arrow.clockwise") { Task { await store.load(env) } }
                    .frame(minHeight: 44)
                if store.canResend, objective.trimmingCharacters(in: .whitespacesAndNewlines) == store.pendingObjective {
                    Button("Send the same request again", systemImage: "arrow.uturn.forward") { start(retry: true) }
                        .frame(minHeight: 44)
                }
                Button("Start a new run…") { confirmNew = true }
                    .frame(minHeight: 44)
            } else {
                Button {
                    confirmRun = true
                } label: {
                    Label(store.busy ? "Research in progress" : "Run research", systemImage: "sparkles")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.busy || store.loading && !store.loaded)
            }
        } header: {
            Text("Research this contact")
        } footer: {
            Text("\(ContactResearchAccess.privacyNote) \(ContactResearchAccess.costNote(env.session.aiMetered))")
        }
    }

    private var readOnlyNote: some View {
        Section {
            Text(env.session.can(.manageContacts)
                 ? "This workspace is paused by its reseller, so research can't be started. Past findings stay readable."
                 : "Starting research needs a role that can manage contacts. You can read past findings.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        if store.running || store.active != nil {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.active?.status == .queued && !store.running ? "Queued for research" : "Researching this contact")
                            .font(.subheadline.weight(.medium))
                        if let since = store.startedAt ?? store.active?.createdAt {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text("Started \(Duration.seconds(max(0, context.date.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond))) ago")
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        if let focus = store.active?.objective, !focus.isBlank {
                            Text("Focus: \(focus)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            } footer: {
                Text("You can leave this screen; the run carries on and its findings appear here.")
            }
        }
    }

    @ViewBuilder
    private var outcomeSection: some View {
        if let outcome = store.outcome {
            Section {
                Label(outcome.message, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                if !outcome.keepsIntent {
                    Button("Dismiss") { store.dismissOutcome() }.frame(minHeight: 44)
                }
            }
        }
        if let run = store.lastRun, run.status == .failed {
            Section("Last run") {
                Label(run.error.map { "Research failed: \($0)." } ?? "Research failed.", systemImage: "xmark.octagon")
                    .foregroundStyle(WTheme.negative)
                Text("A failed run saves nothing and isn't charged.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        if let issue = store.issue {
            Section {
                Label("Couldn't load research. \(issue)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                Button("Try again", systemImage: "arrow.clockwise") { Task { await store.load(env) } }
                    .frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder
    private var findingsSection: some View {
        if let latest = store.latest {
            ContactResearchFindings(run: latest)
        } else if store.loaded, store.active == nil, !store.running {
            Section {
                Text(canRun
                     ? "No research yet. Run research to gather cited facts and openers for this contact."
                     : "No research has been run for this contact.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else if !store.loaded, store.issue == nil {
            Section { HStack { ProgressView(); Text("Loading research…").foregroundStyle(.secondary) } }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        let older = store.runs.filter { $0.id != store.latest?.id }
        if !older.isEmpty {
            Section("History") {
                ForEach(older) { run in
                    DisclosureGroup {
                        ContactResearchRunFacts(run: run)
                        if run.status.saved, let result = run.result {
                            ContactResearchResultBody(result: result, nothingFound: run.nothingFound)
                        }
                    } label: {
                        ContactResearchRunLabel(run: run)
                    }
                }
            }
        }
    }

    private func start(retry: Bool) {
        let text = objective
        Task {
            await store.run(env, objective: text, retry: retry)
            if store.outcome == nil, store.pending == nil { objective = "" }
        }
    }
}

// MARK: - Findings

/// A saved run's cited findings, as list sections.
struct ContactResearchFindings: View {
    let run: ContactResearchRun

    var body: some View {
        Section {
            ContactResearchRunLabel(run: run)
            ContactResearchRunFacts(run: run)
        } header: {
            Text("Latest findings")
        }
        if let result = run.result {
            ContactResearchResultBody(result: result, nothingFound: run.nothingFound, sectioned: true)
        }
    }
}

struct ContactResearchRunLabel: View {
    let run: ContactResearchRun

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(run.status.tone.color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(run.status.label).font(.subheadline.weight(.medium))
                if let at = run.createdAt {
                    Text(at.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let focus = run.objective, !focus.isBlank {
                Text(focus).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ContactResearchRunFacts: View {
    let run: ContactResearchRun

    var body: some View {
        if let focus = run.objective, !focus.isBlank {
            LabeledContent("Focus", value: focus)
        }
        if let usage = run.usageLine {
            Text(usage).font(.caption).foregroundStyle(.secondary)
        }
        if run.status == .failed {
            Text(run.error.map { "Failed: \($0). Nothing was charged." } ?? "Failed. Nothing was charged.")
                .font(.footnote).foregroundStyle(WTheme.negative)
        }
    }
}

/// Company, person, signals, openers, notes and suggested fields. `sectioned` gives each its own section.
struct ContactResearchResultBody: View {
    let result: ContactResearchResult
    let nothingFound: Bool
    var sectioned = false

    var body: some View {
        if nothingFound {
            group("Nothing solid found") {
                Text("The search found no cited facts worth saving.").font(.footnote).foregroundStyle(.secondary)
                if let notes = result.researchNotes, !notes.isBlank { ContactExpandableText(text: notes) }
            }
        } else {
            if let company = result.company, !company.isEmpty {
                group("Company") { companyRows(company) }
            }
            if let person = result.person, person.title?.isBlank == false || !(person.publicArtifacts ?? []).isEmpty {
                group("Person") { personRows(person) }
            }
            if let signals = result.signals, !signals.isEmpty {
                group("Signals") { ForEach(Array(signals.enumerated()), id: \.offset) { ContactResearchSignalRow(signal: $0.element) } }
            }
            if let hooks = result.hooks?.filter({ !($0.openerLine ?? "").isBlank }), !hooks.isEmpty {
                group("Openers") { ForEach(Array(hooks.enumerated()), id: \.offset) { ContactResearchHookRow(hook: $0.element) } }
            }
            if let notes = result.researchNotes, !notes.isBlank {
                group("Notes") { ContactExpandableText(text: notes) }
            }
            if let fields = result.customFieldUpdates, !fields.isEmpty {
                group("Suggested field values") {
                    ForEach(fields.keys.sorted(), id: \.self) { key in
                        LabeledContent(key.workspaceLabel, value: fields[key] ?? "")
                    }
                    Text("Suggestions only. Nothing was written to the contact.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        if sectioned {
            Section(title) { content() }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(title.uppercased()).font(.caption2.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
                content()
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func companyRows(_ company: ContactResearchResult.Company) -> some View {
        if let summary = company.summary, !summary.isBlank { ContactExpandableText(text: summary) }
        if let industry = company.industry, !industry.isBlank { LabeledContent("Industry", value: industry) }
        if let size = company.sizeEstimate, !size.isBlank { LabeledContent("Size", value: size) }
        if let sells = company.sellsTo, !sells.isBlank { LabeledContent("Sells to", value: sells) }
        if let tech = company.techOrStackSignals?.filter({ !$0.isBlank }), !tech.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Tools and stack").font(.caption).foregroundStyle(.secondary)
                Text(tech.joined(separator: " · ")).font(.footnote)
            }
        }
    }

    @ViewBuilder
    private func personRows(_ person: ContactResearchResult.Person) -> some View {
        if let title = person.title, !title.isBlank {
            LabeledContent("Title", value: title)
        }
        if person.roleConfirmed == true {
            Label("Role confirmed by a public source", systemImage: "checkmark.seal").font(.footnote).foregroundStyle(WTheme.positive)
        }
        ForEach(Array((person.publicArtifacts ?? []).enumerated()), id: \.offset) { item in
            let artifact = item.element
            VStack(alignment: .leading, spacing: 3) {
                Text(artifact.what ?? "Public mention").font(.subheadline)
                let meta = [artifact.where, artifact.when].compactMap { $0 }.filter { !$0.isBlank }.joined(separator: " · ")
                if !meta.isEmpty { Text(meta).font(.caption).foregroundStyle(.secondary) }
                ContactSourceLink(raw: artifact.url)
            }
        }
    }
}

struct ContactResearchSignalRow: View {
    let signal: ContactResearchResult.Signal

    private var tone: Tone {
        switch signal.confidence?.lowercased() {
        case "high": .emerald
        case "medium": .amber
        default: .slate
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if let type = signal.type, !type.isBlank {
                    Text(type.workspaceLabel.uppercased()).font(.caption2).tracking(0.8).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if let confidence = signal.confidence, !confidence.isBlank {
                    Text("\(confidence.capitalized) confidence")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tone.color)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(tone.color.opacity(0.12), in: Capsule())
                }
            }
            Text(signal.fact ?? "").font(.subheadline).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let when = signal.when, !when.isBlank { Text(when).font(.caption).foregroundStyle(.secondary) }
                ContactSourceLink(raw: signal.url)
            }
        }
        .padding(.vertical, 2)
    }
}

/// An opener with its reasoning; Copy puts only the opener line on this device's clipboard, on tap.
struct ContactResearchHookRow: View {
    let hook: ContactResearchResult.Hook
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("“\(hook.openerLine ?? "")”").font(.subheadline).italic().textSelection(.enabled)
            if let why = hook.whyRelevant, !why.isBlank {
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            if let basis = hook.basedOn, !basis.isBlank {
                Text("Based on: \(basis)").font(.caption).foregroundStyle(.tertiary)
            }
            Button {
                UIPasteboard.general.string = hook.openerLine ?? ""
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy opener", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.footnote.weight(.medium))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .sensoryFeedback(.success, trigger: copied)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
        .padding(.vertical, 2)
    }
}

/// A cited source: shown by host, opened only on tap, and only for http(s).
struct ContactSourceLink: View {
    let raw: String?
    var title = "Source"

    var body: some View {
        if let url = ContactSafeURL.web(raw) {
            Link(destination: url) {
                Label("\(title) · \(url.host() ?? "link")", systemImage: "arrow.up.right.square")
                    .font(.caption)
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Opens in your browser")
        } else if let raw, !raw.isBlank {
            Text("\(title): link not shown").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

enum ContactSafeURL {
    /// An absolute http(s) URL with a host, or nil; nothing else is ever opened.
    static func web(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host(), !host.isEmpty, url.user == nil
        else { return nil }
        return url
    }
}

/// Long text clipped to a few lines with a Show more toggle.
struct ContactExpandableText: View {
    let text: String
    var limit = 4
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.footnote)
                .lineLimit(expanded ? nil : limit)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if text.count > 220 || text.filter({ $0 == "\n" }).count >= limit {
                Button(expanded ? "Show less" : "Show more") { withAnimation(.snappy) { expanded.toggle() } }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Batch

/// Batch research (POST /contacts/research/batch) over a selection and objective frozen at confirmation; a lost answer resends the same bytes and key.
struct ContactBatchResearchForm: View {
    @Environment(AppEnvironment.self) private var env
    let selection: ContactSelection
    /// How many contacts the selection covered when it was made (an estimate for a select-all).
    let count: Int
    let owner: WorkspaceOwner
    var onQueued: @MainActor () -> Void = {}

    @State private var objective = ""
    @State private var confirm = false
    @State private var confirmNew = false
    @State private var sending = false
    @State private var pending: ContactKeyedPost?
    @State private var outcome: ContactResearchOutcome?
    @State private var queued: Int?

    private static let path = "contacts/research/batch"
    private var allMatching: Bool { selection.all == true }
    private var excluded: Int { selection.exclude?.count ?? 0 }
    private var phrase: String { "\(allMatching ? "about " : "")\(count.formatted()) contact\(count == 1 ? "" : "s")" }
    private var request: ContactResearchBatchBody {
        ContactResearchBatchBody(selection: selection, objective: objective.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var scopeCurrent: Bool { env.session.workspaceOwner == owner }
    private var problem: String? {
        if !ContactResearchAccess.canRun(env.session) { return "Starting research needs a role that can manage contacts, in a workspace that isn't paused." }
        if !scopeCurrent { return "The workspace or account changed since these contacts were selected, so nothing will be sent. Select them again." }
        if count == 0 && !allMatching { return "No contacts are selected." }
        if count > ContactResearchAccess.maxBatch {
            return "Research takes up to \(ContactResearchAccess.maxBatch.formatted()) contacts at a time. Narrow the selection and try again."
        }
        return nil
    }

    var body: some View {
        Group {
            Section {
                LabeledContent("Contacts", value: phrase)
                Text(allMatching
                     ? "Every contact matching your search when it's queued\(excluded > 0 ? ", minus the \(excluded.formatted()) you unticked" : ""). The number is an estimate; more than \(ContactResearchAccess.maxBatch.formatted()) at that point is refused, not trimmed."
                     : "Exactly the contacts you chose. Contacts deleted before it's queued are skipped.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: { Text("Research") }

            if let queued {
                Section {
                    Label(queuedText(queued), systemImage: "checkmark.circle").foregroundStyle(WTheme.positive)
                    Text("Runs finish in the background, a few at a time. Each contact's findings appear in its Research page.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    TextField("Optional focus, e.g. recent funding or hiring", text: $objective, axis: .vertical)
                        .lineLimit(1...4)
                        .disabled(sending)
                } header: { Text("Focus") } footer: {
                    Text("\(ContactResearchAccess.privacyNote) \(ContactResearchAccess.costNote(env.session.aiMetered))" + (env.session.aiMetered == false ? "" : " Queuing checks that the balance can fund at least one run; later runs can fail if the balance runs out or the AI usage limit is reached."))
                }
                Section {
                    if let problem {
                        Text(problem).font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    if let outcome {
                        Label(outcome.message, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    if pending != nil, !sending {
                        if canResend {
                            Button("Send the same request again", systemImage: "arrow.uturn.forward") { send(retry: true) }
                                .frame(minHeight: 44)
                        }
                        Button("Queue a new batch…") { confirmNew = true }.frame(minHeight: 44)
                    } else {
                        Button {
                            confirm = true
                        } label: {
                            HStack {
                                if sending { ProgressView() }
                                Text(sending ? "Queuing…" : "Queue research for \(phrase)")
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(problem != nil || sending)
                    }
                }
            }
        }
        .confirmationDialog("Research \(phrase)?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Queue research") { send(retry: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each contact is researched separately. \(ContactResearchAccess.costNote(env.session.aiMetered)) Nothing is sent to any contact.")
        }
        .confirmationDialog("Queue a separate batch?", isPresented: $confirmNew, titleVisibility: .visible) {
            Button("Queue a new batch") { pending = nil; outcome = nil; send(retry: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(env.session.aiMetered == false ? "The earlier request may already have queued these contacts. A new batch researches them again." : "The earlier request may already have queued these contacts. A new batch researches and charges them again.")
        }
        .onChange(of: env.session.workspaceOwner) { _, now in
            // Nothing confirmed in one workspace or account is resent in another.
            if now != owner { confirm = false; confirmNew = false }
        }
    }

    private func queuedText(_ n: Int) -> String {
        if n == 0 { return "Nothing was queued. These contacts may have been deleted." }
        let base = "Queued research for \(n.formatted()) contact\(n == 1 ? "" : "s")."
        guard !allMatching, n < count else { return base }
        return base + " \((count - n).formatted()) couldn't be queued (deleted or no longer in this workspace)."
    }

    /// The uncertain request can be sent again with its key to ask for its answer.
    private var canResend: Bool {
        guard let pending, pending.fresh, pending.matches(Self.path, request) else { return false }
        if case .unknown? = outcome { return false }
        return true
    }

    private func send(retry: Bool) {
        guard !sending, problem == nil else { return }
        sending = true
        let body = request
        let retrying = pending != nil
        Task {
            defer { sending = false }
            let intent: ContactKeyedPost
            if let pending {
                // An uncertain batch is never silently replaced by a changed or expired one.
                guard retry, pending.matches(Self.path, body) else { outcome = .unknown(ContactKeyedError.changed.localizedDescription); return }
                guard pending.fresh else { outcome = .unknown(ContactKeyedError.expired.localizedDescription); return }
                intent = pending
            } else {
                let identity = await env.api.identity
                do { intent = try ContactKeyedPost.make(Self.path, body, session: env.session, identity: identity) } catch {
                    outcome = .moved(error.localizedDescription)
                    return
                }
                guard intent.owner == owner else { outcome = .moved(WorkspaceAsk<Void>.outdated); return }
            }
            pending = intent
            outcome = nil
            do {
                let answer: WorkspaceValue = try await intent.send(env.session, timeout: 120)
                guard env.session.workspaceOwner == owner else { return }
                guard let n = answer.record.keyedCount("queued") else {
                    outcome = .unknown(ContactKeyedPost.unreadable + " Check each contact's Research page.")
                    onQueued()
                    return
                }
                pending = nil
                withAnimation(.snappy) { queued = n }
                onQueued()
            } catch {
                guard env.session.workspaceOwner == owner else { return }
                let result = ContactResearchOutcome.after(error, retrying: retrying)
                outcome = result
                if !result.keepsIntent { pending = nil }
                if result.keepsIntent { onQueued() }
            }
        }
    }
}

/// The selection bar's Research action: the frozen target in a sheet.
struct ContactBatchResearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: ContactActionTarget
    var onQueued: @MainActor () -> Void = {}

    var body: some View {
        NavigationStack {
            Form {
                ContactBatchResearchForm(selection: target.selection, count: target.count, owner: target.owner, onQueued: onQueued)
            }
            .navigationTitle("Research contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDragIndicator(.visible)
    }
}

/// Contact data's "Research a group": pick contacts, then queue them with the same form.
struct ContactResearchGroupView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var ids: [String] = []
    @State private var names: [String: String] = [:]

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    WorkspacePicker(title: "Contacts", source: .contacts, multiple: true, selected: $ids, names: $names)
                } label: {
                    LabeledContent("Contacts", value: ids.isEmpty ? "Choose" : "\(ids.count.formatted()) chosen")
                }
            } footer: {
                Text("Pick up to \(ContactResearchAccess.maxBatch.formatted()) contacts. To research everyone matching a search, select them in Contacts and choose Research.")
            }
            if let owner = env.session.workspaceOwner, !ids.isEmpty {
                ContactBatchResearchForm(selection: ContactSelection(contacts: ids), count: ids.count, owner: owner)
                    .id(ids)
            }
        }
        .navigationTitle("Research a group")
        .onChange(of: env.session.workspaceOwner) { ids = []; names = [:] }
    }
}
