import SwiftUI

// MARK: - Seed inbox

/// One of the workspace's own seed inboxes from `GET /placement/seeds`, as compose may address it.
struct ComposeSeedInbox: Identifiable, Equatable, Sendable {
    /// The seed mailbox's `email_account_id`.
    var id: String
    var email: String
    var family: String
    var label: String

    /// Addressable workspace seeds: marked seed, active, unblocked, valid address; instance seeds (`seed: false`) never pass.
    static func eligible(_ row: WorkspaceDocument) -> ComposeSeedInbox? {
        guard row.flag("seed"), row.text("status") == "active", row.text("blocker").isEmpty else { return nil }
        let id = row.text("email_account_id")
        let email = row.text("email").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, ComposeEmailAddress.isValid(email) else { return nil }
        let family = row.text("family", "other")
        return ComposeSeedInbox(id: id, email: email, family: family, label: row.text("label", family.capitalized))
    }
}

/// Who a seed list or a remembered pick was read for: member, workspace, sign-in and server.
struct ComposeSeedScope: Equatable, Hashable, Sendable {
    var userID: String
    var orgID: String
    var identity: Int
    var origin: String
}

/// The last seed pick (mailbox ids only), in memory per member, sign-in, server and workspace; never on disk.
@MainActor
enum ComposeSeedMemory {
    private static var picks: [ComposeSeedScope: [String]] = [:]

    static func last(_ scope: ComposeSeedScope) -> [String] { picks[scope] ?? [] }

    static func remember(_ ids: [String], for scope: ComposeSeedScope) {
        // One scope at a time is all a device holds open; older sign-ins are dropped.
        picks = picks.filter { $0.key.identity == scope.identity && $0.key.origin == scope.origin }
        picks[scope] = ids
    }
}

/// Reads the workspace's seed inboxes for the compose picker; nothing here changes a seed or runs a test.
@MainActor
enum ComposeSeeds {
    /// `GET /placement/seeds` takes view_campaigns; compose itself takes access_unibox. Restricted members reach neither here.
    static func allowed(_ session: SessionStore) -> Bool {
        !session.restricted && session.can(.accessUnibox) && session.can(.viewCampaigns)
    }

    /// The scope the open session would read under now; nil when no workspace is open or the member may not read seeds.
    static func scope(_ session: SessionStore, api: APIClient) async -> ComposeSeedScope? {
        guard allowed(session), let owner = session.workspaceOwner else { return nil }
        let identity = await api.identity
        guard allowed(session), owner == session.workspaceOwner else { return nil }
        return ComposeSeedScope(userID: owner.userID, orgID: owner.orgID, identity: identity, origin: APIClient.originKey())
    }

    enum Outcome {
        case loaded(rows: [ComposeSeedInbox], skipped: Int)
        case denied
        case unavailable
        case failed(String)
    }

    /// One full read. The endpoint is a single unpaged list (`{"data": [...] | null}`); for an unrestricted member it is the whole workspace.
    static func fetch(_ api: APIClient, scope: ComposeSeedScope) async -> Outcome {
        let owner = WorkspaceOwner(userID: scope.userID, orgID: scope.orgID)
        do {
            let doc: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceContext.$identity.withValue(scope.identity) {
                    try await api.get("placement/seeds")
                }
            }
            let seeds = doc.rows("data").filter { $0.flag("seed") }
            let rows = seeds.compactMap(ComposeSeedInbox.eligible)
            return .loaded(rows: rows, skipped: seeds.count - rows.count)
        } catch let error as APIError {
            if case let .server(status, _) = error {
                if status == 403 { return .denied }
                if status == 501 { return .unavailable }
            }
            return .failed(error.localizedDescription)
        } catch {
            return .failed("Seed inboxes couldn't be loaded. Check your connection and try again.")
        }
    }
}

// MARK: - Picker sheet

/// Picks workspace seed inboxes for To; nothing changes until "Add to To", and nothing runs or sends until Send.
struct ComposeSeedPickerSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    /// Every address already on the draft (To, Cc, Bcc, typed but uncommitted), for de-duplication.
    var existing: [String]
    /// Addresses already in To, counted against the per-field cap.
    var toCount: Int
    /// The explicitly chosen sender, which is never offered as its own recipient.
    var senderAddress: String?
    /// Applies the confirmed pick to To after the parent rechecks its own gates; returns a refusal to show, or nil when added.
    var onAdd: (_ emails: [String], _ scope: ComposeSeedScope) -> String?

    /// The drafts endpoint keeps at most 100 addresses per field.
    static let fieldLimit = 100

    private enum Phase: Equatable {
        case loading
        case denied
        case unavailable
        case failed(String)
        case loaded
    }

    @State private var phase: Phase = .loading
    @State private var rows: [ComposeSeedInbox] = []
    @State private var skipped = 0
    @State private var scope: ComposeSeedScope?
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var generation = 0
    @State private var confirmAdd = false
    @State private var adding = false
    @State private var notice: String?

    private var taken: Set<String> {
        var set = Set(existing.map { UniboxAddress.bare($0).lowercased() })
        if let senderAddress, !senderAddress.isEmpty { set.insert(senderAddress.lowercased()) }
        return set
    }

    private func reason(_ seed: ComposeSeedInbox) -> String? {
        let key = seed.email.lowercased()
        if let senderAddress, senderAddress.lowercased() == key { return "Sending from it" }
        return taken.contains(key) ? "Already on this email" : nil
    }

    private var addable: [ComposeSeedInbox] { rows.filter { reason($0) == nil } }

    private var visible: [ComposeSeedInbox] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return rows }
        return rows.filter { $0.email.lowercased().contains(q) || $0.label.lowercased().contains(q) || $0.family.lowercased().contains(q) }
    }

    private var visibleAddable: [ComposeSeedInbox] { visible.filter { reason($0) == nil } }

    private struct Family: Identifiable {
        var id: String
        var label: String
        var seeds: [ComposeSeedInbox]
    }

    private var families: [Family] {
        var order: [String] = []
        var groups: [String: [ComposeSeedInbox]] = [:]
        for seed in visible {
            if groups[seed.family] == nil { order.append(seed.family) }
            groups[seed.family, default: []].append(seed)
        }
        return order.compactMap { fam in groups[fam].map { Family(id: fam, label: $0.first?.label ?? fam, seeds: $0) } }
    }

    /// The pick in list order, limited to rows still addable.
    private var picked: [ComposeSeedInbox] { addable.filter { selected.contains($0.id) } }

    private var overflow: Int { max(0, toCount + picked.count - Self.fieldLimit) }

    private var restorable: [String] {
        guard let scope else { return [] }
        let ids = Set(ComposeSeedMemory.last(scope))
        return addable.filter { ids.contains($0.id) }.map(\.id)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Seed inboxes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    if phase == .loaded, !addable.isEmpty {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button {
                                    selected.formUnion(visibleAddable.map(\.id))
                                } label: {
                                    Label(query.isEmpty ? "Select all" : "Select all shown", systemImage: "checkmark.circle")
                                }
                                .disabled(visibleAddable.allSatisfy { selected.contains($0.id) })
                                Button {
                                    selected.removeAll()
                                } label: {
                                    Label("Clear selection", systemImage: "xmark.circle")
                                }
                                .disabled(selected.isEmpty)
                                if !restorable.isEmpty {
                                    Button {
                                        selected = Set(restorable)
                                    } label: {
                                        Label("Use last pick (\(restorable.count))", systemImage: "arrow.uturn.backward")
                                    }
                                }
                            } label: {
                                Image(systemName: "checklist")
                            }
                            .accessibilityLabel("Selection options")
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if phase == .loaded, !rows.isEmpty { reviewBar }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(adding)
        .task(id: env.session.shellIdentity) { await load() }
        .confirmationDialog("Add \(picked.count) seed \(picked.count == 1 ? "inbox" : "inboxes") to To?",
                            isPresented: $confirmAdd, titleVisibility: .visible) {
            Button("Add to To") { Task { await add() } }
            Button("Keep choosing", role: .cancel) {}
        } message: {
            Text("\(picked.map(\.email).joined(separator: ", "))\n\nEvery To recipient sees every other To address, including these. This changes the draft only: no placement test runs, and nothing is sent until you tap Send.")
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView("Loading seed inboxes…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .denied:
            ContentUnavailableView("Seed inboxes aren't available to you",
                                   systemImage: "lock",
                                   description: Text("Viewing seed inboxes needs both Unibox access and permission to view campaigns in this workspace."))
        case .unavailable:
            ContentUnavailableView("Placement isn't set up on this server",
                                   systemImage: "tray.2",
                                   description: Text("This Warmbly server has placement testing turned off, so it has no seed inboxes to add."))
        case let .failed(message):
            ContentUnavailableView {
                Label("Couldn't load seed inboxes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded:
            if rows.isEmpty {
                ContentUnavailableView("No seed inboxes",
                                       systemImage: "tray",
                                       description: Text(skipped > 0
                                           ? "This workspace's \(skipped == 1 ? "seed inbox isn't" : "\(skipped) seed inboxes aren't") active right now, so none can be added."
                                           : "Mark one of this workspace's own mailboxes as a seed under Placement to add it here. Platform seed panels aren't offered in compose."))
            } else {
                list
            }
        }
    }

    private var list: some View {
        List {
            Section {
                Label {
                    Text("A quick manual look: one message goes to every seed you add. For a copy each and a verdict per seed, run a placement test from Placement instead.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                }
                if skipped > 0 {
                    Text("\(skipped) inactive or unavailable seed \(skipped == 1 ? "inbox is" : "inboxes are") hidden.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if addable.isEmpty {
                    Text("Every seed inbox is already on this email or is the sender. No more are available.")
                        .font(.footnote.weight(.medium))
                }
            }
            if visible.isEmpty {
                Section {
                    Text("No seed inboxes match \u{201C}\(query)\u{201D}.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(families) { group in
                Section {
                    ForEach(group.seeds) { seed in row(seed) }
                } header: {
                    familyHeader(group.label, seeds: group.seeds)
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search seed inboxes")
    }

    private func familyHeader(_ label: String, seeds: [ComposeSeedInbox]) -> some View {
        let open = seeds.filter { reason($0) == nil }.map(\.id)
        let all = !open.isEmpty && open.allSatisfy { selected.contains($0) }
        return HStack {
            Text("\(label) · \(seeds.count)")
            Spacer()
            if open.count > 1 || (open.count == 1 && seeds.count > 1) {
                Button(all ? "Clear" : "Select \(open.count)") {
                    if all { selected.subtract(open) } else { selected.formUnion(open) }
                }
                .font(.caption.weight(.semibold))
                .textCase(nil)
                .accessibilityLabel(all ? "Clear \(label)" : "Select all \(label)")
            }
        }
    }

    private func row(_ seed: ComposeSeedInbox) -> some View {
        let blocked = reason(seed)
        let on = blocked != nil || selected.contains(seed.id)
        return Button {
            guard blocked == nil else { return }
            if selected.contains(seed.id) { selected.remove(seed.id) } else { selected.insert(seed.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 18))
                    .foregroundStyle(blocked != nil ? Color.secondary : on ? WTheme.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(seed.email)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(blocked != nil ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(blocked ?? seed.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(blocked != nil || adding)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected.contains(seed.id) ? .isSelected : [])
        .accessibilityHint(blocked ?? (selected.contains(seed.id) ? "Removes it from the pick" : "Adds it to the pick"))
    }

    // MARK: Review

    private var reviewBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !picked.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(picked) { seed in
                            Text(seed.email)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(WTheme.accent.opacity(0.12), in: Capsule())
                        }
                    }
                }
                .accessibilityLabel("Selected: \(picked.map(\.email).joined(separator: ", "))")
            }
            if overflow > 0 {
                Text("To holds at most \(Self.fieldLimit) addresses and has \(toCount). Deselect \(overflow) to add the rest.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Every To recipient sees the other To addresses. Adding edits this draft only; nothing sends until you tap Send.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(picked.isEmpty ? "None selected" : "\(picked.count) selected")
                    .font(.subheadline.weight(.medium))
                    .contentTransition(.numericText())
                Spacer()
                Button {
                    notice = nil
                    confirmAdd = true
                } label: {
                    if adding { ProgressView() } else { Text("Review and add") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(picked.isEmpty || overflow > 0 || adding)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Loading and adding

    private func load() async {
        generation += 1
        let gen = generation
        adding = false
        confirmAdd = false
        selected.removeAll()
        notice = nil
        guard let scope = await ComposeSeeds.scope(env.session, api: env.api) else {
            guard gen == generation else { return }
            self.scope = nil
            rows = []
            phase = .denied
            return
        }
        guard gen == generation else { return }
        self.scope = scope
        phase = .loading
        let outcome = await ComposeSeeds.fetch(env.api, scope: scope)
        guard gen == generation, await ComposeSeeds.scope(env.session, api: env.api) == scope else { return }
        switch outcome {
        case let .loaded(fresh, hidden):
            rows = fresh.sorted { ($0.label, $0.email.lowercased()) < ($1.label, $1.email.lowercased()) }
            skipped = hidden
            phase = .loaded
        case .denied: rows = []; phase = .denied
        case .unavailable: rows = []; phase = .unavailable
        case let .failed(message): rows = []; phase = .failed(message)
        }
    }

    /// Re-reads the seed list and adds only the chosen ids still eligible, so a seed changed elsewhere is never addressed.
    private func add() async {
        guard let scope, !adding else { return }
        let chosen = picked
        guard !chosen.isEmpty else { return }
        generation += 1
        let gen = generation
        adding = true
        defer { if gen == generation { adding = false } }
        let outcome = await ComposeSeeds.fetch(env.api, scope: scope)
        guard gen == generation else { return }
        guard await ComposeSeeds.scope(env.session, api: env.api) == scope else {
            notice = "Your access or workspace changed, so nothing was added."
            return
        }
        guard case let .loaded(fresh, _) = outcome else {
            notice = "Seed inboxes couldn't be checked again, so nothing was added. Try again."
            return
        }
        let current = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let still = chosen.compactMap { seed in current[seed.id].flatMap { $0.email.caseInsensitiveCompare(seed.email) == .orderedSame ? $0 : nil } }
        guard still.count == chosen.count else {
            rows = fresh.sorted { ($0.label, $0.email.lowercased()) < ($1.label, $1.email.lowercased()) }
            selected = Set(still.map(\.id))
            notice = "\(chosen.count - still.count) of the chosen seed inboxes changed or stopped being available. Review the pick and add again."
            return
        }
        if let refusal = onAdd(still.map(\.email), scope) {
            notice = refusal
            return
        }
        ComposeSeedMemory.remember(still.map(\.id), for: scope)
        dismiss()
    }
}

// MARK: - Added banner

/// Says seeds joined To, that every To recipient sees them and nothing has sent, with Undo.
struct ComposeSeedAddedBanner: View {
    let count: Int
    let undo: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "tray.2")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Added \(count) seed \(count == 1 ? "inbox" : "inboxes") to To. Every To recipient sees them; nothing sends until you tap Send.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Undo", action: undo)
                .font(.footnote.weight(.semibold))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityHint("Removes the seed inboxes just added from To")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(minHeight: 40)
        .accessibilityElement(children: .contain)
    }
}
