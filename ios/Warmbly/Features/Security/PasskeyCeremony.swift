import AuthenticationServices
import Foundation
import UIKit

// MARK: - Ceremony

/// Runs the system passkey sheet for server options and returns the JSON the server verifies; holds nothing.
@MainActor
final class PasskeyCeremony {
    enum Failure: LocalizedError, Equatable {
        case cancelled
        case unsupportedHost(String)
        case malformedOptions
        case malformedResponse
        case system(String)

        var errorDescription: String? {
            switch self {
            case .cancelled:
                "Passkey request cancelled."
            case let .unsupportedHost(host):
                "This server's passkeys belong to \(host), which this app can't use. Sign in another way."
            case .malformedOptions:
                "The server sent a passkey request this device can't read."
            case .malformedResponse:
                "The passkey didn't return a usable answer. Please try again."
            case let .system(message):
                message
            }
        }
    }

    /// One sheet per ceremony; a second request while it is open is refused.
    private let sheet = SystemAuthorization()

    /// Whether this build can use passkeys whose relying party is `host`.
    static func supports(host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return AppConfig.associatedWebHosts.contains(host)
    }

    // MARK: Registration

    func register(_ options: PasskeyCreationOptions) async throws -> PasskeyRegistrationJSON {
        guard let rpID = options.rp.id, !rpID.isEmpty else { throw Failure.malformedOptions }
        guard Self.supports(host: rpID) else { throw Failure.unsupportedHost(rpID) }
        guard let challenge = Self.data(options.challenge), let userID = Self.data(options.user.id) else {
            throw Failure.malformedOptions
        }
        let name = options.user.name ?? options.user.displayName ?? "Warmbly"
        let excluded = (options.excludeCredentials ?? []).compactMap { Self.data($0.id) }
        let verification = Self.verification(options.authenticatorSelection?.userVerification)

        let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
            .createCredentialRegistrationRequest(challenge: challenge, name: name, userID: userID)
        platform.userVerificationPreference = verification
        platform.excludedCredentials = excluded.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }

        let key = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
            .createCredentialRegistrationRequest(
                challenge: challenge,
                displayName: options.user.displayName ?? name,
                name: name,
                userID: userID
            )
        key.userVerificationPreference = verification
        let algorithms = (options.pubKeyCredParams ?? []).map { ASAuthorizationPublicKeyCredentialParameters(algorithm: ASCOSEAlgorithmIdentifier(rawValue: $0.alg)) }
        key.credentialParameters = algorithms.isEmpty ? [ASAuthorizationPublicKeyCredentialParameters(algorithm: .ES256)] : algorithms
        key.excludedCredentials = excluded.map {
            ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor(credentialID: $0, transports: ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport.allSupported)
        }
        key.residentKeyPreference = options.authenticatorSelection?.residentKey == "required" ? .required : .preferred

        let authorization = try await perform([platform, key])
        guard let credential = authorization.credential as? ASAuthorizationPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject
        else { throw Failure.malformedResponse }
        let isPlatform = credential is ASAuthorizationPlatformPublicKeyCredentialRegistration
        let id = Self.base64URL(credential.credentialID)
        return PasskeyRegistrationJSON(
            id: id,
            rawId: id,
            response: .init(
                clientDataJSON: Self.base64URL(credential.rawClientDataJSON),
                attestationObject: Self.base64URL(attestation),
                transports: isPlatform ? ["internal", "hybrid"] : []
            ),
            authenticatorAttachment: isPlatform ? "platform" : "cross-platform"
        )
    }

    // MARK: Assertion

    func assert(_ options: PasskeyRequestOptions) async throws -> PasskeyAssertionJSON {
        guard let rpID = options.rpId, !rpID.isEmpty else { throw Failure.malformedOptions }
        guard Self.supports(host: rpID) else { throw Failure.unsupportedHost(rpID) }
        guard let challenge = Self.data(options.challenge) else { throw Failure.malformedOptions }
        let allowed = (options.allowCredentials ?? []).compactMap { Self.data($0.id) }
        let verification = Self.verification(options.userVerification)

        let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
            .createCredentialAssertionRequest(challenge: challenge)
        platform.userVerificationPreference = verification
        platform.allowedCredentials = allowed.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }

        let key = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
            .createCredentialAssertionRequest(challenge: challenge)
        key.userVerificationPreference = verification
        key.allowedCredentials = allowed.map {
            ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor(credentialID: $0, transports: ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport.allSupported)
        }

        let authorization = try await perform([platform, key])
        guard let credential = authorization.credential as? ASAuthorizationPublicKeyCredentialAssertion,
              let authenticatorData = credential.rawAuthenticatorData,
              let signature = credential.signature
        else { throw Failure.malformedResponse }
        let isPlatform = credential is ASAuthorizationPlatformPublicKeyCredentialAssertion
        let id = Self.base64URL(credential.credentialID)
        let handle: Data? = credential.userID
        let userHandle = handle.flatMap { $0.isEmpty ? nil : Self.base64URL($0) }
        return PasskeyAssertionJSON(
            id: id,
            rawId: id,
            response: .init(
                clientDataJSON: Self.base64URL(credential.rawClientDataJSON),
                authenticatorData: Self.base64URL(authenticatorData),
                signature: Self.base64URL(signature),
                userHandle: userHandle
            ),
            authenticatorAttachment: isPlatform ? "platform" : "cross-platform"
        )
    }

    // MARK: Controller plumbing

    private func perform(_ requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
        do {
            return try await sheet.perform(requests)
        } catch SystemAuthSheet.Failure.alreadyOpen {
            throw Failure.system("A passkey request is already open.")
        } catch let failure as SystemAuthSheet.Failure {
            throw Failure.system(failure.errorDescription ?? "The passkey sheet couldn't open. Try again.")
        } catch is CancellationError {
            throw Failure.cancelled
        } catch {
            throw Self.failure(for: error)
        }
    }

    private static func failure(for error: Error) -> Failure {
        guard let auth = error as? ASAuthorizationError else { return .system(error.localizedDescription) }
        switch auth.code {
        case .canceled:
            return .cancelled
        case .notHandled, .notInteractive:
            return .system("No passkey for this account is available on this device.")
        default:
            return .system("This device couldn't complete the passkey request. Check that iCloud Keychain is on, then try again.")
        }
    }

    // MARK: Encoding

    private static func verification(_ raw: String?) -> ASAuthorizationPublicKeyCredentialUserVerificationPreference {
        switch raw {
        case "required": .required
        case "discouraged": .discouraged
        default: .preferred
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func data(_ base64URL: String) -> Data? {
        var text = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder > 0 { text += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: text)
    }
}
