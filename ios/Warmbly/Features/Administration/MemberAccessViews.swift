import Combine
import SwiftUI

// MARK: - Member detail

/// One member, read from the live roster so a change by anyone shows here too.
struct MemberDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let userID: String

    var body: some View {
        WorkspaceScreen("Member", .init("organization/members")) { page, _ in
            if let member = page.rows.first(where: { $0.text("user_id") == userID }) {
                MemberDetailContent(member: member, done: { dismiss() })
            } else {
                Section {
                    ContentUnavailableView("No longer a member", systemImage: "person.crop.circle.badge.xmark",
                                           description: Text("This person was removed from the workspace."))
                }
            }
        }
    }
}

private struct MemberDetailContent: View {
    @Environment(AppEnvironment.self) private var env
    let member: WorkspaceDocument
    let done: () -> Void

    private var session: SessionStore { env.session }
    private var userID: String { member.text("user_id") }
    private var isOwner: Bool { member.text("role") == "owner" }
    private var isMe: Bool { userID == session.user?.id }
    /// The server refuses changing a member who holds a permission the caller lacks.
    private var canChange: Bool { session.canAct(.manageTeam) && !isOwner && session.holds(member.int("permissions")) }
    /// The server refuses anyone changing their own roles or access.
    private var canEdit: Bool { canChange && !isMe }
    private var access: AccessDraft {
        member.object("access").isEmpty
            ? { var draft = AccessDraft(); draft.restricted = member.text("access_scope") == "restricted"; return draft }()
            : AccessDraft(member.object("access"))
    }

    var body: some View {
        Section {
            HStack(spacing: 14) {
                AdminAvatar(url: member.object("user").text("avatar_url"), fallback: member.text("name", member.text("email")), size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(member.text("name", member.text("email"))).font(.title3.weight(.semibold))
                    if !member.text("name").isEmpty {
                        Text(member.text("email")).font(.subheadline).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                    }
                }
            }
            .padding(.vertical, 4)
            let joined = member.text("accepted_at", member.text("joined_at", member.text("invited_at")))
            if !joined.isEmpty { LabeledContent("Joined", value: AdminFormat.date(joined)) }
        }

        Section {
            if isOwner {
                LabeledContent("Role", value: "Owner")
            } else if canEdit {
                NavigationLink {
                    MemberRolesEditor(userID: userID, name: member.text("name", member.text("email")),
                                      current: member.rows("roles").map(\.recordID).filter { !$0.isEmpty }
                                          + (member.rows("roles").isEmpty && !member.text("role_id").isEmpty ? [member.text("role_id")] : []),
                                      held: member.int("permissions"),
                                      restricted: access.restricted)
                } label: {
                    LabeledContent("Roles", value: roleNames(member))
                }
            } else {
                LabeledContent("Roles", value: roleNames(member))
            }
            if !isOwner {
                DisclosureGroup("What they can do") {
                    let labels = AdminCatalog.labels(member.int("permissions"))
                    if labels.isEmpty { Text("No permissions").foregroundStyle(WTheme.inkSecondary) }
                    ForEach(labels, id: \.self) { Text($0).font(.subheadline) }
                }
            }
        } header: {
            Text("Role")
        } footer: {
            if session.canAct(.manageTeam), !isOwner, !canChange {
                Text("They hold permissions you don't, so only someone with at least their access can change them.")
            } else if canChange, isMe {
                Text("Nobody can change their own roles or access. Ask another member who manages the team.")
            }
        }

        if !isOwner {
            Section {
                if canEdit {
                    NavigationLink {
                        MemberAccessEditor(userID: userID, name: member.text("name", member.text("email")),
                                           held: member.int("permissions"))
                    } label: {
                        LabeledContent("Access", value: access.summary)
                    }
                } else {
                    LabeledContent("Access", value: access.summary)
                }
            } header: {
                Text("Resources")
            } footer: {
                Text("Limited to selected resources, a member reaches only the campaign folders, campaigns and mailboxes picked for them.")
            }
        }

        if session.isOwner, !isOwner {
            Section {
                NavigationLink {
                    TransferOwnershipView(preselected: userID)
                } label: {
                    Label("Make owner", systemImage: "crown")
                }
            }
        }

        if canChange {
            Section {
                WorkspaceButton(isMe ? "Leave this workspace" : "Remove from workspace", symbol: "person.crop.circle.badge.minus",
                                destructive: true,
                                confirmation: isMe
                                    ? "Leave this workspace? You lose access right away."
                                    : "Remove \(member.text("name", member.text("email")))? They lose access right away. What they created stays in the workspace.") {
                    try await env.api.change(.delete, "organization/members/\(userID)")
                    await session.refreshMembership()
                    await session.refreshCurrentOrg()
                    done()
                }
            }
        }
    }
}

// MARK: - Roles on a member

private struct MemberRolesEditor: View {
    @Environment(AppEnvironment.self) private var env
    let userID: String
    let name: String
    @State var current: [String]
    let original: [String]
    /// Their permissions now, so the risk prompt names only what the new roles add.
    let held: Int
    let restricted: Bool
    @State private var granted: Int?

    init(userID: String, name: String, current: [String], held: Int, restricted: Bool) {
        self.userID = userID
        self.name = name
        _current = State(initialValue: current)
        original = current
        self.held = held
        self.restricted = restricted
    }

    private var risk: String? { granted.flatMap { AdminCatalog.riskNote($0, over: held, restricted: restricted) } }

    var body: some View {
        // `granted` is nil until the roles load, so nothing is saved before the prompt can name what it adds.
        WorkspaceEditor("Roles", valid: !current.isEmpty && Set(current) != Set(original) && granted != nil,
                        confirmation: risk.map { "Change \(name)'s roles? \($0)" }) {
            try await env.api.change(.patch, "organization/members/\(userID)", ["role_ids": .strings(current)])
            await env.session.refreshMembership()
        } content: {
            RoleChecklist(selected: $current, restricted: restricted, granted: $granted)
        }
    }
}

/// The workspace's roles as checkable rows. Roles holding permissions the caller lacks can't be granted.
struct RoleChecklist: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var selected: [String]
    var restricted = false
    /// The OR of the selected roles' permissions once the roles have loaded, else nil.
    var granted: Binding<Int?>?
    @State private var load = WorkspaceLoad()
    @State private var action = WorkspaceAction()
    @State private var reading: Task<Void, Never>?
    private let query = WorkspaceQuery("organization/roles")

    private var owner: WorkspaceOwner? { env.session.workspaceOwner }

    /// The roles on screen, only when they were read for this member and workspace and are not stale.
    private var roles: [WorkspaceDocument]? {
        guard let owner, load.shows(owner), load.issue == nil, let rows = load.page?.rows else { return nil }
        return rows
    }

    /// Unknown until every selected role is among roles read here and now; a missing role never counts as zero.
    private var mask: Int? {
        guard let roles else { return nil }
        let picked = roles.filter { selected.contains($0.recordID) }
        guard Set(picked.map(\.recordID)) == Set(selected) else { return nil }
        return picked.reduce(0) { $0 | $1.int("permissions") }
    }

    private struct ReadKey: Equatable {
        let owner: WorkspaceOwner?
        let access: String
    }

    var body: some View {
        Section {
            if let page = load.page, load.shows(owner) {
                if load.issue != nil {
                    Label("Couldn't refresh the roles. Pick again once they load.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                    Button("Try again") { reread() }.disabled(load.loading)
                }
                WorkspaceRows(page.rows, empty: "This workspace has no roles yet.") { role in
                    row(role)
                }
                .disabled(load.issue != nil)
            } else if let issue = load.issue {
                Text(issue).foregroundStyle(WTheme.negative)
                Button("Try again") { reread() }.disabled(load.loading)
            } else {
                ProgressView()
            }
        } header: {
            Text("Roles")
        } footer: {
            Text(selected.isEmpty ? "Choose at least one role." : "A member holds every permission of each role they have.")
        }
        // The caller's own access decides which roles they can grant, so a change to it reads the roles again.
        .task(id: ReadKey(owner: owner, access: env.session.shellIdentity)) {
            granted?.wrappedValue = nil
            reading?.cancel()
            guard let owner else { return load.reset() }
            await load.refresh(env.api, query, owner: owner)
            if !Task.isCancelled { granted?.wrappedValue = mask }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in reread() }
        .onChange(of: mask, initial: true) { _, value in granted?.wrappedValue = value }
        .onDisappear { reading?.cancel() }

        if restricted, env.session.canAct(.manageTeam), let roles {
            let names = Set(roles.map { $0.text("name") })
            let missing = AdminCatalog.clientPresets.filter { !names.contains($0.name) && env.session.holds($0.permissions) }
            if !missing.isEmpty {
                Section {
                    ForEach(missing) { preset in
                        Button {
                            create(preset)
                        } label: {
                            WorkspaceRow(preset.name, preset.summary, symbol: "plus.circle", color: Color(adminHex: preset.color))
                        }
                        .buttonStyle(.borderless)
                    }
                } header: {
                    Text("Roles for selected resources")
                } footer: {
                    Text("For teammates and clients limited to selected campaigns and mailboxes. These roles work only inside what you select. Tapping one adds it to this workspace and picks it.")
                }
                .workspaceAction(action)
            }
        }
    }

    private func row(_ role: WorkspaceDocument) -> some View {
        let id = role.recordID
        let checked = selected.contains(id)
        let grantable = env.session.holds(role.int("permissions"))
        let scopeSafe = role.int("permissions") & ~(role.flag("acts_in_scope") ? AdminCatalog.scopeActions : AdminCatalog.scopeReads) == 0
        return Button {
            if checked { selected.removeAll { $0 == id } } else { selected.append(id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(checked ? WTheme.accentDeep : WTheme.inkTertiary)
                Circle().fill(Color(adminHex: role.text("color"))).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(role.text("name")).foregroundStyle(WTheme.ink)
                    Text(!grantable ? "Holds permissions you don't" : (restricted && !scopeSafe
                            ? "Only part of it applies to selected resources"
                            : AdminCatalog.summary(role.int("permissions"))))
                        .font(.caption)
                        .foregroundStyle(!grantable || (restricted && !scopeSafe) ? WTheme.warning : WTheme.inkSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!grantable && !checked)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private func create(_ preset: AdminCatalog.Template) {
        action.run({
            let created = try await env.api.change(.post, "organization/roles", [
                "name": .string(preset.name),
                "description": .string(preset.summary),
                "color": .string(preset.color),
                "permissions": .integer(preset.permissions),
                "acts_in_scope": .bool(preset.actsInScope),
            ])
            let id = created.record.recordID
            if !id.isEmpty, !selected.contains(id) { selected.append(id) }
            await load.refresh(env.api, query, owner: env.session.workspaceOwner)
        }, in: env.session.currentOrgID)
    }

    /// One follow-up read at a time, bound to the member and workspace open now.
    private func reread() {
        reading?.cancel()
        guard let owner else { return }
        reading = Task { await load.retry(env.api, query, owner: owner) }
    }
}

// MARK: - Resource access

/// `GET/PUT organization/members/:id/access`: the whole scope is replaced, so a retry lands on the same state.
private struct MemberAccessEditor: View {
    @Environment(AppEnvironment.self) private var env
    let userID: String
    let name: String
    let held: Int
    @State private var draft: AccessDraft?
    @State private var issue: String?

    var body: some View {
        Group {
            if let draft {
                MemberAccessForm(userID: userID, name: name, held: held, draft: draft)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't load access", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Access")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        issue = nil
        do {
            let value: WorkspaceValue = try await env.api.get("organization/members/\(userID)/access")
            draft = AccessDraft(value.record)
        } catch {
            issue = error.localizedDescription
        }
    }
}

private struct MemberAccessForm: View {
    @Environment(AppEnvironment.self) private var env
    let userID: String
    let name: String
    let held: Int
    let original: AccessDraft
    @State private var draft: AccessDraft

    init(userID: String, name: String, held: Int, draft: AccessDraft) {
        self.userID = userID
        self.name = name
        self.held = held
        original = draft
        _draft = State(initialValue: draft)
    }

    private var confirmation: String? {
        if draft.grantsNothing {
            return "Restrict \(name) to nothing? They keep their membership but see nothing until you share something."
        }
        if original.restricted, !draft.restricted {
            // Lifting the scope lets every permission their roles hold apply everywhere.
            let risk = AdminCatalog.riskNote(held).map { " " + $0 } ?? ""
            return "Give \(name) the entire workspace? Their roles then apply to every campaign, mailbox and contact.\(risk)"
        }
        return nil
    }

    var body: some View {
        WorkspaceEditor("Access", valid: draft != original && !draft.overLimit, confirmation: confirmation) {
            try await env.api.change(.put, "organization/members/\(userID)/access", draft.document)
            await env.session.refreshMembership()
        } content: {
            AccessGrantsEditor(draft: $draft)
        }
    }
}

/// Scope plus the folders, campaigns and mailboxes a restricted member reaches.
struct AccessGrantsEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var draft: AccessDraft
    @State private var senders: [WorkspaceDocument] = []

    private struct SenderKey: Equatable {
        let campaigns: [String]
        let folders: [String]
    }

    var body: some View {
        Section {
            Picker("Reaches", selection: $draft.restricted) {
                Text("Entire workspace").tag(false)
                Text("Selected resources").tag(true)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Access")
        } footer: {
            Text(draft.restricted
                 ? "For a teammate or a client. They reach only the campaigns and mailboxes selected below, and their role decides what they can do there. Team, billing, settings, contacts, mailbox settings and the rest of the workspace stay hidden from them whatever the role."
                 : "Their roles apply across the whole workspace.")
        }
        .task(id: SenderKey(campaigns: draft.restricted ? draft.campaigns : [], folders: draft.restricted ? draft.folders : [])) { await suggest() }
        if draft.restricted {
            Section {
                WorkspaceSelection(title: "Campaign folders", source: .folders, multiple: true, selected: $draft.folders)
                WorkspaceSelection(title: "Campaigns", source: .campaigns, multiple: true, selected: $draft.campaigns)
                WorkspaceSelection(title: "Mailboxes", source: .mailboxes, multiple: true, selected: $draft.mailboxes)
            } header: {
                Text("Selected resources")
            } footer: {
                if draft.overLimit {
                    Text("Select at most \(AccessDraft.maxGrants) of each: folders, campaigns and mailboxes. A folder covers every campaign in it.")
                        .foregroundStyle(WTheme.negative)
                } else if draft.grantsNothing {
                    Text("Nothing is selected yet, so they will see nothing.").foregroundStyle(WTheme.warning)
                } else {
                    Text("A folder covers whatever campaigns it holds at the time, including ones added later.")
                }
            }
            SuggestedSenders(draft: $draft, senders: senders)
        }
    }

    /// `GET organization/access/suggested-senders`: the mailboxes the shared campaigns send from.
    private func suggest() async {
        guard draft.restricted, !draft.campaigns.isEmpty || !draft.folders.isEmpty else {
            senders = []
            return
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let value: WorkspaceValue? = try? await env.api.get("organization/access/suggested-senders", query: [
            "campaign_ids": draft.campaigns.joined(separator: ","),
            "campaign_folder_ids": draft.folders.joined(separator: ","),
        ])
        guard !Task.isCancelled, let value else { return }
        senders = value.record.rows("data")
    }
}

/// Suggested senders not yet shared, each one tap to add.
private struct SuggestedSenders: View {
    @Binding var draft: AccessDraft
    let senders: [WorkspaceDocument]

    private var missing: [WorkspaceDocument] { senders.filter { !draft.mailboxes.contains($0.recordID) } }

    var body: some View {
        if !missing.isEmpty {
            Section {
                ForEach(missing.map { ($0.recordID, $0) }, id: \.0) { _, sender in
                    Button {
                        if !draft.mailboxes.contains(sender.recordID) { draft.mailboxes.append(sender.recordID) }
                    } label: {
                        HStack {
                            WorkspaceRow(sender.text("email"), sender.text("name") == sender.text("email") ? "" : sender.text("name"),
                                         symbol: "envelope", color: WTheme.accentDeep)
                            Image(systemName: "plus.circle.fill").foregroundStyle(WTheme.accentDeep)
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Share \(sender.text("email"))")
                }
                if missing.count > 1 {
                    Button("Share all \(missing.count)") {
                        for sender in missing where !draft.mailboxes.contains(sender.recordID) {
                            draft.mailboxes.append(sender.recordID)
                        }
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("Suggested mailboxes")
            } footer: {
                Text("These send the shared campaigns. Sharing them lets the member read the replies.")
            }
        }
    }
}

// MARK: - Invite

/// `POST organization/members/invite`, once per address, like the dashboard's paste-many invite.
struct InviteMemberView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var roles: [String] = []
    @State private var access = AccessDraft()
    @State private var granted: Int?
    /// False when the server logs mail instead of sending it, so the invitee never gets the email.
    @State private var mailDelivers = true

    /// Every distinct address in the field, split on spaces, commas, semicolons and new lines.
    private var addresses: [String] {
        var seen = Set<String>()
        return email.components(separatedBy: CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'")).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var invalid: [String] {
        addresses.filter { $0.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) == nil }
    }

    private var atLimit: Bool {
        guard let limit = env.session.currentOrg?.limits?.maxTeamMembers,
              let used = env.session.currentOrg?.counts?.totalMembers else { return false }
        return used + addresses.count > limit
    }

    private var confirmation: String? {
        let who = addresses.count == 1 ? addresses[0] : "\(addresses.count) people"
        var notes: [String] = []
        if access.grantsNothing { notes.append("Nothing is shared with them, so they will see nothing until you share something.") }
        if let risk = granted.flatMap({ AdminCatalog.riskNote($0, restricted: access.restricted) }) { notes.append(risk) }
        return notes.isEmpty ? nil : "Invite \(who)? " + notes.joined(separator: " ")
    }

    var body: some View {
        WorkspaceEditor("Invite members", submit: "Send",
                        valid: !addresses.isEmpty && invalid.isEmpty && !roles.isEmpty && granted != nil
                            && !access.overLimit && env.session.canAct(.manageTeam),
                        confirmation: confirmation) {
            try await send()
        } content: {
            Section {
                TextField("name@company.com", text: $email, axis: .vertical)
                    .lineLimit(1...6)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text(addresses.count > 1 ? "Email (\(addresses.count) people)" : "Email")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !invalid.isEmpty {
                        Text("Not an email address: \(invalid.prefix(3).joined(separator: ", "))\(invalid.count > 3 ? " and \(invalid.count - 3) more" : "").")
                            .foregroundStyle(WTheme.negative)
                    }
                    if !mailDelivers {
                        Text("This server doesn’t send email, so nobody receives the invitation. After sending, copy each invite link from Invites and share it yourself.")
                            .foregroundStyle(WTheme.warning)
                    } else {
                        Text("Paste several addresses to invite them together. Each gets an email with a link that works for 48 hours.")
                    }
                    if atLimit {
                        Text("This would pass the workspace’s member limit, so the server refuses invitations once it is full.")
                            .foregroundStyle(WTheme.warning)
                    }
                }
            }
            RoleChecklist(selected: $roles, restricted: access.restricted, granted: $granted)
            AccessGrantsEditor(draft: $access)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .task(id: APIClient.originKey()) {
            if let options = await env.session.fetchSignInOptions() { mailDelivers = options.mailDelivers }
        }
    }

    /// Invites in order. What was sent leaves the field, so a retry after a failure or a fresh sign-in never invites twice.
    private func send() async throws {
        var body: WorkspaceDocument = ["role_ids": .strings(roles)]
        if access.restricted { body["access"] = .object(access.document) }
        var failed: [(String, String)] = []
        var remaining = addresses
        while let address = remaining.first {
            body["email"] = .string(address)
            do {
                try await env.api.change(.post, "organization/members/invite", body)
                remaining.removeFirst()
            } catch let failure as APIError where failure.code == "reauth_required" {
                email = (remaining + failed.map(\.0)).joined(separator: "\n")
                throw failure
            } catch is CancellationError {
                email = (remaining + failed.map(\.0)).joined(separator: "\n")
                throw CancellationError()
            } catch {
                failed.append((address, error.localizedDescription))
                remaining.removeFirst()
            }
        }
        await env.session.refreshCurrentOrg()
        guard failed.isEmpty else {
            let sent = addresses.count - failed.count
            email = failed.map(\.0).joined(separator: "\n")
            let lines = failed.prefix(5).map { "\($0.0): \($0.1)" }.joined(separator: "\n")
            throw WorkspaceIssue((sent > 0 ? "Invited \(sent). " : "") + "These weren’t invited and are left in the field:\n" + lines)
        }
    }
}
