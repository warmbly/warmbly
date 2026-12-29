import Foundation
import SwiftUI

// A segment's members as a working list: search, filters, selection and actions all pinned to this segment.

/// Has its own `ContactsStore`, so the segment stays fixed and the Contacts list's search, selection and saved view are untouched.
struct SegmentMembersView: View {
    @Environment(AppEnvironment.self) private var env

    let segment: WorkspaceDocument

    @State private var store: ContactsStore
    @State private var categoryStore = ContactCategoryStore()
    @State private var criteriaOptions = ContactCriteriaOptions()
    @State private var showFilters = false
    @State private var exportGrant: ContactExportGrant?
    @State private var selectionSheet: ContactSelectionSheetItem?
    @State private var connections = ContactActionConnections()
    @State private var change: SegmentMemberChange?
    @State private var addingContacts = false
    @State private var opened: Contact?
    @State private var notice: String?
    /// The member and workspace the list was opened in; another one never sees it.
    @State private var boundOwner: WorkspaceOwner?

    init(segment: WorkspaceDocument) {
        self.segment = segment
        _store = State(initialValue: ContactsStore(fixedSegment: segment.recordID))
    }

    private var segmentID: String { segment.recordID }
    private var segmentName: String { segment.displayTitle }
    private var manage: Bool { ContactSelectionAccess(session: env.session).manage }
    private var canExport: Bool { ContactExportAccess.allowed(env.session) }
    private var moved: Bool { boundOwner != nil && env.session.workspaceOwner != boundOwner }

    var body: some View {
        @Bindable var store = store
        List {
            if moved {
                Section {
                    Label("This segment belongs to another workspace or sign-in. Go back and open it again.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                }
            } else {
                header
                rows
            }
        }
        .listStyle(.plain)
        .navigationTitle(store.selectionMode ? "\(store.selectedCount.formatted()) selected" : "Members")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $store.query, prompt: "Search members")
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) {
            if store.selectionMode && !moved {
                ContactSelectionBar(count: store.selectedCount, onEdit: {}, onDelete: {}, actions: selectionActions, canWrite: false)
                    .padding(.bottom, 10)
            }
        }
        .navigationDestination(item: $opened) { ContactDetailView(contact: $0) }
        .sheet(isPresented: $showFilters) {
            ContactFiltersSheet(categories: categoryStore.categories, initial: store.filters, customFieldKeys: store.customFieldKeys,
                                options: criteriaOptions) { store.applyFilters($0, campaignsAllowed: env.session.can(.viewCampaigns)) }
                .presentationDetents([.large])
                .task {
                    await criteriaOptions.load(env.api, org: env.session.currentOrgID, segments: true, campaigns: env.session.can(.viewCampaigns))
                }
        }
        .sheet(item: $exportGrant) { ContactExportSheet(grant: $0) }
        .sheet(item: $selectionSheet) { item in
            ContactSelectionActionSheet(item: item) { accepted in await finished(accepted, owner: item.grant.target.owner) }
        }
        .sheet(item: $change) { change in
            SegmentMemberChangeSheet(change: change) { accepted in await finished(accepted, owner: change.grant.target.owner) }
        }
        .sheet(isPresented: $addingContacts, onDismiss: reload) {
            NavigationStack {
                SegmentMembershipView(segment: segment)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { addingContacts = false } } }
            }
        }
        .alert("Warmbly", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(notice ?? "") }
        .task(id: store.query) {
            if store.hasLoaded { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled, !moved else { return }
            if boundOwner == nil { boundOwner = env.session.workspaceOwner }
            await store.load(env.api)
        }
        .task(id: filterKey) {
            guard store.hasLoaded, !moved else { return }
            await store.load(env.api)
        }
        .task(id: env.realtime.pulse(for: .contacts)) {
            guard store.hasLoaded, !moved else { return }
            await store.load(env.api)
        }
        .task { await categoryStore.load(env.api) }
        .onChange(of: store.selectionMode) { _, selecting in
            if selecting, !moved, ContactSelectionAccess(session: env.session).apollo { Task { await connections.load(env.session) } }
        }
        // A changed role or workspace ends the selection and closes what was opened over it.
        .onChange(of: env.session.shellIdentity) {
            connections.reset()
            closeSheets()
        }
        .onChange(of: env.session.workspaceOwner) { _, owner in
            guard owner != boundOwner else { return }
            connections.reset()
            closeSheets()
            store.resetForWorkspace()
        }
    }

    /// The criteria without the typed search, which reloads on its own debounce.
    private var filterKey: Data? {
        var body = store.searchBody()
        body.query = nil
        return ContactExportWire.key(body)
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        Section {
            if store.selectionMode {
                selectionControls
            } else {
                HStack {
                    Text(countLine).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    Spacer()
                    if store.filters.activeCount > 0 {
                        Button("Clear filters") { store.applyFilters(ContactAdvancedFilters(), campaignsAllowed: env.session.can(.viewCampaigns)) }
                            .font(.subheadline)
                    }
                }
                let chips = store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: nil)
                if !chips.isEmpty {
                    Text(chips.map(\.text).joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let reload = store.reloadError {
                Label("Couldn't refresh: \(reload)", systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
            }
        } footer: {
            Text("Always inside \(segmentName). Clearing filters keeps the segment. Members excluded by hand don't appear here; see Manual changes.")
        }
    }

    private var countLine: String {
        guard store.hasLoaded, let total = store.totalCount else { return "Loading members…" }
        let narrowed = store.isSearching || store.filters.activeCount > 0
        return "\(total.formatted()) \(narrowed ? "matching " : "")member\(total == 1 ? "" : "s")"
    }

    @ViewBuilder
    private var selectionControls: some View {
        HStack {
            Button("Done") { store.exitSelection() }
            Spacer()
            Button(store.allLoadedSelected ? "Clear" : "Select loaded") { store.selectAllLoaded() }
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        if store.allMatching {
            let unticked = store.excluded.count
            Text("Every member matching this search is selected: about \(store.selectedCount.formatted())\(unticked > 0 ? ", minus \(unticked.formatted()) unticked" : "").")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        } else if store.canSelectAllMatching, store.allLoadedSelected, let total = store.totalCount {
            Button("Select all \(total.formatted()) matching members") {
                if !store.selectAllMatching() {
                    notice = "More than \(ContactActionTarget.maxAllMatching.formatted()) members match. Narrow the search to act on every match."
                }
            }
            .frame(minHeight: 44)
        }
    }

    // MARK: Rows

    @ViewBuilder
    private var rows: some View {
        if let error = store.errorMessage, store.contacts.isEmpty {
            Section {
                Text(error).foregroundStyle(WTheme.warning)
                Button("Try again") { reload() }.frame(minHeight: 44)
            }
        } else if store.hasLoaded, store.contacts.isEmpty {
            Section {
                Text(store.isSearching || store.filters.activeCount > 0 ? "No members match." : "No members yet. Contacts join as they match the rules, or when included by hand.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                ForEach(store.contacts) { contact in
                    Button {
                        if store.selectionMode { store.toggleSelected(contact.id) } else { opened = contact }
                    } label: {
                        ContactRow(contact: contact, selecting: store.selectionMode, selected: store.isSelected(contact.id))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(store.selectionMode && store.isSelected(contact.id) ? .isSelected : [])
                    .contextMenu { rowMenu(contact) }
                    .onAppear {
                        if contact.id == store.contacts.last?.id { Task { await store.loadMore(env.api) } }
                    }
                }
                if store.loadMoreFailed {
                    Button("Load more") { Task { await store.loadMore(env.api) } }.frame(minHeight: 44)
                } else if store.hasMore {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
            }
        }
    }

    @ViewBuilder
    private func rowMenu(_ contact: Contact) -> some View {
        if !store.selectionMode {
            Button("Select", systemImage: "checkmark.circle") { store.enterSelection(with: contact.id) }
            if manage {
                Button("Remove from segment", systemImage: "person.badge.minus") { openChange(.exclude, row: contact) }
                Button("Follow segment rules", systemImage: "arrow.uturn.backward") { openChange(.auto, row: contact) }
            }
            if canExport {
                Button("Export", systemImage: "square.and.arrow.up") { openExport(row: contact) }
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { showFilters = true } label: {
                Image(systemName: store.filters.activeCount > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel(store.filters.activeCount > 0 ? "Filters, \(store.filters.activeCount) on" : "Filters")
            .disabled(moved)
            Menu {
                Button("Select", systemImage: "checkmark.circle") { store.enterSelection() }
                    .disabled(store.contacts.isEmpty || store.selectionMode)
                if manage {
                    Button("Add contacts", systemImage: "person.badge.plus") { addingContacts = true }
                }
                if canExport {
                    Button("Export members", systemImage: "square.and.arrow.up") { openExport() }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("Member actions")
            .disabled(moved)
        }
    }

    // MARK: Actions

    private var selectionActions: [ContactBulkMenuAction] {
        var items: [ContactBulkMenuAction] = []
        if manage {
            items.append(ContactBulkMenuAction(title: "Remove from segment", symbol: "person.badge.minus") { openChange(.exclude) })
            items.append(ContactBulkMenuAction(title: "Follow segment rules", symbol: "arrow.uturn.backward") { openChange(.auto) })
        }
        items += ContactSelectionMenu.items(ContactSelectionAccess(session: env.session), apollo: connections.apollo) { openShared($0) }
        if canExport {
            items.append(ContactBulkMenuAction(title: "Export", symbol: "square.and.arrow.up") { openExport(selected: true) })
        }
        return items
    }

    /// The list as the member sees it, in words.
    private var criteriaLines: [String] {
        var lines = ["Segment: \(segmentName)"]
        let query = store.query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { lines.append("Search: “\(query)”") }
        lines += store.filters.chips(categories: categoryStore.categories, options: criteriaOptions, fixedCampaign: nil).map(\.text)
        if store.allMatching, !store.excluded.isEmpty { lines.append("Unticked: \(store.excluded.count.formatted())") }
        return lines
    }

    private var names: [String: String] {
        Dictionary(store.contacts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
    }

    /// The selection frozen now, still inside this segment; nil with a reason otherwise.
    private func freeze(row: Contact? = nil) -> ContactSelectionGrant? {
        guard let owner = env.session.workspaceOwner, owner == boundOwner else {
            notice = "The workspace changed, so nothing was opened."
            return nil
        }
        let target: ContactActionTarget
        if let row {
            target = ContactActionTarget(owner: owner, selection: ContactSelection(contacts: [row.id]), count: 1)
        } else {
            guard let current = store.actionTarget(owner: owner) else {
                notice = "Tick at least one member first."
                return nil
            }
            target = current
        }
        if target.allMatching, target.selection.filters?.segmentIDs?.contains(segmentID) != true {
            notice = "This selection no longer names \(segmentName). Select again."
            return nil
        }
        if let problem = target.limitProblem {
            notice = problem
            return nil
        }
        return ContactSelectionGrant(contacts: target, session: env.session, names: names, criteria: criteriaLines)
    }

    private func openChange(_ mode: SegmentMemberChange.Mode, row: Contact? = nil) {
        guard manage else {
            notice = "Your role or the workspace no longer allows changing segments."
            return
        }
        guard let grant = freeze(row: row) else { return }
        change = SegmentMemberChange(grant: grant, segmentID: segmentID, segmentName: segmentName, mode: mode)
    }

    private func openShared(_ choice: ContactSelectionMenu.Action) {
        guard let grant = freeze() else { return }
        if let refusal = ContactSelectionActionSheet.refusal(choice, count: grant.count) {
            notice = refusal
            return
        }
        var item = ContactSelectionSheetItem(action: choice, grant: grant)
        if case let .apollo(connectionID, _) = choice {
            // Only a connection listed for this workspace and still usable; the run sheet rechecks access and charges.
            guard connections.loaded, let connection = connections.apollo.first(where: { $0.id == connectionID }) else {
                notice = "That Apollo connection is no longer available here. Select again."
                return
            }
            item.connection = connection
        }
        selectionSheet = item
    }

    private func openExport(selected: Bool = false, row: Contact? = nil) {
        let current = store.showsCurrentSearch ? store.searchBody() : nil
        let pick: ContactExportPick
        if let row {
            pick = .ids([row.id])
        } else if selected {
            guard let target = store.actionTarget(owner: env.session.workspaceOwner) else {
                notice = "Tick at least one member first."
                return
            }
            let complete = current != nil && !store.hasMore && store.totalCount == store.contacts.count
            pick = ContactExportPick.from(target.selection, count: target.count, current: current,
                                          loaded: store.contacts.map(\.id), complete: complete)
        } else {
            pick = .none
        }
        let whole = segment["contact_count"] == nil ? nil : segment.int("contact_count")
        guard let grant = ContactExportGrant(session: env.session, context: .segment(segmentID, name: segmentName), pick: pick,
                                             names: names, filters: current, filteredCount: current == nil ? nil : store.totalCount,
                                             wholeCount: whole, criteria: criteriaLines) else {
            notice = "Your role can't export contacts in this workspace."
            return
        }
        exportGrant = grant
    }

    /// Refreshes after a sheet, in the workspace it acted in; an accepted change ends the selection.
    private func finished(_ accepted: Bool, owner: WorkspaceOwner) async {
        guard env.session.workspaceOwner == owner else { return }
        if accepted, store.selectionMode { store.exitSelection() }
        await store.load(env.api)
    }

    private func reload() {
        guard !moved else { return }
        Task { await store.load(env.api) }
    }

    private func closeSheets() {
        exportGrant = nil
        selectionSheet = nil
        change = nil
        addingContacts = false
        if store.selectionMode { store.exitSelection() }
    }
}

// MARK: - Membership change

/// A reviewed change of manual membership over a frozen selection, pinned to one segment.
struct SegmentMemberChange: Identifiable {
    enum Mode: String { case exclude, auto }

    let grant: ContactSelectionGrant
    let segmentID: String
    let segmentName: String
    let mode: Mode
    var id: UUID { grant.id }

    /// Why it can't be sent as frozen, or nil.
    @MainActor func problem(_ session: SessionStore) -> String? {
        if let problem = grant.problem(session) { return problem }
        if grant.allMatching, grant.target.selection.filters?.segmentIDs?.contains(segmentID) != true {
            return "This selection no longer names \(segmentName), so nothing was sent."
        }
        guard ContactSelectionAccess(session: session).manage else {
            return "Your role or the workspace no longer allows changing segments."
        }
        return nil
    }
}

private struct SegmentModeExtra: Encodable { let mode: String }

/// POST /segments/:id/members with mode exclude or auto, sent once per confirmation with an Idempotency-Key.
struct SegmentMemberChangeSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let change: SegmentMemberChange
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var confirm = false
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    @State private var done: String?

    private var grant: ContactSelectionGrant { change.grant }
    private var removing: Bool { change.mode == .exclude }
    private var title: String { removing ? "Remove from segment" : "Follow segment rules" }

    var body: some View {
        NavigationStack {
            Form {
                if let done {
                    Section { Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive) }
                }
                ContactSelectionSummary(grant: grant)
                Section {
                    LabeledContent("Segment", value: change.segmentName)
                }
                Section("What changes") {
                    if removing {
                        Label("They are excluded from \(change.segmentName) whatever its rules say, until someone sets them back to follow the rules.", systemImage: "person.badge.minus")
                        Label("A campaign linked to this segment stops enrolling them from it. Leads it already has stay in that campaign; remove them there to stop their emails.", systemImage: "link")
                    } else {
                        Label("Any manual include or exclude in \(change.segmentName) is cleared, so the rules decide again.", systemImage: "arrow.uturn.backward")
                        Label("Anyone who no longer matches the rules leaves the segment; anyone who matches stays or returns. A linked campaign can enrol returning members within a couple of minutes.", systemImage: "link")
                    }
                    Label("The contacts stay in your workspace. Nothing is deleted.", systemImage: "info.circle")
                }
                .font(.subheadline)
                if let failure = send.failure {
                    Section {
                        Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                        ContactKeyedUncertainActions(send: send, busy: action.busy, what: "the segment's members", resend: run) { send.forget() }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(done == nil ? "Cancel" : "Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .task { await send.capture(env.api) }
        .confirmationDialog(removing ? "Remove \(grant.phrase) from \(change.segmentName)?" : "Let the rules decide for \(grant.phrase)?",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button(removing ? "Remove from segment" : "Follow the rules", role: removing ? .destructive : nil) { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removing ? "They stay in the workspace and in any campaign they already joined." : "Members who don't match the rules leave the segment.")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if done == nil {
            let problem = change.problem(env.session)
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(WTheme.inkSecondary).multilineTextAlignment(.center)
                }
                Button { confirm = true } label: {
                    Group {
                        if action.busy { ProgressView() } else { Text(title).font(.body.weight(.semibold)) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(problem != nil || action.busy || send.uncertain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func run() {
        guard !action.busy, done == nil else { return }
        if let problem = change.problem(env.session) { send.block(problem); return }
        let request = ContactSelectionRequest(selection: grant.target.selection, extra: SegmentModeExtra(mode: change.mode.rawValue))
        guard let post = send.prepare("segments/\(change.segmentID)/members", request, grant: grant) else { return }
        let attempt = send.begin(post)
        let session = env.session
        let frozen = change
        let lost = removing
            ? "Warmbly didn't answer, so they may already be excluded. Send the same request again to ask Warmbly for the first answer, or check the segment."
            : "Warmbly didn't answer, so the rules may already decide for them. Send the same request again to ask Warmbly for the first answer, or check the segment."
        action.run({
            if let problem = frozen.problem(session) { send.stopped(problem, attempt: attempt); return }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { await onFinished(false) }
                return
            }
            guard let text = ContactSegmentWriteOutcome.text(answer.record, mode: frozen.mode.rawValue, segment: frozen.segmentName,
                                                             chosen: frozen.grant.count, explicit: !frozen.grant.allMatching) else {
                send.unreadable(attempt)
                await onFinished(false)
                return
            }
            guard send.succeeded(attempt) else { return }
            done = text
            await onFinished(true)
        }, in: post.owner.orgID)
    }
}
