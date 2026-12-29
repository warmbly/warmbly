import SwiftUI

/// Shared rules and wording for the Review screens (internal/app/leadreview).
enum CampaignReview {
    /// leadreview.MaxBatch: the most contact_ids one approve, reopen or write call names.
    static let batch = 500
    /// leadreview.WritePassSize: how many leads one write pass handles.
    static let passSize = 10

    static func chunks(_ ids: [String]) -> [[String]] {
        stride(from: 0, to: ids.count, by: batch).map { Array(ids[$0..<min($0 + batch, ids.count)]) }
    }

    static func field(_ raw: String) -> String {
        switch raw {
        case "FirstName": "first name"
        case "LastName": "last name"
        case "Company": "company"
        case "Phone": "phone"
        default: raw.workspaceLabel.lowercased()
        }
    }

    static func fields(_ raw: [String]) -> String {
        raw.map(field).formatted(.list(type: .or))
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "waiting": "Waiting for approval"
        case "ready": "Ready to start"
        case "held": "Paused"
        case "started": "Already emailed"
        case "all": "All leads"
        default: raw.workspaceLabel
        }
    }

    /// What the review state means for sending, in words.
    static func meaning(_ raw: String) -> String {
        switch raw {
        case "waiting": "Nothing is sent to this lead until someone approves it."
        case "ready": "The first email goes out on the campaign's schedule while the campaign runs."
        case "held": "Paused for this lead. Nothing is sent until the pause ends."
        case "started": "The first email went out. Follow-ups go out on their own."
        default: ""
        }
    }

    static func name(_ lead: WorkspaceDocument) -> String {
        let person = [lead.text("first_name"), lead.text("last_name")].map(\.trimmedField).filter { !$0.isEmpty }.joined(separator: " ")
        return person.isEmpty ? lead.text("email", "Lead") : person
    }

    static func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
    }

    static func decimal(_ value: WorkspaceValue?) -> Decimal? {
        if case .number(let number) = value { return number }
        return nil
    }

    static func money(_ value: Decimal) -> String {
        value.formatted(.currency(code: "USD"))
    }

    static func date(_ raw: String) -> String? {
        CampaignDates.instant(raw)?.formatted(date: .abbreviated, time: .shortened)
    }

    /// The server's word for why an AI write could not run, without any link to add funds.
    static func aiRefusal(_ code: String?) -> String? {
        switch code {
        case "insufficient_credits":
            "The workspace's AI balance ran out. What was written is kept. Funds are added by a billing admin outside this app."
        case "usage_cap_exceeded":
            "The workspace reached its AI spend limit. What was written is kept."
        case "ai_unavailable":
            "This instance has no AI provider set up, so the AI part can't be written. It is written when the email sends once one is connected."
        default: nil
        }
    }
}

/// What the member may do on Review. Every review route is outside the restricted allowlist.
@MainActor
struct CampaignReviewAccess {
    let session: SessionStore
    private var base: CampaignAccess { CampaignAccess(session: session) }

    var read: Bool { base.readExtras }
    /// The lead lists and each lead's emails also need view_contacts (readContacts on the route).
    var readLeads: Bool { base.readLeads }
    /// POST /review/approve takes send_campaigns.
    var approve: Bool { !session.restricted && session.canAct(.sendCampaigns) }
    /// PUT /review and POST /review/reopen take manage_campaigns.
    var manage: Bool { base.holdLeads }
    /// Turning review off approves every waiting lead, so it also takes send_campaigns.
    var turnOff: Bool { manage && approve }
    /// Personalizing one lead's email.
    var edit: Bool { base.editLeadCopies }
    /// POST /review/write takes manage_campaigns and use_ai.
    var writeBulk: Bool { base.useAI }
    /// The per-lead write also reads the contact.
    var writeLead: Bool { base.useAI && session.can(.viewContacts) }
}

/// AI writes running now, so a bulk run and a single lead's write never overlap or charge twice.
@MainActor
@Observable
final class CampaignAIWriteRuns {
    static let shared = CampaignAIWriteRuns()
    private(set) var campaigns: Set<String> = []
    private(set) var leads: Set<String> = []

    static func key(_ campaign: String, _ contact: String, _ step: String) -> String { "\(campaign):\(contact):\(step)" }

    func busy(campaign: String) -> Bool {
        campaigns.contains(campaign) || leads.contains { $0.hasPrefix(campaign + ":") }
    }

    func busy(campaign: String, contact: String, step: String) -> Bool {
        campaigns.contains(campaign) || leads.contains(Self.key(campaign, contact, step))
    }

    func claim(campaign: String) -> Bool {
        guard !busy(campaign: campaign) else { return false }
        campaigns.insert(campaign)
        return true
    }

    func release(campaign: String) { campaigns.remove(campaign) }

    func claim(lead key: String, campaign: String) -> Bool {
        guard !campaigns.contains(campaign), !leads.contains(key) else { return false }
        leads.insert(key)
        return true
    }

    func release(lead key: String) { leads.remove(key) }
}

/// One confirmed AI write: the step, the exact leads or the live rule, and who chose it where.
struct CampaignAIWritePlan: Identifiable, Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        /// Every lead not yet emailed whose copy is missing when each pass runs, whatever the list shows.
        case everyone
        /// Only leads waiting for review when each pass runs.
        case waiting
        /// Exactly these leads, sorted, as they were selected.
        case selected([String])
    }

    let id = UUID()
    let campaignID: String
    let stepID: String
    let scope: Scope
    let owner: WorkspaceOwner
    /// Leads expected to need copy when it was planned; the live rules may find more or fewer.
    let leads: Int
    /// The server's per-lead estimate times `leads`, when the server gave one.
    let estimate: Decimal?
    var singlePass = false
    var startChunk = 0
    var startAfter = ""

    var chunks: [[String]] {
        if case .selected(let ids) = scope { return CampaignReview.chunks(ids) }
        return [[]]
    }

    var title: String {
        switch scope {
        case .everyone: singlePass ? "Write the next pass" : "Write all now"
        case .waiting: "Write for waiting leads"
        case .selected(let ids): "Write for \(CampaignReview.plural(ids.count, "selected lead"))"
        }
    }

    /// The confirmation, with its cost sentences matched to whether this server meters AI.
    func message(metered: Bool?) -> String {
        var parts: [String] = []
        switch scope {
        case .everyone where singlePass:
            parts.append("Write the first email's AI copy for the next \(CampaignReview.passSize) leads still missing it.")
        case .everyone:
            parts.append("Write the first email's AI copy for every lead not yet emailed that is still missing it, across the whole campaign, whatever the list is filtered to. About \(CampaignReview.plural(leads, "lead")) need it now; leads added while it runs are included.")
        case .waiting:
            parts.append("Write the first email's AI copy for leads waiting for review that are still missing it, whichever are waiting as it runs. At most \(CampaignReview.plural(leads, "lead")) at the last count.")
        case .selected(let ids):
            parts.append("Write the first email's AI copy for exactly the \(CampaignReview.plural(ids.count, "lead")) you selected. Any that already have it, or were emailed, are skipped\(metered == false ? "" : " and not charged").")
        }
        if let estimate, estimate > 0, let cost = WorkspaceAICost.charge(metered, "it uses about \(CampaignReview.money(estimate)) of the workspace's AI balance, by estimate.") {
            parts.append(cost)
        }
        if let cost = WorkspaceAICost.charge(metered, "it is metered like writing it at send time and not charged again when it sends.") {
            parts.append(cost)
        } else {
            parts.append(WorkspaceAICost.unmetered)
        }
        parts.append("It runs \(CampaignReview.passSize) leads per pass and you can stop between passes; what is written is kept.")
        return parts.joined(separator: " ")
    }

    /// The same intent from where it stopped, for a new confirmation; nothing continues without one.
    func resumed(chunk: Int, after: String, leads remaining: Int, perLead: Decimal?) -> CampaignAIWritePlan {
        var next = CampaignAIWritePlan(campaignID: campaignID, stepID: stepID, scope: scope, owner: owner,
                                       leads: remaining, estimate: perLead.map { $0 * Decimal(remaining) })
        next.singlePass = singlePass
        next.startChunk = chunk
        next.startAfter = after
        return next
    }

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// The server's estimate for every pending lead divided out, for a partial plan.
    static func perLead(_ ai: WorkspaceDocument) -> Decimal? {
        guard let total = CampaignReview.decimal(ai["estimated_cost_usd"]), ai.int("pending") > 0 else { return nil }
        return total / Decimal(ai.int("pending"))
    }
}

/// Runs a confirmed plan pass by pass along the server's cursor; never starts itself or resumes after a stop or failure without reconfirming.
@MainActor
@Observable
final class CampaignAIWriter {
    enum Phase: Equatable {
        case idle, running, stopping, finished
        case stopped(String)
        case failed(String)
    }

    private(set) var plan: CampaignAIWritePlan?
    private(set) var phase: Phase = .idle
    private(set) var written = 0
    private(set) var failed = 0
    private(set) var remaining: Int?
    private(set) var passes = 0
    /// What continuing would do, offered only after a stop; it is confirmed like any other plan.
    private(set) var resume: CampaignAIWritePlan?
    @ObservationIgnored private var perLead: Decimal?
    @ObservationIgnored private var chunk = 0
    @ObservationIgnored private var cursor = ""
    @ObservationIgnored private var passLimit = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    var running: Bool { phase == .running || phase == .stopping }

    func start(_ plan: CampaignAIWritePlan, perLead: Decimal?, api: APIClient, session: SessionStore) {
        guard !running else { return }
        guard plan.owner == session.workspaceOwner, !session.isSwitchingOrganization else {
            reset(plan)
            phase = .failed(WorkspaceAsk<Void>.outdated)
            return
        }
        guard CampaignAIWriteRuns.shared.claim(campaign: plan.campaignID) else {
            reset(plan)
            phase = .failed("AI copy is already being written for this campaign. Wait for that to finish first.")
            return
        }
        reset(plan)
        self.perLead = perLead
        chunk = plan.startChunk
        cursor = plan.startAfter
        let ids: Int = if case .selected(let all) = plan.scope { all.count } else { plan.leads }
        // A live rule can grow while it runs; this bounds a server that never says it is done.
        passLimit = max(20, ids / CampaignReview.passSize * 2 + plan.chunks.count * 3 + 10)
        phase = .running
        task = Task { [weak self] in
            let identity = await api.identity
            while !Task.isCancelled {
                // Closing Review ends the run after the pass in flight; what it wrote is kept.
                guard let writer = self else { return }
                let more = await WorkspaceContext.$identity.withValue(identity) {
                    await WorkspaceContext.$owner.withValue(plan.owner) { await writer.pass(plan, api: api) }
                }
                if !more { return }
            }
        }
    }

    /// Stops after the pass in flight.
    func stop() {
        guard phase == .running else { return }
        phase = .stopping
    }

    /// The member or workspace changed: nothing more is sent for it.
    func abandon() {
        guard running else { return }
        task?.cancel()
        end(.stopped("The workspace or account changed, so writing stopped. What was written is kept."), offerResume: false)
    }

    func dismiss() {
        guard !running else { return }
        phase = .idle
        plan = nil
        resume = nil
    }

    private func reset(_ plan: CampaignAIWritePlan) {
        self.plan = plan
        written = 0
        failed = 0
        remaining = nil
        passes = 0
        resume = nil
    }

    private func laterChunks(_ plan: CampaignAIWritePlan) -> Int {
        plan.chunks.dropFirst(chunk + 1).reduce(0) { $0 + $1.count }
    }

    private func pass(_ plan: CampaignAIWritePlan, api: APIClient) async -> Bool {
        guard !Task.isCancelled, running else { return false }
        if phase == .stopping {
            end(.stopped("Stopped. What was written is kept."), offerResume: true)
            return false
        }
        let chunks = plan.chunks
        guard chunk < chunks.count else {
            end(.finished, offerResume: false)
            return false
        }
        var body: WorkspaceDocument = ["step_id": .string(plan.stepID)]
        switch plan.scope {
        case .everyone: break
        case .waiting: body["waiting_only"] = .bool(true)
        case .selected: body["contact_ids"] = .strings(chunks[chunk])
        }
        if !cursor.isEmpty { body["after"] = .string(cursor) }

        let result: WorkspaceDocument
        do {
            result = try await api.change(.post, "campaigns/\(plan.campaignID)/review/write", body).record
        } catch {
            guard !Task.isCancelled, running else { return false }
            let code = (error as? APIError)?.code
            if let refusal = CampaignReview.aiRefusal(code) {
                end(.stopped(refusal), offerResume: code != "ai_unavailable")
            } else {
                end(.failed("\(error.localizedDescription) The last pass may have written some copy before its answer was lost. Reload to see where it stands before writing more."), offerResume: true)
            }
            return false
        }
        guard !Task.isCancelled, running else { return false }
        passes += 1
        let wrote = result.int("written"), missed = result.int("failed"), left = result.int("remaining")
        let next = result.text("next"), stopped = result.text("stopped")
        written += wrote
        failed += missed
        remaining = left + laterChunks(plan)

        if !stopped.isEmpty {
            // A stopped pass resumes where it began (the server hands that cursor back).
            if !next.isEmpty { cursor = next }
            end(.stopped(CampaignReview.aiRefusal(stopped) ?? "The server stopped writing (\(stopped.workspaceLabel)). What was written is kept."), offerResume: true)
            return false
        }
        if plan.singlePass {
            if !next.isEmpty { cursor = next }
            end(.finished, offerResume: false)
            return false
        }
        if left == 0 {
            chunk += 1
            cursor = ""
            if chunk >= chunks.count {
                end(.finished, offerResume: false)
                return false
            }
            return true
        }
        if wrote + missed == 0 {
            end(.failed("The last pass wrote nothing although \(CampaignReview.plural(left, "lead")) are left, so it stopped instead of asking again."), offerResume: false)
            return false
        }
        if next.isEmpty || next == cursor {
            end(.failed("The server did not move past the leads it tried, so writing stopped instead of repeating them."), offerResume: false)
            return false
        }
        if passes >= passLimit {
            end(.failed("Writing stopped after \(passes) passes, more than this many leads should take. Reload to see where it stands."), offerResume: true)
            return false
        }
        cursor = next
        if phase == .stopping {
            end(.stopped("Stopped. What was written is kept."), offerResume: true)
            return false
        }
        return true
    }

    private func end(_ phase: Phase, offerResume: Bool) {
        if let plan {
            CampaignAIWriteRuns.shared.release(campaign: plan.campaignID)
            if offerResume, let remaining, remaining > 0 {
                resume = plan.resumed(chunk: chunk, after: cursor, leads: remaining, perLead: perLead)
            }
        }
        task = nil
        self.phase = phase
        // Summary, lists and every open lead copy read again.
        NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
    }
}

/// Progress and the way to stop, pinned to the bottom of Review so it stays in reach while scrolling.
struct CampaignAIWriteStatus: View {
    @Environment(AppEnvironment.self) private var env
    let writer: CampaignAIWriter
    @State private var asked: CampaignAIWritePlan?

    var body: some View {
        if writer.phase != .idle, let plan = writer.plan {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label(headline, systemImage: writer.running ? "sparkles" : icon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tone)
                    Spacer(minLength: 8)
                    Text(plan.title).font(.footnote).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                }
                if let remaining = writer.remaining, writer.written + remaining > 0 {
                    ProgressView(value: Double(writer.written), total: Double(writer.written + remaining))
                        .accessibilityLabel("AI copy written")
                        .accessibilityValue("\(writer.written) of \(writer.written + remaining)")
                } else if writer.running {
                    ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(counts).font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(WTheme.ink).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 8) {
                    if writer.running {
                        Button(writer.phase == .stopping ? "Stopping after this pass" : "Stop", systemImage: "stop.circle") { writer.stop() }
                            .disabled(writer.phase == .stopping)
                    } else {
                        if let resume = writer.resume {
                            Button("Continue…", systemImage: "arrow.clockwise") { asked = resume }
                        }
                        Button("Reload", systemImage: "arrow.triangle.2.circlepath") {
                            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
                        }
                        Spacer(minLength: 0)
                        Button("Dismiss") { writer.dismiss() }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 44)
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color(.separator).opacity(0.35)))
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .frame(maxWidth: 640)
            .accessibilityElement(children: .contain)
            .confirmationDialog(asked?.title ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                                titleVisibility: .visible, presenting: asked) { plan in
                Button("Write for \(CampaignReview.plural(plan.leads, "lead"))") {
                    asked = nil
                    writer.start(plan, perLead: plan.leads > 0 ? plan.estimate.map { $0 / Decimal(plan.leads) } : nil,
                                 api: env.api, session: env.session)
                }
                Button("Cancel", role: .cancel) {}
            } message: { plan in
                Text("Continue from where it stopped. " + plan.message(metered: env.session.aiMetered))
            }
            .onChange(of: env.session.currentOrgID) { asked = nil }
        }
    }

    private var headline: String {
        switch writer.phase {
        case .running: "Writing AI copy"
        case .stopping: "Stopping after this pass"
        case .finished: "AI copy written"
        case .stopped: "Writing stopped"
        case .failed: "Writing did not finish"
        case .idle: ""
        }
    }

    private var icon: String {
        switch writer.phase {
        case .finished: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        default: "pause.circle"
        }
    }

    private var tone: Color {
        switch writer.phase {
        case .failed: WTheme.negative
        case .stopped: WTheme.warning
        case .finished: WTheme.positive
        default: WTheme.ink
        }
    }

    private var counts: String {
        var parts = ["\(writer.written.formatted()) written"]
        if writer.failed > 0 { parts.append("\(writer.failed.formatted()) could not be written") }
        if let remaining = writer.remaining { parts.append("\(remaining.formatted()) left") }
        parts.append(CampaignReview.plural(writer.passes, "pass", "passes"))
        return parts.joined(separator: " · ")
    }

    private var detail: String? {
        switch writer.phase {
        case .stopped(let why), .failed(let why): why
        case .finished where writer.failed > 0:
            "\(CampaignReview.plural(writer.failed, "lead")) could not be written now. Their copy is written when the email sends."
        default: nil
        }
    }
}

/// Chooses what "Write all now" covers, with the server's estimate, before anything is charged.
struct CampaignAIWriteAllSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let campaignID: String
    /// The summary as it was when the sheet opened; the plan is frozen from it.
    let summary: WorkspaceDocument
    let writer: CampaignAIWriter
    @State private var waitingOnly = false

    private var ai: WorkspaceDocument { summary.object("ai") }
    private var waiting: Int { summary.object("counts").int("waiting") }
    private var offerWaiting: Bool { summary.flag("review_leads") && waiting > 0 }

    private var plan: CampaignAIWritePlan? {
        guard let owner = env.session.workspaceOwner else { return nil }
        let stepID = ai.text("step_id")
        guard !stepID.isEmpty else { return nil }
        let per = CampaignAIWritePlan.perLead(ai)
        let leads = waitingOnly ? min(waiting, ai.int("pending")) : ai.int("pending")
        return CampaignAIWritePlan(campaignID: campaignID, stepID: stepID, scope: waitingOnly ? .waiting : .everyone,
                                   owner: owner, leads: leads, estimate: per.map { $0 * Decimal(leads) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Missing copy now", value: CampaignReview.plural(ai.int("pending"), "lead"))
                    LabeledContent("Already written", value: CampaignReview.plural(ai.int("written"), "lead"))
                    LabeledContent("AI blocks in the first email", value: ai.int("blocks").formatted())
                    if env.session.aiMetered == false {
                        EmptyView()
                    } else if let total = CampaignReview.decimal(ai["estimated_cost_usd"]) {
                        LabeledContent("Server estimate for all", value: CampaignReview.money(total))
                    } else {
                        LabeledContent("Server estimate", value: "Not available")
                    }
                } header: { Text("First email") } footer: {
                    Text("Only the first email's AI copy is written ahead. Later emails are written when they send.")
                }
                if offerWaiting {
                    Section {
                        Picker("Leads", selection: $waitingOnly) {
                            Text("Every lead not yet emailed").tag(false)
                            Text("Only leads waiting for review").tag(true)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } header: { Text("Which leads") }
                }
                if let plan {
                    Section {
                        Text(plan.message(metered: env.session.aiMetered)).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    } footer: {
                        Text("Leads are chosen by the server as each pass runs, so this does not follow the list's search or filters.")
                    }
                    Section {
                        Button {
                            guard plan.owner == env.session.workspaceOwner else { return }
                            writer.start(plan, perLead: CampaignAIWritePlan.perLead(ai), api: env.api, session: env.session)
                            dismiss()
                        } label: {
                            Label(plan.estimate.map { "Write for \(CampaignReview.plural(plan.leads, "lead")), about \(CampaignReview.money($0))" }
                                  ?? "Write for \(CampaignReview.plural(plan.leads, "lead"))", systemImage: "sparkles")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .disabled(writer.running || plan.leads == 0 || CampaignAIWriteRuns.shared.busy(campaign: campaignID))
                    }
                } else {
                    Section { Text("The first email has no AI blocks to write.").foregroundStyle(WTheme.inkSecondary) }
                }
            }
            .navigationTitle("Write all now")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onChange(of: env.session.currentOrgID) { dismiss() }
        }
    }
}
