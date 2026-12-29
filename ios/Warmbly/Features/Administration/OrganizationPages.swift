import Combine
import SwiftUI

/// Loads one document for a settings page and reloads it on writes, realtime and workspace switches.
@MainActor @Observable
final class AdminDocument {
    private(set) var value: WorkspaceDocument?
    private(set) var issue: String?
    private var generation = 0

    func load(_ api: APIClient, _ path: String, org: String?, current: @escaping @MainActor () -> String?) async {
        generation += 1
        let request = generation
        do {
            let response: WorkspaceValue = try await api.get(path)
            guard request == generation, org == current() else { return }
            value = response.record
            issue = nil
        } catch is CancellationError {
        } catch {
            if request == generation { issue = error.localizedDescription }
        }
    }

    func replace(_ document: WorkspaceDocument) {
        generation += 1
        value = document
        issue = nil
    }

    func reset() {
        generation += 1
        value = nil
        issue = nil
    }
}

private struct AdminLoader: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let document: AdminDocument
    let path: String
    var domain: RealtimeDomain = .settings
    @State private var revision = 0

    private struct Key: Equatable {
        let org: String?
        let revision: Int
    }

    func body(content: Content) -> some View {
        content
            .overlay { if document.value == nil, document.issue == nil { ProgressView() } }
            .task(id: Key(org: env.session.currentOrgID, revision: revision)) { await reload() }
            .refreshable { await reload() }
            .onChange(of: env.session.currentOrgID) { document.reset() }
            .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
            .onChange(of: env.realtime.pulse(for: domain)) { revision += 1 }
    }

    private func reload() async {
        let session = env.session
        await document.load(env.api, path, org: session.currentOrgID) { session.currentOrgID }
    }
}

extension View {
    func adminLoad(_ document: AdminDocument, _ path: String, domain: RealtimeDomain = .settings) -> some View {
        modifier(AdminLoader(document: document, path: path, domain: domain))
    }
}

struct AdminIssueRow: View {
    let document: AdminDocument

    var body: some View {
        if let issue = document.issue {
            Section {
                Label(document.value == nil ? issue : "Couldn't refresh. Showing the last values loaded.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
            }
        }
    }
}

// MARK: - Brand

/// `organization/brand`: the workspace's name, logo, accent and link on its public pages.
struct OrganizationBrandView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var document = AdminDocument()
    @State private var draft: WorkspaceDocument = [:]
    @State private var loadedFrom: WorkspaceDocument = [:]
    @State private var action = WorkspaceAction()

    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    private var editable: [String] { ["display_name", "accent_color", "website_url", "hide_powered_by"] }
    private var dirty: Bool { draft != loadedFrom }

    var body: some View {
        Form {
            AdminIssueRow(document: document)
            if let view = document.value {
                content(view)
            }
        }
        .navigationTitle("Brand")
        .navigationBarTitleDisplayMode(.inline)
        .adminLoad(document, "organization/brand")
        .onChange(of: document.value) { _, view in
            guard let view, !dirty || loadedFrom.isEmpty else { return }
            let brand = view.object("brand").only(editable)
            draft = brand
            loadedFrom = brand
        }
        .toolbar {
            if canEdit {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!dirty || action.busy || !validURL)
                }
            }
        }
        .workspaceAction(action)
    }

    private var validURL: Bool {
        let url = draft.text("website_url").trimmedField
        return url.isEmpty || url.lowercased().hasPrefix("https://")
    }

    @ViewBuilder private func content(_ view: WorkspaceDocument) -> some View {
        let brand = view.object("brand")
        let effective = view.object("effective")
        let fullWhiteLabel = effective.flag("full_white_label")
        Section {
            HStack(spacing: 14) {
                AdminAvatar(url: effective.object("brand").text("logo_url"), fallback: effective.object("brand").text("name"),
                            size: 52, square: true, tint: Color(adminHex: effective.object("brand").text("accent_color"), fallback: WTheme.accentDeep))
                VStack(alignment: .leading, spacing: 3) {
                    Text(effective.object("brand").text("name", "Workspace")).font(.headline)
                    Text(sourceLabel(effective.text("source"))).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
            }
            .padding(.vertical, 4)
            if !view.text("portal_base_url").isEmpty {
                AdminCopyRow(title: "Public pages", value: view.text("portal_base_url"))
            }
        } header: {
            Text("What visitors see")
        } footer: {
            if !view.object("inherited").isEmpty {
                Text("While this workspace sets nothing of its own, its agency's brand shows instead.")
            }
        }
        portal(view)
        Section {
            WorkspaceFields(data: $draft, fields: [
                .init("display_name", "Display name"),
                .init("website_url", "Website (https only)", .url),
            ])
            AdminColorField(title: "Accent color", hex: $draft.string("accent_color"), allowsEmpty: true)
            Toggle("Hide \u{201C}Powered by\u{201D}", isOn: $draft.flag("hide_powered_by"))
                .disabled(!fullWhiteLabel)
        } header: {
            Text("Brand")
        } footer: {
            if !validURL {
                Text("The website must start with https://.").foregroundStyle(WTheme.negative)
            } else if !fullWhiteLabel {
                Text("Removing the attribution needs a plan with full white label, which this workspace doesn’t have.")
            } else {
                Text("Shown on forms, reports and client pages.")
            }
        }
        .disabled(!canEdit)
        if canEdit {
            Section {
                if !brand.text("logo_url").isEmpty {
                    LabeledContent("Logo") {
                        AdminAvatar(url: brand.text("logo_url"), fallback: brand.text("display_name"), size: 40, square: true)
                    }
                }
                AdminPhotoButton(title: brand.text("logo_url").isEmpty ? "Upload logo" : "Replace logo", png: true) { file in
                    let updated: WorkspaceValue = try await env.api.postMultipart("organization/brand/logo", fields: [:], file: file)
                    if !updated.record.isEmpty { document.replace(updated.record) }
                }
                if !brand.text("logo_url").isEmpty {
                    WorkspaceButton("Remove logo", symbol: "trash", destructive: true, confirmation: "Remove the brand logo?") {
                        let updated = try await env.api.change(.delete, "organization/brand/logo")
                        if !updated.record.isEmpty { document.replace(updated.record) }
                    }
                }
            } header: {
                Text("Logo")
            }
            Section {
                WorkspaceButton("Reset brand", symbol: "arrow.counterclockwise", destructive: true,
                                confirmation: "Reset the brand? Its name, logo, color and website are cleared, and the default shows again.") {
                    let updated = try await env.api.change(.delete, "organization/brand")
                    loadedFrom = [:]
                    if !updated.record.isEmpty { document.replace(updated.record) }
                }
            }
        }
    }

    /// Where connect links and reports are served (`portal_host`, `portal_source`), as the dashboard's branding page says.
    @ViewBuilder private func portal(_ view: WorkspaceDocument) -> some View {
        let host = view.text("portal_host")
        let agency = view.text("portal_source") == "agency" && !host.isEmpty
        Section {
            if !host.isEmpty {
                LabeledContent(agency ? "Agency domain" : "Portal address") { Text(host).textSelection(.enabled) }
            }
            if FormsDomainAccess(env.session).read {
                NavigationLink { FormsDomainView() } label: { Label("Forms domain", systemImage: "globe") }
            }
        } header: {
            Text("Domain")
        } footer: {
            Text(agency
                 ? "Connect links and reports are served on your agency\u{2019}s domain, \(host). A domain set for this workspace serves its forms."
                 : "Connect links and reports are served on the portal address. A domain set for this workspace serves its forms.")
        }
    }

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "workspace": "This workspace's brand"
        case "agency": "The agency's brand"
        default: "The default brand"
        }
    }

    private func save() {
        var body = draft
        body["website_url"] = .string(draft.text("website_url").trimmedField)
        body["display_name"] = .string(draft.text("display_name").trimmedField)
        body["hide_powered_by"] = .bool(draft.flag("hide_powered_by"))
        action.run({
            let updated = try await env.api.change(.put, "organization/brand", body)
            loadedFrom = [:]
            if !updated.record.isEmpty { document.replace(updated.record) }
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Website tracking

/// `website-tracking/settings`: the visitor script, consent, location precision, hosts and retention.
struct WebsiteTrackingView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var document = AdminDocument()
    @State private var draft: WorkspaceDocument = [:]
    @State private var loadedFrom: WorkspaceDocument = [:]
    @State private var action = WorkspaceAction()

    private let editable = ["enabled", "consent_mode", "location_precision", "allowed_hosts", "retention_days"]
    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    private var changes: WorkspaceDocument { draft.filter { loadedFrom[$0.key] != $0.value } }

    var body: some View {
        Form {
            AdminIssueRow(document: document)
            if let settings = document.value {
                content(settings)
            }
        }
        .navigationTitle("Website tracking")
        .navigationBarTitleDisplayMode(.inline)
        .adminLoad(document, "website-tracking/settings")
        .onChange(of: document.value) { _, settings in
            guard let settings, changes.isEmpty || loadedFrom.isEmpty else { return }
            draft = settings.only(editable)
            loadedFrom = draft
        }
        .toolbar {
            if canEdit {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(changes.isEmpty || action.busy)
                }
            }
        }
        .workspaceAction(action)
    }

    private var retention: Binding<Int> {
        Binding(get: { min(max(draft.int("retention_days", 90), 7), 365) },
                set: { draft["retention_days"] = .integer($0) })
    }

    @ViewBuilder private func content(_ settings: WorkspaceDocument) -> some View {
        Section {
            Toggle("Track website visits", isOn: $draft.flag("enabled"))
        } footer: {
            Text("Visits by known contacts appear on their timeline. Visitors who send Global Privacy Control or Do Not Track are never recorded, and a contact's visits are deleted with the contact.")
        }
        .disabled(!canEdit)
        Section("Privacy") {
            Picker("Consent", selection: $draft.string("consent_mode", default: "explicit")) {
                Text("Wait for consent").tag("explicit")
                Text("Track until refused").tag("implicit")
            }
            Picker("Location", selection: $draft.string("location_precision", default: "country")) {
                Text("None").tag("none")
                Text("Country").tag("country")
                Text("City").tag("city")
            }
            Stepper(value: retention, in: 7...365, step: 7) {
                LabeledContent("Keep visits", value: "\(retention.wrappedValue) days")
            }
        }
        .disabled(!canEdit)
        Section {
            WorkspaceStringList(title: "Allowed sites", values: $draft.strings("allowed_hosts"))
        } footer: {
            Text("Only pages on these hosts are recorded. Leave it empty to accept any site that loads the script.")
        }
        .disabled(!canEdit)
        Section {
            AdminCopyRow(title: "Site key", value: settings.text("site_key"))
            AdminCopyRow(title: "Script", value: snippet(settings))
            ShareLink(item: snippet(settings)) { Label("Share the script", systemImage: "square.and.arrow.up") }
                .frame(minHeight: 44)
            if canEdit {
                WorkspaceButton("Rotate site key", symbol: "arrow.triangle.2.circlepath", destructive: true,
                                confirmation: "Rotate the site key? Pages with the old script stop recording until they use the new one.") {
                    let updated = try await env.api.change(.post, "website-tracking/settings/rotate-key")
                    if !updated.record.isEmpty { document.replace(updated.record) }
                }
            }
        } header: {
            Text("Install")
        } footer: {
            if settings.text("tracking_host").isEmpty {
                Text("This server has no tracking host configured, so the script points at a placeholder.")
            } else {
                Text("Paste the script into every page's <head>.")
            }
        }
    }

    private func snippet(_ settings: WorkspaceDocument) -> String {
        let host = settings.text("tracking_host").trimmedField
        var base = "https://<your-tracking-host>"
        if !host.isEmpty {
            let bare = host.replacingOccurrences(of: #":\d+$"#, with: "", options: .regularExpression)
            let ported = host.range(of: #":\d+$"#, options: .regularExpression) != nil && !host.hasSuffix(":443")
            let local = bare == "localhost" || bare.hasSuffix(".localhost") || bare.hasPrefix("127.")
            base = (ported || local ? "http://" : "https://") + host
        }
        let consent = draft.text("consent_mode", settings.text("consent_mode")) == "implicit" ? " data-consent=\"implicit\"" : ""
        return """
        <script>window.warmbly=window.warmbly||function(){(window.warmbly.q=window.warmbly.q||[]).push(arguments)};</script>
        <script async src="\(base)/tracking.js" data-site="\(settings.text("site_key"))"\(consent)></script>
        """
    }

    private func save() {
        var body = changes
        if let hosts = body["allowed_hosts"] { body["allowed_hosts"] = .strings(hosts.strings) }
        action.run({
            let updated = try await env.api.change(.patch, "website-tracking/settings", body)
            loadedFrom = [:]
            if !updated.record.isEmpty { document.replace(updated.record) }
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Limits

/// A limit as `organization/current/limits` reports it.
enum LimitReading: Equatable {
    case capped(Int)
    /// Omitted or null, which the server documents as no cap.
    case unlimited
    /// Missing or malformed: shown as unavailable, never as zero or unlimited.
    case unknown
}

private struct LimitField: Identifiable, Hashable {
    let key: String
    let label: String
    let hint: String
    var id: String { key }

    static let mailboxes = "max_email_accounts"

    static let all: [LimitField] = [
        .init(key: mailboxes, label: "Mailboxes", hint: "More connected sending mailboxes"),
        .init(key: "max_campaigns", label: "Campaigns (lifetime)", hint: "Higher cap on total campaigns created"),
        .init(key: "max_active_campaigns", label: "Active campaigns", hint: "More campaigns running at the same time"),
        .init(key: "max_team_members", label: "Team members", hint: "More seats on this workspace"),
        .init(key: "max_contacts", label: "Contacts", hint: "Store more recipient records"),
        .init(key: "daily_campaign_limit", label: "Daily sends", hint: "Send more campaign emails per day"),
    ]

    static func named(_ key: String) -> LimitField? { all.first { $0.key == key } }

    /// What `counts` (or `mailboxes.used`) reports; nil when absent or not a whole number.
    func used(_ data: WorkspaceDocument) -> Int? {
        if key == Self.mailboxes, case .object(let mailboxes)? = data["mailboxes"], let used = Self.whole(mailboxes["used"]) {
            return used
        }
        guard case .object(let counts)? = data["counts"] else { return nil }
        let name = switch key {
        case Self.mailboxes: "email_accounts"
        case "max_campaigns": "total_campaigns"
        case "max_active_campaigns": "active_campaigns"
        case "max_team_members": "total_members"
        case "max_contacts": "total_contacts"
        default: "emails_sent_today"
        }
        return Self.whole(counts[name])
    }

    /// `limits` omits an uncapped field; `mailboxes.allowance` is null when unlimited.
    func limit(_ data: WorkspaceDocument) -> LimitReading {
        if key == Self.mailboxes, case .object(let mailboxes)? = data["mailboxes"] {
            switch mailboxes["allowance"] {
            case .null?: return .unlimited
            case nil: return mailboxes.text("basis") == "unlimited" ? .unlimited : .unknown
            case let value?: return Self.whole(value).map(LimitReading.capped) ?? .unknown
            }
        }
        guard case .object(let limits)? = data["limits"] else { return .unknown }
        switch limits[key] {
        case nil, .null?: return .unlimited
        case let value?: return Self.whole(value).map(LimitReading.capped) ?? .unknown
        }
    }

    static func whole(_ value: WorkspaceValue?) -> Int? {
        guard case .number(let n)? = value, let i = PreciseInteger.exact(n), i >= 0 else { return nil }
        return i
    }
}

/// The request form's rules, as `CreateLimitIncreaseRequest` and the web form hold them.
private enum LimitRequestRules {
    /// `limit_increase_requests.requested` is a Postgres integer.
    static let maxAmount = Int(Int32.max)
    /// The web form's minimum.
    static let reasonMin = 10
    /// `binding:"max=2000"` counts Go runes, which are Unicode scalars.
    static let reasonMax = 2000

    static func amount(_ text: String, above current: Int) -> (value: Int?, problem: String?) {
        switch PreciseInteger.parse(text, range: 1...maxAmount, unit: "") {
        case .empty: return (nil, nil)
        case .invalid(let message): return (nil, message)
        case .value(let n):
            if n <= current { return (nil, "Ask for more than the current \(current.formatted()).") }
            return (n, nil)
        }
    }

    static func reasonProblem(_ trimmed: String) -> String? {
        if trimmed.count < reasonMin { return "Add a reason of at least \(reasonMin) characters." }
        let length = trimmed.unicodeScalars.count
        if length > reasonMax { return "Keep the reason to \(reasonMax.formatted()) characters; it is \(length.formatted()) now." }
        return nil
    }
}

/// One limit that can be asked about now: capped, with no request waiting, and open to this plan.
private struct LimitChoice: Identifiable, Equatable {
    let field: LimitField
    let current: Int
    let used: Int?
    var id: String { field.key }
}

/// What a request may be sent against, read fresh for this member, workspace, server and access.
private struct LimitRequestContext: Equatable {
    let owner: WorkspaceOwner
    let origin: String
    let access: String
    let choices: [LimitChoice]
    /// Fields with a request waiting for review, and what each asked for.
    let pending: [String: Int]
    let mailboxOnly: Bool
}

/// Exactly what the member confirmed; it is sent only if the same field and limit are still offered.
private struct LimitRequestDraft: Equatable, Identifiable {
    let owner: WorkspaceOwner
    let origin: String
    let access: String
    let identity: Int
    let field: LimitField
    let previous: Int
    let requested: Int
    let reason: String
    var id: String { field.key }

    func matches(_ context: LimitRequestContext?) -> Bool {
        guard let context, context.owner == owner, context.origin == origin, context.access == access,
              let choice = context.choices.first(where: { $0.field == field }) else { return false }
        return choice.current == previous && requested > choice.current
    }
}

/// Workspace limits and limit-increase requests; a request asks an operator to review, nothing is bought or changed.
struct OrganizationLimitsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    /// The shell's status store, whose `subscription/features` read says whether this plan sends.
    @Environment(WorkspaceStatusStore.self) private var status: WorkspaceStatusStore?
    @State private var limits = WorkspaceLoad()
    @State private var requests = WorkspaceLoad()
    @State private var reading: Task<Void, Never>?
    @State private var asking = false
    @State private var notice: String?

    private struct Key: Equatable {
        let owner: WorkspaceOwner?
        let access: String
        let origin: String
    }

    private static var limitsQuery: WorkspaceQuery { WorkspaceQuery("organization/current/limits") }

    private func requestsQuery(_ owner: WorkspaceOwner) -> WorkspaceQuery {
        WorkspaceQuery("organization/\(owner.orgID)/limit-requests")
    }

    var body: some View {
        let session = env.session
        let owner = session.workspaceOwner
        let access = session.shellIdentity
        List {
            if session.restricted || owner == nil {
                Section {
                    Label("Limits are shown to members with access to the whole workspace.", systemImage: "lock")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            } else if let page = limits.page, limits.shows(owner, access: access) {
                if let issue = limits.issue {
                    staleRow(issue)
                }
                planSection(session)
                usage(page.root)
                storage(page.root)
                requestSection
                requestRows(owner, access: access)
            } else if let issue = limits.issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { reread() }.frame(minHeight: 44).disabled(limits.loading)
                }
            } else {
                Section { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Limits")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await readAll() }
        .task(id: Key(owner: owner, access: access, origin: APIClient.originKey())) {
            reading?.cancel()
            notice = nil
            guard owner != nil, !session.restricted else {
                limits.reset()
                requests.reset()
                asking = false
                return
            }
            await readAll()
        }
        .onChange(of: env.realtime.pulse(for: .settings)) { reread() }
        .onChange(of: env.realtime.pulse(for: .billing)) { reread() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { reread() } }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in reread() }
        .onDisappear { reading?.cancel() }
        .sheet(isPresented: $asking) {
            NavigationStack {
                LimitRequestForm(live: requestContext, recheck: { await readAll() }) { sent in
                    notice = "Asked for \(sent.requested.formatted()) \(sent.field.label.lowercased()). It is waiting for review."
                }
            }
        }
    }

    /// Limits, requests and the plan's gates, for the member and workspace open now.
    private func readAll() async {
        let session = env.session
        guard let owner = session.workspaceOwner, !session.restricted else { return }
        let access = session.shellIdentity
        status?.refresh(session)
        async let a: Void = limits.refresh(env.api, Self.limitsQuery, owner: owner, access: access)
        async let b: Void = requests.refresh(env.api, requestsQuery(owner), owner: owner, access: access)
        _ = await (a, b)
    }

    /// One follow-up read at a time; the latest wins.
    private func reread() {
        reading?.cancel()
        reading = Task { await readAll() }
    }

    private func staleRow(_ issue: String) -> some View {
        Section {
            Label("This may be out of date: \(issue)", systemImage: "wifi.exclamationmark")
                .font(.footnote).foregroundStyle(WTheme.warning)
            Button("Try again") { reread() }.frame(minHeight: 44).disabled(limits.loading || requests.loading)
        }
    }

    /// The plan's own gates, said only when the server proved them.
    @ViewBuilder private func planSection(_ session: SessionStore) -> some View {
        if let features = status?.planFeatures(session), let plan = WorkspacePlanStanding.of(features, session) {
            if let note = plan.note(features, session) {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(note.title, systemImage: "info.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WTheme.ink)
                        Text(note.detail).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                }
            } else if plan == .trial {
                Section {
                    Label("On the free trial: sending runs on its daily allowance.", systemImage: "clock")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
        }
    }

    @ViewBuilder private func usage(_ data: WorkspaceDocument) -> some View {
        let pending = pendingFields(data)
        Section {
            ForEach(LimitField.all) { field in
                usageRow(field, data: data, pending: pending[field.key])
            }
        } header: {
            Text("Usage")
        } footer: {
            if let basis = mailboxBasis(data) { Text(basis) }
        }
    }

    @ViewBuilder private func usageRow(_ field: LimitField, data: WorkspaceDocument, pending: Int?) -> some View {
        let used = field.used(data)
        let usedText = used?.formatted() ?? "Unavailable"
        VStack(alignment: .leading, spacing: 6) {
            switch field.limit(data) {
            case .capped(let cap):
                LabeledContent(field.label, value: "\(usedText) of \(cap.formatted())")
                if let used {
                    ProgressView(value: Double(min(used, cap)), total: Double(max(cap, 1)))
                        .tint(used >= cap ? WTheme.negative : (Double(used) >= Double(cap) * 0.8 ? WTheme.warning : WTheme.accentDeep))
                        .accessibilityHidden(true)
                }
            case .unlimited:
                LabeledContent(field.label, value: used == nil ? "Unlimited" : "\(usedText), unlimited")
            case .unknown:
                LabeledContent(field.label, value: used == nil ? "Unavailable" : "\(usedText), limit unavailable")
            }
            if let pending {
                Text("Asked for \(pending.formatted()), waiting for review.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 2)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    /// Why the mailbox allowance is what it is (`MailboxAllowanceBasis`).
    private func mailboxBasis(_ data: WorkspaceDocument) -> String? {
        guard case .object(let m)? = data["mailboxes"] else { return nil }
        switch m.text("basis") {
        case "free": return "Mailboxes: the allowance for a workspace without a paid plan."
        case "override": return "Mailboxes: raised by an approved request."
        case "plan": return "Mailboxes: set by the workspace's plan."
        case "fair_use":
            guard let per = LimitField.whole(m["sends_per_mailbox"]), per > 0 else { return "Mailboxes: one per a share of the plan's daily sends." }
            let daily = LimitField.whole(m["plan_daily_sends"]).map { " (\($0.formatted()) a day)" } ?? ""
            return "Mailboxes: one for every \(per.formatted()) daily sends on the plan\(daily)."
        case "unlimited": return "Mailboxes: no cap on this workspace."
        default: return nil
        }
    }

    @ViewBuilder private func storage(_ data: WorkspaceDocument) -> some View {
        if case .object(let storage)? = data["storage"] {
            let used = LimitField.whole(storage["used_bytes"])
            let limit = LimitField.whole(storage["limit_bytes"]) ?? 0
            Section {
                if let used {
                    LabeledContent("Storage", value: limit > 0
                        ? "\(Int64(used).formatted(.byteCount(style: .file))) of \(Int64(limit).formatted(.byteCount(style: .file)))"
                        : Int64(used).formatted(.byteCount(style: .file)))
                } else {
                    LabeledContent("Storage", value: "Unavailable")
                }
                if storage.flag("over_quota") {
                    Label("Over the storage quota", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                }
            }
        }
    }

    // MARK: Requests

    /// Pending requests by field, from the list and the allowance's own `pending_request`.
    private func pendingFields(_ data: WorkspaceDocument?) -> [String: Int] {
        var pending: [String: Int] = [:]
        if let data, case .object(let m)? = data["mailboxes"], case .object(let open)? = m["pending_request"],
           open.text("status") == "pending", let asked = LimitField.whole(open["requested"]) {
            pending[LimitField.mailboxes] = asked
        }
        if let page = requests.page, requests.shows(env.session.workspaceOwner, access: env.session.shellIdentity) {
            for row in page.rows where row.text("status") == "pending" {
                pending[row.text("field")] = LimitField.whole(row["requested"]) ?? pending[row.text("field")] ?? 0
            }
        }
        return pending
    }

    /// A fresh reading of everything a request is checked against, or nil while any of it is unread or stale.
    private var requestContext: LimitRequestContext? {
        let session = env.session
        guard let owner = session.workspaceOwner, !session.restricted, session.workspaceWritable else { return nil }
        let access = session.shellIdentity
        guard let page = limits.page, limits.shows(owner, access: access), limits.issue == nil,
              requests.page != nil, requests.shows(owner, access: access), requests.issue == nil else { return nil }
        let data = page.root
        let pending = pendingFields(data)
        let mailboxOnly = WorkspacePlanStanding.mailboxOnly(status?.planFeatures(session), session)
        let choices: [LimitChoice] = LimitField.all.compactMap { field in
            guard case .capped(let cap) = field.limit(data), cap < LimitRequestRules.maxAmount,
                  pending[field.key] == nil, !mailboxOnly || field.key == LimitField.mailboxes else { return nil }
            return LimitChoice(field: field, current: cap, used: field.used(data))
        }
        return LimitRequestContext(owner: owner, origin: APIClient.originKey(), access: access,
                                   choices: choices, pending: pending, mailboxOnly: mailboxOnly)
    }

    @ViewBuilder private var requestSection: some View {
        let context = requestContext
        Section {
            Button("Request an increase", systemImage: "arrow.up.circle") {
                notice = nil
                asking = true
            }
            .frame(minHeight: 44)
            .disabled(context?.choices.isEmpty ?? true)
            if let notice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(WTheme.positive)
            }
        } footer: {
            Text(requestFooter(context))
        }
    }

    private func requestFooter(_ context: LimitRequestContext?) -> String {
        let session = env.session
        let review = "Ask for more than your plan or the product cap allows. Warmbly reviews each request, usually within one business day, and may refuse it. Nothing is bought or charged."
        if !session.workspaceWritable { return "This workspace is paused, so no request can be sent from it right now." }
        guard let context else {
            if requests.issue != nil || limits.issue != nil { return "Requests open once the limits and your existing requests are read again." }
            return "Reading your existing requests…"
        }
        var parts: [String] = []
        if context.choices.isEmpty {
            parts.append("Nothing here can be raised now: each limit is unlimited, unavailable, or already has a request waiting for review.")
        } else {
            parts.append(review)
        }
        if context.mailboxOnly {
            parts.append("Only the mailbox allowance can be raised, because this workspace's plan doesn't include sending.")
        }
        return parts.joined(separator: " ")
    }

    @ViewBuilder private func requestRows(_ owner: WorkspaceOwner?, access: String) -> some View {
        Section("Requests") {
            if let page = requests.page, requests.shows(owner, access: access) {
                if let issue = requests.issue {
                    Label("May be out of date: \(issue)", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                    Button("Try again") { reread() }.frame(minHeight: 44).disabled(requests.loading)
                }
                WorkspaceRows(page.rows, empty: "No requests yet.") { row in
                    requestRow(row)
                }
            } else if let issue = requests.issue {
                Text(issue).foregroundStyle(WTheme.negative)
                Button("Try again") { reread() }.frame(minHeight: 44).disabled(requests.loading)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    private func requestRow(_ row: WorkspaceDocument) -> some View {
        let field = LimitField.named(row.text("field"))?.label ?? row.text("field").workspaceLabel
        let from = LimitField.whole(row["current_effective"]).map { $0.formatted() } ?? "?"
        let to = LimitField.whole(row["requested"]).map { $0.formatted() } ?? "?"
        let mine = row.text("submitted_by").lowercased() == env.session.user?.id.lowercased()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(field).font(.body.weight(.medium))
                Spacer()
                AdminChip(row.text("status").workspaceLabel, color: statusColor(row.text("status")))
            }
            Text("\(from) to \(to) · \(AdminFormat.date(row.text("submitted_at")))")
                .font(.subheadline.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
            if row.text("status") == "pending" {
                Text("Waiting for review. The current limit stays until it is approved.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if !row.text("reason").isEmpty {
                Text(row.text("reason")).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(3)
            }
            if !row.text("review_notes").isEmpty, row.text("status") != "pending" {
                Text("Review: \(row.text("review_notes"))").font(.subheadline).foregroundStyle(WTheme.ink)
            }
            // Only the member who asked may withdraw it, and only while it waits.
            if requests.issue == nil, row.text("status") == "pending", mine {
                WorkspaceButton("Withdraw request", destructive: true, confirmation: "Withdraw this request? The current limit stays as it is.") {
                    try await env.api.change(.delete, "limit-requests/\(row.recordID)")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "pending": WTheme.warning
        case "approved": WTheme.positive
        case "rejected": WTheme.negative
        default: WTheme.inkSecondary
        }
    }
}

/// Requests one limit increase, frozen at confirmation and sent only while the same limit is offered to the same member.
private struct LimitRequestForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    /// The parent's fresh reading; nil while anything it rests on is unread, stale or no longer allowed.
    let live: LimitRequestContext?
    let recheck: @MainActor () async -> Void
    let sent: @MainActor (LimitRequestDraft) -> Void

    @State private var field: String?
    @State private var amount = ""
    @State private var reason = ""
    @State private var identity: Int?
    @State private var confirming: LimitRequestDraft?
    @State private var sending = false
    @State private var problem: String?
    /// The last send's answer was lost: nothing is sent again until the request list is read afresh.
    @State private var unsure: LimitRequestDraft?

    private var choice: LimitChoice? {
        guard let field else { return nil }
        return live?.choices.first { $0.field.key == field }
    }

    private var amountCheck: (value: Int?, problem: String?) {
        guard let choice else { return (nil, nil) }
        return LimitRequestRules.amount(amount, above: choice.current)
    }

    private var trimmedReason: String { reason.trimmedField }
    private var reasonProblem: String? { LimitRequestRules.reasonProblem(trimmedReason) }

    private var draft: LimitRequestDraft? {
        guard let live, let choice, let identity, let value = amountCheck.value, reasonProblem == nil else { return nil }
        return LimitRequestDraft(owner: live.owner, origin: live.origin, access: live.access, identity: identity,
                                 field: choice.field, previous: choice.current, requested: value, reason: trimmedReason)
    }

    var body: some View {
        Form {
            if unsure != nil {
                unsureSection
            }
            Section {
                if let live, !live.choices.isEmpty {
                    Picker("Limit", selection: $field) {
                        if field == nil || choice == nil { Text("Choose a limit").tag(String?.none) }
                        ForEach(live.choices) { Text($0.field.label).tag(Optional($0.field.key)) }
                    }
                    .frame(minHeight: 44)
                    if let choice {
                        LabeledContent("Using", value: "\(choice.used?.formatted() ?? "Unavailable") of \(choice.current.formatted())")
                    }
                }
            } footer: {
                if let field, choice == nil {
                    // Never swapped for another limit: the member picks again.
                    Text("\(LimitField.named(field)?.label ?? "That limit") can't be raised right now. It may be unlimited, waiting for review, or no longer part of this plan. Choose another limit.")
                        .foregroundStyle(WTheme.negative)
                } else if live == nil {
                    Text("The limits are being read again. Requests open once they are current.")
                } else if let choice {
                    Text(choice.field.hint)
                }
            }
            Section {
                LabeledContent("Ask for") {
                    TextField(choice.map { "More than \($0.current.formatted())" } ?? "Amount", text: $amount)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .accessibilityLabel("Amount to ask for")
                }
                .frame(minHeight: 44)
                .disabled(choice == nil)
            } footer: {
                if let message = amountCheck.problem {
                    Text(message).foregroundStyle(WTheme.negative)
                } else if let value = amountCheck.value, let choice {
                    Text("\(choice.current.formatted()) to \(value.formatted()).")
                } else {
                    Text("A whole number above the current limit.")
                }
            }
            Section {
                TextField("Why you need it", text: $reason, axis: .vertical)
                    .lineLimit(3...8)
                    .frame(minHeight: 44)
            } footer: {
                let length = trimmedReason.unicodeScalars.count
                if !trimmedReason.isEmpty, let message = reasonProblem {
                    Text(message).foregroundStyle(WTheme.negative)
                } else {
                    Text("A sentence or two on what you are sending and to whom helps the review. \(length.formatted()) of \(LimitRequestRules.reasonMax.formatted()).")
                }
            }
            if let problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                }
            }
        }
        .navigationTitle("Request an increase")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(sending || unsure != nil)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(sending)
            }
            ToolbarItem(placement: .confirmationAction) {
                if sending {
                    ProgressView().accessibilityLabel("Sending")
                } else {
                    Button("Send") {
                        problem = nil
                        confirming = draft
                    }
                    .disabled(draft == nil || unsure != nil)
                }
            }
        }
        .confirmationDialog("Send this request for review?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { asked in
            Button("Send request") { send(asked) }
            Button("Not now", role: .cancel) {}
        } message: { asked in
            Text("\(asked.field.label): from \(asked.previous.formatted()) to \(asked.requested.formatted()).\nReason: \(asked.reason)\nThe current limit stays until the request is approved. Nothing is bought or charged.")
        }
        .task {
            identity = await env.api.identity
            if field == nil, let only = live?.choices.first, live?.choices.count == 1 { field = only.field.key }
        }
        // A different member, workspace, server or role closes the form rather than carrying it over.
        .onChange(of: live?.owner) { old, new in if old != nil, old != new { dismiss() } }
        .onChange(of: live?.access) { old, new in if old != nil, new != nil, old != new { dismiss() } }
        .onChange(of: live) { _, now in settleUnsure(now) }
    }

    private var unsureSection: some View {
        Section {
            Label("The answer to your request didn't arrive. Checking whether it was received before anything is sent again.",
                  systemImage: "questionmark.circle")
                .foregroundStyle(WTheme.warning)
            Button("Check again") { Task { await recheck() } }
                .frame(minHeight: 44)
        }
    }

    /// A fresh list that shows the request settles it as sent; one that does not lets the member send again.
    private func settleUnsure(_ now: LimitRequestContext?) {
        guard let asked = unsure, let now, now.owner == asked.owner else { return }
        if now.pending[asked.field.key] != nil {
            unsure = nil
            sent(asked)
            dismiss()
        } else if now.choices.contains(where: { $0.field == asked.field }) {
            unsure = nil
            problem = "The request didn't arrive. Check the details and send it again if you still want it."
        }
    }

    private func send(_ asked: LimitRequestDraft) {
        confirming = nil
        // The limit, field, member, workspace or access changed since the form was filled in.
        guard asked.matches(live) else {
            problem = "This limit changed since you filled in the form. Review it and confirm again."
            return
        }
        sending = true
        let api = env.api
        Task {
            defer { sending = false }
            do {
                guard await api.identity == asked.identity else {
                    problem = "You signed in again since this form opened, so nothing was sent."
                    return
                }
                _ = try await WorkspaceContext.$origin.withValue(asked.origin) {
                    try await WorkspaceContext.$identity.withValue(asked.identity) {
                        try await WorkspaceContext.$owner.withValue(asked.owner) {
                            try await api.change(.post, "organization/\(asked.owner.orgID)/limit-requests", [
                                "field": .string(asked.field.key),
                                "requested": .integer(asked.requested),
                                "reason": .string(asked.reason),
                            ])
                        }
                    }
                }
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
                sent(asked)
                dismiss()
            } catch let error where DeletionRequest.isUncertain(error) {
                // Never posted again from here: the list decides whether it landed.
                unsure = asked
                await recheck()
            } catch APIError.server(status: 409, payload: _) {
                problem = "A request for this limit is already waiting for review."
                await recheck()
            } catch {
                env.session.notePartnerRefusal((error as? APIError)?.code, in: asked.owner.orgID)
                problem = error.localizedDescription
                await recheck()
            }
        }
    }
}

// MARK: - Ownership

/// `POST organization/transfer-ownership`: the owner hands the workspace to another member.
struct TransferOwnershipView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    var preselected: String?
    @State private var chosen: WorkspaceDocument?
    @State private var search = ""
    @State private var action = WorkspaceAction()

    var body: some View {
        WorkspaceScreen("Transfer ownership", .init("organization/members")) {
            if !env.session.isOwner {
                Section {
                    Label("Only the owner can transfer the workspace.", systemImage: "lock").foregroundStyle(WTheme.inkSecondary)
                }
            }
        } content: { page, _ in
            let candidates = page.rows.filter { row in
                row.text("role") != "owner" && row.text("user_id") != env.session.user?.id
                    && (search.isEmpty || (row.text("name") + " " + row.text("email")).localizedCaseInsensitiveContains(search))
            }
            Section {
                WorkspaceRows(candidates, empty: "There is no other member to hand the workspace to. Invite someone first.") { row in
                    Button {
                        chosen = row
                    } label: {
                        HStack(spacing: 12) {
                            AdminAvatar(url: "", fallback: row.text("name", row.text("email")), size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.text("name", row.text("email"))).foregroundStyle(WTheme.ink)
                                if !row.text("name").isEmpty {
                                    Text(row.text("email")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "crown").foregroundStyle(WTheme.warning)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!env.session.isOwner)
                }
            } header: {
                Text("Choose the new owner")
            } footer: {
                Text("They get full control, including billing, ownership and deleting the workspace. You stay a member as an Admin, and only they can hand ownership back.")
            }
            .onAppear {
                if chosen == nil, let preselected, let row = page.rows.first(where: { $0.text("user_id") == preselected }) {
                    chosen = row
                }
            }
        }
        .searchable(text: $search, prompt: "Find a member")
        .confirmationDialog(chosen.map { "Make \($0.text("name", $0.text("email"))) the owner of \(env.session.currentOrg?.name ?? "this workspace")?" } ?? "",
                            isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
                            titleVisibility: .visible) {
            if let chosen {
                Button("Transfer ownership", role: .destructive) { transfer(to: chosen.text("user_id")) }
            }
            Button("Cancel", role: .cancel) { chosen = nil }
        } message: {
            Text("They get full control and you become an Admin. This needs a recent sign-in.")
        }
        .workspaceAction(action)
    }

    private func transfer(to userID: String) {
        action.run({
            try await env.api.change(.post, "organization/transfer-ownership", ["new_owner_user_id": .string(userID)])
            await env.session.refreshCurrentOrg()
            await env.session.refreshMembership()
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Danger zone

/// Scheduled deletion (`organization/current/danger-zone`, owner only), leaving an agency and leaving the workspace.
struct OrganizationDangerZoneView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var document = AdminDocument()
    @State private var deleting = false

    private var session: SessionStore { env.session }

    var body: some View {
        List {
            if session.isOwner {
                AdminIssueRow(document: document)
                if let status = document.value {
                    deletion(status)
                } else if document.issue != nil {
                    Section {
                        Button("Check status again", systemImage: "arrow.clockwise") { reloadStatus() }
                            .frame(minHeight: 44)
                    } footer: {
                        Text("Deleting the workspace is offered again once its current status is known.")
                    }
                }
            } else {
                Section {
                    LeaveWorkspaceButton()
                } header: {
                    Text("Leave")
                } footer: {
                    Text("Only the owner can delete this workspace or take it out of an agency.")
                }
            }
            if let agency = session.currentAgency {
                agencySection(agency)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Danger zone")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(OwnerLoad(enabled: session.isOwner, document: document))
        .sheet(isPresented: $deleting) {
            if let status = document.value {
                NavigationStack { ScheduleDeletionForm(status: status) { document.replace($0) } }
            }
        }
    }

    private static let statusPath = "organization/current/danger-zone"

    @ViewBuilder private func deletion(_ status: WorkspaceDocument) -> some View {
        let name = status.text("resource_name", "this workspace")
        let record = DeletionRequest.pending(in: status)
        let readable: PendingAccountDeletion? = if case let .readable(pending) = record { pending } else { nil }
        if !DeletionRequest.sameResource(status.text("resource_id"), session.currentOrgID) {
            Section {
                Label("This status is for a different workspace, so it isn't shown.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
                Button("Check status again", systemImage: "arrow.clockwise") { reloadStatus() }
                    .frame(minHeight: 44)
            }
        } else if let readable {
            pendingSection(readable, status: status, name: name)
        } else if DeletionRequest.hasPending(status) {
            Section {
                Label("A deletion is on record for this workspace, but its details couldn't be read.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
                Button("Check status again", systemImage: "arrow.clockwise") { reloadStatus() }
                    .frame(minHeight: 44)
            } header: {
                Text("Delete \(name)")
            } footer: {
                Text("Nothing can be scheduled or cancelled here until its status can be read.")
            }
        } else if document.issue != nil {
            // A failed read never counts as "nothing pending".
            Section {
                Button("Check status again", systemImage: "arrow.clockwise") { reloadStatus() }
                    .frame(minHeight: 44)
            } header: {
                Text("Delete \(name)")
            } footer: {
                Text("Deleting the workspace is offered again once its current status is known.")
            }
        } else if let partner = session.partnerManaged {
            Section {
                Text("\(partner.displayName) manages this workspace. It is ended or restored there, so it can't be deleted from here.")
                    .foregroundStyle(WTheme.inkSecondary)
            } header: {
                Text("Delete \(name)")
            }
        } else {
            Section {
                Button(role: .destructive) { deleting = true } label: {
                    Label("Delete workspace…", systemImage: "trash")
                }
                .frame(minHeight: 44)
            } header: {
                Text("Delete \(name)")
            } footer: {
                Text("Mailboxes, campaigns, contacts and history are deleted once the grace period ends\(Self.graceSuffix(status)), unless you cancel first. Scheduling it doesn't cancel or change the workspace's subscription.")
            }
        }
    }

    private static func graceSuffix(_ status: WorkspaceDocument) -> String {
        let days = status.int("grace_days", 0)
        return days > 0 ? " (\(days) day\(days == 1 ? "" : "s"))" : ""
    }

    @ViewBuilder private func pendingSection(_ pending: PendingAccountDeletion, status: WorkspaceDocument, name: String) -> some View {
        Section {
            Label(pending.phase == .running ? "Deletion in progress" : "Scheduled for deletion", systemImage: "clock.badge.exclamationmark")
                .foregroundStyle(WTheme.negative)
            if case let .other(raw) = pending.phase {
                LabeledContent("Status", value: raw.capitalized)
            }
            deletionDate("Requested", pending.scheduledAt)
            deletionDate("Deletes on or after", pending.executeAfter)
            TimelineView(.everyMinute) { context in
                let left = DeletionTiming.remaining(until: pending.executeAfter, now: context.date)
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Time remaining") { Text(left.text).monospacedDigit() }
                    if left.elapsed, pending.phase == .pending {
                        Text("The removal runs shortly. You can still cancel until it starts.")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Time remaining")
                .accessibilityValue(left.spoken)
            }
            if let reason = pending.reason {
                LabeledContent("Reason") { Text(reason).multilineTextAlignment(.trailing) }
            }
            if pending.phase == .pending, !pending.identifiable {
                Text(DeletionReviewError.unreadable.errorDescription ?? "")
                    .foregroundStyle(WTheme.inkSecondary)
            } else if pending.phase == .pending {
                if session.workspaceWritable {
                    WorkspaceButton("Keep this workspace", symbol: "arrow.uturn.backward",
                                    confirmation: "Cancel the scheduled deletion of \u{201C}\(name)\u{201D}? Everything stays as it is.",
                                    perform: cancelDeletion(pending, status: status))
                } else {
                    Text("The workspace is paused by its reseller, so the deletion can't be cancelled from here.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
        } footer: {
            switch pending.phase {
            case .pending:
                Text("Until then the workspace works as usual: members keep access and campaigns keep running. The deletion can be cancelled until it runs.")
            case .running:
                Text("The removal has started and can no longer be cancelled.")
            case .other:
                Text("This deletion can't be changed here. Pull to refresh to check it again.")
            }
        }
    }

    private func deletionDate(_ label: String, _ date: Date?) -> some View {
        LabeledContent(label) { Text(DeletionTiming.date(date)).monospacedDigit() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(DeletionTiming.spokenDate(date))
    }

    /// Cancels only the deletion that was reviewed, after reading the latest status; an unknown answer is read back, never resent.
    private func cancelDeletion(_ pending: PendingAccountDeletion, status: WorkspaceDocument) -> @MainActor () async throws -> Void {
        let resourceID = status.text("resource_id")
        let document = document
        let api = env.api
        return {
            let latest: WorkspaceDocument
            do {
                let value: WorkspaceValue = try await api.get(Self.statusPath)
                latest = value.record
            } catch let error where error is CancellationError {
                throw error
            } catch {
                throw DeletionReviewError.statusUnread
            }
            guard DeletionRequest.sameResource(latest.text("resource_id"), resourceID) else { throw DeletionReviewError.changed }
            switch DeletionRequest.pending(in: latest) {
            case .none:
                document.replace(latest)
                throw pending.pastDeadline() ? DeletionReviewError.notPendingPastDeadline : DeletionReviewError.noLongerPending
            case .unreadable:
                document.replace(latest)
                throw DeletionReviewError.unreadable
            case let .readable(current):
                // The exact record reviewed: its id, or for an older payload every date, never a replacement.
                guard current.phase == .pending, current.isSame(as: pending) else {
                    document.replace(latest)
                    throw DeletionReviewError.changed
                }
            }
            do {
                try await api.change(.delete, Self.statusPath + "/delete", [:])
            } catch let error where DeletionRequest.isUncertain(error) {
                let after: WorkspaceDocument
                do {
                    let value: WorkspaceValue = try await api.get(Self.statusPath)
                    after = value.record
                } catch {
                    throw DeletionReviewError.unresolved
                }
                guard DeletionRequest.sameResource(after.text("resource_id"), resourceID) else { throw DeletionReviewError.unresolved }
                document.replace(after)
                switch DeletionRequest.pending(in: after) {
                case .none:
                    if pending.pastDeadline() { throw DeletionReviewError.notPendingPastDeadline }
                    return
                case .unreadable:
                    throw DeletionReviewError.unreadable
                case let .readable(current):
                    throw current.isSame(as: pending) ? DeletionReviewError.stillScheduled : DeletionReviewError.changed
                }
            }
            var next = latest
            next["pending_deletion"] = nil
            document.replace(next)
            // An OK past the deadline proves only that nothing was pending when it ran.
            if pending.pastDeadline() { throw DeletionReviewError.notPendingPastDeadline }
        }
    }

    private func reloadStatus() {
        let session = env.session
        let api = env.api
        let document = document
        Task { await document.load(api, Self.statusPath, org: session.currentOrgID) { session.currentOrgID } }
    }

    @ViewBuilder private func agencySection(_ agency: OrganizationMember.AgencyRef) -> some View {
        let org = session.currentOrgID
        Section {
            if session.isOwner, agency.canLeave != false {
                WorkspaceButton("Leave \(agency.name)", symbol: "rectangle.portrait.and.arrow.right", destructive: true,
                                confirmation: "Take this workspace out of \(agency.name)? It keeps its data and the members it added itself. The agency's plan no longer covers it and no plan is bought or restored, so its campaigns can pause until it has a plan of its own. People the agency added lose access. Needs a recent sign-in.") {
                    try session.confirmAgencyLeave(orgID: org, agencyID: agency.id)
                    try await env.api.change(.post, "organization/agency/leave")
                    await session.refreshMembership()
                    await session.refreshCurrentOrg()
                }
            } else {
                Text(session.isOwner ? "\(agency.name) does not allow leaving from here." : "Only the owner can take this workspace out of its agency.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } header: {
            Text("Agency")
        } footer: {
            Text("This workspace is a client of \(agency.name). Leaving removes it from the agency and its staff lose their membership. No plan is bought or restored, so campaigns can pause until the workspace has a plan of its own.")
        }
    }
}

private struct OwnerLoad: ViewModifier {
    let enabled: Bool
    let document: AdminDocument

    func body(content: Content) -> some View {
        if enabled {
            content.adminLoad(document, "organization/current/danger-zone")
        } else {
            content
        }
    }
}

private struct ScheduleDeletionForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let status: WorkspaceDocument
    /// Takes the status with the new pending deletion, so a late read cannot bring the request back.
    var onScheduled: @MainActor (WorkspaceDocument) -> Void
    @State private var typed = ""
    @State private var reason = ""
    /// A schedule's answer was unknown and no read has settled it; nothing more is sent until one does.
    @State private var unresolved = false
    @State private var checking = false
    @State private var checkIssue: String?
    /// An unknown schedule answer whose follow-up read showed nothing pending yet; it may still land.
    @State private var unseen = false
    @State private var checkNotice: String?

    /// Exactly what the member reviewed, for the workspace it was read in.
    private struct Review {
        let org: String?
        let resourceID: String
        let phrase: String
        let graceDays: Int
        let typed: String
        let reason: String
    }

    private static let path = "organization/current/danger-zone"

    private var name: String { status.text("resource_name", "this workspace") }
    // The server compares the organization name; an older payload without the hint shows it as `resource_name`.
    private var phrase: String { status.text("confirmation_hint", status.text("resource_name")) }
    private var graceDays: Int { status.int("grace_days", 0) }
    private var graceText: String {
        graceDays > 0 ? "after \(graceDays) day\(graceDays == 1 ? "" : "s")" : "after the grace period"
    }
    private var alreadyPending: Bool { DeletionRequest.hasPending(status) }

    var body: some View {
        let review = Review(org: env.session.currentOrgID, resourceID: status.text("resource_id"), phrase: phrase,
                            graceDays: graceDays, typed: typed.trimmedField, reason: reason.trimmedField)
        WorkspaceEditor("Delete workspace", submit: "Schedule deletion",
                        valid: DeletionRequest.matches(typed, phrase) && !unresolved && !alreadyPending,
                        confirmation: "Schedule \u{201C}\(name)\u{201D} for deletion? It is deleted \(graceText) unless you cancel before then.") {
            try await schedule(review)
        } content: {
            if alreadyPending {
                Section {
                    Label("This workspace is already scheduled for deletion.", systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(WTheme.negative)
                }
            }
            if unresolved || unseen {
                Section {
                    Label(unresolved
                          ? "We couldn't tell whether the deletion was scheduled. Check before trying again."
                          : DeletionReviewError.notScheduled.errorDescription ?? "",
                          systemImage: "questionmark.circle")
                        .foregroundStyle(WTheme.warning)
                    if let checkNotice {
                        Text(checkNotice).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    if let checkIssue {
                        Text(checkIssue).font(.footnote).foregroundStyle(WTheme.negative)
                    }
                    Button { check() } label: {
                        if checking { ProgressView() } else { Label("Check status", systemImage: "arrow.clockwise") }
                    }
                    .disabled(checking)
                    .frame(minHeight: 44)
                }
            }
            Section("What happens") {
                Text("\(name) and its mailboxes, campaigns, contacts and history are deleted \(graceText), unless you cancel first. Until then it works as usual: members keep access and campaigns keep running.")
                Text("Scheduling this doesn't cancel or change the workspace's subscription, and billing can't be changed in the app.")
                    .foregroundStyle(WTheme.inkSecondary)
                Text("It can't be scheduled while the workspace is connected to Warmbly Cloud or still has purchased mailboxes or domain renewals.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
            .font(.subheadline)
            Section {
                TextField(phrase, text: $typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Type \(phrase) to confirm")
            } header: {
                Text("Type \u{201C}\(phrase)\u{201D} to confirm")
            } footer: {
                Text("Capital letters and spaces at either end don't matter.")
            }
            Section("Reason (optional)") {
                TextField("What made you leave?", text: $reason, axis: .vertical).lineLimit(2...6)
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }

    /// Reads the latest status, then schedules only what was reviewed; an unknown answer is read back, never resent.
    private func schedule(_ review: Review) async throws {
        guard !unresolved else { throw DeletionReviewError.unresolved }
        let fresh = try await latest()
        guard review.org == env.session.currentOrgID, same(fresh, review) else { throw DeletionReviewError.changed }
        // Sending again is the member's own choice, made after the latest read.
        unseen = false
        checkNotice = nil
        guard !DeletionRequest.hasPending(fresh) else {
            onScheduled(fresh)
            return
        }
        var fields: WorkspaceDocument = ["confirmation": .string(review.typed)]
        if !review.reason.isEmpty { fields["reason"] = .string(review.reason) }
        do {
            let created = try await env.api.change(.post, Self.path + "/delete", fields).record
            var next = fresh
            // An empty answer still shows as pending; the reload that follows fills in its dates.
            next["pending_deletion"] = .object(created.isEmpty ? ["status": .string("pending")] : created)
            onScheduled(next)
        } catch let error where DeletionRequest.isUncertain(error) {
            unresolved = true
            guard let after = try? await latest(), same(after, review) else { throw DeletionReviewError.unresolved }
            unresolved = false
            guard DeletionRequest.hasPending(after) else {
                // Not proof it failed: the POST may still land, so nothing is resent and the entries stay.
                unseen = true
                throw DeletionReviewError.notScheduled
            }
            onScheduled(after)
        }
    }

    private func latest() async throws -> WorkspaceDocument {
        do {
            let value: WorkspaceValue = try await env.api.get(Self.path)
            return value.record
        } catch let error where error is CancellationError {
            throw error
        } catch {
            throw DeletionReviewError.statusUnread
        }
    }

    private func same(_ fresh: WorkspaceDocument, _ review: Review) -> Bool {
        let freshPhrase = fresh.text("confirmation_hint", fresh.text("resource_name"))
        return DeletionRequest.sameResource(fresh.text("resource_id"), review.resourceID)
            && DeletionRequest.sameResource(fresh.text("resource_id"), review.org)
            && freshPhrase.lowercased() == review.phrase.lowercased()
            && fresh.int("grace_days", 0) == review.graceDays
            && DeletionRequest.matches(review.typed, freshPhrase)
    }

    /// Settles an unknown answer by reading the status for the same workspace.
    private func check() {
        guard !checking else { return }
        let org = env.session.currentOrgID
        checking = true
        checkIssue = nil
        checkNotice = nil
        Task {
            defer { checking = false }
            do {
                let fresh = try await latest()
                guard org == env.session.currentOrgID, DeletionRequest.sameResource(fresh.text("resource_id"), org) else {
                    checkIssue = "The workspace changed, so this status isn't shown here."
                    return
                }
                unresolved = false
                guard DeletionRequest.hasPending(fresh) else {
                    unseen = true
                    checkNotice = "Checked just now: still no pending deletion is showing. An earlier request may land late, so check again shortly before scheduling again."
                    return
                }
                unseen = false
                onScheduled(fresh)
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
                dismiss()
            } catch {
                checkIssue = DeletionReviewError.unresolved.errorDescription
            }
        }
    }
}
