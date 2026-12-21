import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Name, what happens after a submit, where the contact lands and spam protection.
struct FormSettingsPanel: View {
    @Environment(AppEnvironment.self) private var env
    @Bindable var store: FormEditorStore
    let canEdit: Bool

    var body: some View {
        let issues = FormValidation.settingsIssues(store.draft)
        Form {
            if !issues.isEmpty {
                Section { ForEach(issues) { Label($0.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) } }
            }
            Section("Name") {
                TextField("Form name", text: store.value("name").string("name"))
                    .accessibilityLabel("Form name")
                Text("Only your team sees the name.").font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Confirmation message").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    TextField("Thanks! Your submission has been received.", text: store.value("success_message").string("success_message"),
                              axis: .vertical)
                        .lineLimit(2...8)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Redirect to").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        if !store.draft.text("redirect_url").isEmpty {
                            Button("Clear redirect", systemImage: "xmark.circle.fill") {
                                store.edit { $0["redirect_url"] = .string("") }
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                    TextField("https://example.com/thanks", text: store.value("redirect_url").string("redirect_url"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let error = store.redirectError {
                        Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(WTheme.negative)
                    } else if store.server.flag("redirect_url_active", true) == false,
                              store.draft.text("redirect_url") == store.server.text("redirect_url"), !store.server.text("redirect_url").isEmpty {
                        Label("This address is not on one of your workspace's domains, so visitors see the confirmation message instead.",
                              systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                    } else {
                        Text("Optional. Must be on a domain your workspace sends from; otherwise visitors see the message above.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("After submission")
            }
            Section {
                WorkspaceFields(data: store.value("lead"), fields: [
                    .init("category_ids", "Apply labels", .many(.labels)),
                    .init("segment_ids", "Add to segments", .many(.segments))
                ])
                if env.session.can(.viewCampaigns) {
                    WorkspaceSelection(title: "Add to campaign", source: .campaigns, selected: store.value("campaign_id").singleID("campaign_id"))
                } else if !store.draft.text("campaign_id").isEmpty {
                    LabeledContent("Add to campaign", value: "Set by a teammate")
                }
            } header: {
                Text("Lead capture")
            } footer: {
                Text("Submitted contacts are filed under these labels and segments. A campaign adds them as leads; sending still follows that campaign's own schedule and limits, and the campaign keeps running for new leads.")
            }
            Section {
                if store.config.flag("captcha_available") {
                    Toggle(isOn: store.value("captcha_enabled").flag("captcha_enabled")) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Captcha challenge")
                            Text("Visitors pass a Cloudflare Turnstile check before submitting.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("A captcha challenge becomes available once the operator configures Cloudflare Turnstile.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if store.draft.flag("captcha_enabled") {
                        Toggle("Captcha challenge (unavailable here)", isOn: store.value("captcha_enabled").flag("captcha_enabled"))
                    }
                }
                if store.config.flag("triage_available") {
                    Toggle(isOn: store.value("triage_enabled").flag("triage_enabled")) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Triage submissions")
                            Text("Classifies each one as buyer, vendor, job seeker or junk. Junk stays listed but creates no contact and joins no campaign. Answers are sent to TypeSafe.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Submission triage becomes available once the operator configures TypeSafe.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if store.draft.flag("triage_enabled") {
                        Toggle("Triage (unavailable here)", isOn: store.value("triage_enabled").flag("triage_enabled"))
                    }
                }
            } header: {
                Text("Spam protection")
            } footer: {
                Text("Every form already has a honeypot trap, a minimum fill time and per-address rate limits.")
            }
            Section {
                WorkspaceStringList(title: "Allowed sites", values: store.value("allowed_domains").strings("allowed_domains"))
            } header: {
                Text("Embedding")
            } footer: {
                Text("Leave empty to allow any site. A domain also allows its subdomains. Up to \(FormLimits.maxDomains).")
            }
        }
        .disabled(!canEdit)
    }
}

/// Addresses checked before they are shown, copied or shared.
enum FormShareAddress {
    /// A form's public id: the page token alphabet, or the UUID form an older install minted.
    static func validPublicID(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// The hosted page URL when it is a plain http(s) address of this form, with any path prefix and port kept.
    static func page(_ raw: String, publicID: String) -> URL? {
        guard validPublicID(publicID), let parts = URLComponents(string: raw), parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, host.allSatisfy({ !$0.isWhitespace && $0 != "\"" && $0 != "<" }),
              parts.query == nil, parts.fragment == nil, parts.percentEncodedPath.hasSuffix("/f/\(publicID)") else { return nil }
        return parts.url
    }

    /// Where the embed script lives: the page's own origin, as the dashboard builds it.
    static func script(_ page: URL) -> String {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return "" }
        parts.path = "/forms.js"
        return parts.url?.absoluteString ?? ""
    }

    /// A personal link answer: the same page as `page` with a `t` token that is a UUID; other query items are kept.
    static func personal(_ raw: String, page: URL) -> URL? {
        guard let parts = URLComponents(string: raw), parts.fragment == nil, let items = parts.queryItems,
              items.filter({ $0.name == "t" }).count == 1,
              let token = items.first(where: { $0.name == "t" })?.value, UUID(uuidString: token) != nil else { return nil }
        var bare = parts
        bare.query = nil
        guard let base = bare.string, let parsed = Self.page(base, publicID: page.lastPathComponent),
              parsed.absoluteString == page.absoluteString else { return nil }
        return parts.url
    }
}

private enum FormLinkRefusal: LocalizedError {
    case changed, malformed

    var errorDescription: String? {
        switch self {
        case .changed: "The contact, form, workspace or your access changed, so the link was not shown. Get it again if you still want it."
        case .malformed: "The server sent a link that doesn't match this form's address, so it was not shown. The form is being read again in case its domain changed."
        }
    }
}

/// The hosted link, every embed, campaign merge tag, personalized links and the custom domain.
struct FormShareView: View {
    @Environment(AppEnvironment.self) private var env
    @Bindable var store: FormEditorStore
    let canEdit: Bool
    @State private var contacts: [String] = []
    @State private var personal: Personal?
    @State private var linkAction = WorkspaceAction()

    /// A personal link and everything it was minted for; it shows only while all of it still holds.
    private struct Personal {
        let key: LinkKey
        let url: URL
    }

    private struct LinkKey: Equatable {
        let scope: FormReadScope
        let formID: String
        let publicID: String
        let page: URL
        let contact: String
    }

    private var form: WorkspaceDocument { store.server }
    private var publicID: String { form.text("public_id") }
    private var rawPage: String {
        let share = form.text("share_url")
        if !share.isEmpty { return share }
        let base = store.config.text("base_url")
        return base.isEmpty || publicID.isEmpty ? "" : "\(base)/f/\(publicID)"
    }
    private var page: URL? { FormShareAddress.page(rawPage, publicID: publicID) }
    private var mayMint: Bool {
        canEdit && store.isPublished && !store.linksStale && env.session.can(.viewContacts) && env.session.canAct(.manageContacts)
    }

    /// What a link for the selected contact is minted for now; nil when one can't be.
    private func linkKey() -> LinkKey? {
        guard mayMint, store.isCurrent(env.session), let scope = store.scope, let page, let contact = contacts.first,
              contacts.count == 1, UUID(uuidString: contact) != nil, UUID(uuidString: store.formID) != nil else { return nil }
        return LinkKey(scope: scope, formID: store.formID, publicID: publicID, page: page, contact: contact)
    }

    var body: some View {
        List {
            if !store.isPublished {
                Section {
                    Label(store.status == "archived" ? "This form is archived. Its link and embeds show nothing until it is published again."
                          : "This form is not published yet. The link and embeds go live the moment you publish.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            }
            if store.linksStale {
                Section {
                    Label("The forms domain changed. Reading this form's address again before showing its links.",
                          systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(WTheme.warning)
                    Button("Try again", systemImage: "arrow.clockwise") { Task { await store.load(env.api, session: env.session) } }
                }
            } else if rawPage.isEmpty {
                Section {
                    Text("No public address is configured for this instance. An operator sets API_PUBLIC_URL or FORMS_DOMAIN on the backend.")
                        .foregroundStyle(.secondary)
                }
            } else if let page {
                Section {
                    FormSnippet(code: page.absoluteString)
                    ShareLink(item: page) { Label("Share link", systemImage: "square.and.arrow.up") }
                } header: {
                    Text("Hosted link")
                } footer: {
                    Text("The form's own page. Share it anywhere, no website needed.")
                }
                let script = FormShareAddress.script(page)
                Section {
                    FormSnippet(title: "JavaScript embed", hint: "Recommended, sizes itself",
                                code: "<script src=\"\(script)\" async></script>\n<div data-warmbly-form=\"\(publicID)\"></div>")
                    FormSnippet(title: "Popup", hint: "Opens in an overlay",
                                code: "<script src=\"\(script)\" async></script>\n<button data-warmbly-popup=\"\(publicID)\">Get started</button>")
                    FormSnippet(title: "Plain iframe", hint: "For builders that strip scripts",
                                code: "<iframe src=\"\(page.absoluteString)?embed=1\" width=\"100%\" height=\"600\" style=\"border:0\" title=\"\(Self.attribute(form.text("name")))\"></iframe>")
                } header: {
                    Text("Embed on your site")
                } footer: {
                    let domains = form.strings("allowed_domains")
                    Text(domains.isEmpty ? "Works in WordPress, Webflow, Shopify, Framer and any site that accepts custom HTML. Restrict which sites may embed it in Settings."
                         : "Embedding is limited to \(domains.joined(separator: ", ")).")
                }
            } else {
                Section {
                    Label("This form's address couldn't be confirmed, so its link and embeds are not shown.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                    Button("Try again", systemImage: "arrow.clockwise") { Task { await store.load(env.api, session: env.session) } }
                }
            }
            Section {
                if store.isPublished && FormShareAddress.validPublicID(publicID) {
                    FormSnippet(title: "Use in a campaign email", hint: "Each recipient gets their own link at send time",
                                code: "{{form_link:\(publicID)}}")
                    if canEdit && env.session.can(.viewContacts) {
                        WorkspaceSelection(title: "Link for one contact", source: .contacts, selected: $contacts)
                        if contacts.count == 1, page != nil, !store.linksStale {
                            Button("Get personal link", systemImage: "link") { mint() }
                                .disabled(linkKey() == nil || linkAction.busy)
                        }
                        if let personal, personal.key == linkKey() {
                            FormSnippet(code: personal.url.absoluteString, sensitive: true)
                            ShareLink(item: personal.url) { Label("Send to this contact", systemImage: "square.and.arrow.up") }
                            Text("This link fills in and records answers as this contact. Send it only to them.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Personalized links go live when the form is published.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Personalized links")
            } footer: {
                Text("Opening a contact's link prefills the form and ties the submission and every page view to that contact and the campaign that sent it. Only share it with that person.")
            }
            Section {
                NavigationLink { FormsDomainView() } label: {
                    Label("Custom forms domain", systemImage: "globe")
                }
            } footer: {
                Text("Links go out on a shared host by default. Point a subdomain of a domain you send from at it and every link, including personalized ones in campaigns, carries your own name.")
            }
        }
        .workspaceAction(linkAction)
        // A link belongs to what it was minted for; any change takes it off screen for good.
        .onChange(of: linkKey()) { _, key in if personal?.key != key { personal = nil } }
    }

    /// Mints a link for the selected contact, only by choice, and shows it only if nothing changed meanwhile.
    private func mint() {
        guard let key = linkKey() else { return }
        personal = nil
        let session = env.session
        let api = env.api
        let store = store
        linkAction.run({
            // Checked on every run, a retry after a fresh sign-in included.
            guard linkKey() == key, store.isCurrent(session), session.canAct(.manageContacts) else { throw FormLinkRefusal.changed }
            let answer: WorkspaceValue = try await WorkspaceContext.$identity.withValue(key.scope.identity) {
                try await api.get("forms/\(key.formID)/links/\(key.contact)")
            }
            guard linkKey() == key else { throw FormLinkRefusal.changed }
            guard let url = FormShareAddress.personal(answer.record.text("url"), page: key.page) else {
                store.linksStale = true
                Task { await store.load(api, session: session) }
                throw FormLinkRefusal.malformed
            }
            personal = Personal(key: key, url: url)
        }, in: key.scope.owner.orgID, announce: false)
    }

    static func attribute(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// A block of text to copy, with a one-tap copy that confirms itself.
struct FormSnippet: View {
    var title: String?
    var hint: String?
    let code: String
    var sensitive = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Group {
                if sensitive {
                    SensitiveValueText(value: code)
                } else {
                    Text(code).textSelection(.enabled)
                }
            }
            .font(.footnote.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 8))
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                if sensitive {
                    UIPasteboard.general.setItems([[UTType.plainText.identifier: code]],
                                                  options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(600)])
                } else {
                    UIPasteboard.general.string = code
                }
                copied = true
                UIAccessibility.post(notification: .announcement, argument: "Copied")
            }
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .padding(.vertical, 4)
    }
}

extension Notification.Name {
    /// A forms domain write was accepted; `object` is the workspace id, so open editors read their links again.
    static let formsDomainDidChange = Notification.Name("FormsDomainDidChange")
}

/// Who may read and change the forms domain: the routes take full access with View contacts, and Manage settings to write.
struct FormsDomainAccess {
    let read: Bool
    let manage: Bool

    @MainActor init(_ session: SessionStore) {
        read = !session.restricted && session.can(.viewContacts)
        manage = read && session.canAct(.manageSettings)
    }
}

/// A forms domain status read from a complete answer; anything less is not a state to show.
struct FormsDomainState: Equatable {
    let document: WorkspaceDocument
    var domain: String { document.text("forms_domain") }
    var verified: Bool { document.flag("forms_domain_verified") }
    var code: String { document.text("status") }

    init?(_ value: WorkspaceDocument) {
        guard case .string(_)? = value["forms_domain"], case .bool(_)? = value["forms_domain_verified"],
              case .string(let code)? = value["status"], !code.isEmpty else { return nil }
        document = value
    }
}

/// What the domain field holds: nothing, a plain host name, or something to explain.
enum FormsDomainInput: Equatable {
    case empty
    case valid(String)
    case invalid(String)

    /// Mirrors the server's check on a plain host name, with case and one trailing dot normalized.
    init(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { self = .empty; return }
        if text.contains(where: { "/:@?#\\".contains($0) || $0.isWhitespace }) {
            self = .invalid("Enter only the host name, like forms.example.com, without https:// or a path.")
            return
        }
        var host = text.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        if host.isEmpty {
            self = .invalid("Enter a host name, like forms.example.com.")
        } else if host.count > 253 {
            self = .invalid("That name is longer than DNS allows.")
        } else if labels.count < 2 {
            self = .invalid("Use a full subdomain, like forms.example.com.")
        } else if labels.contains(where: \.isEmpty) {
            self = .invalid("A name can't start with a dot or have two dots in a row.")
        } else if labels.contains(where: { $0.count > 63 }) {
            self = .invalid("Each part of the name must be 63 characters or fewer.")
        } else if labels.contains(where: { !$0.allSatisfy(allowed.contains) || $0.hasPrefix("-") || $0.hasSuffix("-") }) {
            self = .invalid("Use letters, digits and inner hyphens only. Enter an international name in its xn-- form.")
        } else if labels.last?.allSatisfy(\.isNumber) == true {
            self = .invalid("Enter a domain name, not an IP address.")
        } else {
            self = .valid(host)
        }
    }
}

/// Why a forms domain action stopped without a usable answer.
enum FormsDomainRefusal: LocalizedError {
    case access, changed, unreadable, moved
    case unconfirmed(String)

    var errorDescription: String? {
        switch self {
        case .access: "Your access changed, so nothing was sent."
        case .changed: "The forms domain, workspace, account or your access changed after you reviewed it, so nothing was sent. Review it again."
        case .unreadable: "The server's answer couldn't be confirmed, so the forms domain is being read again. It may already have changed."
        case .moved: "The forms domain changed since you opened it, so this check wasn't applied. It's being read again."
        case .unconfirmed(let detail): "The forms domain couldn't be read again before saving, so nothing was sent. \(detail)"
        }
    }
}

/// The forms domain screen's server copy: only the latest read for the current member lands, and never over a write in flight.
@MainActor @Observable
final class FormsDomainModel {
    enum Issue: Equatable {
        /// Refused or gone: nothing read earlier stays on screen.
        case refused(String)
        /// Offline, throttled or a server fault: the last copy stays, marked stale.
        case temporary(String)
        /// An answer arrived that is not a forms domain status.
        case unreadable
    }

    private(set) var state: FormsDomainState?
    private(set) var scope: FormReadScope?
    private(set) var issue: Issue?
    private(set) var loading = false
    private var generation = 0
    /// The scope of the write in flight; reads for that member wait for its read-back, others go ahead.
    private var writeScope: FormReadScope?

    func load(_ api: APIClient, session: SessionStore) async {
        generation += 1
        let request = generation
        let identity = await api.identity
        guard request == generation else { return }
        guard FormsDomainAccess(session).read, let requested = FormReadScope(session, identity: identity) else {
            clear()
            return
        }
        if let scope, !scope.sameMember(requested) { clear() }
        if let writeScope, writeScope.sameMember(requested) { return }
        loading = true
        defer { if request == generation { loading = false } }
        do {
            let answer: WorkspaceValue = try await Self.bound(requested) { try await api.get("forms/domain") }
            guard request == generation, FormReadScope(session, identity: identity) == requested else { return }
            guard FormsDomainAccess(session).read else { clear(); return }
            if let next = FormsDomainState(answer.record) {
                state = next
                scope = requested
                issue = nil
            } else {
                issue = .unreadable
            }
        } catch {
            guard request == generation, !(error is CancellationError), !(error is RequestScopeError),
                  FormReadScope(session, identity: identity) == requested else { return }
            if case let APIError.server(status, payload) = error, [401, 403, 404].contains(status) {
                clear()
                issue = .refused(payload?.message ?? "Your role can't open the forms domain.")
            } else if case APIError.decoding = error {
                issue = .unreadable
            } else {
                issue = .temporary(error.localizedDescription)
            }
        }
    }

    /// Lands an answer only while it belongs to the member, workspace, access, server and sign-in open now.
    @discardableResult
    func accept(_ next: FormsDomainState, _ scope: FormReadScope, session: SessionStore) -> Bool {
        guard FormReadScope(session, identity: scope.identity) == scope, FormsDomainAccess(session).read,
              self.scope.map({ $0.sameMember(scope) }) ?? true else { return false }
        generation += 1
        loading = false
        state = next
        self.scope = scope
        issue = nil
        return true
    }

    /// Whether what is held belongs to the member, workspace, server and sign-in open now.
    func shows(_ session: SessionStore) -> Bool {
        guard let scope, !session.isSwitchingOrganization else { return false }
        return scope.owner == session.workspaceOwner && scope.origin == APIClient.originKey()
            && scope.signIn == session.clientPreviewSignIn
    }

    /// A write is under way: reads for its member in flight or started now cannot land over its answer.
    func beginWrite(_ scope: FormReadScope) {
        writeScope = scope
        generation += 1
        loading = false
    }

    func endWrite() { writeScope = nil }

    func markUnreadable(_ scope: FormReadScope) {
        if self.scope == scope { issue = .unreadable }
    }

    func reset() {
        generation += 1
        clear()
    }

    private func clear() {
        state = nil
        scope = nil
        issue = nil
        loading = false
    }

    static func bound<T>(_ scope: FormReadScope, _ work: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$origin.withValue(scope.origin) {
            try await WorkspaceContext.$owner.withValue(scope.owner) {
                try await WorkspaceContext.$identity.withValue(scope.identity) { try await work() }
            }
        }
    }
}

/// A domain change as it was reviewed: the domain on screen, what was asked for, and who asked where.
private struct FormsDomainAsk: Identifiable {
    enum Intent: Equatable {
        case use(String)
        case shared
        case check
    }

    let id = UUID()
    let intent: Intent
    let reviewed: String
    let scope: FormReadScope

    var requested: String {
        switch intent {
        case .use(let domain): domain
        case .shared: ""
        case .check: reviewed
        }
    }

    /// Whether the screen still shows what was reviewed, for the same member, workspace, access, server and sign-in.
    @MainActor func current(_ model: FormsDomainModel, _ session: SessionStore) -> Bool {
        model.scope == scope && model.state?.domain == reviewed && FormReadScope(session, identity: scope.identity) == scope
            && FormsDomainAccess(session).manage
    }
}

/// The workspace's custom forms domain: DNS records to add, what DNS returned, save and verify.
struct FormsDomainView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model = FormsDomainModel()
    @State private var draft = ""
    @State private var action = WorkspaceAction()
    @State private var ask: FormsDomainAsk?

    private var access: FormsDomainAccess { FormsDomainAccess(env.session) }
    private var input: FormsDomainInput { FormsDomainInput(draft) }
    /// What reads are bound to; a change reads again and voids an open confirmation.
    private var readKey: String {
        [env.session.currentOrgID ?? "", env.session.shellIdentity, APIClient.originKey(),
         String(env.session.clientPreviewSignIn)].joined(separator: "|")
    }
    /// Who the screen is for; a change drops what was read and typed for anyone else.
    private var memberKey: String {
        [env.session.workspaceOwner?.userID ?? "", env.session.workspaceOwner?.orgID ?? "", APIClient.originKey(),
         String(env.session.clientPreviewSignIn)].joined(separator: "|")
    }

    var body: some View {
        Group {
            if !access.read {
                ContentUnavailableView("No access to the forms domain", systemImage: "lock", description: Text(
                    env.session.restricted
                        ? "Your access to this workspace is limited to selected campaigns and mailboxes, which doesn't include forms."
                        : "Ask an admin for the View contacts permission."))
            } else if model.shows(env.session), let state = model.state {
                List {
                    issueSection
                    statusSection(state)
                    if !state.domain.isEmpty { recordsSection(state) }
                    controls(state)
                }
            } else if case .refused(let message)? = model.issue {
                ContentUnavailableView {
                    Label("No access", systemImage: "lock")
                } description: { Text(message) } actions: { Button("Try again") { reload() } }
            } else if case .temporary(let message)? = model.issue {
                ContentUnavailableView {
                    Label("Couldn't load the forms domain", systemImage: "wifi.exclamationmark")
                } description: { Text(message) } actions: { Button("Try again") { reload() } }
            } else if model.issue == .unreadable {
                ContentUnavailableView {
                    Label("Couldn't read the forms domain", systemImage: "exclamationmark.triangle")
                } description: { Text("The server's answer couldn't be read.") } actions: { Button("Try again") { reload() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Forms domain")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: readKey) { await refresh() }
        .refreshable { await refresh() }
        .onChange(of: env.realtime.pulse(for: .settings)) { reload() }
        .onChange(of: memberKey) {
            model.reset()
            draft = ""
        }
        .onChange(of: readKey) { ask = nil }
        .onChange(of: access.read) { if !access.read { model.reset() } }
        .confirmationDialog(askTitle, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }),
                            titleVisibility: .visible, presenting: ask) { ask in
            if ask.intent == .shared {
                Button("Use shared host", role: .destructive) { perform(ask) }
            } else {
                Button("Save domain") { perform(ask) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(ask.intent == .shared
                 ? "New form links use the shared host. Links already sent on \(ask.reviewed) stop working if you remove its DNS record."
                 : ask.reviewed.isEmpty
                    ? "Links switch to this domain only once it verifies. Until then they stay on the shared host."
                    : "Links leave \(ask.reviewed) now and use the shared host until \(ask.requested) verifies. Links already sent on \(ask.reviewed) keep working only while its DNS record stays.")
        }
        .workspaceAction(action)
    }

    private var askTitle: String {
        guard let ask else { return "" }
        return ask.intent == .shared ? "Go back to the shared host?" : "Move form links to \(ask.requested)?"
    }

    private func reload() {
        guard access.read else { return }
        Task { await model.load(env.api, session: env.session) }
    }

    /// Pull to refresh: waits for the read, and reads nothing without access.
    private func refresh() async {
        guard access.read else { return }
        await model.load(env.api, session: env.session)
    }

    @ViewBuilder private var issueSection: some View {
        switch model.issue {
        case .temporary(let message)?:
            Section {
                Label("Couldn't refresh. Showing the last status read. \(message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                Button("Try again", systemImage: "arrow.clockwise") { reload() }
            }
        case .unreadable?:
            Section {
                Label("The latest answer couldn't be read, so this may be out of date. Nothing here switched to the shared host because of it.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                Button("Try again", systemImage: "arrow.clockwise") { reload() }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func statusSection(_ state: FormsDomainState) -> some View {
        let s = state.document
        let edge = !s.rows("edge_records").isEmpty
        Section {
            if state.domain.isEmpty {
                Label("Form links use the shared host.", systemImage: "globe")
            } else {
                LabeledContent("Domain") { Text(state.domain).textSelection(.enabled) }
                Label(state.verified
                      ? (edge ? "DNS verified. HTTPS on this domain starts once the activation record below is in place."
                              : "DNS verified. New form links use this domain.")
                      : Self.statusLabel(state.code),
                      systemImage: state.verified ? "checkmark.seal.fill" : "clock.badge.exclamationmark")
                    .foregroundStyle(state.verified && !edge ? WTheme.positive : WTheme.warning)
            }
            if !s.text("message").isEmpty, state.code != "unset" {
                Text(s.text("message")).font(.footnote).foregroundStyle(.secondary)
            }
            if !s.text("observed").isEmpty {
                LabeledContent("DNS returned") { Text(s.text("observed")).font(.footnote.monospaced()).textSelection(.enabled) }
            }
            if s.flag("forms_host_unresolvable") {
                Label("This instance's forms host does not resolve, so a custom domain cannot point at it yet. An operator needs to fix FORMS_DOMAIN.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative).font(.footnote)
            }
        } header: {
            Text("Status")
        } footer: {
            Text(state.domain.isEmpty
                 ? "Point a subdomain of a domain you send from at this instance and every form link, including personalized ones in campaigns, carries your own name."
                 : "Until it verifies, links keep working on the shared host. Warmbly checks again every hour, so a record that finishes spreading is used on its own, and one that stops pointing here stops being used. Verified DNS does not prove the page loads over HTTPS, so open a link to check.")
        }
    }

    @ViewBuilder private func recordsSection(_ state: FormsDomainState) -> some View {
        let s = state.document
        Section {
            if s.text("cname_target").isEmpty {
                Text("This instance has no forms host configured, so there is nothing to point a record at. An operator needs to set FORMS_DOMAIN.")
                    .foregroundStyle(.secondary)
            } else {
                FormDNSRecord(type: "CNAME", name: state.domain, value: s.text("cname_target"), ok: state.verified)
            }
            if !s.text("txt_name").isEmpty, !s.text("txt_value").isEmpty {
                FormDNSRecord(type: "TXT", name: s.text("txt_name"), value: s.text("txt_value"), ok: state.verified,
                              note: "Proves this workspace owns the name. Leave it in place.")
            }
            ForEach(Array(s.rows("edge_records").enumerated()), id: \.offset) { _, record in
                FormDNSRecord(type: record.text("type"), name: record.text("name"), value: record.text("value"),
                              ok: record.flag("ok"), optional: record.flag("optional"),
                              note: "Activation record. HTTPS starts once it is in place, and it is only needed while it is listed.")
            }
        } header: {
            Text("DNS records")
        } footer: {
            Text("Add these at your DNS provider, then check again. Changes can take a while to spread.")
        }
    }

    @ViewBuilder private func controls(_ state: FormsDomainState) -> some View {
        if access.manage {
            Section {
                TextField("forms.example.com", text: $draft)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textContentType(.URL)
                    .accessibilityLabel("Forms domain")
                switch input {
                case .invalid(let reason):
                    Label(reason, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(WTheme.negative)
                case .valid(let host) where host == state.domain:
                    Text("This is already the forms domain.").font(.footnote).foregroundStyle(.secondary)
                case .valid(let host) where host != draft.trimmingCharacters(in: .whitespacesAndNewlines):
                    Text("Saved as \(host).").font(.footnote).foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
                Button(state.domain.isEmpty ? "Save and verify" : "Change domain", systemImage: "checkmark.circle") {
                    guard case .valid(let host) = input, host != state.domain, let scope = model.scope else { return }
                    ask = FormsDomainAsk(intent: .use(host), reviewed: state.domain, scope: scope)
                }
                .disabled({
                    if case .valid(let host) = input { return host == state.domain || model.scope == nil }
                    return true
                }())
                if !state.domain.isEmpty {
                    Button("Check DNS again", systemImage: "arrow.clockwise") {
                        guard let scope = model.scope else { return }
                        perform(FormsDomainAsk(intent: .check, reviewed: state.domain, scope: scope))
                    }
                    Button("Use the shared host", systemImage: "xmark.circle", role: .destructive) {
                        guard let scope = model.scope else { return }
                        ask = FormsDomainAsk(intent: .shared, reviewed: state.domain, scope: scope)
                    }
                }
            } header: {
                Text(state.domain.isEmpty ? "Set a domain" : "Change or check")
            } footer: {
                Text("Use a subdomain of a domain you send from, such as forms.example.com. Saving checks DNS right away.")
            }
        } else {
            Section {
                Text("Ask someone who can manage settings to change the forms domain.").foregroundStyle(.secondary)
            }
        }
    }

    /// Runs what was reviewed, only while it still is, and accepts only an answer for the requested domain.
    private func perform(_ ask: FormsDomainAsk) {
        self.ask = nil
        let session = env.session
        guard ask.current(model, session) else {
            action.error = FormsDomainRefusal.changed.localizedDescription
            return
        }
        let model = model
        let api = env.api
        let action = action
        action.run({
            // Checked again on every run, a retry after a fresh sign-in included.
            guard FormsDomainAccess(session).manage else { throw FormsDomainRefusal.access }
            guard ask.current(model, session) else { throw FormsDomainRefusal.changed }
            if ask.intent != .check {
                try await Self.confirmUnchanged(ask, model, api, session)
                guard FormsDomainAccess(session).manage else { throw FormsDomainRefusal.access }
                guard ask.current(model, session) else { throw FormsDomainRefusal.changed }
            }
            model.beginWrite(ask.scope)
            let outcome: Result<WorkspaceValue, Error>
            do {
                outcome = .success(try await FormsDomainModel.bound(ask.scope) {
                    if ask.intent == .check { return try await api.change(.post, "forms/domain/verify") }
                    return try await api.change(.put, "forms/domain", ["forms_domain": .string(ask.requested)])
                })
            } catch {
                outcome = .failure(error)
            }
            model.endWrite()
            let next: FormsDomainState
            do {
                let answer = try outcome.get()
                guard FormReadScope(session, identity: ask.scope.identity) == ask.scope else { throw RequestScopeError.workspaceChanged }
                guard let read = FormsDomainState(answer.record) else {
                    model.markUnreadable(ask.scope)
                    throw FormsDomainRefusal.unreadable
                }
                guard read.domain == ask.requested else {
                    throw ask.intent == .check ? FormsDomainRefusal.moved : FormsDomainRefusal.unreadable
                }
                guard model.accept(read, ask.scope, session: session) else { throw FormsDomainRefusal.unreadable }
                next = read
            } catch {
                // What reached the server is unconfirmed: links stay hidden until the domain is read again.
                NotificationCenter.default.post(name: .formsDomainDidChange, object: ask.scope.owner.orgID)
                await model.load(api, session: session)
                throw error
            }
            NotificationCenter.default.post(name: .formsDomainDidChange, object: ask.scope.owner.orgID)
            switch ask.intent {
            case .use:
                draft = ""
                action.notice = next.verified
                    ? "DNS verified. New form links use \(next.domain). Open one to check it loads over HTTPS."
                    : "Saved. Form links stay on the shared host until \(next.domain) verifies. Add the DNS records shown, then check again."
            case .shared:
                action.notice = "Form links use the shared host again."
            case .check:
                if !next.verified { action.notice = Self.statusLabel(next.code) }
            }
        }, in: ask.scope.owner.orgID)
    }

    /// Reads the domain again under the reviewed scope; nothing is written unless it is still the one reviewed.
    private static func confirmUnchanged(_ ask: FormsDomainAsk, _ model: FormsDomainModel, _ api: APIClient,
                                         _ session: SessionStore) async throws {
        let answer: WorkspaceValue
        do {
            answer = try await FormsDomainModel.bound(ask.scope) { try await api.get("forms/domain") }
        } catch let failure as APIError {
            switch failure {
            case .network, .rateLimited, .decoding: throw FormsDomainRefusal.unconfirmed(failure.localizedDescription)
            case .server(let status, _) where status >= 500: throw FormsDomainRefusal.unconfirmed(failure.localizedDescription)
            default:
                if failure.code != "reauth_required" { await model.load(api, session: session) }
                throw failure
            }
        }
        guard FormReadScope(session, identity: ask.scope.identity) == ask.scope else { throw RequestScopeError.workspaceChanged }
        guard let seen = FormsDomainState(answer.record) else {
            throw FormsDomainRefusal.unconfirmed("The server's answer couldn't be read.")
        }
        let before = model.state
        guard model.accept(seen, ask.scope, session: session) else { throw FormsDomainRefusal.access }
        if before?.domain != seen.domain || before?.verified != seen.verified {
            NotificationCenter.default.post(name: .formsDomainDidChange, object: ask.scope.owner.orgID)
        }
        guard seen.domain == ask.reviewed else { throw FormsDomainRefusal.changed }
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "not_found": "DNS has no record for this name yet."
        case "wrong_target": "The CNAME points somewhere else."
        case "proof_missing": "The ownership TXT record is missing."
        case "no_target": "This instance has no forms host to point at."
        case "lookup_error": "DNS lookup failed. Try again shortly."
        case "pending": "Not verified yet. Links use the shared host until it resolves."
        case "unset": "No custom domain is set."
        default: "Not verified yet."
        }
    }
}

private struct FormDNSRecord: View {
    let type: String
    let name: String
    let value: String
    let ok: Bool
    var optional = false
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(type).font(.caption.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(WTheme.fill, in: Capsule())
                if optional { Text("Optional").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Image(systemName: ok ? "checkmark.circle.fill" : "circle.dotted")
                    .foregroundStyle(ok ? WTheme.positive : WTheme.inkTertiary)
                    .accessibilityLabel(ok ? "Found" : "Not found yet")
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            FormSnippet(title: "Name", code: name)
            FormSnippet(title: "Value", code: value)
        }
    }
}
