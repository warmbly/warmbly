import SwiftUI

/// Backs one open compose window: mailbox candidates for the From picker,
/// the send call, and the autosaved working copy (client-generated draft id,
/// idempotent PUT on a debounce, web parity).
///
/// Every call is bound to the member and workspace the window opened in
/// (`WorkspaceContext.owner`), so nothing it does lands in a workspace opened later.
@MainActor
@Observable
final class ComposeStore {
    // MARK: Owner

    /// Who and where this window was opened; set once, never replaced by a later session.
    private(set) var owner: WorkspaceOwner?

    /// The server the window was opened against; nothing it holds is written to another.
    let origin = APIClient.originKey()
    /// The sign-in the window was opened under (`APIClient.identity`), read once at open.
    private(set) var identity: Int?

    /// Binds the window to the workspace it was presented in. Later calls keep the first owner.
    func bind(_ owner: WorkspaceOwner?) {
        guard self.owner == nil, let owner else { return }
        self.owner = owner
    }

    /// Pins the window's sign-in and adopts edits an earlier window of this draft could not save; true when there were some.
    @discardableResult
    func attach(_ api: APIClient, owner current: WorkspaceOwner?) async -> Bool {
        guard identity == nil, let owner else { return false }
        let pinned = await api.identity
        // Signed out or switched while reading it: the window belongs to none of what is open now.
        guard identity == nil, owner == current, origin == APIClient.originKey() else { return false }
        identity = pinned
        let key = outboxKey(owner, identity: pinned)
        guard !closed, ComposeDraftOutbox.shared.take(key) else { return false }
        // An older held copy already on the wire lands first, so this window's write is the last word.
        await ComposeDraftOutbox.shared.settle(key)
        guard !closed, owner == current else { return false }
        lastSavedPayload = nil
        lastQueuedPayload = nil
        saveState = .failed("Not saved yet.")
        return true
    }

    private func outboxKey(_ owner: WorkspaceOwner, identity: Int) -> ComposeDraftOutbox.Key {
        ComposeDraftOutbox.Key(draftID, owner: owner, origin: origin, identity: identity)
    }

    /// Whether `owner` is the workspace this window belongs to.
    func belongs(to current: WorkspaceOwner?) -> Bool {
        guard let owner else { return false }
        return owner == current
    }

    // MARK: Write gate

    /// Whether this window may write now (role, workspace, sign-in, partner pause); set by the view.
    private var writeGate: (@MainActor () -> Bool)?

    func setWriteGate(_ gate: @escaping @MainActor () -> Bool) { writeGate = gate }

    /// Server writes (send, AI, remote draft updates) are allowed right now.
    var writable: Bool { writeGate?() ?? false }

    /// A write was refused because the workspace's reseller paused it; `seq` makes each refusal a change.
    struct PartnerRefusal: Equatable {
        var code: String
        var seq: Int
    }

    private(set) var partnerRefusal: PartnerRefusal?

    /// Records a partner-pause refusal so the view can refresh the pause state.
    private func notePartnerRefusal(_ error: Error) {
        guard let code = (error as? APIError)?.code,
              code == "organization_suspended" || code == "organization_cancelled" else { return }
        partnerRefusal = PartnerRefusal(code: code, seq: (partnerRefusal?.seq ?? 0) + 1)
    }

    /// Stops a queued draft write from leaving; text stays in the window and is written once writes return.
    func suspendWrites() {
        debounceTask?.cancel()
        debounceTask = nil
        // What was queued is written again later, so nothing counts as sent.
        lastQueuedPayload = lastSavedPayload
        if !closed, !isSending { saveState = .failed(Self.pausedSaveMessage) }
    }

    static let pausedSaveMessage = "Not saved to the server: this workspace is paused."

    private func requireWritable() throws {
        guard writable else { throw ComposeError.paused }
    }

    private func bound<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        guard let owner else { throw RequestScopeError.workspaceUnconfirmed }
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        return try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
        }
    }

    // MARK: Candidates

    private(set) var candidates: [ComposeCandidate] = []
    private(set) var recommendedAccountID: String?
    private(set) var recommendedReason: String?
    private(set) var contact: Contact?
    private(set) var suppression: ComposeSuppression?
    private(set) var candidatesLoaded = false
    /// The address `suppression` and `contact` describe; a banner never shows them for another.
    private(set) var candidatesAddress = ""

    private var candidatesGeneration = 0

    // MARK: Send / errors

    private(set) var isSending = false
    private(set) var errorMessage: String?

    // MARK: Draft autosave

    enum SaveState: Equatable { case idle, saving, saved, failed(String) }

    /// Client-generated id; the same id on every PUT makes autosave idempotent.
    let draftID: String
    private(set) var saveState: SaveState = .idle
    /// What the server holds, as far as this window knows.
    private var lastSavedPayload: ComposeDraftPayload?
    /// The newest payload sent or queued; a revert to it cancels nothing that is needed.
    private var lastQueuedPayload: ComposeDraftPayload?
    private var draftPersisted: Bool
    /// A PUT was sent, so the server may hold the draft even if its answer never came.
    private var upsertAttempted = false
    /// Debounce before the next write is queued.
    private var debounceTask: Task<Void, Never>?
    /// Writes run one at a time in order, so an older PUT never lands after a newer one or a delete.
    private var writeChain: Task<Void, Never>?
    /// Set by send or discard: queued writes stop and the draft is never written again.
    private(set) var closed = false

    /// Plain composer cap, in characters.
    static let bodyLimit = ComposerBody.plainLimit

    init(draft: ComposeDraft? = nil) {
        draftID = draft?.id ?? UUID().uuidString.lowercased()
        // A server draft always carries its timestamps; an undone send restored here does not exist yet.
        draftPersisted = draft?.updatedAt != nil || draft?.createdAt != nil
        if let draft, draftPersisted {
            let payload = ComposeDraftPayload(
                emailAccountID: draft.emailAccountID ?? "",
                to: draft.to ?? [],
                cc: draft.cc ?? [],
                bcc: draft.bcc ?? [],
                subject: draft.subject ?? "",
                body: draft.body ?? "",
                bodyHTML: draft.bodyHTML ?? ""
            )
            lastSavedPayload = payload
            lastQueuedPayload = payload
            saveState = .saved
        }
    }

    func setError(_ message: String) { errorMessage = message }
    func clearError() { errorMessage = nil }

    /// Scores every active mailbox against the recipient. Guarded by a
    /// generation counter so a stale response never overwrites a newer one.
    func loadCandidates(_ api: APIClient, to address: String) async {
        candidatesGeneration += 1
        let gen = candidatesGeneration
        do {
            let response: ComposeCandidatesResponse = try await bound {
                try await api.get("unibox/compose/candidates", query: ["to": address.isEmpty ? nil : address])
            }
            guard gen == candidatesGeneration else { return }
            withAnimation(.snappy) {
                candidates = response.accounts ?? []
                recommendedAccountID = response.recommendedAccountID
                recommendedReason = response.recommendedReason
                contact = response.contact
                suppression = response.suppression
                candidatesAddress = address
                candidatesLoaded = true
            }
        } catch {
            guard gen == candidatesGeneration else { return }
            // Candidates are advisory; the picker shows what it has, but never another address's suppression.
            if candidatesAddress != address {
                suppression = nil
                contact = nil
            }
            candidatesLoaded = true
        }
    }

    var recommendedCandidate: ComposeCandidate? {
        candidates.first { $0.id == recommendedAccountID } ?? candidates.first { $0.recommended == true }
    }

    // MARK: Account tags

    /// Mailbox id -> tag ids, from the account directory; feeds the picker's
    /// tag filter and the tag-scoped Auto preview.
    private(set) var accountTags: [String: Set<String>] = [:]
    /// Every page was read; a partial directory only narrows the filter, never the send.
    private(set) var accountTagsComplete = false
    private var accountTagsLoading = false

    /// Pages `GET /emails` once per window, only for a member who can read it; a failed page keeps what loaded.
    func loadAccountTags(_ api: APIClient, allowed: Bool) async {
        guard allowed, !accountTagsComplete, !accountTagsLoading else { return }
        accountTagsLoading = true
        defer { accountTagsLoading = false }
        var tags = accountTags
        var cursor: String?
        // 50 pages of 500 covers any workspace the directory serves; the cap stops a cursor loop.
        for _ in 0..<50 {
            let query: [String: String?] = ["limit": "500", "cursor": cursor]
            guard let page: ListResponse<EmailAccount> = try? await bound({ try await api.get("emails", query: query) }),
                  !Task.isCancelled else { return }
            for account in page.data { tags[account.id] = Set(account.tags ?? []) }
            accountTags = tags
            guard page.pagination?.hasMore == true, let next = page.pagination?.nextCursor, !next.isEmpty, next != cursor else {
                accountTagsComplete = true
                return
            }
            cursor = next
        }
    }

    /// Best mailbox carrying the tag: first member in candidate order, which
    /// is already score-sorted by the backend.
    func bestCandidate(inTag tagID: String) -> ComposeCandidate? {
        candidates.first { accountTags[$0.id]?.contains(tagID) == true }
    }

    // MARK: Autosave

    /// Whether the window holds edits the server does not have yet.
    func hasUnsavedChanges(_ payload: ComposeDraftPayload) -> Bool {
        guard !closed else { return false }
        if payload.isEmpty { return draftPersisted }
        return payload != lastSavedPayload
    }

    /// Debounced upsert; the empty draft is deleted instead of saved so
    /// abandoned windows don't litter the Drafts list.
    func scheduleAutosave(_ api: APIClient, payload: ComposeDraftPayload) {
        // A live window took the handed-back text into its fields, so they are the newest copy again.
        if !closeRequested { interrupted = nil }
        debounceTask?.cancel()
        debounceTask = nil
        guard !closed, payload != lastQueuedPayload else { return }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.enqueueSave(api, payload: payload)
        }
    }

    /// Persists the pending edit (or deletes an emptied draft); true when the server now holds it.
    @discardableResult
    func flush(_ api: APIClient, payload: ComposeDraftPayload) async -> Bool {
        debounceTask?.cancel()
        debounceTask = nil
        guard !closed else { return true }
        if payload != lastQueuedPayload { enqueueSave(api, payload: payload) }
        await writeChain?.value
        return !hasUnsavedChanges(payload)
    }

    /// Flush on close: what doesn't reach the server stays in this workspace's outbox, unless `signedIn` is false (sign-out keeps nothing).
    func flushOnClose(_ api: APIClient, payload latest: ComposeDraftPayload, signedIn: Bool) {
        closeRequested = true
        let payload = interrupted ?? latest
        guard !closed, let owner, let identity, signedIn, origin == APIClient.originKey() else { return }
        guard hasUnsavedChanges(payload) else { return }
        let key = outboxKey(owner, identity: identity)
        ComposeDraftOutbox.shared.hold(key, payload: payload)
        // Paused or otherwise not writable: held on this device only, written when Drafts opens writable.
        guard writable else {
            debounceTask?.cancel()
            debounceTask = nil
            return
        }
        Task { [self] in
            if await flush(api, payload: payload) {
                ComposeDraftOutbox.shared.release(key, payload: payload)
            }
        }
    }

    /// The window is going away; set by its close flush.
    private var closeRequested = false
    /// Full-editor text nobody confirmed, handed back when that editor was torn down with the window.
    private var interrupted: ComposeDraftPayload?

    /// Keeps the full editor's unconfirmed text with this window's draft, under its own sign-in and workspace.
    func keepInterrupted(_ api: APIClient, payload: ComposeDraftPayload, signedIn: Bool) {
        guard !closed else { return }
        interrupted = payload
        if closeRequested { flushOnClose(api, payload: payload, signedIn: signedIn) }
    }

    /// Drops this window's held copy once the draft is gone on the server (sent or discarded).
    private func dropHeld() {
        guard let owner, let identity else { return }
        ComposeDraftOutbox.shared.drop(outboxKey(owner, identity: identity))
    }

    /// Retries the last failed write now.
    func retrySave(_ api: APIClient, payload: ComposeDraftPayload) {
        debounceTask?.cancel()
        debounceTask = nil
        enqueueSave(api, payload: payload)
    }

    private func enqueueSave(_ api: APIClient, payload: ComposeDraftPayload) {
        guard !closed else { return }
        lastQueuedPayload = payload
        let previous = writeChain
        writeChain = Task { [weak self] in
            await previous?.value
            guard let self, !self.closed else { return }
            await self.write(api, payload: payload)
        }
    }

    private func write(_ api: APIClient, payload: ComposeDraftPayload) async {
        // Checked when the write's turn comes, not when it was queued.
        guard writable else {
            fail(message: Self.pausedSaveMessage, payload: payload)
            return
        }
        if payload.isEmpty {
            guard draftPersisted else {
                lastSavedPayload = payload
                saveState = .idle
                return
            }
            do {
                try await removeOnServer(api)
                lastSavedPayload = payload
                saveState = .idle
            } catch {
                fail(error, payload: payload)
            }
            return
        }
        if let problem = payload.sizeProblem {
            fail(message: problem, payload: payload)
            return
        }
        saveState = .saving
        upsertAttempted = true
        do {
            struct UpsertResponse: Codable, Sendable { var id: String? }
            let id = draftID
            let _: UpsertResponse = try await bound { try await api.put("unibox/drafts/\(id)", body: payload) }
            draftPersisted = true
            lastSavedPayload = payload
            if !closed { saveState = .saved }
        } catch is CancellationError {
            fail(message: "Not saved yet.", payload: payload)
        } catch {
            fail(error, payload: payload)
        }
    }

    private func fail(_ error: Error, payload: ComposeDraftPayload) {
        notePartnerRefusal(error)
        fail(message: Self.saveMessage(error), payload: payload)
    }

    private func fail(message: String, payload: ComposeDraftPayload) {
        // The next edit, or Retry, writes it again.
        if lastQueuedPayload == payload { lastQueuedPayload = nil }
        if !closed { saveState = .failed(message) }
    }

    private static func saveMessage(_ error: Error) -> String {
        switch error {
        case RequestScopeError.workspaceChanged, RequestScopeError.workspaceSwitching,
             RequestScopeError.workspaceUnconfirmed, RequestScopeError.workspaceUnavailable:
            "Not saved: this draft belongs to another workspace."
        case RequestScopeError.signedOut:
            "Not saved: you were signed out."
        case let error as APIError where error.code == "organization_suspended" || error.code == "organization_cancelled":
            pausedSaveMessage
        case let APIError.server(_, payload):
            "Not saved: \(payload?.message ?? "the server refused it.")"
        default:
            "Not saved. Check your connection and try again."
        }
    }

    private func removeOnServer(_ api: APIClient) async throws {
        struct DeleteResponse: Codable, Sendable { var deleted: Bool? }
        let id = draftID
        let _: DeleteResponse = try await bound { try await api.delete("unibox/drafts/\(id)") }
        draftPersisted = false
    }

    /// Discards the working copy after in-flight writes finish, so a late PUT cannot revive it; true when the server copy is gone.
    @discardableResult
    func discard(_ api: APIClient) async -> Bool {
        // Deleting the saved copy is a server write; while paused the draft stays as it is.
        guard writable else { return false }
        closed = true
        debounceTask?.cancel()
        await writeChain?.value
        dropHeld()
        saveState = .idle
        // A write that was in flight may have created it, so delete whenever one was attempted.
        guard draftPersisted || upsertAttempted else { return true }
        do {
            try await removeOnServer(api)
            return true
        } catch {
            return false
        }
    }

    /// Re-opens autosave after a send failed or a discard could not reach the server.
    func reopen() { closed = false }

    // MARK: Send

    /// Sends once; the draft closes before the request, and a resend reuses the key so a lost answer never becomes a second email.
    private(set) var attempt = SendAttempt()

    /// The member confirmed sending again although the last attempt may have gone out.
    func sendAgainAnyway() {
        attempt.startOver()
        errorMessage = nil
    }

    private static let sendPath = "unibox/compose"

    /// Sending `request` now would start a new email while an earlier attempt may have gone out.
    func needsConfirmation(_ request: ComposeSendRequest) -> Bool {
        guard let body = try? SendAttempt.encode(request) else { return false }
        return attempt.needsConfirmation(Self.sendPath, body: body)
    }

    func send(_ api: APIClient, request: ComposeSendRequest) async throws -> ComposeSendResponse {
        // Closed by a discard or a send that went out: nothing more leaves this window.
        guard !isSending, !closed else { throw ComposeError.alreadySending }
        try requireWritable()
        // Encoded once: these exact bytes are compared, keyed and sent.
        let prepared = try attempt.prepare(Self.sendPath, body: SendAttempt.encode(request))
        isSending = true
        errorMessage = nil
        defer { isSending = false }
        debounceTask?.cancel()
        await writeChain?.value
        // Paused, switched or signed out while earlier writes finished: nothing leaves, and nothing is queued for later.
        guard writable else {
            lastQueuedPayload = nil
            throw ComposeError.paused
        }
        closed = true
        let response: ComposeSendResponse
        do {
            response = try await bound {
                try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
            }
        } catch APIError.decoding {
            // The server accepted it (2xx) in a shape this build can't read: it went out.
            response = ComposeSendResponse()
        } catch {
            notePartnerRefusal(error)
            let failure = attempt.failed(error)
            closed = false
            lastQueuedPayload = nil
            throw ComposeError.sendFailed(failure.message)
        }
        attempt.succeeded()
        dropHeld()
        if draftPersisted || upsertAttempted {
            do {
                try await removeOnServer(api)
            } catch {
                // Sent, but the saved copy is still listed; Drafts hides it and deletes it again later.
                if let owner, let identity { ComposeDraftOutbox.shared.markSent(outboxKey(owner, identity: identity)) }
            }
        }
        return response
    }

    // MARK: Grounded AI draft

    func aiDraft(
        _ api: APIClient, to: String?, subject: String?, instruction: String?
    ) async throws -> ComposeAIDraftResponse {
        try requireWritable()
        let body = ComposeAIDraftRequest(to: to, subject: subject, instruction: instruction)
        do {
            return try await bound { try await api.post("unibox/compose/draft", body: body, idempotent: true) }
        } catch {
            notePartnerRefusal(error)
            throw error
        }
    }

    /// `POST /templates/:id/render` in this window's workspace.
    func renderTemplate(_ api: APIClient, id: String, values: [String: String]) async throws -> TemplateRenderResult {
        let body = TemplateRenderBody(variables: values)
        return try await bound { try await api.post("templates/\(id)/render", body: body) }
    }

    /// Runs a caller's spending request (AI rewrite) in this window's workspace, only while it may write.
    func run<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        try requireWritable()
        do {
            return try await bound(operation)
        } catch {
            notePartnerRefusal(error)
            throw error
        }
    }
}

enum ComposeError: LocalizedError {
    case alreadySending
    case sendFailed(String)
    case paused

    var errorDescription: String? {
        switch self {
        case .alreadySending: "This email is already being sent."
        case let .sendFailed(message): message
        case .paused: "Sending and AI writing are unavailable right now. Your text is kept in this window."
        }
    }
}

// MARK: - Unsaved drafts outbox

/// Unsaved edits from closed windows, in memory only, rewritten when that exact sign-in reopens the workspace's Drafts; sign-out clears them.
@MainActor
@Observable
final class ComposeDraftOutbox {
    static let shared = ComposeDraftOutbox()

    /// The live write check, asked before every held write: member, sign-in, server, workspace, role and pause.
    typealias Gate = @MainActor @Sendable () async -> Bool

    /// One draft as one sign-in on one server holds it.
    struct Key: Hashable, Sendable {
        var draftID: String
        var userID: String
        var orgID: String
        var origin: String
        var identity: Int

        init(_ draftID: String, owner: WorkspaceOwner, origin: String, identity: Int) {
            self.draftID = draftID
            userID = owner.userID
            orgID = owner.orgID
            self.origin = origin
            self.identity = identity
        }

        var owner: WorkspaceOwner { WorkspaceOwner(userID: userID, orgID: orgID) }
    }

    /// Why a retry pass stopped before it wrote everything held.
    enum PassStop: Equatable {
        /// The workspace's reseller paused it; nothing more is written and the edits stay held.
        case partnerPaused(String)
        /// The server could not be reached; the rest waits for the next pass.
        case offline
        /// The sign-in, workspace or server moved, or the member lost the right to write.
        case scopeChanged
    }

    private(set) var entries: [Key: ComposeDraftPayload] = [:]
    /// Sent drafts whose server copy failed to delete: hidden so they can't be sent twice, deleted again on the next Drafts load.
    private(set) var sent: Set<Key> = []
    /// Drafts a write is on the wire for; a window taking one back waits for it to land first.
    @ObservationIgnored private var writing: Set<Key> = []
    /// The one retry pass running, so two Drafts loads never write the same edits twice at once.
    @ObservationIgnored private var pass: Task<PassStop?, Never>?
    @ObservationIgnored private var passScope: Key?

    func hold(_ key: Key, payload: ComposeDraftPayload) {
        guard !sent.contains(key) else { return }
        entries[key] = payload
    }

    func markSent(_ key: Key) {
        entries[key] = nil
        sent.insert(key)
    }

    /// A window reopening the draft under the same sign-in takes over its held edit; true when there was one.
    func take(_ key: Key) -> Bool {
        entries.removeValue(forKey: key) != nil
    }

    /// Waits until no held write for `key` is on the wire, so the caller's newer write lands after it.
    func settle(_ key: Key) async {
        while writing.contains(key), let pass {
            _ = await pass.value
        }
    }

    /// Clears the entry only if it still holds what was saved, so a late answer never drops newer edits.
    func release(_ key: Key, payload: ComposeDraftPayload) {
        if entries[key] == payload { entries[key] = nil }
    }

    func drop(_ key: Key) { entries[key] = nil }

    /// Drops every held copy of one draft in one workspace on one server, after it was deleted there.
    func drop(_ draftID: String, owner: WorkspaceOwner, origin: String) {
        for key in entries.keys where key.draftID == draftID && key.owner == owner && key.origin == origin {
            entries[key] = nil
        }
        sent = sent.filter { !($0.draftID == draftID && $0.owner == owner && $0.origin == origin) }
    }

    /// Everything held, at sign-out.
    func clear() {
        entries = [:]
        sent = []
    }

    /// Sent drafts whose saved copy is still on the server, for this sign-in and workspace.
    func sentIDs(for owner: WorkspaceOwner?, origin: String, identity: Int) -> Set<String> {
        guard let owner else { return [] }
        return Set(sent.filter { $0.owner == owner && $0.origin == origin && $0.identity == identity }.map(\.draftID))
    }

    func pending(for owner: WorkspaceOwner?, origin: String, identity: Int) -> [String: ComposeDraftPayload] {
        guard let owner else { return [:] }
        var out: [String: ComposeDraftPayload] = [:]
        for (key, payload) in entries where key.owner == owner && key.origin == origin && key.identity == identity {
            out[key.draftID] = payload
        }
        return out
    }

    /// Discards one draft: held copy first so no retry revives it, then the server copy (404 is fine); false keeps the held copy.
    func discard(_ api: APIClient, draftID: String, owner: WorkspaceOwner, origin: String, identity: Int,
                 gate: ComposeDraftOutbox.Gate) async throws {
        let key = Key(draftID, owner: owner, origin: origin, identity: identity)
        let held = entries.removeValue(forKey: key)
        await settle(key)
        do {
            guard await gate() else { throw ComposeError.paused }
            struct DeleteResponse: Codable, Sendable { var deleted: Bool? }
            let _: DeleteResponse = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) { try await api.delete("unibox/drafts/\(draftID)") }
            }
        } catch let APIError.server(status, _) where status == 404 {
            // Nothing on the server under this id: the held copy was all there was.
        } catch {
            // Not discarded: the edits come back unless a window already holds newer ones.
            if let held, entries[key] == nil, !sent.contains(key) { entries[key] = held }
            throw error
        }
        drop(draftID, owner: owner, origin: origin)
    }

    /// Writes held edits under their own sign-in, asking `gate` before each; failures stay held, a running pass is joined, ended sign-ins dropped.
    @discardableResult
    func retry(_ api: APIClient, owner: WorkspaceOwner, identity: Int,
               gate: @escaping ComposeDraftOutbox.Gate) async -> PassStop? {
        let scope = Key("", owner: owner, origin: APIClient.originKey(), identity: identity)
        // One pass at a time: the same scope joins it, another waits for it to end and runs its own.
        while let running = pass {
            let stop = await running.value
            if passScope == scope { return stop }
            if pass == running { pass = nil }
        }
        let task = Task { [self] in await runPass(api, owner: owner, identity: identity, gate: gate) }
        pass = task
        passScope = scope
        let stop = await task.value
        if pass == task {
            pass = nil
            passScope = nil
        }
        return stop
    }

    private func runPass(_ api: APIClient, owner: WorkspaceOwner, identity: Int,
                         gate: ComposeDraftOutbox.Gate) async -> PassStop? {
        let origin = APIClient.originKey()
        guard await gate(), !Task.isCancelled else { return .scopeChanged }
        for key in entries.keys where key.identity != identity { entries[key] = nil }
        sent = sent.filter { $0.identity == identity }
        struct DeleteResponse: Codable, Sendable { var deleted: Bool? }
        struct UpsertResponse: Codable, Sendable { var id: String? }

        for key in sent where key.owner == owner && key.origin == origin && key.identity == identity {
            guard await gate(), !Task.isCancelled, origin == APIClient.originKey() else { return .scopeChanged }
            guard sent.contains(key) else { continue }
            let id = key.draftID
            do {
                writing.insert(key)
                defer { writing.remove(key) }
                let _: DeleteResponse = try await WorkspaceContext.$identity.withValue(identity) {
                    try await WorkspaceContext.$owner.withValue(owner) { try await api.delete("unibox/drafts/\(id)") }
                }
                sent.remove(key)
            } catch let APIError.server(status, _) where status == 404 {
                sent.remove(key)
            } catch {
                if let stop = Self.stop(for: error) { return stop }
            }
        }

        let keys = entries.keys.filter { $0.owner == owner && $0.origin == origin && $0.identity == identity }
        for key in keys {
            guard await gate(), !Task.isCancelled, origin == APIClient.originKey() else { return .scopeChanged }
            // Read now, not when the pass started: an open window may have taken it back or held newer text.
            guard let payload = entries[key], !sent.contains(key) else { continue }
            let id = key.draftID
            do {
                writing.insert(key)
                defer { writing.remove(key) }
                try await WorkspaceContext.$identity.withValue(identity) {
                    try await WorkspaceContext.$owner.withValue(owner) {
                        if payload.isEmpty {
                            do {
                                let _: DeleteResponse = try await api.delete("unibox/drafts/\(id)")
                            } catch let APIError.server(status, _) where status == 404 {
                                // An emptied draft the server never had is already where it should be.
                            }
                        } else {
                            let _: UpsertResponse = try await api.put("unibox/drafts/\(id)", body: payload)
                        }
                    }
                }
                release(key, payload: payload)
            } catch {
                if let stop = Self.stop(for: error) { return stop }
            }
        }
        return nil
    }

    /// Errors that end the whole pass: a partner pause, a lost connection, or a scope that moved.
    private static func stop(for error: Error) -> PassStop? {
        if let code = (error as? APIError)?.code, code == "organization_suspended" || code == "organization_cancelled" {
            return .partnerPaused(code)
        }
        switch error {
        case APIError.network, is URLError: return .offline
        case is RequestScopeError, is CancellationError, APIError.unauthorized: return .scopeChanged
        default: return nil
        }
    }
}

// MARK: - Drafts list

/// Backs the Drafts screen: the member's autosaved compose drafts, newest
/// first (`GET /v1/unibox/drafts`, capped at 100 server-side), with edits held on
/// this device for the same sign-in laid over them.
@MainActor
@Observable
final class ComposeDraftsStore {
    /// What the server last listed for this scope; held edits are merged in `drafts`.
    private var serverDrafts: [ComposeDraft] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    /// The list could not be read again; what shows is the last read plus edits held here.
    private(set) var staleNotice: String?
    /// Held edits are shown only while the server has not refused this member the list.
    private var showsHeld = false
    /// The workspace `drafts` belong to; another workspace's list is never shown.
    private(set) var owner: WorkspaceOwner?
    /// The sign-in and server the list was read under; a later sign-in reads its own.
    private(set) var identity: Int?
    private(set) var origin: String?
    private var generation = 0
    /// Drafts with a discard in flight, so a second swipe sends nothing twice.
    private(set) var deleting: Set<String> = []

    /// The list as shown: the server's, with this sign-in's held edits replacing or adding to it.
    var drafts: [ComposeDraft] {
        guard let owner, let identity, let origin else { return [] }
        return merge(serverDrafts, owner: owner, origin: origin, identity: identity, held: showsHeld)
    }

    /// Clears everything read for an earlier scope, and the held edits with it on a refusal.
    func reset(keepingScope: Bool = false) {
        generation += 1
        serverDrafts = []
        showsHeld = false
        hasLoaded = false
        isLoading = false
        errorMessage = nil
        staleNotice = nil
        if !keepingScope {
            owner = nil
            identity = nil
            origin = nil
        }
    }

    /// `writable` false (a paused workspace) leaves held edits unwritten; `gate` runs before each held write, `onPartnerPause` hears a confirmed pause.
    func load(_ api: APIClient, owner: WorkspaceOwner?, writable: Bool,
              gate: @escaping ComposeDraftOutbox.Gate,
              onPartnerPause: @MainActor (String) -> Void) async {
        generation += 1
        let gen = generation
        let identity = await api.identity
        let origin = APIClient.originKey()
        guard gen == generation else { return }
        if owner != self.owner || identity != self.identity || origin != self.origin {
            reset()
            self.owner = owner
            self.identity = identity
            self.origin = origin
        }
        guard let owner else { return }
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        if writable, case let .partnerPaused(code)? = await ComposeDraftOutbox.shared.retry(api, owner: owner, identity: identity, gate: gate) {
            // Edits stay held; the list is still read, and nothing more is written until writes return.
            onPartnerPause(code)
        }
        guard gen == generation else { return }
        do {
            let page: ComposeDraftsPage = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) {
                    try await api.get("unibox/drafts")
                }
            }
            guard gen == generation else { return }
            withAnimation(.snappy) {
                serverDrafts = page.data ?? []
                showsHeld = true
            }
            errorMessage = nil
            staleNotice = nil
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            if Self.isTransient(error) {
                // Offline or the server faltered: the last read and this device's held edits stay reachable.
                showsHeld = true
                hasLoaded = true
                staleNotice = "Couldn't refresh drafts. \(error.localizedDescription)"
                errorMessage = nil
            } else {
                // Refused, or the scope moved: nothing held for this member shows.
                withAnimation(.snappy) { serverDrafts = [] }
                showsHeld = false
                hasLoaded = false
                staleNotice = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        switch error {
        case APIError.network, APIError.rateLimited, APIError.decoding, is URLError: return true
        case let APIError.server(status, _): return status >= 500
        default: return false
        }
    }

    /// Edits still held in the outbox for this sign-in replace the server copy, so the newest text opens.
    private func merge(_ server: [ComposeDraft], owner: WorkspaceOwner, origin: String, identity: Int, held showHeld: Bool) -> [ComposeDraft] {
        let sentIDs = ComposeDraftOutbox.shared.sentIDs(for: owner, origin: origin, identity: identity)
        // A draft that already went out is never offered to send again.
        let server = server.filter { !sentIDs.contains($0.id) }
        let held = showHeld ? ComposeDraftOutbox.shared.pending(for: owner, origin: origin, identity: identity) : [:]
        guard !held.isEmpty else { return server }
        // A held empty payload is a delete that has not reached the server yet.
        var out = server.filter { held[$0.id]?.isEmpty != true }.map { draft -> ComposeDraft in
            guard let payload = held[draft.id] else { return draft }
            return payload.draft(id: draft.id, createdAt: draft.createdAt, updatedAt: draft.updatedAt)
        }
        let listed = Set(server.map(\.id))
        for (id, payload) in held.sorted(by: { $0.key < $1.key }) where !payload.isEmpty && !listed.contains(id) {
            out.insert(payload.draft(id: id, createdAt: nil, updatedAt: nil), at: 0)
        }
        return out
    }

    /// Discards a draft for good, held-only ones included; `gate` is the live write check.
    func delete(_ api: APIClient, id: String, gate: @escaping ComposeDraftOutbox.Gate,
                onPartnerPause: @MainActor (String) -> Void) async {
        guard let owner, let identity, let origin, !deleting.contains(id) else { return }
        deleting.insert(id)
        defer { deleting.remove(id) }
        do {
            try await ComposeDraftOutbox.shared.discard(api, draftID: id, owner: owner, origin: origin, identity: identity, gate: gate)
            guard owner == self.owner, identity == self.identity else { return }
            withAnimation(.snappy) { serverDrafts.removeAll { $0.id == id } }
        } catch {
            guard owner == self.owner, identity == self.identity else { return }
            if let code = (error as? APIError)?.code, code == "organization_suspended" || code == "organization_cancelled" {
                onPartnerPause(code)
            }
            deleteError = error.localizedDescription
        }
    }

    var deleteError: String?
}
