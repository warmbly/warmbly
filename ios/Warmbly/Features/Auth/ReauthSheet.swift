import AuthenticationServices
import SwiftUI

/// Confirms the account holder before a change that needs a recent sign-in,
/// then hands control back so the caller retries. Offers only the ways this
/// account can confirm (`GET auth/reauth/methods`), best first.
struct ReauthSheet: View {
    var reason = "Connecting a whole domain's mailboxes needs a recent sign-in."
    var actionTitle = "Confirm and connect"
    var onConfirmed: () -> Void

    private enum Phase {
        case loading
        case loaded(ReauthOptions)
        /// Methods could not be read, so the password and code form stays as it was.
        case fallback
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: Phase = .loading
    @State private var googleClientID: String?
    @State private var secret = ""
    @State private var useCode = false
    @State private var busy = false
    @State private var nativeBusy = false
    @State private var errorMessage: String?
    @State private var contentHeight: CGFloat = 420
    @State private var appleFlow = AppleIDReauthFlow()
    @State private var googleFlow = GoogleSignInFlow()
    @State private var ceremony = PasskeyCeremony()
    /// The dashboard host browser confirmations hand back to; nil when this build is not associated with it.
    @State private var browserHost: String?
    @State private var passkeysUsable = false
    /// The member, workspace, server and sign-in this sheet opened under; every attempt is bound to it.
    @State private var scope: Scope?
    /// Bumped by each attempt and by closing the sheet, so only the newest attempt may send or finish.
    @State private var generation = 0
    @State private var running: Task<Void, Never>?
    @State private var closed = false
    @FocusState private var focused: Bool

    private struct Scope: Equatable {
        let tag: SessionStore.FlowTag
        let owner: WorkspaceOwner?
    }

    private var methods: ReauthOptions? {
        if case let .loaded(methods) = phase { return methods }
        return nil
    }

    private var isLoading: Bool {
        if case .loading = phase { return true }
        return false
    }

    private var showApple: Bool { methods?.nativeProviders.contains("apple") == true }
    private var showGoogle: Bool { methods?.nativeProviders.contains("google") == true && googleClientID != nil }
    private var allowsPassword: Bool { methods?.password ?? true }
    private var allowsCode: Bool { methods?.totp ?? true }
    private var showsField: Bool { !isLoading && (allowsPassword || allowsCode) }
    private var showPasskey: Bool { methods?.passkey == true && passkeysUsable }
    private var browserProviders: [ReauthOptions.Provider] {
        guard browserHost != nil else { return [] }
        // A provider with a native button confirms there instead.
        return (methods?.providers ?? []).filter { !($0.id == "apple" && showApple) && !($0.id == "google" && showGoogle) }
    }
    private var hasProviders: Bool { showApple || showGoogle || showPasskey || !browserProviders.isEmpty }
    private var hasNothing: Bool { !isLoading && !showsField && !hasProviders }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 22)

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            } else if hasNothing {
                Text("This account has no way to confirm yet. Sign out and sign in again, then repeat this within five minutes.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if hasProviders { providerButtons }
                if hasProviders && showsField { orDivider }
                if showsField { secretField }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                    .transition(.opacity)
            }

            if hasNothing {
                Button("Close") { dismiss() }
                    .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
                    .padding(.top, 24)
            } else if showsField {
                Button {
                    start(confirm)
                } label: {
                    if busy {
                        ProgressView().tint(WTheme.inkInverse)
                    } else {
                        Text(actionTitle)
                    }
                }
                .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
                .disabled(secret.isEmpty || nativeBusy)
                .allowsHitTesting(!busy)
                .padding(.top, 24)
            }
        }
        .padding(24)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(WTheme.canvas)
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.error, trigger: errorMessage)
        .animation(.snappy, value: isLoading)
        .task { await loadMethods() }
        .onDisappear {
            // A late answer from any sheet this opened is dropped, and an open system sheet is closed.
            closed = true
            generation += 1
            running?.cancel()
            running = nil
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Confirm it's you")
                    .displayFont(26)
                    .foregroundStyle(WTheme.ink)
                Text(reason)
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(width: 32, height: 32)
                    .background(WTheme.fill, in: Circle())
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel("Close")
        }
    }

    private var providerButtons: some View {
        VStack(spacing: 12) {
            if showPasskey {
                Button {
                    start(confirmWithPasskey)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.badge.key.fill")
                            .font(.system(size: 17, weight: .medium))
                        Text("Use a passkey")
                            .font(.system(size: 16.5, weight: .medium))
                    }
                    .foregroundStyle(WTheme.inkInverse)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(WTheme.ink, in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
            }

            if showApple {
                Button {
                    start(confirmWithApple)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "applelogo")
                            .font(.system(size: 18, weight: .medium))
                        Text("Continue with Apple")
                            .font(.system(size: 16.5, weight: .medium))
                    }
                    .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
            }

            if showGoogle, let googleClientID {
                Button {
                    start { await confirmWithGoogle(clientID: googleClientID, attempt: $0) }
                } label: {
                    HStack(spacing: 10) {
                        GoogleGlyph()
                            .frame(width: 19, height: 19)
                        Text("Continue with Google")
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(WTheme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .buttonStyle(PressableButtonStyle())
            }

            ForEach(browserProviders) { provider in
                Button {
                    start { await confirmInBrowser(provider, attempt: $0) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "building.columns.fill")
                            .font(.system(size: 16, weight: .medium))
                        Text("Continue with \(provider.label)")
                            .font(.system(size: 16.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(WTheme.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(WTheme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .disabled(busy || nativeBusy)
    }

    private var orDivider: some View {
        HStack(spacing: 12) {
            Rectangle().fill(WTheme.hairlineStrong).frame(height: 1)
            Text("or")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
            Rectangle().fill(WTheme.hairlineStrong).frame(height: 1)
        }
        .padding(.vertical, 18)
    }

    private var secretField: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if useCode {
                    TextField("6-digit code", text: $secret)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                } else {
                    SecureField("Password", text: $secret)
                        .textContentType(.password)
                }
            }
            .focused($focused)
            .submitLabel(.done)
            .onSubmit { start(confirm) }
            .font(.system(size: 16))
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(focused ? WTheme.ink : WTheme.hairlineStrong, lineWidth: focused ? 1.5 : 1)
            )

            if allowsPassword && allowsCode {
                Button(useCode ? "Use my password instead" : "Use a two-factor code instead") {
                    withAnimation(.snappy) {
                        useCode.toggle()
                        secret = ""
                        errorMessage = nil
                    }
                }
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.accent)
                .padding(.top, 12)
            }
        }
    }

    // MARK: Actions

    private func loadMethods() async {
        closed = false
        let owner = env.session.workspaceOwner
        let opened = Scope(tag: await env.session.flowStart(), owner: owner)
        scope = opened
        do {
            let loaded: ReauthOptions = try await send(opened) { try await env.api.get("auth/reauth/methods") }
            if loaded.nativeProviders.contains("google") {
                googleClientID = try await env.session.onServer(opened.tag) { await env.session.fetchAuthProviders()?.googleClientID }
            }
            if loaded.passkey || !loaded.providers.isEmpty,
               let options = try await env.session.onServer(opened.tag, { await env.session.fetchSignInOptions() }) {
                passkeysUsable = options.passkeys
                browserHost = options.browserHost
            }
            // Methods read for another server or sign-in are not offered here.
            guard await isCurrent(opened) else { throw RequestScopeError.serverChanged }
            useCode = !loaded.password && loaded.totp
            phase = .loaded(loaded)
            // A provider or passkey button is the better first choice, so the keyboard waits for it.
            if !hasProviders {
                focused = loaded.password || loaded.totp
            }
        } catch {
            googleClientID = nil
            passkeysUsable = false
            browserHost = nil
            phase = .fallback
            focused = true
        }
    }

    /// Runs one attempt at a time; a tap while one runs does nothing.
    private func start(_ work: @escaping @MainActor (Int) async -> Void) {
        guard running == nil, !busy, !nativeBusy, !closed else { return }
        generation += 1
        let attempt = generation
        running = Task {
            await work(attempt)
            if generation == attempt { running = nil }
        }
    }

    private func confirm(_ attempt: Int) async {
        guard !secret.isEmpty else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        let body = useCode ? ReauthBody(code: secret.filter(\.isNumber)) : ReauthBody(password: secret)
        do {
            let scope = try await bound(attempt)
            let _: EmptyBody = try await send(scope) { try await env.api.post("auth/reauth", body: body) }
            try await finish(attempt)
        } catch {
            show(error, attempt)
        }
    }

    private func confirmWithApple(_ attempt: Int) async {
        await confirmNative(provider: "apple", attempt: attempt) { nonce in
            try await appleFlow.proof(nonce: nonce)
        }
    }

    private func confirmWithGoogle(clientID: String, attempt: Int) async {
        await confirmNative(provider: "google", attempt: attempt) { nonce in
            try await (googleFlow.signIn(clientID: clientID, nonce: nonce), nil)
        }
    }

    /// Begin, run the provider sheet with the session's nonce, then hand the ID token back.
    private func confirmNative(provider: String, attempt: Int, proof: (String) async throws -> (idToken: String, code: String?)) async {
        nativeBusy = true
        defer { nativeBusy = false }
        errorMessage = nil
        do {
            let scope = try await bound(attempt)
            let begin: ReauthNativeBegin = try await send(scope) { try await env.api.post("auth/reauth/native/begin") }
            try await bound(attempt)
            let proof = try await proof(begin.nonce)
            // A token proves this sheet's sign-in only, so it is never sent once anything moved.
            try await bound(attempt)
            let _: EmptyBody = try await send(scope) {
                try await env.api.post("auth/reauth/native", body: ReauthNativeBody(provider: provider, idToken: proof.idToken, authorizationCode: proof.code))
            }
            try await finish(attempt)
        } catch AppleIDReauthFlow.Failure.cancelled {
            // Closing the Apple sheet is not an error worth surfacing.
        } catch GoogleSignInFlow.Failure.cancelled {
            // Closing the Google sheet is not an error worth surfacing.
        } catch {
            show(error, attempt)
        }
    }

    private func confirmWithPasskey(_ attempt: Int) async {
        nativeBusy = true
        defer { nativeBusy = false }
        errorMessage = nil
        do {
            let scope = try await bound(attempt)
            let challenge: PasskeyReauthChallenge = try await send(scope) { try await env.api.post("auth/reauth/passkey/begin") }
            try await bound(attempt)
            try SessionStore.requireTrustedPasskeys(rpID: challenge.options.publicKey.rpId)
            let credential = try await ceremony.assert(challenge.options.publicKey)
            try await bound(attempt)
            let _: EmptyBody = try await send(scope) {
                try await env.api.post("auth/reauth/passkey/finish", body: ReauthPasskeyBody(credential: credential))
            }
            try await finish(attempt)
        } catch PasskeyCeremony.Failure.cancelled {
            // Closing the passkey sheet is not an error worth surfacing.
        } catch {
            show(error, attempt)
        }
    }

    private struct ReauthPasskeyBody: Encodable {
        var credential: PasskeyAssertionJSON
    }

    private struct BrowserReauth: Decodable, Sendable {
        var url: URL
        var binding: String
    }

    private enum BrowserAnswer: LocalizedError {
        case notConfirmed(provider: String, reason: String?)

        var errorDescription: String? {
            switch self {
            case let .notConfirmed(provider, reason):
                reason.map { "\(provider) didn't confirm it: \($0)" } ?? "\(provider) didn't confirm it. Please try again."
            }
        }
    }

    /// The provider's page in the system browser sheet; it hands back on the dashboard's `/reauth/complete`.
    private func confirmInBrowser(_ provider: ReauthOptions.Provider, attempt: Int) async {
        guard let host = browserHost else { return }
        nativeBusy = true
        defer { nativeBusy = false }
        errorMessage = nil
        do {
            guard SessionStore.trustsWebHost(host) else { throw SessionStore.PasskeyTrustError.untrusted(host) }
            let scope = try await bound(attempt)
            let begun: BrowserReauth = try await send(scope) {
                try await env.api.post("auth/reauth/sso/begin", body: ["provider": provider.id])
            }
            try await bound(attempt)
            let callback = try await googleFlow.browserCallback(from: begun.url, callbackHost: host, path: "/reauth/complete")
            try await bound(attempt)
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if items.contains(where: { $0.name == "cancelled" }) { return }
            guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
                throw BrowserAnswer.notConfirmed(provider: provider.label, reason: items.first(where: { $0.name == "error" })?.value)
            }
            // The host must still be one this server pairs with before its code goes back.
            guard SessionStore.trustsWebHost(host) else { throw SessionStore.PasskeyTrustError.untrusted(host) }
            let _: EmptyBody = try await send(scope) {
                try await env.api.post("auth/reauth/sso/finish", body: ["code": code, "binding": begun.binding])
            }
            try await finish(attempt)
        } catch GoogleSignInFlow.Failure.cancelled {
            // Closing the browser sheet is not an error worth surfacing.
        } catch {
            show(error, attempt)
        }
    }

    /// Hands control back only for the newest attempt, still under the scope it began in.
    private func finish(_ attempt: Int) async throws {
        try await bound(attempt)
        closed = true
        dismiss()
        onConfirmed()
    }

    /// The scope still on screen and this attempt still the newest, or why not.
    @discardableResult
    private func bound(_ attempt: Int) async throws -> Scope {
        guard let scope, attempt == generation, !closed, !Task.isCancelled else { throw CancellationError() }
        guard await isCurrent(scope) else {
            throw scope.tag.origin == APIClient.originKey()
                ? (env.session.workspaceOwner == scope.owner ? RequestScopeError.signedOut : RequestScopeError.workspaceChanged)
                : RequestScopeError.serverChanged
        }
        guard attempt == generation, !closed else { throw CancellationError() }
        return scope
    }

    private func isCurrent(_ scope: Scope) async -> Bool {
        guard scope.tag.origin == APIClient.originKey(), env.session.workspaceOwner == scope.owner else { return false }
        guard await env.api.identity == scope.tag.identity else { return false }
        return await env.api.hasToken
    }

    /// One request fenced to the scope's server, sign-in and workspace.
    private func send<T: Sendable>(_ scope: Scope, _ request: () async throws -> T) async throws -> T {
        try await env.session.onServer(scope.tag) {
            try await WorkspaceContext.$identity.withValue(scope.tag.identity) {
                try await WorkspaceContext.$owner.withValue(scope.owner) { try await request() }
            }
        }
    }

    private func show(_ error: Error, _ attempt: Int) {
        // A superseded or closed attempt, or a closed system sheet, says nothing.
        guard attempt == generation, !closed, !(error is CancellationError) else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}

/// Native Sign in with Apple run to prove who is here, with a nonce the
/// server minted, so the token proves a fresh sign-in to this session.
@MainActor
final class AppleIDReauthFlow {
    enum Failure: Error {
        case cancelled
        case malformedResponse
    }

    /// One Apple sheet at a time; a second request while it is open is refused.
    private let sheet = SystemAuthorization()

    func proof(nonce: String) async throws -> (idToken: String, code: String?) {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        // Passed verbatim: the server compares the token's nonce claim to the raw string.
        request.nonce = nonce
        let authorization: ASAuthorization
        do {
            authorization = try await sheet.perform([request])
        } catch is CancellationError {
            throw Failure.cancelled
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw Failure.cancelled
        }
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let token = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) })
        else { throw Failure.malformedResponse }
        return (token, credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) })
    }
}
