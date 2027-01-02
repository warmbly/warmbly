import SwiftUI

/// The settings tab: one of the hub layouts over a navigation stack, with the
/// workspace switcher, the browsers it opens over everything and log out. On
/// a wide window the hub becomes a list with the chosen page beside it.
struct MoreRootView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.shellLayout) private var shell
    @State private var store = SettingsHubStore()
    @State private var path: [SettingsDestination] = []
    @State private var pane: SettingsPane?
    @State private var contentWidth: CGFloat?
    @State private var cover: SettingsCover?
    @State private var showSwitcher = false
    @State private var confirmLogout = false

    var body: some View {
        // The shell's estimate covers the first frame, before the page has measured itself.
        let width = contentWidth ?? (shell.windowSize.width - shell.leadingInset)
        let wide = width >= SplitMetrics.detailMinContentWidth
        layout(wide: wide, width: width)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            .onChange(of: wide, initial: true) { _, wide in handOff(wide) }
            .onChange(of: path) { if wide { handOff(true) } }
            .task { await load() }
            .onChange(of: env.realtime.pulse(for: .billing)) { Task { await load() } }
            .onChange(of: env.realtime.pulse(for: .notifications)) { Task { await load() } }
            .onChange(of: env.realtime.pulse(for: .emailAccounts)) { Task { await load() } }
            .onChange(of: env.realtime.pulse(for: .me)) { Task { await load() } }
            .onChange(of: env.realtime.pulse(for: .team)) {
                Task {
                    // A role, scope or grant change applies here without signing out.
                    await env.session.refreshMembership()
                    await env.session.refreshCurrentOrg()
                    await load()
                }
            }
            .onChange(of: env.session.currentOrgID) { workspaceChanged() }
            .onChange(of: HubAccess(env)) { _, access in accessChanged(access) }
            .onChange(of: path.count) { _, count in
                // Back on the hub: pick up whatever the page changed.
                if count == 0 { Task { await load() } }
            }
            .onChange(of: pane) { old, _ in
                // Leaving a page whose changes the list shows; the unread count follows the feed on its own.
                if let left = old?.destination, left.changesHub { Task { await load() } }
            }
            .onChange(of: NotificationUnreadSignal.shared.latest) { _, reading in
                store.applyUnreadSignal(reading, env: env)
            }
            .sheet(isPresented: $showSwitcher) {
                MoreWorkspaceSwitcherSheet()
            }
            .fullScreenCover(item: $cover) { cover in
                switch cover {
                case .mailboxes: MailboxesRootView(onClose: { self.cover = nil })
                case .analytics: AnalyticsRootView(onClose: { self.cover = nil })
                case .deals: CRMDealsView()
                case .tasks: CRMTasksView()
                case .meetings: CRMMeetingsView()
                case .tools: WorkspaceToolsView(showsClose: true)
                case .agency: SettingsAgencyCover()
                }
            }
            .confirmationDialog("Log out of Warmbly?", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("Log out", role: .destructive) {
                    Task { await env.session.logout() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You will need to sign in again on this device.")
            }
            #if DEBUG
            .onAppear(perform: applyDebugLaunch)
            #endif
    }

    @ViewBuilder
    private func layout(wide: Bool, width: CGFloat) -> some View {
        if wide {
            SettingsSplitView(ctx: context, selection: $pane, contentWidth: width, refresh: refresh)
        } else {
            NavigationStack(path: $path) {
                hub
                    .toolbarVisibility(.hidden, for: .navigationBar)
                    .navigationDestination(for: SettingsDestination.self) { destination in
                        SettingsDestinationPage(destination: destination)
                    }
                    .refreshable { await refresh() }
            }
        }
    }

    /// Carries the open page across a resize: pushed when narrow, selected when wide.
    private func handOff(_ wide: Bool) {
        if wide {
            if let first = path.first {
                pane = SettingsPane(first)
                path.removeAll()
            }
        } else {
            if let destination = pane?.destination { path = [destination] }
            pane = nil
        }
    }

    /// Closes whatever the member can no longer open: a role, scope or grant changed.
    private func accessChanged(_ access: HubAccess) {
        store.reset()
        if let index = path.firstIndex(where: { !access.allows($0) }) {
            path.removeSubrange(index...)
        }
        if let destination = pane?.destination, !access.allows(destination) { pane = nil }
        if let open = cover, !access.allows(open) { cover = nil }
        Task { await load() }
    }

    /// Another workspace: nothing from the last one stays on screen. Your own pages stay open.
    private func workspaceChanged() {
        store.reset()
        if let index = path.firstIndex(where: { !$0.isPersonal }) {
            path.removeSubrange(index...)
        }
        if let destination = pane?.destination, !destination.isPersonal { pane = nil }
        cover = nil
        Task { await load() }
    }

    private func refresh() async {
        await load()
        await env.session.refreshCurrentOrg()
    }

    private var context: SettingsHubContext {
        SettingsHubContext(
            store: store,
            present: { target in
                guard HubAccess(env).allows(target) else { return }
                cover = target
            },
            switchWorkspace: { showSwitcher = true },
            logout: { confirmLogout = true }
        )
    }

    private var hub: some View {
        SettingsTilesHub(ctx: context)
    }

    private func load() async {
        await store.load(env)
    }

    #if DEBUG
    /// WARMBLY_DEBUG_SETTINGS opens a page for scripted screenshots; wide, the hand-off selects it.
    private func applyDebugLaunch() {
        guard path.isEmpty, pane == nil, let page = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_SETTINGS"] else { return }
        let destinations: [String: SettingsDestination] = [
            "profile": .profile, "notifications": .notifications, "security": .security, "invitations": .invitations, "privacy": .privacy,
            "billing": .billing, "team": .team, "templates": .templates, "activity": .activity,
            "organization": .organization, "crm": .crm, "limits": .limits,
        ]
        if let destination = destinations[page], HubAccess(env).allows(destination) { path.append(destination) }
        if page == "appearance" { pane = .appearance }
        // A scripted run opens only what this member could open by hand.
        if let target = SettingsCover(rawValue: page), HubAccess(env).allows(target) { cover = target }
    }
    #endif
}

/// One page per destination on any width; a page the member lost access to says so instead of loading.
struct SettingsDestinationPage: View {
    @Environment(AppEnvironment.self) private var env
    let destination: SettingsDestination

    var body: some View {
        if HubAccess(env).allows(destination) {
            switch destination {
            case .profile: ProfileSettingsView()
            case .notifications: NotificationsView()
            case .security: SecurityInfoView()
            case .invitations: PersonalInvitationsView()
            case .privacy: PrivacySettingsView()
            case .billing: BillingView()
            case .team: WorkspaceTeamView()
            case .templates: TemplateLibraryView()
            case .activity: AuditLogView()
            case .organization: OrganizationSettingsView()
            case .crm: CRMWorkspaceView()
            case .limits: OrganizationLimitsView()
            }
        } else if destination == .billing, env.session.billingEnabled == false {
            // Not a role change: this server runs without billing.
            ContentUnavailableView(
                "Billing is off",
                systemImage: "creditcard",
                description: Text("This server runs without billing, so there is no plan or payment to show.")
            )
        } else {
            ContentUnavailableView(
                "Access changed",
                systemImage: "lock",
                description: Text("Your roles in this workspace no longer include this page.")
            )
        }
    }
}

/// The agency pages over everything, with their own stack and a close button.
struct SettingsAgencyCover: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AgencyView()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
        }
    }
}

// MARK: - Workspace switcher

struct MoreWorkspaceSwitcherSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var switchingID: String?
    @State private var showCreate = false
    @State private var orgBeforeCreate: String?
    @State private var errorMessage: String?
    @State private var invitations = PersonalInvitationsStore()
    @State private var pendingJoin: PersonalInvitation?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    EyebrowLabel("Workspaces")
                        .padding(.leading, 4)
                    MoreCard(dividerLeading: 58) {
                        ForEach(env.session.memberships) { membership in
                            if let org = membership.organization {
                                workspaceRow(membership: membership, org: org)
                            }
                        }
                        createRow
                    }
                    if !invitations.open.isEmpty {
                        EyebrowLabel("Invited")
                            .padding(.leading, 4)
                            .padding(.top, 14)
                        MoreCard(dividerLeading: 58) {
                            ForEach(invitations.open) { invitation in
                                invitationRow(invitation)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(WTheme.canvas)
            .navigationTitle("Workspaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert(
                "Couldn't switch workspace",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .confirmationDialog(
                pendingJoin.map { "Join \($0.workspaceName)?" } ?? "",
                isPresented: Binding(get: { pendingJoin != nil }, set: { if !$0 { pendingJoin = nil } }),
                titleVisibility: .visible,
                presenting: pendingJoin
            ) { invitation in
                Button("Join and open") { join(invitation) }
                Button("Cancel", role: .cancel) {}
            } message: { invitation in
                Text(invitation.isRestricted
                    ? "You will see only the campaigns and mailboxes it shares with you."
                    : "You will get the roles it chose for you.")
            }
            .task { await invitations.load(env.api) }
        }
        .tint(WTheme.ink)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(WTheme.canvas)
        .sheet(isPresented: $showCreate, onDismiss: {
            // Creation switches the session into the new workspace; close the
            // switcher too so the user lands straight in it.
            if env.session.currentOrgID != orgBeforeCreate { dismiss() }
        }) {
            WorkspaceCreateFlow(context: .cover, onClose: { showCreate = false })
        }
    }

    private func invitationRow(_ invitation: PersonalInvitation) -> some View {
        Button {
            pendingJoin = invitation
        } label: {
            HStack(spacing: 12) {
                WAvatar(
                    name: invitation.workspaceName,
                    imageURL: invitation.organization?.avatarURL,
                    seed: invitation.organizationID ?? invitation.id,
                    size: 32
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(invitation.workspaceName)
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Text(invitation.isRestricted ? "Invited to shared items" : "Invited")
                        .font(WFont.meta(10, weight: .medium))
                        .foregroundStyle(Tone.amber.color)
                }
                Spacer(minLength: 8)
                if invitations.acceptingID == invitation.id {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Join")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(WTheme.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .disabled(switchingID != nil || invitations.acceptingID != nil)
        .accessibilityLabel("Join \(invitation.workspaceName)")
    }

    /// Accepts, then opens the workspace it joined.
    private func join(_ invitation: PersonalInvitation) {
        Task {
            do {
                try await invitations.accept(invitation, env: env)
                if let orgID = invitation.organizationID {
                    select(orgID)
                }
            } catch {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
                await invitations.load(env.api)
            }
        }
    }

    private func workspaceRow(membership: OrganizationMember, org: Organization) -> some View {
        Button {
            select(org.id)
        } label: {
            HStack(spacing: 12) {
                WAvatar(name: org.name, imageURL: org.avatarURL, seed: org.id, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(org.name)
                            .font(.system(size: 15))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                        if membership.role == "owner" {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(Tone.amber.color)
                        }
                    }
                    if let role = membership.role {
                        Text(role)
                            .font(WFont.meta(10, weight: .medium))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                Spacer(minLength: 8)
                if switchingID == org.id {
                    ProgressView().controlSize(.small)
                } else if org.id == env.session.currentOrgID {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .disabled(switchingID != nil)
    }

    /// Opens the full workspace-creation onboarding rather than an inline form.
    private var createRow: some View {
        Button {
            orgBeforeCreate = env.session.currentOrgID
            showCreate = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Circle().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .foregroundStyle(WTheme.hairlineStrong)
                    )
                Text("New workspace")
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .disabled(switchingID != nil)
    }

    private func select(_ orgID: String) {
        guard switchingID == nil else { return }
        if orgID == env.session.currentOrgID {
            dismiss()
            return
        }
        switchingID = orgID
        Task {
            do {
                try await env.session.switchOrganization(orgID)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            switchingID = nil
        }
    }
}
