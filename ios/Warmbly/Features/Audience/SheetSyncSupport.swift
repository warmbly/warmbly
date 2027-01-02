import SwiftUI

/// Sheets permissions: every lead-sync route needs Manage contacts on the whole workspace; connecting Google also needs Manage settings.
@MainActor
struct SheetSyncAccess {
    let session: SessionStore

    /// Lists sources and reads their settings and last results.
    var read: Bool { !session.restricted && session.can(.manageContacts) }
    /// Creates, edits, previews, syncs and removes sources. A paused workspace or a restricted member never writes.
    var write: Bool { !session.restricted && session.canAct(.manageContacts) }
    /// Starts or repairs the Google sign-in the sources read through.
    var authorize: Bool { write && session.canAct(.manageSettings) }
    /// Picks a campaign by name; without it a saved campaign stays as it is.
    var chooseCampaign: Bool { session.can(.viewCampaigns) }
}

/// The campaign a flow opened from, fixed for every source it creates and the only one it lists.
struct SheetSyncCampaign: Equatable, Hashable {
    let id: String
    let name: String
}

/// The workspace's Google account for sheets, as `GET lead-sync/google/connection` last answered.
struct SheetConnection: Equatable {
    let id: String
    let account: String
    let status: String

    init?(_ answer: WorkspaceDocument) {
        let connection = answer.object("connection")
        guard answer.flag("connected"), !connection.recordID.isEmpty else { return nil }
        id = connection.recordID
        account = connection.text("external_account_name", "Google account")
        status = connection.text("status")
    }

    var needsReconnect: Bool { ["reauth_required", "disconnected", "error"].contains(status) }
}

/// The sign-in sheets read through: reads the current connection and runs the Google approval in the system sheet.
@MainActor
enum SheetGoogleSignIn {
    static func current(_ api: APIClient) async throws -> SheetConnection? {
        let answer: WorkspaceValue = try await api.get("lead-sync/google/connection")
        return SheetConnection(answer.record)
    }

    /// Runs the approval (again for `reconnect`) and reads back the connection sheets will use; cancelling throws `CancellationError`.
    static func authorize(_ api: APIClient, reconnect: SheetConnection?) async throws -> (SheetConnection, note: String?) {
        let via = try await WorkspaceOAuth.prepareReturn()
        let start: WorkspaceValue
        do {
            if let reconnect {
                start = try await api.change(.post, "integrations/oauth/reauth/\(reconnect.id)", query: via.query)
            } else {
                start = try await api.change(.post, "integrations/oauth/start",
                                             ["provider": .string("google_sheets"), "label": .string("Google Sheets")], query: via.query)
            }
        } catch let failure as APIError {
            throw explain(failure)
        }
        let finished: WorkspaceDocument
        do {
            finished = try await IntegrationOAuth.connect(api, start: start, via: via)
        } catch WorkspaceOAuth.Failure.cancelled {
            throw CancellationError()
        } catch let failure as APIError {
            throw explain(failure)
        }
        guard let bound = try await current(api) else {
            throw WorkspaceIssue("Google approved the sign-in, but Warmbly doesn't list a connected Google account for sheets yet. Pull to refresh in a moment.")
        }
        var note: String?
        if !finished.recordID.isEmpty, finished.recordID != bound.id {
            note = "This workspace already had a Google account for sheets, so sources keep reading through \(bound.account)."
        } else if bound.needsReconnect {
            note = "\(bound.account) still needs reconnecting. Try again, or ask whoever runs this server to check its Google setup."
        }
        return (bound, note)
    }

    private static func explain(_ failure: APIError) -> Error {
        guard case let .server(status, _) = failure else { return failure }
        switch status {
        case 501:
            return WorkspaceIssue("Google sign-in isn't set up on this server. Whoever runs it needs to add Google OAuth credentials before sheets can connect.")
        case 403:
            return WorkspaceIssue("Connecting Google needs both Manage contacts and Manage settings. Ask a member who has them.")
        default:
            return failure
        }
    }
}

/// One reviewed write with fixed path, bytes and Idempotency-Key per context; a retry while the key lives gets the first result, after that nothing is resent.
struct SheetSendIntent: Equatable {
    let path: String
    let body: Data?
    let key: String
    let owner: WorkspaceOwner
    let identity: Int
    let origin: String
    let timeout: TimeInterval
    /// Set just before the first send; `SendAttempt.keyIsLive` decides whether the key still answers for it.
    let first: Date

    var live: Bool { SendAttempt.keyIsLive(since: first) }

    @MainActor
    static func make(_ path: String, fields: WorkspaceDocument?, session: SessionStore, timeout: TimeInterval) async throws -> Self {
        guard let owner = session.workspaceOwner else { throw RequestScopeError.workspaceUnconfirmed }
        let body = try fields.map { try SendAttempt.encode($0) }
        return Self(path: path, body: body, key: UUID().uuidString, owner: owner, identity: await session.api.identity,
                    origin: APIClient.originKey(), timeout: timeout, first: Date())
    }

    /// Checked right before every dispatch, a retry after a fresh sign-in included.
    @MainActor
    func send(_ session: SessionStore) async throws -> WorkspaceValue {
        guard live else { throw SheetRetryStop.keyLapsed }
        guard origin == APIClient.originKey() else { throw SheetRetryStop.scope(.serverChanged) }
        guard session.workspaceOwner == owner else {
            throw SheetRetryStop.scope(owner.userID == session.user?.id ? .workspaceChanged : .signedOut)
        }
        let api = session.api
        guard await api.identity == identity else { throw SheetRetryStop.scope(.signedOut) }
        return try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) {
                try await api.request(.post, path, bodyData: body, idempotencyKey: key, timeout: timeout) as WorkspaceValue
            }
        }
    }
}

/// Why a kept write was not sent from this device this time.
enum SheetRetryStop: Error, Equatable {
    /// Its key is past `SendAttempt.keyLifetime`, so the server can no longer answer for it.
    case keyLapsed
    /// The member, workspace, sign-in or server changed before it went out.
    case scope(RequestScopeError)
    /// An earlier attempt may have run, so a new request needs its own confirmation.
    case needsFreshStart
}

/// Where a kept write stands after an attempt, read through `SendAttempt.classify` and the server's key rules.
enum SheetRetry: Equatable {
    /// The server answered and did nothing; its key is free, so the next tap is a new request.
    case refused(String)
    /// Refused before the server looked at the key (sign-in, role, rate, a changed scope); nothing ran this time.
    case held(String)
    /// No answer arrived: the same request, unchanged, asks for the first attempt's result.
    case lost(String)
    /// The server is still working on the first attempt; asking again later reads how it ended.
    case processing(String)
    /// It may have run and asking again can't tell: check first, and only a separate confirmation starts anew.
    case unknown(String)

    var message: String {
        switch self {
        case let .refused(text), let .held(text), let .lost(text), let .processing(text), let .unknown(text): text
        }
    }

    /// Some attempt may already have run.
    var mayHaveRun: Bool {
        switch self {
        case .lost, .processing, .unknown: true
        case .refused, .held: false
        }
    }

    /// Sending the kept request again can return the first result.
    var asksAgain: Bool {
        switch self {
        case .lost, .processing: true
        case .refused, .held, .unknown: false
        }
    }

    static let lapsed = SheetRetry.unknown(
        "An earlier attempt was sent too long ago for Warmbly to ask how it ended, and it may have run. Check the sources and their last results before starting it again.")

    /// The reading after `error`; a refusal that came before the key was looked at keeps `earlier`'s uncertainty.
    static func after(_ error: Error, earlier: SheetRetry?) -> SheetRetry {
        if let stop = error as? SheetRetryStop {
            switch stop {
            case .keyLapsed: return earlier?.mayHaveRun == true ? lapsed : .held("This request is too old to resend. Review it again.")
            case let .scope(scope): return carry(earlier, scope.localizedDescription + " Nothing was sent this time.")
            case .needsFreshStart: return earlier ?? lapsed
            }
        }
        if let issue = error as? WorkspaceIssue { return carry(earlier, issue.message) }
        switch SendAttempt.classify(error) {
        case .notSent:
            if !answersForKey(error) { return carry(earlier, error.localizedDescription) }
            return .refused(error.localizedDescription)
        case .retrySafe:
            if let earlier, case .unknown = earlier { return earlier }
            return .lost("Warmbly didn't answer, so this may already have run. Try again without changes to ask for the first attempt's result.")
        case .processing:
            if let earlier, case .unknown = earlier { return earlier }
            return .processing("Warmbly is still working on this. Wait a moment, then check again; the same request is sent to read how it ended.")
        case .unknown:
            if let scope = error as? RequestScopeError {
                return .unknown(scope.localizedDescription + " It may already have run there.")
            }
            return .unknown("Warmbly can't tell whether this ran. Check the sources and their last results before starting it again.")
        }
    }

    /// A refusal before the key was read says nothing about an earlier attempt, so its uncertainty stays.
    fileprivate static func carry(_ earlier: SheetRetry?, _ text: String) -> SheetRetry {
        guard let earlier, earlier.mayHaveRun else { return .held(text) }
        let note = text + " An earlier attempt may still have run."
        switch earlier {
        case .lost: return .lost(note + " Try again without changes to ask for its result.")
        case .processing: return .processing(note + " Check again in a moment to read how it ended.")
        default: return .unknown(note + " Check the sources before starting it again.")
        }
    }

    /// Sign-in, role and rate refusals free the key without running anything (middleware `classifyOutcome`).
    private static func answersForKey(_ error: Error) -> Bool {
        guard let api = error as? APIError, case let .server(status, _) = api else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }
}

/// A reviewed write kept across retries, with what its attempts have shown so far.
struct SheetPendingWrite {
    let fingerprint: WorkspaceDocument
    let intent: SheetSendIntent
    var state: SheetRetry?

    var mayHaveRun: Bool { state?.mayHaveRun ?? false }

    /// The same request may be sent again now, to ask for the first attempt's result or to finish a held one.
    var resendable: Bool {
        guard intent.live else { return false }
        switch state {
        case .lost?, .processing?, .held?, nil: return true
        case .unknown?, .refused?: return false
        }
    }

    /// Only a deliberate, separately confirmed choice replaces it with a new request.
    var needsFreshStart: Bool { mayHaveRun && !resendable }

    /// Sends the kept request and records how it ended; a definite answer is returned, anything else is thrown back as recorded.
    @MainActor
    mutating func attempt(_ session: SessionStore) async throws -> WorkspaceValue {
        if mayHaveRun, !intent.live { state = SheetRetry.lapsed; throw SheetRetryStop.keyLapsed }
        do {
            return try await intent.send(session)
        } catch let failure as APIError where failure.code == "reauth_required" {
            // Fresh sign-in comes before the key is read; the retry sends this same request.
            state = SheetRetry.carry(state, "Confirm your sign-in to continue. Nothing was sent this time.")
            throw failure
        } catch {
            state = SheetRetry.after(error, earlier: state)
            throw error
        }
    }
}

/// How a sent write ended, so the screen never reports an unknown or refused write as done.
enum SheetSendOutcome {
    /// The server answered and refused; the same request would be refused again.
    case refused(String)
    /// It may have arrived. The same request, sent again with its key, asks for the first result.
    case lost(String)
    /// It reached the server and its result is unknown or still running; sending again could not help.
    case unknown(String)
    /// The workspace, member, sign-in or server changed, so it was stopped and not retried.
    case moved(String)

    static func classify(_ error: Error) -> Self {
        if let scope = error as? RequestScopeError { return .moved(scope.localizedDescription) }
        if let issue = error as? WorkspaceIssue { return .refused(issue.message) }
        guard let api = error as? APIError else { return .lost(error.localizedDescription) }
        switch api {
        case .network, .decoding:
            return .lost("Warmbly didn't answer, so it isn't known whether this arrived. Check before trying again.")
        case .rateLimited:
            return .lost("Too many requests right now. Wait a moment and try again; the same request is sent.")
        case let .server(status, _):
            if api.code == "idempotency_outcome_unknown" {
                return .unknown("This request reached Warmbly but its outcome isn't known. Check the sources list and its last result before trying again.")
            }
            if status == 409 {
                let text = api.localizedDescription
                if text.contains("still processing") {
                    return .unknown("Warmbly is still working on this request. Check back in a moment; it isn't sent again.")
                }
                return .refused(text.contains("Idempotency-Key")
                    ? "This request no longer matches the one you reviewed. Review it again."
                    : text)
            }
            if status == 403 { return .refused("Your role no longer allows this. Nothing was changed. (\(api.localizedDescription))") }
            if status >= 500 || status == 408 || status == 499 {
                return .lost("Warmbly hit an error and may not have finished. Check before trying again.")
            }
            return .refused(api.localizedDescription)
        case .unauthorized:
            return .moved(api.localizedDescription)
        case .notConfigured:
            return .refused(api.localizedDescription)
        }
    }

    var message: String {
        switch self {
        case let .refused(text), let .lost(text), let .unknown(text), let .moved(text): text
        }
    }

    var retryable: Bool {
        if case .lost = self { return true }
        return false
    }

    /// Sending the same request again either finishes it or reports how the first one ended.
    var resendable: Bool {
        switch self {
        case .lost, .unknown: true
        case .refused, .moved: false
        }
    }
}

/// A sync run's result: counts, address quality, segment pins and the per-row notes and failures.
struct SheetSyncResultView: View {
    let result: WorkspaceDocument

    var body: some View {
        let quality = result.object("quality")
        let errors = result.rows("errors")
        Section("Result") {
            LabeledContent("Rows read", value: "\(result.int("total"))")
            LabeledContent("New contacts", value: "\(result.int("imported"))")
            LabeledContent("Updated", value: "\(result.int("updated"))")
            LabeledContent("Skipped", value: "\(result.int("skipped"))")
            LabeledContent("Failed") {
                Text("\(result.int("failed"))").foregroundStyle(result.int("failed") > 0 ? WTheme.negative : WTheme.inkSecondary)
            }
            if case .some(.bool(let pinned)) = result["segments_pinned"] {
                Label(pinned ? "Every row was added to its segments." : "Some segment memberships didn't save. The notes below say why.",
                      systemImage: pinned ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(pinned ? WTheme.positive : WTheme.warning)
            }
            if !result.text("ended_at").isEmpty {
                LabeledContent("Finished", value: IntegrationText.date(result.text("ended_at")))
            }
        }
        if !quality.isEmpty {
            Section {
                if !quality.text("summary").isEmpty { Text(quality.text("summary")) }
                LabeledContent("Malformed", value: "\(quality.int("malformed"))")
                LabeledContent("Disposable", value: "\(quality.int("disposable"))")
                LabeledContent("Shared inboxes", value: "\(quality.int("role"))")
            } header: {
                Text("Address quality")
            } footer: {
                if quality.flag("flagged") {
                    Text("Many of these addresses look risky. A campaign checks its list again before it starts sending.")
                }
            }
        }
        if !errors.isEmpty {
            Section {
                ForEach(Array(errors.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.text("email", "Row \(row.int("line"))")).font(.subheadline.weight(.medium))
                        Text(row.text("reason")).font(.footnote).foregroundStyle(.secondary)
                        if row.int("line") > 0, !row.text("email").isEmpty {
                            Text("Row \(row.int("line"))").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .textSelection(.enabled)
                }
            } header: {
                Text("Row notes and failures")
            } footer: {
                if result.flag("errors_truncated") { Text("Showing the first \(errors.count). Fix these in the sheet and sync again to see the rest.") }
            }
        }
    }
}

enum SheetSyncText {
    static func dedup(_ value: String) -> String {
        switch value {
        case "skip": "Keep existing contacts as they are"
        case "update": "Update existing contacts with sheet values"
        case "create_duplicate": "Add a second contact even when the email exists"
        default: value.isEmpty ? "Not set" : value.workspaceLabel
        }
    }

    static let dedupOptions: [(String, String)] = [
        ("Skip existing contacts", "skip"),
        ("Update existing contacts", "update"),
        ("Always add a new contact", "create_duplicate"),
    ]

    /// The consequences of one run, stated before it is confirmed.
    static func runSummary(_ source: WorkspaceDocument, campaign: String?) -> String {
        var lines = ["Reads every row of \(source.firstText(["tab_title"], fallback: "the first tab")) in \(source.firstText(["sheet_title", "sheet_id"]))."]
        switch source.text("dedup") {
        case "update": lines.append("Rows whose email already exists update that contact.")
        case "create_duplicate": lines.append("Every row adds a new contact, even when the email already exists, so running it twice adds everyone twice.")
        default: lines.append("Rows whose email already exists are skipped.")
        }
        lines.append(source.flag("subscribed_default", true)
            ? "New contacts are subscribed unless a mapped column says otherwise."
            : "New contacts are unsubscribed unless a mapped column says otherwise.")
        if let campaign {
            lines.append("New and updated contacts join \(campaign). If it is running, it emails them on its schedule; unsubscribed and suppressed contacts are never emailed.")
        }
        return lines.joined(separator: " ")
    }
}
