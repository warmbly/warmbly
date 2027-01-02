import Foundation

// Where mailboxes come from besides one typed login: admin grants over a whole
// Google Workspace domain or Microsoft 365 organization, inbox vendor accounts,
// file imports, and the background import job each of them starts.

/// `GET /emails/grants/config`: which admin connections this instance can make.
struct MailboxGrantConfig: Decodable, Sendable {
    var googleEnabled: Bool
    var microsoftEnabled: Bool
    var googleMissing: [String]?
    var microsoftMissing: [String]?
    /// The service account a super admin authorizes for domain-wide delegation.
    var googleClientID: String?
    var googleScopes: [String]?
    /// False when only grants already recorded can be proved again.
    var googleNewGrants: Bool?
    /// The per-mailbox sign-in client a Workspace admin marks Trusted.
    var googleMailboxClientID: String?

    enum CodingKeys: String, CodingKey {
        case googleEnabled = "google_enabled"
        case microsoftEnabled = "microsoft_enabled"
        case googleMissing = "google_missing"
        case microsoftMissing = "microsoft_missing"
        case googleClientID = "google_client_id"
        case googleScopes = "google_scopes"
        case googleNewGrants = "google_new_grants"
        case googleMailboxClientID = "google_mailbox_client_id"
    }

    func enabled(_ provider: GrantProvider) -> Bool {
        provider == .google ? googleEnabled : microsoftEnabled
    }

    func missing(_ provider: GrantProvider) -> [String] {
        (provider == .google ? googleMissing : microsoftMissing) ?? []
    }
}

enum GrantProvider: String, Codable, Sendable {
    case google, microsoft

    var label: String { self == .google ? "Google" : "Microsoft" }
    var mark: MailboxBrand.Mark { self == .google ? .google : .microsoft }
}

/// One administrator's grant over a domain or tenant.
struct MailboxGrant: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var provider: GrantProvider
    var tenant: String
    var adminEmail: String?
    var domains: [String]?
    var status: String
    var lastError: String?
    var mailboxes: Int?
    var verifiedAt: Date?
    /// Made by the store for a bought domain; its admin address is one of its mailboxes.
    var purchased: Bool?
    /// Proved by the tenant's administrator, so domains added to it later are covered too; nil on an older server.
    var coversTenant: Bool?

    enum CodingKeys: String, CodingKey {
        case id, provider, tenant, domains, status, mailboxes, purchased
        case coversTenant = "covers_tenant"
        case adminEmail = "admin_email"
        case lastError = "last_error"
        case verifiedAt = "verified_at"
    }

    var isActive: Bool { status == "active" }

    /// The Google domain, or the Microsoft tenant's domains.
    var name: String {
        if provider == .google { return tenant }
        let list = domains ?? []
        return list.isEmpty ? tenant : list.joined(separator: ", ")
    }
}

/// One account in a granted domain's directory.
struct GrantDirectoryUser: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var email: String
    var name: String
    var enabled: Bool
    var connected: Bool
    var upgrade: Bool?

    /// Connected already, or suspended in the directory.
    var selectable: Bool { enabled && !connected }
}

/// `POST /emails/grants/:id/connect` body.
struct GrantConnectBody: Encodable {
    struct Settings: Encodable { var warmup: Bool? }
    struct Options: Encodable {
        var onExisting = "update"
        var settings: Settings

        enum CodingKeys: String, CodingKey {
            case onExisting = "on_existing"
            case settings
        }
    }

    var userIDs: [String]
    var options: Options

    enum CodingKeys: String, CodingKey {
        case userIDs = "user_ids"
        case options
    }
}

/// `GET /emails/imports/:id`: a background connect the backend works row by row.
struct MailboxImportJob: Decodable, Sendable, Equatable {
    struct Cause: Decodable, Sendable, Equatable, Hashable {
        var cause: String
        var title: String
        var fix: String
        var count: Int
    }

    var id: String
    var status: String
    var total: Int
    var counts: [String: Int]
    var causes: [Cause]?

    var isRunning: Bool { status == "running" }

    func count(_ key: String) -> Int { counts[key] ?? 0 }

    /// Rows that have reached an outcome.
    var finished: Int {
        ["connected", "updated", "skipped", "failed", "needs_signin", "cancelled"].reduce(0) { $0 + count($1) }
    }
}

/// `POST /auth/reauth` body: a password or a two-factor code.
struct ReauthBody: Encodable {
    var password: String?
    var code: String?
}

/// `GET /auth/reauth/methods`: the ways this account can confirm a recent sign-in.
struct ReauthMethods: Decodable, Sendable {
    var password: Bool
    var totp: Bool
    var passkey: Bool
    /// Linked identities the server can verify a native ID token for ("apple", "google").
    var nativeProviders: [String]

    enum CodingKeys: String, CodingKey {
        case password, totp, passkey
        case nativeProviders = "native_providers"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        password = try c.decodeIfPresent(Bool.self, forKey: .password) ?? false
        totp = try c.decodeIfPresent(Bool.self, forKey: .totp) ?? false
        passkey = try c.decodeIfPresent(Bool.self, forKey: .passkey) ?? false
        nativeProviders = try c.decodeIfPresent([String].self, forKey: .nativeProviders) ?? []
    }
}

/// `POST /auth/reauth/native/begin`: the single-use nonce the provider signs into its ID token.
struct ReauthNativeBegin: Decodable, Sendable {
    var nonce: String
}

/// `POST /auth/reauth/native` body.
struct ReauthNativeBody: Encodable {
    var provider: String
    var idToken: String
    /// Apple's, so an account deletion can revoke the sign-in there.
    var authorizationCode: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case idToken = "id_token"
        case authorizationCode = "authorization_code"
    }
}

// MARK: - Inbox vendors (`/emails/vendors`)

struct VendorField: Decodable, Sendable, Hashable {
    var key: String
    var label: String
    var secret: Bool
    var required: Bool
    var help: String?
}

/// A vendor the backend can read mailboxes from.
struct VendorCatalogEntry: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var label: String
    var website: String?
    var keyHelpURL: String?
    var fields: [VendorField]
    /// Connected by approving a link on the vendor's site, with no key (GraphKit).
    var link: Bool?
    /// Can sign in again as its Google mailboxes, so they reconnect in place.
    var signsIn: Bool?

    enum CodingKeys: String, CodingKey {
        case id, label, website, fields, link
        case keyHelpURL = "key_help_url"
        case signsIn = "signs_in"
    }

    init(id: String, label: String, website: String?, keyHelpURL: String?, fields: [VendorField], link: Bool? = nil, signsIn: Bool? = nil) {
        self.id = id
        self.label = label
        self.website = website
        self.keyHelpURL = keyHelpURL
        self.fields = fields
        self.link = link
        self.signsIn = signsIn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        website = try c.decodeIfPresent(String.self, forKey: .website)
        keyHelpURL = try c.decodeIfPresent(String.self, forKey: .keyHelpURL)
        // A link vendor sends no fields at all.
        fields = try c.decodeIfPresent([VendorField].self, forKey: .fields) ?? []
        link = try c.decodeIfPresent(Bool.self, forKey: .link)
        signsIn = try c.decodeIfPresent(Bool.self, forKey: .signsIn)
    }

    var isLink: Bool { link == true }
}

/// A vendor account the workspace imports from. Its key never leaves the server.
struct VendorConnection: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var vendor: String
    var label: String
    var status: String
    var lastError: String?
    var mailboxes: Int?
    /// A linked GraphKit workspace imports its new mailboxes as they appear.
    var autoAdd: Bool?
    /// Made from an agency's account; only the agency updates its key.
    var agencyConnectionID: String?
    /// A GraphKit link with its own partner account, relinked by its id; absent for the original organization-wide link.
    var graphkitAccount: Bool?

    enum CodingKeys: String, CodingKey {
        case id, vendor, label, status, mailboxes
        case lastError = "last_error"
        case autoAdd = "auto_add"
        case agencyConnectionID = "agency_connection_id"
        case graphkitAccount = "graphkit_account"
    }

    var isActive: Bool { status != "invalid" }
    var isLinked: Bool { vendor.lowercased() == "graphkit" }
}

struct VendorMailbox: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var email: String
    var name: String
    var provider: String?
    var status: String?
    var workspace: String?
    var connected: Bool
    var domain: String?
    /// The domain's administrator mailbox: left out of select-all, importable when picked.
    var admin: Bool?
    /// The vendor is still authorizing Warmbly on it; it connects once that finishes.
    var authorizing: Bool?
}

/// `POST /emails/vendors` body.
struct CreateVendorBody: Encodable {
    var vendor: String
    var label: String
    var fields: [String: String]
}

/// `PATCH /emails/vendors/:id` body: a replacement key.
struct UpdateVendorBody: Encodable {
    var fields: [String: String]
}

/// `POST /emails/vendors/:id/import` body.
struct VendorImportBody: Encodable {
    var mailboxIDs: [String]
    var options: GrantConnectBody.Options

    enum CodingKeys: String, CodingKey {
        case mailboxIDs = "mailbox_ids"
        case options
    }
}

// MARK: - File import (`/emails/imports`)

/// `POST /emails/imports/preview`: what importing a file would do, writing nothing.
struct MailboxImportPreview: Decodable, Sendable {
    struct Summary: Decodable, Sendable, Equatable {
        var total: Int
        var ready: Int
        var needsSignin: Int
        var invalid: Int
        var existing: Int
        var duplicate: Int

        enum CodingKeys: String, CodingKey {
            case total, ready, invalid, existing, duplicate
            case needsSignin = "needs_signin"
        }
    }

    /// One column as the server read it. Samples of a secret column arrive masked.
    struct Column: Decodable, Sendable, Hashable, Identifiable {
        var index: Int
        var header: String?
        var samples: [String]?
        var secret: Bool?
        var field: String?
        /// saved, user, vendor, alias, shape, jev or none.
        var source: String?
        var confidence: Double?

        var id: Int { index }
    }

    /// Up to the first 100 rows, as each would land.
    struct Row: Decodable, Sendable, Hashable, Identifiable {
        var line: Int
        var email: String?
        var mailHost: String?
        var authMethod: String?
        /// ready, needs_signin, invalid, existing or duplicate.
        var status: String
        var cause: String?
        var problem: String?

        var id: Int { line }

        enum CodingKeys: String, CodingKey {
            case line, email, status, cause, problem
            case mailHost = "mail_host"
            case authMethod = "auth_method"
        }
    }

    /// The tracking host a domain's mailboxes can use, for a later per-domain choice.
    struct Tracking: Decodable, Sendable, Hashable {
        var host: String
        /// active, found or suggested.
        var status: String?
        var cnameTarget: String?

        enum CodingKeys: String, CodingKey {
            case host, status
            case cnameTarget = "cname_target"
        }
    }

    /// A domain's existing root redirect, for a later per-domain choice.
    struct Redirect: Decodable, Sendable, Hashable {
        var targetURL: String?
        var verified: Bool?

        enum CodingKeys: String, CodingKey {
            case verified
            case targetURL = "target_url"
        }
    }

    struct Domain: Decodable, Sendable, Hashable {
        var domain: String
        var mailHost: String?
        var label: String?
        var rows: Int
        var passwordAuth: String?
        var appPasswordURL: String?
        var source: String? = nil
        var tracking: Tracking? = nil
        var redirect: Redirect? = nil
        /// The inbox vendor account holding the domain, when one does.
        var vendorDomain: MailboxImportVendorDomain? = nil

        enum CodingKeys: String, CodingKey {
            case domain, label, rows, source, tracking, redirect
            case vendorDomain = "vendor_domain"
            case mailHost = "mail_host"
            case passwordAuth = "password_auth"
            case appPasswordURL = "app_password_url"
        }
    }

    struct Issue: Decodable, Sendable, Hashable {
        var cause: String
        var title: String
        var fix: String
        var count: Int
        /// Up to 50 line numbers the cause applies to.
        var lines: [Int]? = nil
    }

    struct Vendor: Decodable, Sendable {
        var id: String
        var label: String
    }

    var format: String?
    var hasHeader: Bool?
    var vendor: Vendor?
    var mapping: [String: String]?
    var summary: Summary
    var domains: [Domain]?
    var issues: [Issue]?
    var columns: [Column]? = nil
    /// The mapping came from one this workspace saved for the same headers.
    var savedMapping: Bool? = nil
    var rows: [Row]? = nil
    var allowance: MailboxAllowance? = nil
    var maxRows: Int? = nil

    enum CodingKeys: String, CodingKey {
        case format, vendor, mapping, summary, domains, issues, columns, rows, allowance
        case hasHeader = "has_header"
        case savedMapping = "saved_mapping"
        case maxRows = "max_rows"
    }

    /// The file names a password for every row, or the import needs one shared.
    var mapsPassword: Bool {
        (mapping ?? [:]).values.contains { MailboxImportField.secrets.contains($0) }
    }
}

/// A sending domain held by an inbox vendor account, with what its API can do for it.
struct MailboxImportVendorDomain: Decodable, Sendable, Hashable {
    var vendor: String
    var forwarding: String?
    var canForward: Bool?
    var forwardingReviewed: Bool?
    var canDNS: Bool?
    var dnsTypes: [String]?

    enum CodingKeys: String, CodingKey {
        case vendor, forwarding
        case canForward = "can_forward"
        case forwardingReviewed = "forwarding_reviewed"
        case canDNS = "can_dns"
        case dnsTypes = "dns_types"
    }
}

/// What one import may hold: the server refuses more rows, and more domains in either choice map.
enum MailboxImportLimits {
    static let maxRows = 5000
    static let maxDomainChoices = 500

    /// Why a selection can't be sent as one import, or nil.
    static func selectionIssue(_ count: Int) -> String? {
        count > maxRows ? "One import takes up to 5,000 mailboxes. \(count.formatted()) are picked, so pick fewer and import the rest after." : nil
    }
}

/// The `options` JSON field of a file preview.
struct FileImportOptions: Encodable {
    var hasHeader: Bool?
    var sharedPassword: String?
    var onExisting: String?
    var saveMapping: Bool?
    var settings: GrantConnectBody.Settings?

    enum CodingKeys: String, CodingKey {
        case settings
        case hasHeader = "has_header"
        case sharedPassword = "shared_password"
        case onExisting = "on_existing"
        case saveMapping = "save_mapping"
    }
}

// MARK: - Warmbly Cloud (`/cloud-link/workspace-mailboxes`)

/// A mailbox connected on the linked Warmbly Cloud workspace, ready to adopt here.
struct CloudWorkspaceMailbox: Decodable, Identifiable, Sendable, Hashable {
    var id: String
    var email: String
    var name: String
    var provider: String
    var status: String?
}

// MARK: - Sign-in (`/emails/onboarding/oauth/*`, `/emails/:id/signin`)

/// The provider a per-mailbox sign-in goes to, as the onboarding routes name it.
enum MailboxOAuthProvider: String, Sendable, Hashable {
    case gmail, outlook

    var label: String { self == .gmail ? "Google" : "Microsoft" }
    var mark: MailboxBrand.Mark { self == .gmail ? .google : .microsoft }
}

/// `POST /emails/onboarding/oauth/start` and `/oauth/reauth/:id`.
struct MailboxOAuthStart: Decodable, Sendable {
    var url: String
    var state: String
    /// Microsoft only: where an administrator approves sign-in for the whole organization.
    var adminConsentURL: String?

    enum CodingKeys: String, CodingKey {
        case url, state
        case adminConsentURL = "admin_consent_url"
    }
}

/// `GET /emails/:id/signin`: how a mailbox signs in and what it can switch to.
struct MailboxSigninInfo: Decodable, Sendable {
    struct Options: Decodable, Sendable {
        struct Google: Decodable, Sendable {
            var clientID: String
            enum CodingKeys: String, CodingKey { case clientID = "client_id" }
        }
        struct Vendor: Decodable, Sendable {
            var connectionID: String
            var vendor: String
            var label: String
            enum CodingKeys: String, CodingKey {
                case vendor, label
                case connectionID = "connection_id"
            }
        }
        struct Grant: Decodable, Sendable {
            var id: String
            var domain: String
        }

        var googleSignin: Google?
        var appPassword: Bool?
        var vendor: Vendor?
        var grant: Grant?

        enum CodingKeys: String, CodingKey {
            case vendor, grant
            case googleSignin = "google_signin"
            case appPassword = "app_password"
        }
    }

    struct Switch: Decodable, Sendable {
        var status: String
        var message: String?
        var automatic: Bool?
        var at: Date?
    }

    /// "google_signin", "google_grant", "app_password" or "other".
    var method: String
    var fullMailAccess: Bool?
    var personal: Bool?
    /// Warmbly Cloud holds the sign-in.
    var managed: Bool?
    var options: Options?
    var autoSwitch: Bool?
    var `switch`: Switch?

    enum CodingKeys: String, CodingKey {
        case method, personal, managed, options
        case fullMailAccess = "full_mail_access"
        case autoSwitch = "auto_switch"
        case `switch`
    }
}

/// `POST /emails/onboarding/app-password/:id` body.
struct AppPasswordSwitchBody: Encodable {
    var appPassword: String
    enum CodingKeys: String, CodingKey { case appPassword = "app_password" }
}

/// `PUT /emails/onboarding/smtp-imap/:id` body: replacement logins, account fields unchanged.
struct MailboxCredentialsBody: Encodable {
    var smtp: MailboxServerCredentials
    var imap: MailboxServerCredentials
}

/// `POST /emails/onboarding/oauth/finish` body.
struct MailboxOAuthFinishBody: Encodable {
    var code: String
    var state: String
}

/// `POST /emails/onboarding/oauth/start` body. No `return`: the callback hands off to `warmbly://email-oauth`.
struct MailboxOAuthStartBody: Encodable {
    var provider: String
    var loginHint: String?
    enum CodingKeys: String, CodingKey {
        case provider
        case loginHint = "login_hint"
    }
}

// MARK: - Grant setup (`/emails/grants/*`)

/// `POST /emails/grants/google/start`: a sign-in as the administrator, or the DNS record that proves the domain.
struct GoogleGrantStart: Decodable, Sendable {
    /// "signin" or "dns".
    var method: String
    var url: String?
    var state: String?
    var txtName: String
    var txtValue: String

    enum CodingKeys: String, CodingKey {
        case method, url, state
        case txtName = "txt_name"
        case txtValue = "txt_value"
    }
}

/// `POST /emails/grants/google/finish` body: a sign-in's code and state, or the domain proved by DNS.
struct GoogleGrantFinishBody: Encodable {
    var state: String?
    var code: String?
    var domain: String?
    var adminEmail: String?

    enum CodingKeys: String, CodingKey {
        case state, code, domain
        case adminEmail = "admin_email"
    }
}

/// `POST /emails/grants/microsoft/start`.
struct MicrosoftGrantStart: Decodable, Sendable {
    var url: String
    var state: String
}

/// `POST /emails/grants/microsoft/consent-links`: a single-use link, or `consented` when the tenant already approved.
struct MicrosoftConsentLink: Decodable, Sendable {
    var url: String?
    var expiresAt: Date?
    var consented: Bool?

    enum CodingKeys: String, CodingKey {
        case url, consented
        case expiresAt = "expires_at"
    }
}

/// `POST /emails/grants/{google,microsoft}/finish` body for a returned sign-in.
struct GrantCodeBody: Encodable {
    var state: String
    var code: String
}

/// `GET /emails/grants/migration`: mailboxes still on per-mailbox Google sign-in, by domain.
struct SigninMigrationGroup: Decodable, Sendable, Identifiable {
    struct Mailbox: Decodable, Sendable, Identifiable, Hashable {
        var id: String
        var email: String
        var name: String
        var status: String
        var vendorConnectionID: String?
        var vendor: String?

        enum CodingKeys: String, CodingKey {
            case id, email, name, status, vendor
            case vendorConnectionID = "vendor_connection_id"
        }
    }

    var domain: String
    /// "workspace" moves onto an administrator's grant, "personal" onto an app password.
    var kind: String
    var grantID: String?
    var mailboxes: [Mailbox]

    var id: String { domain }

    enum CodingKeys: String, CodingKey {
        case domain, kind, mailboxes
        case grantID = "grant_id"
    }
}

/// `POST /emails/vendors/:id/reconnect` body.
struct VendorReconnectBody: Encodable {
    var emailAccountIDs: [String]
    enum CodingKeys: String, CodingKey { case emailAccountIDs = "email_account_ids" }
}

// MARK: - Workspace sign-in apps (`/emails/oauth-apps`)

/// A workspace's own Google or Microsoft client. The secret never leaves the server.
struct MailboxOAuthApp: Decodable, Sendable, Identifiable, Hashable {
    var id: String
    /// "gmail" or "outlook".
    var provider: String
    var clientID: String
    var hasSecret: Bool?
    var appName: String?
    var redirectURL: String?
    var customRedirect: Bool?
    var mailboxes: Int?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, provider, mailboxes
        case clientID = "client_id"
        case hasSecret = "has_secret"
        case appName = "app_name"
        case redirectURL = "redirect_url"
        case customRedirect = "custom_redirect"
        case updatedAt = "updated_at"
    }
}

struct MailboxOAuthAppList: Decodable, Sendable {
    var data: [MailboxOAuthApp]
    /// The callback each provider's client must register, by provider.
    var callbacks: [String: String]?
}

/// `PUT /emails/oauth-apps/:provider` body; an empty secret keeps the stored one.
struct MailboxOAuthAppBody: Encodable {
    var clientID: String
    var clientSecret: String
    var appName: String
    var redirectURL: String

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case appName = "app_name"
        case redirectURL = "redirect_url"
    }
}
