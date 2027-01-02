import SwiftUI

/// Unibox tab root, Gmail-style: a compact search-pill header with a hamburger
/// that slides in the navigation drawer (scopes, mailboxes, labels), a dense
/// conversation list, avatar multi-select with bulk actions, and read/unread +
/// snooze swipes. Backed by `GET /v1/unibox` + `GET /v1/unibox/overview`.
struct UniboxRootView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.shellLayout) private var shell
    @State private var store = UniboxStore()
    @State private var rail = UniboxRailStore()
    @State private var campaigns = UniboxCampaignDirectory()
    @State private var path: [UniboxRoute] = []
    @State private var sidebarOpen = false
    /// Selected conversations by thread key, so a new message in one does not drop it from the selection.
    @State private var selectedIDs: Set<String> = []
    /// The whole view was selected, rows not loaded included; it describes one exact list.
    @State private var wholeView: UniboxWholeView?
    /// All loaded rows were ticked, so the offer to take the rest stays while more pages load unticked.
    @State private var tickedAll = false
    /// Row whose labels are being edited from the context menu, with the scope it was read under.
    @State private var labelTarget: RowLabelTarget?
    /// The conversations a bulk label change was opened for.
    @State private var bulkLabelTarget: UniboxBulkLabelTarget?
    @State private var toast: String?
    @State private var toastPulse = 0
    @State private var composeItem: ComposeSheetItem?
    /// Instant send inside its undo window; replaces the sent toast.
    @State private var undoSend: ComposeUndoSend?
    @FocusState private var searchFocused: Bool
    /// What the detail column shows when the list and detail sit side by side.
    @State private var openRoute: UniboxRoute?
    @State private var layout = SplitMetrics.stacked
    /// Bumped when Reply is chosen for the thread already open in the detail column.
    @State private var replyRequest = 0
    /// The member, workspace, sign-in and server the list was read under.
    @State private var actionScope: UniboxActionScope?
    /// Filing that waits on a confirmation (Trash always, and any selection of more than one).
    @State private var fileRequest: FileRequest?
    /// A conversation picked for snoozing from a swipe.
    @State private var snoozeTarget: UniboxMessage?
    /// The last filing, while it can still be put back where it came from.
    @State private var filingUndo: FilingUndo?
    /// A bulk action that partly failed: what happened, and a retry of only what was not done.
    @State private var bulkReport: BulkReport?
    /// Bumped when a compose window closes, so an open Drafts list reads again in place.
    @State private var draftsReload = 0
    /// Social conversations, opened over the inbox so the list and any open thread stay put.
    @State private var showSocial = false

    private static let sidebarWidth: CGFloat = 320

    private struct FileRequest: Identifiable {
        let id = UUID()
        let keys: [String]
        let folder: UniboxFilingFolder
        /// Names conversations the list has not loaded.
        let whole: Bool
    }

    private struct FilingUndo: Equatable {
        let keys: [String]
        let from: UniboxFilingFolder
        let to: UniboxFilingFolder
        let scope: UniboxActionScope
        let stamp: Int
    }

    private struct RowLabelTarget: Identifiable {
        let threadKey: String
        let initial: [UniboxLabel]
        let scope: UniboxActionScope
        var id: String { threadKey }
    }

    private struct BulkReport: Identifiable {
        let id = UUID()
        let message: String
        let retry: (() async -> Void)?
    }

    private var inSelectionMode: Bool { !selectedIDs.isEmpty }
    /// The selected conversations in list order; only loaded rows, unless the whole view was asked for.
    private var selectedKeys: [String] {
        let loaded = store.messages.map(\.threadKey).filter(selectedIDs.contains)
        guard let wholeView else { return loaded }
        let known = Set(wholeView.ids)
        let added = loaded.filter { !known.contains($0) }
        // One added to a whole view stays selected after its row leaves the list.
        let unloaded = selectedIDs.subtracting(known).subtracting(added).sorted()
        return wholeView.ids.filter(selectedIDs.contains) + added + unloaded
    }
    private var sourceFolder: UniboxFilingFolder? { UniboxFilingFolder.source(of: store.scope) }
    private var canAct: Bool { env.session.canAct(.accessUnibox) }
    /// `POST /unibox/compose` needs unibox write access; a restricted member only answers held threads (server and web gate).
    private var canCompose: Bool { canAct && !env.session.restricted }
    /// Drafts can be opened and read by any unrestricted inbox member, even while writes are paused.
    private var canReadDrafts: Bool { !env.session.restricted && env.session.can(.accessUnibox) }

    var body: some View {
        withComposeSheets
    }

    private var listShell: some View {
        ListDetailShell(
            path: $path,
            openItem: $openRoute,
            sidebarOpen: $sidebarOpen,
            layout: $layout,
            sidebarWidth: Self.sidebarWidth,
            placeholder: DetailPlaceholder(
                title: "No conversation open",
                message: "Pick a conversation to read it here.",
                symbol: "tray"
            )
        ) {
            mainPane
                .toolbar(.hidden, for: .navigationBar)
                .tabBarHidden(sidebarOpen)
                .navigationDestination(for: UniboxRoute.self) { route in
                    destination(route)
                }
        } drawer: { topInset, revealed in
            sidebar(topInset: topInset, revealed: revealed)
        } detail: { route in
            destination(route)
                .environment(\.threadReplyRequest, replyRequest)
        }
    }

    private var withScopeLoad: some View {
        listShell
            .environment(\.uniboxThreadFiled, { key, folder in threadFiled(key, folder) })
            .environment(\.uniboxThreadSeen, { key, unread, scope in
                Task { await store.applyThreadSeen(key, unread: unread, scope: scope, api: env.api, badges: env.badges) }
            })
            .task(id: env.session.shellIdentity) {
                let scope = await UniboxActionScope.current(env)
                if scope != actionScope {
                    // Nothing chosen, shown or offered in the last workspace carries into this one.
                    actionScope = scope
                    clearSelection()
                    filingUndo = nil
                    fileRequest = nil
                    snoozeTarget = nil
                    bulkReport = nil
                    labelTarget = nil
                    bulkLabelTarget = nil
                    undoSend = nil
                    showSocial = false
                }
                store.bind(scope)
                // A send cancelled while another workspace was open reopens here, where it was written.
                if let scope, composeItem == nil, let draft = ComposeUndoSend.takeRecovery(for: scope) {
                    composeItem = ComposeSheetItem(id: UUID().uuidString, draft: draft)
                }
                store.includeSentStats = env.session.can(.viewAnalytics)
                store.readsComposeDrafts = canReadDrafts
                store.socialEligible = canReadDrafts
                store.readsSocialStatus = canReadDrafts && env.session.can(.manageEmails)
                if !canReadDrafts { showSocial = false }
                store.knownLabels = drawerLabels
                let readsCampaigns = env.session.can(.viewCampaigns)
                campaigns.bind(scope, readable: readsCampaigns)
                if !readsCampaigns {
                    store.campaignFilter = nil
                    if store.scope.decidesCampaign { store.scope = .inbox }
                }
                Task { await rail.load(env.api, scope: scope) }
                Task { await campaigns.load(env.api) }
                await store.load(env.api, badges: env.badges)
            }
    }

    private var withListEffects: some View {
        withScopeLoad
            .task(id: store.query) {
                guard store.hasLoaded else { return }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                withAnimation(.snappy) { clearSelection() }
                await store.load(env.api, badges: env.badges)
            }
            .onChange(of: store.scope) {
                withAnimation(.snappy) { clearSelection() }
                filingUndo = nil
                store.knownLabels = drawerLabels
                Task { await store.load(env.api, badges: env.badges) }
            }
            .onChange(of: store.campaignFilter) {
                withAnimation(.snappy) { clearSelection() }
                filingUndo = nil
                Task { await store.load(env.api, badges: env.badges) }
            }
            .onChange(of: store.listKey) {
                // A whole view was named for the last list; nothing may act on it now.
                if wholeView != nil || tickedAll { withAnimation(.snappy) { clearSelection() } }
            }
            .task(id: env.realtime.pulse(for: .campaigns)) {
                await campaigns.refreshAfterEvent(env.api)
            }
            .onChange(of: store.oldestFirst) {
                Task { await store.load(env.api, badges: env.badges) }
            }
            .onChange(of: env.realtime.pulse(for: .unibox)) {
                Task {
                    await store.load(env.api, badges: env.badges)
                    // A bulk label change works on the conversations it captured; the selection waits for it.
                    // A whole view reaches rows the list never loaded, so only filing takes one out of it.
                    guard bulkLabelTarget == nil, wholeView == nil else { return }
                    // A selected conversation that left the list cannot be acted on from here, and the member is told.
                    let present = Set(store.messages.map(\.threadKey))
                    let gone = selectedIDs.subtracting(present).count
                    selectedIDs.formIntersection(present)
                    if selectedIDs.isEmpty { clearSelection() }
                    if gone > 0 {
                        showToast(gone == 1 ? "A selected conversation left this view, so it's no longer selected."
                            : "\(gone) selected conversations left this view, so they're no longer selected.")
                    }
                }
            }
    }

    private var withPrompts: some View {
        withListEffects
            .alert("Couldn't finish", isPresented: Binding(
                get: { store.actionError != nil },
                set: { if !$0 { store.actionError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.actionError ?? "")
            }
            .alert("Partly done", isPresented: Binding(
                get: { bulkReport != nil },
                set: { if !$0 { bulkReport = nil } }
            ), presenting: bulkReport) { report in
                if let retry = report.retry {
                    Button("Retry the rest") { Task { await retry() } }
                }
                Button("OK", role: .cancel) {}
            } message: { report in
                Text(report.message)
            }
            .confirmationDialog(
                fileRequest.map { $0.folder.question($0.keys.count) } ?? "",
                isPresented: Binding(get: { fileRequest != nil }, set: { if !$0 { fileRequest = nil } }),
                titleVisibility: .visible,
                presenting: fileRequest
            ) { request in
                Button(request.folder.verb, role: request.folder == .trash ? .destructive : nil) {
                    Task { await file(request.keys, to: request.folder) }
                }
            } message: { request in
                Text((request.whole ? "This includes conversations that are not loaded in the list. " : "")
                    + UniboxFilingCopy.explain(request.folder, count: request.keys.count))
            }
            .confirmationDialog(
                "Snooze until…",
                isPresented: Binding(get: { snoozeTarget != nil }, set: { if !$0 { snoozeTarget = nil } }),
                titleVisibility: .visible,
                presenting: snoozeTarget
            ) { message in
                ForEach(Array(UniboxSnoozePreset.allCases.enumerated()), id: \.offset) { _, preset in
                    Button(preset.label) { Task { await snooze([message.threadKey], until: preset.date) } }
                }
            } message: { _ in
                Text("Snoozes are yours: the conversation comes back for you at that time, or sooner when a new reply arrives.")
            }
    }

    private var withFeedback: some View {
        withPrompts
            #if DEBUG
            // Scripted debug runs can open the drawer (WARMBLY_DEBUG_DRAWER=1).
            .onAppear {
                if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_DRAWER"] != nil { openSidebar() }
            }
            // WARMBLY_DEBUG_THREAD=1 opens the newest conversation once the list loads.
            .onChange(of: store.messages.first?.id) {
                guard path.isEmpty, openRoute == nil, ProcessInfo.processInfo.environment["WARMBLY_DEBUG_THREAD"] != nil,
                      let first = store.messages.first else { return }
                open(.thread(threadValue(first), reply: false))
            }
            #endif
            .sensoryFeedback(.impact(weight: .light), trigger: sidebarOpen)
            .sensoryFeedback(.selection, trigger: selectedIDs.count)
            .sensoryFeedback(.selection, trigger: store.scope)
            .sensoryFeedback(.success, trigger: toastPulse)
    }

    private var withLabelSheets: some View {
        withFeedback
            .sheet(item: $labelTarget) { target in
                UniboxLabelPicker(mode: .standalone(
                    threadKey: target.threadKey,
                    scope: target.scope,
                    initial: target.initial,
                    onConfirmed: { labels in
                        store.updateLocalLabels(threadKey: target.threadKey, labels: labels, scope: target.scope)
                    }
                ))
            }
            .sheet(item: $bulkLabelTarget) { target in
                UniboxLabelPicker(mode: .bulk(
                    target,
                    onConfirmed: { key, labels in
                        store.updateLocalLabels(threadKey: key, labels: labels, scope: target.scope)
                    },
                    onFinished: { run in bulkLabelsFinished(run) }
                ))
            }
    }

    private var withComposeSheets: some View {
        withLabelSheets
            .sheet(item: $composeItem, onDismiss: composeClosed) { item in
                ComposeView(draft: item.draft) { response, payload in
                    switch response.sendMode {
                    case "smart": showToast("Queued for smart send")
                    case "scheduled": showToast("Scheduled")
                    default:
                        // Instant sends get a short server-side undo window; ComposeView reports only sends in the workspace on screen.
                        if let taskID = response.taskID, let scheduledAt = response.scheduledAt, let actionScope,
                           actionScope.owner == env.session.workspaceOwner {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                undoSend = ComposeUndoSend(taskID: taskID, scheduledAt: scheduledAt, payload: payload, scope: actionScope)
                            }
                        } else {
                            showToast(response.auto == true ? "Sent from \(response.accountEmail ?? "best mailbox")" : "Sent")
                        }
                    }
                }
                // A conversation opened from the draft's history reports back to this list, in its own scope only.
                .environment(\.uniboxThreadFiled, { key, folder in
                    guard actionScope?.owner == env.session.workspaceOwner else { return }
                    threadFiled(key, folder)
                })
                .environment(\.uniboxThreadSeen, { key, unread, scope in
                    Task { await store.applyThreadSeen(key, unread: unread, scope: scope, api: env.api, badges: env.badges) }
                })
            }
            .sheet(isPresented: $showSocial, onDismiss: socialClosed) {
                NavigationStack {
                    SocialInbox()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showSocial = false }
                            }
                        }
                }
                .presentationSizing(.page)
            }
            .onChange(of: canReadDrafts) {
                // Access lost while it was open: nothing social stays on screen.
                if !canReadDrafts { showSocial = false }
            }
    }

    /// Back from a compose window: counts and drafts are read again; the list keeps its order and selection.
    private func composeClosed() {
        draftsReload += 1
        Task {
            await store.refreshOverview(env.api, badges: env.badges)
            await store.loadComposeDrafts(env.api)
        }
    }

    /// Back from social conversations: their unread count is read again without reloading the mail list.
    private func socialClosed() {
        Task {
            await store.refreshOverview(env.api, badges: env.badges)
            await store.loadSocialStatus(env.api, force: true)
        }
    }

    // MARK: Columns

    @ViewBuilder
    private func destination(_ route: UniboxRoute) -> some View {
        switch route {
        // Keyed by conversation and mailbox, so the detail column never reuses another thread's screen state.
        case let .thread(thread, reply): UniboxThreadView(thread: thread, openComposerOnAppear: reply).id(thread)
        case .scheduled: UniboxScheduledView()
        case .drafts:
            ComposeDraftsView(onOpen: { draft in
                composeItem = ComposeSheetItem(id: draft.id, draft: draft)
            }, reloadToken: draftsReload)
        }
    }

    /// Pushes on a narrow window, fills the detail column on a wide one.
    private func open(_ route: UniboxRoute) {
        if layout.showsDetail {
            // Already open beside the list: ask that thread for its composer instead of reopening it.
            if case let .thread(thread, reply) = route, case let .thread(current, _) = openRoute, current.key == thread.key {
                if reply { replyRequest += 1 }
                return
            }
            openRoute = route
        } else {
            path.append(route)
        }
    }

    private func isOpen(_ message: UniboxMessage) -> Bool {
        guard layout.showsDetail, case let .thread(thread, _) = openRoute else { return false }
        return thread.key == message.threadKey
    }

    // MARK: Main pane

    private var mainPane: some View {
        @Bindable var store = store
        return VStack(spacing: 0) {
            topBar
                .animation(.snappy, value: inSelectionMode)
            selectAllBar
            if searchFocused {
                operatorHints
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            scopeCaption
            list
        }
        .animation(.snappy, value: searchFocused)
        .background(WTheme.canvas)
        .tabBarAction("Compose email", symbol: "square.and.pencil", enabled: canCompose && !inSelectionMode) {
            composeItem = ComposeSheetItem(id: UUID().uuidString, draft: nil)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let progress = store.bulkProgress {
                    progressPill(progress)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let toast {
                    Text(toast)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WTheme.inkInverse)
                        .padding(.horizontal, 16)
                        .frame(height: 38)
                        .background(WTheme.ink, in: Capsule())
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let filingUndo {
                    filingUndoBar(filingUndo)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let undoSend {
                    UndoSendBanner(scheduledAt: undoSend.scheduledAt) {
                        await undoComposeSend(undoSend)
                    } onExpired: {
                        withAnimation(.snappy) { self.undoSend = nil }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 12)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    // Gmail's edge swipe: open the drawer from the left edge.
                    if !sidebarOpen, value.startLocation.x < 44, value.translation.width > 70 {
                        openSidebar()
                    }
                }
        )
    }

    // MARK: Top bar

    @ViewBuilder
    private var topBar: some View {
        if inSelectionMode {
            selectionBar
                .transition(.move(edge: .top).combined(with: .opacity))
        } else {
            searchBar
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var searchBar: some View {
        @Bindable var store = store
        return GlassHeaderBar(
            title: scopeTitle,
            subtitle: store.unreadCount > 0
                ? Text("\(Text(WFormat.compact(store.unreadCount)).foregroundStyle(WTheme.accent).fontWeight(.semibold)) unread")
                : Text("All caught up"),
            query: $store.query,
            searchPrompt: "Search \(store.scope.pickedCampaigns.isEmpty ? scopeTitle.lowercased() : scopeTitle)",
            searchFocused: $searchFocused,
            menuLabel: "Open inbox menu",
            onMenu: openSidebar
        ) {
            // The iPad sidebar has no round bar action, so Compose sits in the header like Mail's.
            if shell.bar == .sidebar, canCompose {
                HeaderPrimaryButton(symbol: "square.and.pencil", label: "Compose email") {
                    composeItem = ComposeSheetItem(id: UUID().uuidString, draft: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
        }
    }

    private var scopeTitle: String { store.scope.title(campaigns) }

    @ViewBuilder
    private var selectAllBar: some View {
        if inSelectionMode, wholeView != nil || (store.hasMore && (tickedAll || allLoadedSelected)) {
            UniboxSelectAllBar(
                store: store,
                count: selectedIDs.count,
                taken: wholeView,
                place: store.isNarrowed ? "matching your filters" : "in \(scopeTitle)",
                onSelectAll: { view in
                    guard !view.ids.isEmpty else { return }
                    withAnimation(.snappy) {
                        selectedIDs = Set(view.ids)
                        wholeView = view
                    }
                },
                onClear: { withAnimation(.snappy) { clearSelection() } }
            )
            .transition(.opacity)
        }
    }

    private var allLoadedSelected: Bool {
        !store.messages.isEmpty && store.messages.allSatisfy { selectedIDs.contains($0.threadKey) }
    }

    private func clearSelection() {
        selectedIDs.removeAll()
        wholeView = nil
        tickedAll = false
    }

    /// How far a change to more than one request's worth of conversations has got.
    private func progressPill(_ progress: UniboxBulkProgress) -> some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .tint(WTheme.inkInverse)
            Text(progress.text)
                .font(.system(size: 13.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkInverse)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 38)
        .background(WTheme.ink, in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private var selectionBar: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(.snappy) { clearSelection() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Exit selection")

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(selectedIDs.count.formatted())
                    .displayFont(22)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("selected")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
            }

            Spacer()

            let primary: UniboxFilingFolder = sourceFolder == .archive || sourceFolder == .trash ? .inbox : .archive
            barButton(primary.symbol, primary.verb) {
                requestFile(selectedKeys, to: primary)
            }
            .keyboardShortcut("a", modifiers: [.control, .command])

            if sourceFolder != .trash {
                barButton("trash", "Move selected to Trash") {
                    requestFile(selectedKeys, to: .trash)
                }
                .keyboardShortcut(.delete, modifiers: .command)
            }

            barButton("envelope.open", "Mark read") {
                Task { await bulkMarkSeen(true) }
            }
            .keyboardShortcut("u", modifiers: [.shift, .command])

            Menu {
                Button {
                    Task { await bulkMarkSeen(false) }
                } label: {
                    Label("Mark as unread", systemImage: "envelope.badge")
                }
                // Labels change one conversation at a time, so a whole view doesn't offer them.
                if wholeView == nil {
                    Button {
                        openBulkLabels()
                    } label: {
                        Label("Labels…", systemImage: "tag")
                    }
                }
                if store.scope == .snoozed {
                    Button {
                        Task { await unsnooze(selectedKeys) }
                    } label: {
                        Label("Unsnooze", systemImage: "bell")
                    }
                } else {
                    Menu {
                        ForEach(Array(UniboxSnoozePreset.allCases.enumerated()), id: \.offset) { _, preset in
                            Button(preset.label) { Task { await snooze(selectedKeys, until: preset.date) } }
                        }
                    } label: {
                        Label("Snooze", systemImage: "moon.zzz")
                    }
                }
                Section {
                    ForEach(UniboxFilingFolder.allCases.filter { $0 != primary && $0 != .trash && $0 != sourceFolder }, id: \.self) { folder in
                        Button {
                            requestFile(selectedKeys, to: folder)
                        } label: {
                            Label(folder.verb, systemImage: folder.symbol)
                        }
                    }
                }
                Section {
                    Button {
                        withAnimation(.snappy) { selectLoaded() }
                    } label: {
                        Label(store.hasMore ? "Select all loaded (\(store.messages.count))" : "Select all", systemImage: "checklist")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More actions")
        }
        .disabled(!canAct)
        .foregroundStyle(WTheme.ink)
        .padding(.horizontal, 12)
        .frame(height: 54)
        .background(WTheme.canvas)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func barButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Under the search field: how many results matched, and the order the list reads in.
    @ViewBuilder
    private var scopeCaption: some View {
        if store.hasLoaded, store.isSearching || store.oldestFirst || store.campaignFilter != nil || !store.messages.isEmpty {
            HStack(spacing: 8) {
                if store.isSearching {
                    Text("\(store.messages.count)\(store.hasMore ? "+" : "") \(store.messages.count == 1 ? "result" : "results")")
                        .font(.system(size: 13.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkSecondary)
                        .contentTransition(.numericText())
                        .layoutPriority(1)
                }
                campaignFilter
                Spacer(minLength: 0)
                Menu {
                    Picker("Order", selection: Bindable(store).oldestFirst) {
                        Text("Newest first").tag(false)
                        Text("Oldest first").tag(true)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(store.oldestFirst ? "Oldest first" : "Newest first")
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .layoutPriority(1)
                .accessibilityLabel("Sort order")
            }
            .padding(.horizontal, 20)
            .padding(.top, 2)
            .padding(.bottom, 2)
        }
    }

    @ViewBuilder
    private var campaignFilter: some View {
        if !store.scope.decidesCampaign, store.campaignFilter != nil || !campaigns.launched.isEmpty {
            UniboxCampaignFilter(
                campaigns: campaigns.launched,
                name: campaigns.name(of: store.campaignFilter),
                selection: Bindable(store).campaignFilter
            )
            // The full touch target without a taller strip.
            .padding(.vertical, -6)
        }
    }

    // MARK: Search operator hints

    /// Gmail-style operator shortcuts shown while the search field is focused.
    private var operatorHints: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                hintChip("from:")
                hintChip("with:")
                hintChip("subject:")
                hintChip("is:unread")
                hintChip("is:read")
                hintChip("is:snoozed")
                hintChip("is:awaiting")
                hintChip("is:uncategorized")
                ForEach(drawerLabels) { label in
                    if let title = label.title {
                        hintChip("label:\(title.lowercased().contains(" ") ? "\"\(title.lowercased())\"" : title.lowercased())")
                    }
                }
                hintChip("after:2026-01-01")
                hintChip("before:2026-12-31")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private func hintChip(_ token: String) -> some View {
        Button {
            var query = store.query
            if !query.isEmpty, !query.hasSuffix(" ") { query += " " }
            query += token
            store.query = query
        } label: {
            Text(token)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(WTheme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(TapScaleStyle())
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { SkeletonRows(rows: 10) }
        } else if let error = store.errorMessage, store.messages.isEmpty {
            ErrorStateView(title: "Couldn't load inbox", message: error) {
                await store.load(env.api, badges: env.badges)
            }
        } else if store.messages.isEmpty, store.hasMore || store.bulkProgress != nil {
            ScrollView { SkeletonRows(rows: 10) }
                .task(id: store.busyThreads.isEmpty) {
                    // Every loaded row was filed; read what is next once the change has gone through.
                    if store.busyThreads.isEmpty { await store.load(env.api, badges: env.badges) }
                }
        } else if store.messages.isEmpty {
            emptyState
        } else {
            List {
                ForEach(store.messages) { message in
                    row(message)
                }
                if store.hasMore, let error = store.loadMoreError {
                    VStack(spacing: 8) {
                        Text("Couldn't load more. \(error)")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .multilineTextAlignment(.center)
                        Button("Try again") { Task { await store.loadMore(env.api) } }
                            .buttonStyle(OutlineButtonStyle(size: .small))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                } else if store.hasMore {
                    HStack(spacing: 8) {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Text("Loading more…")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
                    .onAppear { Task { await store.loadMore(env.api) } }
                } else {
                    endMarker
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await store.load(env.api, badges: env.badges) }
        }
    }

    /// End-of-list marker: the total loaded, doubling as the result count.
    private var endMarker: some View {
        let count = store.messages.count
        let noun = store.isSearching ? "result" : "conversation"
        return HStack {
            Spacer()
            Text("\(count) \(noun)\(count == 1 ? "" : "s")")
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkTertiary)
            Spacer()
        }
        .padding(.top, 14)
        .padding(.bottom, 90)
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
    }

    @ViewBuilder
    private var emptyState: some View {
        let searching = !store.query.trimmingCharacters(in: .whitespaces).isEmpty
        if let notice = store.filterNotice, store.noticeIsCampaign {
            let filtered = store.campaignFilter != nil
            EmptyStateView(title: "Nothing to show", message: notice, symbol: "megaphone",
                           ctaTitle: filtered ? "Show all campaigns" : "Open the inbox") {
                if filtered { store.campaignFilter = nil } else { store.scope = .inbox }
            }
        } else if let notice = store.filterNotice {
            EmptyStateView(title: "Nothing to show", message: notice, symbol: "line.3.horizontal.decrease.circle",
                           ctaTitle: searching ? "Clear search" : "Open the inbox") {
                if searching { store.query = "" } else { store.scope = .inbox }
            }
        } else if searching {
            EmptyStateView(title: "No matches",
                           message: "Nothing in \(scopeTitle) matches. Search reads subjects, previews, bodies and people.",
                           symbol: "magnifyingglass",
                           ctaTitle: store.scope == .all ? "Clear search" : "Search all mail") {
                if store.scope == .all { store.query = "" } else { store.scope = .all }
            }
        } else if store.campaignFilter != nil {
            EmptyStateView(title: "No matches", message: "No conversation in \(scopeTitle) answers this campaign.",
                           symbol: "megaphone", ctaTitle: "Show all campaigns") {
                store.campaignFilter = nil
            }
        } else {
            switch store.scope {
            case .campaignSet:
                EmptyStateView(title: "No replies yet", message: "Replies to \(store.scope.pickedCampaigns.count == 1 ? "this campaign" : "these campaigns") land here in real time.",
                               symbol: "megaphone")
            case .outsideCampaigns:
                EmptyStateView(title: "All caught up", message: "Inbox mail that is not part of any campaign's conversations shows up here.")
            case .unread:
                EmptyStateView(title: "All caught up", message: "No unread conversations.")
            case .awaiting:
                EmptyStateView(title: "Nothing awaiting", message: "No threads are waiting on the other side.")
            case .snoozed:
                EmptyStateView(title: "No snoozed threads", message: "Snoozed conversations show up here.")
            default:
                EmptyStateView(title: "Inbox is empty", message: "Incoming replies land here in real time.")
            }
        }
    }

    // MARK: Row

    private func row(_ message: UniboxMessage) -> some View {
        let selected = selectedIDs.contains(message.threadKey)
        let busy = store.busyThreads.contains(message.threadKey)
        let primary: UniboxFilingFolder = sourceFolder == .archive || sourceFolder == .trash ? .inbox : .archive
        let viewers = env.realtime.presence.viewers(of: "thread:\(message.threadKey)", excluding: env.session.user?.id)
        return Button {
            if inSelectionMode {
                toggleSelection(message)
            } else {
                open(.thread(threadValue(message), reply: false))
            }
        } label: {
            rowLabel(message, selected: selected, viewers: viewers)
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? WTheme.fill : isOpen(message) ? WTheme.accentSoft : WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 18))
        .contextMenu {
            if canAct {
                Button {
                    open(.thread(threadValue(message), reply: true))
                } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
                Button {
                    Task { await setSeen([message.threadKey], seen: message.isUnread) }
                } label: {
                    Label(
                        message.isUnread ? "Mark as read" : "Mark as unread",
                        systemImage: message.isUnread ? "envelope.open" : "envelope.badge"
                    )
                }
                if store.scope == .snoozed {
                    Button {
                        Task { await unsnooze([message.threadKey]) }
                    } label: {
                        Label("Unsnooze", systemImage: "bell")
                    }
                } else {
                    Menu {
                        ForEach(Array(UniboxSnoozePreset.allCases.enumerated()), id: \.offset) { _, preset in
                            Button(preset.label) {
                                Task { await snooze([message.threadKey], until: preset.date) }
                            }
                        }
                    } label: {
                        Label("Snooze", systemImage: "moon.zzz")
                    }
                }
                Button {
                    if let actionScope {
                        labelTarget = RowLabelTarget(threadKey: message.threadKey, initial: message.labels ?? [], scope: actionScope)
                    }
                } label: {
                    Label("Labels…", systemImage: "tag")
                }
                Section {
                    ForEach(UniboxFilingFolder.allCases.filter { $0 != .trash && $0 != sourceFolder }, id: \.self) { folder in
                        Button {
                            requestFile([message.threadKey], to: folder)
                        } label: {
                            Label(folder.verb, systemImage: folder.symbol)
                        }
                    }
                    if sourceFolder != .trash {
                        Button(role: .destructive) {
                            requestFile([message.threadKey], to: .trash)
                        } label: {
                            Label(UniboxFilingFolder.trash.verb, systemImage: UniboxFilingFolder.trash.symbol)
                        }
                    }
                }
                Button {
                    toggleSelection(message)
                } label: {
                    Label("Select", systemImage: "checkmark.circle")
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if canAct, !busy {
                Button {
                    Task { await setSeen([message.threadKey], seen: message.isUnread) }
                } label: {
                    Label(
                        message.isUnread ? "Read" : "Unread",
                        systemImage: message.isUnread ? "envelope.open" : "envelope.badge"
                    )
                }
                .tint(WTheme.accent)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canAct, !busy {
                if sourceFolder != .trash {
                    Button {
                        requestFile([message.threadKey], to: .trash)
                    } label: {
                        Label("Trash", systemImage: "trash")
                    }
                    .tint(WTheme.negative)
                }
                Button {
                    requestFile([message.threadKey], to: primary)
                } label: {
                    Label(primary == .inbox ? "Inbox" : "Archive", systemImage: primary.symbol)
                }
                .tint(WTheme.accentDeep)
                if store.scope == .snoozed {
                    Button {
                        Task { await unsnooze([message.threadKey]) }
                    } label: {
                        Label("Unsnooze", systemImage: "bell")
                    }
                    .tint(WTheme.accent)
                } else {
                    Button {
                        snoozeTarget = message
                    } label: {
                        Label("Snooze", systemImage: "moon.zzz")
                    }
                    .tint(WTheme.warning)
                }
            }
        }
        .opacity(busy ? 0.55 : 1)
    }

    /// True when the thread's latest message went out from one of the org's
    /// own mailboxes: the row then names the counterparty and marks the
    /// snippet "You:", like Gmail's "Me".
    private func isFromMe(_ message: UniboxMessage) -> Bool {
        let sender = message.senderBare.lowercased()
        guard !sender.isEmpty else { return false }
        return store.mailboxes.contains { ($0.email ?? "").lowercased() == sender }
    }

    private func rowLabel(_ message: UniboxMessage, selected: Bool, viewers: [PresenceMember]) -> some View {
        let fromMe = isFromMe(message)
        let counterparty = message.toAddr?.first.map(UniboxAddress.display)
        let displayName = fromMe ? (counterparty ?? message.senderDisplay) : message.senderDisplay
        let avatarSeed = fromMe ? message.recipientBare : message.senderBare
        return HStack(alignment: .top, spacing: 12) {
            avatarZone(message, name: displayName, seed: avatarSeed, selected: selected, viewers: viewers)
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 15.5, weight: message.isUnread ? .semibold : .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    if let campaign = campaigns.name(of: message.campaignID) {
                        UniboxCampaignChip(name: campaign)
                    }
                    Spacer(minLength: 4)
                    Text(UniboxFormat.listTime(message.internalDate))
                        .layoutPriority(1)
                        .font(.system(size: 13, weight: message.isUnread ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(message.isUnread ? WTheme.ink : WTheme.inkTertiary)
                }
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.subject?.isEmpty == false ? (message.subject ?? "") : "(no subject)")
                            .font(.system(size: 14.5, weight: message.isUnread ? .medium : .regular))
                            .foregroundStyle(message.isUnread ? WTheme.ink : WTheme.inkSecondary)
                            .lineLimit(1)
                        if let snippet = message.snippet, !snippet.isEmpty {
                            HStack(alignment: .top, spacing: 4) {
                                if fromMe {
                                    Image(systemName: "arrowshape.turn.up.left.fill")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(WTheme.inkTertiary)
                                        .padding(.top, 4)
                                }
                                Text(fromMe ? "You: \(snippet)" : snippet)
                                    .font(.system(size: 14))
                                    .foregroundStyle(WTheme.inkTertiary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    if message.isUnread {
                        Circle()
                            .fill(WTheme.accent)
                            .frame(width: 7, height: 7)
                            .padding(.top, 6)
                    }
                }
                if let labels = message.labels, !labels.isEmpty {
                    labelRow(labels)
                }
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    /// Gmail behavior: tapping the avatar toggles selection; in selection mode
    /// the avatar flips to a checkmark disc. Multi-message threads carry a
    /// message-count bubble on the avatar so a pile reads as a conversation.
    private func avatarZone(
        _ message: UniboxMessage,
        name: String,
        seed: String,
        selected: Bool,
        viewers: [PresenceMember]
    ) -> some View {
        ZStack {
            if selected {
                Circle()
                    .fill(WTheme.ink)
                    .frame(width: 44, height: 44)
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WTheme.inkInverse)
            } else {
                WAvatar(name: name, seed: seed, size: 44)
                    .overlay(alignment: .topTrailing) {
                        if !viewers.isEmpty {
                            liveDot(replying: viewers.contains { $0.primary?.action == "replying" })
                                .offset(x: 1, y: -1)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let count = message.messageCount, count > 1 {
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.ink)
                                .padding(.horizontal, 4.5)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(WTheme.raised, in: Capsule())
                                .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                                .offset(x: 4, y: 3)
                        }
                    }
            }
        }
        .animation(.snappy(duration: 0.2), value: selected)
        .onTapGesture {
            if canAct { toggleSelection(message) }
        }
        .accessibilityLabel(selected ? "Deselect conversation" : "Select conversation")
        .accessibilityAddTraits(canAct ? .isButton : [])
    }

    private func liveDot(replying: Bool) -> some View {
        Circle()
            .fill(replying ? WTheme.warning : WTheme.positive)
            .frame(width: 10, height: 10)
            .overlay(Circle().strokeBorder(WTheme.canvas, lineWidth: 1.5))
            .modifier(PingEffect(active: true, color: replying ? WTheme.warning : WTheme.positive))
    }

    /// Quiet label chips: the category color stays a small dot; the chip
    /// itself is neutral so rows don't turn into a color salad.
    private func labelRow(_ labels: [UniboxLabel]) -> some View {
        HStack(spacing: 4) {
            ForEach(labels.prefix(3)) { label in
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(uniboxHex: label.color) ?? WTheme.accent)
                        .frame(width: 6, height: 6)
                    Text(label.title ?? "")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(WTheme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            }
            if labels.count > 3 {
                Text("+\(labels.count - 3)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.top, 2)
    }

    // MARK: Drawer

    /// Every session category, in position order, carrying the overview's
    /// unread counts — so labels show in the drawer even before they have mail.
    private var drawerLabels: [UniboxGroupCount] {
        let counted = Dictionary(store.categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let session = (env.session.user?.categories ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        guard !session.isEmpty else { return store.categories }
        return session.map { category in
            UniboxGroupCount(
                id: category.id,
                title: category.name,
                color: category.color,
                unread: counted[category.id]?.unread,
                total: counted[category.id]?.total
            )
        }
    }

    private func sidebar(topInset: CGFloat, revealed: Bool) -> some View {
        UniboxSidebar(
            store: store,
            rail: rail,
            campaigns: campaigns,
            labels: drawerLabels,
            selection: store.scope,
            topInset: topInset,
            revealed: revealed,
            canReadDrafts: canReadDrafts,
            // Marking a whole folder read changes it for everyone, so a restricted member only reads.
            canMarkRead: canAct && !env.session.restricted
        ) { scope in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.scope = scope }
            // Let the highlight capsule slide to the tapped row before closing.
            Task {
                try? await Task.sleep(for: .milliseconds(280))
                closeSidebar()
            }
        } onCombine: { scope in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { store.scope = scope }
        } onScheduled: {
            closeSidebar()
            open(.scheduled)
        } onDrafts: {
            closeSidebar()
            open(.drafts)
        } onSocial: {
            closeSidebar()
            showSocial = true
        }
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

    // MARK: Selection + actions

    private func toggleSelection(_ message: UniboxMessage) {
        let adding = !selectedIDs.contains(message.threadKey)
        guard !adding || selectedIDs.count < UniboxWholeView.max else {
            showToast("One selection holds up to \(UniboxWholeView.max.formatted()) conversations")
            return
        }
        withAnimation(.snappy) {
            if adding { selectedIDs.insert(message.threadKey) } else { selectedIDs.remove(message.threadKey) }
            if selectedIDs.isEmpty { clearSelection() }
        }
    }

    private func selectLoaded() {
        let loaded = store.messages.map(\.threadKey).filter { !selectedIDs.contains($0) }
        selectedIDs.formUnion(loaded.prefix(max(0, UniboxWholeView.max - selectedIDs.count)))
        tickedAll = true
    }

    /// Takes handled conversations out of the selection, and ends a whole-view one that is used up.
    private func deselect(_ keys: [String]) {
        selectedIDs.subtract(keys)
        if selectedIDs.isEmpty { clearSelection() }
    }

    /// A toast when everything went through, otherwise an alert offering to retry only what failed.
    private func report(_ result: UniboxBulkResult, action: String, retry: @escaping ([String]) async -> Void) {
        if result.failed {
            let remaining = result.remaining
            bulkReport = BulkReport(message: result.summary(action),
                                    retry: remaining.isEmpty ? nil : { await retry(remaining) })
        } else if result.done.count > 1 {
            showToast(result.summary(action))
        }
    }

    private func setSeen(_ keys: [String], seen: Bool) async {
        let result = await store.setSeen(env.api, threadKeys: keys, seen: seen, badges: env.badges)
        report(result, action: seen ? "Marked read" : "Marked unread") { await setSeen($0, seen: seen) }
    }

    /// Read state is per conversation: every message in each selected thread, not only its newest.
    private func bulkMarkSeen(_ seen: Bool) async {
        let keys = selectedKeys
        guard !keys.isEmpty else { return }
        withAnimation(.snappy) { clearSelection() }
        await setSeen(keys, seen: seen)
    }

    /// Trash asks first, and so does any change to more than one conversation; one archive or move goes at once.
    private func requestFile(_ keys: [String], to folder: UniboxFilingFolder) {
        guard canAct, !keys.isEmpty else { return }
        if folder == .trash || keys.count > 1 {
            fileRequest = FileRequest(keys: keys, folder: folder, whole: wholeView != nil && keys.count > 1)
        } else {
            Task { await file(keys, to: folder) }
        }
    }

    private func file(_ keys: [String], to folder: UniboxFilingFolder) async {
        let from = sourceFolder
        let next = nextRoute(afterRemoving: keys, filedTo: folder)
        withAnimation(.snappy) { deselect(keys) }
        let result = await store.file(env.api, threadKeys: keys, folder: folder, badges: env.badges)
        guard !result.done.isEmpty else {
            report(result, action: folder.done) { await file($0, to: folder) }
            return
        }
        leaveFiled(result.done, next: next, filedTo: folder)
        if result.failed {
            report(result, action: folder.done) { await file($0, to: folder) }
        } else {
            offerUndo(result.done, from: from, to: folder)
        }
    }

    /// A conversation filed from its own screen: drop it here, open the next one beside the list, offer Undo.
    private func threadFiled(_ key: String, _ folder: UniboxFilingFolder) {
        let next = nextRoute(afterRemoving: [key], filedTo: folder)
        if !folder.stillShown(in: store.scope) { store.removeLocal(threadKey: key) }
        deselect([key])
        leaveFiled([key], next: next, filedTo: folder)
        offerUndo([key], from: sourceFolder, to: folder)
        Task { await store.refreshOverview(env.api, badges: env.badges) }
    }

    /// On a wide window the conversation below the filed one opens, like Mail; on a phone the list stays.
    private func nextRoute(afterRemoving keys: [String], filedTo folder: UniboxFilingFolder) -> UniboxRoute? {
        guard layout.showsDetail, !folder.stillShown(in: store.scope),
              case let .thread(open, _) = openRoute, keys.contains(open.key),
              let index = store.messages.firstIndex(where: { $0.threadKey == open.key }) else { return nil }
        let leaving = Set(keys)
        let rest = store.messages.enumerated().filter { !leaving.contains($0.element.threadKey) }
        let after = rest.first { $0.offset > index } ?? rest.last { $0.offset < index }
        return after.map { .thread(threadValue($0.element), reply: false) }
    }

    private func leaveFiled(_ keys: [String], next: UniboxRoute?, filedTo folder: UniboxFilingFolder) {
        guard case let .thread(open, _) = openRoute, keys.contains(open.key), !folder.stillShown(in: store.scope) else { return }
        openRoute = next
    }

    /// Undo is offered only when the list names the folder the conversations came from.
    private func offerUndo(_ keys: [String], from: UniboxFilingFolder?, to folder: UniboxFilingFolder) {
        guard let from, from != folder, let actionScope else {
            showToast(keys.count == 1 ? folder.done : "\(folder.done): \(keys.count.formatted()) conversations")
            return
        }
        toastPulse += 1
        let undo = FilingUndo(keys: keys, from: from, to: folder, scope: actionScope, stamp: toastPulse)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { filingUndo = undo }
        Task {
            try? await Task.sleep(for: .seconds(6))
            if filingUndo == undo { withAnimation(.snappy) { filingUndo = nil } }
        }
    }

    private func filingUndoBar(_ undo: FilingUndo) -> some View {
        HStack(spacing: 12) {
            Text(undo.keys.count == 1 ? undo.to.done : "\(undo.to.done): \(undo.keys.count.formatted())")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.inkInverse)
            Button("Undo") {
                withAnimation(.snappy) { filingUndo = nil }
                Task { await undoFiling(undo) }
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(WTheme.accent)
            .frame(minHeight: 38)
            .keyboardShortcut("z", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 38)
        .background(WTheme.ink, in: Capsule())
    }

    /// Files the same conversations back where they were, in the workspace they were filed in.
    private func undoFiling(_ undo: FilingUndo) async {
        guard undo.scope == actionScope, await undo.scope.isCurrent(env) else {
            showToast("That change belongs to another workspace, so it wasn't undone.")
            return
        }
        let result = await store.file(env.api, threadKeys: undo.keys, folder: undo.from, badges: env.badges)
        if result.failed {
            report(result, action: "Undo") { await file($0, to: undo.from) }
        } else {
            showToast("Moved back to \(UniboxRail.folderTitle(undo.from.rawValue))")
        }
        await store.load(env.api, badges: env.badges)
    }

    /// Fixes the conversations, count and scope at opening; later selection changes don't move them.
    private func openBulkLabels() {
        let keys = selectedKeys
        guard canAct, let actionScope, !keys.isEmpty else { return }
        bulkLabelTarget = UniboxBulkLabelTarget(keys: keys, scope: actionScope)
    }

    /// Settled conversations leave the selection; ones not changed or not confirmed stay selected to retry.
    private func bulkLabelsFinished(_ run: UniboxBulkLabelRun) {
        guard run.target.scope == actionScope else { return }
        let settled = run.settled.filter { !run.unresolved.contains($0) }
        withAnimation(.snappy) { deselect(settled) }
        Task { await store.refreshOverview(env.api, badges: env.badges) }
        if run.unresolved.isEmpty, !settled.isEmpty {
            showToast("Labels updated on \(settled.count) conversation\(settled.count == 1 ? "" : "s")")
        } else if !run.unresolved.isEmpty {
            let n = run.unresolved.count
            showToast("\(n) conversation\(n == 1 ? " wasn't" : "s weren't") labeled and \(n == 1 ? "stays" : "stay") selected")
        }
    }

    /// Cancels the queued send and reopens the composer prefilled, only for the same member, workspace, sign-in and server; 404 means it went.
    private func undoComposeSend(_ undo: ComposeUndoSend) async {
        guard await undo.scope.isCurrent(env), undo.scope == actionScope else {
            withAnimation(.snappy) { undoSend = nil }
            showToast("That email belongs to another workspace, so it can't be undone here.")
            return
        }
        do {
            let _: EmptyBody = try await undo.scope.run { try await env.api.delete("unibox/scheduled/\(undo.taskID)") }
            // Cancelled; reopen it only where it was written. Elsewhere, it is kept for that workspace.
            guard await undo.scope.isCurrent(env), undo.scope == actionScope else {
                ComposeUndoSend.keepRecovery(undo)
                return
            }
            withAnimation(.snappy) { undoSend = nil }
            composeItem = ComposeSheetItem(id: UUID().uuidString, draft: undo.restoredDraft)
        } catch APIError.server(let status, _) where status == 404 {
            guard undo.scope == actionScope else { return }
            withAnimation(.snappy) { undoSend = nil }
            showToast("Already sent")
        } catch let scopeError as RequestScopeError {
            withAnimation(.snappy) { undoSend = nil }
            showToast(scopeError.localizedDescription)
        } catch {
            // Keep the banner so the user can retry within the window.
            showToast("Couldn't undo. \(error.localizedDescription)")
        }
    }

    private func showToast(_ text: String) {
        toastPulse += 1
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { toast = text }
        let shown = toastPulse
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard shown == toastPulse else { return }
            withAnimation(.snappy) { toast = nil }
        }
    }

    private func snooze(_ keys: [String], until: Date) async {
        guard !keys.isEmpty else { return }
        let next = nextRoute(afterRemoving: keys, filedTo: .archive)
        withAnimation(.snappy) { deselect(keys) }
        let result = await store.snooze(env.api, threadKeys: keys, until: until, badges: env.badges)
        if !result.done.isEmpty, case let .thread(open, _) = openRoute, result.done.contains(open.key) { openRoute = next }
        if result.failed {
            report(result, action: "Snoozed") { await snooze($0, until: until) }
        } else if !result.done.isEmpty {
            showToast(result.done.count == 1 ? "Snoozed" : "Snoozed \(result.done.count.formatted()) conversations")
        }
    }

    private func unsnooze(_ keys: [String]) async {
        guard !keys.isEmpty else { return }
        withAnimation(.snappy) { deselect(keys) }
        let result = await store.unsnooze(env.api, threadKeys: keys, badges: env.badges)
        if result.failed {
            report(result, action: "Unsnoozed") { await unsnooze($0) }
        } else if !result.done.isEmpty {
            showToast(result.done.count == 1 ? "Back in the inbox" : "Unsnoozed \(result.done.count.formatted()) conversations")
        }
    }

    private func threadValue(_ message: UniboxMessage) -> UniboxThread {
        UniboxThread(
            key: message.threadKey,
            mailboxID: message.emailID,
            mailboxEmail: message.recipientBare.isEmpty ? nil : message.recipientBare,
            subject: message.subject
        )
    }
}

// MARK: - Navigation route

enum UniboxRoute: Hashable {
    case thread(UniboxThread, reply: Bool)
    case scheduled
    case drafts
}

/// One presented compose window; the id keys the sheet so reopening a draft
/// (or tapping the FAB again) always builds a fresh composer.
struct ComposeSheetItem: Identifiable {
    let id: String
    var draft: ComposeDraft?
}

/// An instant compose send waiting out its undo window: the queued task, the
/// moment it fires, the payload to restore into a composer on undo, and who sent it where.
struct ComposeUndoSend {
    let taskID: String
    let scheduledAt: Date
    let payload: ComposeDraftPayload
    let scope: UniboxActionScope

    /// The composer a cancelled send reopens as, exactly as it was sent (tokens and mailbox choice included).
    var restoredDraft: ComposeDraft {
        ComposeDraft(
            id: UUID().uuidString.lowercased(),
            emailAccountID: payload.emailAccountID,
            to: payload.to,
            cc: payload.cc,
            bcc: payload.bcc,
            subject: payload.subject,
            body: payload.body,
            bodyHTML: payload.bodyHTML.isEmpty ? nil : payload.bodyHTML
        )
    }

    /// Sends cancelled after the screen moved to another workspace, reopened when the list is back in theirs.
    @MainActor private static var recoveries: [(scope: UniboxActionScope, draft: ComposeDraft, until: Date)] = []

    @MainActor static func keepRecovery(_ undo: ComposeUndoSend) {
        recoveries.append((scope: undo.scope, draft: undo.restoredDraft, until: Date.now.addingTimeInterval(3600)))
    }

    /// The oldest cancelled send kept for `scope`; everything from another sign-in, member or server is dropped.
    @MainActor static func takeRecovery(for scope: UniboxActionScope) -> ComposeDraft? {
        let now = Date.now
        recoveries.removeAll { entry in
            entry.until <= now || entry.scope.identity != scope.identity || entry.scope.origin != scope.origin
                || entry.scope.owner.userID != scope.owner.userID
        }
        guard let index = recoveries.firstIndex(where: { $0.scope == scope }) else { return nil }
        return recoveries.remove(at: index).draft
    }
}
