import Foundation

/// A place a link, push or screen can open; values are data only, shape-checked and never executed or sent.
enum AppRoute: Hashable, Sendable {
    // Workspace content, opened in the workspace the request is bound to.
    case inbox
    case thread(key: String, mailboxID: String? = nil)
    case campaigns
    /// One campaign; a section opens that part of it once, only from a trusted link and under its own gate.
    case campaign(id: String, section: CampaignLinkSection = .overview)
    case contacts
    case contact(id: String)
    case mailboxes
    case mailbox(id: String, tab: MailboxDetailTab = .overview)
    case mailboxResources
    case vendorImport(connectionID: String, organizationID: String)
    case automations
    case automation(id: String)
    case forms
    case form(id: String, tab: FormTab = .build)
    case placement
    case placementTest(id: String)
    case placementBatch(id: String)
    case domains
    /// Purchased store domains, read only (renewal and auto-renew are not changed from a link).
    case storeDomains
    /// One past store order, read only.
    case storeOrder(id: String)
    /// The past orders list, read only; never the buy flow.
    case storeOrders
    case integrations
    /// One integration connection, read first by id; opening it syncs, signs in and changes nothing.
    case integrationConnection(id: String)
    /// A provider's own page (`ConnectorProvider.all`) for one connection, read first by id.
    case integrationProvider(slug: String, id: String)
    /// A published community app listing; viewing it installs and approves nothing.
    case communityApp(slug: String)
    /// A CRM provider's home (`IntegrationProviders.crm`) in the directory; opening it connects nothing.
    case integrationEntry(provider: String)
    case social
    case socialThread(id: String)
    case reports
    /// One client report; opening it creates, shares and sends nothing.
    case report(id: String)
    case analytics
    /// The analytics browser opened on its Deliverability section; workspace-wide, so full access only.
    case deliverability
    case deals, tasks, meetings
    case deal(id: String)
    case task(id: String)
    /// One contact segment.
    case segment(id: String)
    /// One reply template.
    case template(id: String)
    case agency
    /// One agency page, opened once in the chosen agency's own screen.
    case agencyPage(AgencyLinkPage)
    case settings(SettingsDestination)
    /// The team page on one tab; a tab the member can't see opens Members.
    case team(WorkspaceTeamView.Tab)
    case assistant(sessionID: String)
    /// A workspace tool page, opened under the tool's own gate (`WorkspaceTool.available`).
    case tool(WorkspaceTool)
    /// A workspace settings page with no tool of its own.
    case workspacePage(WorkspaceSubpage)
    /// One business in Lead finder; reading it finds, enriches and charges nothing.
    case lead(id: String)

    // Account-level reviews; each screen has its own explicit confirmation.
    case slackLink(code: String)
    case oauthReview(params: [String: String])
    case cliReview(code: String)
    /// An emailed invitation. Signed out it opens the invitation sheet; signed in, the account's invitations.
    case invitation(link: String)
    /// An emailed reset link, kept whole because its secret sits in the fragment. Never logged or stored.
    case passwordReset(link: String)

    enum Scope { case account, workspace }

    var scope: Scope {
        switch self {
        case .slackLink, .oauthReview, .cliReview, .invitation, .passwordReset: .account
        case let .settings(destination): destination.isPersonal ? .account : .workspace
        default: .workspace
        }
    }

    /// Routes the signed-out app may hold across a sign-in (the verified invitation and reset flows only).
    var opensSignedOut: Bool {
        switch self {
        case .invitation, .passwordReset: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .thread: "Conversation"
        case .campaigns: "Campaigns"
        case .campaign: "Campaign"
        case .contacts: "Contacts"
        case .contact: "Contact"
        case .mailboxes, .mailbox: "Mailboxes"
        case .mailboxResources: "Domains and mailboxes"
        case .vendorImport: "Import mailboxes"
        case .automations, .automation: "Automation"
        case .forms, .form: "Form"
        case .placement, .placementTest: "Placement test"
        case .placementBatch: "Placement batch"
        case .domains: "Sending domains"
        case .storeDomains: "Purchased domains"
        case .storeOrder: "Order"
        case .storeOrders: "Orders"
        case .integrations: "Integrations"
        case .integrationConnection, .integrationProvider, .integrationEntry: "Integration"
        case .communityApp: "App"
        case .social: "Social"
        case .socialThread: "Social conversation"
        case .reports: "Client reports"
        case .report: "Client report"
        case .analytics: "Analytics"
        case .deliverability: "Deliverability"
        case .deals: "Deals"
        case .tasks: "Tasks"
        case .deal: "Deal"
        case .task: "Task"
        case .segment: "Segment"
        case .template: "Template"
        case .meetings: "Meetings"
        case .agency: "Agency"
        case let .agencyPage(page): page.title
        case .settings: "Settings"
        case .team: "Team"
        case .assistant: "Remie"
        case let .tool(tool): tool.title
        case let .workspacePage(page): page.title
        case .lead: "Business"
        case .slackLink: "Link Slack"
        case .oauthReview: "Authorize app"
        case .cliReview: "Authorize CLI"
        case .invitation: "Invitation"
        case .passwordReset: "Reset password"
        }
    }

    /// The route for a presence resource; the destination re-reads and verifies the record before showing it.
    init?(presenceResource raw: String) {
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        let id = parts[1]
        switch parts[0] {
        case "thread":
            guard let key = AppLinkParser.threadKey(id) else { return nil }
            self = .thread(key: key)
        case "campaign":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .campaign(id: id)
        case "contact":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .contact(id: id)
        case "automation":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .automation(id: id)
        case "form":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .form(id: id)
        case "mailbox":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .mailbox(id: id)
        case "social":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .socialThread(id: id)
        case "lead":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .lead(id: id)
        case "deal":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .deal(id: id)
        case "task":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .task(id: id)
        case "template":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .template(id: id)
        case "integration_connection":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .integrationConnection(id: id)
        case "report":
            guard let id = AppLinkParser.uuid(id) else { return nil }
            self = .report(id: id)
        default:
            return nil
        }
    }

    /// Whether the route opens one record rather than a list or page.
    static func isRecord(_ route: AppRoute) -> Bool {
        switch route {
        case .thread, .campaign, .contact, .mailbox, .automation, .form, .placementTest, .placementBatch,
             .storeOrder, .socialThread, .communityApp, .assistant, .lead, .report, .deal, .task, .segment, .template,
             .integrationConnection, .integrationProvider:
            true
        default:
            false
        }
    }
}

/// A part of one campaign a dashboard link names (`/app/campaigns/{id}/{page}`).
enum CampaignLinkSection: String, Hashable, Sendable {
    case overview, leads, settings, schedule, steps, review

    /// Web's subpages; legacy `review` and `steps?review=1` open Review leads.
    init(page: String, review: Bool) {
        switch page {
        case "leads": self = .leads
        case "preferences": self = .settings
        case "schedule": self = .schedule
        case "steps": self = review ? .review : .steps
        case "review": self = .review
        default: self = .overview
        }
    }
}

/// Parses a dashboard link: relative paths or URLs on this server's own dashboard only; billing links open read-only billing.
@MainActor
enum AppLinkParser {
    enum Refusal: Error, Equatable {
        /// The link names another server or site.
        case otherServer(host: String)
        /// The link is on this dashboard but names nothing the app opens.
        case unsupported
        /// The link is malformed or carries data it should not.
        case malformed
    }

    /// The longest opaque key accepted for a conversation; real ones are far shorter.
    nonisolated private static let maxKeyLength = 512

    static func parse(_ raw: String, dashboard: URL?) -> Result<AppRoute, Refusal> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 8192 else { return .failure(.malformed) }
        // Protocol-relative and backslash forms resolve to other hosts in some readers.
        guard !text.hasPrefix("//"), !text.contains("\\") else { return .failure(.malformed) }
        if text.hasPrefix("/") {
            guard let parts = URLComponents(string: text), parts.scheme == nil, parts.host == nil else {
                return .failure(.malformed)
            }
            return route(path: parts.percentEncodedPath, query: parts.queryItems ?? [], fragment: parts.fragment, raw: text)
        }
        guard let url = URL(string: text) else { return .failure(.malformed) }
        return parse(url, dashboard: dashboard)
    }

    static func parse(_ url: URL, dashboard: URL?) -> Result<AppRoute, Refusal> {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil
        else { return .failure(.malformed) }
        var path = parts.percentEncodedPath
        if scheme == "https", parts.port == nil || parts.port == 443, SessionStore.trustsWebHost(host) {
            // An associated host serves the dashboard at its root.
        } else if let base = dashboard, let baseParts = URLComponents(url: base, resolvingAgainstBaseURL: false),
                  scheme == baseParts.scheme?.lowercased(), host == baseParts.host?.lowercased(),
                  port(parts) == port(baseParts) {
            var basePath = baseParts.percentEncodedPath
            while basePath.hasSuffix("/") { basePath.removeLast() }
            if !basePath.isEmpty {
                guard path == basePath || path.hasPrefix(basePath + "/") else { return .failure(.otherServer(host: host)) }
                path = String(path.dropFirst(basePath.count))
                if path.isEmpty { path = "/" }
            }
        } else {
            return .failure(.otherServer(host: host))
        }
        return route(path: path, query: parts.queryItems ?? [], fragment: parts.fragment, raw: url.absoluteString)
    }

    nonisolated private static func port(_ parts: URLComponents) -> Int? {
        parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : parts.scheme?.lowercased() == "http" ? 80 : nil)
    }

    /// Splits the path before decoding, so an escaped slash in a thread key never becomes a separator.
    private static func route(path encodedPath: String, query: [URLQueryItem], fragment: String?, raw: String) -> Result<AppRoute, Refusal> {
        var segments = encodedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.allSatisfy({ $0.removingPercentEncoding != nil }) else { return .failure(.malformed) }
        func value(_ name: String) -> String? {
            let matches = query.filter { $0.name == name }
            // A repeated parameter is ambiguous, so it is read as absent.
            guard matches.count == 1, let value = matches[0].value, !value.isEmpty else { return nil }
            return value
        }
        func decoded(_ index: Int) -> String? {
            segments.indices.contains(index) ? segments[index].removingPercentEncoding : nil
        }

        // Standalone dashboard routes.
        switch segments.first {
        case "slack" where segments.count == 2 && segments[1] == "link":
            guard let code = value("code").flatMap(IntegrationSlackLinkCode.bare) else { return .failure(.malformed) }
            return .success(.slackLink(code: code))
        case "oauth" where segments.count == 2 && segments[1] == "authorize":
            guard fragment == nil else { return .failure(.malformed) }
            switch OAuthConsentView.parse(raw) {
            case let .success(params): return .success(.oauthReview(params: params))
            case .failure: return .failure(.malformed)
            }
        case "cli" where segments.count == 1:
            // Only the link the CLI prints: one code, nothing else, read as the server reads it.
            guard fragment == nil, !query.isEmpty, query.allSatisfy({ $0.name == "code" }),
                  let raw = value("code"), case let .success(code) = CLIUserCode.normalize(raw) else { return .failure(.malformed) }
            return .success(.cliReview(code: code))
        case "invite" where segments.count == 1:
            guard value("token") != nil else { return .failure(.malformed) }
            return .success(.invitation(link: raw))
        case "auth":
            if segments.count == 3, segments[1] == "reset-password", segments[2] == "confirm" {
                guard let fragment, fragment.hasPrefix("session="), fragment.count > 8 else { return .failure(.malformed) }
                return .success(.passwordReset(link: raw))
            }
            if segments.count == 2, segments[1] == "login" || segments[1] == "register", value("invite") != nil {
                return .success(.invitation(link: raw))
            }
            return .failure(.unsupported)
        case "app":
            break
        default:
            return .failure(.unsupported)
        }

        segments.removeFirst()
        // `/app?agent_session=` is the Slack "Open in Warmbly" button.
        if segments.isEmpty {
            if let session = value("agent_session"), let id = uuid(session) { return .success(.assistant(sessionID: id)) }
            return .success(.inbox)
        }
        switch segments[0] {
        case "unibox", "inbox":
            // `/app/unibox/{scope}/{thread}`; social conversations are their own surface.
            if segments.count >= 3, segments[1] != "social", let key = decoded(2).flatMap(threadKey) {
                return .success(.thread(key: key))
            }
            if segments.count >= 2, segments[1] == "social" {
                if segments.count == 3, let id = decoded(2).flatMap(uuid) { return .success(.socialThread(id: id)) }
                return .success(.social)
            }
            return .success(.inbox)
        case "campaigns":
            if segments.count >= 2 {
                guard let id = decoded(1).flatMap(uuid) else { return .failure(.malformed) }
                // An unknown or deeper subpath keeps opening the overview.
                let section = segments.count == 3 ? CampaignLinkSection(page: segments[2], review: value("review") == "1") : .overview
                return .success(.campaign(id: id, section: section))
            }
            return .success(.campaigns)
        case "contacts":
            // `/app/contacts/segments/{id}` opens that segment.
            if segments.count == 3, segments[1] == "segments" {
                guard let id = decoded(2).flatMap(uuid) else { return .failure(.malformed) }
                return .success(.segment(id: id))
            }
            if segments.count >= 2, let page = DashboardPages.contacts(segments[1]) { return .success(page) }
            if let raw = value("contact") {
                guard let id = uuid(raw) else { return .failure(.malformed) }
                return .success(.contact(id: id))
            }
            return .success(.contacts)
        case "emails", "mailboxes":
            if segments.count >= 2, segments[1] == "domains" {
                return .success(value("tab") == "purchased" ? .storeDomains : .domains)
            }
            // A past order opens read only; the buy flow itself and anything else under it open the mailbox list.
            if segments.count == 4, segments[1] == "buy", segments[2] == "orders", let id = decoded(3).flatMap(uuid) {
                return .success(.storeOrder(id: id))
            }
            if segments.count == 3, segments[1] == "buy", segments[2] == "orders" { return .success(.storeOrders) }
            if let raw = value("mailbox"), let id = uuid(raw) {
                let tab: MailboxDetailTab = switch value("tab") {
                case "warmup": .warmup
                case "sending": .sending
                case "settings", "setup": .setup
                default: .overview
                }
                return .success(.mailbox(id: id, tab: tab))
            }
            return .success(.mailboxes)
        case "automations":
            if segments.count >= 2 {
                guard let id = decoded(1).flatMap(uuid) else { return .failure(.malformed) }
                return .success(.automation(id: id))
            }
            return .success(.automations)
        case "forms":
            if segments.count >= 2 {
                guard let id = decoded(1).flatMap(uuid) else { return .failure(.malformed) }
                let tab = value("tab").flatMap(FormTab.init(rawValue:)) ?? .build
                return .success(.form(id: id, tab: tab))
            }
            return .success(.forms)
        case "placement":
            // `/app/placement/{id}`; a batch opens the tests list, where its tests are listed.
            if segments.count == 2, let id = decoded(1).flatMap(uuid) { return .success(.placementTest(id: id)) }
            if segments.count == 3, segments[1] == "batches", let id = decoded(2).flatMap(uuid) { return .success(.placementBatch(id: id)) }
            return .success(.placement)
        case "analytics":
            return .success(.analytics)
        case "leads", "api-keys", "deliverability", "oauth-apps", "billing":
            guard let page = DashboardPages.app(segments[0]) else { return .failure(.unsupported) }
            return .success(page)
        case "reports":
            if segments.count >= 2 {
                guard segments.count == 2, let id = decoded(1).flatMap(uuid) else { return .failure(.malformed) }
                return .success(.report(id: id))
            }
            return .success(.reports)
        case "integrations":
            // `/app/integrations/apps/{slug}`, the share link a listing's owner copies.
            if segments.count == 3, segments[1] == "apps", let slug = decoded(2).flatMap(listingSlug) {
                return .success(.communityApp(slug: slug))
            }
            // `/app/integrations/{salesforce,apollo,clay,companyenrich}/{id}`, a provider's own page.
            if segments.count == 3, ConnectorProvider.all.contains(segments[1]) {
                guard let id = decoded(2).flatMap(uuid) else { return .failure(.malformed) }
                return .success(.integrationProvider(slug: segments[1], id: id))
            }
            // `/app/integrations/{hubspot,pipedrive}`, a CRM's own home.
            if segments.count == 2, IntegrationProviders.crm.contains(segments[1]) {
                return .success(.integrationEntry(provider: segments[1]))
            }
            return .success(.integrations)
        case "agency":
            // Agency billing and usage are read on the agency pages; nothing there is bought from a link.
            return .success(DashboardPages.agency(Array(segments.dropFirst())))
        case "crm":
            switch segments.count >= 2 ? segments[1] : "" {
            case "tasks": return .success(.tasks)
            case "meetings": return .success(.meetings)
            // `/app/crm` forwards to pipelines on the web.
            case "", "pipelines": return .success(.tool(.crm))
            default: return .success(.deals)
            }
        case "templates":
            return .success(.settings(.templates))
        case "audit":
            return .success(.settings(.activity))
        // Web's legacy `/app/team` forwards to members.
        case "team" where segments.count == 1:
            return .success(.settings(.team))
        case "slack":
            if segments.count == 2, segments[1] == "link", let code = value("code").flatMap(IntegrationSlackLinkCode.bare) {
                return .success(.slackLink(code: code))
            }
            return .success(.integrations)
        case "settings":
            // Billing pages open read-only billing, ignoring checkout or top-up flags; Limits opens regardless of billing.
            guard let page = DashboardPages.settings(segments.count >= 2 ? segments[1] : "profile") else { return .failure(.unsupported) }
            return .success(page)
        default:
            return .failure(.unsupported)
        }
    }

    /// A lowercase UUID, or nil.
    nonisolated static func uuid(_ raw: String) -> String? {
        UUID(uuidString: raw.trimmingCharacters(in: .whitespaces))?.uuidString.lowercased()
    }

    /// A community listing slug as `appdirectory` accepts it: 3 to 48 of [a-z0-9-], alphanumeric ends, no "--".
    nonisolated static func listingSlug(_ raw: String) -> String? {
        let scalars = Array(raw.unicodeScalars)
        func alnum(_ c: Unicode.Scalar) -> Bool { ("a"..."z").contains(c) || ("0"..."9").contains(c) }
        guard (3...48).contains(scalars.count), let first = scalars.first, let last = scalars.last,
              alnum(first), alnum(last), scalars.allSatisfy({ alnum($0) || $0 == "-" }), !raw.contains("--")
        else { return nil }
        return raw
    }

    /// A conversation key as the server names it (`thread_id`, or a message id): opaque, bounded, printable.
    nonisolated static func threadKey(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= maxKeyLength,
              raw.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) })
        else { return nil }
        return raw
    }
}
