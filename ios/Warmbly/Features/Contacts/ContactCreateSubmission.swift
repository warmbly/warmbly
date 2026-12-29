import Foundation

// MARK: - Context

/// The campaign or segment a member is adding one new contact from; only the list they opened, never a guess.
struct ContactAddContext: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable { case campaign, segment }

    let kind: Kind
    let id: String
    let name: String

    static func campaign(id: String, name: String) -> ContactAddContext {
        ContactAddContext(kind: .campaign, id: id, name: name.isEmpty ? "this campaign" : name)
    }

    static func segment(id: String, name: String) -> ContactAddContext {
        ContactAddContext(kind: .segment, id: id, name: name.isEmpty ? "this segment" : name)
    }

    /// Creating a contact needs Manage contacts across the workspace; a campaign is also one the member can see.
    @MainActor
    func allowed(_ session: SessionStore) -> Bool {
        guard ContactAccess.canManage(session) else { return false }
        return kind == .segment || session.can(.viewCampaigns)
    }

    /// Campaign: joins it as a lead with the campaign source. Segment: an always-included member, normal source.
    func apply(to body: inout ContactCreateBody) {
        switch kind {
        case .campaign:
            body.campaigns = [id]
            body.source = "campaign"
        case .segment:
            body.segments = [id]
        }
    }

    var badge: String {
        switch kind {
        case .campaign: "Adds to the campaign \(name)"
        case .segment: "Adds to the segment \(name)"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .campaign: "Add to \(name)?"
        case .segment: "Add to the \(name) segment?"
        }
    }

    /// What attaching does now, said before the member confirms.
    var consequence: String {
        switch kind {
        case .campaign:
            "They become a lead of \(name). If the campaign is running, it can email them in its next sending window. Someone already a lead keeps their progress, and an unsubscribed address stays unsubscribed."
        case .segment:
            "They join \(name) as an always-included member, whatever its rules say. Campaigns linked to this segment add its members as leads, so they can start emailing them. An unsubscribed address stays unsubscribed."
        }
    }
}

// MARK: - Frozen plan

/// The reviewed request, frozen with the member, workspace, sign-in, server and access it was reviewed under.
struct ContactCreatePlan: Equatable {
    let scope: UniboxActionScope
    /// `shellIdentity` at review; any role or scope change since voids the plan.
    let access: String
    let context: ContactAddContext?
    /// The exact bytes sent, so a retry replays the first attempt's answer instead of writing twice.
    let body: Data
    let count: Int
    let summary: String
    /// The distinct addresses sent, as the server stores them; the answer has to name exactly these.
    let emails: Set<String>
    /// Rows sent without an address (social-only contacts); each comes back as its own contact.
    let blankRows: Int

    init(scope: UniboxActionScope, access: String, context: ContactAddContext?, bodies: [ContactCreateBody], summary: String) throws {
        self.scope = scope
        self.access = access
        self.context = context
        body = try SendAttempt.encode(bodies)
        count = bodies.count
        self.summary = summary
        let addresses = bodies.map { Self.address($0.email) }
        emails = Set(addresses.filter { !$0.isEmpty })
        blankRows = addresses.filter(\.isEmpty).count
    }

    /// How the server keys an address (`email.Normalize`): the bare address, lowercased.
    static func address(_ raw: String) -> String { UniboxAddress.bare(raw.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased() }

    @MainActor
    static func freeze(_ bodies: [ContactCreateBody], context: ContactAddContext?, summary: String,
                       env: AppEnvironment) async throws -> ContactCreatePlan {
        guard !bodies.isEmpty else { throw WorkspaceIssue("There's nothing to add.") }
        guard bodies.count <= ContactCSV.maxRows else {
            throw WorkspaceIssue("Up to \(ContactCSV.maxRows.formatted()) contacts can be added here at once.")
        }
        guard ContactAccess.canManage(env.session), context?.allowed(env.session) ?? true else {
            throw WorkspaceIssue("Your role or this workspace's status no longer allows adding contacts here.")
        }
        let access = env.session.shellIdentity
        guard let scope = await UniboxActionScope.current(env), access == env.session.shellIdentity else {
            throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
        }
        return try ContactCreatePlan(scope: scope, access: access, context: context, bodies: bodies, summary: summary)
    }
}

/// A reviewed plan and the tap it confirmed; a re-auth rerun sends the same tap under its original key.
struct ContactCreateRequest: Identifiable {
    let id = UUID()
    let plan: ContactCreatePlan
    let tap: KeptAttempt.Dispatch
}

// MARK: - Sending

/// One keyed POST /contacts per plan, kept per member and workspace for the app's run so an unanswered add isn't forgotten.
@MainActor
enum ContactCreateSender {
    static let path = "contacts"

    /// The attempt for the add flow; the Inbox hook keys its own by address.
    static func retry(_ key: String = "contacts-create", owner: WorkspaceOwner?) -> SocialRetry {
        SocialRetry.shared(key, noun: "add", place: "your contacts list", owner: owner)
    }

    /// The tap a review drawn now stands for, against the attempt as it stands. Nil without the plan's workspace open.
    static func request(_ plan: ContactCreatePlan, retry: SocialRetry) -> ContactCreateRequest? {
        guard retry.kept?.owner == plan.scope.owner, let tap = retry.dispatch(path, body: plan.body) else { return nil }
        return ContactCreateRequest(plan: plan, tap: tap)
    }

    /// Sends the tapped bytes after rechecking the review; a success naming no or another contact leaves the attempt open for the member to check.
    static func send(_ request: ContactCreateRequest, retry: SocialRetry, env: AppEnvironment) async throws -> [Contact] {
        let plan = request.plan
        guard request.tap.path == path, request.tap.body == plan.body else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        let session = env.session
        let current: @MainActor () async throws -> Void = {
            guard ContactAccess.canManage(session), plan.context?.allowed(session) ?? true,
                  plan.access == session.shellIdentity else {
                throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
            }
            guard await plan.scope.isCurrent(env), plan.access == session.shellIdentity else {
                throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
            }
        }
        try await current()
        let value = try await plan.scope.run {
            try await retry.post(env.api, request.tap, summary: plan.summary, accept: { contacts($0, plan) != nil }, preflight: current)
        }
        guard await plan.scope.isCurrent(env) else {
            throw WorkspaceIssue("The contacts may have been added, but your workspace or sign-in changed. Check the contacts list there.")
        }
        guard let created = contacts(value, plan) else {
            throw WorkspaceIssue("The server may have added these contacts, but its answer couldn't be read. Check the contacts list before adding again.")
        }
        return created
    }

    /// `[]models.Contact` per row sent: one real id per distinct address, address-less rows separate, duplicates kept once at first place as their newest version.
    private static func contacts(_ value: WorkspaceValue, _ plan: ContactCreatePlan) -> [Contact]? {
        guard case .array = value,
              let decoded = try? APIClient.decoder.decode([Contact].self, from: APIClient.encoder.encode(value)),
              !decoded.isEmpty else { return nil }
        var idByAddress: [String: String] = [:]
        var addressByID: [String: String] = [:]
        var order: [String] = []
        var latest: [String: Contact] = [:]
        for contact in decoded {
            guard let parsed = UUID(uuidString: contact.id) else { return nil }
            let id = parsed.uuidString.lowercased()
            let address = ContactCreatePlan.address(contact.email ?? "")
            if address.isEmpty {
                guard plan.blankRows > 0 else { return nil }
            } else {
                guard plan.emails.contains(address), idByAddress[address, default: id] == id else { return nil }
                idByAddress[address] = id
            }
            guard addressByID[id, default: address] == address else { return nil }
            addressByID[id] = address
            if latest.updateValue(contact, forKey: id) == nil { order.append(id) }
        }
        // A short answer is never complete: every address, and every address-less row, has to be accounted for.
        guard Set(idByAddress.keys) == plan.emails,
              addressByID.values.filter(\.isEmpty).count == plan.blankRows else { return nil }
        return order.compactMap { latest[$0] }
    }
}
