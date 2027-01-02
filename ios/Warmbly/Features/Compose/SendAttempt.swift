import Foundation
import Observation

/// One email's `Idempotency-Key` and exact body bytes (kept 24 hours server-side); a changed request after an uncertain send asks first.
struct SendAttempt {
    /// How the last attempt ended, as far as the client can tell.
    enum Outcome: Equatable {
        /// Never left, or the server answered that it did nothing.
        case notSent
        /// No answer arrived. The same request again, with its key, gets the first attempt's answer.
        case retrySafe
        /// The server is still working on the first attempt.
        case processing
        /// The server cannot say whether it went out, or the key no longer proves anything.
        case unknown
    }

    /// The request as it is sent: path, exact body bytes and key.
    struct Prepared: Sendable, Equatable {
        let path: String
        let body: Data
        let key: String
    }

    /// The server forgets a key after 24 hours; past this the same key no longer protects a retry.
    static let keyLifetime: TimeInterval = 20 * 3600

    private var prepared: Prepared?
    private var issuedAt: Date?
    private(set) var lastOutcome: Outcome?

    /// Deterministic bytes: sorted keys, ISO-8601 dates, so one request always encodes to itself.
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    /// Whether a key first sent at `first` still protects a retry; a clock that moved back proves nothing either.
    static func keyIsLive(since first: Date, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(first)
        return age >= 0 && age < keyLifetime
    }

    private var keyExpired: Bool {
        guard let issuedAt else { return false }
        return !Self.keyIsLive(since: issuedAt)
    }

    /// The last attempt may already have reached the recipient.
    var mayHaveSent: Bool {
        switch lastOutcome {
        case .retrySafe, .processing, .unknown: true
        case .notSent, nil: false
        }
    }

    /// Nothing can be learned by retrying: the server can't say, or the key has lapsed.
    var outcomeUnknown: Bool { lastOutcome == .unknown || (mayHaveSent && keyExpired) }

    /// Sending `body` to `path` now would be a new email while an earlier one may have gone out.
    func needsConfirmation(_ path: String, body: Data) -> Bool {
        guard mayHaveSent else { return false }
        if outcomeUnknown { return true }
        return prepared?.path != path || prepared?.body != body
    }

    /// The previous bytes and key while unchanged, else a new key; throws `needsConfirmation` rather than replace an uncertain key.
    mutating func prepare(_ path: String, body: Data) throws -> Prepared {
        if needsConfirmation(path, body: body) { throw SendAttemptError.needsConfirmation }
        if let prepared, prepared.path == path, prepared.body == body, !keyExpired { return prepared }
        let next = Prepared(path: path, body: body, key: UUID().uuidString)
        prepared = next
        issuedAt = Date()
        lastOutcome = nil
        return next
    }

    /// The member chose a new send although the last attempt may have gone out.
    mutating func startOver() {
        prepared = nil
        issuedAt = nil
        lastOutcome = nil
    }

    mutating func succeeded() { startOver() }

    /// Records a failure and its message; a refusal before the server acted on this key keeps an earlier uncertainty.
    mutating func failed(_ error: Error) -> (outcome: Outcome, message: String) {
        let outcome = Self.classify(error)
        switch outcome {
        case .notSent:
            if mayHaveSent, !Self.answersForKey(error) {
                let kept = lastOutcome ?? .unknown
                return (kept, error.localizedDescription + " " + Self.earlierAttempt)
            }
            if !Self.answersForKey(error) {
                // Refused before the key was looked at (sign-in, fresh auth, role, rate, this device): the retry keeps bytes and key.
                lastOutcome = .notSent
                return (.notSent, error.localizedDescription)
            }
            // A definite answer: the key is free, so the next send is a new request.
            prepared = nil
            issuedAt = nil
            lastOutcome = .notSent
        case .unknown:
            lastOutcome = .unknown
        case .retrySafe, .processing:
            if lastOutcome != .unknown { lastOutcome = outcome }
        }
        return (lastOutcome ?? outcome, Self.message(for: lastOutcome ?? outcome, error: error))
    }

    private static let earlierAttempt =
        "An earlier attempt may still have gone out; Send again without changes to check before writing anything new."

    /// Whether the error is the server's answer for this key, not a refusal before the key was looked at.
    private static func answersForKey(_ error: Error) -> Bool {
        guard case let APIError.server(status, _) = error else { return false }
        // Sign-in, role and rate refusals run before the key; they say nothing about the first attempt.
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    static func classify(_ error: Error) -> Outcome {
        switch error {
        case let scope as RequestScopeError:
            switch scope {
            case .workspaceSwitching, .workspaceUnconfirmed, .workspaceUnavailable, .busy:
                // Refused on this device before anything was sent.
                return .notSent
            case .signedOut, .serverChanged, .workspaceChanged:
                // Also raised when an answer arrives after the switch; the request may have gone out.
                return .unknown
            }
        case is SendAttemptError:
            return .notSent
        case is CancellationError:
            return .retrySafe
        case let api as APIError:
            switch api {
            case .notConfigured, .unauthorized, .rateLimited:
                return .notSent
            case .network:
                return .retrySafe
            case .decoding:
                // A success in a shape this build cannot read; callers treat it as sent.
                return .unknown
            case let .server(status, payload):
                if payload?.code == "idempotency_outcome_unknown" { return .unknown }
                if status == 409, let message = payload?.message {
                    if message.contains("still processing") { return .processing }
                    // The key already belongs to a different request, which may have gone out.
                    if message.contains("Idempotency-Key") { return .unknown }
                }
                // The server records a request the client hung up on as uncertain.
                if status == 499 { return .unknown }
                // A timeout may have reached the server; only the same key again can tell.
                if status == 408 { return .retrySafe }
                return status >= 500 ? .unknown : .notSent
            }
        default:
            return .retrySafe
        }
    }

    /// What to tell the member after a failed send.
    static func message(for outcome: Outcome, error: Error) -> String {
        switch outcome {
        case .notSent:
            return error.localizedDescription
        case .retrySafe:
            return "Warmbly didn't hear back, so this may already have gone out. Send again without changes to ask for that answer; editing it first starts a new email, and Warmbly asks before sending that."
        case .processing:
            return "The server is still working on this. Wait a moment, then Send again without changes to see how it ended."
        case .unknown:
            if let scope = error as? RequestScopeError { return scope.localizedDescription }
            return "Warmbly can't tell whether this went out. Check the conversation or Sent before sending it again."
        }
    }

    /// What a send banner says while the last attempt may have gone out; nil when it can't have.
    var status: String? {
        guard mayHaveSent else { return nil }
        if outcomeUnknown { return "This may already have been sent. Check Sent or the conversation before sending again." }
        return "This may already have gone out. Sending it again unchanged asks for the first attempt's answer."
    }
}

enum SendAttemptError: LocalizedError, Equatable {
    /// A new request while an earlier one may have gone out; the member has to choose it.
    case needsConfirmation

    var errorDescription: String? {
        "An earlier attempt may already have gone out, so nothing was sent. Confirm before sending a new one."
    }
}

/// One kept keyed request per operation and scope; taps carry a `Dispatch` rechecked around every await, and one send runs at a time.
@MainActor @Observable
final class KeptAttempt {
    /// What a rendered control or confirmation chose, fixed when it was drawn.
    enum Choice: Equatable {
        /// A new request while nothing could have gone out, at this revision.
        case fresh(revision: Int)
        /// The kept attempt with this key, unchanged.
        case replay(key: String)
        /// A new request after the member checked the kept attempt with this key.
        case startOver(key: String)
    }

    /// One tap: its choice and exact request, and the key it first went out under.
    @MainActor
    final class Dispatch {
        fileprivate(set) var choice: Choice
        let path: String
        let body: Data
        fileprivate(set) var key: String?
        /// The record it was drawn against; a record made after a sign-out is never it.
        fileprivate weak var record: KeptAttempt?

        fileprivate init(_ choice: Choice, path: String, body: Data) {
            self.choice = choice
            self.path = path
            self.body = body
        }

        var startsOver: Bool { if case .startOver = choice { true } else { false } }
        var replays: Bool { if case .replay = choice { true } else { false } }
    }

    /// Why a tap sent nothing.
    enum Refusal: LocalizedError, Equatable {
        /// Another send of this request is running.
        case busy
        /// The attempt changed, settled or expired since the tap was drawn.
        case stale
        /// An earlier attempt may have gone through; only a reviewed start-over may replace it.
        case earlierMayHaveRun

        var errorDescription: String? {
            switch self {
            case .busy: "The last attempt is still running. Wait for it to finish."
            case .stale: "This changed on another screen since you chose it, so nothing was sent. Review it again."
            case .earlierMayHaveRun: "An earlier attempt may already have gone through, so nothing was sent. Review it before starting a new one."
            }
        }
    }

    /// The attempt ended without a definite answer; `refused` when this tap was refused while an earlier one stays open.
    struct Uncertain: Error {
        let outcome: SendAttempt.Outcome
        let underlying: Error
        let refused: Bool
    }

    private struct Kept {
        let path: String
        let body: Data
        let key: String
        let identity: Int
        let started: Date
    }

    let owner: WorkspaceOwner
    let origin: String
    @ObservationIgnored private var attempt = SendAttempt()
    @ObservationIgnored private var kept: Kept?
    @ObservationIgnored private(set) var retired = false
    /// Bumped on every change, so views redraw and a tap drawn earlier can tell it was overtaken.
    private(set) var revision = 0
    private(set) var sending = false
    /// The kept attempt went out under an earlier sign-in, so its key can't be asked about now.
    private(set) var identityLost = false

    init(owner: WorkspaceOwner, origin: String = APIClient.originKey()) {
        self.owner = owner
        self.origin = origin
    }

    /// The last attempt may have gone through.
    var mayHaveRun: Bool {
        _ = revision
        return attempt.mayHaveSent && kept != nil
    }

    var lastOutcome: SendAttempt.Outcome? {
        _ = revision
        return attempt.lastOutcome
    }

    /// The key a replay or start-over of the kept attempt names.
    var pendingKey: String? { mayHaveRun ? kept?.key : nil }

    /// Nothing more can be learned by resending: the server can't say, the key lapsed or the sign-in changed.
    var unknown: Bool {
        guard mayHaveRun, let kept else { return false }
        return identityLost || attempt.outcomeUnknown || !SendAttempt.keyIsLive(since: kept.started)
    }

    /// Sending exactly this now asks for the kept attempt's answer under its key.
    func replays(_ path: String, body: Data) -> Bool {
        guard mayHaveRun, !unknown, let kept else { return false }
        return kept.path == path && kept.body == body
    }

    /// Sending this now would be a new request while the kept one may have gone through.
    func needsStartOver(_ path: String, body: Data) -> Bool { mayHaveRun && !replays(path, body: body) }

    /// The tap a control drawn now stands for. A start-over is only ever sent behind its own confirmation.
    func dispatch(_ path: String, body: Data) -> Dispatch {
        let made: Dispatch
        if replays(path, body: body), let key = pendingKey {
            made = Dispatch(.replay(key: key), path: path, body: body)
        } else if let key = pendingKey {
            made = Dispatch(.startOver(key: key), path: path, body: body)
        } else {
            made = Dispatch(.fresh(revision: revision), path: path, body: body)
        }
        made.record = self
        return made
    }

    /// The member checked the attempt with `key`; false when it was settled, replaced or is running meanwhile.
    @discardableResult
    func reconcile(_ key: String) -> Bool {
        guard !retired, !sending, attempt.mayHaveSent, kept?.key == key else { return false }
        attempt.startOver()
        kept = nil
        identityLost = false
        revision += 1
        return true
    }

    /// Sign-out: nothing kept here is sent or written again, including by a send still waiting for its answer.
    func retire() {
        retired = true
        attempt.startOver()
        kept = nil
        identityLost = false
        revision += 1
    }

    private func check(_ dispatch: Dispatch) throws {
        guard dispatch.record === self else { throw Refusal.stale }
        if let key = dispatch.key {
            // A fresh-sign-in rerun: only the bytes already prepared under that key.
            guard let kept, kept.key == key, kept.path == dispatch.path, kept.body == dispatch.body,
                  SendAttempt.keyIsLive(since: kept.started) else { throw Refusal.stale }
            return
        }
        switch dispatch.choice {
        case let .fresh(seen):
            guard seen == revision, !attempt.mayHaveSent else { throw Refusal.stale }
        case let .replay(wanted):
            guard let kept, kept.key == wanted, kept.path == dispatch.path, kept.body == dispatch.body,
                  attempt.mayHaveSent, !unknown else { throw Refusal.stale }
        case let .startOver(wanted):
            guard kept?.key == wanted, attempt.mayHaveSent else { throw Refusal.stale }
        }
    }

    private func checkScope() throws {
        guard !retired else { throw RequestScopeError.signedOut }
        guard WorkspaceContext.owner == owner, APIClient.originKey() == origin else { throw RequestScopeError.workspaceChanged }
    }

    /// Sends the dispatch's request with its key, rechecking after `preflight`; a success `accept` refuses leaves the outcome unknown.
    func send(_ api: APIClient, _ dispatch: Dispatch, accept: (WorkspaceValue) -> Bool = { _ in true },
              preflight: @MainActor () async throws -> Void = {}) async throws -> WorkspaceValue {
        try checkScope()
        guard !sending else { throw Refusal.busy }
        try check(dispatch)
        sending = true
        revision += 1
        defer {
            sending = false
            revision += 1
            // Nothing was prepared: the same tap stays valid for a rerun of this closure.
            if dispatch.key == nil, case .fresh = dispatch.choice, !retired { dispatch.choice = .fresh(revision: revision) }
        }
        let identity: Int
        if let bound = WorkspaceContext.identity { identity = bound } else { identity = await api.identity }
        try checkScope()
        if let kept, kept.identity != identity {
            if dispatch.key != nil { throw Refusal.stale }
            if attempt.mayHaveSent, !dispatch.startsOver {
                identityLost = true
                throw Refusal.earlierMayHaveRun
            }
        }
        try await preflight()
        try checkScope()
        // A start-over clears only the attempt it named, and only on the first dispatch.
        if dispatch.key == nil, case let .startOver(wanted) = dispatch.choice {
            guard kept?.key == wanted, attempt.mayHaveSent else { throw Refusal.stale }
            attempt.startOver()
            kept = nil
            identityLost = false
        } else if let kept, kept.identity != identity, !attempt.mayHaveSent {
            attempt.startOver()
            self.kept = nil
        }
        let prepared: SendAttempt.Prepared
        do {
            prepared = try attempt.prepare(dispatch.path, body: dispatch.body)
        } catch {
            throw Refusal.earlierMayHaveRun
        }
        let required: String?
        if let key = dispatch.key { required = key } else if case let .replay(key) = dispatch.choice { required = key } else { required = nil }
        if let required, prepared.key != required { throw Refusal.stale }
        if kept?.key != prepared.key {
            kept = Kept(path: prepared.path, body: prepared.body, key: prepared.key, identity: identity, started: Date())
        }
        dispatch.key = prepared.key
        revision += 1
        let value: WorkspaceValue
        do {
            value = try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
        } catch {
            // Signed out meanwhile: the cleared record takes nothing from this outcome.
            if retired { throw RequestScopeError.signedOut }
            let reauth = (error as? APIError)?.code == "reauth_required"
            let (outcome, _) = attempt.failed(Self.uncertain(error))
            // Only a fresh-sign-in rerun still needs the bytes of a request that can't have gone out.
            if !attempt.mayHaveSent, !reauth { kept = nil }
            if reauth || outcome == .notSent { throw error }
            throw Uncertain(outcome: outcome, underlying: error, refused: SendAttempt.classify(Self.uncertain(error)) == .notSent)
        }
        if retired { throw RequestScopeError.signedOut }
        guard accept(value) else {
            // A success without the record the endpoint promises proves nothing about what ran.
            let unreadable = APIError.decoding(WorkspaceIssue("The answer was empty or couldn't be read."))
            _ = attempt.failed(unreadable)
            throw Uncertain(outcome: .unknown, underlying: unreadable, refused: false)
        }
        attempt.succeeded()
        kept = nil
        identityLost = false
        return value
    }

    /// A 408 means the request may have reached the server, so it keeps its key like a timeout.
    private static func uncertain(_ error: Error) -> Error {
        if case let APIError.server(status, _) = error, status == 408 { return APIError.network(URLError(.timedOut)) }
        return error
    }
}

/// The kept attempts of one operation, one per member, workspace and server, so another's is never touched.
@MainActor
final class KeptAttempts {
    private var byScope: [String: KeptAttempt] = [:]

    private static func id(_ owner: WorkspaceOwner) -> String { "\(APIClient.originKey())|\(owner.userID)|\(owner.orgID)" }

    /// The attempt for `owner` on the current server, if one was ever made; reading never creates one.
    func peek(_ owner: WorkspaceOwner?) -> KeptAttempt? {
        guard let owner else { return nil }
        return byScope[Self.id(owner)]
    }

    func at(_ owner: WorkspaceOwner) -> KeptAttempt {
        let id = Self.id(owner)
        if let known = byScope[id], !known.retired { return known }
        let made = KeptAttempt(owner: owner)
        byScope[id] = made
        return made
    }

    func retireAll() {
        for kept in byScope.values { kept.retire() }
        byScope = [:]
    }
}
