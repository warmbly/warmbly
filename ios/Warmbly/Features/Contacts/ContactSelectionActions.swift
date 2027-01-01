import SwiftUI

// Selection actions shared by Contacts and Leads, each reviewed over a frozen selection.

// MARK: - Frozen selection

/// A selection frozen at tap with who chose it, the access they had and the list it came from.
struct ContactSelectionGrant: Identifiable {
    let id = UUID()
    let target: ContactActionTarget
    /// The member's roles and scope when frozen; any change voids it.
    let access: String
    /// The server and sign-in of the tap, so a later sheet never adopts a newer one.
    let origin: String
    let signIn: Int
    /// Set when the selection was made in a campaign's Leads list.
    let campaignID: String?
    let campaignName: String?
    /// Names of ticked rows, for an explicit selection.
    var names: [String: String] = [:]
    /// The search behind an all-matching selection, as the list showed it.
    var criteria: [String] = []

    var allMatching: Bool { target.allMatching }
    var count: Int { target.count }
    var noun: String { campaignID == nil ? "contact" : "lead" }

    var phrase: String {
        "\(allMatching ? "about " : "")\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
    }

    /// A Contacts selection, frozen for the member on screen.
    @MainActor init(contacts target: ContactActionTarget, session: SessionStore, names: [String: String] = [:], criteria: [String] = []) {
        self.target = target
        access = session.shellIdentity
        origin = APIClient.originKey()
        signIn = session.clientPreviewSignIn
        campaignID = nil
        campaignName = nil
        self.names = names
        self.criteria = criteria
    }

    /// A Leads selection, keeping the campaign it is pinned to.
    @MainActor init(leads lead: CampaignLeadTarget, session: SessionStore) {
        target = lead.contacts
        access = lead.access
        origin = APIClient.originKey()
        signIn = session.clientPreviewSignIn
        campaignID = lead.campaignID
        campaignName = lead.campaignName
        names = lead.names
        criteria = lead.criteria
    }

    /// One contact from a row's menu.
    @MainActor static func single(id: String, name: String, session: SessionStore,
                                  campaignID: String? = nil, campaignName: String? = nil) -> Self? {
        guard let owner = session.workspaceOwner else { return nil }
        let target = ContactActionTarget(owner: owner, selection: ContactSelection(contacts: [id]), count: 1)
        if let campaignID {
            return Self(leads: CampaignLeadTarget(campaignID: campaignID, campaignName: campaignName ?? "this campaign",
                                                  contacts: target, access: session.shellIdentity,
                                                  names: [id: name], criteria: []), session: session)
        }
        return Self(contacts: target, session: session, names: [id: name])
    }

    /// The same frozen grant over other contacts (a retry of failed rows), keeping its server and sign-in.
    func narrowed(to next: ContactActionTarget, names: [String: String]) -> Self {
        Self(target: next, access: access, origin: origin, signIn: signIn, campaignID: campaignID,
             campaignName: campaignName, names: names, criteria: [])
    }

    private init(target: ContactActionTarget, access: String, origin: String, signIn: Int, campaignID: String?,
                 campaignName: String?, names: [String: String], criteria: [String]) {
        self.target = target
        self.access = access
        self.origin = origin
        self.signIn = signIn
        self.campaignID = campaignID
        self.campaignName = campaignName
        self.names = names
        self.criteria = criteria
    }

    /// Why this can no longer run as frozen, or nil.
    @MainActor func problem(_ session: SessionStore) -> String? {
        guard session.workspaceOwner == target.owner, session.shellIdentity == access,
              APIClient.originKey() == origin, session.clientPreviewSignIn == signIn,
              !session.isSwitchingOrganization else { return WorkspaceAsk<Void>.outdated }
        if allMatching {
            guard target.selection.filters != nil else { return "This selection lost its search, so nothing was sent." }
            // A Leads selection of every match must still name only its campaign.
            if let campaignID, target.selection.filters?.campaignIDs != [campaignID] {
                return "This selection no longer names \(campaignName ?? "the campaign"), so nothing was sent."
            }
        } else if target.selection.contacts.isEmpty {
            return "Nothing is ticked."
        }
        return target.limitProblem
    }

    /// Where it came from, shown on every review.
    var selectionExplanation: String {
        if let campaignName { return "Leads of \(campaignName). The action applies to the contacts themselves." }
        return allMatching ? "Every contact matching your search when it runs." : "Exactly the contacts you ticked."
    }
}

/// The frozen selection, summarised the same way on every review.
struct ContactSelectionSummary: View {
    let grant: ContactSelectionGrant

    var body: some View {
        Section {
            LabeledContent(grant.allMatching ? "Matching" : "Ticked", value: grant.phrase)
            if let name = grant.campaignName { LabeledContent("Campaign", value: name) }
            if let excluded = grant.target.selection.exclude, !excluded.isEmpty {
                LabeledContent("Unticked", value: excluded.count.formatted())
            }
            if grant.allMatching {
                ForEach(grant.criteria, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
            } else {
                let names = grant.target.selection.contacts.compactMap { grant.names[$0] }
                if !names.isEmpty {
                    Text(names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " and \((names.count - 6).formatted()) more" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Applies to")
        } footer: {
            Text(grant.allMatching
                 ? "\(grant.selectionExplanation) The number is an estimate; Warmbly resolves the search when it runs, minus the ones you unticked."
                 : grant.selectionExplanation)
        }
    }
}

// MARK: - Keyed send

/// A selection plus extra top-level fields, encoded flat as the server's embedded `ContactSelection` expects.
struct ContactSelectionRequest<Extra: Encodable>: Encodable {
    let selection: ContactSelection
    let extra: Extra

    func encode(to encoder: Encoder) throws {
        try selection.encode(to: encoder)
        try extra.encode(to: encoder)
    }
}

private struct ContactVerifyExtra: Encodable { let action: String }
private struct ContactSegmentExtra: Encodable { let mode: String }

// MARK: - Action set

/// Which selection actions a member may take, read from the live session.
@MainActor
struct ContactSelectionAccess {
    let session: SessionStore

    var manage: Bool { !session.restricted && session.canAct(.manageContacts) }
    var research: Bool { ContactResearchAccess.canRun(session) }
    var apollo: Bool { ApolloEnrichStartView.allowed(session) }
    var push: Bool { IntegrationAccess.canOperate(session) }
}

/// Usable Apollo and push-capable connections, loaded once per workspace for the selection menus.
@MainActor @Observable
final class ContactActionConnections {
    private(set) var apollo: [ContactIntegrationConnection] = []
    private(set) var loaded = false
    private var owner: WorkspaceOwner?

    func load(_ session: SessionStore) async {
        guard IntegrationAccess.canRead(session) else { return }
        let here = session.workspaceOwner
        if loaded, owner == here { return }
        guard let answer: ContactIntegrationConnections = try? await session.api.get("integrations/connections"),
              session.workspaceOwner == here else { return }
        apollo = (answer.connections ?? []).filter { $0.provider == "apollo" && $0.usable }
        owner = here
        loaded = true
    }

    func reset() {
        apollo = []
        loaded = false
        owner = nil
    }
}

/// The shared menu entries; each opens a reviewed sheet over a freshly frozen selection.
enum ContactSelectionMenu {
    enum Action: Hashable {
        case verify, markDeliverable, markUndeliverable, research, push, segment
        case apollo(connectionID: String, overwrite: Bool)
    }

    @MainActor static func items(_ access: ContactSelectionAccess, apollo: [ContactIntegrationConnection],
                                 open: @escaping (Action) -> Void) -> [ContactBulkMenuAction] {
        var out: [ContactBulkMenuAction] = []
        if access.manage {
            out.append(ContactBulkMenuAction(title: "Verify addresses", symbol: "checkmark.seal") { open(.verify) })
            out.append(ContactBulkMenuAction(title: "Mark deliverable", symbol: "checkmark.circle") { open(.markDeliverable) })
            out.append(ContactBulkMenuAction(title: "Mark undeliverable", symbol: "xmark.octagon") { open(.markUndeliverable) })
            out.append(ContactBulkMenuAction(title: "Add to segment", symbol: "person.2.badge.plus") { open(.segment) })
        }
        if access.research {
            out.append(ContactBulkMenuAction(title: "Research", symbol: "sparkles") { open(.research) })
        }
        if access.push {
            out.append(ContactBulkMenuAction(title: "Push to CRM", symbol: "arrow.up.right.circle") { open(.push) })
        }
        if access.apollo {
            for connection in apollo {
                let suffix = apollo.count > 1 ? " (\(connection.title))" : ""
                out.append(ContactBulkMenuAction(title: "Apollo: fill empty fields\(suffix)", symbol: "sparkle.magnifyingglass") {
                    open(.apollo(connectionID: connection.id, overwrite: false))
                })
                out.append(ContactBulkMenuAction(title: "Apollo: replace with Apollo data\(suffix)", symbol: "arrow.triangle.2.circlepath") {
                    open(.apollo(connectionID: connection.id, overwrite: true))
                })
            }
        }
        return out
    }
}

/// The sheet a menu entry opens, over the selection frozen when it was chosen.
struct ContactSelectionSheetItem: Identifiable {
    let action: ContactSelectionMenu.Action
    let grant: ContactSelectionGrant
    var connection: ContactIntegrationConnection?
    var id: UUID { grant.id }
}

/// Routes a frozen selection to its reviewed sheet. `onFinished(accepted)` refreshes the list; accepted ends the selection.
struct ContactSelectionActionSheet: View {
    let item: ContactSelectionSheetItem
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    var body: some View {
        switch item.action {
        case .verify: ContactVerifySheet(grant: item.grant, kind: .verify, onFinished: onFinished)
        case .markDeliverable: ContactVerifySheet(grant: item.grant, kind: .deliverable, onFinished: onFinished)
        case .markUndeliverable: ContactVerifySheet(grant: item.grant, kind: .undeliverable, onFinished: onFinished)
        case .push: ContactCRMPushSheet(grant: item.grant, onFinished: onFinished)
        case .segment: ContactSegmentAddSheet(grant: item.grant, onFinished: onFinished)
        case .research:
            ContactBatchResearchSheet(target: item.grant.target) { Task { await onFinished(true) } }
        case let .apollo(_, overwrite):
            if let connection = item.connection {
                ContactApolloRunSheet(grant: item.grant, connection: connection, overwrite: overwrite, onFinished: onFinished)
            }
        }
    }

    /// Why a chosen action can't open for this selection, before any sheet appears.
    static func refusal(_ action: ContactSelectionMenu.Action, count: Int) -> String? {
        switch action {
        case .research where count > ContactResearchAccess.maxBatch:
            return "Research takes up to \(ContactResearchAccess.maxBatch.formatted()) contacts at a time, counted after the ones you unticked. Narrow the selection and try again."
        case .apollo where count > ContactActionTarget.apolloRunCap:
            return "Apollo enrichment takes up to \(ContactActionTarget.apolloRunCap.formatted()) contacts at a time, counted after the ones you unticked. Narrow the selection and try again."
        default:
            return nil
        }
    }
}

// MARK: - Verify and verdicts

/// POST /contacts/verification over a frozen selection: a background check, or a verdict set by hand.
struct ContactVerifySheet: View {
    enum Kind: String { case verify, deliverable = "mark_deliverable", undeliverable = "mark_undeliverable" }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let grant: ContactSelectionGrant
    let kind: Kind
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var overview: WorkspaceDocument?
    @State private var overviewIssue: String?
    @State private var confirm = false
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    @State private var result: ContactVerificationAnswer?

    private var title: String {
        switch kind {
        case .verify: "Verify addresses"
        case .deliverable: "Mark deliverable"
        case .undeliverable: "Mark undeliverable"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let result { resultSection(result) }
                ContactSelectionSummary(grant: grant)
                verifierSection
                effectSection
                failureSection
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(result == nil ? "Cancel" : "Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .task { await send.capture(env.api) }
        .task { await loadOverview() }
        .confirmationDialog(confirmTitle, isPresented: $confirm, titleVisibility: .visible) {
            Button(buttonTitle, role: kind == .verify ? nil : .destructive) { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private var verb: String {
        switch kind {
        case .verify: "Verify"
        case .deliverable: "Mark deliverable"
        case .undeliverable: "Mark undeliverable"
        }
    }

    private var buttonTitle: String { "\(verb): \(grant.phrase)" }
    private var confirmTitle: String { kind == .verify ? "Verify \(grant.phrase)?" : "\(verb) for \(grant.phrase)?" }

    private var confirmMessage: String {
        var parts: [String] = []
        switch kind {
        case .verify:
            parts.append("Each address is checked in the background by your workspace's verifier.")
            if let credit = creditNote { parts.append(credit) }
        case .deliverable:
            parts.append("This overrides a failed or risky verification, so campaigns stop skipping these addresses for it. Unsubscribed and suppressed addresses stay excluded, and an address that bounces hurts the sending mailbox.")
        case .undeliverable:
            parts.append("Campaigns skip these addresses until they are checked again.")
        }
        if grant.allMatching { parts.append("It applies to the contacts matching the search when it runs, so the number can differ.") }
        return parts.joined(separator: " ")
    }

    /// What the verifier reports about credits, only when it reported them.
    private var creditNote: String? {
        guard let overview else { return "The verifier's credit balance couldn't be read; a paid verifier may use its credits." }
        let provider = overview.text("provider")
        guard !provider.isEmpty, provider != "builtin" else { return "The built-in check uses no credits." }
        if !overview.text("provider_error").isEmpty {
            return "Your paid verifier can't be used right now, so the built-in check runs instead."
        }
        if overview.present("credits") {
            let credits = overview.int("credits")
            let warn = credits < grant.count ? " That may be fewer than this selection needs." : ""
            return "Your verifier reports \(credits.formatted()) credits left and uses one per address it checks.\(warn)"
        }
        return "Your paid verifier uses its credits for each address it checks."
    }

    @ViewBuilder
    private var verifierSection: some View {
        if kind == .verify {
            Section {
                if let overview {
                    let provider = overview.text("provider")
                    LabeledContent("Verifier", value: provider.isEmpty || provider == "builtin" ? "Built-in check" : provider.workspaceLabel)
                    if overview.present("credits") {
                        LabeledContent("Credits left", value: overview.int("credits").formatted())
                    }
                    if !overview.text("provider_error").isEmpty {
                        Label(overview.text("provider_error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    }
                    if (provider.isEmpty || provider == "builtin"), !overview.flag("builtin_ready") {
                        Text("The built-in check can't reach mail servers on this instance, so it checks syntax, MX records and disposable domains only.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let overviewIssue {
                    Text(overviewIssue).font(.footnote).foregroundStyle(WTheme.warning)
                } else {
                    HStack { ProgressView(); Text("Reading the verifier…").foregroundStyle(.secondary) }
                }
            } header: {
                Text("Checked by")
            } footer: {
                if let credit = creditNote { Text(credit) }
            }
        }
    }

    private var effectSection: some View {
        Section("What changes") {
            switch kind {
            case .verify:
                Label("Each contact updates as its result lands. Addresses found invalid are skipped by campaigns.", systemImage: "checkmark.seal")
            case .deliverable:
                Label("Overrides a failed or risky verification, so campaigns stop skipping these addresses for it. Unsubscribed and suppressed addresses stay excluded.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                Label("Only mark addresses you know receive mail. A bounce hurts the sending mailbox.", systemImage: "info.circle")
            case .undeliverable:
                Label("Campaigns stop emailing these addresses until they are verified again.", systemImage: "xmark.octagon")
            }
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private var failureSection: some View {
        if let failure = send.failure {
            Section {
                Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                ContactKeyedUncertainActions(send: send, busy: action.busy, what: "these contacts", resend: run) { send.forget() }
            } footer: {
                if send.uncertain, failure.resendable, !send.expired {
                    Text("The same request goes with its key, so Warmbly answers with the first attempt's result if it arrived.")
                }
            }
        }
    }

    private func resultSection(_ answer: ContactVerificationAnswer) -> some View {
        Section {
            Label(answer.affected == 0 ? "Warmbly changed no contacts." : resultText(answer.affected), systemImage: "checkmark.circle.fill")
                .foregroundStyle(WTheme.positive)
            if !answer.verifierLabel.isEmpty { LabeledContent("Verifier", value: answer.verifierLabel) }
            if !answer.verifierError.isEmpty { Text(answer.verifierError).foregroundStyle(WTheme.warning) }
        }
    }

    private func resultText(_ affected: Int) -> String {
        let n = "\(affected.formatted()) address\(affected == 1 ? "" : "es")"
        switch kind {
        case .verify: return "Checking \(n). Each contact updates when its result lands."
        case .deliverable: return "Marked \(n) deliverable."
        case .undeliverable: return "Marked \(n) undeliverable."
        }
    }

    @ViewBuilder
    private var footer: some View {
        if result == nil {
            let problem = grant.problem(env.session) ?? (ContactSelectionAccess(session: env.session).manage ? nil
                : "Your role or the workspace no longer allows changing contacts.")
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(WTheme.inkSecondary).multilineTextAlignment(.center)
                }
                Button { confirm = true } label: {
                    Group { if action.busy { ProgressView() } else { Text(buttonTitle).font(.body.weight(.semibold)) } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(kind == .verify ? WTheme.accent : kind == .deliverable ? WTheme.warning : WTheme.negative)
                .disabled(problem != nil || action.busy || send.uncertain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func loadOverview() async {
        guard kind == .verify else { return }
        let owner = grant.target.owner
        do {
            let value: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("contacts/verification") }
            guard env.session.workspaceOwner == owner else { return }
            overview = value.record
        } catch is CancellationError {
            return
        } catch {
            overviewIssue = "Couldn't read the verifier. \(error.localizedDescription)"
        }
    }

    private func run() {
        guard !action.busy, result == nil else { return }
        if let problem = grant.problem(env.session) { send.block(problem); return }
        let request = ContactSelectionRequest(selection: grant.target.selection, extra: ContactVerifyExtra(action: kind.rawValue))
        guard let post = send.prepare("contacts/verification", request, grant: grant) else { return }
        let attempt = send.begin(post)
        let session = env.session
        let expected = kind.rawValue
        let lost = "Warmbly didn't answer, so this may already have applied. Send the same request again to ask Warmbly for the first answer, or check these contacts."
        action.run({
            if let problem = grant.problem(session) { send.stopped(problem, attempt: attempt); return }
            guard ContactSelectionAccess(session: session).manage else {
                send.stopped("Your role or the workspace no longer allows changing contacts, so nothing was sent.", attempt: attempt)
                return
            }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(Self.translate(error), lostText: lost, attempt: attempt) { await onFinished(false) }
                return
            }
            guard let parsed = ContactVerificationAnswer(answer.record, action: expected) else {
                send.unreadable(attempt)
                await onFinished(false)
                return
            }
            guard send.succeeded(attempt) else { return }
            result = parsed
            await onFinished(true)
        }, in: post.owner.orgID)
    }

    /// The server's refusals for an empty or oversized selection, reworded.
    static func translate(_ error: Error) -> Error {
        guard let api = error as? APIError else { return error }
        switch api.code {
        case "no_contacts": return WorkspaceIssue("Nothing matched, so nothing was changed.")
        case "selection_too_large", "too_many_contacts": return WorkspaceIssue(api.localizedDescription)
        default: return error
        }
    }
}

/// `models.ContactVerificationResponse`, accepted only when it names the action sent and carries its count and flag.
struct ContactVerificationAnswer: Equatable {
    let action: String
    let queued: Bool
    let affected: Int
    let verifier: String
    let verifierLabel: String
    let verifierError: String

    init?(_ record: WorkspaceDocument, action expected: String) {
        guard record.text("action") == expected, let queued = record.keyedFlag("queued"),
              let affected = record.keyedCount("affected") else { return nil }
        action = expected
        self.queued = queued
        self.affected = affected
        verifier = record.text("verifier")
        verifierLabel = record.text("verifier_label")
        verifierError = record.text("verifier_error")
    }
}

// MARK: - Push to CRM

/// POST /integrations/connections/:id/push over a frozen selection, to one connected CRM account.
struct ContactCRMPushSheet: View {
    /// `maxIntegrationPushSize`: one push takes at most this many contacts, counted after exclusions.
    static let limit = 500

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let grant: ContactSelectionGrant
    /// A connection page pushes only to its own account.
    var fixedConnectionID: String? = nil
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var destinations = ContactPushDestinations()
    @State private var chosenID: String?
    /// The connection a confirmation or send is bound to; a switch never moves it.
    @State private var boundConnection: ContactPushDestination?
    @State private var confirm = false
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    @State private var result: ContactPushResult?
    /// A follow-up over only the rows that failed, never the ones already pushed.
    @State private var retryGrant: ContactSelectionGrant?

    private var chosen: ContactPushDestination? { destinations.usable.first { $0.id == chosenID } }

    var body: some View {
        NavigationStack {
            Form {
                if let result { ContactPushResultSections(result: result, names: grant.names, provider: boundConnection?.providerName) }
                ContactSelectionSummary(grant: grant)
                destinationSection
                if let chosen { effectSection(chosen) }
                failureSection
            }
            .navigationTitle("Push to CRM")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(result == nil ? "Cancel" : "Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .task { await send.capture(env.api) }
        .task { await load() }
        .confirmationDialog(boundConnection.map { "Push \(grant.phrase) to \($0.title)?" } ?? "",
                            isPresented: $confirm, titleVisibility: .visible, presenting: boundConnection) { destination in
            Button("Push to \(destination.title)") { run(destination) }
            Button("Cancel", role: .cancel) { boundConnection = nil }
        } message: { destination in
            Text("Each contact is created or updated in \(destination.providerName)\(destination.account.map { " (\($0))" } ?? "") now, matched by email.")
        }
        .sheet(item: $retryGrant) { retry in
            ContactCRMPushSheet(grant: retry, fixedConnectionID: boundConnection?.id ?? chosenID, onFinished: onFinished)
        }
        // The bound account stays, so an uncertain push can still be resent to it after switching back.
        .onChange(of: env.session.workspaceOwner) { action.abandon(); confirm = false }
    }

    @ViewBuilder
    private var destinationSection: some View {
        Section {
            if destinations.loading && !destinations.loaded {
                HStack { ProgressView(); Text("Loading connected apps…").foregroundStyle(.secondary) }
            } else if let issue = destinations.issue {
                Text(issue).font(.footnote).foregroundStyle(WTheme.warning)
                Button("Try again") { Task { await load(force: true) } }.frame(minHeight: 44)
            } else if let fixed = fixedConnectionID {
                if let destination = destinations.usable.first(where: { $0.id == fixed }) {
                    LabeledContent("Destination", value: destination.title)
                } else {
                    Text("This account can't take contacts right now. Reconnect it from Integrations.").foregroundStyle(WTheme.warning)
                }
            } else if destinations.usable.isEmpty {
                Text("No connected CRM can take contacts. Connect HubSpot, Salesforce, Pipedrive or Close from Integrations.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Destination", selection: $chosenID) {
                    Text("Choose").tag(String?.none)
                    ForEach(destinations.usable) { destination in
                        Text(destination.title).tag(Optional(destination.id))
                    }
                }
                .pickerStyle(.navigationLink)
                .disabled(result != nil || action.busy)
            }
            ForEach(destinations.unavailable) { destination in
                LabeledContent(destination.title, value: destination.statusText)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Destination")
        } footer: {
            if !destinations.unavailable.isEmpty {
                Text("Reconnect an account from Integrations before pushing to it.")
            }
        }
    }

    private func effectSection(_ destination: ContactPushDestination) -> some View {
        Section("What happens") {
            LabeledContent("App", value: destination.providerName)
            if let account = destination.account { LabeledContent("Account", value: account) }
            Label("Each contact's email, name, company and phone are sent, using this connection's field mapping.", systemImage: "arrow.up.right")
            Label("Records are matched by email: an existing one is updated, otherwise a new one is created. Pushing again updates the same records.", systemImage: "equal.circle")
            Label("This shares these contacts' details with \(destination.providerName). Nothing is emailed.", systemImage: "hand.raised")
            if destination.degraded {
                Label("This connection reported problems recently, so some records may fail.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
            }
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private var failureSection: some View {
        if let failure = send.failure {
            Section {
                Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                ContactKeyedUncertainActions(send: send, busy: action.busy, what: "the records in your CRM", resend: {
                    if let bound = boundConnection { run(bound) }
                }) { send.forget() }
            } footer: {
                if send.uncertain {
                    Text("A push matches records by email, so pushing the same contacts again updates the records it already made rather than adding new ones.")
                }
            }
        }
    }

    private var limitProblem: String? {
        grant.count > Self.limit
            ? "One push takes up to \(Self.limit) contacts, counted after the ones you unticked. Narrow the selection and try again."
            : nil
    }

    @ViewBuilder
    private var footer: some View {
        if let result {
            if let retry = retryTarget(result) {
                Button {
                    retryGrant = retry
                } label: {
                    Text("Review the \(retry.count.formatted()) that failed")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        } else {
            let problem = grant.problem(env.session) ?? limitProblem
                ?? (ContactSelectionAccess(session: env.session).push ? nil : "Your role or the workspace no longer allows pushing to integrations.")
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(WTheme.inkSecondary).multilineTextAlignment(.center)
                }
                Button {
                    guard let chosen else { return }
                    boundConnection = chosen
                    confirm = true
                } label: {
                    Group {
                        if action.busy { ProgressView() } else { Text(chosen.map { "Push \(grant.phrase) to \($0.title)" } ?? "Choose a destination").font(.body.weight(.semibold)) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(problem != nil || chosen == nil || action.busy || send.uncertain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    /// The rows that explicitly failed, as a new explicit selection under the exact same frozen scope.
    private func retryTarget(_ result: ContactPushResult) -> ContactSelectionGrant? {
        guard let ids = result.retryIDs, !ids.isEmpty, grant.problem(env.session) == nil,
              ContactSelectionAccess(session: env.session).push else { return nil }
        var names = grant.names
        for row in result.rows where row.ok == false && !row.email.isEmpty { names[row.contactID] = row.email }
        let target = ContactActionTarget(owner: grant.target.owner, selection: ContactSelection(contacts: ids), count: ids.count)
        return grant.narrowed(to: target, names: names)
    }

    private func load(force: Bool = false) async {
        await destinations.load(env.session, owner: grant.target.owner, force: force)
        if let fixed = fixedConnectionID {
            chosenID = destinations.usable.contains { $0.id == fixed } ? fixed : nil
            return
        }
        if chosenID == nil, destinations.usable.count == 1 { chosenID = destinations.usable.first?.id }
        if let id = chosenID, !destinations.usable.contains(where: { $0.id == id }) { chosenID = nil }
    }

    private func run(_ destination: ContactPushDestination) {
        guard !action.busy, result == nil else { return }
        if let problem = grant.problem(env.session) ?? limitProblem { send.block(problem); return }
        // The account confirmed must still be the one chosen and still usable.
        guard destination.id == chosenID, destinations.usable.contains(where: { $0.id == destination.id }) else {
            send.block("The destination changed after you confirmed, so nothing was sent. Choose it again.")
            if !send.uncertain { boundConnection = nil }
            return
        }
        let path = "integrations/connections/\(destination.id)/push"
        let selection = grant.target.selection
        guard let post = send.prepare(path, selection, grant: grant) else { return }
        let attempt = send.begin(post)
        let session = env.session
        let lost = "Warmbly didn't answer, so some records may already be in \(destination.providerName). Send the same push again to ask Warmbly for the first answer, or check the CRM."
        action.run({
            if let problem = grant.problem(session) { send.stopped(problem, attempt: attempt); return }
            guard ContactSelectionAccess(session: session).push else {
                send.stopped("Your role or the workspace no longer allows pushing to integrations, so nothing was sent.", attempt: attempt)
                return
            }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { await onFinished(false) }
                return
            }
            guard let parsed = ContactPushResult(answer.record, selection: selection) else {
                send.unreadable(attempt, "Warmbly answered in a way this app can't read, so some records may already be in \(destination.providerName). Check the CRM before pushing again.")
                await onFinished(false)
                return
            }
            guard send.succeeded(attempt) else { return }
            result = parsed
            await onFinished(true)
        }, in: post.owner.orgID)
    }
}

/// One connected account a push can target.
struct ContactPushDestination: Identifiable, Equatable {
    let id: String
    let provider: String
    let providerName: String
    let label: String
    let account: String?
    let status: String

    var title: String { label.isEmpty || label == provider ? providerName + (account.map { " · \($0)" } ?? "") : label }
    var degraded: Bool { status == "degraded" }
    var usable: Bool { status == "connected" || status == "degraded" }

    var statusText: String {
        switch status {
        case "reauth_required": "Needs reconnecting"
        case "disconnected": "Disconnected"
        case "pending", "authorizing": "Still connecting"
        default: status.workspaceLabel
        }
    }
}

/// Connections whose provider the catalog says takes pushed contacts.
@MainActor @Observable
final class ContactPushDestinations {
    private(set) var usable: [ContactPushDestination] = []
    private(set) var unavailable: [ContactPushDestination] = []
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var issue: String?

    func load(_ session: SessionStore, owner: WorkspaceOwner, force: Bool) async {
        guard !loading, force || !loaded else { return }
        loading = true
        defer { loading = false }
        do {
            let api = session.api
            let (catalog, connections): (WorkspaceValue, WorkspaceValue) = try await WorkspaceContext.$owner.withValue(owner) {
                let catalog: WorkspaceValue = try await api.get("integrations/catalog")
                let connections: WorkspaceValue = try await api.get("integrations/connections")
                return (catalog, connections)
            }
            guard session.workspaceOwner == owner else { return }
            var names: [String: String] = [:]
            var pushable = Set<String>()
            for entry in catalog.record.rows("catalog") {
                names[entry.text("provider")] = entry.text("name", entry.text("provider").capitalized)
                if entry.flag("supports_push") { pushable.insert(entry.text("provider")) }
            }
            let rows = connections.record.rows("connections").filter { pushable.contains($0.text("provider")) }.map { row in
                let account = row.text("external_account_name")
                return ContactPushDestination(id: row.recordID, provider: row.text("provider"),
                                              providerName: names[row.text("provider")] ?? row.text("provider").capitalized,
                                              label: row.text("label"), account: account.isEmpty ? nil : account,
                                              status: row.text("status"))
            }
            usable = rows.filter(\.usable)
            unavailable = rows.filter { !$0.usable }
            issue = nil
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            guard session.workspaceOwner == owner else { return }
            issue = ContactsStore.lostAccess(error)
                ? "Your role can't use integrations here."
                : "Couldn't load connected apps. \(error.localizedDescription)"
        }
    }
}

/// `integration.PushResult`, read so a missing number is never zero and a missing `ok` is never a failure.
struct ContactPushResult: Equatable {
    struct Row: Equatable {
        let contactID: String
        let email: String
        /// nil when the row carried no `ok` flag: neither pushed nor failed as far as anyone can tell.
        let ok: Bool?
        let error: String
    }

    /// One push takes at most this many contacts, so every row can be listed.
    static let listLimit = 500

    let pushed: Int?
    let failed: Int?
    let rows: [Row]
    /// Failed rows that can be offered again, or nil when the answer isn't consistent enough to trust.
    let retryIDs: [String]?
    /// Ticked contacts the answer didn't mention.
    let unreported: Int
    /// Why some of the answer can't be relied on, in words.
    let doubts: [String]

    /// nil when the body is not a push result at all.
    init?(_ record: WorkspaceDocument, selection: ContactSelection) {
        pushed = record.keyedCount("pushed")
        failed = record.keyedCount("failed")
        guard case let .array(items)? = record["results"] else {
            // An older answer with only counts still says what landed.
            guard pushed != nil, failed != nil else { return nil }
            rows = []
            retryIDs = nil
            unreported = 0
            doubts = ["Warmbly didn't list each contact, so a retry of only the failed ones isn't offered."]
            return
        }
        rows = items.map { item in
            let row = item.record
            return Row(contactID: row.text("contact_id"), email: row.text("email"), ok: row.keyedFlag("ok"), error: row.text("error"))
        }
        var doubts: [String] = []
        let failures = rows.filter { $0.ok == false }
        let successes = rows.filter { $0.ok == true }
        let unconfirmed = rows.count - failures.count - successes.count
        if unconfirmed > 0 { doubts.append("\(unconfirmed.formatted()) contact\(unconfirmed == 1 ? "" : "s") came back without saying whether \(unconfirmed == 1 ? "it was" : "they were") pushed. Check the CRM.") }
        if let pushed, pushed != successes.count { doubts.append("Warmbly's count of pushed contacts doesn't match its list.") }
        if let failed, failed != failures.count { doubts.append("Warmbly's count of failures doesn't match its list.") }

        let failedIDs = failures.map(\.contactID)
        let pushedIDs = Set(successes.map(\.contactID))
        let excluded = Set(selection.exclude ?? [])
        let ticked = Set(selection.contacts)
        let explicit = selection.all != true
        let valid = failedIDs.allSatisfy { UUID(uuidString: $0) != nil }
            && Set(failedIDs).count == failedIDs.count
            && pushedIDs.isDisjoint(with: failedIDs)
            && excluded.isDisjoint(with: failedIDs)
            && (!explicit || Set(failedIDs).isSubset(of: ticked))
        if !valid { doubts.append("The list of failed contacts doesn't match what was sent, so a retry of only those isn't offered.") }
        retryIDs = valid && unconfirmed == 0 && doubts.isEmpty ? failedIDs : nil

        let mentioned = Set(rows.map(\.contactID))
        unreported = explicit ? ticked.subtracting(mentioned).count : 0
        self.doubts = doubts
    }
}

/// The push outcome: exact counts when reported, then every row that did not go through.
struct ContactPushResultSections: View {
    let result: ContactPushResult
    var names: [String: String] = [:]
    var provider: String?

    private var crm: String { provider ?? "your CRM" }

    var body: some View {
        Section("Result") {
            LabeledContent("Pushed", value: result.pushed.map { $0.formatted() } ?? "Not reported")
            LabeledContent("Failed", value: result.failed.map { $0.formatted() } ?? "Not reported")
            if result.pushed == nil || result.failed == nil {
                Text("Warmbly accepted the push but didn't report every count. Check the records in \(crm).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if result.unreported > 0 {
                Text("\(result.unreported.formatted()) ticked contact\(result.unreported == 1 ? " wasn't" : "s weren't") in Warmbly's answer, so whether \(result.unreported == 1 ? "it" : "they") reached \(crm) isn't known. They may have been deleted. Check them before pushing again.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            ForEach(result.doubts, id: \.self) { doubt in
                Label(doubt, systemImage: "questionmark.circle").font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        rowsSection("Not pushed", rows: result.rows.filter { $0.ok == false })
        rowsSection("Not confirmed", rows: result.rows.filter { $0.ok == nil })
    }

    @ViewBuilder
    private func rowsSection(_ title: String, rows: [ContactPushResult.Row]) -> some View {
        if !rows.isEmpty {
            Section("\(title) (\(rows.count.formatted()))") {
                ForEach(Array(rows.prefix(ContactPushResult.listLimit).enumerated()), id: \.offset) { _, row in
                    let who = row.email.isEmpty ? (names[row.contactID] ?? "A contact without an email") : row.email
                    VStack(alignment: .leading, spacing: 2) {
                        Text(who).font(.subheadline)
                        if !row.error.isEmpty { Text(row.error).font(.caption).foregroundStyle(WTheme.negative) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(row.error.isEmpty ? who : "\(who). \(row.error)")
                }
                if rows.count > ContactPushResult.listLimit {
                    Text("and \((rows.count - ContactPushResult.listLimit).formatted()) more").foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Add to segment

/// POST /segments/:id/members with mode include over a frozen selection.
struct ContactSegmentAddSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let grant: ContactSelectionGrant
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var segments: [WorkspaceDocument] = []
    @State private var loaded = false
    @State private var issue: String?
    @State private var chosenID: String?
    @State private var confirm = false
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    @State private var done: String?

    private var chosen: WorkspaceDocument? { segments.first { $0.recordID == chosenID } }
    private func name(_ segment: WorkspaceDocument) -> String {
        let text = segment.text("name").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Untitled segment" : text
    }

    var body: some View {
        NavigationStack {
            Form {
                if let done {
                    Section { Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive) }
                }
                ContactSelectionSummary(grant: grant)
                Section {
                    if !loaded && issue == nil {
                        HStack { ProgressView(); Text("Loading segments…").foregroundStyle(.secondary) }
                    } else if let issue {
                        Text(issue).font(.footnote).foregroundStyle(WTheme.warning)
                        Button("Try again") { Task { await load() } }.frame(minHeight: 44)
                    } else if segments.isEmpty {
                        Text("No segments yet. Create one from Contacts > Segments.").foregroundStyle(.secondary)
                    } else {
                        Picker("Segment", selection: $chosenID) {
                            Text("Choose").tag(String?.none)
                            ForEach(segments, id: \.recordID) { segment in
                                Text("\(name(segment)) (\(segment.int("contact_count").formatted()))").tag(Optional(segment.recordID))
                            }
                        }
                        .pickerStyle(.navigationLink)
                        // An uncertain include stays bound to its segment until checked or started over.
                        .disabled(done != nil || action.busy || send.uncertain)
                    }
                } header: {
                    Text("Segment")
                }
                Section("What changes") {
                    Label("These contacts are included in the segment whatever its rules say, until someone sets them back to follow the rules.", systemImage: "person.2.badge.plus")
                    Label("A campaign linked to this segment enrols new members within a couple of minutes and can start emailing them on its schedule.", systemImage: "link")
                    Label("Contacts aren't changed or moved; only the segment's membership is.", systemImage: "info.circle")
                }
                .font(.subheadline)
                if let failure = send.failure {
                    Section {
                        Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                        ContactKeyedUncertainActions(send: send, busy: action.busy, what: "the segment's members", resend: run) { send.forget() }
                    }
                }
            }
            .navigationTitle("Add to segment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(done == nil ? "Cancel" : "Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .task { await send.capture(env.api) }
        .task { await load() }
        .confirmationDialog(chosen.map { "Include \(grant.phrase) in \(name($0))?" } ?? "", isPresented: $confirm, titleVisibility: .visible) {
            Button("Include in segment") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A campaign linked to this segment can start emailing them.")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if done == nil {
            let problem = grant.problem(env.session)
                ?? (ContactSelectionAccess(session: env.session).manage ? nil : "Your role or the workspace no longer allows changing segments.")
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(WTheme.inkSecondary).multilineTextAlignment(.center)
                }
                Button { confirm = true } label: {
                    Group {
                        if action.busy { ProgressView() } else { Text(chosen.map { "Include in \(name($0))" } ?? "Choose a segment").font(.body.weight(.semibold)) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(problem != nil || chosen == nil || action.busy || send.uncertain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func load() async {
        let owner = grant.target.owner
        issue = nil
        // Nothing is read for a grant whose member, sign-in or server has changed.
        if let problem = grant.problem(env.session) { issue = problem; return }
        do {
            let value: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("segments") }
            guard env.session.workspaceOwner == owner else { return }
            segments = value.record.rows("data")
            loaded = true
            if let id = chosenID, !segments.contains(where: { $0.recordID == id }) { chosenID = nil }
        } catch is CancellationError {
            return
        } catch {
            issue = ContactsStore.lostAccess(error) ? "Your role can't list segments." : "Couldn't load segments. \(error.localizedDescription)"
        }
    }

    private func run() {
        guard !action.busy, done == nil else { return }
        guard let segment = chosen else { send.block("Choose the segment again; it is no longer in the list."); return }
        if let problem = grant.problem(env.session) { send.block(problem); return }
        let segmentName = name(segment)
        let request = ContactSelectionRequest(selection: grant.target.selection, extra: ContactSegmentExtra(mode: "include"))
        guard let post = send.prepare("segments/\(segment.recordID)/members", request, grant: grant) else { return }
        let attempt = send.begin(post)
        let session = env.session
        let frozen = grant
        let lost = "Warmbly didn't answer, so they may already be in \(segmentName). Send the same request again to ask Warmbly for the first answer, or check the segment."
        action.run({
            if let problem = frozen.problem(session) { send.stopped(problem, attempt: attempt); return }
            guard ContactSelectionAccess(session: session).manage else {
                send.stopped("Your role or the workspace no longer allows changing segments, so nothing was sent.", attempt: attempt)
                return
            }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { await onFinished(false) }
                return
            }
            guard let text = ContactSegmentWriteOutcome.text(answer.record, mode: "include", segment: segmentName,
                                                             chosen: frozen.count, explicit: !frozen.allMatching) else {
                send.unreadable(attempt)
                await onFinished(false)
                return
            }
            guard send.succeeded(attempt) else { return }
            done = text
            await onFinished(true)
        }, in: post.owner.orgID)
    }
}

// MARK: - Apollo

/// Reviews and starts one Apollo run over a frozen selection, through the shared credit-safe `ConnectorCharge`.
struct ContactApolloRunSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let grant: ContactSelectionGrant
    let connection: ContactIntegrationConnection
    let overwrite: Bool
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var action = WorkspaceAction()
    /// The exact tap the open confirmation describes: a new run, the unchanged earlier one, or a reviewed new run after it.
    @State private var asked: KeptAttempt.Dispatch?
    @State private var started: String?
    @State private var identity: Int?

    private var charge: ConnectorCharge { ConnectorCharge.at(ContactsStore.apolloEnrichPath(connection.id)) }

    var body: some View {
        NavigationStack {
            Form {
                if let started {
                    Section {
                        Label(started, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                        NavigationLink("View progress") { ApolloEnrichmentsView(base: "integrations/apollo/\(connection.id)") }
                    }
                }
                ContactSelectionSummary(grant: grant)
                Section("What happens") {
                    LabeledContent("Account", value: connection.title)
                    Label(overwrite ? "Fields that already have a value are replaced with Apollo's." : "Only empty fields are filled in.",
                          systemImage: overwrite ? "arrow.triangle.2.circlepath" : "sparkle.magnifyingglass")
                    Label("Apollo charges your Apollo account one credit for each person it finds.", systemImage: "creditcard")
                    if started == nil, let note = charge.notice(for: grant.target.owner) {
                        Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                        NavigationLink("Check Recent runs") { ApolloEnrichmentsView(base: "integrations/apollo/\(connection.id)") }
                    }
                }
                .font(.subheadline)
            }
            .navigationTitle(overwrite ? "Replace with Apollo data" : "Enrich with Apollo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(started == nil ? "Cancel" : "Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .task { if identity == nil { identity = await env.api.identity } }
        .onChange(of: env.session.workspaceOwner) { asked = nil }
        .confirmationDialog(askTitle, isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { tap in
            Button(confirmButton(tap)) { run(tap) }
            Button("Cancel", role: .cancel) {}
        } message: { tap in
            Text(askMessage(tap))
        }
    }

    private var askTitle: String { "\(overwrite ? "Replace with Apollo data for" : "Enrich") \(grant.phrase)?" }

    private func confirmButton(_ tap: KeptAttempt.Dispatch) -> String {
        if tap.replays { return "Check the earlier start" }
        if tap.startsOver { return "Start a new run" }
        return overwrite ? "Enrich and replace" : "Enrich"
    }

    private func askMessage(_ tap: KeptAttempt.Dispatch) -> String {
        if tap.replays {
            return "This sends the same request again under its original key. While the server still remembers it, it answers with the earlier run instead of starting another."
        }
        let earlier = tap.startsOver ? "An earlier start may already have queued a run and used credits. Check Recent runs first. This starts a separate run. " : ""
        return earlier + "Apollo charges one credit for each person it finds."
    }

    @ViewBuilder
    private var footer: some View {
        if started == nil {
            let problem = grant.problem(env.session)
                ?? (grant.count > ContactActionTarget.apolloRunCap ? "Apollo takes up to \(ContactActionTarget.apolloRunCap.formatted()) contacts at a time." : nil)
                ?? (ContactSelectionAccess(session: env.session).apollo ? nil : "Your role or the workspace no longer allows starting Apollo enrichment.")
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(WTheme.inkSecondary).multilineTextAlignment(.center)
                }
                Button(action: review) {
                    Group { if action.busy { ProgressView() } else { Text("Review and start").font(.body.weight(.semibold)) } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(problem != nil || action.busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    /// Freezes the exact request and what it would do against the attempt as it stands now.
    private func review() {
        guard !action.busy, started == nil else { return }
        guard env.session.workspaceOwner == grant.target.owner,
              let tap = ContactsStore.apolloEnrichDispatch(connectionID: connection.id, overwrite: overwrite,
                                                           selection: grant.target.selection, owner: grant.target.owner) else {
            action.error = "Warmbly couldn't prepare this request for this workspace, so nothing was sent."
            return
        }
        asked = tap
    }

    /// Sends the confirmed tap; a re-auth rerun carries its key, so it only asks again for the prepared request.
    private func run(_ tap: KeptAttempt.Dispatch) {
        guard !action.busy, started == nil else { return }
        let session = env.session
        let frozen = identity
        let grant = grant
        let connectionID = connection.id
        action.run({
            let check: @MainActor () async throws -> Void = {
                if let problem = grant.problem(session) { throw WorkspaceIssue(problem) }
                guard ContactSelectionAccess(session: session).apollo else {
                    throw WorkspaceIssue("Your role no longer allows starting Apollo enrichment, so nothing was sent.")
                }
                if let frozen, await session.api.identity != frozen { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
            }
            try await check()
            let run = try await WorkspaceContext.$owner.withValue(grant.target.owner) {
                try await ContactsStore.startApolloEnrichment(session.api, tap, connectionID: connectionID, preflight: check)
            }
            let total = run.total ?? grant.count
            started = "Apollo is enriching \(total.formatted()) contact\(total == 1 ? "" : "s"). Contacts update as it answers."
            await onFinished(true)
        }, in: grant.target.owner.orgID)
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    /// Whether the answer carried this key with a value, so a missing number is never read as zero.
    func present(_ key: String) -> Bool {
        guard let value = self[key] else { return false }
        if case .null = value { return false }
        return true
    }
}
