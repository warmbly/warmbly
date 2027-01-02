import SwiftUI

/// Label picker (web ThreadLabelMenu parity): edits open after a fresh read, and each tap changes only its own label.
struct UniboxLabelPicker: View {
    enum Mode {
        /// Thread screen: confirmed labels go back to the thread store so its strip follows.
        case thread(UniboxThreadStore)
        /// List row, in the scope the row was read under.
        case standalone(threadKey: String, scope: UniboxActionScope?, initial: [UniboxLabel], onConfirmed: ([UniboxLabel]) -> Void)
        /// Multi-select: picked labels go to the target's conversations only.
        case bulk(UniboxBulkLabelTarget, onConfirmed: (String, [UniboxLabel]) -> Void, onFinished: (UniboxBulkLabelRun) -> Void)
    }

    enum BulkAction: String, CaseIterable, Identifiable {
        case add, remove
        var id: String { rawValue }
        var title: String { self == .add ? "Add" : "Remove" }
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let mode: Mode

    @State private var query = ""
    @State private var editor: UniboxLabelEditor?
    @State private var bulkRun: UniboxBulkLabelRun?
    @State private var bulkTask: Task<Void, Never>?
    @State private var bulkPicked: Set<String> = []
    @State private var bulkAction: BulkAction = .add
    @State private var bulkNotice: String?
    @State private var creating = false
    /// A creation whose answer was lost: a retry of the same name reuses its request while its key is live.
    @State private var pendingCreate: PendingLabelCreate?
    /// A name whose earlier creation can no longer be asked about; creating it again is confirmed separately.
    @State private var confirmFreshCreate: String?
    @State private var createNotice: String?
    @State private var registryLoading = false
    @State private var togglePulse = 0
    /// The access the picker opened under; any change stops it.
    @State private var openedIdentity: String?
    @FocusState private var searchFocused: Bool

    // MARK: Derived

    private var scope: UniboxActionScope? {
        switch mode {
        case let .thread(store): store.boundScope
        case let .standalone(_, scope, _, _): scope
        case let .bulk(target, _, _): target.scope
        }
    }

    private var isBulk: Bool {
        if case .bulk = mode { return true }
        return false
    }

    /// The session's category registry, in position order.
    private var options: [UserGroup] {
        (env.session.user?.categories ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    private var trimmedQuery: String { UniboxLabelTitle.clean(query) }

    private var filtered: [UserGroup] {
        let q = trimmedQuery.lowercased()
        guard !q.isEmpty else { return options }
        return options.filter { ($0.name ?? "").lowercased().contains(q) }
    }

    private var exactMatch: UserGroup? {
        let q = trimmedQuery.lowercased()
        guard !q.isEmpty else { return nil }
        return options.first { ($0.name ?? "").lowercased() == q }
    }

    /// Labeling a conversation is an inbox action (`PUT /unibox/thread/labels`), open to restricted members in scope.
    private var canLabel: Bool { env.session.canAct(.accessUnibox) && openedIdentity == env.session.shellIdentity }
    /// Creating a label adds to the workspace registry (`POST /categories`, manage contacts).
    private var canCreate: Bool { canLabel && !env.session.restricted && env.session.canAct(.manageContacts) }

    private var showsCreateRow: Bool { canCreate && !trimmedQuery.isEmpty && exactMatch == nil }

    private var editsOpen: Bool {
        guard canLabel else { return false }
        if isBulk { return bulkTask == nil && bulkRun?.phase == .idle }
        return editor?.isReady == true
    }

    private var busy: Bool { (editor?.busy ?? false) || bulkTask != nil || creating }

    private func isOn(_ id: String) -> Bool {
        isBulk ? bulkPicked.contains(id) : (editor?.isOn(id) ?? false)
    }

    private func isPending(_ id: String) -> Bool { editor?.pending[id] != nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeader
                if isBulk { bulkActionPicker }
                if !chipLabels.isEmpty { assignedChips }
                Hairline()
                content
            }
            .background(WTheme.canvas)
            .navigationTitle(isBulk ? "Label conversations" : "Labels")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Done") { dismiss() }
                        .fontWeight(.medium)
                        .foregroundStyle(WTheme.ink)
                        .disabled(busy)
                        .accessibilityHint(busy ? "Waits for the change on its way to finish" : "")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if isBulk { bulkFooter }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // A change on its way keeps the sheet open, so its answer and any error are seen.
        .interactiveDismissDisabled(busy)
        .sensoryFeedback(.selection, trigger: togglePulse)
        .confirmationDialog("Create this label anyway?", isPresented: Binding(get: { confirmFreshCreate != nil }, set: { if !$0 { confirmFreshCreate = nil } }),
                            titleVisibility: .visible, presenting: confirmFreshCreate) { title in
            Button("Create \"\(title)\"") {
                confirmFreshCreate = nil
                guard trimmedQuery == title else { return }
                pendingCreate = nil
                Task { await create() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { title in
            Text("An earlier attempt may have created \"\(title)\", and Warmbly can no longer ask how it ended. It isn't in the label list Warmbly just read; creating it again can leave two labels with this name.")
        }
        .task { await open() }
        .onChange(of: env.session.shellIdentity) { stopForAccessChange() }
        .onDisappear {
            bulkTask?.cancel()
            if case let .bulk(_, _, onFinished) = mode, let bulkRun, bulkRun.phase != .idle { onFinished(bulkRun) }
        }
    }

    // MARK: Opening

    private func open() async {
        if openedIdentity == nil { openedIdentity = env.session.shellIdentity }
        switch mode {
        case let .thread(store):
            if editor == nil {
                let scope = store.boundScope
                let editor = UniboxLabelEditor(threadKey: store.thread.key, scope: scope, placeholder: store.labels)
                editor.onConfirmed = { labels in
                    if let scope { store.confirmLabels(labels, scope: scope) }
                }
                self.editor = editor
            }
        case let .standalone(threadKey, scope, initial, onConfirmed):
            if editor == nil {
                let editor = UniboxLabelEditor(threadKey: threadKey, scope: scope, placeholder: initial)
                editor.onConfirmed = onConfirmed
                self.editor = editor
            }
        case let .bulk(target, onConfirmed, _):
            if bulkRun == nil {
                let run = UniboxBulkLabelRun(target: target)
                run.onConfirmed = onConfirmed
                bulkRun = run
            }
        }
        if !canLabel {
            editor?.stop("You can't change labels in this workspace.")
        }
        Task { await loadRegistryIfNeeded() }
        if let editor, editor.phase == .loading { await editor.load(env) }
    }

    private func loadRegistryIfNeeded(force: Bool = false) async {
        guard force || !env.session.workspaceGroupsLoaded else { return }
        registryLoading = true
        await env.session.refreshUser()
        registryLoading = false
    }

    private func stopForAccessChange() {
        guard let openedIdentity, openedIdentity != env.session.shellIdentity else { return }
        let message = UniboxLabelAccessLost().localizedDescription
        editor?.stop(message)
        bulkTask?.cancel()
        if isBulk { bulkNotice = message }
    }

    // MARK: Header

    private var searchHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
            TextField(text: $query) {
                Text(canCreate ? "Find or create a label" : "Find a label")
                    .foregroundStyle(WTheme.inkTertiary)
            }
            .font(.system(size: 15))
            .foregroundStyle(WTheme.ink)
            .focused($searchFocused)
            .autocorrectionDisabled()
            .submitLabel(showsCreateRow ? .done : .search)
            .onSubmit(submit)
            .accessibilityHint(canCreate ? "Return picks a label with this exact name, or creates it" : "Filters the workspace labels")
            if creating || editor?.busy == true || registryLoading {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(creating ? "Creating label" : "Saving")
            }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.inkTertiary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(searchFocused ? WTheme.ink.opacity(0.35) : WTheme.hairlineStrong, lineWidth: 1))
        .animation(.easeOut(duration: 0.18), value: searchFocused)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    /// Return picks an exact match, else creates the typed label where the member may.
    private func submit() {
        if let match = exactMatch {
            guard editsOpen, !isOn(match.id) else { return }
            toggle(match.id)
            query = ""
        } else if showsCreateRow {
            Task { await create() }
        }
    }

    private var bulkActionPicker: some View {
        Picker("Change", selection: $bulkAction) {
            ForEach(BulkAction.allCases) { action in
                Text(action.title).tag(action)
            }
        }
        .pickerStyle(.segmented)
        .disabled(!editsOpen)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .accessibilityHint("Choose whether the picked labels are added to or removed from the selected conversations")
    }

    // MARK: Chips

    /// Single conversation: its labels (with pending changes). Bulk: the picked labels.
    private var chipLabels: [UniboxLabel] {
        if isBulk {
            return options.filter { bulkPicked.contains($0.id) }.map { UniboxLabel(id: $0.id, title: $0.name, color: $0.color) }
        }
        guard let editor else { return [] }
        var shown = editor.labels.filter { editor.isOn($0.id) }
        let known = Set(shown.map(\.id))
        for (id, on) in editor.pending where on && !known.contains(id) {
            if let option = options.first(where: { $0.id == id }) {
                shown.append(UniboxLabel(id: id, title: option.name, color: option.color))
            }
        }
        return shown
    }

    private var assignedChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(chipLabels) { label in
                    let tint = Color(uniboxHex: label.color) ?? WTheme.accent
                    let pending = isPending(label.id)
                    Button {
                        toggle(label.id)
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(tint).frame(width: 7, height: 7)
                            Text(label.title ?? "Label")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            if pending {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(WTheme.inkTertiary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .background(WTheme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!editsOpen || pending)
                    .accessibilityLabel(isBulk ? "Unpick \(label.title ?? "label")" : "Remove \(label.title ?? "label")")
                    .accessibilityValue(pending ? "Saving" : "")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .transition(.opacity)
    }

    // MARK: Rows

    @ViewBuilder
    private var content: some View {
        List {
            statusRows
            if showsCreateRow {
                createRow
            }
            if options.isEmpty, trimmedQuery.isEmpty, !registryLoading {
                emptyRegistryRow
            } else if filtered.isEmpty, !trimmedQuery.isEmpty, !showsCreateRow {
                Text("No labels match \"\(trimmedQuery)\".")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
                    .listRowBackground(WTheme.canvas)
            }
            ForEach(filtered) { option in
                labelRow(option)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var statusRows: some View {
        if let editor {
            switch editor.phase {
            case .loading:
                statusRow(symbol: nil, text: "Reading this conversation's labels…", tone: WTheme.inkSecondary)
            case let .failed(message):
                statusRow(symbol: "exclamationmark.triangle", text: message, tone: WTheme.negative, retry: {
                    Task { await editor.load(env) }
                })
            case let .stopped(message) where editor.notice != message:
                statusRow(symbol: "lock", text: message, tone: WTheme.inkSecondary)
            default:
                EmptyView()
            }
            if let notice = editor.notice {
                statusRow(symbol: "exclamationmark.circle", text: notice, tone: WTheme.negative, clear: { editor.notice = nil })
            }
        }
        if registryLoading, options.isEmpty {
            statusRow(symbol: nil, text: "Loading workspace labels…", tone: WTheme.inkSecondary)
        } else if !registryLoading, !env.session.workspaceGroupsLoaded {
            statusRow(symbol: "exclamationmark.triangle", text: "Couldn't load the workspace's labels.", tone: WTheme.negative, retry: {
                Task { await loadRegistryIfNeeded(force: true) }
            })
        }
        if let createNotice {
            statusRow(symbol: "info.circle", text: createNotice, tone: WTheme.inkSecondary, clear: { self.createNotice = nil })
        }
        if let bulkNotice {
            statusRow(symbol: "info.circle", text: bulkNotice, tone: WTheme.inkSecondary, clear: { self.bulkNotice = nil })
        }
    }

    private func statusRow(
        symbol: String?,
        text: String,
        tone: Color,
        retry: (() -> Void)? = nil,
        clear: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let retry {
                Button("Retry", action: retry)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 32)
            }
            if let clear {
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss message")
            }
        }
        .foregroundStyle(tone)
        .listRowBackground(WTheme.canvas)
        .accessibilityElement(children: .combine)
    }

    private var emptyRegistryRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No labels yet")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Text(canCreate ? "Type a name above to create the first one." : "Ask a teammate who manages contacts to add workspace labels.")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
        }
        .padding(.vertical, 6)
        .listRowBackground(WTheme.canvas)
    }

    private func labelRow(_ option: UserGroup) -> some View {
        let on = isOn(option.id)
        let pending = isPending(option.id)
        let name = option.name ?? "Label"
        return Button {
            toggle(option.id)
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(Color(uniboxHex: option.color) ?? WTheme.accent)
                    .frame(width: 9, height: 9)
                Text(name)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                if pending {
                    ProgressView().controlSize(.small)
                }
                checkSquare(on: on)
            }
            .padding(.vertical, 3)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!editsOpen || pending)
        .opacity(editsOpen ? 1 : 0.55)
        .listRowBackground(WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .accessibilityLabel(name)
        .accessibilityValue(pending ? (on ? "Adding" : "Removing") : (on ? (isBulk ? "Picked" : "On this conversation") : ""))
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityHint(rowHint(on: on))
    }

    private func rowHint(on: Bool) -> String {
        guard editsOpen else { return "Unavailable right now" }
        if isBulk { return on ? "Unpicks this label" : "Picks this label to \(bulkAction == .add ? "add" : "remove")" }
        return on ? "Removes this label from the conversation" : "Adds this label to the conversation"
    }

    /// Square check in the web picker's language: ink when on, hairline when off.
    private func checkSquare(on: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(on ? WTheme.ink : WTheme.raised)
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(on ? WTheme.ink : WTheme.hairlineStrong, lineWidth: 1)
            if on {
                Image(systemName: isBulk && bulkAction == .remove ? "minus" : "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(WTheme.inkInverse)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }

    private var createRow: some View {
        let problem = UniboxLabelTitle.problem(trimmedQuery, existingCount: options.count)
        let retrying = pendingCreate?.title == trimmedQuery && pendingCreate?.resendable == true
        return Button {
            Task { await create() }
        } label: {
            HStack(spacing: 10) {
                if creating {
                    ProgressView().controlSize(.small).frame(width: 20, height: 20)
                } else {
                    Image(systemName: retrying ? "arrow.clockwise" : "plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WTheme.inkInverse)
                        .frame(width: 20, height: 20)
                        .background(WTheme.ink, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(creating ? "Creating \"\(trimmedQuery)\"…" : retrying ? "Retry creating \"\(trimmedQuery)\"" : "Create \"\(trimmedQuery)\"")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Text(problem ?? (isBulk ? "Adds a workspace label and picks it" : "Adds a workspace label and puts it on this conversation"))
                        .font(.system(size: 12))
                        .foregroundStyle(problem == nil ? WTheme.inkTertiary : WTheme.negative)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(creating || problem != nil || !editsOpen)
        .listRowBackground(WTheme.canvas)
        .listRowSeparatorTint(WTheme.hairline)
        .accessibilityHint("Labels are shared across the workspace and with contacts")
    }

    // MARK: Changes

    private func toggle(_ id: String) {
        guard editsOpen else { return }
        togglePulse += 1
        if isBulk {
            bulkNotice = nil
            withAnimation(.snappy) {
                if bulkPicked.contains(id) { bulkPicked.remove(id) } else { bulkPicked.insert(id) }
            }
        } else {
            editor?.toggle(id, env: env)
        }
    }

    /// One label creation as sent: its title, exact bytes and key, for the scope it was chosen in.
    private struct PendingLabelCreate {
        let title: String
        let key = UUID().uuidString
        let body: Data
        let scope: UniboxActionScope
        /// Set just before its first send; `SendAttempt.keyIsLive` decides whether the key still answers.
        let first = Date()
        /// Some attempt may have created the label.
        var mayHaveRun = false
        /// The server said it can't tell, so the same key can't answer either.
        var unanswerable = false

        var resendable: Bool { !unanswerable && SendAttempt.keyIsLive(since: first) }
    }

    /// `POST /categories` with a retry-stable key; an unconfirmed earlier attempt is looked up first so the name isn't added twice.
    private func create() async {
        let title = trimmedQuery
        guard canCreate, editsOpen, !creating, let scope else { return }
        if let problem = UniboxLabelTitle.problem(title, existingCount: options.count) {
            createNotice = problem
            return
        }
        createNotice = nil
        creating = true
        defer { creating = false }
        // The conversation this creation is for; a found or created label goes on no other.
        let target = editor
        var request: PendingLabelCreate
        if let pending = pendingCreate, pending.title == title, pending.scope == scope, pending.resendable || pending.mayHaveRun {
            if pending.mayHaveRun, let found = await registryMatch(title, scope: scope) {
                pendingCreate = nil
                await finishCreate(id: found.id, title: found.name ?? title, scope: scope, for: target, found: true)
                return
            }
            guard pending.resendable else {
                createNotice = "Warmbly can no longer ask whether \"\(title)\" was created, and it isn't in the label list."
                confirmFreshCreate = title
                return
            }
            request = pending
        } else {
            guard let body = try? APIClient.encoder.encode(["title": title]) else { return }
            request = PendingLabelCreate(title: title, body: body, scope: scope)
        }
        let before = request.mayHaveRun
        do {
            // Checked right before every send, a retry included.
            guard await scope.isCurrent(env), canCreate else { throw UniboxLabelAccessLost() }
            guard request.resendable else {
                // Lapsed between the tap and now: nothing is sent under the old key.
                if request.mayHaveRun { confirmFreshCreate = title } else { pendingCreate = nil }
                createNotice = request.mayHaveRun
                    ? "Warmbly can no longer ask whether \"\(title)\" was created."
                    : "This attempt to create \"\(title)\" is too old to resend. Tap Create again."
                return
            }
            request.mayHaveRun = true
            pendingCreate = request
            let sent = request
            let created: UserGroup = try await scope.run {
                try await env.api.request(.post, "categories", bodyData: sent.body, idempotencyKey: sent.key)
            }
            pendingCreate = nil
            await finishCreate(id: created.id, title: title, scope: scope, for: target, found: false)
        } catch {
            let failure = UniboxLabelSync.failure(error, env: env, scope: scope)
            let outcome: SendAttempt.Outcome = error is UniboxLabelAccessLost ? .notSent : SendAttempt.classify(error)
            switch outcome {
            case .notSent:
                if !(error is UniboxLabelAccessLost), Self.answersForKey(error) {
                    // The server answered for this key and made nothing.
                    pendingCreate = nil
                    createNotice = "Couldn't create \"\(title)\". \(failure.message)"
                } else {
                    // Refused before the key was read: nothing was made now, and an earlier uncertainty stays.
                    request.mayHaveRun = before
                    pendingCreate = before || !failure.stops ? request : nil
                    createNotice = (before ? "\"\(title)\" may already have been created by an earlier attempt. " : "\"\(title)\" wasn't created. ") + failure.message
                }
                if failure.stops { editor?.stop(failure.message) }
                return
            case .retrySafe, .processing, .unknown:
                if outcome == .unknown { request.unanswerable = true }
                pendingCreate = request
            }
            if failure.stops {
                createNotice = "Warmbly couldn't confirm whether \"\(title)\" was created. \(failure.message)"
                editor?.stop(failure.message)
                return
            }
            // The answer was lost: look for it in the label list before offering anything else.
            if let found = await registryMatch(title, scope: scope) {
                pendingCreate = nil
                await finishCreate(id: found.id, title: found.name ?? title, scope: scope, for: target, found: true)
                return
            }
            switch outcome {
            case .processing:
                createNotice = "Warmbly is still creating \"\(title)\". Retry in a moment to see how it ended."
            case .retrySafe:
                createNotice = "Warmbly couldn't confirm whether \"\(title)\" was created, and it isn't in the label list yet. Retry sends the same request to ask for that answer."
            default:
                createNotice = "Warmbly can't tell whether \"\(title)\" was created, and it isn't in the label list yet. Check the list again in a moment; creating it anyway asks first."
            }
        }
    }

    /// The label list read again, and an exact name match in it, while the scope is still the one on screen.
    private func registryMatch(_ title: String, scope: UniboxActionScope) async -> UserGroup? {
        await env.session.refreshUser()
        guard await scope.isCurrent(env) else { return nil }
        return options.first { ($0.name ?? "").lowercased() == title.lowercased() }
    }

    /// Sign-in, role and rate refusals free the key without running anything (middleware `classifyOutcome`).
    private static func answersForKey(_ error: Error) -> Bool {
        guard let api = error as? APIError, case let .server(status, _) = api else { return false }
        return status != 401 && status != 403 && status != 428 && status != 429
    }

    private func finishCreate(id: String, title: String, scope: UniboxActionScope, for target: UniboxLabelEditor?, found: Bool) async {
        let verb = found ? "Found" : "Created"
        await env.session.refreshUser()
        guard await scope.isCurrent(env), canLabel else {
            createNotice = "\(verb) \"\(title)\", but your access or workspace changed, so it wasn't added to anything."
            return
        }
        // A newer search typed while waiting is kept.
        let kept = trimmedQuery != title
        if !kept { withAnimation(.snappy) { query = "" } }
        let keptNote = kept ? " Your new search was kept." : ""
        if isBulk {
            withAnimation(.snappy) { _ = bulkPicked.insert(id) }
            createNotice = "\(verb) \"\(title)\" and picked it.\(keptNote)"
            return
        }
        // Only the conversation the label was asked for gets it.
        guard let editor, editor === target, editor.isReady else {
            createNotice = "\(verb) \"\(title)\" in the workspace, but this conversation's labels aren't loaded, so it wasn't added. Retry, then pick it.\(keptNote)"
            return
        }
        togglePulse += 1
        editor.set(id, on: true, env: env)
        createNotice = "\(verb) \"\(title)\" in the workspace.\(keptNote)"
    }

    // MARK: Bulk footer

    @ViewBuilder
    private var bulkFooter: some View {
        if case let .bulk(target, _, _) = mode, let bulkRun {
            VStack(spacing: 10) {
                Hairline()
                switch bulkRun.phase {
                case .idle:
                    bulkApplyButton(target: target, run: bulkRun)
                case let .running(done, total):
                    VStack(spacing: 6) {
                        ProgressView(value: Double(done), total: Double(max(total, 1)))
                            .tint(WTheme.ink)
                        Text("Labeling \(min(done + 1, total)) of \(total)…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .accessibilityElement(children: .combine)
                case .finished:
                    bulkSummary(run: bulkRun)
                }
            }
            .background(WTheme.canvas)
        }
    }

    private func bulkApplyButton(target: UniboxBulkLabelTarget, run: UniboxBulkLabelRun) -> some View {
        let count = target.keys.count
        let labels = bulkPicked.count
        let verb = bulkAction == .add ? "Add" : "Remove"
        let preposition = bulkAction == .add ? "to" : "from"
        return Button {
            startBulk(keys: target.keys, run: run)
        } label: {
            Text(labels == 0
                 ? "Pick labels to \(verb.lowercased())"
                 : "\(verb) \(labels) label\(labels == 1 ? "" : "s") \(preposition) \(count) conversation\(count == 1 ? "" : "s")")
        }
        .buttonStyle(InkButtonStyle(size: .regular, fullWidth: true))
        .disabled(labels == 0 || !canLabel)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .accessibilityHint("Each conversation's labels are read first; only the picked labels change")
    }

    private func bulkSummary(run: UniboxBulkLabelRun) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(bulkSummaryText(run))
                .font(.system(size: 13))
                .foregroundStyle(run.unresolved.isEmpty ? WTheme.inkSecondary : WTheme.negative)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if !run.unresolved.isEmpty, canLabel {
                    Button("Retry \(run.unresolved.count)") {
                        startBulk(keys: run.unresolved, run: run)
                    }
                    .buttonStyle(InkButtonStyle(size: .regular, fullWidth: true))
                    .disabled(bulkTask != nil)
                    .accessibilityHint("Reads each remaining conversation again and changes only what isn't done yet")
                }
                Button("Done") { dismiss() }
                    .buttonStyle(InkButtonStyle(size: .regular, fullWidth: true))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private func bulkSummaryText(_ run: UniboxBulkLabelRun) -> String {
        func n(_ count: Int) -> String { "\(count) conversation\(count == 1 ? "" : "s")" }
        var parts: [String] = []
        if !run.changed.isEmpty { parts.append("Changed \(n(run.changed.count)).") }
        if !run.alreadyTrue.isEmpty { parts.append("\(n(run.alreadyTrue.count)) already matched, so nothing was written.") }
        if !run.missing.isEmpty {
            parts.append("\(run.missing.count == 1 ? "One label was" : "\(run.missing.count) labels were") deleted from the workspace meanwhile and couldn't be added.")
        }
        if !run.unresolved.isEmpty {
            parts.append("\(n(run.unresolved.count)) not changed or not confirmed; they stay selected.")
            if let reason = run.stopReason ?? run.lastError { parts.append(reason) }
        }
        return parts.isEmpty ? "Nothing to change." : parts.joined(separator: " ")
    }

    /// Re-reads the registry so labels deleted meanwhile are dropped before anything is written.
    private func startBulk(keys: [String], run: UniboxBulkLabelRun) {
        guard canLabel, !run.running, bulkTask == nil else { return }
        let picked = bulkPicked
        let action = bulkAction
        guard !picked.isEmpty else { return }
        bulkNotice = nil
        bulkTask = Task {
            await env.session.refreshUser()
            let live = Set(options.map(\.id))
            var ids = picked
            if action == .add, env.session.workspaceGroupsLoaded {
                let gone = ids.subtracting(live)
                ids.subtract(gone)
                if !gone.isEmpty {
                    bulkNotice = "\(gone.count == 1 ? "A picked label was" : "\(gone.count) picked labels were") deleted from the workspace, so \(gone.count == 1 ? "it was" : "they were") left out."
                    withAnimation(.snappy) { bulkPicked.subtract(gone) }
                }
            }
            if !ids.isEmpty {
                await run.run(env, keys: keys, add: action == .add ? ids : [], remove: action == .remove ? ids : [])
            }
            bulkTask = nil
        }
    }
}
