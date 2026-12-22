import SwiftUI

// MARK: - Activity

/// What a teammate is doing, in words, from their presence meta. Never shows a raw id or path.
struct PresenceActivity: Equatable {
    enum Tone { case hot, cool, idle }

    let label: String
    let tone: Tone
    let symbol: String?

    init(_ meta: PresenceMeta?) {
        let noun = meta?.resource.map(Self.noun(for:)) ?? ""
        switch meta?.action {
        case "replying":
            self.init(label: "Replying to a message", tone: .hot, symbol: "arrowshape.turn.up.left")
        case "editing":
            self.init(label: noun.isEmpty ? "Editing" : "Editing \(noun)", tone: .hot, symbol: "pencil")
        case "viewing" where meta?.resource != nil:
            self.init(label: noun.isEmpty ? "Viewing" : "Viewing \(noun)", tone: .cool, symbol: "eye")
        case "idle":
            self.init(label: "Away", tone: .idle, symbol: "moon")
        default:
            if let section = meta?.page.flatMap(Self.section(for:)) {
                self.init(label: "In \(section)", tone: .idle, symbol: nil)
            } else {
                self.init(label: "Online", tone: .idle, symbol: nil)
            }
        }
    }

    private init(label: String, tone: Tone, symbol: String?) {
        self.label = label
        self.tone = tone
        self.symbol = symbol
    }

    var color: Color {
        switch tone {
        case .hot: WTheme.presenceEditing
        case .cool: WTheme.presenceViewing
        case .idle: WTheme.inkTertiary
        }
    }

    /// "a campaign" for `campaign:<id>`; empty for keys nobody names.
    static func noun(for resource: String) -> String {
        switch resource.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "" {
        case "automation": "an automation"
        case "campaign": "a campaign"
        case "contact": "a contact"
        case "thread": "a conversation"
        case "social": "a social conversation"
        case "deal": "a deal"
        case "task": "a task"
        case "template": "a template"
        case "form": "a form"
        case "mailbox": "a mailbox"
        case "integration_connection": "an integration"
        case "report": "a client report"
        case "lead": "a lead"
        default: ""
        }
    }

    /// The dashboard area a page path belongs to, for "In Campaigns"; nil outside the dashboard.
    static func section(for page: String) -> String? {
        let parts = page.split(separator: "/").map(String.init)
        guard parts.first == "app" else { return nil }
        guard parts.count > 1 else { return "Home" }
        switch parts[1] {
        case "unibox": return parts.count > 2 && parts[2] == "social" ? "Social inbox" : "Inbox"
        case "campaigns": return "Campaigns"
        case "contacts", "segments": return "Contacts"
        case "crm": return "CRM"
        case "emails": return "Mailboxes"
        case "analytics": return "Analytics"
        case "deliverability": return "Deliverability"
        case "placement": return "Placement tests"
        case "automations": return "Automations"
        case "forms": return "Forms"
        case "reports": return "Client reports"
        case "templates": return "Templates"
        case "integrations": return "Integrations"
        case "leads": return "Lead finder"
        case "audit": return "Activity"
        case "agency": return "Agency"
        case "settings": return "Settings"
        default: return nil
        }
    }
}

// MARK: - Jumps

/// Where tapping a teammate leads (their record, else its page), same workspace only and only while activity is shared.
enum CollaborationJump {
    struct Target: Equatable {
        let route: AppRoute
        /// True when it opens the teammate's exact record, false for the page around it.
        let exact: Bool
    }

    /// A reviewed jump that opens only while the same ticket can still be drawn from live state.
    struct Ticket: Equatable {
        let memberID: String
        let page: String?
        let resource: String?
        let action: String?
        let target: Target
        let userID: String
        let orgID: String
        let shell: String
        let origin: String
        /// The sign-in it was drawn in (`SessionStore.clientPreviewSignIn`).
        let signIn: Int
    }

    /// The jump `memberID`'s latest presence offers right now, or nil when it offers none.
    @MainActor
    static func ticket(for memberID: String, env: AppEnvironment) -> Ticket? {
        let session = env.session
        guard session.phase == .ready, !session.isSwitchingOrganization, session.activeClientPreview == nil,
              let userID = session.user?.id, let orgID = session.currentOrgID, memberID != userID,
              let policy = env.realtime.effectivePolicy, policy.activity, policy.userID == userID, policy.orgID == orgID,
              let meta = env.realtime.presence.identity(of: memberID),
              let target = target(for: meta, env: env)
        else { return nil }
        return Ticket(memberID: memberID, page: meta.page, resource: meta.resource, action: meta.action, target: target,
                      userID: userID, orgID: orgID, shell: session.shellIdentity, origin: APIClient.originKey(),
                      signIn: session.clientPreviewSignIn)
    }

    /// Whether `ticket` still describes what the teammate is doing and where this member is.
    @MainActor
    static func stillValid(_ ticket: Ticket, env: AppEnvironment) -> Bool {
        Self.ticket(for: ticket.memberID, env: env) == ticket
    }

    @MainActor
    static func target(for meta: PresenceMeta, env: AppEnvironment) -> Target? {
        if let resource = meta.resource, let route = AppRoute(presenceResource: resource), permitted(route, env) {
            return Target(route: route, exact: AppRoute.isRecord(route))
        }
        // A page is a teammate-supplied string: only a bare dashboard path, read as the list around any record it names.
        guard let page = meta.page, page.hasPrefix("/app/"), !page.contains("?"), !page.contains("#"),
              case let .success(parsed) = AppLinkParser.parse(page, dashboard: nil)
        else { return nil }
        let route = enclosing(parsed)
        guard permitted(route, env) else { return nil }
        return Target(route: route, exact: false)
    }

    /// The page around a record a path names; a path is never taken as the teammate's exact record.
    private static func enclosing(_ route: AppRoute) -> AppRoute {
        switch route {
        case .thread: .inbox
        case .campaign: .campaigns
        case .contact: .contacts
        case .mailbox: .mailboxes
        case .automation: .automations
        case .form: .forms
        case .placementTest, .placementBatch: .placement
        case .socialThread: .social
        case .lead: .tool(.leads)
        case .report: .reports
        case .deal: .deals
        case .task: .tasks
        case .segment: .tool(.segments)
        case .template: .settings(.templates)
        case .integrationConnection, .integrationProvider, .integrationEntry: .integrations
        default: route
        }
    }

    /// Whether following a teammate may open `route`: its own gate, minus account, approval, billing, vendor, agency and connection pages.
    @MainActor
    static func permitted(_ route: AppRoute, _ env: AppEnvironment) -> Bool {
        guard route.scope == .workspace, route.allowed(env) else { return false }
        switch route {
        case .assistant, .slackLink, .oauthReview, .cliReview, .invitation, .passwordReset,
             .vendorImport, .storeOrder, .storeOrders, .storeDomains, .mailboxResources, .communityApp, .agency, .agencyPage, .settings(.billing),
             .workspacePage(.connections), .workspacePage(.mailboxSignIn), .workspacePage(.warmblyCloud):
            return false
        case let .tool(tool):
            switch tool {
            case .agency, .data, .migration, .imports: return false
            default: return true
            }
        default:
            return true
        }
    }
}

// MARK: - Connection

/// The socket's state in words, for collaboration surfaces.
struct RealtimeConnectionBadge: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        let realtime = env.realtime
        StatusPill(text: text(realtime), tone: tone(realtime.connectionQuality))
            .accessibilityLabel("Live updates: \(text(realtime))")
    }

    private func text(_ realtime: RealtimeService) -> String {
        switch realtime.connectionQuality {
        case .good: return realtime.latencyMs.map { "Live, \($0) ms" } ?? "Live"
        case .degraded: return realtime.latencyMs.map { "Slow, \($0) ms" } ?? "Slow"
        case .poor: return "Very slow"
        case .connecting:
            return realtime.reconnectAttempt > 1 ? "Reconnecting (try \(realtime.reconnectAttempt))" : "Connecting"
        case .offline: return "Offline"
        }
    }

    private func tone(_ quality: RealtimeConnectionQuality) -> Tone {
        switch quality {
        case .good: .emerald
        case .degraded: .amber
        case .poor: .rose
        case .connecting: .sky
        case .offline: .slate
        }
    }
}

// MARK: - Team sheet

/// Everyone online in this workspace, what each is doing, and a tap to go where they are.
struct TeamPresenceSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    /// The reviewed jump, opened only after the sheet is gone and only if it still holds.
    @State private var pending: CollaborationJump.Ticket?

    var body: some View {
        let others = env.realtime.presence.online.filter { $0.id != env.session.user?.id }
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("Connection")
                        Spacer()
                        RealtimeConnectionBadge()
                    }
                    .frame(minHeight: 44)
                    if env.realtime.effectivePolicy?.activity != true, env.realtime.effectivePolicy?.presence == true {
                        Text("This workspace shares who is online but not what anyone is working on.")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
                Section(others.isEmpty ? "Nobody else is online" : "\(others.count) online") {
                    ForEach(others) { member in
                        TeammateRow(member: member) { ticket in
                            pending = ticket
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Teammates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .onDisappear {
            guard let ticket = pending else { return }
            pending = nil
            if CollaborationJump.stillValid(ticket, env: env) {
                router.open(ticket.target.route)
            } else {
                router.notice = "Your teammate moved on, or your access changed, before that opened. Nothing was opened."
            }
        }
        .onChange(of: env.session.currentOrgID) { _, _ in
            // A teammate list belongs to the workspace it was opened in.
            pending = nil
            dismiss()
        }
    }
}

/// The teammates on one record, for `ResourceViewers`.
struct ResourceViewersList: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let resource: String

    var body: some View {
        let viewers = env.realtime.presence.viewers(of: resource, excluding: env.session.user?.id)
        VStack(alignment: .leading, spacing: 0) {
            // Scrolls only when larger text or many teammates outgrow the space.
            ViewThatFits(in: .vertical) {
                rows(viewers)
                ScrollView { rows(viewers) }
            }
            HStack {
                RealtimeConnectionBadge()
                Spacer()
                Button("Done") { dismiss() }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .frame(minWidth: 280)
        .presentationDetents([.medium, .large])
        .onChange(of: env.session.currentOrgID) { _, _ in dismiss() }
    }

    private func rows(_ viewers: [PresenceMember]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(viewers.isEmpty ? "Nobody else is here now" : "On this record")
                .font(.caption2.weight(.semibold))
                .textCase(.uppercase)
                .tracking(1.4)
                .foregroundStyle(WTheme.inkTertiary)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 6)
            ForEach(viewers) { member in
                TeammateRow(member: member, onOpen: nil)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One teammate: avatar, name, activity, and a jump when it leads somewhere this member may open.
struct TeammateRow: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dynamicTypeSize) private var typeSize
    let member: PresenceMember
    /// Nil hides the jump, as on the record the member already has open.
    let onOpen: ((CollaborationJump.Ticket) -> Void)?
    /// The jump as the member saw it when they tapped; it closes when the teammate's activity moves.
    @State private var reviewing: CollaborationJump.Ticket?

    var body: some View {
        let meta = latest
        // Without shared activity only who is online shows, never a page or record.
        let activity = PresenceActivity(env.realtime.effectivePolicy?.activity == true ? meta : nil)
        let ticket = onOpen == nil ? nil : CollaborationJump.ticket(for: member.id, env: env)
        let name = meta?.name ?? "Teammate"
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                WAvatar(name: name, imageURL: meta?.avatar, seed: member.id, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    Label {
                        Text(activity.label)
                    } icon: {
                        if let symbol = activity.symbol { Image(systemName: symbol) }
                    }
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
                    .foregroundStyle(activity.color)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                }
            }
            .accessibilityElement(children: .combine)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            if let ticket, onOpen != nil {
                Button {
                    reviewing = ticket
                } label: {
                    Text(ticket.target.exact ? "Open" : "Go there")
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(ticket.target.exact ? "Open what \(name) has open" : "Go to the page \(name) is on")
            }
        }
        .frame(minHeight: 44)
        .confirmationDialog(Text(question(name)), isPresented: Binding(
            get: { reviewing != nil }, set: { if !$0 { reviewing = nil } }
        ), titleVisibility: .visible, presenting: reviewing) { frozen in
            Button(frozen.target.exact ? "Open \(frozen.target.route.title)" : "Go to \(frozen.target.route.title)") {
                reviewing = nil
                // Opens only what was reviewed, and only while it still is what the teammate is doing.
                guard CollaborationJump.stillValid(frozen, env: env) else { return }
                onOpen?(frozen)
            }
            Button("Cancel", role: .cancel) { reviewing = nil }
        } message: { frozen in
            if !frozen.target.exact {
                Text("Their exact record is not shared, so this opens the page around it.")
            }
        }
        .onChange(of: ticket) { _, now in
            // The teammate moved, left, or this member's access changed: the question no longer stands.
            if let reviewing, reviewing != now { self.reviewing = nil }
        }
    }

    private func question(_ name: String) -> String {
        guard let reviewing else { return "" }
        return reviewing.target.exact ? "Open what \(name) has open?" : "Go to the page \(name) is on?"
    }

    /// The record list shows the meta on this record; the team list the member's most recent one.
    private var latest: PresenceMeta? {
        onOpen == nil ? member.primary : env.realtime.presence.identity(of: member.id) ?? member.primary
    }
}
