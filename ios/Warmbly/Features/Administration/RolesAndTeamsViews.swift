import SwiftUI

// MARK: - Role editor

/// Creates (`POST organization/roles`) or edits (`PATCH organization/roles/:id`) a role's permission mask.
struct RoleEditorView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let role: WorkspaceDocument?
    @State private var name: String
    @State private var detail: String
    @State private var color: String
    @State private var permissions: Int
    @State private var actsInScope: Bool

    init(role: WorkspaceDocument?) {
        self.role = role
        _name = State(initialValue: role?.text("name") ?? "")
        _detail = State(initialValue: role?.text("description") ?? "")
        _color = State(initialValue: role?.text("color", AdminCatalog.swatches[0]) ?? AdminCatalog.swatches[0])
        _permissions = State(initialValue: role?.int("permissions") ?? AdminCatalog.templates[2].permissions)
        _actsInScope = State(initialValue: role?.flag("acts_in_scope") ?? false)
    }

    private var canManage: Bool { env.session.canAct(.manageTeam) }
    /// The server refuses a role edit by someone who lacks what the role already grants.
    private var editable: Bool { canManage && (role == nil || env.session.holds(role?.int("permissions") ?? 0)) }

    private var body_: WorkspaceDocument {
        var body: WorkspaceDocument = [
            "name": .string(name.trimmedField),
            "description": .string(detail.trimmedField),
            "color": .string(color),
            "permissions": .integer(permissions & ~AdminCatalog.transferOwnership),
            "acts_in_scope": .bool(actsInScope),
        ]
        guard let role else { return body }
        // A PATCH carries only what changed.
        for (key, value) in body where role[key] == value || (key == "description" && role.text(key) == value.text) {
            body[key] = nil
        }
        if role.int("permissions") == permissions & ~AdminCatalog.transferOwnership { body["permissions"] = nil }
        return body
    }

    private var valid: Bool { editable && !name.trimmedField.isEmpty && name.trimmedField.count <= 50
        && name.trimmedField.lowercased() != "owner" && (role == nil || !body_.isEmpty) }

    /// An edit reaches every holder at once, so it says how many and what powerful access it adds.
    private var confirmation: String? {
        guard let role, role.int("member_count") > 0 else { return nil }
        let count = role.int("member_count")
        let risk = AdminCatalog.riskNote(permissions & ~AdminCatalog.transferOwnership, over: role.int("permissions")).map { " " + $0 } ?? ""
        return "Save the role? The change applies to its \(count) member\(count == 1 ? "" : "s") right away.\(risk)"
    }

    var body: some View {
        WorkspaceEditor(role == nil ? "New role" : "Role", submit: role == nil ? "Create" : "Save", valid: valid,
                        confirmation: confirmation) {
            if let role {
                try await env.api.change(.patch, "organization/roles/\(role.recordID)", body_)
            } else {
                try await env.api.change(.post, "organization/roles", body_)
            }
            await env.session.refreshMembership()
        } content: {
            Section {
                TextField("Name", text: $name)
                TextField("Description", text: $detail, axis: .vertical).lineLimit(1...4)
                AdminColorField(title: "Color", hex: $color)
            } footer: {
                if let role {
                    Text("Held by \(role.int("member_count")) member\(role.int("member_count") == 1 ? "" : "s").")
                }
            }
            .disabled(!editable)

            if editable {
                Section("Start from") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AdminCatalog.templates + AdminCatalog.clientPresets) { template in
                                Button {
                                    permissions = template.permissions & env.session.heldPermissions
                                    actsInScope = template.actsInScope
                                    if name.trimmedField.isEmpty { name = template.name }
                                    if color.isEmpty || role == nil { color = template.color }
                                } label: {
                                    AdminChip(template.name, color: Color(adminHex: template.color))
                                        .padding(.vertical, 8)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityHint(template.summary)
                            }
                        }
                    }
                }
            }

            ForEach(AdminPermission.Category.allCases, id: \.self) { category in
                Section {
                    ForEach(AdminCatalog.editable.filter { $0.category == category }) { permission in
                        Toggle(isOn: Binding(
                            get: { permissions & permission.bit == permission.bit },
                            set: { permissions = $0 ? permissions | permission.bit : permissions & ~permission.bit }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(permission.label)
                                Text(permission.detail).font(.caption).foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                        .disabled(!editable || !env.session.holds(permission.bit))
                    }
                } header: {
                    Text(category.rawValue)
                } footer: {
                    if category == .admin, editable, AdminCatalog.editable.contains(where: { !env.session.holds($0.bit) }) {
                        Text("Permissions you don't hold can't be granted.")
                    }
                }
            }

            Section {
                Toggle("Allow changes with selected resources", isOn: $actsInScope).disabled(!editable)
            } header: {
                Text("Selected resources")
            } footer: {
                let reach = AdminCatalog.clientReach(permissions, actsInScope: actsInScope)
                Text(reach == 0
                     ? "A member limited to selected resources sees nothing with this role."
                     : "For a teammate or client limited to selected campaigns and mailboxes. Off, the role only lets them read. Limited to selected resources, this role gives: \(AdminCatalog.labels(reach).joined(separator: ", ").lowercased()).")
            }

            if let role, editable {
                Section {
                    WorkspaceButton("Delete role", symbol: "trash", destructive: true,
                                    confirmation: role.int("member_count") > 0
                                        ? "Delete \(role.text("name"))? Its \(role.int("member_count")) member(s) lose its permissions right away, and anyone holding only this role is left with none until you give them another."
                                        : "Delete \(role.text("name"))? Pending invitations that use it no longer grant it.") {
                        try await env.api.change(.delete, "organization/roles/\(role.recordID)")
                        dismiss()
                    }
                }
            }
        }
        .toolbar {
            if role == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

// MARK: - Teams

/// `GET teams/:id`: members of one team, with add, remove, rename and delete for team managers.
struct TeamDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let teamID: String
    @State private var editing: WorkspaceDocument?
    @State private var adding: Set<String>?

    private var canManage: Bool { env.session.canAct(.manageTeam) }

    var body: some View {
        WorkspaceScreen("Team", .init("teams/\(teamID)")) { page, _ in
            let team = page.root
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "person.3.fill")
                        .font(.title3)
                        .foregroundStyle(Color(adminHex: team.text("color"), fallback: WTheme.accentDeep))
                        .frame(width: 44, height: 44)
                        .background(Color(adminHex: team.text("color"), fallback: WTheme.accentDeep).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    Text(team.text("name")).font(.title3.weight(.semibold))
                }
                .padding(.vertical, 4)
            }
            Section("Members") {
                WorkspaceRows(team.rows("members"), empty: "Nobody is on this team yet.") { member in
                    HStack(spacing: 12) {
                        AdminAvatar(url: "", fallback: member.text("name", member.text("email")), size: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(member.text("name", member.text("email"))).foregroundStyle(WTheme.ink)
                            if !member.text("name").isEmpty {
                                Text(member.text("email")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if canManage {
                            WorkspaceButton("Remove", symbol: "minus.circle", destructive: true,
                                            confirmation: "Take \(member.text("name", member.text("email"))) off \(team.text("name"))?") {
                                try await env.api.change(.delete, "teams/\(teamID)/members/\(member.text("user_id"))")
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
                if canManage {
                    Button("Add member", systemImage: "person.badge.plus") { adding = Set(team.rows("members").map { $0.text("user_id") }) }
                        .frame(minHeight: 44)
                }
            }
            if canManage {
                Section {
                    Button("Rename or recolor", systemImage: "pencil") { editing = team }
                        .frame(minHeight: 44)
                    WorkspaceButton("Delete team", symbol: "trash", destructive: true,
                                    confirmation: "Delete \(team.text("name"))? Its members stay in the workspace.") {
                        try await env.api.change(.delete, "teams/\(teamID)")
                        dismiss()
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing { NavigationStack { TeamFormView(team: editing) } }
        }
        .sheet(isPresented: Binding(get: { adding != nil }, set: { if !$0 { adding = nil } })) {
            if let adding { NavigationStack { TeamAddMember(teamID: teamID, existing: adding) } }
        }
        .adminRealtime([.team, .crm])
    }
}

private struct TeamAddMember: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let teamID: String
    let existing: Set<String>
    @State private var search = ""
    @State private var action = WorkspaceAction()

    var body: some View {
        WorkspaceScreen("Add member", .init("organization/members")) { page, _ in
            let rows = page.rows.filter { row in
                !existing.contains(row.text("user_id"))
                    && (search.isEmpty || (row.text("name") + " " + row.text("email")).localizedCaseInsensitiveContains(search))
            }
            Section {
                WorkspaceRows(rows, empty: search.isEmpty ? "Everyone is already on this team." : "No matches.") { row in
                    Button {
                        action.run({
                            try await env.api.change(.post, "teams/\(teamID)/members", ["user_id": .string(row.text("user_id"))])
                            dismiss()
                        }, in: env.session.currentOrgID)
                    } label: {
                        MemberRow(row: row, me: row.text("user_id") == env.session.user?.id)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .searchable(text: $search, prompt: "Find a member")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .workspaceAction(action)
    }
}

/// `POST teams` or `PATCH teams/:id` with a name and color.
struct TeamFormView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let team: WorkspaceDocument?
    @State private var name: String
    @State private var color: String

    init(team: WorkspaceDocument?) {
        self.team = team
        _name = State(initialValue: team?.text("name") ?? "")
        _color = State(initialValue: team?.text("color", AdminCatalog.swatches[0]) ?? AdminCatalog.swatches[0])
    }

    var body: some View {
        WorkspaceEditor(team == nil ? "New team" : "Edit team", submit: team == nil ? "Create" : "Save",
                        valid: !name.trimmedField.isEmpty && env.session.canAct(.manageTeam)) {
            let body: WorkspaceDocument = ["name": .string(name.trimmedField), "color": .string(color)]
            if let team {
                try await env.api.change(.patch, "teams/\(team.recordID)", body)
            } else {
                try await env.api.change(.post, "teams", body)
            }
        } content: {
            Section {
                TextField("Name", text: $name)
                AdminColorField(title: "Color", hex: $color)
            } footer: {
                Text("Teams group members for CRM ownership and routing.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }
}
