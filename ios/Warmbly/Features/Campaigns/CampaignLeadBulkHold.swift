import SwiftUI

// MARK: - Target

/// Ticked leads frozen at tap for a bulk pause or resume, with the campaign, member and access they were chosen under.
struct CampaignLeadHoldTarget: Identifiable {
    enum Kind { case pause, resume }

    struct Lead: Hashable, Sendable {
        let id: String
        let name: String
    }

    let id = UUID()
    let kind: Kind
    let campaignID: String
    let campaignName: String
    let leads: [Lead]
    let owner: WorkspaceOwner
    let access: String

    /// `handler.BulkLeadMax`: the most leads one bulk read, pause or resume names.
    static let bulkMax = 500

    /// Whether the member, workspace and access it was frozen under are still the open ones.
    @MainActor func current(_ session: SessionStore) -> Bool {
        session.workspaceOwner == owner && session.shellIdentity == access && !session.isSwitchingOrganization
            && CampaignAccess(session: session).holdLeads
    }

    /// Why ticked rows can't go to a bulk hold as they are, or nil when 1...500 explicit leads are ticked.
    static func refusal(count: Int, allMatching: Bool) -> String? {
        if allMatching {
            return "Pause and resume work on ticked leads only, not on every match of a search. Choose Select loaded, or narrow the list and tick up to \(bulkMax) leads."
        }
        if count == 0 { return "Tick the leads to pause or resume first." }
        if count > bulkMax {
            return "Pause and resume take up to \(bulkMax) leads at a time and you ticked \(count.formatted()). Untick some or narrow the list, then try again. Nothing was changed."
        }
        return nil
    }
}

// MARK: - Fresh state

/// One lead's sending state as GET .../hold?effective=true answered it just now.
enum CampaignLeadHoldState {
    case free
    case held(WorkspaceDocument)
    case waiting(CampaignLeadHoldSection.Kind, WorkspaceDocument)
    case gone
    case unreadable(String)

    init(hold: WorkspaceDocument) {
        if hold.isEmpty { self = .free; return }
        let kind = CampaignLeadHoldSection.Kind(hold)
        self = kind.resumable ? .held(hold) : .waiting(kind, hold)
    }

    var hold: WorkspaceDocument? {
        switch self {
        case let .held(hold), let .waiting(_, hold): hold
        default: nil
        }
    }

    /// A hold set by something other than a member, which a resume or a new pause would end or replace.
    var automatic: Bool {
        guard case let .held(hold) = self else { return false }
        return ["out_of_office", "crm", "cc", "inbox_tagging"].contains(hold.text("source"))
    }

    /// The same reviewed state: free stays free, and a hold matches field for field as the server sent it.
    func same(as other: Self?) -> Bool {
        switch (self, other) {
        case (.free, .free?): true
        case let (.held(a), .held(b)?), let (.waiting(_, a), .waiting(_, b)?): a == b
        default: false
        }
    }
}

/// Reads every lead's effective hold under `owner`, batched where the server supports it, else a few GETs at a time.
enum CampaignLeadHoldReader {
    struct Snapshot {
        var states: [String: CampaignLeadHoldState]
        /// The server answered the batch read, so its bulk pause and resume also honour `expected_holds`.
        var guarded: Bool
    }

    private enum Batch {
        case answered([String: CampaignLeadHoldState])
        case unsupported
    }

    private enum Read: Sendable {
        case hold(WorkspaceDocument)
        case missing
        case denied(String)
        case failed(String)
    }

    static let concurrency = 6

    struct AccessLost: Error {
        let message: String
    }

    @MainActor
    static func read(_ api: APIClient, owner: WorkspaceOwner, campaignID: String, ids: [String],
                     progress: @escaping @MainActor (Int) -> Void) async throws -> Snapshot {
        let batch = try await WorkspaceContext.$owner.withValue(owner) {
            try await Self.batch(api, campaignID: campaignID, ids: ids)
        }
        if case let .answered(states) = batch {
            progress(ids.count)
            return Snapshot(states: states, guarded: true)
        }
        // Only a server without the batch read gets here; it is read the way it always was.
        return Snapshot(states: try await each(api, owner: owner, campaignID: campaignID, ids: ids, progress: progress),
                        guarded: false)
    }

    /// POST .../leads/bulk/holds; a 404 or 405 means a server from before it, and nothing else falls back.
    @MainActor
    private static func batch(_ api: APIClient, campaignID: String, ids: [String]) async throws -> Batch {
        let answer: WorkspaceDocument
        do {
            answer = try await api.change(.post, "campaigns/\(campaignID)/leads/bulk/holds", ["contact_ids": .strings(ids)]).record
        } catch let error as APIError {
            switch error {
            case let .server(status, _) where status == 404 || status == 405: return .unsupported
            case .unauthorized: throw AccessLost(message: error.localizedDescription)
            case let .server(status, _) where status == 403:
                throw AccessLost(message: "You no longer have access to these leads' sending state, so nothing was changed.")
            default: return .answered(unreadable(ids, error.localizedDescription))
            }
        } catch let error as RequestScopeError {
            throw AccessLost(message: error.localizedDescription)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .answered(unreadable(ids, error.localizedDescription))
        }
        // An answer about another campaign says nothing about these leads.
        guard case let .string(answeredCampaign)? = answer["campaign_id"],
              answeredCampaign.lowercased() == campaignID.lowercased() else {
            return .answered(unreadable(ids, "Warmbly's answer named a different campaign, so it can't be trusted."))
        }
        var answered: [String: CampaignLeadHoldState] = [:]
        for row in answer.rows("results") {
            guard case let .string(rawID)? = row["contact_id"], !rawID.isEmpty else { continue }
            let key = rawID.lowercased()
            let state: CampaignLeadHoldState
            switch (row["lead"], row["hold"]) {
            case (.bool(true)?, let hold): state = holdState(hold)
            // A lead that isn't one can't carry a hold; both together contradict each other.
            case (.bool(false)?, nil), (.bool(false)?, .null?): state = .gone
            default: state = .unreadable("Warmbly's answer for this lead couldn't be read.")
            }
            // Two answers for one lead can't be trusted either way.
            answered[key] = answered[key] == nil ? state : .unreadable("Warmbly answered twice for this lead.")
        }
        var out: [String: CampaignLeadHoldState] = [:]
        for id in ids {
            out[id] = answered[id.lowercased()] ?? .unreadable("Warmbly didn't report on this lead.")
        }
        return .answered(out)
    }

    /// A lead's hold as the batch read sent it: absent or null is free, anything but a well-formed hold is unreadable.
    private static func holdState(_ value: WorkspaceValue?) -> CampaignLeadHoldState {
        let invalid = CampaignLeadHoldState.unreadable("Warmbly's answer for this lead's hold couldn't be read.")
        switch value {
        case nil, .null?: return .free
        case let .object(hold)?:
            guard case let .string(since)? = hold["since"], !since.isEmpty else { return invalid }
            for key in ["until", "reason", "source"] {
                switch hold[key] {
                case nil, .null?, .string?: continue
                default: return invalid
                }
            }
            return CampaignLeadHoldState(hold: hold)
        default: return invalid
        }
    }

    private static func unreadable(_ ids: [String], _ text: String) -> [String: CampaignLeadHoldState] {
        var out: [String: CampaignLeadHoldState] = [:]
        for id in ids { out[id] = .unreadable(text) }
        return out
    }

    @MainActor
    private static func each(_ api: APIClient, owner: WorkspaceOwner, campaignID: String, ids: [String],
                             progress: @escaping @MainActor (Int) -> Void) async throws -> [String: CampaignLeadHoldState] {
        var out: [String: CampaignLeadHoldState] = [:]
        var denied: String?
        try await WorkspaceContext.$owner.withValue(owner) {
            await withTaskGroup(of: (String, Read).self) { group in
                var next = 0
                while next < min(concurrency, ids.count) {
                    let id = ids[next]
                    next += 1
                    group.addTask { (id, await fetch(api, campaignID: campaignID, contactID: id)) }
                }
                while let (id, read) = await group.next() {
                    switch read {
                    case let .hold(hold): out[id] = CampaignLeadHoldState(hold: hold)
                    case .missing: out[id] = .gone
                    case let .failed(text): out[id] = .unreadable(text)
                    case let .denied(text):
                        denied = text
                        group.cancelAll()
                    }
                    progress(out.count)
                    if denied == nil, next < ids.count {
                        let id = ids[next]
                        next += 1
                        group.addTask { (id, await fetch(api, campaignID: campaignID, contactID: id)) }
                    }
                }
            }
            try Task.checkCancellation()
        }
        if let denied { throw AccessLost(message: denied) }
        return out
    }

    private static func fetch(_ api: APIClient, campaignID: String, contactID: String) async -> Read {
        do {
            let value: WorkspaceValue = try await api.get("campaigns/\(campaignID)/leads/\(contactID)/hold",
                                                          query: ["effective": "true"])
            return .hold(value.record.object("hold"))
        } catch let error as APIError {
            switch error {
            case .unauthorized: return .denied(error.localizedDescription)
            case let .server(status, _) where status == 403:
                return .denied("You no longer have access to these leads' sending state, so nothing was changed.")
            case let .server(status, _) where status == 404: return .missing
            default: return .failed(error.localizedDescription)
            }
        } catch let error as RequestScopeError {
            return .denied(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Sheet

/// A frozen bulk pause or resume checked against fresh holds, reported per lead; a lost answer is re-read, never resent.
struct CampaignLeadBulkHoldSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let target: CampaignLeadHoldTarget
    /// Called after the server accepted the call or its answer was lost, so the list refreshes.
    let onChanged: @MainActor () async -> Void

    private enum Phase {
        case checking(Int)
        case review
        case denied(String)
        case finished(Outcome)
        case unknown(String)
        /// The server refused the write before changing anything; only a fresh check moves on.
        case refused(String)
    }

    struct Outcome {
        var done: [CampaignLeadHoldTarget.Lead]
        /// Resumed rows the fresh read still finds held (review that started meanwhile, a new hold).
        var stillHeld: [(CampaignLeadHoldTarget.Lead, String)]
        var failed: [(CampaignLeadHoldTarget.Lead, String)]
        /// Resumed rows the server accepted whose state after couldn't be read.
        var unconfirmed: [CampaignLeadHoldTarget.Lead] = []
        /// Resumed rows that were no longer leads of the campaign when read after.
        var gone: [CampaignLeadHoldTarget.Lead] = []

        var clean: Bool { failed.isEmpty && stillHeld.isEmpty && unconfirmed.isEmpty && gone.isEmpty }
    }

    /// The leads this review covers; a retry of failed rows narrows it.
    @State private var leads: [CampaignLeadHoldTarget.Lead] = []
    @State private var phase: Phase = .checking(0)
    @State private var states: [String: CampaignLeadHoldState] = [:]
    @State private var checkedAt: Date?
    @State private var replaceHolds = false
    @State private var liftAutomatic = false
    @State private var reason = ""
    @State private var dated = false
    @State private var until = Calendar.current.date(byAdding: .day, value: 7, to: .now) ?? .now
    @State private var confirm = false
    @State private var action = WorkspaceAction()
    @State private var checkTask: Task<Void, Never>?
    /// The last review came from the batch read, so the write names each reviewed hold and the server checks it per row.
    @State private var guarded = false
    /// Bumped per check, so a superseded read never lands.
    @State private var checkRun = 0

    private var pausing: Bool { target.kind == .pause }
    /// A review older than this is read again before anything is sent.
    private static let freshFor: TimeInterval = 120

    var body: some View {
        NavigationStack {
            List { content }
                .listStyle(.insetGrouped)
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(pausing ? "Pause leads" : "Resume leads")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isFinished ? "Done" : "Cancel") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .confirmationDialog(confirmTitle, isPresented: $confirm, titleVisibility: .visible) {
            Button(pausing ? "Pause \(included.count) lead\(included.count == 1 ? "" : "s")" : "Resume \(included.count) lead\(included.count == 1 ? "" : "s")",
                   role: pausing ? nil : .destructive) { send() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
        .task {
            guard leads.isEmpty else { return }
            leads = target.leads
            check()
        }
        .onChange(of: env.session.shellIdentity) { voidIfMoved() }
        .onChange(of: env.session.currentOrgID) { voidIfMoved() }
        .onChange(of: env.session.user?.id) { voidIfMoved() }
        .onDisappear { checkTask?.cancel() }
    }

    private var isFinished: Bool { if case .finished = phase { return true }; return false }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        Section {
            LabeledContent("Campaign", value: target.campaignName)
            LabeledContent("Ticked leads", value: leads.count.formatted())
        } footer: {
            Text(pausing
                 ? "Paused leads stay in the campaign and in your contacts. Nothing is sent to them until the hold ends."
                 : "Resumed leads continue on the campaign schedule from their next step. Resuming never approves a lead waiting for review.")
        }
        switch phase {
        case let .checking(done):
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking \(done.formatted()) of \(leads.count.formatted()) leads")
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            } footer: {
                Text("Each lead's current hold is read before anything is changed.")
            }
        case let .denied(message):
            Section {
                Label(message, systemImage: "lock")
                    .foregroundStyle(WTheme.warning)
            }
        case .review:
            reviewSections
        case let .finished(outcome):
            outcomeSections(outcome)
        case let .unknown(message):
            Section {
                Label(message, systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
                Button("Check these leads again", systemImage: "arrow.clockwise") { check() }
                    .frame(minHeight: 44)
            } footer: {
                Text("The request is not sent again on its own. Checking reads each lead's hold so you can see what applied.")
            }
        case let .refused(message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                Button("Check these leads again", systemImage: "arrow.clockwise") { check() }
                    .frame(minHeight: 44)
            } footer: {
                Text("Nothing was changed and the request is not sent again on its own. Checking reads the server and each lead's current hold so you can review them again.")
            }
        }
    }

    @ViewBuilder
    private var reviewSections: some View {
        if pausing {
            Section {
                TextField("Reason (optional)", text: $reason)
                Toggle("Resume automatically", isOn: $dated)
                if dated {
                    DatePicker("Resume on", selection: $until, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                }
            }
        }
        group(pausing ? "Will be paused" : "Will be resumed", rows: pausing ? free : plainHeld, symbol: pausing ? "pause.circle" : "play.circle")
        if pausing, !replaceable.isEmpty {
            Section {
                Toggle("Replace their holds with this pause", isOn: $replaceHolds)
                    .tint(WTheme.warning)
                ForEach(replaceable, id: \.id) { lead in
                    WorkspaceRow(lead.name, holdLine(lead), symbol: "pause.circle.fill", color: WTheme.warning)
                }
            } header: {
                Text("Already paused (\(replaceable.count))")
            } footer: {
                Text("Pausing replaces each hold with yours. Its reason and end date are lost, and an out-of-office, CRM, tag or CC hold no longer ends on its own. Leave this off to keep them as they are.")
            }
        }
        if !pausing, !automatic.isEmpty {
            Section {
                Toggle("Also lift these holds", isOn: $liftAutomatic)
                    .tint(WTheme.warning)
                ForEach(automatic, id: \.id) { lead in
                    WorkspaceRow(lead.name, holdLine(lead), symbol: "pause.circle.fill", color: WTheme.warning)
                }
            } header: {
                Text("Held automatically (\(automatic.count))")
            } footer: {
                Text(automaticWarning)
            }
        }
        if !pausing, !free.isEmpty {
            group("Not paused, nothing to resume", rows: free, symbol: "minus.circle", color: WTheme.inkTertiary)
        }
        if !waiting.isEmpty {
            Section {
                ForEach(waiting, id: \.id) { lead in
                    WorkspaceRow(lead.name, holdLine(lead), symbol: "hourglass", color: WTheme.inkTertiary)
                }
            } header: {
                Text("Left as they are (\(waiting.count))")
            } footer: {
                Text("Leads waiting for review continue only once someone approves them in Review. Leads whose last send is being confirmed continue on their own.")
            }
        }
        if !unavailable.isEmpty {
            Section {
                ForEach(unavailable, id: \.id) { lead in
                    WorkspaceRow(lead.name, unavailableLine(lead), symbol: "exclamationmark.triangle", color: WTheme.warning)
                }
                Button("Check again", systemImage: "arrow.clockwise") { check() }
                    .frame(minHeight: 44)
            } header: {
                Text("Not included (\(unavailable.count))")
            }
        }
    }

    @ViewBuilder
    private func outcomeSections(_ outcome: Outcome) -> some View {
        Section {
            Label(outcomeHeadline(outcome), systemImage: outcome.clean ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(outcome.clean ? WTheme.positive : WTheme.warning)
        }
        if !outcome.done.isEmpty {
            group(pausing ? "Paused" : "No longer paused", rows: outcome.done, symbol: "checkmark.circle", color: WTheme.positive)
        }
        if !outcome.unconfirmed.isEmpty {
            Section {
                ForEach(outcome.unconfirmed, id: \.id) { lead in
                    WorkspaceRow(lead.name, "Accepted. Its current state couldn't be confirmed.", symbol: "questionmark.circle", color: WTheme.warning)
                }
                Button("Check these leads again", systemImage: "arrow.clockwise") {
                    leads = outcome.unconfirmed
                    check()
                }
                .frame(minHeight: 44)
            } header: {
                Text("Accepted, not confirmed (\(outcome.unconfirmed.count))")
            } footer: {
                Text("Warmbly accepted the resume, but reading them afterwards failed, so it isn't known whether they are sending now. Nothing is sent again.")
            }
        }
        if !outcome.gone.isEmpty {
            group("No longer leads of this campaign", rows: outcome.gone, symbol: "minus.circle", color: WTheme.inkTertiary)
        }
        if !outcome.stillHeld.isEmpty {
            Section("Still held (\(outcome.stillHeld.count))") {
                ForEach(Array(outcome.stillHeld.enumerated()), id: \.offset) { _, item in
                    let (lead, line) = item
                    WorkspaceRow(lead.name, line, symbol: "hourglass", color: WTheme.warning)
                }
            }
        }
        if !outcome.failed.isEmpty {
            Section {
                ForEach(Array(outcome.failed.enumerated()), id: \.offset) { _, item in
                    let (lead, message) = item
                    WorkspaceRow(lead.name, message, symbol: "xmark.octagon", color: WTheme.negative)
                }
                Button("Check the \(outcome.failed.count) that failed", systemImage: "arrow.clockwise") {
                    leads = outcome.failed.map(\.0)
                    check()
                }
                .frame(minHeight: 44)
            } header: {
                Text("Not changed (\(outcome.failed.count))")
            } footer: {
                Text("Only these leads are read again and offered for review. The ones that worked are not sent again.")
            }
        }
    }

    private func group(_ title: String, rows: [CampaignLeadHoldTarget.Lead], symbol: String, color: Color = WTheme.accentDeep) -> some View {
        Section("\(title) (\(rows.count))") {
            if rows.isEmpty {
                Text("None").foregroundStyle(WTheme.inkTertiary)
            }
            ForEach(rows.prefix(200), id: \.id) { lead in
                WorkspaceRow(lead.name, symbol: symbol, color: color)
            }
            if rows.count > 200 {
                Text("and \((rows.count - 200).formatted()) more").foregroundStyle(WTheme.inkTertiary)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if case .review = phase {
            VStack(spacing: 6) {
                if let blocker {
                    Text(blocker)
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    review()
                } label: {
                    Text(pausing ? "Pause \(included.count.formatted())" : "Resume \(included.count.formatted())")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(pausing ? WTheme.accent : WTheme.warning)
                .disabled(blocker != nil || action.busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    // MARK: Buckets

    private func state(_ lead: CampaignLeadHoldTarget.Lead) -> CampaignLeadHoldState? { states[lead.id] }

    private var free: [CampaignLeadHoldTarget.Lead] {
        leads.filter { if case .free = state($0) { return true }; return false }
    }

    private var heldAny: [CampaignLeadHoldTarget.Lead] {
        leads.filter { if case .held = state($0) { return true }; return false }
    }

    /// Held by a member: resumed without a further acknowledgement.
    private var plainHeld: [CampaignLeadHoldTarget.Lead] { heldAny.filter { state($0)?.automatic == false } }
    private var automatic: [CampaignLeadHoldTarget.Lead] { heldAny.filter { state($0)?.automatic == true } }
    /// Every held lead a pause would replace.
    private var replaceable: [CampaignLeadHoldTarget.Lead] { heldAny }

    private var waiting: [CampaignLeadHoldTarget.Lead] {
        leads.filter { if case .waiting = state($0) { return true }; return false }
    }

    private var unavailable: [CampaignLeadHoldTarget.Lead] {
        leads.filter {
            switch state($0) {
            case .gone?, .unreadable?, nil: true
            default: false
            }
        }
    }

    /// Exactly the ids the request names.
    private var included: [CampaignLeadHoldTarget.Lead] {
        if pausing { return free + (replaceHolds ? replaceable : []) }
        return plainHeld + (liftAutomatic ? automatic : [])
    }

    private var blocker: String? {
        if included.isEmpty {
            return pausing
                ? "None of these leads can be paused as they are."
                : "None of these leads has a hold you can lift here."
        }
        if pausing, dated, until <= .now { return "Choose a resume time in the future." }
        return nil
    }

    private var automaticWarning: String {
        let sources = Set(automatic.compactMap { state($0)?.hold?.text("source") })
        var lines: [String] = []
        if sources.contains("out_of_office") { lines.append("An out-of-office lead's next email can go out before they are back.") }
        if sources.contains("crm") { lines.append("Resuming here does not change the record in your CRM.") }
        if sources.contains("inbox_tagging") { lines.append("Resuming does not remove the tag on their reply.") }
        if sources.contains("cc") { lines.append(CampaignLeadHoldSection.ccResume) }
        return (lines + ["Leave this off to resume only leads a teammate paused."]).joined(separator: " ")
    }

    private func holdLine(_ lead: CampaignLeadHoldTarget.Lead) -> String {
        guard let hold = state(lead)?.hold else { return "" }
        return CampaignLeadHoldSection.headline(hold)
    }

    private func unavailableLine(_ lead: CampaignLeadHoldTarget.Lead) -> String {
        switch state(lead) {
        case .gone?: "No longer a lead of this campaign."
        case let .unreadable(text)?: "Couldn't read its hold. \(text)"
        default: "Not checked."
        }
    }

    private var confirmTitle: String {
        pausing ? "Pause \(included.count) leads in \(target.campaignName)?" : "Resume \(included.count) leads in \(target.campaignName)?"
    }

    private var confirmMessage: String {
        var parts: [String] = []
        if pausing {
            if replaceHolds, !replaceable.isEmpty { parts.append("\(replaceable.count) existing holds are replaced by this pause.") }
            parts.append(dated ? "They resume on their own on \(until.formatted(date: .abbreviated, time: .shortened))." : "They stay paused until someone resumes them.")
        } else {
            if liftAutomatic, !automatic.isEmpty { parts.append("\(automatic.count) automatic holds are lifted too.") }
            parts.append("Their next emails go out on the campaign schedule.")
        }
        let left = leads.count - included.count
        if left > 0 { parts.append("\(left) ticked leads are left as they are.") }
        return parts.joined(separator: " ")
    }

    private func outcomeHeadline(_ outcome: Outcome) -> String {
        let verb = pausing ? "paused" : "no longer paused"
        var text = "\(outcome.done.count) \(verb)."
        if !outcome.unconfirmed.isEmpty { text += " \(outcome.unconfirmed.count) accepted but not confirmed." }
        if !outcome.gone.isEmpty { text += " \(outcome.gone.count) no longer leads." }
        if !outcome.stillHeld.isEmpty { text += " \(outcome.stillHeld.count) still held." }
        if !outcome.failed.isEmpty { text += " \(outcome.failed.count) not changed." }
        return text
    }

    // MARK: Actions

    /// Reads every lead's hold again for the frozen member and workspace; any choice made before is reset.
    private func check() {
        guard target.current(env.session) else {
            phase = .denied(WorkspaceAsk<Void>.outdated)
            return
        }
        checkTask?.cancel()
        checkRun += 1
        let run = checkRun
        replaceHolds = false
        liftAutomatic = false
        states = [:]
        phase = .checking(0)
        let ids = leads.map(\.id)
        let api = env.api
        checkTask = Task {
            do {
                let fresh = try await CampaignLeadHoldReader.read(api, owner: target.owner, campaignID: target.campaignID, ids: ids) { done in
                    guard run == checkRun, case .checking = phase else { return }
                    phase = .checking(done)
                }
                guard !Task.isCancelled, run == checkRun, target.current(env.session) else { return }
                states = fresh.states
                guarded = fresh.guarded
                checkedAt = .now
                phase = .review
            } catch let lost as CampaignLeadHoldReader.AccessLost {
                guard !Task.isCancelled, run == checkRun else { return }
                phase = .denied(lost.message)
            } catch {
                guard !Task.isCancelled, run == checkRun else { return }
                phase = .denied(error.localizedDescription)
            }
        }
    }

    private func review() {
        guard target.current(env.session) else {
            phase = .denied(WorkspaceAsk<Void>.outdated)
            return
        }
        // A stale review is read again; the member reviews what is true now.
        if let checkedAt, Date.now.timeIntervalSince(checkedAt) > Self.freshFor {
            check()
            return
        }
        confirm = true
    }

    private func send() {
        // One row per lead as the server parses ids, so a case-only duplicate never names a lead twice.
        var seen = Set<String>()
        let chosen = included.filter { seen.insert($0.id.lowercased()).inserted }
        guard !chosen.isEmpty, case .review = phase else { return }
        let reviewed = states
        let guardedWrite = guarded
        var body: WorkspaceDocument = [:]
        if guardedWrite {
            // expected_holds alone names the leads, so an unguarded server refuses rather than writes; each hold goes back as sent, null meaning free.
            body["expected_holds"] = .records(chosen.map { lead in
                ["contact_id": .string(lead.id), "hold": reviewed[lead.id]?.hold.map { WorkspaceValue.object($0) } ?? .null]
            })
        } else {
            body["contact_ids"] = .strings(chosen.map(\.id))
        }
        if pausing {
            if !reason.trimmedField.isEmpty { body["reason"] = .string(reason.trimmedField) }
            if dated { body["until"] = .string(until.formatted(.iso8601)) }
        }
        let path = "campaigns/\(target.campaignID)/leads/bulk/\(pausing ? "pause" : "resume")"
        let session = env.session
        let api = env.api
        let owner = target.owner
        let byKey = Dictionary(chosen.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        action.run({
            // Re-checked on every run, a run after a fresh sign-in included.
            guard target.current(session) else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            if !guardedWrite {
                // An older server can't check holds on write, so they are read again right before it.
                try await revalidate(chosen, reviewed: reviewed, api: api, owner: owner)
            }
            let answer: WorkspaceDocument
            do {
                answer = try await api.change(.post, path, body).record
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as APIError where guardedWrite && Self.refusedBeforeWriting(error) {
                // Both a guarded server and one from before the guard refuse this before any write; it is never resent.
                phase = .refused("Warmbly refused this checked \(pausing ? "pause" : "resume"), so nothing was changed. The server may have been updating, or these leads' review no longer matches. Check them again before trying again. (\(error.localizedDescription))")
                return
            } catch {
                switch SheetSendOutcome.classify(error) {
                case let .refused(text), let .moved(text):
                    throw WorkspaceIssue(text)
                case .lost, .unknown:
                    phase = .unknown("Warmbly didn't confirm the \(pausing ? "pause" : "resume"), so some of these leads may have changed. Check them before trying again.")
                    await onChanged()
                    return
                }
            }
            // One verdict per lead keyed as the server parses ids; a second row for a lead voids both.
            var verdicts: [String: String?] = [:]
            var conflicted = Set<String>()
            for row in answer.rows("results") {
                guard case let .string(rawID)? = row["id"], byKey[rawID.lowercased()] != nil else { continue }
                let key = rawID.lowercased()
                if verdicts[key] != nil { conflicted.insert(key); continue }
                switch row["ok"] {
                case .bool(true)?: verdicts[key] = .some(nil)
                case .bool(false)?: verdicts[key] = .some(Self.rowMessage(row))
                default: verdicts[key] = .some("Warmbly's answer for this lead couldn't be read. Check it before trying again.")
                }
            }
            var outcome = Outcome(done: [], stillHeld: [], failed: [])
            for lead in chosen {
                let key = lead.id.lowercased()
                if conflicted.contains(key) {
                    outcome.failed.append((lead, "Warmbly answered twice for this lead. Check it before trying again."))
                } else if let verdict = verdicts[key] {
                    if let message = verdict { outcome.failed.append((lead, message)) } else { outcome.done.append(lead) }
                } else {
                    // A row the answer never named is reported as unknown, not as done.
                    outcome.failed.append((lead, "Warmbly didn't report on this lead. Check it before trying again."))
                }
            }
            // An ok resume can still leave a hold (review started meanwhile), so the done rows are read again, once.
            if !pausing, !outcome.done.isEmpty {
                let after = try? await CampaignLeadHoldReader.read(api, owner: owner, campaignID: target.campaignID,
                                                                    ids: outcome.done.map(\.id), progress: { _ in }).states
                var free: [CampaignLeadHoldTarget.Lead] = []
                for lead in outcome.done {
                    switch after?[lead.id] {
                    case .free?: free.append(lead)
                    case let .held(hold)?, let .waiting(_, hold)?: outcome.stillHeld.append((lead, CampaignLeadHoldSection.headline(hold)))
                    case .gone?: outcome.gone.append(lead)
                    case .unreadable?, nil: outcome.unconfirmed.append(lead)
                    }
                }
                outcome.done = free
            }
            phase = .finished(outcome)
            await onChanged()
        }, in: owner.orgID)
    }

    /// Refuses the write when any chosen lead no longer reads as reviewed, and shows what it reads now.
    private func revalidate(_ chosen: [CampaignLeadHoldTarget.Lead], reviewed: [String: CampaignLeadHoldState],
                            api: APIClient, owner: WorkspaceOwner) async throws {
        let again: CampaignLeadHoldReader.Snapshot
        do {
            again = try await CampaignLeadHoldReader.read(api, owner: owner, campaignID: target.campaignID,
                                                          ids: chosen.map(\.id), progress: { _ in })
        } catch let lost as CampaignLeadHoldReader.AccessLost {
            throw WorkspaceIssue(lost.message)
        }
        guard target.current(env.session) else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        let moved = chosen.filter { !(reviewed[$0.id]?.same(as: again.states[$0.id]) ?? false) }
        guard !moved.isEmpty else { return }
        for (id, state) in again.states { states[id] = state }
        guarded = again.guarded
        checkedAt = .now
        replaceHolds = false
        liftAutomatic = false
        throw WorkspaceIssue("\(moved.count.formatted()) of these leads changed or couldn't be read since you reviewed them, so nothing was sent. Review the list again.")
    }

    /// A 400 or 422 on a guarded write: refused while validating, which both the guarded handler and an older one do before writing.
    private static func refusedBeforeWriting(_ error: APIError) -> Bool {
        guard case let .server(status, _) = error else { return false }
        return status == 400 || status == 422
    }

    /// A refused row in words; a guarded write names the state it found instead of the one reviewed.
    private static func rowMessage(_ row: WorkspaceDocument) -> String {
        switch row.text("code") {
        case "lead_hold_changed": "Its hold changed after you reviewed it, so it was left as it is."
        case "lead_already_held": "It was put on hold after you reviewed it, so it was left as it is."
        case "lead_hold_not_resumable": "It's waiting for review or for a send to be confirmed, so it was left as it is."
        case "not_found": "No longer a lead of this campaign."
        default: row.text("message", row.text("code").workspaceLabel)
        }
    }

    private func voidIfMoved() {
        guard !target.current(env.session) else { return }
        checkTask?.cancel()
        confirm = false
        if case .finished = phase { return }
        phase = .denied(WorkspaceAsk<Void>.outdated)
    }
}
