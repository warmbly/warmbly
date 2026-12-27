import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The read, write and operate gates on `/integrations`; write and operate use `canAct`, so a paused workspace refuses them.
enum IntegrationAccess {
    @MainActor static func canRead(_ session: SessionStore) -> Bool {
        !session.restricted && (session.can(.manageSettings) || session.can(.useIntegrations))
    }

    @MainActor static func canWrite(_ session: SessionStore) -> Bool {
        !session.restricted && session.canAct(.manageSettings)
    }

    @MainActor static func canOperate(_ session: SessionStore) -> Bool {
        !session.restricted && session.canAct(.useIntegrations)
    }
}

/// One credential a non-OAuth provider asks for, as the web connect dialog does.
struct IntegrationCredential {
    let key: String
    let label: String
    var secret = true
    var required = true
    var placeholder = ""
    var helper = ""
}

/// Provider facts the catalog does not carry; the catalog stays the source of what exists.
enum IntegrationProviders {
    static let inbound: Set<String> = ["calendly", "cal_com", "clay"]
    static let automationTools: Set<String> = ["zapier", "make", "n8n"]
    /// Connections whose deliveries `POST /connections/:id/test` can fire.
    static let testable: Set<String> = ["slack", "discord", "zapier", "make", "n8n"]
    /// Booking providers whose inbound URL can be rotated and signed.
    static let bookings: Set<String> = ["calendly", "cal_com"]
    /// Providers with their own native home, built by the provider feature.
    static let specialties: Set<String> = ["salesforce", "apollo", "clay", "companyenrich"]
    /// HubSpot and Pipedrive are configured as the workspace CRM.
    static let crm: Set<String> = ["hubspot", "pipedrive"]

    static func credentials(_ provider: String) -> [IntegrationCredential] {
        switch provider {
        case "companyenrich":
            [.init(key: "api_key", label: "CompanyEnrich API key", helper: "Copy your API key from app.companyenrich.com. Connecting checks your key for free; research and enrichment requests can use credits.")]
        case "apollo":
            [.init(key: "api_key", label: "Apollo API key", helper: "Settings, Integrations, API in Apollo. Use a master key, or one with access to lists, contact search and people enrichment. It is checked before it is saved.")]
        case "google_places":
            [.init(key: "api_key", label: "Google Maps Platform API key", helper: "Google Cloud console, APIs and services, Credentials. Enable Places API (New) for the key. One small search checks it before it is saved.")]
        case "foursquare":
            [.init(key: "api_key", label: "Foursquare service key", helper: "Foursquare developer console, your project, Service API keys. One small search checks it before it is saved.")]
        case "outscraper":
            [.init(key: "api_key", label: "Outscraper API key", helper: "Outscraper, Profile, API token. Searches and the email lookup are billed to your Outscraper balance.")]
        case "jina":
            [.init(key: "api_key", label: "Jina AI API key", helper: "From jina.ai, in the API key section. Reads and searches are billed to your Jina account.")]
        case "cleanmylist":
            [.init(key: "api_key", label: "CleanMyList API key", helper: "App, API keys in CleanMyList. Verify your account email first. Connecting is free; checks use your plan allowance, then credits.")]
        case "mailveri":
            [.init(key: "api_key", label: "MailVeri API key", helper: "Dashboard, API Keys in MailVeri. The key is checked for free before it is saved; one credit is spent per address verified, and unknown results are free.")]
        case "millionverifier":
            [.init(key: "api_key", label: "MillionVerifier API key", helper: "API, API key in your MillionVerifier account. The key is checked before it is saved; one credit is spent per address verified.")]
        case "close":
            [.init(key: "workspace", label: "Organization", secret: false, required: false, placeholder: "Acme"),
             .init(key: "api_token", label: "Close API key", helper: "Settings, Developer, API Keys in Close.")]
        case "discord":
            [.init(key: "server", label: "Server name", secret: false, required: false, placeholder: "Acme"),
             .init(key: "webhook_url", label: "Channel webhook URL", helper: "Edit Channel, Integrations, Webhooks, New Webhook, Copy URL.")]
        default: []
        }
    }

    static func nextStep(_ provider: String, name: String) -> String {
        switch provider {
        case "slack": "Mention @Warmbly in any channel or message it to ask about your outreach. Pick where notifications and inbox replies go in its settings."
        case "hubspot", "pipedrive": "Finish the CRM setup: what syncs, and in which direction."
        case "salesforce": "Finish the setup: sync rules, field mapping and the first import."
        case "apollo": "Import your first Apollo list, or enrich contacts you already have."
        case "google_places", "foursquare", "outscraper": "Open the Lead finder and pick \(name) as the source."
        case "companyenrich": "Research companies and people, or fill empty fields on an existing contact."
        case "jina": "Enrich leads in the Lead finder; blocked sites are read through Jina Reader."
        case "discord": "Choose which Warmbly events post to the channel."
        default: "Next, choose what \(name) receives from Warmbly."
        }
    }

    static func symbol(category: String) -> String {
        switch category {
        case "crm": "person.crop.rectangle.stack"
        case "automation": "gearshape.2"
        case "notifications": "bell.badge"
        case "meetings": "calendar"
        case "data": "cylinder.split.1x2"
        case "verification": "checkmark.seal"
        case "ai": "sparkles"
        default: "puzzlepiece.extension"
        }
    }

    static func categoryName(_ category: String) -> String {
        switch category {
        case "crm": "CRM"
        case "ai": "AI"
        case "": "Other"
        default: category.workspaceLabel
        }
    }

    static let categoryOrder = ["crm", "automation", "notifications", "meetings", "data", "verification", "ai", "other"]

    static let eventLabels: [String: String] = [
        "campaign.reply_received": "Prospect replies",
        "contact.created": "Contact created",
        "form.submitted": "Form submitted",
        "campaign.email_bounced": "Email bounces",
        "campaign.unsubscribed": "Contact unsubscribes",
        "warmup.health_changed": "Warmup health changes",
        "deliverability.complaint": "Spam complaint",
        "meeting.booked": "Meeting booked",
        "meeting.rescheduled": "Meeting rescheduled",
        "meeting.canceled": "Meeting canceled",
        "campaign.action": "Launched by a campaign step",
        "inbound.webhook": "Inbound webhook"
    ]

    static func eventName(_ event: String) -> String {
        eventLabels[event] ?? event.replacingOccurrences(of: ".", with: " · ").workspaceLabel
    }

    static func actionName(_ action: String) -> String {
        action.replacingOccurrences(of: ".", with: " · ").workspaceLabel
    }

    /// Credential connections are keyed by label, so another account needs its own.
    static func freeLabel(_ name: String, taken: [String]) -> String {
        let used = Set(taken)
        if !used.contains(name) { return name }
        var n = 2
        while used.contains("\(name) \(n)") { n += 1 }
        return "\(name) \(n)"
    }

    /// Accepts `acme.my.salesforce.com` or a pasted URL; returns the bare host or "".
    static func salesforceHost(_ raw: String) -> String {
        var host = raw.trimmedField.lowercased()
        for prefix in ["https://", "http://"] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else { return "" }
        return host
    }
}

/// How a connection reads at a glance.
struct IntegrationStatus {
    let title: String
    let color: Color
    let symbol: String

    init(_ connection: WorkspaceDocument) {
        let read = Self.read(connection)
        title = read.0
        color = read.1
        symbol = read.2
    }

    private static func read(_ connection: WorkspaceDocument) -> (String, Color, String) {
        switch connection.text("status") {
        case "reauth_required": return ("Needs reconnecting", WTheme.warning, "exclamationmark.arrow.circlepath")
        case "disconnected": return ("Disconnected", WTheme.paused, "bolt.slash")
        case "pending", "authorizing": return ("Waiting for approval", WTheme.paused, "hourglass")
        case "degraded": return ("Degraded", WTheme.warning, "exclamationmark.triangle")
        default:
            if connection.text("health") == "down" { return ("Not responding", WTheme.negative, "xmark.octagon") }
            if connection.text("health") == "degraded" || !connection.text("last_error").isEmpty {
                return ("Degraded", WTheme.warning, "exclamationmark.triangle")
            }
            return ("Connected", WTheme.positive, "checkmark.circle")
        }
    }
}

enum IntegrationText {
    static func date(_ raw: String) -> String {
        guard let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw)) else { return raw }
        return date.formatted(.relative(presentation: .named))
    }

    /// A secret copied here stays on this device and clears itself after two minutes.
    @MainActor static func copySecret(_ value: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: value]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
    }
}

/// Provider consent in the system sheet; its start request must carry `via.query` from `WorkspaceOAuth.prepareReturn()`.
enum IntegrationOAuth {
    @MainActor
    static func connect(_ api: APIClient, start: WorkspaceValue, via: WorkspaceOAuth.Return) async throws -> WorkspaceDocument {
        let answer = start.record
        guard let url = URL(string: answer.text("url")), url.scheme?.lowercased() == "https" else {
            throw WorkspaceIssue("The provider didn't return a sign-in address. Try again.")
        }
        let state = answer.text("state", stateIn(url))
        let code = try await WorkspaceOAuth.authorize(url: url, state: state, source: "integration", via: via)
        let finished = try await api.change(.post, "integrations/oauth/finish", ["code": .string(code), "state": .string(state)])
        return finished.record
    }

    static func stateIn(_ url: URL) -> String {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
    }
}

/// The catalog and connections, read side by side; each keeps its last rows for this scope when its own refresh fails.
@MainActor @Observable
final class IntegrationDirectory {
    private(set) var catalog: [WorkspaceDocument] = []
    private(set) var connections: [WorkspaceDocument] = []
    private(set) var catalogLoaded = false
    private(set) var connectionsLoaded = false
    private(set) var catalogIssue: String?
    private(set) var connectionsIssue: String?
    private var scope: String?
    private var generation = 0

    var loaded: Bool { catalogLoaded }
    var issue: String? { catalogIssue ?? connectionsIssue }

    private struct Failure: Error, Sendable { let message: String; var cancelled = false }

    func load(_ api: APIClient, scope: String) async {
        if scope != self.scope {
            catalog = []; connections = []; catalogLoaded = false; connectionsLoaded = false; self.scope = scope
        }
        generation += 1
        let mine = generation
        catalogIssue = nil
        connectionsIssue = nil
        async let catalogRead = Self.read(api, "integrations/catalog", key: "catalog")
        async let connectionRead = Self.read(api, "integrations/connections", key: "connections")
        let (c, k) = await (catalogRead, connectionRead)
        guard !Task.isCancelled, mine == generation, scope == self.scope else { return }
        switch c {
        case let .success(rows): catalog = rows; catalogLoaded = true
        case let .failure(failure): if !failure.cancelled { catalogIssue = failure.message }
        }
        switch k {
        case let .success(rows): connections = rows; connectionsLoaded = true
        case let .failure(failure): if !failure.cancelled { connectionsIssue = failure.message }
        }
    }

    private nonisolated static func read(_ api: APIClient, _ path: String, key: String) async -> Result<[WorkspaceDocument], Failure> {
        do {
            let answer: WorkspaceValue = try await api.get(path)
            return .success(answer.record.rows(key))
        } catch is CancellationError {
            return .failure(Failure(message: "", cancelled: true))
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
    }

    func entry(_ provider: String) -> WorkspaceDocument? {
        catalog.first { $0.text("provider") == provider }
    }

    func connections(for provider: String) -> [WorkspaceDocument] {
        connections.filter { $0.text("provider") == provider }
    }
}

struct IntegrationGlyph: View {
    let name: String
    let category: String
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: IntegrationProviders.symbol(category: category))
            .font(.system(size: size * 0.45, weight: .medium))
            .foregroundStyle(WTheme.accentDeep)
            .frame(width: size, height: size)
            .background(WTheme.accentSoft, in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}

/// A value shown once: copy it now, it is not shown again.
struct IntegrationRevealedValue: View {
    let title: String
    let value: String
    var footer = ""
    @State private var copied = false

    var body: some View {
        Section {
            SensitiveValueText(value: value).font(.footnote.monospaced())
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                IntegrationText.copySecret(value)
                copied = true
            }
            .buttonStyle(.borderless)
        } header: {
            Text(title)
        } footer: {
            if !footer.isEmpty { Text(footer) }
        }
    }
}
