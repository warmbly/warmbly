import Foundation

// MARK: - WebAuthn options as the server sends them (go-webauthn JSON)

/// `POST auth/passkey/register/begin`: the CredentialCreation envelope.
struct PasskeyCreationEnvelope: Decodable, Sendable {
    var publicKey: PasskeyCreationOptions
}

/// `POST auth/reauth/passkey/begin`: `{options: {publicKey}}`.
struct PasskeyReauthChallenge: Decodable, Sendable {
    var options: PasskeyRequestEnvelope
}

/// `POST auth/passkey/login/begin`: the session to hand back plus the assertion options.
struct PasskeyLoginChallenge: Decodable, Sendable {
    var session: String
    var options: PasskeyRequestEnvelope
}

struct PasskeyRequestEnvelope: Decodable, Sendable {
    var publicKey: PasskeyRequestOptions
}

struct PasskeyDescriptor: Decodable, Sendable {
    var id: String
    var transports: [String]?
}

struct PasskeyCreationOptions: Decodable, Sendable {
    struct RelyingParty: Decodable, Sendable {
        var id: String?
        var name: String?
    }

    struct UserEntity: Decodable, Sendable {
        var id: String
        var name: String?
        var displayName: String?
    }

    struct Parameter: Decodable, Sendable {
        var alg: Int
    }

    struct Selection: Decodable, Sendable {
        var residentKey: String?
        var userVerification: String?
    }

    var rp: RelyingParty
    var user: UserEntity
    var challenge: String
    var pubKeyCredParams: [Parameter]?
    var excludeCredentials: [PasskeyDescriptor]?
    var authenticatorSelection: Selection?
    var attestation: String?
}

struct PasskeyRequestOptions: Decodable, Sendable {
    var challenge: String
    var rpId: String?
    var allowCredentials: [PasskeyDescriptor]?
    var userVerification: String?
}

// MARK: - WebAuthn responses as the server reads them

/// `RegistrationResponseJSON`, every binary field base64url without padding.
struct PasskeyRegistrationJSON: Encodable, Sendable {
    struct Response: Encodable, Sendable {
        var clientDataJSON: String
        var attestationObject: String
        var transports: [String]
    }

    var id: String
    var rawId: String
    var type = "public-key"
    var response: Response
    var authenticatorAttachment: String?
    var clientExtensionResults: [String: String] = [:]
}

/// `AuthenticationResponseJSON`.
struct PasskeyAssertionJSON: Encodable, Sendable {
    struct Response: Encodable, Sendable {
        var clientDataJSON: String
        var authenticatorData: String
        var signature: String
        var userHandle: String?
    }

    var id: String
    var rawId: String
    var type = "public-key"
    var response: Response
    var authenticatorAttachment: String?
    var clientExtensionResults: [String: String] = [:]
}
