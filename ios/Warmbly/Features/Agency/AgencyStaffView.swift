import Combine
import SwiftUI

/// The agency's staff and pending invitations. Staff join every client workspace with the role their agency role maps to.
struct AgencyStaffView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: AgencyStore
    @State private var members: [WorkspaceDocument] = []
    @State private var invitations: [WorkspaceDocument] = []
    @State private var loaded = false
    @State private var issue: String?
    @State private var adding = false
    @State private var editing: WorkspaceDocument?
    @State private var removing: WorkspaceDocument?
    @State private var cancelling: WorkspaceDocument?
    @State private var leaving = false
    @State private var action = WorkspaceAction()
    /// The store scope the list on screen was read for.
    @State private var readFor: AgencyStore.Scope?

    private var me: String { env.session.user?.id ?? "" }
    private var role: AgencyRole { store.role }

    var body: some View {
        confirmedList
            .workspaceAction(action)
    }

    private var staffList: some View {
        List {
            issueSection
            staffSection
            invitationsSection
            leaveSection
        }
    }

    @ViewBuilder private var issueSection: some View {
        if let issue {
            Section {
                Label(loaded && !members.isEmpty ? "Couldn't refresh. Showing what was loaded last." : issue,
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await load() } }
            }
        }
    }

    private var staffSection: some View {
        Section {
            ForEach(members, id: \.agencyStaffID) { member in
                staffRow(member)
            }
        } header: {
            Text("Staff")
        } footer: {
            Text("Owners and admins join every client as Admin and manage clients and staff. Members join as Manager.")
        }
    }

    @ViewBuilder private var invitationsSection: some View {
        if !invitations.isEmpty {
            Section("Invited") {
                ForEach(invitations, id: \.recordID) { invite in
                    invitationRow(invite)
                }
            }
        }
    }

    private func invitationRow(_ invite: WorkspaceDocument) -> some View {
        WorkspaceRow(invite.text("email"),
                     "\(AgencyRole(invite.text("role")).title) · expires \(AgencyFormat.date(invite.text("expires_at")))",
                     symbol: "envelope", color: WTheme.inkSecondary)
            .swipeActions {
                if role.canManage {
                    Button("Cancel invitation", systemImage: "xmark", role: .destructive) { cancelling = invite }
                }
            }
            .contextMenu {
                if role.canManage {
                    Button("Cancel invitation", systemImage: "xmark", role: .destructive) { cancelling = invite }
                }
            }
    }

    @ViewBuilder private var leaveSection: some View {
        if role != AgencyRole.owner, loaded, !store.agency.isEmpty {
            Section {
                Button("Leave the agency's staff", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    leaving = true
                }
                .frame(minHeight: 44)
            } footer: {
                Text("You lose access to every client workspace the agency added you to.")
            }
        }
    }

    private var navigatedList: some View {
        staffList
            .listStyle(.insetGrouped)
            .overlay { if !loaded { ProgressView() } }
            .navigationTitle("Staff")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if role.canManage {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Add staff", systemImage: "person.badge.plus") { adding = true }
                    }
                }
            }
    }

    private var refreshingList: some View {
        navigatedList
            .task(id: store.scope) { await load() }
            .refreshable { await load() }
            // A role that no longer manages staff closes every staff action it had open.
            .onChange(of: role.canManage) {
                if !role.canManage { adding = false; editing = nil; removing = nil; cancelling = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in Task { await load() } }
    }

    private var editingBinding: Binding<StaffEdit?> {
        Binding(get: { editing.map(StaffEdit.init) }, set: { editing = $0?.member })
    }

    private var sheetedList: some View {
        refreshingList
            .sheet(isPresented: $adding) {
                NavigationStack { AgencyAddStaffSheet(store: store, roles: role.assignable()) }
            }
            .sheet(item: editingBinding) { (edit: StaffEdit) in
                NavigationStack { AgencyStaffRoleSheet(store: store, member: edit.member, roles: role.assignable()) }
            }
    }

    private var removingPresented: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }

    private var cancellingPresented: Binding<Bool> {
        Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } })
    }

    private var confirmedList: some View {
        sheetedList
            .confirmationDialog("Remove \(removing?.agencyStaffName ?? "this person")?",
                                isPresented: removingPresented,
                                titleVisibility: .visible, presenting: removing) { (member: WorkspaceDocument) in
                Button("Remove", role: .destructive) { remove(member.text("user_id")) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("They leave the agency's staff and every client workspace the agency added them to. Their own work stays in each workspace.")
            }
            .confirmationDialog("Cancel the invitation to \(cancelling?.text("email") ?? "this address")?",
                                isPresented: cancellingPresented,
                                titleVisibility: .visible, presenting: cancelling) { (invite: WorkspaceDocument) in
                Button("Cancel invitation", role: .destructive) { cancel(invite.recordID) }
                Button("Keep it", role: .cancel) {}
            }
            .confirmationDialog("Leave \(store.name)?", isPresented: $leaving, titleVisibility: .visible) {
                Button("Leave", role: .destructive) { leave() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You leave the agency's staff and every client workspace it added you to. Someone on the staff has to add you again to come back.")
            }
    }

    @ViewBuilder private func staffRow(_ member: WorkspaceDocument) -> some View {
        let target = AgencyRole(member.text("role"))
        let isMe = member.text("user_id") == me
        let changeable = !isMe && role.canChange(target)
        WorkspaceRow(member.agencyStaffName + (isMe ? " (you)" : ""),
                     member.text("email") == member.agencyStaffName ? target.title : "\(member.text("email")) · \(target.title)",
                     symbol: target == .owner ? "crown" : "person", color: target == .owner ? WTheme.warning : WTheme.accentDeep)
            .swipeActions {
                if changeable {
                    Button("Remove", systemImage: "person.badge.minus", role: .destructive) { removing = member }
                    if !role.assignable().isEmpty {
                        Button("Role", systemImage: "person.badge.key") { editing = member }.tint(WTheme.accentDeep)
                    }
                }
            }
            .contextMenu {
                if changeable {
                    if !role.assignable().isEmpty {
                        Button("Change role", systemImage: "person.badge.key") { editing = member }
                    }
                    Button("Remove from staff", systemImage: "person.badge.minus", role: .destructive) { removing = member }
                }
            }
    }

    private func load() async {
        let scope = store.scope
        if readFor != scope {
            members = []
            invitations = []
            loaded = false
            issue = nil
        }
        guard let context = scope.context, context.shown(env.session), !store.agency.isEmpty else {
            readFor = nil
            if store.loaded { loaded = true }
            return
        }
        do {
            let path = store.base + "/members"
            let result: WorkspaceValue = try await context.bound(env.session) { try await env.api.get(path) }
            try Task.checkCancellation()
            guard store.scope == scope, context.shown(env.session) else { return }
            readFor = scope
            let order: [AgencyRole] = [.owner, .admin, .member]
            members = result.record.rows("data").sorted {
                let a = order.firstIndex(of: AgencyRole($0.text("role"))) ?? 3
                let b = order.firstIndex(of: AgencyRole($1.text("role"))) ?? 3
                return a == b ? $0.agencyStaffName.localizedCaseInsensitiveCompare($1.agencyStaffName) == .orderedAscending : a < b
            }
            invitations = result.record.rows("invitations")
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, store.scope == scope else { return }
            // A refusal (no longer staff, agency gone) takes the list down; only a transient failure keeps it.
            if !MigrationStore.transient(error) {
                members = []
                invitations = []
                readFor = nil
            }
            issue = error.localizedDescription
        }
        loaded = true
    }

    private func remove(_ userID: String) {
        let path = store.base + "/members/\(userID)"
        action.run({
            try await env.api.change(.delete, path)
            await load()
        }, in: env.session.currentOrgID)
    }

    private func cancel(_ invitationID: String) {
        let path = store.base + "/invitations/\(invitationID)"
        action.run({
            try await env.api.change(.delete, path)
            await load()
        }, in: env.session.currentOrgID)
    }

    private func leave() {
        let path = store.base + "/members/\(me)"
        action.run({
            try await env.api.change(.delete, path)
            await env.session.refreshMembership()
            // The agency is no longer this member's: reloading it clears it, and the home goes back to the agency list.
            await store.load(env.api, env.session)
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

private struct StaffEdit: Identifiable {
    let member: WorkspaceDocument
    var id: String { member.agencyStaffID }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    var agencyStaffID: String { text("user_id") }

    var agencyStaffName: String {
        let person = [text("first_name"), text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        return person.isEmpty ? text("email", "Staff member") : person
    }
}

private struct AgencyAddStaffSheet: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    let roles: [AgencyRole]
    @State private var email = ""
    @State private var role: AgencyRole = .member

    var body: some View {
        WorkspaceEditor("Add staff", submit: "Add", valid: email.trimmedField.contains("@") && roles.contains(role),
                        confirmation: "Add \(email.trimmedField) as \(role.title.lowercased())? They join all \(store.clients.count) client workspace\(store.clients.count == 1 ? "" : "s") as \(role.workspaceRole), with access to their mailboxes, contacts, campaigns and inbox.") {
            // An address no account uses yet comes back as an invitation, listed under Invited.
            try await env.api.change(.post, store.base + "/members",
                                     ["email": .string(email.trimmedField), "role": .string(role.rawValue)])
        } content: {
            Section {
                TextField("Email address", text: $email)
                    .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker("Role", selection: $role) {
                    ForEach(roles, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Someone without a Warmbly account is sent an invitation that lasts 14 days. Only the agency owner can make someone an admin. Adding staff changes no plan and charges nothing. Needs a recent sign-in.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() } }
    }
}

private struct AgencyStaffRoleSheet: View {
    @Environment(AppEnvironment.self) private var env
    let store: AgencyStore
    let member: WorkspaceDocument
    let roles: [AgencyRole]
    @State private var role: AgencyRole

    init(store: AgencyStore, member: WorkspaceDocument, roles: [AgencyRole]) {
        self.store = store
        self.member = member
        self.roles = roles
        _role = State(initialValue: AgencyRole(member.text("role")))
    }

    var body: some View {
        WorkspaceEditor("Change role", valid: roles.contains(role) && role.rawValue != member.text("role")) {
            try await env.api.change(.patch, store.base + "/members/\(member.agencyStaffID)", ["role": .string(role.rawValue)])
        } content: {
            Section {
                LabeledContent("Staff member", value: member.agencyStaffName)
                Picker("Role", selection: $role) {
                    ForEach(roles, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Their role in every client workspace changes to \(role.workspaceRole). Needs a recent sign-in.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() } }
    }
}
