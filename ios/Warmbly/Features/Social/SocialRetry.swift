import Foundation
import Observation

/// One keyed social write: encoded once and retried with the same bytes and key; while it may have gone through, nothing else is sent until checked or restarted.
@MainActor @Observable
final class SocialRetry {
    /// What the write is called in messages ("reply", "import").
    let noun: String
    /// Where the member can see whether it went through ("the conversation").
    let place: String
    /// Nil without an open workspace: such a record refuses to send.
    let kept: KeptAttempt?
    /// The last attempt in words, for the banner while it may have gone through.
    private(set) var summary = ""
    /// The server's error code from the last failed attempt, for refusals a caller explains itself.
    private(set) var lastCode: String?

    init(_ noun: String, place: String, owner: WorkspaceOwner? = nil) {
        self.noun = noun
        self.place = place
        kept = owner.map { KeptAttempt(owner: $0) }
    }

    /// Kept for the app's run, so leaving a screen can't forget an attempt that may have gone through.
    private static var registry: [String: SocialRetry] = [:]

    /// The attempt for `key` in this member's workspace. Without one open, a throwaway that refuses to send.
    static func shared(_ key: String, noun: String, place: String, owner: WorkspaceOwner?) -> SocialRetry {
        guard let owner else { return SocialRetry(noun, place: place) }
        let id = "\(APIClient.originKey())|\(owner.userID)|\(owner.orgID)|\(key)"
        if let existing = registry[id] { return existing }
        let made = SocialRetry(noun, place: place, owner: owner)
        registry[id] = made
        return made
    }

    /// Sign-out: every kept attempt, its bytes and summary are forgotten, including ones a screen or a send still holds.
    static func clearAll() {
        for retry in registry.values {
            retry.kept?.retire()
            retry.summary = ""
            retry.lastCode = nil
        }
        registry = [:]
    }

    var running: Bool { kept?.sending ?? false }
    var mayHaveRun: Bool { kept?.mayHaveRun ?? false }
    /// The key a replay or a reviewed start-over names.
    var pendingKey: String? { kept?.pendingKey }

    /// Shown while the last attempt may have gone through; nil when it can't have.
    var banner: String? {
        guard let kept, kept.mayHaveRun else { return nil }
        let what = summary.isEmpty ? "The last \(noun)" : summary
        if kept.unknown {
            return "\(what) may already have gone through, and Warmbly can no longer ask the server. Check \(place) before trying again."
        }
        if kept.lastOutcome == .processing {
            return "\(what) is still being processed. Try again without changes in a moment to see how it ended."
        }
        return "\(what) may already have gone through. Trying again without changes asks for that answer under its original key while the server still remembers it."
    }

    /// Sending these bytes now would ask for the earlier attempt's answer rather than start anything new.
    func replays(_ path: String, body: Data) -> Bool { kept?.replays(path, body: body) ?? false }

    /// Sending these bytes now would be a new write while an earlier one may have gone through.
    func blocks(_ path: String, body: Data) -> Bool { kept?.needsStartOver(path, body: body) ?? false }

    /// The tap a control drawn now stands for. A start-over is sent only behind a confirmation that says so.
    func dispatch(_ path: String, body: Data) -> KeptAttempt.Dispatch? { kept?.dispatch(path, body: body) }

    /// The member checked the attempt with `key`; false when it was settled, replaced or is running meanwhile.
    @discardableResult
    func startOver(key: String) -> Bool {
        guard let kept, kept.reconcile(key) else { return false }
        summary = ""
        return true
    }

    /// POSTs exactly the tapped request with its key; `reauth_required` is rethrown so re-auth reruns this tap under the same key.
    func post(_ api: APIClient, _ tap: KeptAttempt.Dispatch, summary: String, accept: (WorkspaceValue) -> Bool,
              preflight: @MainActor () async throws -> Void = {}) async throws -> WorkspaceValue {
        guard let kept else { throw WorkspaceIssue("Warmbly couldn't confirm which workspace is open, so nothing was sent.") }
        lastCode = nil
        // The summary describes the attempt that went out under this tap's key, never an older one.
        defer { if let key = tap.key, kept.pendingKey == key { self.summary = summary } }
        do {
            return try await kept.send(api, tap, accept: accept, preflight: preflight)
        } catch let refusal as KeptAttempt.Refusal {
            switch refusal {
            case .busy:
                throw WorkspaceIssue("The last \(noun) is still running.")
            case .stale:
                throw WorkspaceIssue("This \(noun) changed on another screen since you chose it, so nothing was sent. Review it again.")
            case .earlierMayHaveRun:
                let why = kept.identityLost ? "under an earlier sign-in" : "and this one is different"
                throw WorkspaceIssue("An earlier \(noun) may already have gone through \(why), so nothing was sent. Check \(place), or choose to start a new one.")
            }
        } catch let open as KeptAttempt.Uncertain {
            lastCode = (open.underlying as? APIError)?.code
            throw WorkspaceIssue(message(open))
        } catch let scope as RequestScopeError {
            throw scope
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastCode = (error as? APIError)?.code
            if lastCode == "reauth_required" { throw error }
            throw WorkspaceIssue(error.localizedDescription)
        }
    }

    private func message(_ open: KeptAttempt.Uncertain) -> String {
        if open.refused {
            return open.underlying.localizedDescription + " An earlier attempt may still have gone through; check \(place) first."
        }
        switch open.outcome {
        case .retrySafe:
            return "Warmbly didn't hear back, so this \(noun) may already have gone through. Trying again without changes asks for that answer under its original key while the server still remembers it."
        case .processing:
            return "The server is still working on this \(noun). Wait a moment, then try again without changes to see how it ended."
        case .unknown, .notSent:
            if let scope = open.underlying as? RequestScopeError { return scope.localizedDescription }
            if case APIError.decoding = open.underlying {
                return "The server may have accepted this \(noun), but its answer was empty or couldn't be read. Check \(place) before trying again."
            }
            return "Warmbly can't tell whether this \(noun) went through. Check \(place) before trying again."
        }
    }
}

extension String {
    /// Characters as the server counts them (`utf8.RuneCountInString`): Unicode scalars, not grapheme clusters.
    var socialLength: Int { unicodeScalars.count }
}
