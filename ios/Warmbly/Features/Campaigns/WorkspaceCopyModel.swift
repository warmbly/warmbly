import Foundation

/// A workspace, campaign or template named by id, with the name the member saw.
struct WorkspaceCopyNamed: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

/// What a copy carries: one campaign (optionally with templates), or templates alone.
enum WorkspaceCopySubject: Equatable {
    case campaign(id: String, name: String)
    /// Starts with these templates selected; empty for the library's bulk entry.
    case templates(initial: [WorkspaceCopyNamed])

    var isCampaign: Bool {
        if case .campaign = self { return true }
        return false
    }
}

/// Mirrors models.CopyToWorkspacesMax and models.CopyTemplatesMax.
enum WorkspaceCopyLimits {
    static let destinations = 10
    static let templates = 50
}

/// One workspace the member belongs to, and why it cannot take a copy when it cannot.
struct WorkspaceCopyDestination: Identifiable, Equatable {
    /// The membership's own id string, so app links and the switcher recognise it.
    let id: String
    let name: String
    /// The agency this workspace is a client of, when the membership list says so.
    let group: String?
    let refusal: String?

    var key: String { WorkspaceCopyAccess.normalized(id) }
}

/// The copy gates, read from the member's own membership list the way `crossorgcopy.authorize` reads it.
@MainActor
enum WorkspaceCopyAccess {
    nonisolated static func normalized(_ id: String) -> String { id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Why nothing in the open workspace can be copied out of it right now; nil when it can.
    static func sourceIssue(_ session: SessionStore) -> String? {
        guard let owner = session.workspaceOwner else { return "No workspace is open." }
        if session.isSwitchingOrganization { return "The workspace is changing. Try again once it opens." }
        if let preview = session.activeClientPreview, preview.roleID != ClientPreview.ownerRole {
            return "You're viewing this workspace as a client. Exit the client view to copy to other workspaces."
        }
        let member = session.memberships.first { normalized($0.organizationID) == normalized(owner.orgID) }
        if !session.isActualOwner, member?.acceptedAt == nil {
            return "Your membership here isn't confirmed yet, so nothing can be copied from it."
        }
        if session.restricted {
            return "Your access to this workspace is limited to selected campaigns and mailboxes, so nothing in it can be copied to another workspace."
        }
        if !session.can(.viewCampaigns) { return "Copying needs permission to view campaigns in this workspace." }
        if !session.workspaceWritable { return "This workspace is paused by the partner that manages it, so nothing can be copied from it." }
        if !session.canAct(.viewCampaigns) { return "Your current access doesn't allow copying from this workspace." }
        return nil
    }

    /// Every other workspace on the membership list, in the switcher's order, with a refusal where the server would refuse.
    static func destinations(_ session: SessionStore) -> [WorkspaceCopyDestination] {
        let here = session.currentOrgID.map(normalized)
        var seen: Set<String> = []
        return session.memberships.compactMap { member in
            let key = normalized(member.organizationID)
            guard !key.isEmpty, key != here, seen.insert(key).inserted else { return nil }
            let org = member.organization
            let name = org?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let owner = org?.ownerUserID != nil && org?.ownerUserID == session.user?.id
            let refusal: String? = if member.acceptedAt == nil && !owner {
                "Invitation not accepted"
            } else if member.accessScope == "restricted" && !owner {
                "Limited access there"
            } else if !owner && member.role != "owner" && !member.orgPermissions.contains(.manageCampaigns) {
                "Can't manage campaigns there"
            } else {
                nil
            }
            return WorkspaceCopyDestination(id: member.organizationID, name: name.isEmpty ? "Unnamed workspace" : name,
                                            group: member.agency?.name, refusal: refusal)
        }
    }

    /// Changes whenever a membership, role, scope or acceptance changes, so older reviews and results are dropped.
    static func signature(_ session: SessionStore) -> String {
        session.memberships.map { member in
            [member.organizationID, member.role ?? "", member.accessScope ?? "", String(member.permissions ?? 0),
             member.acceptedAt == nil ? "invited" : "accepted", member.organization?.ownerUserID ?? ""].joined(separator: ":")
        }
        .sorted()
        .joined(separator: "|")
    }
}

/// The choice exactly as reviewed: what goes where, and the bytes that say so.
struct WorkspaceCopyDraft: Equatable {
    let path: String
    let body: Data
    let campaign: WorkspaceCopyNamed?
    let templates: [WorkspaceCopyNamed]
    let destinations: [WorkspaceCopyNamed]

    /// Nil when the choice is incomplete or over a limit; nothing is clipped to fit.
    static func make(subject: WorkspaceCopySubject, destinations: [WorkspaceCopyNamed],
                     templates: [WorkspaceCopyNamed], withTemplates: Bool) -> WorkspaceCopyDraft? {
        let orgs = unique(destinations).sorted { $0.id < $1.id }
        let carried = subject.isCampaign && !withTemplates ? [] : unique(templates).sorted { $0.id < $1.id }
        guard !orgs.isEmpty, orgs.count <= WorkspaceCopyLimits.destinations, carried.count <= WorkspaceCopyLimits.templates else { return nil }
        var document: WorkspaceDocument = ["organization_ids": .strings(orgs.map(\.id))]
        let path: String
        var campaign: WorkspaceCopyNamed?
        switch subject {
        case let .campaign(id, name):
            if withTemplates && carried.isEmpty { return nil }
            path = "campaigns/\(id)/copy-to"
            campaign = WorkspaceCopyNamed(id: id, name: name)
            if !carried.isEmpty { document["template_ids"] = .strings(carried.map(\.id)) }
        case .templates:
            guard !carried.isEmpty else { return nil }
            path = "templates/copy-to"
            document["template_ids"] = .strings(carried.map(\.id))
        }
        guard let body = try? SendAttempt.encode(document) else { return nil }
        return WorkspaceCopyDraft(path: path, body: body, campaign: campaign, templates: carried, destinations: orgs)
    }

    private static func unique(_ items: [WorkspaceCopyNamed]) -> [WorkspaceCopyNamed] {
        var seen: Set<String> = []
        return items.filter { seen.insert(WorkspaceCopyAccess.normalized($0.id)).inserted }
    }
}

/// One confirmed submission bound to its context; its key and bytes are reused only to ask about this same submission.
struct WorkspaceCopyAttempt: Identifiable {
    enum State {
        case sending
        /// No definite answer. `replayable` means the same key and bytes can ask the server how it ended.
        case uncertain(replayable: Bool, message: String)
    }

    let id = UUID()
    let draft: WorkspaceCopyDraft
    let key = UUID().uuidString
    let issuedAt = Date()
    let userID: String
    let sourceOrgID: String
    let origin: String
    let access: String
    let memberships: String
    /// The API sign-in of the first send; filled in when it goes out.
    var identity: Int?
    var state: State = .sending

    @MainActor init?(_ draft: WorkspaceCopyDraft, session: SessionStore) {
        guard let owner = session.workspaceOwner else { return nil }
        self.draft = draft
        userID = owner.userID
        sourceOrgID = owner.orgID
        origin = APIClient.originKey()
        access = session.shellIdentity
        memberships = WorkspaceCopyAccess.signature(session)
    }

    var expired: Bool { !SendAttempt.keyIsLive(since: issuedAt) }

    /// Whether the member, workspace, server and access it was sent under are still the current ones.
    @MainActor func current(_ session: SessionStore) -> Bool {
        session.workspaceOwner == WorkspaceOwner(userID: userID, orgID: sourceOrgID) && !session.isSwitchingOrganization
            && APIClient.originKey() == origin && session.shellIdentity == access
            && WorkspaceCopyAccess.signature(session) == memberships
    }

    var names: String { ListFormatter.localizedString(byJoining: draft.destinations.map(\.name)) }
}

/// How a failed send ended, as far as the client can tell.
enum WorkspaceCopyFailure {
    /// The server refused it or answered with an error: nothing was copied by this request.
    case definite
    /// No answer arrived; the same key and bytes ask for the first attempt's answer.
    case replayable(String)
    /// The server can't say, or its answer can't be read, so asking again proves nothing.
    case unknown(String)

    static func classify(_ error: Error) -> WorkspaceCopyFailure {
        if case let APIError.server(status, _) = error {
            // A proxy timeout may have reached the server; one the server gave up on itself is recorded as uncertain.
            if status == 408 { return .replayable(noAnswer) }
            if status == 499 { return .unknown(cannotTell) }
        }
        switch SendAttempt.classify(error) {
        case .notSent: return .definite
        case .retrySafe: return .replayable(noAnswer)
        case .processing:
            return .replayable("The server is still working on this copy. Wait a moment, then ask again to see how it ended.")
        case .unknown:
            if let scope = error as? RequestScopeError { return .unknown(scope.localizedDescription + " " + checkFirst) }
            if case APIError.decoding = error {
                return .unknown("The server answered, but the answer couldn't be read. " + checkFirst)
            }
            return .unknown(cannotTell)
        }
    }

    /// Sign-in, role, rate and on-device refusals run before the server looks at the key, so they say nothing about an earlier attempt.
    static func refusedBeforeKey(_ error: Error) -> Bool {
        switch error {
        case APIError.unauthorized, APIError.rateLimited, APIError.notConfigured: return true
        case let APIError.server(status, _): return status == 401 || status == 403 || status == 429
        case let scope as RequestScopeError: return SendAttempt.classify(scope) == .notSent
        case is SendAttemptError: return true
        default: return false
        }
    }

    private static let noAnswer =
        "Warmbly didn't hear back, so the copy may already have been made. Ask again to get the first attempt's answer; it sends the same request with the same key and makes no second copy while the server still remembers it."
    private static let cannotTell = "Warmbly can't tell whether the copy was made. " + checkFirst
    private static let checkFirst = "Check the destination workspaces before copying again."
}

/// What one destination received, read strictly: only a well-formed row for an expected workspace counts.
struct WorkspaceCopyResult: Identifiable {
    enum Status { case copied, partial, failed, unconfirmed }

    struct Review: Hashable {
        let step: String
        let fields: [String]
    }

    /// The membership's id string for this destination.
    let id: String
    let name: String
    let status: Status
    let campaign: WorkspaceCopyNamed?
    let templates: [WorkspaceCopyNamed]
    let review: [Review]
    let warnings: [String]
    /// The server's failure message, or why the answer for this workspace couldn't be trusted.
    let message: String?

    /// One row per expected destination, aligned by normalized id. Unknown, missing, duplicate and malformed rows never read as copied.
    static func parse(_ value: WorkspaceValue, draft: WorkspaceCopyDraft) -> (results: [WorkspaceCopyResult], unexpected: Int) {
        var byID: [String: [WorkspaceDocument]] = [:]
        var unexpected = 0
        let expected = Set(draft.destinations.map { WorkspaceCopyAccess.normalized($0.id) })
        let rows: [WorkspaceValue]? = if case let .array(items) = value.record["data"] { items } else { nil }
        for item in rows ?? [] {
            guard case let .object(row) = item, case let .string(raw)? = row["organization_id"] else { unexpected += 1; continue }
            let key = WorkspaceCopyAccess.normalized(raw)
            guard expected.contains(key) else { unexpected += 1; continue }
            byID[key, default: []].append(row)
        }
        let results = draft.destinations.map { destination -> WorkspaceCopyResult in
            let matches = byID[WorkspaceCopyAccess.normalized(destination.id)] ?? []
            if rows == nil { return unconfirmed(destination, "The server's answer had no list of workspaces.") }
            guard matches.count == 1, let row = matches.first else {
                return unconfirmed(destination, matches.isEmpty ? "The server's answer didn't mention this workspace." : "The server answered for this workspace more than once.")
            }
            return read(row, destination: destination, draft: draft)
        }
        return (results, unexpected)
    }

    private static func unconfirmed(_ destination: WorkspaceCopyNamed, _ why: String) -> WorkspaceCopyResult {
        WorkspaceCopyResult(id: destination.id, name: destination.name, status: .unconfirmed, campaign: nil, templates: [],
                            review: [], warnings: [], message: why)
    }

    private static func read(_ row: WorkspaceDocument, destination: WorkspaceCopyNamed, draft: WorkspaceCopyDraft) -> WorkspaceCopyResult {
        let named = row.text("organization_name").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = named.isEmpty ? destination.name : named
        let malformed = WorkspaceCopyResult(id: destination.id, name: name, status: .unconfirmed, campaign: nil, templates: [],
                                            review: [], warnings: [], message: "The server's answer for this workspace couldn't be read.")
        guard let campaign = ref(row["campaign"], optional: true), let templates = refs(row["templates"]),
              let review = reviews(row["review"]), let warnings = texts(row["warnings"]) else { return malformed }
        let error = row.object("error").text("message").trimmingCharacters(in: .whitespacesAndNewlines)
        let status: Status
        switch row.text("status") {
        case "copied", "partial":
            status = row.text("status") == "copied" ? .copied : .partial
            // A copy that names less than it was asked to carry is not a confirmed copy.
            if draft.campaign != nil, campaign == nil { return malformed }
            if draft.campaign == nil, templates.isEmpty { return malformed }
            if status == .copied, templates.count != draft.templates.count || !warnings.isEmpty { return malformed }
        case "failed":
            status = .failed
            if campaign != nil || !templates.isEmpty { return malformed }
        default:
            return WorkspaceCopyResult(id: destination.id, name: name, status: .unconfirmed, campaign: nil, templates: [],
                                       review: [], warnings: [], message: "The server answered with a status this app doesn't know.")
        }
        return WorkspaceCopyResult(id: destination.id, name: name, status: status, campaign: campaign, templates: templates,
                                   review: review, warnings: warnings,
                                   message: status == .failed ? (error.isEmpty ? "This workspace could not take the copy." : error) : nil)
    }

    /// `.some(nil)` for an absent optional ref, nil when present but unreadable.
    private static func ref(_ value: WorkspaceValue?, optional: Bool) -> WorkspaceCopyNamed?? {
        guard let value, value != .null else { return optional ? .some(nil) : nil }
        guard case let .object(item) = value, case let .string(id)? = item["id"], !id.isEmpty else { return nil }
        let name = item.text("name").trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(WorkspaceCopyNamed(id: id, name: name))
    }

    private static func refs(_ value: WorkspaceValue?) -> [WorkspaceCopyNamed]? {
        guard let value, value != .null else { return [] }
        guard case let .array(items) = value else { return nil }
        var out: [WorkspaceCopyNamed] = []
        for item in items {
            guard let parsed = ref(item, optional: false), let named = parsed else { return nil }
            out.append(named)
        }
        return out
    }

    private static func reviews(_ value: WorkspaceValue?) -> [Review]? {
        guard let value, value != .null else { return [] }
        guard case let .array(items) = value else { return nil }
        var out: [Review] = []
        for item in items {
            guard case let .object(row) = item, let fields = texts(row["fields"]) else { return nil }
            let step = row.text("step_name").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(Review(step: step, fields: fields))
        }
        return out
    }

    private static func texts(_ value: WorkspaceValue?) -> [String]? {
        guard let value, value != .null else { return [] }
        guard case let .array(items) = value else { return nil }
        var out: [String] = []
        for item in items {
            guard case let .string(text) = item else { return nil }
            out.append(text)
        }
        return out
    }

    /// What each cleared step setting is called on screen.
    static func fieldLabel(_ key: String) -> String {
        switch key {
        case "category_id": "tag"
        case "segment_id": "segment"
        case "label_ids": "inbox labels"
        case "task_assigned_to": "task assignee"
        case "task_assigned_team_id": "task team"
        case "deal_pipeline_id": "deal pipeline"
        case "deal_stage_id": "deal stage"
        case "automation_id": "automation"
        case "ai_add_tags", "ai_remove_tags": "AI tag choices"
        case "ai_labels": "AI label choices"
        case "ai_allowed_actions": "AI actions"
        case "form_link": "form link"
        default: key.workspaceLabel.lowercased()
        }
    }
}
