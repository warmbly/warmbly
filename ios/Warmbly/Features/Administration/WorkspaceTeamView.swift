import SwiftUI

/// Members, invitations, roles and teams (`organization/members|invitations|roles`, `teams`).
struct WorkspaceTeamView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var tab: Tab
    @State private var search = ""
    @State private var sheet: Sheet?

    /// A link may name the tab; one the member can't see falls back to Members, and nothing opens a sheet.
    init(initialTab: Tab = .members) {
        _tab = State(initialValue: initialTab)
    }

    enum Tab: String, CaseIterable, Identifiable, Hashable, Sendable {
        case members = "Members"
        case invitations = "Invites"
        case roles = "Roles"
        case teams = "Teams"

        var id: String { rawValue }

        @MainActor func available(_ session: SessionStore) -> Bool {
            switch self {
            case .members, .roles: true
            case .invitations: session.canAct(.manageTeam)
            case .teams: session.can(.viewContacts)
            }
        }
    }

    private enum Sheet: String, Identifiable {
        case invite, role, team
        var id: String { rawValue }
    }

    private var tabs: [Tab] { Tab.allCases.filter { $0.available(env.session) } }
    private var canManage: Bool { env.session.canAct(.manageTeam) }

    var body: some View {
        // A restricted member is refused every team route, so nothing is fetched for them.
        if env.session.restricted {
            ContentUnavailableView("Team isn’t shared with you", systemImage: "lock",
                                   description: Text("Your access covers only the campaigns and mailboxes shared with you."))
                .navigationTitle("Team")
                .navigationBarTitleDisplayMode(.inline)
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            switch tabs.contains(tab) ? tab : .members {
            case .members: MembersList(search: search)
            case .invitations: InvitationsList(search: search)
            case .roles: RolesList(search: search)
            case .teams: TeamsList(search: search)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if tabs.count > 1 {
                Picker("Section", selection: $tab) {
                    ForEach(tabs) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .searchable(text: $search, prompt: prompt)
        .navigationTitle("Team")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if canManage {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Invite member", systemImage: "person.badge.plus") { sheet = .invite }
                        Button("New role", systemImage: "person.crop.circle.badge.checkmark") { sheet = .role }
                        if tabs.contains(.teams) {
                            Button("New team", systemImage: "person.3") { sheet = .team }
                        }
                    } label: {
                        Label("Add", systemImage: "plus")
                    } primaryAction: {
                        switch tab {
                        case .roles: sheet = .role
                        case .teams: sheet = .team
                        default: sheet = .invite
                        }
                    }
                }
            }
        }
        .sheet(item: $sheet) { which in
            NavigationStack {
                switch which {
                case .invite: InviteMemberView()
                case .role: RoleEditorView(role: nil)
                case .team: TeamFormView(team: nil)
                }
            }
        }
        .onChange(of: tab) { search = "" }
        .onChange(of: env.session.currentOrgID) { sheet = nil }
        .adminRealtime([.team])
    }

    private var prompt: String {
        switch tab {
        case .members: "Find a member"
        case .invitations: "Find an invitation"
        case .roles: "Find a role"
        case .teams: "Find a team"
        }
    }
}

// MARK: - Members

private struct MembersList: View {
    @Environment(AppEnvironment.self) private var env
    let search: String

    var body: some View {
        WorkspaceScreen("Team", .init("organization/members")) {
            seats
        } content: { page, _ in
            let rows = page.rows.filter { matches($0) }
            let owners = rows.filter { $0.text("role") == "owner" }
            let others = rows.filter { $0.text("role") != "owner" }
            if !owners.isEmpty {
                Section("Owner") {
                    WorkspaceRows(owners, empty: "") { row in memberLink(row) }
                }
            }
            Section(owners.isEmpty ? "Members" : "Members (\(others.count))") {
                WorkspaceRows(others, empty: search.isEmpty ? "Nobody else yet. Invite a teammate from the add button." : "No matches.") { row in
                    memberLink(row)
                }
            }
        }
    }

    @ViewBuilder private var seats: some View {
        if let counts = env.session.currentOrg?.counts, let used = counts.totalMembers {
            Section {
                if let limit = env.session.currentOrg?.limits?.maxTeamMembers {
                    LabeledContent("Seats", value: "\(used) of \(limit) used")
                    if used >= limit {
                        Text("This workspace is at its member limit, so the server refuses new invitations while it is full.")
                            .font(.subheadline).foregroundStyle(WTheme.warning)
                    }
                } else {
                    LabeledContent("Members", value: "\(used)")
                }
            }
        }
    }

    private func matches(_ row: WorkspaceDocument) -> Bool {
        search.isEmpty || (row.text("name") + " " + row.text("email") + " " + roleNames(row)).localizedCaseInsensitiveContains(search)
    }

    private func memberLink(_ row: WorkspaceDocument) -> some View {
        NavigationLink {
            MemberDetailView(userID: row.text("user_id"))
        } label: {
            MemberRow(row: row, me: row.text("user_id") == env.session.user?.id)
        }
    }
}

func roleNames(_ member: WorkspaceDocument) -> String {
    let names = member.rows("roles").map { $0.text("name") }.filter { !$0.isEmpty }
    return names.isEmpty ? member.text("role").workspaceLabel : names.joined(separator: ", ")
}

struct MemberRow: View {
    let row: WorkspaceDocument
    var me = false

    var body: some View {
        HStack(spacing: 12) {
            AdminAvatar(url: row.object("user").text("avatar_url"), fallback: row.text("name", row.text("email")), size: 38)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(row.text("name", row.text("email"))).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                    if me { AdminChip("You", color: WTheme.accentDeep) }
                }
                if !row.text("name").isEmpty {
                    Text(row.text("email")).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                }
                AdminChipFlow {
                    if row.text("role") == "owner" {
                        AdminChip("Owner", color: WTheme.warning)
                    } else {
                        ForEach(row.rows("roles").map { ($0.recordID, $0.text("name"), $0.text("color")) }, id: \.0) { role in
                            AdminChip(role.1, color: Color(adminHex: role.2))
                        }
                        if row.rows("roles").isEmpty { AdminChip(row.text("role").workspaceLabel) }
                    }
                    if row.text("access_scope") == "restricted" {
                        AdminChip("Selected resources", color: WTheme.special)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Invitations

private struct InvitationsList: View {
    @Environment(AppEnvironment.self) private var env
    let search: String

    var body: some View {
        WorkspaceScreen("Team", .init("organization/invitations", query: ["include_expired": "true"])) {
            EmptyView()
        } content: { page, _ in
            let rows = page.rows.filter { search.isEmpty || $0.text("email").localizedCaseInsensitiveContains(search) }
            let expired = rows.filter { $0.flag("expired") }.count
            Section {
                WorkspaceRows(rows, empty: search.isEmpty ? "No invitations are waiting." : "No matches.") { row in
                    InvitationRow(row: row)
                }
            } header: {
                Text("Invitations")
            } footer: {
                Text(expired > 0
                     ? "\(rows.count - expired) awaiting acceptance, \(expired) expired. An invitation works for up to 48 hours."
                     : "An invitation works for up to 48 hours. Resending an expired one makes a fresh link.")
            }
        }
    }
}

private struct InvitationRow: View {
    @Environment(AppEnvironment.self) private var env
    let row: WorkspaceDocument
    @State private var action = WorkspaceAction()
    @State private var ask: Ask?

    private enum Ask: String, Identifiable {
        case link, cancel
        var id: String { rawValue }
    }

    private var expired: Bool { row.flag("expired") }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.text("email")).font(.body.weight(.medium))
                    .foregroundStyle(expired ? WTheme.inkSecondary : WTheme.ink).lineLimit(1)
                AdminChipFlow {
                    ForEach(row.rows("roles").map { ($0.recordID, $0.text("name"), $0.text("color")) }, id: \.0) { role in
                        AdminChip(role.1, color: Color(adminHex: role.2))
                    }
                    if row.rows("roles").isEmpty, !row.text("role").isEmpty { AdminChip(row.text("role").workspaceLabel) }
                    if AccessDraft(row.object("access")).restricted { AdminChip("Selected resources", color: WTheme.special) }
                    AdminChip(expired ? "Expired" : "Expires \(AdminFormat.date(row.text("expires_at")))",
                              color: expired ? WTheme.negative : WTheme.inkSecondary)
                }
            }
            Spacer(minLength: 0)
            Menu {
                if expired {
                    Button("Send again", systemImage: "arrow.clockwise") { resend() }
                } else {
                    Button("Copy invite link", systemImage: "link") { ask = .link }
                }
                Button("Cancel invitation", systemImage: "xmark.circle", role: .destructive) { ask = .cancel }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Options for \(row.text("email"))")
        }
        .padding(.vertical, 2)
        .swipeActions {
            Button("Cancel", role: .destructive) { ask = .cancel }
        }
        .confirmationDialog(title, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), titleVisibility: .visible) {
            switch ask {
            case .link: Button("Copy new link") { copyLink() }
            case .cancel: Button("Cancel invitation", role: .destructive) { cancel() }
            case nil: EmptyView()
            }
            Button("Keep", role: .cancel) {}
        } message: {
            if ask == .link {
                Text("Each copy makes a new link and retires the previous one. Anyone with the link can join as \(row.text("email")).")
            }
        }
        .workspaceAction(action)
    }

    private var title: String {
        ask == .cancel ? "Cancel the invitation to \(row.text("email"))?" : "Copy an invite link?"
    }

    private func copyLink() {
        let userID = env.session.user?.id
        let origin = APIClient.originKey()
        action.run({
            // Read the dashboard first: fetching the link retires the previous one, so never fetch one that can't be built.
            let base = try await AdminDashboardLink.base(env.api)
            guard AdminDashboardLink.url(base: base, path: "/invite", query: ["token": "x"]) != nil else {
                throw WorkspaceIssue("This server’s dashboard address isn’t a web address, so no link was made.")
            }
            let value: WorkspaceValue = try await env.api.get("organization/invitations/\(row.recordID)/link")
            let token = value.record.text("token")
            guard !token.isEmpty, let url = AdminDashboardLink.url(base: base, path: "/invite", query: ["token": token]) else {
                throw WorkspaceIssue("The server did not return a link.")
            }
            // Never copy a link for an account or server that is no longer the one on screen.
            guard userID == env.session.user?.id, origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
            DevClipboard.copy(url.absoluteString, secret: true)
            action.notice = "Invite link copied to this device for two minutes. It works until the invitation expires."
        }, in: env.session.currentOrgID)
    }

    private func resend() {
        var body: WorkspaceDocument = ["email": .string(row.text("email"))]
        let roleIDs = row.rows("roles").map(\.recordID).filter { !$0.isEmpty }
        if !roleIDs.isEmpty { body["role_ids"] = .strings(roleIDs) } else if !row.text("role_id").isEmpty { body["role_ids"] = .strings([row.text("role_id")]) }
        if !row.object("access").isEmpty { body["access"] = .object(AccessDraft(row.object("access")).document) }
        action.run({
            try await env.api.change(.post, "organization/members/invite", body)
            action.notice = "Invitation sent again to \(row.text("email"))."
        }, in: env.session.currentOrgID)
    }

    private func cancel() {
        action.run({ try await env.api.change(.delete, "organization/invitations/\(row.recordID)") }, in: env.session.currentOrgID)
    }
}

// MARK: - Roles

private struct RolesList: View {
    @Environment(AppEnvironment.self) private var env
    let search: String

    var body: some View {
        WorkspaceScreen("Team", .init("organization/roles")) {
            if search.isEmpty {
                Section {
                    WorkspaceRow("Owner", "Full control of the workspace. There is exactly one owner.", symbol: "crown", color: WTheme.warning)
                } footer: {
                    Text("Roles are named permission sets. Editing one updates every member who holds it.")
                }
            }
        } content: { page, _ in
            let rows = page.rows.filter { search.isEmpty || $0.text("name").localizedCaseInsensitiveContains(search) }
            Section("Roles") {
                WorkspaceRows(rows, empty: search.isEmpty ? "No roles yet." : "No matches.") { role in
                    NavigationLink {
                        RoleEditorView(role: role)
                    } label: {
                        HStack(spacing: 12) {
                            Circle().fill(Color(adminHex: role.text("color"))).frame(width: 12, height: 12).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(role.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                                Text(role.text("description", AdminCatalog.summary(role.int("permissions"))))
                                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                            }
                            Spacer()
                            Text("\(role.int("member_count"))").font(.subheadline.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                                .accessibilityLabel("\(role.int("member_count")) members")
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
    }
}

// MARK: - Teams

private struct TeamsList: View {
    let search: String

    var body: some View {
        WorkspaceScreen("Team", .init("teams")) {
            if search.isEmpty {
                Section {} footer: {
                    Text("Teams group members for CRM ownership and routing. They grant no permissions of their own.")
                }
            }
        } content: { page, _ in
            let rows = page.rows.filter { search.isEmpty || $0.text("name").localizedCaseInsensitiveContains(search) }
            Section("Teams") {
                WorkspaceRows(rows, empty: search.isEmpty ? "No teams yet." : "No matches.") { team in
                    NavigationLink {
                        TeamDetailView(teamID: team.recordID)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.3.fill")
                                .foregroundStyle(Color(adminHex: team.text("color"), fallback: WTheme.accentDeep))
                                .frame(width: 34, height: 34)
                                .background(Color(adminHex: team.text("color"), fallback: WTheme.accentDeep).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(team.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                                let members = team.rows("members")
                                Text(members.isEmpty ? "No members" : members.prefix(3).map { $0.text("name", $0.text("email")) }.joined(separator: ", ")
                                     + (members.count > 3 ? " and \(members.count - 3) more" : ""))
                                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
    }
}
