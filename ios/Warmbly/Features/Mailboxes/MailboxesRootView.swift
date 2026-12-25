import SwiftUI

/// Mailboxes browser, presented as a full-screen cover from Home or More
/// (like the CRM browsers): a slide-in drawer (ink header + warmup status
/// scopes with live counts + sliding fill + edge swipe), a search pill, a
/// ruled fleet stat strip that drives the same scope, multi-select with
/// bulk warmup and remove, cursor pagination, and realtime pulse reloads.
/// On a wide window the open mailbox sits beside the list, like Campaigns.
/// Owns its NavigationStack; dismissal goes through `onClose` (the
/// environment DismissAction is unreliable in this app's cover contexts).
struct MailboxesRootView: View {
    /// Which bulk tag sheet is open: add applies add_tags, remove remove_tags.
    private enum BulkTagMode: String, Identifiable {
        case add, remove
        var id: String { rawValue }
    }

    /// One bulk lifecycle or status run and the rows it was chosen for.
    private struct BulkRunRequest: Identifiable {
        let id = UUID()
        let kind: MailboxBulkKind
        let accounts: [EmailAccount]
    }

    /// One row's start or resume and the state the member saw when choosing it.
    struct PendingRowWarmup {
        let account: EmailAccount
        let verb: String
        let state: MailboxWarmupState
        /// Who tapped it; a switch or a sign-in as someone else sends nothing.
        let owner: WorkspaceOwner?
    }

    var onClose: () -> Void = {}
    /// Mailbox to open once the list loads (a deep link, or after switching into the client workspace that owns it).
    var initialMailboxID: String? = nil
    var initialTab: MailboxDetailTab = .overview

    @Environment(AppEnvironment.self) private var env
    @State private var store = MailboxesStore()
    /// The page's one Advisor read, shared by the summary line and the row flags.
    @State private var advisor = AdvisorSurfaceFindings()
    @State private var advisorRevision = 0
    /// Every row and bulk write: a fresh sign-in retries it, a workspace switch drops it.
    @State private var action = WorkspaceAction()
    @State private var showBulkEdit = false
    @State private var showBulkSignature = false
    @State private var showStartWarmup = false
    @State private var showBulkPhoto = false
    @State private var confirmBulkStop = false
    @State private var confirmBulkResume = false
    @State private var confirmBulkOff = false
    /// A lifecycle or status change over the captured rows, run in a sheet that shows each outcome.
    @State private var bulkRun: BulkRunRequest?
    @State private var pendingOff: EmailAccount?
    /// A row's start or resume, confirmed with what it authorizes before anything is sent.
    @State private var pendingWarmup: PendingRowWarmup?
    @State private var reconnecting: EmailAccount?
    /// Who `initialMailboxID` was opened for, so a search, a reload or a second task never opens it twice.
    @State private var openedInitialFor: WorkspaceOwner?
    @State private var openingInitial = false
    @State private var initialIssue: String?
    /// The ids a bulk sheet or confirmation was opened for; a reload underneath it changes nothing it acts on.
    @State private var bulkIDs: [String] = []
    /// The rows behind `bulkIDs` as they were when chosen, for sheets that show and act on them.
    @State private var bulkAccounts: [EmailAccount] = []
    /// A realtime change arrived during multi-select; it reloads when the selection ends.
    @State private var deferredPulse = false
    @State private var showAllowance = false
    @State private var detailTab: MailboxDetailTab = .overview
    @State private var showAddressCheck = false
    @State private var searchText = ""
    @State private var scope: MailboxScope = .all
    /// Sort choices for this screen, kept per member and workspace and never stored on the device.
    @State private var sortChoices: [String: MailboxSort] = [:]
    @State private var sidebarOpen = false
    @State private var path: [EmailAccount] = []
    /// What the detail column shows when the list and detail sit side by side.
    @State private var openAccount: EmailAccount?
    @State private var layout = SplitMetrics.stacked
    @State private var showConnect = false
    @State private var pendingRemove: EmailAccount?
    /// What the single removal's confirmation described; rechecked before it is sent.
    @State private var pendingRemoveKind: MailboxCloudDisconnect?
    @State private var confirmBulkRemove = false
    /// The reviewed bulk removal: exactly these mailboxes, with the Cloud handling the member saw.
    @State private var removalPlan: MailboxRemovalPlan?
    @State private var reviewingRemoval = false
    @State private var bulkTagMode: BulkTagMode?
    @State private var tagApplyPulse = 0
    /// The workspace tag registry, opened from the drawer.
    @State private var showManageTags = false
    @FocusState private var searchFocused: Bool
    @State private var tilesShown = false

    private static let sidebarWidth: CGFloat = 300

    /// Writes need manage-emails as an action; a restricted member never holds it in scope.
    private var canManage: Bool { env.session.canAct(.manageEmails) }
    /// Creating, renaming, recoloring, reordering and deleting tags: Manage mailboxes as an action, never in a restricted scope.
    private var canManageTags: Bool { GroupRegistry.canWrite("tags", session: env.session) }
    /// The tag ids the open workspace holds, or nil while they are unread.
    private var liveTagIDs: [String]? {
        env.session.workspaceGroupsLoaded ? (env.session.user?.tags ?? []).map(\.id) : nil
    }
    private var canViewAnalytics: Bool { env.session.can(.viewAnalytics) }
    /// Listing and opening mailboxes takes View campaigns on the server, beside Manage mailboxes for changes.
    private var canList: Bool { env.session.can(.viewCampaigns) }
    private var access: MailboxListAccess {
        MailboxListAccess(list: canList, analytics: canViewAnalytics, manage: env.session.can(.manageEmails))
    }
    private var org: String? { env.session.currentOrgID }
    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }
    private var connectedCount: Int { store.allCount }
    /// The loaded rows were read for a search or a tag, so their total is not the workspace's.
    private var listIsFiltered: Bool { store.listKey.map { !$0.query.isEmpty || $0.tagID != nil } ?? false }

    /// The spine bumps emailAccounts and analytics together for account
    /// events; one summed key avoids double reloads.
    private var reloadPulse: Int {
        env.realtime.pulse(for: .emailAccounts) &+ env.realtime.pulse(for: .analytics)
    }

    /// The loaded rows narrowed to the active scope, in the chosen order.
    private var visibleAccounts: [EmailAccount] {
        store.ordered(scope == .all ? store.accounts : store.accounts.filter { store.matches($0, scope) }, by: sort)
    }

    /// This member and workspace's key for the screen's sort choice.
    private var sortOwnerKey: String? {
        env.session.workspaceOwner.map { "\($0.userID)|\($0.orgID)" }
    }

    /// The active sort, dropped while the member may not read its column.
    private var sort: MailboxSort? {
        guard let key = sortOwnerKey, let chosen = sortChoices[key], chosen.key.allowed(access) else { return nil }
        return chosen
    }

    /// A status filter or a sort orders the matching fleet, so pages are read on their own up to the cap.
    private var readsWholeFleet: Bool { (scope != .all && !isSearching) || sort != nil }

    private func setSort(_ next: MailboxSort?) {
        guard let key = sortOwnerKey else { return }
        withAnimation(.snappy) { sortChoices[key] = next }
        syncDrain()
    }

    /// Starts or stops the background page reads to match the open filter and sort.
    private func syncDrain() {
        if readsWholeFleet {
            store.wantsWholeFleet = true
            store.startDrain(env.api)
        } else {
            store.stopDrain()
        }
    }

    var body: some View {
        withRemoval
    }

    private var shell: some View {
        ListDetailShell(
            path: $path,
            openItem: $openAccount,
            sidebarOpen: $sidebarOpen,
            layout: $layout,
            sidebarWidth: Self.sidebarWidth,
            // A square edge, as this drawer has always had.
            drawerRadius: 0,
            placeholder: DetailPlaceholder(
                title: "No mailbox open",
                message: "Pick a mailbox to see its health, warmup and setup here.",
                symbol: "envelope"
            )
        ) {
            mainPane
                // Own chrome, like the other drawer browsers: the drawer hero runs to
                // the top and the search pill row carries the close button.
                .toolbarVisibility(.hidden, for: .navigationBar)
                .navigationDestination(for: EmailAccount.self) { account in
                    MailboxDetailView(account: account, initialTab: isInitial(account) ? detailTab : .overview)
                }
        } drawer: { topInset, revealed in
            drawer(topInset: topInset, revealed: revealed)
        } detail: { account in
            MailboxDetailView(account: account, initialTab: isInitial(account) ? detailTab : .overview)
                .id(account.id)
        }
    }

    private var withLoadEffects: some View {
        shell
            // Centered under both columns: the list column is too narrow for every action.
            .overlay(alignment: .bottom) {
                if layout.showsDetail { selectionBar }
            }
            .task(id: searchText) { await runSearch() }
            .task(id: initialMailboxID) { await openInitialMailbox() }
            // Realtime bursts coalesce and wait out multi-select; a refresh keeps the pages already opened.
            .task(id: reloadPulse) {
                guard store.hasLoaded else { return }
                try? await Task.sleep(for: .milliseconds(600))
                if Task.isCancelled { return }
                if store.isSelecting {
                    deferredPulse = true
                } else {
                    await reload(.refresh)
                }
            }
    }

    private var withStateEffects: some View {
        withLoadEffects
            .onChange(of: store.isSelecting) { _, selecting in
                guard !selecting else { return }
                if deferredPulse {
                    deferredPulse = false
                    Task { await reload(.refresh) }
                } else {
                    // A status drain paused for the selection picks up where it stopped.
                    store.startDrain(env.api)
                }
            }
            // Granted or withdrawn permissions change what the list may read.
            .onChange(of: access) { _, _ in
                // A confirmation was given under the old access; it is asked again.
                clearPendingConsent()
                if !access.manage {
                    store.exitSelection()
                    closeBulkSheets()
                }
                if !access.analytics, scope.needsAnalytics { scope = .all }
                // A sort the role can no longer read stops reading pages for it.
                store.wantsWholeFleet = (scope != .all && !isSearching) || sort != nil
                Task { await reload() }
            }
            // A switch empties the list and any open mailbox before the new workspace's rows arrive.
            .onChange(of: env.session.workspaceOwner) { _, current in
                path = []
                openAccount = nil
                scope = .all
                searchText = ""
                pendingRemove = nil
                pendingRemoveKind = nil
                removalPlan = nil
                clearPendingConsent()
                reconnecting = nil
                bulkIDs = []
                showManageTags = false
                closeBulkSheets()
                initialIssue = nil
                store.reset(for: current)
                // The new workspace keeps its own sort for this screen, which orders its whole fleet.
                store.wantsWholeFleet = sort != nil
                Task {
                    await reload()
                    await openInitialMailbox()
                }
            }
            .onChange(of: scope) { _, _ in
                store.exitSelection()
                // Closing the filter stops the background page reads it started, unless a sort still needs them.
                syncDrain()
            }
            .workspaceAction(action)
    }

    private var withBulkSheets: some View {
        withStateEffects
            .sheet(isPresented: $showAddressCheck) { MailboxAddressCheckSheet() }
            .sheet(isPresented: $showAllowance) {
                MailboxAllowanceSheet(store: store)
            }
            .sheet(isPresented: $showBulkEdit) {
                MailboxBulkEditSheet(accounts: bulkAccounts) { remaining in
                    await finishBulk(remaining)
                } refresh: {
                    await reload(.refresh)
                    return store.currentRead
                }
            }
            .sheet(item: $bulkRun) { request in
                MailboxBulkActionSheet(kind: request.kind, accounts: request.accounts) { remaining in
                    await finishBulk(remaining)
                } refresh: {
                    await reload(.refresh)
                    return store.currentRead
                }
            }
            .sheet(isPresented: $showBulkSignature) {
                let ids = Set(bulkIDs)
                MailboxBulkSignatureSheet(mailboxes: store.accounts.filter { ids.contains($0.id) }) {
                    await reload()
                    store.exitSelection()
                }
            }
            .sheet(isPresented: $showStartWarmup) {
                MailboxWarmupStartSheet(accounts: bulkAccounts) { remaining in
                    await reload()
                    store.keepSelected(remaining)
                } refresh: {
                    await reload(.refresh)
                    return store.currentRead
                }
            }
            .sheet(isPresented: $showBulkPhoto) {
                MailboxBulkPhotoSheet(
                    accounts: bulkAccounts,
                    partnerManaged: Set(store.partnerRows.filter { $0.value.managed == true }.map(\.key))
                ) { remaining in
                    await reload()
                    store.keepSelected(remaining)
                }
            }
            .sheet(item: $reconnecting) { account in
                MailboxReconnectSheet(account: account) { updated in
                    // Only the reconnected mailbox's own row is shown; the reload settles anything else.
                    if MailboxIdentity(id: account.id, owner: store.owner)?.confirms(updated) == true { store.replace(updated) }
                    Task { await reload() }
                }
            }
    }

    private var withConfirmations: some View {
        withBulkSheets
            .confirmationDialog(
                "Stop warmup on \(bulkIDs.count) mailbox\(bulkIDs.count == 1 ? "" : "es")?",
                isPresented: $confirmBulkStop,
                titleVisibility: .visible
            ) {
                Button("Stop warmup", role: .destructive) { openBulkRun(.stop) }
            } message: {
                Text(MailboxWarmupCopy.stopConsent + " A mailbox Warmbly Cloud warms is stopped from Warmbly Cloud instead, so it's listed as refused.")
            }
            .confirmationDialog(
                "Resume warmup on \(bulkIDs.count) mailbox\(bulkIDs.count == 1 ? "" : "es")?",
                isPresented: $confirmBulkResume,
                titleVisibility: .visible
            ) {
                Button("Resume warmup") { openBulkRun(.resume) }
                Button("Cancel", role: .cancel) {}
            } message: {
                // Resuming a mailbox that is off starts it, which also turns on receiving.
                Text(MailboxWarmupCopy.startConsent(fromOff: bulkAccounts.contains { !store.warmup($0).isCloud && $0.isWarmupOff })
                    + " A mailbox Warmbly Cloud warms resumes in Warmbly Cloud.")
            }
            .confirmationDialog(
                pendingWarmup.map { "\($0.verb == "start" ? "Start" : "Resume") warmup on \($0.account.email)?" } ?? "",
                isPresented: Binding(get: { pendingWarmup != nil }, set: { if !$0 { pendingWarmup = nil } }),
                titleVisibility: .visible,
                presenting: pendingWarmup
            ) { pending in
                Button(pending.verb == "start" ? "Start warmup" : "Resume warmup") {
                    rowWarmup(pending.account, pending.verb, reviewed: pending.state, tapped: pending.owner)
                }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text(MailboxWarmupCopy.startConsent(fromOff: pending.state == .off))
            }
            .confirmationDialog(
                "Switch off \(bulkIDs.count) mailbox\(bulkIDs.count == 1 ? "" : "es")?",
                isPresented: $confirmBulkOff,
                titleVisibility: .visible
            ) {
                Button("Switch off", role: .destructive) { openBulkRun(.switchOff) }
            } message: {
                Text("Campaign sending, warmup and sync stop until they are switched back on. Nothing is deleted.")
            }
            .confirmationDialog(
                "Switch off \(pendingOff?.email ?? "this mailbox")?",
                isPresented: Binding(get: { pendingOff != nil }, set: { if !$0 { pendingOff = nil } }),
                titleVisibility: .visible,
                presenting: pendingOff
            ) { account in
                Button("Switch off", role: .destructive) {
                    rowStatus(account, on: false)
                }
            } message: { _ in
                Text("Campaign sending, warmup and sync stop until you switch it back on. Nothing is deleted.")
            }
            .alert("Warmbly", isPresented: Binding(
                get: { store.actionNotice != nil },
                set: { if !$0 { store.actionNotice = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.actionNotice ?? "")
            }
    }

    private var withConnectAndTags: some View {
        withConfirmations
            .sensoryFeedback(.selection, trigger: scope)
            .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
            .sensoryFeedback(.impact(weight: .medium), trigger: store.isSelecting)
            .sensoryFeedback(.impact(weight: .light), trigger: tagApplyPulse)
            #if DEBUG
            // Scripted runs open the connect flow (WARMBLY_DEBUG_CONNECT) to see it.
            .onAppear {
                if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_CONNECT"] != nil { showConnect = true }
            }
            #endif
            .fullScreenCover(isPresented: $showConnect) {
                MailboxConnectFlow(onClose: { showConnect = false }, onConnected: { account in
                    store.insert(account)
                }, onImported: {
                    Task { await reload() }
                })
            }
            .sheet(isPresented: $showManageTags, onDismiss: { Task { await env.session.refreshUser() } }) {
                // A sheet is its own presentation, so this stack is not nested in the browser's.
                NavigationStack {
                    WorkspaceGroups(title: "Mailbox tags", noun: "tag", key: "tags", editable: canManageTags)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showManageTags = false } }
                        }
                }
            }
            .onChange(of: canManageTags) { _, allowed in
                if !allowed { showManageTags = false }
            }
            // A deleted tag's filter clears once no selection rests on it, so the list never sits empty on it.
            .onChange(of: env.realtime.pulse(for: .me)) { Task { await env.session.refreshUser() } }
            .onChange(of: liveTagIDs) { _, _ in dropRemovedTagFilter() }
            .onChange(of: store.isSelecting) { _, _ in dropRemovedTagFilter() }
    }

    private var withRemoval: some View {
        withConnectAndTags
            .sheet(item: $bulkTagMode) { mode in
                MailboxTagPickerSheet(
                    title: mode == .add ? "Add tags" : "Remove tags",
                    confirmLabel: mode == .add ? "Add" : "Remove",
                    requiresSelection: true
                ) { tagIDs in
                    await applyBulkTags(mode, tagIDs: tagIDs)
                }
            }
            .confirmationDialog(
                "Remove \(pendingRemove?.email ?? "this mailbox")?",
                isPresented: Binding(
                    get: { pendingRemove != nil },
                    set: { if !$0 { pendingRemove = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingRemove
            ) { account in
                Button("Remove account", role: .destructive) {
                    guard let kind = pendingRemoveKind else { return }
                    action.run({
                        try await store.deleteAccount(env.api, id: account.id, reviewed: kind)
                        closeIfRemoved([account.id])
                    }, in: org)
                }
            } message: { account in
                Text(MailboxCloudLink.disconnectText(pendingRemoveKind ?? .local, email: account.email)
                     + (pendingRemoveKind == .local ? " Switch it off instead if you only want it to stop." : ""))
            }
            .confirmationDialog(
                "Remove \(removalPlan?.kinds.count ?? 0) mailbox\(removalPlan?.kinds.count == 1 ? "" : "es")?",
                isPresented: $confirmBulkRemove,
                titleVisibility: .visible,
                presenting: removalPlan
            ) { plan in
                if !plan.kinds.isEmpty {
                    Button("Remove \(plan.kinds.count)", role: .destructive) {
                        let ids = Set(plan.kinds.keys)
                        runBulk { _ in try await store.bulkRemove(env.api, reviewed: plan) } after: { closeIfRemoved(ids) }
                    }
                }
                Button("Cancel", role: .cancel) { removalPlan = nil }
            } message: { plan in
                Text(removalMessage(plan))
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { store.actionError != nil },
                    set: { if !$0 { store.actionError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.actionError ?? "")
            }
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            if store.isSelecting { selectionHeader } else { searchBar }
            initialIssueBanner
            if canList, !store.isSelecting {
                AdvisorSurfaceBar(store: advisor, surface: .emails, noun: "mailbox", nounPlural: "mailboxes") {
                    advisorRevision += 1
                }
            }
            listArea
        }
        .advisorSurfaceFindings(advisor, surface: .emails, revision: advisorRevision)
        .background(GroupedSurface.page)
        .overlay(alignment: .bottom) {
            if !layout.showsDetail { selectionBar }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    // Gmail's edge swipe: open the drawer from the left edge.
                    if !sidebarOpen, !store.isSelecting, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    @ViewBuilder
    private var selectionBar: some View {
        if store.isSelecting {
            MailboxSelectionBar(
                count: selectedVisibleIDs.count,
                busy: action.busy,
                onStart: { captureSelection(); showStartWarmup = !bulkIDs.isEmpty },
                onPause: { captureSelection(); openBulkRun(.pause) },
                onResume: { captureSelection(); confirmBulkResume = !bulkIDs.isEmpty },
                onStop: { captureSelection(); confirmBulkStop = true },
                onSwitchOn: { captureSelection(); openBulkRun(.switchOn) },
                onSwitchOff: { captureSelection(); confirmBulkOff = true },
                onEdit: { captureSelection(); showBulkEdit = true },
                onAddTags: { captureSelection(); bulkTagMode = .add },
                onRemoveTags: { captureSelection(); bulkTagMode = .remove },
                onRemove: { captureSelection(); reviewBulkRemove() },
                onClear: { store.exitSelection() },
                onSignature: { captureSelection(); showBulkSignature = true },
                onPhoto: photoCandidate ? { captureSelection(); showBulkPhoto = !bulkIDs.isEmpty } : nil
            )
            .frame(maxWidth: layout.showsDetail ? 480 : nil)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: Header

    private var searchBar: some View {
        GlassHeaderBar(
            title: "Mailboxes",
            // Without a server total the loaded rows are only a floor.
            subtitle: store.hasLoaded && !store.accessDenied
                ? Text("\(WFormat.compact(connectedCount))\(store.totalCount == nil && store.isPartial ? "+" : "") \(listIsFiltered ? "found" : "connected")")
                : nil,
            query: $searchText,
            searchPrompt: "Search by email",
            searchFocused: $searchFocused,
            menuLabel: "Open mailboxes menu",
            onMenu: openSidebar
        ) {
            if canManage {
                HeaderPrimaryButton(symbol: "plus", label: "Connect a mailbox") { showConnect = true }
            }
            CoverCloseButton(label: "Close mailboxes") { onClose() }
        }
    }

    // MARK: Selection header

    private var selectionHeader: some View {
        let visibleIDs = visibleAccounts.map(\.id)
        return HStack(spacing: 12) {
            Button("Done") { store.exitSelection() }
                .buttonStyle(InkButtonStyle(size: .small))
            Spacer()
            Text("\(selectedVisibleIDs.count) selected")
                .font(WFont.meta(12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
            Spacer()
            Button(store.allSelected(of: visibleIDs) ? "Clear" : "Select all") {
                store.selectAll(visibleIDs)
            }
            .buttonStyle(OutlineButtonStyle(size: .small))
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: Fleet stats

    /// Three tiles that filter the list, the same scope the drawer sets.
    private var statsHeader: some View {
        HStack(spacing: 10) {
            fleetTile("Connected", symbol: "envelope.fill", count: connectedCount, color: WTheme.accent, target: .all, index: 0)
            fleetTile("Warming", symbol: "flame.fill", count: store.warmingCount, color: Tone.orange.color, target: .warming, index: 1)
            fleetTile(
                "Issues",
                symbol: "exclamationmark.triangle.fill",
                count: store.issueCount,
                color: store.issueCount > 0 ? WTheme.negative : WTheme.positive,
                target: .issues,
                index: 2,
                enabled: canViewAnalytics
            )
        }
    }

    private func fleetTile(_ label: String, symbol: String, count: Int, color: Color, target: MailboxScope, index: Int, enabled: Bool = true) -> some View {
        let selected = scope == target
        // A count over the loaded rows is a floor until every page, and for Issues every health read, is in.
        let partial = store.countIsFloor(target)
        return Button {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { scope = selected ? .all : target }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                SettingsIcon(symbol: symbol, color: color, size: 30)
                    .symbolEffect(.bounce, value: selected)
                Spacer(minLength: 12)
                CountUpText(value: tilesShown ? Double(count) : 0, format: { "\(Int($0.rounded()))" + (partial ? "+" : "") })
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.ink)
                    .animation(.easeOut(duration: 0.9).delay(Double(index) * 0.08), value: tilesShown)
                    .animation(.snappy, value: count)
                Text(label)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
            .surfaceCard(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(color, lineWidth: selected && target != .all ? 2 : 0)
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .disabled(!enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(partial ? "\(label), at least \(count)" : "\(label), \(count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Scope caption

    @ViewBuilder
    private var scopeCaption: some View {
        let canSelect = canManage && store.hasLoaded && !store.isSelecting && !visibleAccounts.isEmpty
        if store.hasLoaded {
            HStack(spacing: 6) {
                if isSearching {
                    let count = store.totalCount ?? store.accounts.count
                    Text("\(count) \(count == 1 ? "result" : "results")")
                        .font(.system(size: 13.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkSecondary)
                        .contentTransition(.numericText())
                } else {
                    Text(scope.title)
                        .displayFont(22, weight: .semibold)
                        .foregroundStyle(WTheme.ink)
                        .contentTransition(.opacity)
                }
                Spacer()
                sortMenu
                if canSelect {
                    Button("Select") { store.enterSelection() }
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(WTheme.accent)
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)
            if let note = coverageNote {
                Text(note)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            if let note = sortNote {
                Text(note)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsStatusGap {
                statusGapNote
            }
            if showsCloudGap {
                cloudGapNote
            }
            if canManage, let allowance = store.allowance, allowance.allowance != nil, !isSearching {
                allowanceStrip(allowance)
            }
        }
    }

    /// Says what a filtered count covers while pages are still being read or the cap stopped them.
    private var coverageNote: String? {
        guard readsWholeFleet, store.isPartial else { return nil }
        let of = store.totalCount.map { " of \($0.formatted())" } ?? ""
        // A sort with no filter orders what has been read so far.
        if scope == .all || isSearching {
            let lead = "Sorted among the first \(store.accounts.count.formatted())\(of) mailboxes."
            if store.pageError != nil { return lead + " A later page didn't load." }
            if store.hitWholeFleetCap { return lead + " Continue checking at the end of the list to order the rest." }
            if store.isSelecting { return lead + " Reading the rest resumes when you finish selecting." }
            return "Reading every mailbox to sort them, \(store.accounts.count.formatted())\(of) so far."
        }
        if store.pageError != nil {
            return "Showing matches among the first \(store.accounts.count.formatted())\(of) mailboxes. A later page didn't load."
        }
        if store.hitWholeFleetCap {
            return "Showing matches among the first \(store.accounts.count.formatted())\(of) mailboxes. Continue checking at the end of the list, or search by address."
        }
        if store.isSelecting {
            return "Checked \(store.accounts.count.formatted())\(of) mailboxes. Checking resumes when you finish selecting."
        }
        return "Checking \(store.accounts.count.formatted())\(of) mailboxes so far."
    }

    /// Rows the active sort can't place, which sit at the end in the list's own order.
    private var sortNote: String? {
        guard let sort, sort.key != .mailbox else { return nil }
        let rows = visibleAccounts
        let missing = store.missingCount(rows, for: sort.key)
        guard missing > 0 else { return nil }
        let noun = missing == 1 ? "mailbox has" : "mailboxes have"
        return "\(missing.formatted()) \(noun) no current \(sort.key.noun), so \(missing == 1 ? "it sits" : "they sit") at the end."
    }

    /// Sort choices the member may read, as on the web table, with the list's own order to go back to.
    private var sortMenu: some View {
        let allowed = MailboxSortKey.allCases.filter { $0.allowed(access) }
        let keyBinding = Binding<MailboxSortKey?>(
            get: { sort?.key },
            set: { next in setSort(next.map { MailboxSort(key: $0, reverse: false) }) }
        )
        let reverseBinding = Binding<Bool>(
            get: { sort?.reverse ?? false },
            set: { reverse in if let current = sort { setSort(MailboxSort(key: current.key, reverse: reverse)) } }
        )
        return Menu {
            Picker("Sort by", selection: keyBinding) {
                Label("Default order", systemImage: "list.bullet").tag(MailboxSortKey?.none)
                ForEach(allowed) { key in
                    Label(key.title, systemImage: key.symbol).tag(MailboxSortKey?.some(key))
                }
            }
            .pickerStyle(.inline)
            if let sort {
                Picker("Direction", selection: reverseBinding) {
                    Label(sort.key.directions.first, systemImage: sort.key.ascendingFirst ? "arrow.up" : "arrow.down").tag(false)
                    Label(sort.key.directions.second, systemImage: sort.key.ascendingFirst ? "arrow.down" : "arrow.up").tag(true)
                }
                .pickerStyle(.inline)
                Button("Restore default order", systemImage: "arrow.uturn.backward") { setSort(nil) }
            }
            if allowed.count < MailboxSortKey.allCases.count {
                let hidden = MailboxSortKey.allCases.filter { !$0.allowed(access) }.map(\.title)
                Text("\(hidden.formatted(.list(type: .and))) \(hidden.count == 1 ? "needs" : "need") the View analytics permission.")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .medium))
                Text(sort?.key.title ?? "Sort")
                    .font(.system(size: 14.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(sort == nil ? WTheme.inkSecondary : WTheme.accent)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sort mailboxes")
        .accessibilityValue(sort?.summary ?? "Default order")
    }

    /// A health filter, a sort that reads analytics, or the Issues tile, with mailboxes whose health didn't load.
    private var showsStatusGap: Bool {
        let sortReadsHealth = sort.map { $0.key != .mailbox } ?? false
        return canViewAnalytics && store.statusGapCount > 0 && (scope.needsAnalytics || scope == .all || sortReadsHealth)
    }

    private var statusGapNote: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.warning)
            Text("Health didn't load for \(store.statusGapCount.formatted()) \(store.statusGapCount == 1 ? "mailbox" : "mailboxes"), so issue counts may be low and older readings are left out.")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Retry") { Task { await store.retryStatuses(env.api) } }
                .font(.system(size: 12.5, weight: .medium))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 4)
    }

    /// Mailboxes whose warmup owner or Cloud report isn't confirmed, so warmup filters can't place them.
    private var showsCloudGap: Bool {
        store.warmupUnconfirmedCount > 0 && (scope.isWarmup || scope == .all)
    }

    private var cloudGapText: String {
        let n = store.warmupUnconfirmedCount
        let noun = "\(n.formatted()) \(n == 1 ? "mailbox" : "mailboxes")"
        if store.cloudRead == nil || store.isCheckingCloud {
            return "Checking whether Warmbly Cloud warms \(noun)."
        }
        return "Warmup isn't confirmed for \(noun), so warmup counts may be low. Open one to see its Warmbly Cloud state."
            + (store.cloudIssue.map { " \($0)" } ?? "")
    }

    private var cloudGapNote: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: store.cloudRead == nil || store.isCheckingCloud ? "cloud" : "exclamationmark.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.warning)
            Text(cloudGapText)
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if store.cloudRead != nil, !store.isCheckingCloud {
                Button("Check again") { Task { await reload(.refresh) } }
                    .font(.system(size: 12.5, weight: .medium))
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 4)
    }

    /// A warmup filter with no match while some mailboxes' warmup isn't confirmed: not the same as "none".
    private var cloudGapEmpty: some View {
        VStack(spacing: 12) {
            EmptyStateView(title: "Warmup not confirmed", message: cloudGapText)
            if store.cloudRead != nil, !store.isCheckingCloud {
                Button("Check again") { Task { await reload(.refresh) } }
                    .buttonStyle(OutlineButtonStyle(size: .small))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Used of allowed, with the sheet that explains the number.
    private func allowanceStrip(_ allowance: MailboxAllowance) -> some View {
        Button {
            showAllowance = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: allowance.isFull ? "exclamationmark.circle" : "gauge.with.dots.needle.33percent")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(allowance.isFull ? WTheme.warning : WTheme.inkTertiary)
                Text(allowance.isFull
                     ? "Mailbox allowance reached: \((allowance.used ?? 0).formatted()) of \((allowance.allowance ?? 0).formatted())"
                     : "\((allowance.used ?? 0).formatted()) of \((allowance.allowance ?? 0).formatted()) mailboxes allowed")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Explains the mailbox allowance")
    }

    // MARK: List

    @ViewBuilder
    private var listArea: some View {
        if !canList || store.accessDenied {
            listDenied
        } else if !store.hasLoaded {
            ScrollView { AnalyticsLoadingCards().padding(16) }
        } else if let error = store.loadError, store.accounts.isEmpty {
            ErrorStateView(title: "Couldn't load mailboxes", message: error) {
                await reload()
            }
        } else if visibleAccounts.isEmpty, store.isPartial {
            scopeStillLoading
        } else if visibleAccounts.isEmpty, scope.needsAnalytics, canViewAnalytics, store.statusGapCount > 0 {
            statusGapEmpty
        } else if visibleAccounts.isEmpty, scope.isWarmup, store.warmupUnconfirmedCount > 0 {
            cloudGapEmpty
        } else if visibleAccounts.isEmpty {
            emptyState
        } else {
            List {
                Section {
                    VStack(spacing: 14) {
                        if !isSearching, !store.accounts.isEmpty {
                            statsHeader
                        }
                        scopeCaption
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(visibleAccounts) { account in
                        row(account)
                    }
                }
                listFooter
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(14)
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(GroupedSurface.page)
            .scrollDismissesKeyboard(.immediately)
            .defaultScrollAnchor(SettingsDebug.anchor)
            .onAppear { tilesShown = true }
            .refreshable { await pulled() }
        }
    }

    /// Pull to refresh: the list and the page's Advisor read, once each.
    private func pulled() async {
        advisorRevision += 1
        await reload()
    }

    @ViewBuilder
    private func row(_ account: EmailAccount) -> some View {
        Group {
            if store.isSelecting {
                Button {
                    store.toggleSelected(account.id)
                } label: {
                    MailboxRowView(
                        account: account,
                        status: store.currentStatus(account.id),
                        selecting: true,
                        selected: store.isSelected(account.id),
                        warmup: store.warmup(account),
                        advisor: advisor,
                        metric: rowMetric(account)
                    )
                }
                .buttonStyle(.plain)
            } else if layout.showsDetail {
                Button {
                    openAccount = account
                } label: {
                    MailboxRowView(account: account, status: store.currentStatus(account.id), warmup: store.warmup(account), advisor: advisor, metric: rowMetric(account))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOpen(account) ? .isSelected : [])
            } else {
                MailboxRowView(account: account, status: store.currentStatus(account.id), warmup: store.warmup(account), advisor: advisor, metric: rowMetric(account))
                    .background(NavigationLink(value: account) { EmptyView() }.opacity(0))
            }
        }
        .listRowBackground(Rectangle().fill(rowBackground(account)))
        .listRowSeparatorTint(WTheme.hairline)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 66 }
        .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                if !store.isSelecting, canManage { store.enterSelection(with: account.id) }
            }
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !store.isSelecting {
                swipeButtons(for: account)
            }
        }
    }

    /// The active sort's number for a row; the address, and a health score the ring already shows, need none.
    private func rowMetric(_ account: EmailAccount) -> MailboxSortMetricView? {
        guard let sort, sort.key != .mailbox else { return nil }
        let value = store.sortValue(account, sort.key, today: MailboxDailyUsage.utcToday())
        if sort.key == .health, !value.isMissing { return nil }
        return MailboxSortMetricView(key: sort.key, value: value)
    }

    private func rowBackground(_ account: EmailAccount) -> AnyShapeStyle {
        if store.isSelected(account.id) { return AnyShapeStyle(WTheme.fill) }
        return isOpen(account) ? AnyShapeStyle(WTheme.accentSoft) : AnyShapeStyle(GroupedSurface.card)
    }

    private func isOpen(_ account: EmailAccount) -> Bool {
        layout.showsDetail && openAccount?.id == account.id
    }

    /// Empties the detail column when the mailbox it shows was just removed.
    private func closeIfRemoved(_ ids: Set<String>) {
        guard let open = openAccount, ids.contains(open.id), !store.accounts.contains(where: { $0.id == open.id }) else { return }
        openAccount = nil
    }

    /// What follows the rows: a retry, the next page, a choice to keep checking, or the end.
    @ViewBuilder
    private var listFooter: some View {
        if let pageError = store.pageError, store.nextCursor != nil {
            pageRetryRow(pageError)
        } else if store.nextCursor != nil {
            if readsWholeFleet, store.hitWholeFleetCap {
                continueCheckingRow
            } else if store.isSelecting {
                // Rows stay put while selecting; the next page is one tap away.
                footerButton(readsWholeFleet ? "Checking resumes when you finish selecting" : "Load more mailboxes", enabled: !readsWholeFleet) {
                    Task { await store.loadMore(env.api, access: access) }
                }
            } else {
                HStack(spacing: 8) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text(!readsWholeFleet ? "Loading more…" : "Checking \(store.accounts.count.formatted()) of \(store.allCount.formatted())…")
                        .font(WFont.meta(11.5))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkSecondary)
                    Spacer()
                }
                .padding(.vertical, 6)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .task(id: footerKey) { await advance() }
            }
        } else {
            endMarker
        }
    }

    /// Changes with the cursor, the list and its first read, so a footer left waiting asks again.
    private var footerKey: String {
        "\(store.listEpoch)|\(store.nextCursor ?? "")|\(store.isLoading)"
    }

    /// Next step for the open scope: a page for All, the background check for a filter or sort; search pages only on demand.
    private func advance() async {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines) == (store.listKey?.query ?? "") else { return }
        if !readsWholeFleet {
            await store.loadMore(env.api, access: access)
        } else {
            store.wantsWholeFleet = true
            store.startDrain(env.api)
        }
    }

    private var continueCheckingRow: some View {
        VStack(spacing: 8) {
            Text("Checked \(store.accounts.count.formatted()) of \(store.allCount.formatted()) mailboxes.")
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkSecondary)
            Button("Continue checking") { store.continueChecking(env.api) }
                .buttonStyle(OutlineButtonStyle(size: .small))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.bottom, 80)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func footerButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(OutlineButtonStyle(size: .small))
            .disabled(!enabled)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.bottom, 80)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// End-of-list marker: the exact total for the current scope or search, or what it could not cover.
    private var endMarker: some View {
        let count = scope == .all ? connectedCount : visibleAccounts.count
        let gap = scope.needsAnalytics && canViewAnalytics ? store.statusGapCount : 0
        let label = gap > 0
            ? "\(count) shown, health missing for \(gap.formatted())"
            : "\(count) mailbox\(count == 1 ? "" : "es")"
        return HStack {
            Spacer()
            Text(label)
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkTertiary)
            Spacer()
        }
        .padding(.top, 4)
        .padding(.bottom, 90)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            EmptyStateView(
                title: "No matches",
                message: "No mailbox matches \"\(searchText)\"."
            )
        } else {
            switch scope {
            case .warming:
                EmptyStateView(
                    title: "Nothing warming",
                    message: "Start warmup on a mailbox and it shows up here."
                )
            case .paused:
                EmptyStateView(
                    title: "Nothing paused",
                    message: "Mailboxes with warmup on hold show up here."
                )
            case .issues:
                EmptyStateView(
                    title: "No issues",
                    message: "Every mailbox with health data looks fine right now."
                )
            case .off:
                EmptyStateView(
                    title: "Everything is warming",
                    message: "Mailboxes that never started warmup show up here."
                )
            case .reconnect:
                EmptyStateView(
                    title: "Every sign-in works",
                    message: "Mailboxes whose provider refused their sign-in show up here."
                )
            case .sendingPaused:
                EmptyStateView(
                    title: "Nothing paused",
                    message: "Mailboxes held from campaigns or paused by their provider show up here."
                )
            case .switchedOff:
                EmptyStateView(
                    title: "Everything is on",
                    message: "Mailboxes you switched off show up here."
                )
            case .all:
                connectEmptyState
            }
        }
    }

    private var connectEmptyState: some View {
        VStack(spacing: 0) {
            Image(systemName: "envelope.open")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(WTheme.inkSecondary)
                .frame(width: 46, height: 46)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                .padding(.bottom, 16)
            TwoToneTitle(lead: "No mailboxes yet.", title: "Connect one.", size: 22)
                .multilineTextAlignment(.center)
            Text("Connect your first mailbox to start warming up and sending campaigns.")
                .font(.system(size: 14))
                .foregroundStyle(WTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 270)
                .padding(.top, 8)
            if canManage {
                Button {
                    showConnect = true
                } label: {
                    Label("Add mailbox", systemImage: "plus")
                }
                .buttonStyle(InkButtonStyle(size: .regular))
                .padding(.top, 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 48)
    }

    @ViewBuilder
    private func swipeButtons(for account: EmailAccount) -> some View {
        if canManage {
            if !store.isLocked(account) {
                Button {
                    reviewRemove(account)
                } label: {
                    Label(reviewingRemoval ? "Checking…" : "Remove", systemImage: "trash")
                }
                .disabled(reviewingRemoval)
                .tint(WTheme.negative)
            }

            switch store.warmup(account) {
            case .local(.active):
                Button {
                    rowWarmup(account, "pause", reviewed: .active, tapped: env.session.workspaceOwner)
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .tint(WTheme.warning)
            // A switched-off mailbox is switched on first; nothing it warms flows until then.
            case .local where account.isSwitchedOff:
                EmptyView()
            case .local(.paused), .local(.receiveOnly):
                Button {
                    pendingWarmup = PendingRowWarmup(account: account, verb: "resume", state: account.warmupState, owner: env.session.workspaceOwner)
                } label: {
                    Label("Resume", systemImage: "flame.fill")
                }
                .tint(Tone.orange.color)
            case .local(.off):
                Button {
                    pendingWarmup = PendingRowWarmup(account: account, verb: "start", state: .off, owner: env.session.workspaceOwner)
                } label: {
                    Label("Warm up", systemImage: "flame.fill")
                }
                .tint(Tone.orange.color)
            // Cloud's warmup, or one not confirmed yet, is changed from the mailbox, where its report is read back.
            case .cloud, .checking, .unknown:
                Button {
                    open(account)
                } label: {
                    Label("Warmup", systemImage: "cloud")
                }
                .tint(WTheme.accent)
            }

            if needsReconnect(account) {
                Button {
                    reconnecting = account
                } label: {
                    Label("Reconnect", systemImage: "key")
                }
                .tint(WTheme.accent)
            } else if account.status == "inactive" {
                Button {
                    rowStatus(account, on: true)
                } label: {
                    Label("Switch on", systemImage: "power")
                }
                .tint(WTheme.positive)
            } else if account.status == "active" {
                Button {
                    pendingOff = account
                } label: {
                    Label("Switch off", systemImage: "power")
                }
                .tint(WTheme.inkTertiary)
            }
        }
    }

    /// Reconnect is offered only where it can succeed: not for a domain grant, a live purchase or a partner's mailbox.
    private func needsReconnect(_ account: EmailAccount) -> Bool {
        guard !account.isDelegated, !store.isLocked(account) else { return false }
        return account.status == "revoked" || store.currentStatus(account.id)?.credentialError != nil
    }

    /// Opens a mailbox from a swipe, beside the list or pushed, as a tap on its row does.
    private func open(_ account: EmailAccount) {
        if layout.showsDetail {
            openAccount = account
        } else {
            path = [account]
        }
    }

    private func rowWarmup(_ account: EmailAccount, _ verb: String, reviewed: MailboxWarmupState, tapped: WorkspaceOwner?) {
        let id = account.id
        action.run({ try await store.warmupAction(env.api, id: id, action: verb, reviewed: reviewed, tapped: tapped) }, in: org)
    }

    /// Switches the tapped row for whoever tapped it, also when rerun after a fresh sign-in.
    private func rowStatus(_ account: EmailAccount, on: Bool) {
        let id = account.id
        let tapped = env.session.workspaceOwner
        action.run({ try await store.setStatus(env.api, id: id, on: on, tapped: tapped) }, in: org)
    }

    /// Drops every single-row and bulk lifecycle or status confirmation still on screen.
    private func clearPendingConsent() {
        pendingWarmup = nil
        pendingOff = nil
        confirmBulkStop = false
        confirmBulkResume = false
        confirmBulkOff = false
    }

    /// The selected rows the list shows now; a row hidden by a filter or a reload is never acted on.
    private var selectedVisibleIDs: [String] {
        visibleAccounts.map(\.id).filter { store.isSelected($0) }
    }

    /// Every selected row was bought here and is not a partner's, so the photo sheet can confirm the rest.
    private var photoCandidate: Bool {
        let ids = Set(selectedVisibleIDs)
        guard !ids.isEmpty, StoreAccess(env.session).manage else { return false }
        return store.accounts.filter { ids.contains($0.id) }.allSatisfy {
            $0.isLivePurchase && store.partnerRows[$0.id]?.managed != true
        }
    }

    private func captureSelection() {
        bulkIDs = selectedVisibleIDs.sorted()
        let ids = Set(bulkIDs)
        bulkAccounts = store.accounts.filter { ids.contains($0.id) }
    }

    /// Reads each selected mailbox's Cloud handling, then asks with what removing them does.
    private func reviewBulkRemove() {
        let ids = bulkIDs
        guard !ids.isEmpty, !reviewingRemoval, let owner = env.session.workspaceOwner else { return }
        reviewingRemoval = true
        Task {
            defer { reviewingRemoval = false }
            let plan = await WorkspaceContext.$owner.withValue(owner) { await store.removalPlan(env.api, ids: ids) }
            guard owner == env.session.workspaceOwner, ids == bulkIDs else { return }
            removalPlan = plan
            confirmBulkRemove = true
        }
    }

    /// Reads one mailbox's Cloud handling before its removal is confirmed.
    private func reviewRemove(_ account: EmailAccount) {
        guard !reviewingRemoval, let owner = env.session.workspaceOwner else { return }
        reviewingRemoval = true
        Task {
            defer { reviewingRemoval = false }
            let plan = await WorkspaceContext.$owner.withValue(owner) { await store.removalPlan(env.api, ids: [account.id]) }
            guard owner == env.session.workspaceOwner else { return }
            guard let kind = plan.kinds[account.id] else {
                store.actionError = plan.locked.isEmpty
                    ? "Warmbly couldn't confirm whether Warmbly Cloud handles \(account.email), so it wasn't removed.\(plan.reason.map { " \($0)" } ?? "") Try again."
                    : "\(account.email) is bought or partner-attached, so it's removed elsewhere."
                return
            }
            pendingRemoveKind = kind
            pendingRemove = account
        }
    }

    private func removalMessage(_ plan: MailboxRemovalPlan) -> String {
        var parts: [String] = []
        if plan.local > 0 {
            parts.append("\(plan.local) on this server only: their imported mail, warmup history, credentials and scheduled sends are deleted.")
        }
        if plan.cloudEnrolled > 0 {
            parts.append("\(plan.cloudEnrolled) warmed by Warmbly Cloud: each one's Cloud enrollment is released and Cloud's copy of its credential deleted first, then the same is deleted here.")
        }
        if plan.cloudSignIn > 0 {
            parts.append("\(plan.cloudSignIn) signed in through Warmbly Cloud: their Cloud warmup stops, and their mailbox, sign-in and history stay in your Cloud workspace. Their mail and history here are deleted.")
        }
        if plan.kinds.isEmpty { parts.append("Nothing can be removed from here.") } else { parts.append("This cannot be undone. If Cloud can't be reached, its mailboxes aren't removed.") }
        if !plan.locked.isEmpty {
            parts.append("\(plan.locked.count) bought or partner-attached \(plan.locked.count == 1 ? "mailbox stays" : "mailboxes stay"): those are cancelled or removed elsewhere.")
        }
        if !plan.unknown.isEmpty {
            parts.append("\(plan.unknown.count) \(plan.unknown.count == 1 ? "stays" : "stay") because Warmbly couldn't confirm whether Cloud handles \(plan.unknown.count == 1 ? "it" : "them").\(plan.reason.map { " \($0)" } ?? "")")
        }
        return parts.joined(separator: " ")
    }

    private func closeBulkSheets() {
        bulkAccounts = []
        showBulkEdit = false
        showBulkSignature = false
        showStartWarmup = false
        showBulkPhoto = false
        bulkTagMode = nil
        confirmBulkStop = false
        confirmBulkResume = false
        confirmBulkOff = false
        confirmBulkRemove = false
        removalPlan = nil
        bulkRun = nil
    }

    /// Opens the result sheet for one lifecycle or status change over the rows captured when it was chosen.
    private func openBulkRun(_ kind: MailboxBulkKind) {
        guard !bulkAccounts.isEmpty, canManage else { return }
        bulkRun = BulkRunRequest(kind: kind, accounts: bulkAccounts)
    }

    /// After a bulk sheet: reload, then keep selected only what it did not confirm.
    private func finishBulk(_ remaining: [String]) async {
        await reload()
        store.keepSelected(remaining)
    }

    /// Runs one bulk route over the rows captured when it was chosen, reloads and leaves select mode.
    private func runBulk(
        _ operation: @escaping @MainActor ([String]) async throws -> Void,
        after: @escaping @MainActor () -> Void = {}
    ) {
        let ids = bulkIDs
        guard !ids.isEmpty else { return }
        action.run({
            try await operation(ids)
            await reload()
            store.exitSelection()
            after()
        }, in: org)
    }

    /// Reloads for whoever is signed in now; a status filter or sort reads further pages once no search is being typed.
    private func reload(_ mode: MailboxesStore.LoadMode = .replace) async {
        store.wantsWholeFleet = readsWholeFleet
        await store.load(env.api, access: access, owner: env.session.workspaceOwner, mode: mode)
    }

    /// The mailbox the link named, compared as a UUID so letter case never matters.
    private func isInitial(_ account: EmailAccount) -> Bool {
        guard let id = initialMailboxID else { return false }
        return MailboxIdentity(id: id, organizationID: nil)?.confirms(account) == true
    }

    /// Opens `initialMailboxID` once per member and workspace, whichever task asks first.
    private func openInitialMailbox() async {
        guard let id = initialMailboxID, let owner = env.session.workspaceOwner else { return }
        guard openedInitialFor != owner, !openingInitial else { return }
        guard canList else {
            openedInitialFor = owner
            initialIssue = "Opening a mailbox needs the View campaigns permission in this workspace, beside Manage mailboxes."
            return
        }
        guard let identity = MailboxIdentity(id: id, owner: owner) else {
            openedInitialFor = owner
            initialIssue = "That link doesn't name a mailbox."
            return
        }
        openingInitial = true
        defer { openingInitial = false }
        let account: EmailAccount
        if let loaded = store.owner == owner ? store.accounts.first(where: identity.confirms) : nil {
            account = loaded
        } else {
            do {
                account = try await WorkspaceContext.$owner.withValue(owner) {
                    try await env.api.get("emails/\(id)")
                }
            } catch {
                guard owner == env.session.workspaceOwner, canList, !(error is CancellationError) else { return }
                let status = (error as? APIError)?.httpStatusForMailbox ?? 0
                switch status {
                case 404:
                    openedInitialFor = owner
                    initialIssue = "That mailbox isn't in this workspace. It may have been removed, or it belongs to another workspace."
                case 403:
                    openedInitialFor = owner
                    initialIssue = "Your role here can't open that mailbox."
                default:
                    initialIssue = "Couldn't open that mailbox. \(error.localizedDescription)"
                }
                return
            }
        }
        guard owner == env.session.workspaceOwner, canList else { return }
        // Another mailbox or workspace is never opened; the link stays retryable.
        guard identity.confirms(account) else {
            initialIssue = "The server answered with a different mailbox, so it wasn't opened. Try again."
            return
        }
        openedInitialFor = owner
        initialIssue = nil
        detailTab = initialTab
        if layout.showsDetail {
            openAccount = account
        } else {
            path = [account]
        }
    }

    // MARK: Denied and partial states

    /// Shown instead of an empty list when the member manages mailboxes but may not list them.
    private var listDenied: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ContentUnavailableView {
                    Label("Mailboxes aren't listed for your role", systemImage: "lock")
                } description: {
                    Text("Listing and opening connected mailboxes takes the View campaigns permission in this workspace. Ask an owner or admin to add it to your role.")
                }
                if canManage {
                    Text("You can still connect mailboxes and use the setup tools in the menu. A mailbox you connect is not listed here until your role can view campaigns.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .padding(.horizontal, 20)
                    HStack(spacing: 10) {
                        Button {
                            showConnect = true
                        } label: {
                            Label("Connect a mailbox", systemImage: "plus")
                        }
                        .buttonStyle(InkButtonStyle(size: .small))
                        if store.allowance != nil {
                            Button("Mailbox allowance") { showAllowance = true }
                                .buttonStyle(OutlineButtonStyle(size: .small))
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.vertical, 24)
        }
        .refreshable { await reload() }
    }

    /// Shown while later pages exist but nothing yet: reading, a failed page, or the check's ceiling, each with a way on.
    private var scopeStillLoading: some View {
        VStack(spacing: 12) {
            if let pageError = store.pageError {
                ErrorStateView(title: scope == .all ? "Couldn't load more mailboxes" : "Couldn't check every mailbox", message: pageError) {
                    await store.retryPage(env.api, access: access)
                }
            } else if scope != .all, store.hitWholeFleetCap {
                EmptyStateView(
                    title: "No match in the first \(store.accounts.count.formatted())",
                    message: "This filter checked \(store.accounts.count.formatted()) of \(store.allCount.formatted()) mailboxes. Continue checking, or search by address."
                )
                Button("Continue checking") { store.continueChecking(env.api) }
                    .buttonStyle(OutlineButtonStyle(size: .small))
            } else {
                ProgressView()
                Text("Checking \(store.accounts.count.formatted()) of \(store.allCount.formatted()) mailboxes")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: footerKey) { await advance() }
    }

    /// A health filter with no match, while some mailboxes' health didn't load: not the same as "none".
    private var statusGapEmpty: some View {
        VStack(spacing: 12) {
            EmptyStateView(
                title: "Health didn't load",
                message: "No match among mailboxes with health data, but health didn't load for \(store.statusGapCount.formatted()) \(store.statusGapCount == 1 ? "mailbox" : "mailboxes")."
                    + (store.statusError.map { " \($0)" } ?? "")
            )
            Button("Try again") { Task { await store.retryStatuses(env.api) } }
                .buttonStyle(OutlineButtonStyle(size: .small))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pageRetryRow(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text("Couldn't load more mailboxes. \(message)")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
                .multilineTextAlignment(.center)
            Button("Try again") {
                Task { await store.retryPage(env.api, access: access) }
            }
            .buttonStyle(OutlineButtonStyle(size: .small))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var initialIssueBanner: some View {
        if let initialIssue {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.warning)
                Text(initialIssue)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if openedInitialFor == nil {
                    Button("Retry") {
                        self.initialIssue = nil
                        Task { await openInitialMailbox() }
                    }
                    .font(.system(size: 13.5, weight: .medium))
                    .buttonStyle(.borderless)
                }
                Button {
                    self.initialIssue = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(12)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    // MARK: Drawer

    private func drawer(topInset: CGFloat, revealed: Bool) -> some View {
        MailboxesSidebar(
            store: store,
            selection: scope,
            topInset: topInset,
            revealed: revealed,
            tags: (env.session.user?.tags ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) },
            selectedTag: store.tagID,
            hidesAnalyticsScopes: !canViewAnalytics,
            onSelectTag: { tag in
                store.tagID = store.tagID == tag ? nil : tag
                Task {
                    await reload()
                    try? await Task.sleep(for: .milliseconds(280))
                    closeSidebar()
                }
            },
            onManageTags: canManageTags ? {
                closeSidebar()
                showManageTags = true
            } : nil,
            onCheckAddress: canList ? { openAddressCheck() } : nil,
            onAllowance: env.session.can(.manageEmails) ? {
                closeSidebar()
                showAllowance = true
            } : nil
        ) { newScope in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { scope = newScope }
            // Let the highlight capsule slide to the tapped row before closing.
            Task {
                try? await Task.sleep(for: .milliseconds(280))
                closeSidebar()
            }
        }
    }

    private func openAddressCheck() {
        closeSidebar()
        showAddressCheck = true
    }

    private func openSidebar() {
        guard !layout.pinsSidebar else { return }
        searchFocused = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarOpen = true }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            sidebarOpen = false
        }
    }

    // MARK: Bulk tags

    /// Clears a filter on a removed tag and reloads, waiting while rows are selected so a bulk action's set never widens.
    private func dropRemovedTagFilter() {
        guard let live = liveTagIDs, let tag = store.tagID, !live.contains(tag), !store.isSelecting else { return }
        store.tagID = nil
        Task { await reload() }
    }

    /// Adds or removes tags across the rows captured when the sheet opened, then reloads and leaves select mode.
    private func applyBulkTags(_ mode: BulkTagMode, tagIDs: [String]) async {
        let ids = bulkIDs
        guard !tagIDs.isEmpty, !ids.isEmpty, let owner = env.session.workspaceOwner, owner == store.owner else { return }
        guard tagIDs.count <= MailboxesStore.tagMax else {
            store.actionError = "Choose at most \(MailboxesStore.tagMax) tags at a time."
            return
        }
        do {
            try await WorkspaceContext.$owner.withValue(owner) {
                try await store.bulkTags(
                    env.api,
                    ids: ids,
                    add: mode == .add ? tagIDs : [],
                    remove: mode == .remove ? tagIDs : []
                )
            }
        } catch {
            if error is CancellationError || error is RequestScopeError { return }
            store.actionError = error.localizedDescription
            return
        }
        await reload()
        tagApplyPulse += 1
        store.exitSelection()
    }

    // MARK: Search + initial load

    private func runSearch() async {
        if store.hasLoaded {
            // Typing stops any background page reads at once; the list reloads when the text settles.
            store.stopDrain()
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
        }
        // Searching runs server-side across the whole fleet; drop any filter.
        if isSearching, scope != .all {
            withAnimation(.snappy) { scope = .all }
        }
        store.query = searchText
        // A sort orders every matching result, so its page reads resume with the new search.
        store.wantsWholeFleet = readsWholeFleet
        await reload()
        await openInitialMailbox()
    }
}

// MARK: - Row

struct MailboxRowView: View {
    let account: EmailAccount
    let status: AccountAnalytics?
    var selecting: Bool = false
    var selected: Bool = false
    /// Who warms it and what it's doing, from the list's shared Cloud read; nil reads this server's fields.
    var warmup: MailboxRowWarmup? = nil
    /// The list's Advisor read; when set, a mailbox with open findings carries a small flag.
    var advisor: AdvisorSurfaceFindings? = nil
    /// The active sort's number, shown at the trailing edge.
    var metric: MailboxSortMetricView? = nil

    private var health: MailboxHealth? { status?.health }

    /// The one state worth a chip, most urgent first.
    private var flag: (text: String, tone: Tone)? {
        if account.status == "revoked" || status?.credentialError != nil { return ("Reconnect", .rose) }
        if status?.sendPause != nil { return ("Sending paused", .amber) }
        if status?.sendLifecycle?.state == "reserve" { return ("Held", .amber) }
        if account.isSwitchedOff { return ("Off", .slate) }
        if account.isLivePurchase { return ("Bought", .sky) }
        return nil
    }

    var body: some View {
        HStack(spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21, weight: .light))
                    .foregroundStyle(selected ? WTheme.ink : WTheme.inkTertiary)
                    .transition(.scale.combined(with: .opacity))
            }
            MailboxAvatar(email: account.email, avatarURL: account.avatarURL, brand: account.brand, seed: account.id, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(account.email)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(account.providerLabel)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                    if let flag {
                        Text(flag.text)
                            .font(WFont.meta(10, weight: .medium))
                            .foregroundStyle(flag.tone.color)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .overlay(Capsule().strokeBorder(flag.tone.color.opacity(0.35), lineWidth: 1))
                    }
                }
                HStack(spacing: 8) {
                    if resolved == .local(.active), !account.isWarmupStoppedBySwitch, let ramp {
                        WarmupBar(progress: ramp)
                            .frame(width: 64, height: 4)
                    }
                    warmupCaption
                }
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .padding(.top, 1)
            }
            Spacer(minLength: 8)
            if let metric {
                metric
            }
            if let advisor {
                AdvisorRowFlag(store: advisor, surface: .emails, id: account.id)
            }
            if let health {
                HealthRing(score: health.score, tone: health.tone)
                    .modifier(PingEffect(active: health.hasIssue, color: health.tone.color))
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private var resolved: MailboxRowWarmup { warmup ?? .local(account.warmupState) }

    @ViewBuilder
    private var warmupCaption: some View {
        switch resolved {
        case .local(let state):
            localCaption(state)
        case .cloud(let activity):
            // Cloud's report never reads as a local zero: a missing count is simply not shown.
            Label("Cloud: \(activity.title)", systemImage: "cloud")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(activity.tone)
        case .checking:
            Text("Checking Warmbly Cloud…")
                .foregroundStyle(WTheme.inkTertiary)
        case .unknown:
            Text("Warmup not confirmed")
                .foregroundStyle(WTheme.warning)
        }
    }

    @ViewBuilder
    private func localCaption(_ state: MailboxWarmupState) -> some View {
        switch state {
        case _ where account.isWarmupStoppedBySwitch:
            Text("Warmup stopped: mailbox off")
                .foregroundStyle(WTheme.inkTertiary)
        case .active:
            Text(volumeText)
                .monospacedDigit()
                .foregroundStyle(Tone.orange.color)
        case .paused, .receiveOnly:
            Text(state.title)
                .foregroundStyle(WTheme.warning)
        case .off:
            if let usage = status?.dailyUsage, usage.isToday, let sent = usage.campaignSent {
                Text("\(sent) sent today")
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
    }

    private var volumeText: String {
        if let ws = status?.warmupStatus, let target = ws.targetVolume, target > 0 {
            return "Warming, \(target) a day"
        }
        return "Warming"
    }

    /// Today's warmup target toward its ceiling.
    private var ramp: Double? {
        guard let ws = status?.warmupStatus, let target = ws.targetVolume, let ceiling = ws.maxVolume, ceiling > 0 else { return nil }
        return min(1, Double(target) / Double(ceiling))
    }
}

// MARK: - Selection bar

/// Floating bottom-center ink bar shown while mailboxes are multi-selected:
/// count plus bulk warmup start/pause, tag add/remove, and remove. Every control
/// keeps a 44pt hit area; on a narrow window Start and Pause drop their titles.
struct MailboxSelectionBar: View {
    let count: Int
    var busy = false
    let onStart: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void
    let onSwitchOn: () -> Void
    let onSwitchOff: () -> Void
    let onEdit: () -> Void
    let onAddTags: () -> Void
    let onRemoveTags: () -> Void
    let onRemove: () -> Void
    let onClear: () -> Void
    var onSignature: (() -> Void)?
    /// Present only when every selected mailbox was bought here.
    var onPhoto: (() -> Void)?

    private var idle: Bool { count > 0 && !busy }
    private var noun: String { "\(count) mailbox\(count == 1 ? "" : "es")" }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(titled: true)
            bar(titled: false)
        }
        .padding(.horizontal, 16)
    }

    private func bar(titled: Bool) -> some View {
        HStack(spacing: 2) {
            Text("\(count)")
                .font(WFont.meta(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .frame(minWidth: 26, minHeight: 26)
                .background(WTheme.inkInverse, in: Circle())
                .contentTransition(.numericText())
                .padding(.trailing, 4)
                .accessibilityLabel("\(noun) selected")

            Spacer(minLength: 4)

            Button(action: onStart) {
                pill("Start", symbol: "flame.fill", titled: titled, filled: true)
            }
            .buttonStyle(TapScaleStyle())
            .disabled(!idle)
            .accessibilityLabel("Start warmup for \(noun)")
            .accessibilityHint("Review settings before anything starts")

            Button(action: onPause) {
                pill("Pause", symbol: "pause.fill", titled: titled, filled: false)
            }
            .buttonStyle(TapScaleStyle())
            .disabled(!idle)
            .accessibilityLabel("Pause warmup for \(noun)")

            // One compact entry for everything else; the bar is already full.
            Menu {
                Section("Warmup") {
                    Button(action: onResume) { Label("Resume warmup", systemImage: "play.fill") }
                    Button(role: .destructive, action: onStop) { Label("Stop warmup", systemImage: "stop.fill") }
                }
                Section("Mailbox") {
                    Button(action: onSwitchOn) { Label("Switch on", systemImage: "power") }
                    Button(action: onSwitchOff) { Label("Switch off", systemImage: "power.dotted") }
                    Button(action: onEdit) { Label("Edit settings", systemImage: "slider.horizontal.3") }
                    if let onSignature {
                        Button(action: onSignature) { Label("Set signature", systemImage: "signature") }
                    }
                    if let onPhoto {
                        Button(action: onPhoto) { Label("Set profile photo", systemImage: "camera") }
                    }
                }
                Section("Tags") {
                    Button(action: onAddTags) { Label("Add tags", systemImage: "tag") }
                    Button(action: onRemoveTags) { Label("Remove tags", systemImage: "tag.slash") }
                }
            } label: {
                icon("ellipsis.circle", color: WTheme.inkInverse)
            }
            .disabled(!idle)
            .accessibilityLabel("More actions for \(noun)")

            Button(role: .destructive, action: onRemove) {
                icon("trash", color: Color.dynamic(light: 0xFCA5A5, dark: 0xDC2626))
            }
            .buttonStyle(.plain)
            .disabled(!idle)
            .accessibilityLabel("Remove \(noun)")

            Button(action: onClear) {
                icon("xmark", color: WTheme.inkInverse.opacity(0.6), size: 12)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Clear selection")
        }
        .padding(.leading, 9)
        .padding(.trailing, 2)
        .padding(.vertical, 1)
        .background(WTheme.ink, in: Capsule())
        .shadow(color: Color.black.opacity(0.12), radius: 16, y: 6)
        .opacity(busy ? 0.85 : 1)
    }

    /// A 32pt capsule inside a 44pt hit area.
    private func pill(_ title: String, symbol: String, titled: Bool, filled: Bool) -> some View {
        Group {
            if titled {
                Label(title, systemImage: symbol).lineLimit(1).fixedSize()
            } else {
                Image(systemName: symbol)
            }
        }
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(filled ? WTheme.ink : WTheme.inkInverse)
        .padding(.horizontal, titled ? 12 : 10)
        .frame(height: 32)
        .background(filled ? WTheme.inkInverse : Color.clear, in: Capsule())
        .overlay(Capsule().strokeBorder(filled ? Color.clear : WTheme.inkInverse.opacity(0.28), lineWidth: 1))
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func icon(_ symbol: String, color: Color, size: CGFloat = 14) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}
