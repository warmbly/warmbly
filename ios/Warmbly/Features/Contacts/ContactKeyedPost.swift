import SwiftUI

// One keyed contact POST; the server keys on caller, path and exact bytes (IdempotencyMiddleware).

/// Same bytes and Idempotency-Key per attempt, bound to the confirmed context and valid only while the server holds the key.
struct ContactKeyedPost: Equatable {
    let path: String
    let body: Data
    let key: String
    let owner: WorkspaceOwner
    let origin: String
    let access: String
    /// The API sign-in it was confirmed under; a newer one is refused.
    let identity: Int?
    /// When the key was first used; past `SendAttempt.keyLifetime` it proves nothing.
    let issuedAt: Date

    static func encoded(_ value: some Encodable) -> Data? { try? SendAttempt.encode(value) }

    @MainActor static func make(_ path: String, _ value: some Encodable, owner: WorkspaceOwner, access: String, identity: Int?) throws -> Self {
        guard let body = encoded(value) else { throw WorkspaceIssue("This request couldn't be prepared. Nothing was sent.") }
        return Self(path: path, body: body, key: UUID().uuidString, owner: owner, origin: APIClient.originKey(),
                    access: access, identity: identity, issuedAt: Date())
    }

    /// A new request for the member and workspace on screen now.
    @MainActor static func make(_ path: String, _ value: some Encodable, session: SessionStore, identity: Int?) throws -> Self {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization else { throw RequestScopeError.workspaceUnconfirmed }
        return try make(path, value, owner: owner, access: session.shellIdentity, identity: identity)
    }

    /// `pending` again when it is this same request; never a silent replacement for an uncertain or expired one.
    @MainActor static func reuse(_ pending: Self?, _ path: String, _ value: some Encodable,
                                 owner: WorkspaceOwner, access: String, identity: Int?) throws -> Self {
        guard let pending else { return try make(path, value, owner: owner, access: access, identity: identity) }
        guard pending.path == path, encoded(value) == pending.body, pending.owner == owner, pending.access == access,
              pending.identity == identity, pending.origin == APIClient.originKey() else { throw ContactKeyedError.changed }
        guard pending.fresh else { throw ContactKeyedError.expired }
        return pending
    }

    @MainActor static func reuse(_ pending: Self?, _ path: String, _ value: some Encodable,
                                 grant: ContactSelectionGrant, identity: Int?) throws -> Self {
        try reuse(pending, path, value, owner: grant.target.owner, access: grant.access, identity: identity)
    }

    func matches(_ path: String, _ value: some Encodable) -> Bool {
        path == self.path && Self.encoded(value) == body
    }

    /// Within the window the server still answers for this key.
    var fresh: Bool {
        let age = Date().timeIntervalSince(issuedAt)
        return age >= 0 && age < SendAttempt.keyLifetime
    }

    /// Refuses before sending when anything it was confirmed under changed.
    @MainActor func check(_ session: SessionStore) throws {
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        guard session.workspaceOwner == owner else {
            throw owner.userID == session.user?.id ? RequestScopeError.workspaceChanged : RequestScopeError.signedOut
        }
        guard session.shellIdentity == access, !session.isSwitchingOrganization else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
    }

    /// Anything refused here, before the request leaves, is thrown as `ContactKeyedStop`.
    @MainActor func send<T: Decodable & Sendable>(_ session: SessionStore, timeout: TimeInterval? = nil) async throws -> T {
        guard fresh else { throw ContactKeyedStop(ContactKeyedError.expired) }
        do { try check(session) } catch { throw ContactKeyedStop(error) }
        let api = session.api
        if let identity, await api.identity != identity { throw ContactKeyedStop(RequestScopeError.signedOut) }
        do { try check(session) } catch { throw ContactKeyedStop(error) }
        let bound = owner, signIn = identity, server = origin, target = path, bytes = body, idempotency = key
        return try await WorkspaceContext.$owner.withValue(bound) {
            try await WorkspaceContext.$identity.withValue(signIn) {
                try await WorkspaceContext.$origin.withValue(server) {
                    try await api.request(.post, target, bodyData: bytes, idempotencyKey: idempotency, timeout: timeout) as T
                }
            }
        }
    }

    /// How a failed attempt ended. `lostText` explains what to check when no answer arrived.
    static func classify(_ error: Error, lostText: String) -> ContactKeyedFailure {
        if let stop = error as? ContactKeyedStop { return .moved(stop.message) }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .lost(lostText) }
        if let scope = error as? RequestScopeError {
            switch scope {
            case .workspaceSwitching, .workspaceUnconfirmed, .workspaceUnavailable, .busy:
                return .moved(scope.localizedDescription)
            case .signedOut, .serverChanged, .workspaceChanged:
                // Also raised when the answer arrives after a switch, so it may have applied.
                return .unknown("The sign-in, workspace or server changed while this was in flight, so it may already have applied. Go back to where it was sent and check before doing it again.")
            }
        }
        if let issue = error as? WorkspaceIssue { return .refused(issue.message) }
        guard let api = error as? APIError else { return .lost(lostText) }
        switch api {
        case .notConfigured:
            return .moved(api.localizedDescription)
        case .network:
            return .lost(lostText)
        case .decoding:
            return .unknown(unreadable)
        case .unauthorized, .rateLimited:
            return .refused("\(api.localizedDescription) Nothing was done.")
        case let .server(status, payload):
            if api.code == "idempotency_outcome_unknown" {
                return .unknown("Warmbly can't say whether this applied. Check before doing it again; sending it again won't tell.")
            }
            if status == 409, let message = payload?.message {
                if message.contains("still processing") {
                    return .lost("Warmbly is still working on this. Wait a moment, then send the same request again to see how it ended.")
                }
                if message.contains("Idempotency-Key") {
                    return .unknown("Warmbly holds a different request under this attempt, so it can't say what happened. Check before doing it again.")
                }
            }
            if status == 408 || status == 499 { return .lost(lostText) }
            if status >= 500 {
                return .unknown("Warmbly hit an error (\(status)) and may already have applied this. Check before doing it again.")
            }
            if status == 403 { return .refused("Your role no longer allows this. Nothing was done. (\(api.localizedDescription))") }
            return .refused(api.localizedDescription)
        }
    }

    /// Whether a refusal is Warmbly's answer about this key, rather than one made before the key was read.
    static func answersForKey(_ error: Error) -> Bool {
        if error is WorkspaceIssue { return true }
        guard case let APIError.server(status, _) = error else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    static let earlier = "An earlier attempt may still have applied."
    static let unreadable = "Warmbly answered in a way this app can't read, so it may already have applied. Check before doing it again."
}

/// Raised before a keyed request left the device, so nothing reached Warmbly.
struct ContactKeyedStop: LocalizedError {
    let message: String
    init(_ error: Error) { message = error.localizedDescription }
    var errorDescription: String? { message }
}

enum ContactKeyedError: LocalizedError, Equatable {
    /// Different bytes, path or scope while an earlier attempt may have applied.
    case changed
    /// The earlier attempt is older than the server keeps its answer.
    case expired

    var errorDescription: String? {
        switch self {
        case .changed:
            "An earlier attempt may already have applied, so this changed request wasn't sent. Check, then start a new request on purpose."
        case .expired:
            "An earlier attempt was too long ago for Warmbly to answer for it, so nothing was sent. Check, then start a new request on purpose."
        }
    }
}

/// How a keyed attempt ended, so an unknown outcome is never shown as done, nothing or refused.
enum ContactKeyedFailure: Equatable {
    /// Stopped on this device before it was sent.
    case moved(String)
    /// Warmbly answered and refused; nothing was done.
    case refused(String)
    /// No answer; it may have applied. The same request with its key asks Warmbly for the first answer.
    case lost(String)
    /// It may have applied and sending it again can't tell; check before anything new.
    case unknown(String)

    var message: String {
        switch self {
        case let .moved(text), let .refused(text), let .lost(text), let .unknown(text): text
        }
    }

    var resendable: Bool { if case .lost = self { return true }; return false }
    var uncertain: Bool {
        switch self {
        case .lost, .unknown: true
        case .moved, .refused: false
        }
    }

    func with(_ text: String) -> Self {
        switch self {
        case .moved: .moved(text)
        case .refused: .refused(text)
        case .lost: .lost(text)
        case .unknown: .unknown(text)
        }
    }
}

/// Shared send bookkeeping: the request whose outcome is uncertain, and how the last attempt ended.
@MainActor @Observable
final class ContactKeyedSendState {
    /// The request last sent; while its outcome is uncertain, nothing else replaces it without `forget()`.
    private(set) var pending: ContactKeyedPost?
    private(set) var failure: ContactKeyedFailure?
    /// The API sign-in the screen opened under.
    var identity: Int?
    /// Bumped per attempt so a late reply from a replaced one changes nothing.
    private(set) var attempt = 0
    private var retrying = false

    func capture(_ api: APIClient) async {
        if identity == nil { identity = await api.identity }
    }

    /// An earlier attempt may have applied; a new request needs a check or `forget()`.
    var uncertain: Bool { pending != nil && failure?.uncertain == true }
    /// That attempt is too old for its key to be resent.
    var expired: Bool { uncertain && pending?.fresh == false }

    /// The request to send: the uncertain one again when unchanged, a new one when nothing is uncertain, else nil.
    func prepare(_ path: String, _ value: some Encodable, owner: WorkspaceOwner, access: String) -> ContactKeyedPost? {
        if !uncertain { pending = nil }
        do {
            return try ContactKeyedPost.reuse(pending, path, value, owner: owner, access: access, identity: identity)
        } catch {
            block(error.localizedDescription)
            return nil
        }
    }

    func prepare(_ path: String, _ value: some Encodable, grant: ContactSelectionGrant) -> ContactKeyedPost? {
        prepare(path, value, owner: grant.target.owner, access: grant.access)
    }

    func begin(_ post: ContactKeyedPost) -> Int {
        retrying = uncertain && pending == post
        pending = post
        if !uncertain { failure = nil }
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

    /// Refused before this attempt left; it changes nothing about an earlier one.
    func stopped(_ text: String, attempt: Int) {
        guard attempt == self.attempt else { return }
        block(text)
    }

    /// Records a failure; true when it may have applied.
    @discardableResult
    func fail(_ error: Error, lostText: String, attempt: Int) -> Bool {
        guard attempt == self.attempt else { return false }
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

    /// A 2xx whose body can't be read as this action's answer: it may have applied.
    func unreadable(_ attempt: Int, _ text: String = ContactKeyedPost.unreadable) {
        guard attempt == self.attempt else { return }
        failure = .unknown(text)
    }

    func succeeded(_ attempt: Int) -> Bool {
        guard attempt == self.attempt else { return false }
        pending = nil
        failure = nil
        retrying = false
        return true
    }

    /// The member chose, after a separate confirmation, a new request although an earlier one may have applied.
    func forget() {
        pending = nil
        failure = nil
        retrying = false
    }

    /// Drops a settled message; an uncertain one stays until checked or forgotten.
    func clearSettled() {
        guard !uncertain else { return }
        pending = nil
        failure = nil
    }
}

/// The explicit way past an uncertain attempt: check first, then a separately confirmed new request.
struct ContactKeyedUncertainActions: View {
    let send: ContactKeyedSendState
    let busy: Bool
    /// What the member checks, e.g. "these contacts" or "the segment".
    let what: String
    let resend: () -> Void
    let startNew: () -> Void

    @State private var confirmNew = false

    var body: some View {
        if let failure = send.failure, send.uncertain {
            if failure.resendable, !send.expired {
                Button("Send the same request again", systemImage: "arrow.clockwise", action: resend)
                    .frame(minHeight: 44)
                    .disabled(busy)
            }
            Button("Start a new request…", systemImage: "plus.circle") { confirmNew = true }
                .frame(minHeight: 44)
                .disabled(busy)
                .confirmationDialog("Start a new request?", isPresented: $confirmNew, titleVisibility: .visible) {
                    Button("Start a new request", role: .destructive, action: startNew)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The earlier request may already have applied. Check \(what) first; a new request runs again and is reviewed again.")
                }
        }
    }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// A whole, non-negative JSON number at `key`; nil when absent or any other shape, never zero by default.
    func keyedCount(_ key: String) -> Int? {
        guard case let .number(value)? = self[key], value >= 0 else { return nil }
        return Int(value.description)
    }

    /// A JSON boolean at `key`; nil when absent or any other shape.
    func keyedFlag(_ key: String) -> Bool? {
        if case let .bool(value)? = self[key] { return value }
        return nil
    }
}

/// What POST /segments/:id/members answered (`{"updated": n}`), in words; nil when the body isn't that answer.
enum ContactSegmentWriteOutcome {
    static func text(_ record: WorkspaceDocument, mode: String, segment: String, chosen: Int, explicit: Bool) -> String? {
        guard let n = record.keyedCount("updated") else { return nil }
        let people = "\(n.formatted()) contact\(n == 1 ? "" : "s")"
        var line: String
        switch mode {
        case "include": line = "Included \(people) in \(segment)."
        case "exclude": line = "Excluded \(people) from \(segment)."
        default: line = "Set \(people) in \(segment) back to its rules."
        }
        if explicit, n < chosen {
            line += " Warmbly changed \(n.formatted()) of the \(chosen.formatted()) chosen; the others may already have been set that way or may no longer be in this workspace."
        }
        return line
    }
}
