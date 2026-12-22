import Combine
import SwiftUI

/// Workspace settings (`GET/PATCH organization/current`) and links to brand, tracking, limits, ownership and danger zone.
struct OrganizationSettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model = WorkspaceSettingsModel()
    @State private var action = WorkspaceAction()
    @State private var revision = 0
    /// Turning shared history on, confirmed over the value and scope it was asked in.
    @State private var sharingHistory: HistoryAsk?

    private struct HistoryAsk {
        let scope: WorkspaceSettingsScope
        let shown: WorkspaceValue?
    }
    /// False on a self-host, nil when the server could not be asked.
    @State private var hostedServer: Bool?

    private var session: SessionStore { env.session }
    private var canEdit: Bool { session.canAct(.manageSettings) }
    private var org: WorkspaceDocument? { model.org }

    var body: some View {
        List {
            if let issue = model.issue {
                Section {
                    Label(org == nil ? issue : "Couldn't refresh. Showing the last settings loaded.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            if let org {
                identity(org)
                general(org)
                presence(org)
                ai(org)
                inboxAgent
                workspacePages
                ownership(org)
                dangerZone
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if model.loading { ProgressView() } }
        .navigationTitle("Workspace")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: TaskKey(identity: session.shellIdentity, revision: revision)) { await model.load(env) }
        .refreshable { await model.load(env) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in Task { await model.load(env) } }
        .onChange(of: env.realtime.pulse(for: .settings)) { Task { await model.load(env) } }
        .workspaceAction(action)
        .confirmationDialog("Share assistant history?", isPresented: Binding(
            get: { sharingHistory != nil }, set: { if !$0 { sharingHistory = nil } }
        ), titleVisibility: .visible) {
            Button("Share history") {
                if let ask = sharingHistory { patch("assistant_shared_history", .bool(true), shown: ask.shown, in: ask.scope) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every member with the Use AI permission will see and can continue every Remie conversation in this workspace, including existing ones that were private until now. Results of tools a member's role can't use stay hidden from them. Turning it off makes history private again.")
        }
    }

    /// Member, workspace, role and client view: any change reads again and drops the last answer.
    private struct TaskKey: Equatable {
        let identity: String
        let revision: Int
    }

    /// Saves one reviewed field and brings the session's copy (switcher, chrome) along with it.
    private func patch(_ key: String, _ value: WorkspaceValue, shown: WorkspaceValue?, in scope: WorkspaceSettingsScope?) {
        guard let scope else { return }
        action.run({
            try await model.write(key, value, shown: shown, reviewed: scope, env: env)
            await session.refreshCurrentOrg()
            await session.refreshMembership()
        }, in: scope.orgID)
    }

    // MARK: Sections

    @ViewBuilder private func identity(_ org: WorkspaceDocument) -> some View {
        Section {
            HStack(spacing: 14) {
                AdminAvatar(url: org.text("avatar_url"), fallback: org.text("name"), size: 56, square: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(org.text("name", "Workspace")).font(.title3.weight(.semibold)).foregroundStyle(WTheme.ink)
                    if let agency = session.currentAgency {
                        Text("Client of \(agency.name)").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    } else if !org.object("partner").text("display_name").isEmpty {
                        Text("Billed through \(org.object("partner").text("display_name"))")
                            .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            .padding(.vertical, 6)
            if session.isOwner {
                AdminPhotoButton(title: org.text("avatar_url").isEmpty ? "Add workspace image" : "Change workspace image") { file in
                    let _: WorkspaceValue = try await env.api.postMultipart("organization/avatar", fields: [:], file: file)
                    await session.refreshCurrentOrg()
                    await session.refreshMembership()
                }
                if !org.text("avatar_url").isEmpty {
                    WorkspaceButton("Remove workspace image", symbol: "trash", destructive: true,
                                    confirmation: "Remove the workspace image? The switcher and shared reports show initials instead.") {
                        try await env.api.change(.delete, "organization/avatar")
                        await session.refreshCurrentOrg()
                        await session.refreshMembership()
                    }
                }
            }
        } footer: {
            Text(session.isOwner
                 ? "The image shows in the workspace switcher and on shared report links."
                 : "Only the owner can change the workspace image.")
        }
    }

    @ViewBuilder private func general(_ org: WorkspaceDocument) -> some View {
        Section {
            if canEdit {
                NavigationLink {
                    WorkspaceForm("Workspace name", method: .patch, path: "organization/current", initial: org,
                                  fields: [.init("name", "Name", required: true)]) { _ in
                        Task {
                            await session.refreshCurrentOrg()
                            await session.refreshMembership()
                        }
                    }
                } label: {
                    LabeledContent("Name", value: org.text("name"))
                }
                NavigationLink {
                    let shown = org["timezone"]
                    let scope = model.scope
                    AdminTimezonePicker(current: org.text("timezone")) { zone in patch("timezone", .string(zone), shown: shown, in: scope) }
                } label: {
                    LabeledContent("Time zone", value: org.text("timezone", "Not set"))
                }
            } else {
                LabeledContent("Name", value: org.text("name"))
                LabeledContent("Time zone", value: org.text("timezone", "Not set"))
            }
            AdminCopyRow(title: "Workspace ID", value: org.text("id"))
        } header: {
            Text("General")
        } footer: {
            if canEdit {
                Text("New campaigns start their schedule in the workspace time zone, and mailboxes without their own keep warmup and working hours in it. Changing it reschedules sends that are waiting.")
            }
        }
    }

    @ViewBuilder private func presence(_ org: WorkspaceDocument) -> some View {
        // A server that sends no value shows none; it is never read as on.
        let online = model.bool("presence_show_online")
        let activity = model.bool("presence_show_activity")
        let busy = model.saving != nil
        Section {
            if let online {
                Toggle("Show who's online", isOn: Binding(
                    get: { online },
                    set: { patch("presence_show_online", .bool($0), shown: org["presence_show_online"], in: model.scope) }
                ))
                .disabled(busy)
                if let activity {
                    Toggle("Show activity", isOn: Binding(
                        get: { online && activity },
                        set: { patch("presence_show_activity", .bool($0), shown: org["presence_show_activity"], in: model.scope) }
                    ))
                    .disabled(!online || busy)
                } else {
                    LabeledContent("Show activity", value: "Not reported")
                }
            } else {
                LabeledContent("Show who's online", value: "Not reported")
            }
        } header: {
            Text("Team presence")
        } footer: {
            Text(online == nil
                 ? "This server doesn't report presence settings, so they can't be changed here."
                 : canEdit
                 ? "Online shows teammates' avatars while they use Warmbly. Activity adds what each one is viewing or editing."
                 : "Only members who manage settings can change presence.")
        }
        .disabled(!canEdit)
    }

    @ViewBuilder private func ai(_ org: WorkspaceDocument) -> some View {
        Section {
            NavigationLink {
                WorkspaceForm("Voice profile", method: .patch, path: "organization/current", initial: org, fields: [
                    .init("product_description", "What you sell", .long),
                    .init("icp_notes", "Who you sell to", .long),
                    .init("voice_profile", "House voice", .long),
                ])
            } label: {
                WorkspaceRow("Voice profile", voiceSummary(org), symbol: "text.quote", color: WTheme.special)
            }
            .disabled(!canEdit)
            if let shared = model.bool("assistant_shared_history") {
                Toggle("Shared assistant history", isOn: Binding(
                    get: { shared },
                    set: { on in
                        let shown = org["assistant_shared_history"]
                        // Sharing exposes existing private conversations, so it is confirmed first.
                        if on { sharingHistory = model.scope.map { HistoryAsk(scope: $0, shown: shown) } }
                        else { patch("assistant_shared_history", .bool(false), shown: shown, in: model.scope) }
                    }
                ))
                .disabled(!canEdit || model.saving != nil)
            } else {
                LabeledContent("Shared assistant history", value: "Not reported")
            }
        } header: {
            Text("AI")
        } footer: {
            Text("The voice profile grounds every AI writing surface. Shared history lets every member with Use AI see and continue every Remie conversation in this workspace, including existing ones.")
        }
    }

    @ViewBuilder private var inboxAgent: some View {
        Section {
            InboxAgentSetting(model: model, action: action)
        } header: {
            Text("Inbox agent")
        } footer: {
            Text(InboxAgentSetting.summary(session.aiMetered))
        }
    }

    private func voiceSummary(_ org: WorkspaceDocument) -> String {
        let filled = ["product_description", "icp_notes", "voice_profile"].filter { !org.text($0).isEmpty }.count
        return filled == 0 ? "Not written yet" : "\(filled) of 3 written"
    }

    @ViewBuilder private var workspacePages: some View {
        Section("Workspace") {
            NavigationLink { OrganizationBrandView() } label: {
                WorkspaceRow("Brand", "Name, logo and color on public pages", symbol: "paintpalette", color: WTheme.accentDeep)
            }
            if session.can(.manageSettings) {
                NavigationLink { WebsiteTrackingView() } label: {
                    WorkspaceRow("Website tracking", "Visitor tracking script and privacy", symbol: "safari", color: WTheme.positive)
                }
            }
            NavigationLink { OrganizationLimitsView() } label: {
                WorkspaceRow("Limits", "Usage and requests for more capacity", symbol: "gauge.with.dots.needle.33percent", color: WTheme.warning)
            }
            // Store and cloud needs Manage mailboxes; a settings manager without it reaches linked instances here.
            if hostedServer == true, session.can(.manageSettings), !session.can(.manageEmails) {
                NavigationLink { LinkedInstancesView() } label: {
                    WorkspaceRow("Linked instances", "Self-hosted servers warming in this workspace's pool", symbol: "server.rack", color: WTheme.special)
                }
            }
        }
        .task { hostedServer = await StoreServer.selfHosted(env.api).map { !$0 } }
    }

    @ViewBuilder private func ownership(_ org: WorkspaceDocument) -> some View {
        Section {
            if session.isOwner {
                NavigationLink { TransferOwnershipView() } label: {
                    WorkspaceRow("Transfer ownership", "You are the owner", symbol: "crown", color: WTheme.warning)
                }
            } else {
                if let viewed = RoleSummary.viewed(session) {
                    // A client view draws one role; the member's own role is said apart from it.
                    LabeledContent("Current preview role", value: viewed)
                    LabeledContent("Your signed-in role", value: RoleSummary.own(session))
                } else {
                    LabeledContent("Your role", value: (session.role ?? "Member").workspaceLabel)
                }
                LeaveWorkspaceButton()
            }
        } header: {
            Text("Ownership")
        } footer: {
            Text(session.isOwner
                 ? "A workspace has exactly one owner. Hand it to another member before you step back."
                 : "The owner has full control, including billing and deleting the workspace.")
        }
    }

    @ViewBuilder private var dangerZone: some View {
        Section {
            NavigationLink { OrganizationDangerZoneView() } label: {
                WorkspaceRow("Danger zone", session.currentAgency == nil ? "Delete this workspace" : "Leave the agency or delete this workspace",
                             symbol: "exclamationmark.triangle", color: WTheme.negative)
            }
        }
    }
}

/// `GET /timezones`, searchable, one tap to choose.
struct AdminTimezonePicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let current: String
    let choose: (String) -> Void
    @State private var zones: [WorkspaceDocument] = []
    @State private var issue: String?
    @State private var search = ""

    private var filtered: [WorkspaceDocument] {
        guard !search.isEmpty else { return zones }
        return zones.filter { ($0.text("name") + " " + $0.text("display_name")).localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
            if search.isEmpty {
                Section {
                    let device = TimeZone.current.identifier
                    row(device, "This device: \(device)")
                    if !current.isEmpty {
                        Button("Clear the workspace time zone", role: .destructive) {
                            choose("")
                            dismiss()
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
            Section {
                ForEach(filtered.map { ($0.text("name"), $0.text("display_name", $0.text("name"))) }, id: \.0) { zone in
                    row(zone.0, zone.1)
                }
            }
        }
        .overlay { if zones.isEmpty, issue == nil { ProgressView() } }
        .searchable(text: $search, prompt: "Search time zones")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                let value: WorkspaceValue = try await env.api.get("timezones")
                zones = value.records.isEmpty ? value.record.rows("data") : value.records
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func row(_ name: String, _ label: String) -> some View {
        Button {
            if name != current { choose(name) }
            dismiss()
        } label: {
            HStack {
                Text(label).foregroundStyle(WTheme.ink)
                Spacer()
                if name == current { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(name == current ? .isSelected : [])
    }
}

/// A member removing themselves: the API allows it only to members who manage the team.
struct LeaveWorkspaceButton: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if env.session.canAct(.manageTeam), let userID = env.session.user?.id {
            WorkspaceButton("Leave this workspace", symbol: "rectangle.portrait.and.arrow.right", destructive: true,
                            confirmation: "Leave \(env.session.currentOrg?.name ?? "this workspace")? You lose access right away and need a new invitation to come back.") {
                try await env.api.change(.delete, "organization/members/\(userID)")
                await env.session.refreshMembership()
            }
        } else {
            Text("To leave this workspace, ask a member who manages the team to remove you.")
                .font(.subheadline)
                .foregroundStyle(WTheme.inkSecondary)
        }
    }
}
