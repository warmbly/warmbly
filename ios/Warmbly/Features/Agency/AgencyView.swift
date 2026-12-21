import Combine
import SwiftUI

/// Agencies the caller staffs; reachable from any workspace, since `/agency` authorizes staff and memberships itself.
struct AgencyView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var agencies: [WorkspaceDocument] = []
    @State private var loaded = false
    @State private var issue: String?
    @State private var chosen: String?
    @State private var creating = false
    @State private var revision = 0
    /// Who the list on screen was read for; another member or server never sees it.
    @State private var readFor: MigrationContext?
    /// The agency page a client view was left for, applied once the list shows that agency.
    @State private var returning: ClientPreviewFlow.AgencyReturn?
    @State private var brandingFor: String?
    /// The page a link asked for, applied once in the agency the member picks.
    @State private var link: AgencyLinkPage?

    init(opening: AgencyLinkPage? = nil) {
        _link = State(initialValue: opening)
    }

    private struct Key: Equatable {
        let user: String?
        let revision: Int
    }

    var body: some View {
        Group {
            // A link never guesses between agencies; a chosen agency that is gone falls back to the first remaining.
            if let link, agencies.count > 1, !agencies.contains(where: { $0.recordID == chosen }) {
                AgencyLinkChoice(page: link, agencies: agencies, chosen: $chosen) { self.link = nil }
            } else if let id = agencies.first(where: { $0.recordID == chosen })?.recordID ?? agencies.first?.recordID {
                AgencyHomeView(agencyID: id, agencies: agencies, chosen: $chosen, brandingFor: $brandingFor, link: $link, onChange: { revision += 1 })
                    .id(id)
            } else if loaded {
                AgencyStartView(issue: issue, creating: $creating, retry: { revision += 1 })
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Agency")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if returning == nil { returning = ClientPreviewFlow.shared.takeReturn(env.session) } }
        .task(id: Key(user: env.session.user?.id, revision: revision)) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
        .sheet(isPresented: $creating) {
            NavigationStack {
                AgencyCreateSheet { created in
                    chosen = created
                    revision += 1
                }
            }
        }
    }

    private func load() async {
        let here = await MigrationContext.current(env.session, MigrationScope(agencyID: ""))
        if readFor != here {
            // Another member, sign-in or server: a link opened for the earlier one is dropped.
            if readFor != nil { link = nil }
            agencies = []
            chosen = nil
            loaded = false
        }
        guard here.userID != nil, here.shown(env.session) else { return }
        do {
            let list: WorkspaceValue = try await here.bound(env.session) { try await env.api.get("agency") }
            try Task.checkCancellation()
            guard here.shown(env.session) else { return }
            agencies = list.record.rows("data")
            // No agency to open the page in; one created next does not inherit the link.
            if agencies.isEmpty { link = nil }
            readFor = here
            issue = nil
            // Back from a client view: its agency, and its branding page when it was opened from there.
            if let ticket = returning, agencies.contains(where: { $0.recordID == ticket.agencyID }) {
                chosen = ticket.agencyID
                if ticket.branding { brandingFor = ticket.agencyID }
            }
            returning = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            // Only a transient failure keeps the agencies up; a refusal leaves none to open.
            if !MigrationStore.transient(error) {
                agencies = []
                readFor = nil
            }
            issue = error.localizedDescription
        }
        loaded = true
    }
}

/// No agency yet: what one is, and creating it. Creating one buys nothing and picks no plan.
private struct AgencyStartView: View {
    @Environment(AppEnvironment.self) private var env
    let issue: String?
    @Binding var creating: Bool
    let retry: () -> Void

    var body: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again", action: retry)
                }
            }
            Section {
                WorkspaceRow("Run client workspaces from one place",
                             "An agency holds client workspaces, the staff who work in them, one shared monthly send pool and one bill.",
                             symbol: "building.2.crop.circle", color: WTheme.special)
                Button("Create an agency", systemImage: "plus") { creating = true }
                    .frame(minHeight: 44)
            } footer: {
                Text("Creating an agency is free and charges nothing. Clients can be added once the agency has a plan in force.")
            }
            AgencyMembershipSection()
        }
        .listStyle(.insetGrouped)
    }
}

/// The current workspace's own agency, seen from the workspace side, with its owner's way out.
struct AgencyMembershipSection: View {
    @Environment(AppEnvironment.self) private var env
    @State private var action = WorkspaceAction()
    @State private var asking = false

    var body: some View {
        let session = env.session
        if let agency = session.currentAgency {
            Section {
                LabeledContent("Billed through", value: agency.name)
                if session.isOwner, agency.canLeave != false {
                    Button("Leave \(agency.name)", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        asking = true
                    }
                    .frame(minHeight: 44)
                    .confirmationDialog("Leave \(agency.name)?", isPresented: $asking, titleVisibility: .visible) {
                        Button("Leave agency", role: .destructive) { leave(agency) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The workspace keeps its mailboxes, warmup history, data and the members it added itself. The agency's plan no longer covers it and no plan is bought or restored, so campaigns can pause until it has a plan of its own. People the agency added lose access. Needs a recent sign-in.")
                    }
                    .workspaceAction(action)
                }
            } header: {
                Text("This workspace")
            } footer: {
                Text(session.isOwner
                     ? "This workspace's plan comes from the agency and its sends count toward the agency's pool. Leaving takes it off the agency's plan without buying another one."
                     : "This workspace's plan comes from the agency. Only the workspace's owner can take it out of the agency.")
            }
        }
    }

    private func leave(_ agency: OrganizationMember.AgencyRef) {
        let org = env.session.currentOrgID
        action.run({
            // Rechecked at confirmation and after a reauth: same workspace, same agency, still its real owner.
            try env.session.confirmAgencyLeave(orgID: org, agencyID: agency.id)
            try await env.api.change(.post, "organization/agency/leave")
            await env.session.refreshMembership()
            await env.session.refreshCurrentOrg()
            action.notice = "This workspace left \(agency.name)."
        }, in: org)
    }
}

private struct AgencyCreateSheet: View {
    @Environment(AppEnvironment.self) private var env
    let created: (String) -> Void
    @State private var name = ""

    var body: some View {
        WorkspaceEditor("New agency", submit: "Create", valid: !name.trimmedField.isEmpty) {
            let result = try await env.api.change(.post, "agency", ["name": .string(name.trimmedField)])
            created(result.record.recordID)
        } content: {
            Section {
                TextField("Agency name", text: $name)
                    .textInputAutocapitalization(.words)
            } footer: {
                Text("You become its owner. Nothing is charged.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() }
        }
    }
}

struct AgencyCloseButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { Button("Cancel") { dismiss() } }
}

/// One agency: who it is, what needs attention, and each part of it.
private struct AgencyHomeView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    let agencies: [WorkspaceDocument]
    @Binding var chosen: String?
    @Binding var brandingFor: String?
    @Binding var link: AgencyLinkPage?
    let onChange: () -> Void
    @State private var store: AgencyStore
    /// The linked page on screen; Back clears it and nothing reopens it.
    @State private var linked: AgencyLinkPage?
    @State private var opening: WorkspaceDocument?
    @State private var viewing: WorkspaceDocument?
    @State private var renaming = false

    init(agencyID: String, agencies: [WorkspaceDocument], chosen: Binding<String?>, brandingFor: Binding<String?>, link: Binding<AgencyLinkPage?>, onChange: @escaping () -> Void) {
        _brandingFor = brandingFor
        _link = link
        self.agencyID = agencyID
        self.agencies = agencies
        _chosen = chosen
        self.onChange = onChange
        _store = State(initialValue: AgencyStore(agencyID: agencyID))
    }

    var body: some View {
        List {
            if agencies.count > 1 {
                Section {
                    Picker("Agency", selection: Binding(get: { agencyID }, set: { chosen = $0 })) {
                        ForEach(agencies, id: \.recordID) { a in Text(a.text("name", "Agency")).tag(a.recordID) }
                    }
                }
            }
            if let issue = store.issue {
                Section {
                    if store.lost {
                        Label("You can't open this agency now. You may have left its staff, or it was removed. \(issue)",
                              systemImage: "lock")
                            .foregroundStyle(WTheme.negative)
                        Button("Back to my agencies") { onChange() }
                    } else {
                        Label(store.isStale ? "Couldn't refresh, so this is the agency as last loaded. \(issue)" : issue,
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(store.isStale ? WTheme.warning : WTheme.negative)
                    }
                    Button("Try again") { Task { await store.load(env.api, env.session) } }
                }
            }
            if !store.agency.isEmpty {
                header
                AgencyOverviewSections(store: store, opening: $opening, viewing: $viewing)
                sections
            }
            AgencyMembershipSection()
        }
        .listStyle(.insetGrouped)
        .overlay { if !store.loaded { ProgressView() } }
        .task(id: env.session.user?.id) { await store.load(env.api, env.session) }
        .refreshable { await store.load(env.api, env.session) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await store.load(env.api, env.session) }
        }
        .agencyOpensClient($opening, store: store)
        .agencyViewsAsClient($viewing, agencyID: agencyID, access: { store.access($0) })
        .navigationDestination(isPresented: Binding(get: { brandingFor == agencyID && !store.agency.isEmpty },
                                                    set: { if !$0 { brandingFor = nil } })) {
            AgencyBrandView(agencyID: agencyID, store: store)
        }
        .navigationDestination(item: $linked) { page in linkedPage(page) }
        .onChange(of: store.scope, initial: true) { applyLink() }
        .toolbar {
            if store.canManage {
                ToolbarItem(placement: .primaryAction) {
                    Button("Rename", systemImage: "pencil") { renaming = true }
                }
            }
        }
        // A lost agency or a role that no longer manages closes what only a manager could open.
        .onChange(of: store.canManage) { if !store.canManage { renaming = false } }
        .onChange(of: store.lost) { if store.lost { opening = nil; viewing = nil; linked = nil; link = nil; onChange() } }
        .sheet(isPresented: $renaming) {
            NavigationStack {
                WorkspaceForm("Rename agency", method: .patch, path: store.base, initial: ["name": .string(store.name)],
                              fields: [WorkspaceField("name", "Agency name", required: true)]) { _ in onChange() }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { AgencyCloseButton() } }
            }
        }
    }

    private var header: some View {
        let status = AgencyFormat.status(store.agency.text("status"))
        let plan = store.agency.object("plan")
        return Section {
            WorkspaceRow(store.name, "You are \(store.role == .owner ? "the owner" : "staff, as \(store.role.title.lowercased())")",
                         symbol: "building.2.crop.circle", color: WTheme.special)
            LabeledContent("Plan", value: plan.text("name", store.agency.object("granted").isEmpty ? "None" : "Granted plan"))
            LabeledContent("Status") { Text(status.0).foregroundStyle(status.1) }
            LabeledContent("Clients", value: "\(store.clients.count)")
            if !store.canAddClients {
                Label("Clients can be added once the agency has a plan in force.", systemImage: "info.circle")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    @ViewBuilder private var sections: some View {
        Section("Manage") {
            NavigationLink { AgencyClientsView(store: store) } label: {
                WorkspaceRow("Clients", "Workspaces, monthly caps and access", symbol: "person.2.crop.square.stack", color: WTheme.accentDeep,
                             value: "\(store.clients.count)")
            }
            NavigationLink { AgencyStaffView(store: store) } label: {
                WorkspaceRow("Staff", "Who works across every client", symbol: "person.3", color: WTheme.accentDeep)
            }
            NavigationLink { AgencyOperationsView(agencyID: agencyID) } label: {
                WorkspaceRow("Inbox, mailboxes and store", "Replies, mailboxes and inbox vendors across clients",
                             symbol: "tray.2", color: WTheme.positive)
            }
            NavigationLink { MigrationView(agencyID: agencyID, clients: store.clients, clientAccess: store.clientAccess) } label: {
                WorkspaceRow("Migrate", "Bring clients from another tool", symbol: "arrow.right.arrow.left", color: WTheme.positive)
            }
        }
        Section("Plan and usage") {
            NavigationLink { AgencyUsageView(store: store) } label: {
                WorkspaceRow("Usage", "Shared send pool and AI balance", symbol: "chart.bar", color: WTheme.warning)
            }
            NavigationLink { AgencyBillingView(store: store) } label: {
                WorkspaceRow("Billing", "Plan, top-ups and cards, read only", symbol: "creditcard", color: WTheme.warning)
            }
        }
        Section {
            NavigationLink { AgencyBrandView(agencyID: agencyID, store: store) } label: {
                WorkspaceRow("Branding", "Brand and portal domain for every client", symbol: "paintpalette", color: .indigo)
            }
            // Agency keys are managed by owners and admins from a session only (routes.go).
            if store.canManage {
                NavigationLink { AgencyKeysView(agencyID: agencyID) } label: {
                    WorkspaceRow("API keys", "Keys that reach the agency and its clients", symbol: "key", color: .indigo)
                }
            }
        } header: {
            Text("White label and developers")
        }
    }
}

extension AgencyHomeView {
    /// Opens a linked page once, after this agency is read for this member; branding uses its own return path.
    fileprivate func applyLink() {
        guard let page = link, !store.agency.isEmpty else { return }
        link = nil
        if page == .branding { brandingFor = agencyID } else { linked = page }
    }

    /// The agency's existing screen for a linked page; each keeps its own role and access gates.
    @ViewBuilder fileprivate func linkedPage(_ page: AgencyLinkPage) -> some View {
        switch page {
        case .clients: AgencyClientsView(store: store)
        case .inbox: AgencyInboxView(store: store)
        case .mailboxes: AgencyMailboxesView(store: store)
        case .store: AgencyStoreView(store: store)
        case .usage: AgencyUsageView(store: store)
        case .billing: AgencyBillingView(store: store)
        case .staff: AgencyStaffView(store: store)
        case .branding: AgencyBrandView(agencyID: agencyID, store: store)
        case .apiKeys: AgencyKeysView(agencyID: agencyID)
        case .migrate: MigrationView(agencyID: agencyID, clients: store.clients, clientAccess: store.clientAccess)
        }
    }
}

/// Which agency a linked page opens in, asked when the member is staff of several.
private struct AgencyLinkChoice: View {
    let page: AgencyLinkPage
    let agencies: [WorkspaceDocument]
    @Binding var chosen: String?
    let skip: () -> Void

    var body: some View {
        List {
            Section {
                ForEach(agencies, id: \.recordID) { agency in
                    let role = agency.text("role")
                    Button { chosen = agency.recordID } label: {
                        WorkspaceRow(agency.text("name", "Agency"), role.isEmpty ? "" : "You are \(AgencyRole(role).title.lowercased())",
                                     symbol: "building.2.crop.circle", color: WTheme.special)
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("Open \(page.title) in")
            } footer: {
                Text("You're on the staff of more than one agency, so pick the one this link is for.")
            }
            Section {
                Button("Go to the agency home instead", action: skip)
            }
        }
        .listStyle(.insetGrouped)
    }
}
