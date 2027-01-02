import SwiftUI

/// The automation builder: `init(flow:)` opens a loaded or blank automation, `init(id:)` loads one for shortcuts from Integrations, Remie or a notification.
struct AutomationEditor: View {
    private let flow: WorkspaceDocument
    private let loadID: String?

    init(flow: WorkspaceDocument = [:]) {
        self.flow = flow
        loadID = nil
    }

    init(id: String) {
        flow = [:]
        loadID = id
    }

    var body: some View {
        if let loadID {
            AutomationLoader(id: loadID) { AutomationBuilder(flow: $0) }
        } else {
            AutomationBuilder(flow: flow)
        }
    }
}

/// Fetches one automation and hands it on; a workspace switch drops what was loaded.
struct AutomationLoader<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    @ViewBuilder let content: (WorkspaceDocument) -> Content
    @State private var flow: WorkspaceDocument?
    @State private var issue: String?

    var body: some View {
        Group {
            if let flow {
                content(flow)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't open the automation", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: env.session.currentOrgID) { await load() }
    }

    private func load() async {
        issue = nil
        do {
            let page: WorkspaceValue = try await env.api.get("automations/\(id)")
            let record = page.record.object("automation")
            guard !record.isEmpty else { throw WorkspaceIssue("This automation no longer exists.") }
            flow = record
        } catch {
            flow = nil
            issue = error.localizedDescription
        }
    }
}

private enum BuilderSheet: Identifiable {
    case picker(from: String, when: String, before: String?)
    case node(WorkspaceDocument, insert: (from: String, when: String, before: String?)?)
    case settings
    case test
    case history
    case issues
    case goto(from: String, when: String)
    case step(String)

    var id: String {
        switch self {
        case .picker(let from, let when, let before): "picker:\(from):\(when):\(before ?? "")"
        case .node(let node, _): "node:" + node.recordID
        case .settings: "settings"
        case .test: "test"
        case .history: "history"
        case .issues: "issues"
        case .goto(let from, let when): "goto:\(from):\(when)"
        case .step(let id): "step:" + id
        }
    }
}

struct AutomationBuilder: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("automation.builder.list") private var listMode = false
    @State private var draft: AutomationDraft
    @State private var selection: String?
    @State private var sheet: BuilderSheet?
    @State private var connecting: (source: String, when: String)?
    @State private var removal: (id: String, graph: AutomationGraph, dropped: [String])?
    @State private var leaving = false
    @State private var confirmingSave = false
    /// The save the enable confirmation is holding: whether it overwrites a teammate, and leaves after.
    @State private var pendingSave: (overwrite: Bool, leave: Bool) = (false, false)
    @State private var confirmingRestore = false
    @State private var conflict = false
    @State private var notice: String?
    @State private var noticeUndo = false
    @State private var connections: [WorkspaceDocument] = []
    @State private var trace: [String: String] = [:]
    @State private var refit = 0
    @State private var action = WorkspaceAction()
    @State private var layoutTask: Task<Void, Never>?
    @State private var inspector = true

    init(flow: WorkspaceDocument) {
        _draft = State(initialValue: AutomationDraft(flow: flow))
    }

    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    /// Starting a test is an action, so it follows the action gates the test route accepts.
    private var canTest: Bool { env.session.canAct(.manageSettings) || env.session.canAct(.useIntegrations) }
    private var graph: AutomationGraph { draft.current.graph }
    private var trigger: String { draft.current.trigger }
    private var showList: Bool { listMode || voiceOver }
    private var regular: Bool { sizeClass == .regular }

    /// Event keys, plus what earlier steps compute, for template fields.
    private var variables: [String] {
        var keys = AutomationVocabulary.variables(for: trigger)
        for node in graph.nodes {
            let config = node.object("config")
            keys += config.rows("set_vars").map { $0.text("key").trimmedField }
            keys += [config.text("output_key").trimmedField] + config.strings("output_keys")
        }
        var seen = Set<String>()
        return keys.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var body: some View {
        syncConfirmations
            .workspaceAction(action)
            .presenceResource(draft.id.map { "automation:\($0)" }, action: canEdit ? "editing" : "viewing")
            .task {
                let session = env.session
                draft.bind(owner: session.workspaceOwner) {
                    session.canAct(.manageSettings) ? session.workspaceOwner : nil
                }
                if canEdit { draft.loadLocal() }
                await loadConnections()
            }
            .onChange(of: env.realtime.pulse(for: .automations)) { pulseChanged() }
            .onChange(of: env.session.currentOrgID) { leaveScope() }
            .onChange(of: env.session.workspaceOwner) { if env.session.workspaceOwner == nil { leaveScope() } }
            .onChange(of: canEdit) { if !canEdit { layoutTask?.cancel(); draft.forgetRecovered() } }
            .onDisappear { layoutTask?.cancel() }
            .onChange(of: graph) {
                trace = [:]
                // Undo, redo or a teammate's version can remove what was selected or being linked.
                if let selection, graph.node(selection) == nil { self.selection = nil }
                if let connecting, graph.node(connecting.source) == nil { self.connecting = nil }
            }
    }

    // Keep each modifier chain short enough for Swift to type-check independently.
    private var layout: some View {
        content
            .navigationTitle(draft.current.name.isEmpty ? (draft.isNew ? "New automation" : "Automation") : draft.current.name)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar { toolbar }
            .toolbarBackground(.visible, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) { banners }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
    }

    private var presented: some View {
        layout
            .inspector(isPresented: Binding(get: { regular && inspector && selection != nil }, set: { if !$0 { inspector = false } })) {
                if let selection { StepInspector(graph: graph, id: selection, trigger: trigger, canEdit: canEdit, perform: perform) }
            }
            .sheet(item: $sheet) { item in sheetContent(item) }
    }

    private var editConfirmations: some View {
        presented
            .confirmationDialog(removalTitle, isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let removal { applyRemoval(removal.id, removal.graph) }
                }
            } message: {
                Text("Undo brings them back until you leave the builder.")
            }
            .confirmationDialog("Save changes to this automation?", isPresented: $leaving, titleVisibility: .visible) {
                if canEdit, draft.blocking.isEmpty { Button("Save") { save(thenLeave: true) } }
                Button("Discard changes", role: .destructive) {
                    layoutTask?.cancel()
                    draft.clearLocal()
                    dismiss()
                }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text(draft.blocking.isEmpty ? "Your changes are kept on this device until you save or discard them."
                    : "Some steps need setup before this can be saved.")
            }
            .confirmationDialog(enableTitle, isPresented: $confirmingSave, titleVisibility: .visible) {
                Button(draft.current.enabled ? "Save and turn on" : "Save") {
                    save(confirmed: true, overwrite: pendingSave.overwrite, thenLeave: pendingSave.leave)
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(enableMessage) }
    }

    private var syncConfirmations: some View {
        editConfirmations
            .confirmationDialog("A teammate saved this automation", isPresented: $conflict, titleVisibility: .visible) {
                Button("Load their version", role: .destructive) {
                    if let remote = draft.remote { draft.reseed(remote) }
                    flash("Showing your teammate's version.")
                }
                if canEdit { Button("Keep mine and overwrite") { save(overwrite: true) } }
                Button("Decide later", role: .cancel) {}
            } message: {
                Text("Loading theirs discards your unsaved changes. Keeping yours replaces what they saved.")
            }
            .confirmationDialog("Restore the changes kept on this device?", isPresented: $confirmingRestore, titleVisibility: .visible) {
                Button("Restore") { draft.restoreRecovered() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(draft.recoveredStale
                    ? "A teammate saved this automation after these changes were made. Restoring shows your copy; saving it will ask before replacing their version."
                    : "They replace what the editor shows now. Undo brings the current version back.")
            }
    }

    /// Captures the owner before the task so a workspace switch cannot retarget the refresh.
    private func pulseChanged() {
        let owner = env.session.workspaceOwner
        Task {
            guard let owner else { return }
            let updated: Bool = await WorkspaceContext.$owner.withValue(owner) { await draft.refresh(env.api) }
            if updated, draft.remote == nil { flash("Updated by a teammate.") }
        }
    }

    // MARK: Layout

    @ViewBuilder private var content: some View {
        if showList {
            AutomationStepList(graph: graph, trigger: trigger, canEdit: canEdit, selection: selection, trace: trace, perform: perform)
        } else {
            AutomationCanvas(graph: graph, trigger: trigger, canEdit: canEdit, selection: selection, trace: trace,
                             connecting: connecting, refit: refit, liveResource: draft.id.map { "automation:\($0)" },
                             sharedIDs: draft.savedNodeIDs, perform: perform)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                if canEdit && draft.dirty { leaving = true } else { dismiss() }
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .accessibilityLabel(draft.dirty ? "Back, with unsaved changes" : "Back")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if canEdit { Button("Settings", systemImage: "slider.horizontal.3") { sheet = .settings } }
                Picker("View", selection: $listMode) {
                    Label("Canvas", systemImage: "point.3.connected.trianglepath.dotted").tag(false)
                    Label("Step list", systemImage: "list.bullet").tag(true)
                }
                if canEdit, !showList {
                    Button("Tidy up layout", systemImage: "wand.and.rays") {
                        draft.commit { $0.graph.autoLayout() }
                        refit += 1
                        scheduleLayoutSave()
                    }
                }
                Divider()
                if canTest, !draft.isNew { Button("Test run", systemImage: "play") { sheet = .test } }
                if !draft.isNew { Button("Run history", systemImage: "clock.arrow.circlepath") { sheet = .history } }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
        if canEdit {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(!draft.dirty || action.busy || draft.saving)
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
    }

    @ViewBuilder private var banners: some View {
        VStack(spacing: 0) {
            statusStrip
            if let recovered = draft.recovered {
                banner("Unsaved changes from \(draft.recoveredAt?.formatted(.relative(presentation: .named)) ?? "earlier") are on this device.",
                       symbol: "arrow.counterclockwise", tone: .sky) {
                    Button("Restore") { confirmingRestore = true }.disabled(!canEdit)
                    Button("Discard", role: .destructive) { draft.discardRecovered() }.disabled(!canEdit)
                }
                .id(recovered.name)
            }
            if draft.remote != nil {
                banner("A teammate saved a newer version.", symbol: "person.2", tone: .amber) {
                    Button("Review") { conflict = true }
                }
            }
            if let connecting {
                banner("Tap a highlighted step for the \(graph.ports(connecting.source).first { $0.when == connecting.when }?.label ?? "Next") path.",
                       symbol: "hand.tap", tone: .emerald) {
                    Button("Cancel") { self.connecting = nil }.keyboardShortcut(.cancelAction)
                }
            }
            if !trace.isEmpty {
                banner("Showing the last test run's path.", symbol: "play.circle", tone: .sky) {
                    Button("Clear") { trace = [:] }
                }
            }
            if let notice {
                banner(notice, symbol: "info.circle", tone: .slate) {
                    if noticeUndo, draft.canUndo { Button("Undo") { draft.undo(); self.notice = nil } }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: notice)
    }

    private var statusStrip: some View {
        HStack(spacing: 8) {
            Button { if canEdit { sheet = .settings } } label: {
                HStack(spacing: 6) {
                    Image(systemName: AutomationVocabulary.triggerSymbol(trigger)).foregroundStyle(WTheme.accentDeep)
                    Text(AutomationVocabulary.triggerLabel(trigger)).font(.footnote.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Trigger: \(AutomationVocabulary.triggerLabel(trigger))")
            StatusPill(text: draft.current.enabled ? "On" : "Off", tone: draft.current.enabled ? .emerald : .slate)
            if draft.dirty { StatusPill(text: "Unsaved", tone: .amber) }
            Spacer(minLength: 4)
            if let id = draft.id { ResourceViewers(resource: "automation:\(id)") }
            let issues = draft.issues
            if !issues.isEmpty {
                Button { sheet = .issues } label: {
                    Label("\(issues.count)", systemImage: issues.contains(where: \.blocking) ? "exclamationmark.triangle.fill" : "info.circle")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(issues.contains(where: \.blocking) ? WTheme.warning : WTheme.inkSecondary)
                        .frame(minWidth: 44, minHeight: 32)
                }
                .accessibilityLabel("\(issues.count) setup notes")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func banner<Actions: View>(_ text: String, symbol: String, tone: Tone, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tone.color).accessibilityHidden(true)
            Text(text).font(.footnote).foregroundStyle(WTheme.ink).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) { actions() }.font(.footnote.weight(.semibold)).buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(tone.background)
    }

    /// Thumb-reach controls on a phone: undo, redo and the selected step's actions.
    @ViewBuilder private var bottomBar: some View {
        VStack(spacing: 0) {
            if !regular, let selection, connecting == nil, let node = graph.node(selection) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(graph.kindLabel(node).uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                        Text(graph.title(node, trigger: trigger)).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if node.text("type") != "trigger" {
                        Button(canEdit ? "Edit" : "View") { perform(.edit(selection)) }.buttonStyle(.borderedProminent)
                    } else if canEdit {
                        Button("Settings") { sheet = .settings }.buttonStyle(.bordered)
                    }
                    Menu {
                        StepMenuItems(graph: graph, id: selection, canEdit: canEdit, perform: perform)
                        Button("Paths and details", systemImage: "info.circle") { sheet = .step(selection) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("More actions for this step")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .glassEffect(in: RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            if canEdit {
                HStack(spacing: 4) {
                    Button("Undo", systemImage: "arrow.uturn.backward") { draft.undo() }
                        .disabled(!draft.canUndo)
                        .keyboardShortcut("z", modifiers: .command)
                        .frame(minWidth: 44, minHeight: 44)
                    Button("Redo", systemImage: "arrow.uturn.forward") { draft.redo() }
                        .disabled(!draft.canRedo)
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                        .frame(minWidth: 44, minHeight: 44)
                    Spacer()
                    if graph.steps.isEmpty {
                        Button { perform(.add(from: graph.triggerNodeID, when: "", before: nil)) } label: {
                            Label("Add first step", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    if canTest, !draft.isNew { Button("Test", systemImage: "play") { sheet = .test } }
                }
                .labelStyle(.iconOnly)
                .font(.body)
                .frame(height: 44)
                .padding(.horizontal, 16)
                .background(.bar)
            }
        }
    }

    // MARK: Sheets

    @ViewBuilder private func sheetContent(_ item: BuilderSheet) -> some View {
        switch item {
        case .picker(let from, let when, let before):
            AutomationStepPicker(graph: graph, source: from, when: when, trigger: trigger, connections: connections) { choice in
                choose(choice, from: from, when: when, before: before)
            }
        case .node(let node, let insert):
            AutomationNodeEditor(node: node, trigger: trigger, variables: variables, connections: connections, canEdit: canEdit) { updated in
                if let insert {
                    guard self.insert(updated, from: insert.from, when: insert.when, before: insert.before) else {
                        throw WorkspaceIssue("This step couldn't be added because the path it hangs from changed. Try adding it again.")
                    }
                    selection = updated.recordID
                } else {
                    draft.commit("node:" + updated.recordID) { $0.graph.replace(updated) }
                }
            }
        case .settings:
            AutomationSettingsSheet(draft: draft)
        case .test:
            if let id = draft.id {
                AutomationTestRun(id: id, draft: draft, canSave: canEdit) { path in
                    sheet = nil
                    // The path is drawn only on the logic it was tested on.
                    if graph.sameLogic(as: path.graph) { trace = path.statuses } else {
                        flash("The flow on screen isn’t the version that was tested, so its path isn’t shown.")
                    }
                }
            }
        case .history:
            NavigationStack {
                if let id = draft.id { AutomationRunHistory(id: id, graph: graph, trigger: trigger) }
            }
        case .issues:
            AutomationIssuesSheet(issues: draft.issues, graph: graph, trigger: trigger) { id in
                sheet = nil
                selection = id
            }
            .presentationDetents([.medium, .large])
        case .goto(let from, let when):
            NavigationStack {
                List(graph.gotoTargets(from: from, when: when), id: \.recordID) { target in
                    Button(graph.numbered(target.recordID, trigger: trigger)) {
                        sheet = nil
                        connect(from, to: target.recordID, when: when)
                    }
                    .frame(minHeight: 44)
                }
                .navigationTitle("Go to a step")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sheet = nil } } }
            }
            .presentationDetents([.medium, .large])
        case .step(let id):
            NavigationStack {
                StepInspector(graph: graph, id: id, trigger: trigger, canEdit: canEdit) { intent in
                    sheet = nil
                    perform(intent)
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    // MARK: Intents

    private func perform(_ intent: AutomationIntent) {
        switch intent {
        case .select(let id):
            selection = id
            if id != nil { inspector = true }
        case .edit(let id):
            if let node = graph.node(id), node.text("type") != "trigger" { sheet = .node(node, insert: nil) }
            else if canEdit { sheet = .settings }
        case .add(let from, let when, let before):
            guard canEdit else { return }
            connecting = nil
            sheet = .picker(from: from, when: when, before: before)
        case .connect(let from, let when):
            guard canEdit else { return }
            if showList { sheet = .goto(from: from, when: when) } else {
                connecting = (from, when)
                selection = from
            }
        case .connectTo(let target):
            if let pending = connecting { connect(pending.source, to: target, when: pending.when) }
            connecting = nil
        case .unlink(let edge):
            guard canEdit else { return }
            draft.commit { $0.graph.unlink(edge) }
            flash("Link removed.", undo: true)
        case .duplicate(let id):
            guard canEdit else { return }
            var copy: String?
            draft.commit { copy = $0.graph.duplicate(id) }
            if let copy { selection = copy }
        case .delete(let id):
            guard canEdit, let result = graph.removal(id) else { return }
            if result.dropped.isEmpty {
                applyRemoval(id, result.graph)
                flash("Step deleted.", undo: true)
            } else {
                removal = (id, result.graph, result.dropped)
            }
        case .move(let id, let x, let y):
            guard canEdit else { return }
            draft.commit("move:" + id) { $0.graph.move(id, x: x, y: y) }
            scheduleLayoutSave()
        }
    }

    private var removalTitle: String {
        guard let removal else { return "" }
        let count = removal.dropped.count
        return "Delete this step and the \(count == 1 ? "step" : "\(count) steps") only it leads to?"
    }

    private func applyRemoval(_ id: String, _ next: AutomationGraph) {
        draft.commit { $0.graph = next }
        if let selection, next.node(selection) == nil { self.selection = nil }
        removal = nil
    }

    private func connect(_ source: String, to target: String, when: String) {
        var linked = false
        draft.commit { linked = $0.graph.connect(source, to: target, when: when) }
        if !linked { flash("That link would loop back, so it wasn't added.") }
    }

    private func choose(_ choice: AutomationStepChoice, from: String, when: String, before: String?) {
        var node: WorkspaceDocument = ["id": .string(AutomationGraph.newID()), "x": .integer(0), "y": .integer(0)]
        switch choice {
        case .goto(let target):
            connect(from, to: target, when: when)
            return
        case .stop:
            node["type"] = .string("stop")
            insert(node, from: from, when: when, before: before)
            return
        case .condition:
            node["type"] = .string("condition")
            node["condition"] = .object(AutomationVocabulary.defaultCondition(trigger: trigger))
        case .native(let action):
            node["type"] = .string("action")
            node["action"] = .string(action)
            node["config"] = .object(AutomationVocabulary.defaultConfig(action, trigger: trigger))
        case .integration(let connection, let action):
            node["type"] = .string("action")
            node["action"] = .string(action)
            node["connection_id"] = .string(connection)
            node["config"] = .object([:])
        }
        // Let the picker finish dismissing before the editor presents.
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            sheet = .node(node, insert: (from, when, before))
        }
    }

    private static let rowHeight = Int(AutomationGraph.cardSize.height + AutomationGraph.gap.y)

    /// Adds a step in one undoable change; inserting before a step pushes that branch down a row.
    @discardableResult
    private func insert(_ node: WorkspaceDocument, from: String, when: String, before: String?) -> Bool {
        var placed = node
        place(&placed, from: from, when: when, before: before)
        let shifted = before.map { graph.downstream($0) } ?? []
        var inserted = false
        draft.commit { snapshot in
            for id in shifted {
                if let item = snapshot.graph.node(id) {
                    snapshot.graph.move(id, x: Double(item.int("x")), y: Double(item.int("y") + Self.rowHeight))
                }
            }
            inserted = snapshot.graph.insert(placed, from: from, when: when, before: before)
            if !inserted { snapshot = draft.current }
        }
        return inserted
    }

    /// Puts a new card under the path it hangs from, or where the step it goes in front of was.
    private func place(_ node: inout WorkspaceDocument, from: String, when: String, before: String?) {
        guard let parent = graph.node(from) else { return }
        let rowHeight = Self.rowHeight
        if let before, let next = graph.node(before) {
            node["x"] = .integer(next.int("x"))
            node["y"] = .integer(next.int("y"))
            return
        }
        let ports = graph.ports(from)
        let index = ports.firstIndex { $0.when == when } ?? 0
        let spread = Int(AutomationGraph.cardSize.width + AutomationGraph.gap.x)
        let siblings = ports.first { $0.when == when }?.targets.count ?? 0
        let offset = ports.count > 1 ? (index * 2 - (ports.count - 1)) * spread / 2 : 0
        node["x"] = .integer(parent.int("x") + offset + siblings * spread)
        node["y"] = .integer(parent.int("y") + rowHeight)
    }

    // MARK: Save

    private var enableTitle: String {
        draft.current.enabled ? "Turn on \(draft.current.name.isEmpty ? "this automation" : draft.current.name)?" : "Save this automation?"
    }

    private var hasAI: Bool {
        graph.nodes.contains { AutomationVocabulary.isAI($0.text("action")) || $0.object("condition").text("field") == "ai" }
    }

    private var enableMessage: String {
        var text = "It will act on every matching event in this workspace."
        if hasAI, let cost = WorkspaceAICost.charge(env.session.aiMetered, "AI steps are charged to the workspace's AI balance each time they run.") { text += " " + cost }
        return text
    }

    private func save(confirmed: Bool = false, overwrite: Bool = false, thenLeave: Bool = false) {
        guard canEdit else { return }
        if let first = draft.blocking.first {
            selection = first.node
            flash(draft.blocking.count == 1 ? first.message : "\(draft.blocking.count) steps need setup. \(first.message)")
            return
        }
        // Turning a flow on acts for the workspace: confirm it, including over a teammate's version that is off.
        if needsActivationConfirm(overwrite: overwrite), !confirmed {
            pendingSave = (overwrite, thenLeave)
            confirmingSave = true
            return
        }
        layoutTask?.cancel()
        let confirmedEnabled = draft.current.enabled
        let confirmedAI = hasAI
        action.run({
            // Rechecked on a retry after re-auth: the member must still edit and no AI steps appeared since the confirmation.
            guard canEdit else { throw WorkspaceIssue("Your role can no longer edit automations.") }
            if needsActivationConfirm(overwrite: overwrite), !confirmed || draft.current.enabled != confirmedEnabled || (hasAI && !confirmedAI) {
                pendingSave = (overwrite, thenLeave)
                confirmingSave = true
                return
            }
            // Turning on a flow with AI steps, or adding one to a flow that is on, sends events to the AI services.
            let ai = Set(draft.current.graph.aiSteps())
            if draft.current.enabled, needsActivationConfirm(overwrite: overwrite) ? !ai.isEmpty : !ai.isSubset(of: draft.baseline.graph.aiSteps()) {
                try await env.aiConsent.require()
            }
            do {
                try await draft.save(env.api, overwrite: overwrite)
                flash(draft.dirty ? "Saved. Changes made while saving are still unsaved." : "Automation saved.")
                if thenLeave, !draft.dirty { dismiss() }
            } catch where draft.remote != nil {
                conflict = true
            }
        }, in: env.session.currentOrgID)
    }

    /// Saving an enabled flow that the server holds off (or over a teammate's version that is off) turns it on.
    private func needsActivationConfirm(overwrite: Bool) -> Bool {
        guard draft.current.enabled else { return false }
        if draft.isNew || !draft.baseline.enabled { return true }
        if overwrite, let remote = draft.remote, !remote.flag("enabled") { return true }
        return false
    }

    /// The workspace or sign-in this editor belongs to is gone: stop pending work and close.
    private func leaveScope() {
        layoutTask?.cancel()
        draft.forgetRecovered()
        dismiss()
    }

    /// Card moves persist on their own shortly after the last drag, without touching the flow's version.
    private func scheduleLayoutSave() {
        guard canEdit, !draft.isNew else { return }
        layoutTask?.cancel()
        let owner = env.session.workspaceOwner
        layoutTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, draft.layoutDirty, owner != nil else { return }
            // Bound to the workspace it was dragged in; a failure keeps the positions on the device for the next try.
            try? await WorkspaceContext.$owner.withValue(owner) { try await draft.saveLayout(env.api) }
        }
    }

    private func flash(_ text: String, undo: Bool = false) {
        notice = text
        noticeUndo = undo
        Task {
            try? await Task.sleep(for: .seconds(undo ? 5 : 3))
            if notice == text { notice = nil }
        }
    }

    private func loadConnections() async {
        guard let page: WorkspaceValue = try? await env.api.get("integrations/connections") else { return }
        connections = page.record.rows("connections").filter { !["calendly", "cal_com"].contains($0.text("provider")) }
    }
}

// MARK: - Inspector

/// One step's details and paths: the iPad inspector column, and a sheet on a phone.
struct StepInspector: View {
    let graph: AutomationGraph
    let id: String
    let trigger: String
    let canEdit: Bool
    let perform: (AutomationIntent) -> Void

    var body: some View {
        if let node = graph.node(id) {
            List {
                Section {
                    HStack(spacing: 12) {
                        let tone = graph.tone(node)
                        Image(systemName: graph.symbol(node, trigger: trigger))
                            .foregroundStyle(tone.color)
                            .frame(width: 36, height: 36)
                            .background(tone.background, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(graph.kindLabel(node).uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                            Text(graph.title(node, trigger: trigger)).font(.headline)
                        }
                    }
                    if let issue = graph.issue(node, trigger: trigger) {
                        Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(WTheme.warning)
                    } else if !graph.reachable.contains(id) {
                        Label("Nothing leads here, so this step never runs.", systemImage: "link.badge.plus").foregroundStyle(.secondary)
                    }
                    if node.text("type") == "trigger", let hint = AutomationVocabulary.triggerHint(trigger) {
                        Text(hint).font(.footnote).foregroundStyle(.secondary)
                    }
                    if node.text("type") != "trigger" {
                        Button(canEdit ? "Edit step" : "View settings", systemImage: canEdit ? "pencil" : "eye") { perform(.edit(id)) }
                    }
                }
                ForEach(graph.ports(id)) { port in
                    Section(port.label) {
                        ForEach(port.targets, id: \.self) { target in
                            HStack {
                                Button(graph.numbered(target, trigger: trigger)) { perform(.select(target)) }
                                    .foregroundStyle(WTheme.ink)
                                Spacer()
                                if canEdit, let edge = graph.edges.first(where: {
                                    $0.text("source") == id && $0.text("when") == port.when && $0.text("target") == target
                                }) {
                                    Button("Remove link", systemImage: "scissors", role: .destructive) { perform(.unlink(edge.recordID)) }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless).frame(width: 44, height: 44)
                                }
                            }
                        }
                        if port.targets.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                        if canEdit, port.tone != .stale {
                            Button("Add a step", systemImage: "plus") { perform(.add(from: id, when: port.when, before: nil)) }
                            if !graph.gotoTargets(from: id, when: port.when).isEmpty {
                                Button("Go to an existing step", systemImage: "arrow.uturn.down") { perform(.connect(from: id, when: port.when)) }
                            }
                        }
                    }
                }
                let incoming = graph.incoming(id)
                if !incoming.isEmpty {
                    Section("Reached from") {
                        ForEach(incoming, id: \.recordID) { edge in
                            Button(graph.numbered(edge.text("source"), trigger: trigger) + " · " + graph.routeLabel(edge)) {
                                perform(.select(edge.text("source")))
                            }
                            .foregroundStyle(WTheme.ink)
                        }
                    }
                }
                if canEdit, node.text("type") != "trigger" {
                    Section {
                        if !AutomationGraph.isSwitch(node) {
                            Button("Duplicate", systemImage: "plus.square.on.square") { perform(.duplicate(id)) }
                        }
                        Button("Delete step", systemImage: "trash", role: .destructive) { perform(.delete(id)) }
                    }
                }
            }
            .navigationTitle("Step")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Step removed", systemImage: "square.dashed")
        }
    }
}

private struct AutomationIssuesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let issues: [AutomationGraph.Issue]
    let graph: AutomationGraph
    let trigger: String
    let open: (String) -> Void

    var body: some View {
        NavigationStack {
            List(issues) { issue in
                Button { open(issue.node) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(graph.numbered(issue.node, trigger: trigger)).font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
                        Label(issue.message, systemImage: issue.blocking ? "exclamationmark.triangle" : "info.circle")
                            .font(.footnote)
                            .foregroundStyle(issue.blocking ? WTheme.warning : WTheme.inkSecondary)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                }
            }
            .navigationTitle("Setup notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Settings

/// Name, trigger, on or off, and the reply filter, applied as one undoable change.
private struct AutomationSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let draft: AutomationDraft
    @State private var name: String
    @State private var trigger: String
    @State private var enabled: Bool
    @State private var filter: WorkspaceDocument

    init(draft: AutomationDraft) {
        self.draft = draft
        _name = State(initialValue: draft.current.name)
        _trigger = State(initialValue: draft.current.trigger)
        _enabled = State(initialValue: draft.current.enabled)
        _filter = State(initialValue: draft.current.filter)
    }

    private var triggers: [String] {
        AutomationVocabulary.triggers.contains(trigger) ? AutomationVocabulary.triggers : AutomationVocabulary.triggers + [trigger]
    }

    private var changedTriggerWarning: String? {
        guard trigger != draft.current.trigger else { return nil }
        let labelSteps = draft.current.graph.nodes.contains { $0.text("action") == "warmbly.label_email" }
        if labelSteps && !AutomationVocabulary.carriesThread(trigger) { return "Conversation labels only work with Prospect replies." }
        if draft.current.graph.nodes.contains(where: { $0.text("type") == "condition" }) {
            return "Conditions keep their settings. Check that the fields they test exist for the new trigger."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                } header: {
                    Text("Name")
                }
                Section {
                    Picker("When", selection: $trigger) {
                        ForEach(triggers, id: \.self) { Text(AutomationVocabulary.triggerLabel($0)).tag($0) }
                    }
                    if let hint = AutomationVocabulary.triggerHint(trigger) { Text(hint).font(.footnote).foregroundStyle(.secondary) }
                    if let warning = changedTriggerWarning { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning).font(.footnote) }
                } header: {
                    Text("Trigger")
                }
                if AutomationVocabulary.supportsIntentFilter(trigger) || !filter.isEmpty {
                    Section {
                        WorkspaceChecks(title: "Reply intents", options: AutomationVocabulary.replyIntents, selected: Binding(
                            get: { filter.strings("intents") },
                            set: { filter["intents"] = $0.isEmpty ? nil : .strings($0) }
                        ))
                        let confidence = Binding<Double>(get: { Double(filter.text("min_confidence")) ?? 0 },
                                                         set: { filter["min_confidence"] = $0 <= 0 ? nil : .number(Decimal(($0 * 100).rounded() / 100)) })
                        LabeledContent("Minimum confidence", value: confidence.wrappedValue <= 0 ? "Any" : "\(Int((confidence.wrappedValue * 100).rounded()))%")
                        Slider(value: confidence, in: 0...1, step: 0.05) { Text("Minimum confidence") }
                    } header: {
                        Text("Only for these replies")
                    } footer: {
                        Text("Applies before any step. Leave it empty to run on every reply.")
                    }
                }
                Section {
                    Toggle("On", isOn: $enabled)
                } footer: {
                    Text(enabled ? "Runs for every matching event once saved." : "Saved as a draft. Nothing runs until you turn it on.")
                }
                if trigger == "inbound.webhook" {
                    if draft.inboundURL.isEmpty || draft.current.trigger != "inbound.webhook" {
                        Section("Inbound webhook") {
                            Text("Save with this trigger to get the private URL another system posts JSON to.").foregroundStyle(.secondary)
                        }
                    } else {
                        AutomationInboundURLSection(path: draft.inboundURL)
                    }
                }
            }
            .navigationTitle("Automation settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        draft.commit { snapshot in
                            snapshot.name = name
                            snapshot.trigger = trigger
                            snapshot.enabled = enabled
                            snapshot.filter = filter
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}
