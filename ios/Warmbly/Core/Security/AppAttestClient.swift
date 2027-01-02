import CryptoKit
import DeviceCheck
import Foundation

/// Proves an email sign-in comes from this app on a real device (App Attest),
/// which the server accepts in place of a captcha. One key per server.
actor AppAttestClient {
    /// The `app_attest` object sent with a protected auth call.
    struct Proof: Encodable, Sendable {
        let keyID: String
        let assertion: String
        let challenge: String

        enum CodingKeys: String, CodingKey {
            case keyID = "key_id"
            case assertion, challenge
        }
    }

    /// The request a proof is made for; the server checks it matches.
    enum Action: String, Sendable {
        case login
        case register
        case emailSignIn = "email_sign_in"
        case resetPassword = "reset_password"
        case resetPasswordConfirm = "reset_password_confirm"
    }

    enum Failure: LocalizedError {
        case unsupported

        var errorDescription: String? {
            "This device can't verify the app. Sign in with Apple or Google instead."
        }
    }

    private struct Challenge: Decodable { let challenge: String }

    private struct KeyBody: Encodable {
        let keyID: String
        let attestation: String
        let challenge: String

        enum CodingKeys: String, CodingKey {
            case keyID = "key_id"
            case attestation, challenge
        }
    }

    private let api: APIClient
    /// One registration per server, so a key made for one is never stored or used for another.
    private var registering: [String: Task<String, Error>] = [:]

    init(api: APIClient) {
        self.api = api
    }

    static var isSupported: Bool { DCAppAttestService.shared.isSupported }

    /// Keyed by the stored origin string, as keys saved by earlier builds are.
    private static func storageKey(_ server: String) -> String { "app_attest_key." + server }

    /// Signs a fresh challenge for `action` with this install's key for `server`, registering first if needed; never sent elsewhere.
    func proof(for action: Action, server: String = AppConfig.serverOrigin) async throws -> Proof {
        guard Self.isSupported else { throw Failure.unsupported }
        let origin = APIClient.originKey(for: server)
        return try await WorkspaceContext.$origin.withValue(origin) {
            let keyID = try await registeredKey(server: server, origin: origin)
            let challenge = try await fetchChallenge()
            let clientData = Data("warmbly-app-attest/v1\n\(action.rawValue)\n\(challenge)".utf8)
            do {
                let assertion = try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: Self.hash(clientData))
                return Proof(keyID: keyID, assertion: assertion.base64EncodedString(), challenge: challenge)
            } catch let error as DCError where error.code == .invalidKey {
                // The system dropped the key (a restore onto another device); the next proof makes a new one.
                forgetKey(server: server, keyID: keyID)
                throw error
            }
        }
    }

    /// Drops `server`'s stored key so the next proof registers anew; with `keyID`, only while that is still the stored key.
    func forgetKey(server: String = AppConfig.serverOrigin, keyID: String? = nil) {
        let key = Self.storageKey(server)
        if let keyID, UserDefaults.standard.string(forKey: key) != keyID { return }
        UserDefaults.standard.removeObject(forKey: key)
    }

    private func registeredKey(server: String, origin: String) async throws -> String {
        let key = Self.storageKey(server)
        if let keyID = UserDefaults.standard.string(forKey: key) { return keyID }
        if let running = registering[origin] { return try await running.value }
        let task = Task { try await WorkspaceContext.$origin.withValue(origin) { try await self.register() } }
        registering[origin] = task
        defer { if registering[origin] == task { registering[origin] = nil } }
        let keyID = try await task.value
        // Filed under the server it was attested with, whatever is configured now.
        UserDefaults.standard.set(keyID, forKey: key)
        return keyID
    }

    private func register() async throws -> String {
        let service = DCAppAttestService.shared
        let keyID = try await service.generateKey()
        let challenge = try await fetchChallenge()
        let attestation = try await service.attestKey(keyID, clientDataHash: Self.hash(Data(challenge.utf8)))
        let body = KeyBody(keyID: keyID, attestation: attestation.base64EncodedString(), challenge: challenge)
        let _: EmptyBody = try await api.post("auth/app-attest/keys", body: body, authorized: false)
        return keyID
    }

    private func fetchChallenge() async throws -> String {
        let response: Challenge = try await api.post("auth/app-attest/challenge", authorized: false)
        return response.challenge
    }

    private static func hash(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }
}
