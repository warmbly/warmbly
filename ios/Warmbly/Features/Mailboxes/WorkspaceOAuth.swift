import AuthenticationServices
import Foundation
import SwiftUI

/// System-sheet provider approval returning only a state-matched code, via `warmbly://` addresses or an associated dashboard's `/oauth-return`.
@MainActor
enum WorkspaceOAuth {
    enum Failure: LocalizedError, Equatable {
        /// The sheet was closed before the provider answered.
        case cancelled
        /// The server can return this sign-in neither to a linked dashboard nor to the app: it is too old, or has no dashboard address.
        case unsupportedServer
        /// The server started the sign-in for its web dashboard although the app asked for its own return.
        case webOnlyStart
        /// The provider or the server refused, with its reason code.
        case denied(String)
        /// The answer belongs to a different request or carries no code.
        case mismatched
        /// The sheet could not be shown.
        case unavailable

        var errorDescription: String? {
            switch self {
            case .cancelled:
                "The sign-in was closed before it finished."
            case .unsupportedServer:
                "This server can't hand this sign-in back to the app yet. Ask whoever runs it to update Warmbly and make sure its dashboard address (APP_URL) is set, then try again here. Nothing changed."
            case .webOnlyStart:
                "The server started this sign-in for its web dashboard, which can happen while it updates. Nothing changed. Try again in a minute."
            case let .denied(reason):
                reason == "access_denied" ? "The sign-in was declined." : "The provider stopped the sign-in (\(reason))."
            case .mismatched:
                "The sign-in came back for a different request. Start again."
            case .unavailable:
                "The sign-in sheet couldn't open. Try again."
            }
        }
    }

    /// Where a reauth, grant or integration sign-in comes back to, chosen before its start request.
    struct Return: Equatable {
        fileprivate enum Route: Equatable {
            case dashboard(host: String)
            case app
        }

        fileprivate let route: Route

        /// Added to the start request: `return=native` asks the server to mint an app-return state.
        var query: [String: String?] {
            route == .app ? ["return": "native"] : [:]
        }
    }

    /// The return this server supports, the associated dashboard first.
    static func prepareReturn() async throws -> Return {
        var server = await serverReturn()
        // A remembered refusal is asked again, so an upgraded or newly configured server works on the next try.
        if server.cached, route(for: server.value) == nil { server = await serverReturn(fresh: true) }
        guard let route = route(for: server.value) else { throw Failure.unsupportedServer }
        return Return(route: route)
    }

    /// Whether reauth, grants and integrations can return to this app here; false disables sign-in until asked again.
    static func canReturnToApp() async -> Bool {
        (try? await prepareReturn()) != nil
    }

    /// What a fresh read of the server says about returning sign-ins to the app.
    enum ReturnCheck: Equatable {
        case supported
        /// The server answered, and offers neither return.
        case refused
        /// No readable answer arrived, so nothing new is known.
        case unanswered
    }

    /// Asks the server again past anything remembered; starts no sign-in.
    static func recheckReturn() async -> ReturnCheck {
        let server = await serverReturn(fresh: true)
        if route(for: server.value) != nil { return .supported }
        return server.answered ? .refused : .unanswered
    }

    private static func route(for server: ServerReturn) -> Return.Route? {
        if let host = associatedHost(server.appHost) { return .dashboard(host: host) }
        return server.native ? .app : nil
    }

    /// Runs a consent started with `via.query`; `source` is `mailbox` (reauth, grants) or `integration` (integrations, Slack checks).
    static func authorize(url: URL, state: String, source: String, via: Return) async throws -> String {
        switch via.route {
        case let .dashboard(host):
            let callback = try await WebAuthRunner.run(url, callback: .https(host: host, path: "/oauth-return"))
            let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false)
            guard parts?.scheme?.lowercased() == "https", parts?.host?.lowercased() == host, parts?.path == "/oauth-return" else {
                throw Failure.mismatched
            }
            return try code(in: parameters(parts?.percentEncodedFragment ?? ""), state: state, source: source)
        case .app:
            guard let appHost = appReturnHosts[source] else { throw Failure.mismatched }
            // An older server ignores `return=native`; its state would end on the dashboard, not here.
            guard isAppState(state) else {
                resolved = nil
                throw Failure.webOnlyStart
            }
            let callback = try await WebAuthRunner.run(url, callback: .customScheme("warmbly"))
            let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false)
            guard parts?.scheme?.lowercased() == "warmbly", parts?.host == appHost else { throw Failure.mismatched }
            return try code(in: parameters(parts?.percentEncodedQuery ?? ""), state: state, source: source == "integration" ? source : nil)
        }
    }

    /// A first mailbox sign-in (`POST /emails/onboarding/oauth/start` without `return`), returning on `warmbly://email-oauth`.
    static func authorizeNewMailbox(url: URL, state: String) async throws -> String {
        let callback = try await WebAuthRunner.run(url, callback: .customScheme("warmbly"))
        let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false)
        guard parts?.scheme?.lowercased() == "warmbly", parts?.host == "email-oauth" else { throw Failure.mismatched }
        return try code(in: parameters(parts?.percentEncodedQuery ?? ""), state: state, source: nil)
    }

    /// Opens a page that ends on `https://<dashboard><path>` and returns the address it ended on.
    static func returnURL(from url: URL, path: String) async throws -> URL {
        guard let host = await dashboardHost() else { throw Failure.unsupportedServer }
        return try await WebAuthRunner.run(url, callback: .https(host: host, path: path))
    }

    // MARK: - Validation

    /// The fixed app address each source's server callback returns to.
    private static let appReturnHosts = ["mailbox": "email-oauth", "integration": "integration-oauth"]

    /// The server's app-return markers: `app.` alone, or after an admin grant's `gac_`/`mac_`.
    private static func isAppState(_ state: String) -> Bool {
        ["app.", "gac_app.", "mac_app."].contains { state.hasPrefix($0) && state.count > $0.count }
    }

    private static func code(in answer: Parameters, state: String, source: String?) throws -> String {
        // A repeated answer field is ambiguous, so none of it is used.
        guard answer.repeated.isDisjoint(with: ["state", "code", "error", "source"]) else { throw Failure.mismatched }
        let fields = answer.fields
        if let source, fields["source"] != source { throw Failure.mismatched }
        guard !state.isEmpty, fields["state"] == state else { throw Failure.mismatched }
        if let error = fields["error"], !error.isEmpty {
            throw error == "missing_code_or_state" ? Failure.mismatched : Failure.denied(error)
        }
        guard let code = fields["code"], !code.isEmpty else { throw Failure.mismatched }
        return code
    }

    private struct Parameters {
        var fields: [String: String] = [:]
        /// Keys that appeared more than once.
        var repeated: Set<String> = []
    }

    /// Reads `a=1&b=2` without trusting it to be well-formed percent encoding; the first of a repeated key is kept and the repeat noted.
    private static func parameters(_ raw: String) -> Parameters {
        var out = Parameters()
        for pair in raw.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = parts.first.flatMap({ String($0).removingPercentEncoding }), !key.isEmpty else { continue }
            guard out.fields[key] == nil else {
                out.repeated.insert(key)
                continue
            }
            let value = parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
            out.fields[key] = value.removingPercentEncoding ?? ""
        }
        return out
    }

    // MARK: - Server discovery

    private struct ServerConfig: Decodable {
        var appURL: String?
        var nativeOAuthReturn: Bool?
        enum CodingKeys: String, CodingKey {
            case appURL = "app_url"
            case nativeOAuthReturn = "native_oauth_return"
        }
    }

    private struct ServerReturn {
        var appHost: String?
        var native: Bool
    }

    /// Only an answered discovery is kept, and only for a while; a failed one is asked again next time.
    private static var resolved: (origin: String, value: ServerReturn, expires: ContinuousClock.Instant)?
    /// Bumped by every read, so only the newest one may be remembered.
    private static var readGeneration = 0
    private static let supportedLifetime: Duration = .seconds(600)
    private static let refusedLifetime: Duration = .seconds(60)

    /// Cookie-free, uncached, and redirected only within the server asked.
    private static let discovery: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    /// The server's `auth/config`; a dashboard host counts only if associated and paired (`SessionStore.trustedWebHost`), never guessed.
    private static func serverReturn(fresh: Bool = false) async -> (value: ServerReturn, cached: Bool, answered: Bool) {
        let origin = APIClient.originKey()
        if !fresh, let resolved, resolved.origin == origin, ContinuousClock.now < resolved.expires {
            return (resolved.value, true, true)
        }
        let none = ServerReturn(appHost: nil, native: false)
        let fallback = ServerReturn(appHost: AppConfig.associatedWebHosts.sorted().first { SessionStore.trustsWebHost($0) }, native: false)
        guard let base = AppConfig.apiBaseURL else { return (none, false, false) }
        readGeneration += 1
        let generation = readGeneration
        var request = URLRequest(url: base.appending(path: "auth").appending(path: "config"))
        request.timeoutInterval = 15
        let answer = try? await discovery.data(for: request)
        // An answer from a server no longer configured decides nothing here.
        guard origin == APIClient.originKey() else { return (none, false, false) }
        guard let answer, (answer.1 as? HTTPURLResponse)?.statusCode == 200,
              let config = try? JSONDecoder().decode(ServerConfig.self, from: answer.0)
        else { return (fallback, false, false) }
        let value = ServerReturn(appHost: SessionStore.trustedWebHost(config.appURL), native: config.nativeOAuthReturn == true)
        // A read overtaken by a newer one answers its caller but is not remembered over it.
        if generation == readGeneration {
            let lifetime = route(for: value) == nil ? refusedLifetime : supportedLifetime
            resolved = (origin, value, ContinuousClock.now.advanced(by: lifetime))
        }
        return (value, false, true)
    }

    /// Checked again at use, so a host resolved for one server is never used after a change.
    private static func associatedHost(_ host: String?) -> String? {
        host.flatMap { SessionStore.trustsWebHost($0) ? $0 : nil }
    }

    /// The dashboard host the server's callbacks relay to, when the app is associated with it.
    static func dashboardHost() async -> String? {
        associatedHost(await serverReturn().value.appHost)
    }
}

/// Checks again, on request, whether a server that refused can now return sign-ins to the app. It starts no sign-in.
struct OAuthReturnRecheck: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var canReturn: Bool?
    /// Runs after a check finds the return supported, for the screen's own stale warnings.
    var onSupported: () -> Void = {}
    @State private var checking = false
    @State private var generation = 0
    @State private var feedback: String?

    /// The member, sign-in, server, workspace and role the check is made for.
    private var scope: String {
        APIClient.originKey() + "|" + String(env.session.clientPreviewSignIn) + "|" + env.session.shellIdentity
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                recheck()
            } label: {
                if checking {
                    HStack(spacing: 8) { ProgressView(); Text("Checking the server…") }
                } else {
                    Label("Check again", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .disabled(checking)
            if let feedback {
                Text(feedback).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // A check made for another member, workspace, role or server answers nothing here.
        .onChange(of: scope) {
            generation += 1
            checking = false
            feedback = nil
        }
    }

    private func recheck() {
        generation += 1
        let mine = generation
        let asked = scope
        checking = true
        feedback = nil
        Task {
            let result = await WorkspaceOAuth.recheckReturn()
            guard mine == generation, asked == scope, env.session.phase == .ready else { return }
            checking = false
            let time = Date.now.formatted(date: .omitted, time: .shortened)
            switch result {
            case .supported:
                canReturn = true
                onSupported()
            case .refused:
                feedback = "Checked at \(time): the server still can't hand this sign-in back to the app. Whoever runs it updates Warmbly and sets its dashboard address (APP_URL)."
            case .unanswered:
                feedback = "Checked at \(time): the server didn't answer, so nothing changed. Try again in a moment."
            }
        }
    }
}

/// Runs one consent in the shared system sheet, which shares Safari's cookies, so an account already signed in there is one tap.
@MainActor
private enum WebAuthRunner {
    static func run(_ url: URL, callback: ASWebAuthenticationSession.Callback) async throws -> URL {
        let origin = APIClient.originKey()
        let ending: SystemAuthSheet.Ending
        do {
            ending = try await SystemAuthSheet.shared.present(url, callback: callback)
        } catch SystemAuthSheet.Failure.unavailable {
            throw WorkspaceOAuth.Failure.unavailable
        } catch is CancellationError {
            throw WorkspaceOAuth.Failure.cancelled
        }
        // A code minted for one server is never handed to a caller now talking to another.
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        switch ending {
        case let .returned(url): return url
        case .closed, .expired: throw WorkspaceOAuth.Failure.cancelled
        case .empty: throw WorkspaceOAuth.Failure.mismatched
        }
    }
}
