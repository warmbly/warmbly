import SwiftUI

/// Reading needs settings or integrations access; changing one is a settings action, because a flow runs as the workspace.
struct AutomationsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var search = ""
    @State private var filter = "all"
    @State private var action = WorkspaceAction()
    @State private var pending: PendingChange?

    fileprivate enum PendingChange: Identifiable {
        case enable(WorkspaceDocument)
        case delete(WorkspaceDocument)
        var id: String {
            switch self {
            case .enable(let flow): "enable:" + flow.recordID
            case .delete(let flow): "delete:" + flow.recordID
            }
        }
    }

    private var canEdit: Bool { env.session.canAct(.manageSettings) }

    var body: some View {
        WorkspaceScreen("Automations", .init("automations", key: "automations"), header: {
            if canEdit {
                Section {
                    Menu {
                        NavigationLink { AutomationEditor(flow: AutomationDraft.blank) } label: {
                            Label("Start from scratch", systemImage: "square.dashed")
                        }
                        Section("Templates") {
                            ForEach(AutomationVocabulary.templates) { template in
                                NavigationLink { AutomationEditor(flow: Self.flow(from: template)) } label: {
                                    Label(template.name, systemImage: AutomationVocabulary.triggerSymbol(template.trigger))
                                }
                            }
                        }
                    } label: {
                        Label("New automation", systemImage: "plus").frame(minHeight: 44)
                    }
                }
            }
        }) { page, load in
            let rows = page.rows.filter { row in
                (filter == "all" || row.flag("enabled") == (filter == "on"))
                    && (search.isEmpty || row.displayTitle.localizedCaseInsensitiveContains(search)
                        || AutomationVocabulary.triggerLabel(row.text("trigger_event")).localizedCaseInsensitiveContains(search))
            }
            if page.rows.isEmpty {
                onboarding
            } else {
                Section {
                    Picker("Show", selection: $filter) {
                        Text("All").tag("all")
                        Text("On").tag("on")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    WorkspaceRows(rows, empty: "No matching automations.") { row in
                        NavigationLink { AutomationDetailView(id: row.recordID) } label: { AutomationRow(flow: row) }
                            .contextMenu { rowMenu(row) }
                            .swipeActions(edge: .trailing) {
                                if canEdit {
                                    Button("Delete", systemImage: "trash", role: .destructive) { pending = .delete(row) }
                                }
                            }
                            .swipeActions(edge: .leading) {
                                if canEdit {
                                    Button(row.flag("enabled") ? "Turn off" : "Turn on",
                                           systemImage: row.flag("enabled") ? "pause.circle" : "play.circle") { toggle(row) }
                                        .tint(row.flag("enabled") ? WTheme.paused : WTheme.positive)
                                }
                            }
                    }
                }
            }
            Color.clear.frame(height: 0)
                .listRowBackground(Color.clear)
                .onChange(of: env.realtime.pulse(for: .automations)) { load.reload() }
        }
        .searchable(text: $search, prompt: "Search automations")
        .confirmationDialog(pendingTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { change in
            switch change {
            case .enable(let flow):
                Button("Turn on") { setEnabled(flow, true) }
            case .delete(let flow):
                Button("Delete automation", role: .destructive) { delete(flow) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            switch change {
            case .enable: Text("It will act on every matching event in this workspace.")
            case .delete: Text("Its run history goes with it. A campaign step that runs it has to be removed first.")
            }
        }
        .workspaceAction(action)
    }

    private var pendingTitle: String {
        switch pending {
        case .enable(let flow): "Turn on \(flow.displayTitle)?"
        case .delete(let flow): "Delete \(flow.displayTitle)?"
        case nil: ""
        }
    }

    private var onboarding: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.title2).foregroundStyle(WTheme.accentDeep)
                    .accessibilityHidden(true)
                Text("Automate what happens next").font(.headline)
                Text("When something happens in Warmbly, like a reply or a booked meeting, an automation can label the contact, open a deal, notify Slack or update your CRM.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            if canEdit {
                ForEach(AutomationVocabulary.templates) { template in
                    NavigationLink { AutomationEditor(flow: Self.flow(from: template)) } label: {
                        WorkspaceRow(template.name, template.summary, symbol: AutomationVocabulary.triggerSymbol(template.trigger))
                    }
                }
            } else {
                Text("Ask a workspace admin to create one.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func rowMenu(_ row: WorkspaceDocument) -> some View {
        NavigationLink { AutomationDetailView(id: row.recordID) } label: { Label("Open", systemImage: "arrow.up.right") }
        if canEdit {
            NavigationLink { AutomationEditor(id: row.recordID) } label: { Label("Edit flow", systemImage: "pencil") }
            Button(row.flag("enabled") ? "Turn off" : "Turn on", systemImage: row.flag("enabled") ? "pause.circle" : "play.circle") { toggle(row) }
            Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(row) }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { pending = .delete(row) }
        }
    }

    static func flow(from template: AutomationVocabulary.Template) -> WorkspaceDocument {
        ["name": .string(template.name), "enabled": .bool(false), "trigger_event": .string(template.trigger), "graph": .object(template.graph)]
    }

    private func toggle(_ row: WorkspaceDocument) {
        if row.flag("enabled") { setEnabled(row, false) } else { pending = .enable(row) }
    }

    private func setEnabled(_ row: WorkspaceDocument, _ enabled: Bool) {
        let reviewed = row.text("updated_at")
        action.run({ try await AutomationWrites.setEnabled(env.api, env.aiConsent, id: row.recordID, enabled, reviewed: reviewed) }, in: env.session.currentOrgID)
    }

    private func duplicate(_ row: WorkspaceDocument) {
        action.run({
            let fresh: WorkspaceValue = try await env.api.get("automations/\(row.recordID)")
            var body = fresh.record.object("automation").only(["name", "trigger_event", "filter", "graph"])
            body["name"] = .string("Copy of " + row.displayTitle)
            body["enabled"] = .bool(false)
            try await env.api.change(.post, "automations", body)
            action.notice = "Duplicated as a draft that is off."
        }, in: env.session.currentOrgID)
    }

    private func delete(_ row: WorkspaceDocument) {
        action.run({ try await env.api.change(.delete, "automations/\(row.recordID)") }, in: env.session.currentOrgID)
    }
}

/// Server writes that act on a whole automation outside the builder.
enum AutomationWrites {
    /// Re-sends the latest saved copy with the switch; turning on refuses a version newer than `reviewed` (its `updated_at`).
    @MainActor
    static func setEnabled(_ api: APIClient, _ consent: AIConsent, id: String, _ enabled: Bool, reviewed: String = "") async throws {
        let fresh: WorkspaceValue = try await api.get("automations/\(id)")
        let flow = fresh.record.object("automation")
        guard !flow.isEmpty else { throw WorkspaceIssue("This automation no longer exists.") }
        if enabled, !reviewed.isEmpty, flow.text("updated_at") != reviewed {
            throw WorkspaceIssue("This automation was saved again since you looked at it, so it wasn’t turned on. Review the latest version, then turn it on.")
        }
        if enabled {
            let graph = AutomationGraph(flow.object("graph"))
            if let first = graph.issues(trigger: flow.text("trigger_event")).first(where: \.blocking) {
                throw WorkspaceIssue("Finish setting up this flow before turning it on. \(first.message)")
            }
            if !graph.aiSteps().isEmpty { try await consent.require() }
        }
        var body = flow.only(["name", "trigger_event", "filter", "graph"])
        body["enabled"] = .bool(enabled)
        try await api.change(.patch, "automations/\(id)", body)
    }
}

private struct AutomationRow: View {
    let flow: WorkspaceDocument

    var body: some View {
        let enabled = flow.flag("enabled")
        let steps = flow.object("graph").rows("nodes").filter { $0.text("type") != "trigger" }.count
        HStack(spacing: 12) {
            Image(systemName: AutomationVocabulary.triggerSymbol(flow.text("trigger_event")))
                .font(.body.weight(.medium))
                .foregroundStyle(enabled ? WTheme.accentDeep : WTheme.inkSecondary)
                .frame(width: 34, height: 34)
                .background((enabled ? WTheme.accentDeep : WTheme.inkSecondary).opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(flow.displayTitle.isEmpty ? "Automation" : flow.displayTitle).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                Text(AutomationVocabulary.triggerLabel(flow.text("trigger_event")) + " · \(steps) \(steps == 1 ? "step" : "steps")")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
            Spacer(minLength: 4)
            StatusPill(text: enabled ? "On" : "Off", tone: enabled ? .emerald : .slate)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Detail

/// One automation by id with its activity and builder entry; the stable target for shortcuts from Integrations, Remie, search and notifications.
struct AutomationDetailView: View {
    let id: String

    init(id: String) { self.id = id }

    var body: some View {
        AutomationLoaderPage(id: id)
    }
}

private struct AutomationLoaderPage: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var testing = false
    /// The saved version shown when Turn on was asked; only that version is turned on.
    @State private var enabling: String?
    @State private var confirmDelete = false
    @State private var action = WorkspaceAction()

    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    private var canTest: Bool { env.session.canAct(.manageSettings) || env.session.canAct(.useIntegrations) }

    var body: some View {
        // Only a well-formed read of this exact automation is shown and shared for presence.
        let record = WorkspaceRecord.nested("automation", key: "automation", id: id, presence: "automation:\(id)", valid: Self.wellFormed)
        WorkspaceScreen("Automation", .init("automations/\(id)"), record: record) { page, load in
            let flow = page.root.object("automation")
            let graph = AutomationGraph(flow.object("graph"))
            let trigger = flow.text("trigger_event")
            let blocking = graph.issues(trigger: trigger).filter(\.blocking)
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        StatusPill(text: flow.flag("enabled") ? "On" : "Off", tone: flow.flag("enabled") ? .emerald : .slate)
                        Spacer()
                        ResourceViewers(resource: "automation:\(id)")
                    }
                    Text(flow.displayTitle.isEmpty ? "Automation" : flow.displayTitle).font(.title3.weight(.semibold))
                    Label(AutomationVocabulary.triggerLabel(trigger), systemImage: AutomationVocabulary.triggerSymbol(trigger))
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("\(graph.steps.count) \(graph.steps.count == 1 ? "step" : "steps")").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                if let first = blocking.first {
                    Label("Needs setup: \(first.message)", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning).font(.footnote)
                }
                NavigationLink {
                    AutomationEditor(flow: flow)
                } label: {
                    Label(canEdit ? "Open the builder" : "View the flow", systemImage: "point.3.connected.trianglepath.dotted")
                }
                if canEdit {
                    Toggle("On", isOn: Binding(get: { flow.flag("enabled") }, set: { on in
                        if on { enabling = flow.text("updated_at") } else { setEnabled(false) }
                    }))
                    .disabled(action.busy)
                }
                if canTest {
                    Button("Test run", systemImage: "play") { testing = true }
                }
            }
            AutomationRecentRuns(id: id, graph: graph, trigger: trigger)
            Section("Flow") {
                ForEach(graph.order, id: \.self) { stepID in
                    if let node = graph.node(stepID) {
                        let next = graph.ports(stepID).flatMap { port in port.targets.map { port.label + " → " + graph.numbered($0, trigger: trigger) } }
                        WorkspaceRow(graph.numbered(stepID, trigger: trigger), next.joined(separator: "\n"),
                                     symbol: graph.symbol(node, trigger: trigger), color: graph.tone(node).color)
                    }
                }
            }
            if canEdit, !flow.text("inbound_url").isEmpty {
                AutomationInboundURLSection(path: flow.text("inbound_url"))
            }
            if canEdit {
                Section {
                    Button("Delete automation", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
            Color.clear.frame(height: 0).listRowBackground(Color.clear)
                .onChange(of: env.realtime.pulse(for: .automations)) { load.reload() }
        }
        .sheet(isPresented: $testing) {
            AutomationTestRun(id: id, canSave: false) { _ in testing = false }
        }
        .confirmationDialog("Turn on this automation?", isPresented: Binding(get: { enabling != nil }, set: { if !$0 { enabling = nil } }),
                            titleVisibility: .visible, presenting: enabling) { reviewed in
            Button("Turn on") { setEnabled(true, reviewed: reviewed) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It will act on every matching event in this workspace. AI steps are charged each time they run.")
        }
        .confirmationDialog("Delete this automation?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete automation", role: .destructive) {
                action.run({
                    try await env.api.change(.delete, "automations/\(id)")
                    dismiss()
                }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its run history goes with it. A campaign step that runs it has to be removed first.")
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { dismiss() }
    }

    private func setEnabled(_ enabled: Bool, reviewed: String = "") {
        action.run({ try await AutomationWrites.setEnabled(env.api, env.aiConsent, id: id, enabled, reviewed: reviewed) }, in: env.session.currentOrgID)
    }

    /// The graph is an object whose nodes and edges are lists (Go writes an empty one as null), never read as an empty flow otherwise.
    nonisolated static func wellFormed(_ flow: WorkspaceDocument) -> Bool {
        guard case .object(let graph) = flow["graph"] else { return false }
        return ["nodes", "edges"].allSatisfy { key in
            switch graph[key] {
            case nil, .null: true
            case .array(let items): items.allSatisfy { if case .object = $0 { true } else { false } }
            default: false
            }
        }
    }
}

private struct AutomationRecentRuns: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    let graph: AutomationGraph
    let trigger: String
    @State private var runs: [WorkspaceDocument]?

    var body: some View {
        Section {
            if let runs {
                AutomationRunMetrics(runs: runs)
                ForEach(Array(runs.prefix(3).enumerated()), id: \.offset) { _, run in
                    HStack {
                        StatusPill(text: AutomationRunFormat.statusLabel(run.text("status")), tone: AutomationRunFormat.statusTone(run.text("status")))
                        Spacer()
                        if let date = AutomationRunFormat.date(run.text("started_at")) {
                            Text(date, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            NavigationLink("All runs") { AutomationRunHistory(id: id, graph: graph, trigger: trigger) }
        } header: {
            Text("Recent activity")
        }
        .task(id: env.realtime.pulse(for: .automations)) {
            let page: WorkspaceValue? = try? await env.api.get("automations/\(id)/runs", query: ["limit": "50"])
            runs = page?.record.rows("runs") ?? runs ?? []
        }
    }
}

/// The private inbound URL: hidden until revealed, masked in the background, copied as an expiring device-only secret.
struct AutomationInboundURLSection: View {
    let path: String
    @State private var reveal = false

    init(path: String) {
        self.path = path
    }

    /// The server returns a path on the API origin; an absolute URL is used as given.
    static func address(_ path: String) -> String {
        if path.lowercased().hasPrefix("https://") || path.lowercased().hasPrefix("http://") { return path }
        var origin = AppConfig.serverOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        while origin.hasSuffix("/") { origin.removeLast() }
        return origin + (path.hasPrefix("/") ? path : "/" + path)
    }

    var body: some View {
        Section {
            if reveal {
                SensitiveValueText(value: Self.address(path)).font(.footnote.monospaced())
                Button("Copy URL", systemImage: "doc.on.doc") { DevClipboard.copy(Self.address(path), secret: true) }
                Button("Hide", systemImage: "eye.slash") { reveal = false }
            } else {
                Button("Show the inbound URL", systemImage: "eye") { reveal = true }
            }
        } header: {
            Text("Inbound webhook")
        } footer: {
            Text("Anyone with this URL can start the automation with any JSON body. Share it only with the system that sends events. A copy leaves the clipboard after two minutes.")
        }
        .onChange(of: path) { reveal = false }
    }
}
