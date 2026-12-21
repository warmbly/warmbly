import AuthenticationServices
import Combine
import SwiftUI

/// The member, server, workspace, sign-in and access a provider flow or connect was started under.
struct StoreFlowScope: Equatable {
    let owner: WorkspaceOwner
    let identity: Int
    let origin: String
    let access: String

    /// What `.onChange` watches: changes with the member, workspace, server, role, scope or reseller pause.
    @MainActor static func key(_ session: SessionStore) -> String {
        guard let owner = session.workspaceOwner, StoreAccess(session).manage, !session.isSwitchingOrganization else { return "" }
        return [owner.userID, owner.orgID, APIClient.originKey(), session.shellIdentity].joined(separator: "|")
    }

    /// Nil when nobody may run it here: no workspace open, a switch under way, or no right to manage mailboxes.
    @MainActor static func current(_ env: AppEnvironment) async -> StoreFlowScope? {
        guard let owner = env.session.workspaceOwner, !key(env.session).isEmpty else { return nil }
        let origin = APIClient.originKey()
        let access = env.session.shellIdentity
        let identity = await env.api.identity
        let scope = StoreFlowScope(owner: owner, identity: identity, origin: origin, access: access)
        return scope.holds(env.session) ? scope : nil
    }

    /// The parts that can be read without the API: same member, workspace, server and access, still allowed to manage.
    @MainActor func holds(_ session: SessionStore) -> Bool {
        session.workspaceOwner == owner && origin == APIClient.originKey() && session.shellIdentity == access
            && StoreAccess(session).manage && !session.isSwitchingOrganization
    }

    /// Everything, including the API sign-in, still matches.
    @MainActor func stillCurrent(_ env: AppEnvironment) async -> Bool {
        guard holds(env.session) else { return false }
        let identity = await env.api.identity
        return identity == self.identity && holds(env.session)
    }

    /// Runs requests bound to this scope, so none goes out for another member, workspace or sign-in.
    @MainActor func run<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$owner.withValue(owner) {
            try await WorkspaceContext.$identity.withValue(identity) { try await work() }
        }
    }

    static let changed = WorkspaceIssue("Your workspace, account or access changed, so this was stopped. Nothing else was sent.")
}

/// A provider page in the shared system sheet, reporting how it really ended.
@MainActor
enum StoreProviderSheet {
    enum Ending: Equatable {
        case returned(URL)
        case closed
        case expired
    }

    /// Ends on `https://<returnHost><path>` when the app is linked to the dashboard; otherwise the member closes it.
    static func present(_ url: URL, returnHost: String?, path: String, until expiry: Date? = nil) async throws -> Ending {
        let callback: ASWebAuthenticationSession.Callback = returnHost.map { .https(host: $0, path: path) }
            ?? .customScheme("warmbly-resources")
        let ending: SystemAuthSheet.Ending
        do {
            ending = try await SystemAuthSheet.shared.present(url, callback: callback, until: expiry)
        } catch SystemAuthSheet.Failure.unavailable {
            throw WorkspaceOAuth.Failure.unavailable
        }
        switch ending {
        case let .returned(answer): return .returned(answer)
        case .closed, .empty: return .closed
        case .expired: return .expired
        }
    }

    /// An https page with a host and no sign-in details in it; `host` pins it to one provider when given.
    nonisolated static func trusted(_ raw: String, host: String? = nil, path: String? = nil) -> URL? {
        guard let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              let actual = parts.host?.lowercased(), !actual.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let url = parts.url else { return nil }
        if let host, actual != host.lowercased() { return nil }
        if let path, parts.path != path { return nil }
        return url
    }

    /// The fields of a return on exactly the expected dashboard page; nil for any other address, an unknown or repeated field, or a fragment.
    nonisolated static func returnFields(_ url: URL, host: String, path: String, keys: Set<String>) -> [String: String]? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme?.lowercased() == "https",
              let actual = parts.host?.lowercased(), !actual.isEmpty, actual == host.lowercased(),
              parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.path == path else { return nil }
        var out: [String: String] = [:]
        for item in parts.queryItems ?? [] {
            guard keys.contains(item.name), out[item.name] == nil else { return nil }
            out[item.name] = item.value ?? ""
        }
        return out
    }

    nonisolated static let selfHostClose = "If the page ends on your Warmbly dashboard instead of coming back here, close it with Cancel; the app then checks what changed."
}

/// One free store write with a fixed `Idempotency-Key` and its first bytes; an unreadable outcome stays uncertain, never auto-repeated.
@MainActor @Observable
final class StoreKeyedWrite {
    @ObservationIgnored private var attempt = SendAttempt()
    @ObservationIgnored private var scope: StoreFlowScope?
    /// The last attempt may have run on the server.
    private(set) var uncertain = false
    /// The same request with the same key may be sent again to read the first attempt's answer.
    private(set) var resendable = false
    private(set) var message: String?

    /// Forgets the last attempt, after the member checked or started over somewhere else.
    func reset() {
        attempt.startOver()
        scope = nil
        uncertain = false
        resendable = false
        message = nil
    }

    func send(_ api: APIClient, path: String, body: WorkspaceDocument, scope: StoreFlowScope) async throws -> WorkspaceValue {
        if let earlier = self.scope, earlier != scope {
            // Another member, workspace or server: nothing carries over. A newer sign-in never silently replaces a maybe.
            if earlier.owner != scope.owner || earlier.origin != scope.origin {
                reset()
            } else if uncertain {
                throw Self.checkFirst
            }
        }
        if uncertain, !resendable { throw Self.checkFirst }
        self.scope = scope
        let bytes = try SendAttempt.encode(body)
        let prepared: SendAttempt.Prepared
        do {
            prepared = try attempt.prepare(path, body: bytes)
        } catch {
            throw Self.checkFirst
        }
        message = nil
        do {
            let value: WorkspaceValue = try await scope.run {
                try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
            }
            attempt.succeeded()
            uncertain = false
            resendable = false
            return value
        } catch {
            var (outcome, _) = attempt.failed(error)
            // 499 means the server dropped the request mid-way; it may have run.
            if case let APIError.server(status, _) = error, status == 499 { outcome = .unknown }
            switch outcome {
            case .unknown:
                uncertain = true
                resendable = false
                message = "Warmbly can't tell whether this went through. Check before trying again."
            case .retrySafe, .processing:
                uncertain = true
                resendable = !attempt.outcomeUnknown
                message = resendable
                    ? "Warmbly didn't hear back, so this may already have gone through. Sending it again unchanged asks for that answer."
                    : "Warmbly can't tell whether this went through. Check before trying again."
            case .notSent:
                uncertain = attempt.mayHaveSent
                resendable = uncertain && !attempt.outcomeUnknown
            }
            throw error
        }
    }

    static let checkFirst = WorkspaceIssue("An earlier attempt may already have gone through, so nothing was sent. Check first, then try again.")
}

/// The workspace's usable Cloudflare accounts, picked inline; read again for each member, workspace and access.
struct StoreCloudflareAccountPicker: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var selected: String?
    @Binding var accounts: [WorkspaceDocument]
    @State private var loaded = false
    @State private var issue: String?
    @State private var revision = 0

    private struct Key: Equatable {
        let scope: String
        let revision: Int
    }

    var body: some View {
        Group {
            if !loaded, issue == nil {
                HStack { Text("Loading Cloudflare accounts"); Spacer(); ProgressView() }
                    .foregroundStyle(WTheme.inkSecondary)
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again", systemImage: "arrow.clockwise") { revision += 1 }
                    .frame(minHeight: 44)
            } else if accounts.isEmpty {
                StoreNotice(text: "No usable Cloudflare account is connected yet.", symbol: "cloud")
            } else {
                Picker("Cloudflare account", selection: $selected) {
                    ForEach(WorkspaceKeyedRow.key(accounts)) { item in
                        Text(item.row.text("account_name", "Cloudflare account")).tag(Optional(item.row.recordID))
                    }
                }
                .pickerStyle(.inline)
            }
            NavigationLink("Manage Cloudflare accounts") { StoreCloudflareAccountsView() }
        }
        .task(id: Key(scope: StoreFlowScope.key(env.session), revision: revision)) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }

    private func load() async {
        issue = nil
        guard let scope = await StoreFlowScope.current(env) else {
            accounts = []
            selected = nil
            loaded = true
            return
        }
        do {
            let rows = try await scope.run { try await WorkspaceQuery("store/cloudflare-accounts").fetchAll(env.api) }
            guard !Task.isCancelled, await scope.stillCurrent(env) else { return }
            accounts = Self.usable(rows)
            // A choice that is still usable stays; one that went away is dropped, never swapped silently.
            if let pick = selected, !accounts.contains(where: { $0.recordID == pick }) { selected = nil }
            if selected == nil, accounts.count == 1 { selected = accounts[0].recordID }
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            accounts = []
            selected = nil
            issue = error.localizedDescription
        }
    }

    static func usable(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        rows.filter { $0.text("status") == "active" && !$0.recordID.isEmpty }
    }

    /// Reads the list again before a write that names `id`; nil when it is no longer connected and usable.
    @MainActor static func verify(_ id: String, env: AppEnvironment, scope: StoreFlowScope) async throws -> WorkspaceDocument? {
        let rows = try await scope.run { try await WorkspaceQuery("store/cloudflare-accounts").fetchAll(env.api) }
        guard await scope.stillCurrent(env) else { throw StoreFlowScope.changed }
        return usable(rows).first { $0.recordID == id }
    }
}
