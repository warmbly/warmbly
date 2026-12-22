import Foundation

extension SessionStore {
    private struct PasskeyLoginFinishBody: Encodable {
        var session: String
        var credential: PasskeyAssertionJSON
    }

    /// Why a passkey request was not shown: the server is not the one its relying party belongs to.
    enum PasskeyTrustError: LocalizedError {
        case untrusted(String?)

        var errorDescription: String? {
            switch self {
            case let .untrusted(host):
                "This server can't use passkeys for \(host ?? "that site") in the app. Sign in another way."
            }
        }
    }

    /// Allows passkey requests only for an associated relying party whose API is the current one.
    nonisolated static func requireTrustedPasskeys(rpID: String?) throws {
        guard trustsWebHost(rpID) else { throw PasskeyTrustError.untrusted(rpID) }
    }

    /// Usernameless: the passkey names the account, and a passkey is already two factors.
    func signInWithPasskey(_ ceremony: PasskeyCeremony) async throws {
        let origin = APIClient.originKey()
        let challenge: PasskeyLoginChallenge = try await api.post("auth/passkey/login/begin", authorized: false)
        try Self.requireTrustedPasskeys(rpID: challenge.options.publicKey.rpId)
        let credential = try await ceremony.assert(challenge.options.publicKey)
        // The assertion goes back only to the server that asked for it.
        guard origin == APIClient.originKey() else { throw SignInFlowError.serverChanged }
        let token: AuthToken = try await api.post(
            "auth/passkey/login/finish",
            body: PasskeyLoginFinishBody(session: challenge.session, credential: credential),
            authorized: false
        )
        try await completePasskeySignIn(with: token, origin: origin)
    }
}
