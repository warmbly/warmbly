import SwiftUI

// MARK: - Access

/// Who may run contact bulk writes. Restricted members are refused every contacts route by the scope gate.
@MainActor
struct ContactBulkAccess {
    let session: SessionStore

    /// Lists and searches contacts.
    var read: Bool { !session.restricted && session.can(.viewContacts) }
    /// PATCH /contacts: needs Manage contacts, and a workspace its reseller has not paused.
    var write: Bool { !session.restricted && session.canAct(.manageContacts) }
    /// Campaign names come from GET /campaigns, which needs View campaigns.
    var campaigns: Bool { session.can(.viewCampaigns) }
}

/// Where a selection was made, shown so a bulk write never runs without its list being named.
struct ContactBulkScope: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case campaign, segment }
    let kind: Kind
    let name: String

    var phrase: String {
        switch kind {
        case .campaign: "These are leads of \(name). Changes apply to the contacts themselves, everywhere they appear, not only in this campaign."
        case .segment: "These are members of the \(name) segment. Changes apply to the contacts themselves, everywhere they appear."
        }
    }
}

// MARK: - Custom field names

/// A custom-field name as the server stores it (`utils.NormalizeJSONKey`, `utils.IsValidJSONKey`).
enum ContactFieldName {
    static let maxBytes = 255
    static let rules = "Use letters, numbers, underscores, spaces or dashes, starting and ending with a letter or number."

    /// Trims and collapses whitespace runs, as the server does before checking.
    static func normalized(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Why the server would refuse this already-normalized name, or nil.
    static func problem(_ name: String) -> String? {
        if name.isEmpty { return "Needs a field name." }
        if name.utf8.count > maxBytes { return "Field names can be up to \(maxBytes) characters." }
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
        guard name.allSatisfy({ word($0) || $0 == " " || $0 == "-" }),
              let first = name.first, let last = name.last, word(first), word(last) else {
            return "“\(name)” can't be a field name. \(rules)"
        }
        return nil
    }
}

/// The workspace's known custom-field names from GET /contacts/custom-fields (at most the 200 most used).
@MainActor @Observable
final class ContactFieldNames {
    private(set) var names: [String] = []
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var issue: String?

    func load(_ session: SessionStore) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let owner = session.workspaceOwner
        do {
            let answer: WorkspaceValue = try await session.api.get("contacts/custom-fields")
            guard owner == session.workspaceOwner else { return }
            names = answer.record.strings("data")
            loaded = true
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard owner == session.workspaceOwner else { return }
            issue = ContactsStore.lostAccess(error)
                ? "Your role can't list contact fields. You can still type a field name."
                : "Couldn't load your contact fields. You can still type a field name, or try again."
        }
    }

    func reset() {
        names = []
        loaded = false
        issue = nil
    }
}

// MARK: - Field operations

/// One queued custom-field change; changes run top to bottom on every selected contact.
struct ContactFieldChange: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case set, rename, remove
        var id: String { rawValue }

        var title: String {
            switch self {
            case .set: "Set value"
            case .rename: "Rename field"
            case .remove: "Remove field"
            }
        }

        var symbol: String {
            switch self {
            case .set: "pencil"
            case .rename: "arrow.left.arrow.right"
            case .remove: "minus.circle"
            }
        }

        /// The server's ADD and EDIT both overwrite, so a set travels as ADD.
        var wire: String {
            switch self {
            case .set: "ADD"
            case .rename: "RENAME"
            case .remove: "DELETE"
            }
        }

        var hint: String {
            switch self {
            case .set: "Gives every selected contact this value, replacing any value they already have."
            case .rename: "Moves the value to a new field name on contacts that have the field. Others are left alone."
            case .remove: "Deletes the field and its value from every selected contact. This can't be undone."
            }
        }
    }

    let id = UUID()
    var kind: Kind = .set
    var name = ""
    /// The value for a set, or the new name for a rename.
    var value = ""

    var key: String { ContactFieldName.normalized(name) }
    var newName: String { ContactFieldName.normalized(value) }

    /// What still blocks this change, or nil when it can be sent.
    var problem: String? {
        if key.isEmpty { return "Choose a field." }
        if let issue = ContactFieldName.problem(key) { return issue }
        switch kind {
        case .set:
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a value for “\(key)”, or remove it to clear the field." }
        case .rename:
            if newName.isEmpty { return "Choose the new name for “\(key)”." }
            if let issue = ContactFieldName.problem(newName) { return issue }
            if newName == key { return "The new name is the same as “\(key)”." }
        case .remove:
            break
        }
        return nil
    }

    var touched: Bool { !name.isEmpty || !value.isEmpty }

    var payload: ContactBulkFieldPayload {
        ContactBulkFieldPayload(type: kind.wire, key: key, value: kind == .remove ? "" : (kind == .rename ? newName : value))
    }

    /// The change in one sentence, for the review.
    var sentence: String {
        switch kind {
        case .set: "Set “\(key)” to “\(value)”, replacing any value already there."
        case .rename: "Rename “\(key)” to “\(newName)” on contacts that have it. Any value they already had under “\(newName)” is replaced."
        case .remove: "Delete “\(key)” and its value."
        }
    }
}

// MARK: - Draft

/// Everything a member has queued in the bulk edit sheet, before review.
struct ContactBulkDraft: Equatable {
    enum Subscription: Hashable { case leave, subscribe, unsubscribe }

    /// One request carries at most this many field changes, as the dashboard allows.
    static let maxFieldChanges = 100

    var subscription: Subscription = .leave
    var addLabels: Set<String> = []
    var removeLabels: Set<String> = []
    var addCampaigns: Set<String> = []
    var removeCampaigns: Set<String> = []
    var skipActive = false
    var fields: [ContactFieldChange] = []

    var touched: Bool { self != ContactBulkDraft() }

    var hasChanges: Bool {
        subscription != .leave || !addLabels.isEmpty || !removeLabels.isEmpty
            || !addCampaigns.isEmpty || !removeCampaigns.isEmpty || !fields.isEmpty
    }

    /// Why the draft can't be reviewed yet, in the order to fix them.
    var problems: [String] {
        var out: [String] = []
        if !hasChanges { out.append("Pick at least one change.") }
        if !addLabels.isDisjoint(with: removeLabels) { out.append("A label can't be added and removed at once.") }
        if !addCampaigns.isDisjoint(with: removeCampaigns) { out.append("A campaign can't be added and removed at once.") }
        if fields.count > Self.maxFieldChanges { out.append("Send at most \(Self.maxFieldChanges) field changes at a time.") }
        for (index, change) in fields.enumerated() {
            if let problem = change.problem { out.append("Field change \(index + 1): \(problem)") }
        }
        return out
    }

    /// Things the member should know but that don't block sending.
    func warnings(known: [String]) -> [String] {
        var out: [String] = []
        var seen: [String: Int] = [:]
        for change in fields where change.problem == nil {
            seen[change.key, default: 0] += 1
            if change.kind == .rename { seen[change.newName, default: 0] += 1 }
        }
        let repeated = seen.filter { $0.value > 1 }.keys.sorted()
        if !repeated.isEmpty {
            out.append("\(repeated.map { "“\($0)”" }.joined(separator: ", ")) changes more than once. Changes run top to bottom, so the last one wins.")
        }
        let existing = Set(known)
        for change in fields where change.kind == .rename && change.problem == nil && existing.contains(change.newName) {
            out.append("Some contacts already have “\(change.newName)”. Renaming “\(change.key)” replaces their value.")
        }
        return out
    }

    /// The request body for `selection` (a select-all) or else the listed `ids`.
    func body(ids: [String], selection: ContactSelection?) -> ContactBulkEditBody {
        var body = selection.map { $0.edit { _ in } } ?? ContactBulkEditBody(contacts: ids)
        switch subscription {
        case .leave: break
        case .subscribe: body.subscribe = true
        case .unsubscribe: body.subscribe = false
        }
        if !addLabels.isEmpty { body.addCategories = addLabels.sorted() }
        if !removeLabels.isEmpty { body.removeCategories = removeLabels.sorted() }
        if !addCampaigns.isEmpty {
            body.addCampaigns = addCampaigns.sorted()
            if skipActive { body.skipActiveInOtherCampaigns = true }
        }
        if !removeCampaigns.isEmpty { body.removeCampaigns = removeCampaigns.sorted() }
        if !fields.isEmpty { body.fields = fields.map(\.payload) }
        return body
    }

    /// Removing, unsubscribing, renaming and deleting fields are hard to walk back.
    var destructive: Bool {
        !removeLabels.isEmpty || !removeCampaigns.isEmpty || subscription == .unsubscribe
            || fields.contains { $0.kind != .set }
    }

    /// Writes that cost or start something: enrolment and re-subscription.
    var consequential: Bool { !addCampaigns.isEmpty || subscription == .subscribe }
}

// MARK: - Campaign choices

/// Every campaign the member may pick, paged in full; a failure is reported, never shown as an empty workspace.
@MainActor @Observable
final class ContactCampaignChoices {
    private(set) var items: [ContactMiniCampaign] = []
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var issue: String?
    /// Pages stopped early (error or a repeated cursor), so some campaigns may be missing.
    private(set) var partial = false

    func load(_ session: SessionStore, seed: [ContactMiniCampaign]) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let owner = session.workspaceOwner
        var all: [ContactMiniCampaign] = []
        var seen = Set<String>()
        var followed = Set<String>()
        var cursor: String?
        var stoppedEarly = false
        var failure: String?
        for page in 0..<ContactCampaignOptions.maxPages {
            var query: [String: String?] = ["limit": "100"]
            if let cursor { query["cursor"] = cursor }
            let answer: ListResponse<ContactMiniCampaign>
            do {
                answer = try await session.api.get("campaigns", query: query)
            } catch is CancellationError {
                return
            } catch {
                guard owner == session.workspaceOwner else { return }
                if page == 0 {
                    items = seed
                    issue = ContactsStore.lostAccess(error)
                        ? "Your role can't list campaigns, so campaign changes aren't available."
                        : "Couldn't load campaigns. \(error.localizedDescription)"
                    partial = !seed.isEmpty
                    loaded = false
                    return
                }
                stoppedEarly = true
                failure = "Some campaigns didn't load. Try again to see them all."
                break
            }
            guard owner == session.workspaceOwner else { return }
            for campaign in answer.data where seen.insert(campaign.id).inserted { all.append(campaign) }
            guard answer.pagination?.hasMore == true, let next = answer.pagination?.nextCursor, !next.isEmpty else { break }
            guard followed.insert(next).inserted else {
                stoppedEarly = true
                failure = "Warmbly repeated a page of campaigns, so the list may be incomplete."
                break
            }
            cursor = next
        }
        items = all
        partial = stoppedEarly
        issue = failure
        loaded = true
    }

    func reset() {
        items = []
        loaded = false
        partial = false
        issue = nil
    }
}

// MARK: - Sending

/// One reviewed PATCH /contacts: same bytes and Idempotency-Key per attempt, bound to its context and valid only while the server holds the key.
struct ContactBulkIntent: Equatable {
    let body: Data
    let key: String
    let owner: WorkspaceOwner
    let origin: String
    /// The member's roles and scope when confirmed; a change voids it.
    let access: String
    /// The API sign-in it was confirmed under; a newer one is refused.
    let identity: Int?
    let issuedAt: Date

    @MainActor
    static func make(_ edit: ContactBulkEditBody, session: SessionStore, identity: Int? = nil) throws -> Self {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization else { throw RequestScopeError.workspaceUnconfirmed }
        guard let body = encoded(edit) else { throw WorkspaceIssue("This change couldn't be prepared. Nothing was sent.") }
        return Self(body: body, key: UUID().uuidString, owner: owner, origin: APIClient.originKey(),
                    access: session.shellIdentity, identity: identity, issuedAt: Date())
    }

    /// The exact bytes sent for `edit`, so two requests compare by what the server would receive.
    static func encoded(_ edit: ContactBulkEditBody) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(edit)
    }

    /// Whether `edit` is the same request, so a resend may reuse this key.
    func matches(_ edit: ContactBulkEditBody) -> Bool { Self.encoded(edit) == body }

    /// Within the window the server still answers for this key.
    var fresh: Bool {
        let age = Date().timeIntervalSince(issuedAt)
        return age >= 0 && age < SendAttempt.keyLifetime
    }

    /// Refuses before sending when anything it was confirmed under changed.
    @MainActor
    func check(_ session: SessionStore) throws {
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        guard session.workspaceOwner == owner else {
            throw owner.userID == session.user?.id ? RequestScopeError.workspaceChanged : RequestScopeError.signedOut
        }
        guard session.shellIdentity == access, !session.isSwitchingOrganization else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
    }

    /// Anything refused before the request leaves is thrown as `ContactKeyedStop`.
    @MainActor
    func send(_ session: SessionStore) async throws -> ContactBulkAnswer {
        guard fresh else { throw ContactKeyedStop(ContactKeyedError.expired) }
        do { try check(session) } catch { throw ContactKeyedStop(error) }
        let api = session.api
        if let identity, await api.identity != identity { throw ContactKeyedStop(RequestScopeError.signedOut) }
        do { try check(session) } catch { throw ContactKeyedStop(error) }
        let bound = owner, signIn = identity, server = origin, bytes = body, idempotency = key
        let answer: WorkspaceValue = try await WorkspaceContext.$owner.withValue(bound) {
            try await WorkspaceContext.$identity.withValue(signIn) {
                try await WorkspaceContext.$origin.withValue(server) {
                    try await api.request(.patch, "contacts", bodyData: bytes, idempotencyKey: idempotency) as WorkspaceValue
                }
            }
        }
        return ContactBulkAnswer(answer)
    }
}

/// What a 2xx PATCH /contacts answered: the updated rows, or (for a select-all or a newer server) no rows.
enum ContactBulkAnswer: Equatable {
    /// The hydrated rows of every contact the request named, not only the ones it changed.
    case rows(Int)
    /// No rows: `null`, an empty body or a summary object. Still a success.
    case accepted

    init(_ value: WorkspaceValue) {
        if case .array(let rows) = value { self = .rows(rows.count) } else { self = .accepted }
    }
}

/// One keyed PATCH /contacts flow: the reviewed request while its outcome is uncertain, and how the last attempt ended.
@MainActor @Observable
final class ContactBulkSendState {
    /// The request last sent; while its outcome is uncertain, nothing else replaces it without `forget()`.
    private(set) var pending: ContactBulkIntent?
    private(set) var failure: ContactKeyedFailure?
    /// The API sign-in read with the member, workspace and access it was read under.
    private(set) var identity: Int?
    private var identityOwner: WorkspaceOwner?
    private var identityAccess: String?
    /// Bumped per attempt so a late reply from a replaced one changes nothing.
    private(set) var attempt = 0
    private(set) var busy = false
    private var retrying = false

    /// Reads the API sign-in for the member and access on screen now; a change while reading keeps nothing.
    func capture(_ session: SessionStore) async {
        let owner = session.workspaceOwner, access = session.shellIdentity
        let read = await session.api.identity
        guard owner != nil, owner == session.workspaceOwner, access == session.shellIdentity else { return }
        identity = read
        identityOwner = owner
        identityAccess = access
    }

    /// An earlier attempt may have applied; a new request needs a check or `forget()`.
    var uncertain: Bool { pending != nil && failure?.uncertain == true }
    /// That attempt is too old for its key to be resent.
    var expired: Bool { uncertain && pending?.fresh == false }
    /// The uncertain request may be sent again as it was.
    var resendable: Bool { uncertain && failure?.resendable == true && !expired }

    /// The request to send: the uncertain one again when unchanged, a new one when nothing is uncertain, else nil.
    func prepare(_ edit: ContactBulkEditBody, owner: WorkspaceOwner, access: String) -> ContactBulkIntent? {
        guard !busy else { return nil }
        if !uncertain { pending = nil }
        guard let identity, identityOwner == owner, identityAccess == access else {
            block("Your sign-in is still being confirmed for this workspace, so nothing was sent. Try again in a moment.")
            return nil
        }
        if let pending {
            guard pending.matches(edit), pending.owner == owner, pending.access == access,
                  pending.identity == identity, pending.origin == APIClient.originKey() else {
                block(ContactKeyedError.changed.localizedDescription)
                return nil
            }
            guard pending.fresh else {
                block(ContactKeyedError.expired.localizedDescription)
                return nil
            }
            return pending
        }
        guard let body = ContactBulkIntent.encoded(edit) else {
            block("This change couldn't be prepared. Nothing was sent.")
            return nil
        }
        return ContactBulkIntent(body: body, key: UUID().uuidString, owner: owner, origin: APIClient.originKey(),
                                 access: access, identity: identity, issuedAt: Date())
    }

    /// The uncertain request exactly as reviewed, for an explicit resend; nil (with the reason) when it can't go again.
    func again() -> ContactBulkIntent? {
        guard !busy, let pending, uncertain else { return nil }
        guard failure?.resendable == true else { return nil }
        guard pending.fresh else {
            block(ContactKeyedError.expired.localizedDescription)
            return nil
        }
        return pending
    }

    /// Starts an attempt; nil while one is in flight, so a second tap sends nothing.
    func begin(_ intent: ContactBulkIntent) -> Int? {
        guard !busy else { return nil }
        if uncertain, pending != intent {
            block(ContactKeyedError.changed.localizedDescription)
            return nil
        }
        retrying = uncertain && pending == intent
        pending = intent
        if !uncertain { failure = nil }
        busy = true
        attempt += 1
        return attempt
    }

    /// Refused before preparing or sending; an earlier uncertainty is kept.
    func block(_ text: String) {
        if let failure, failure.uncertain, pending != nil {
            self.failure = failure.with("\(text) \(ContactKeyedPost.earlier)")
        } else {
            pending = nil
            failure = .moved(text)
        }
    }

    /// Records a failure; true when it may have applied.
    @discardableResult
    func fail(_ error: Error, lostText: String, attempt: Int) -> Bool {
        guard attempt == self.attempt else { return false }
        busy = false
        let outcome = ContactKeyedPost.classify(error, lostText: lostText)
        if !outcome.uncertain, retrying, !ContactKeyedPost.answersForKey(error) {
            // A refusal made before the key was read says nothing about the earlier attempt.
            block(outcome.message)
            return true
        }
        if !outcome.uncertain { pending = nil }
        retrying = false
        failure = outcome
        return outcome.uncertain
    }

    /// The attempt paused for a fresh sign-in; the same intent runs again if the member confirms.
    func paused(_ attempt: Int) {
        guard attempt == self.attempt else { return }
        busy = false
    }

    func succeeded(_ attempt: Int) -> Bool {
        guard attempt == self.attempt else { return false }
        busy = false
        pending = nil
        failure = nil
        retrying = false
        return true
    }

    /// The member chose, after a separate confirmation, a new request although an earlier one may have applied.
    func forget() {
        guard !busy else { return }
        pending = nil
        failure = nil
        retrying = false
    }

    /// Drops a settled message; an uncertain one stays until checked or forgotten.
    func clearSettled() {
        guard !uncertain, !busy else { return }
        pending = nil
        failure = nil
    }

    /// The member, workspace or access changed: the sign-in read no longer applies, an uncertain attempt stays on record.
    func rescope() {
        identity = nil
        identityOwner = nil
        identityAccess = nil
        clearSettled()
    }
}

/// The explicit way past an uncertain bulk write: check first, resend the same request, or a separately confirmed new one.
struct ContactBulkUncertainActions: View {
    let send: ContactBulkSendState
    /// What the member checks, e.g. "these contacts" or "the campaign's leads".
    let what: String
    let check: (() -> Void)?
    let resend: () -> Void

    @State private var confirmNew = false

    var body: some View {
        if let failure = send.failure, send.uncertain {
            if let check {
                Button("Check \(what)", systemImage: "arrow.clockwise.circle", action: check)
                    .frame(minHeight: 44)
                    .disabled(send.busy)
            }
            if send.resendable {
                Button("Send the same request again", systemImage: "arrow.clockwise", action: resend)
                    .frame(minHeight: 44)
                    .disabled(send.busy)
            } else if failure.resendable, send.expired {
                Text("That attempt is too old to send again as it was.").font(.footnote).foregroundStyle(.secondary)
            }
            Button("Start a new request…", systemImage: "plus.circle") { confirmNew = true }
                .frame(minHeight: 44)
                .disabled(send.busy)
                .confirmationDialog("Start a new request?", isPresented: $confirmNew, titleVisibility: .visible) {
                    Button("Start a new request", role: .destructive) { send.forget() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The earlier request may already have applied. Check \(what) first; a new request is reviewed and confirmed again before it is sent.")
                }
        }
    }
}
