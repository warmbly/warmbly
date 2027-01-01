import SwiftUI

/// The CRM hub: boards, bulk tools and setup, with which CRM the workspace runs on and when its connection needs attention.
struct CRMWorkspaceView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var board: Board?
    @State private var settings: CRMSettingsSummary?
    private enum Board: String, Identifiable {
        case deals, tasks, meetings
        var id: String { rawValue }
    }

    var body: some View {
        List {
            if let settings, settings.isExternal {
                Section {
                    WorkspaceRow("Runs on \(CRMProviderName.label(settings.provider))",
                                 settings.needsReconnect ? "The connection needs to be reconnected before records sync." : "Pipelines, deals and tasks come from \(CRMProviderName.label(settings.provider)).",
                                 symbol: settings.needsReconnect ? "exclamationmark.triangle.fill" : "link",
                                 color: settings.needsReconnect ? WTheme.warning : WTheme.accentDeep)
                }
            }
            Section {
                Button { board = .deals } label: { WorkspaceRow("Deals", "Pipeline board, stages and outcomes", symbol: "briefcase") }
                Button { board = .tasks } label: { WorkspaceRow("Tasks", "What is due today, overdue and next", symbol: "checklist") }
                Button { board = .meetings } label: { WorkspaceRow("Meetings", "Agenda, bookings and calls logged by hand", symbol: "calendar") }
            } header: {
                Text("Sales")
            }
            Section {
                NavigationLink { CRMRecords(kind: .deals) } label: {
                    WorkspaceRow("Find deals", "Filter by owner, campaign, value and dates", symbol: "line.3.horizontal.decrease.circle")
                }
                NavigationLink { CRMRecords(kind: .tasks) } label: {
                    WorkspaceRow(env.session.canAct(.manageContacts) ? "Find and update tasks" : "Find tasks",
                                 env.session.canAct(.manageContacts) ? "Filter, then change or delete many at once" : "Filter by assignee, team, type and due date",
                                 symbol: "checklist.checked")
                }
            } header: {
                Text(env.session.canAct(.manageContacts) ? "Filters and bulk changes" : "Filters")
            }
            Section("Setup") {
                NavigationLink("Pipelines and stages") { PipelinesView() }
                NavigationLink("Task types") { TaskTypesView() }
                NavigationLink("CRM provider and sync") { CRMProviderView() }
            }
        }
        .navigationTitle("CRM")
        .fullScreenCover(item: $board) { selection in
            switch selection {
            case .deals: CRMDealsView()
            case .tasks: CRMTasksView()
            case .meetings: CRMMeetingsView()
            }
        }
        .task(id: env.session.currentOrgID) {
            settings = try? await env.api.get("crm/settings")
        }
    }
}

/// Which CRM runs the workspace's pipelines, read for one member and workspace; nothing native is offered until it is known.
private enum CRMPipelineMode: Equatable {
    case loading
    case native
    case external(String)
    case failed(String)

    var terms: CRMProviderTerms? { if case .external(let id) = self { CRMProviderTerms(id: id) } else { nil } }
}

private enum CRMStageFacts {
    /// The provider's deal probability, stored 0 to 1 (a provider reporting 0 to 100 is shown as is).
    static func probability(_ stage: WorkspaceDocument) -> String? {
        guard case .number(let raw)? = stage["probability"] else { return nil }
        let value = NSDecimalNumber(decimal: raw).doubleValue
        guard value.isFinite else { return nil }
        return "\(Int((value <= 1 ? value * 100 : value).rounded()))%"
    }

    static func outcome(_ stage: WorkspaceDocument) -> String? {
        guard stage.flag("closed") else { return nil }
        return stage.flag("won") ? "Closed won" : "Closed lost"
    }

    static func ordered(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        rows.enumerated().sorted { ($0.element.int("position"), $0.offset) < ($1.element.int("position"), $1.offset) }.map(\.element)
    }

    static func synced(_ external: WorkspaceDocument) -> String? {
        let raw = external.text("synced_at")
        guard !raw.isEmpty, let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw)),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date.formatted(.relative(presentation: .named))
    }

    static func summary(_ stage: WorkspaceDocument) -> String {
        [outcome(stage), probability(stage).map { "\($0) probability" }].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct PipelinesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var mode: CRMPipelineMode = .loading
    @State private var modeOwner: WorkspaceOwner?

    var body: some View {
        let owner = env.session.workspaceOwner
        let current = modeOwner == owner && !env.session.isSwitchingOrganization ? mode : .loading
        WorkspaceScreen("Pipelines", .init("crm/pipelines")) {
            switch current {
            case .loading:
                Section { LabeledContent("Checking which CRM runs this workspace") { ProgressView() } }
            case .failed(let issue):
                Section {
                    Label("Couldn\u{2019}t confirm which CRM runs this workspace: \(issue)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                    Button("Try again") { Task { await readMode(owner) } }
                } footer: {
                    Text("Creating pipelines is unavailable until this is confirmed.")
                }
            case .external(let id):
                let terms = CRMProviderTerms(id: id)
                Section {
                    WorkspaceRow("Pipelines from \(terms.name)", "Edit pipelines and stages in \(terms.name). Changes sync here.", symbol: "link")
                }
            case .native:
                EmptyView()
            }
        } content: { page, _ in
            let rows = CRMStageFacts.ordered(page.rows)
            let mirrored = rows.contains { !$0.object("external").isEmpty }
            if current == .native && !mirrored && env.session.canAct(.manageContacts) {
                NavigationLink("New pipeline") { PipelineEditor() }
            }
            if let terms = current.terms, rows.isEmpty {
                Text("\(terms.name) has no deal pipelines for this workspace yet.").foregroundStyle(.secondary)
            } else {
                WorkspaceRows(rows, empty: "No pipelines.") { row in
                    let external = row.object("external")
                    let subtitle = external.isEmpty ? "" : [CRMProviderName.label(external.text("provider")),
                                                            CRMStageFacts.synced(external).map { "synced \($0)" }]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    NavigationLink { PipelineDetails(id: row.recordID, mode: current) } label: {
                        WorkspaceRow(row.displayTitle, subtitle, value: row.rows("stages").count == 1 ? "1 stage" : "\(row.rows("stages").count) stages")
                    }
                }
            }
        }
        .task(id: owner) { await readMode(owner) }
    }

    private func readMode(_ owner: WorkspaceOwner?) async {
        if modeOwner != owner { mode = .loading }
        do {
            let settings: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("crm/settings") }
            guard owner == env.session.workspaceOwner else { return }
            let provider = settings.text("provider", "native")
            mode = CRMProviderName.isExternal(provider) ? .external(provider) : .native
        } catch is CancellationError {
            return
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            mode = .failed(error.localizedDescription)
        }
        modeOwner = owner
    }
}

private struct PipelineEditor: View {
    @Environment(AppEnvironment.self) private var env
    @State private var data: WorkspaceDocument = [:]
    var body: some View {
        WorkspaceEditor("New pipeline", valid: !data.text("name").trimmedField.isEmpty && !data.rows("stages").isEmpty) {
            let org = env.session.currentOrgID
            try await env.api.change(.post, "crm/pipelines", data)
            LiveSignal.send(env, LiveCRMPatch.pipelines, LiveCRMPatch.pipelineChange, orgID: org)
        } content: {
            TextField("Pipeline name", text: $data.string("name"))
            Section("Stages in order") {
                OrderedFields("stage", rows: $data.rows("stages"), initial: { ["color": .string("#4274EA")] },
                              validate: { !$0.text("name").trimmedField.isEmpty }) { stage in
                    TextField("Name", text: stage.string("name"))
                    WorkspaceColorPicker(title: "Color", hex: stage.string("color"))
                }
            }
        }
    }
}

private struct PipelineDetails: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    let mode: CRMPipelineMode

    var body: some View {
        let path = "crm/pipelines/\(id)"
        WorkspaceScreen("Pipeline", .init(path, key: "stages")) { page, load in
            let row = page.root
            let external = row.object("external")
            let terms = external.isEmpty ? nil : CRMProviderTerms(id: external.text("provider"))
            let manage = env.session.canAct(.manageContacts) && external.isEmpty && mode == .native
            let org = env.session.currentOrgID
            // Teammates' deal boards and pipeline lists refetch after an accepted pipeline or stage write.
            let changed: () -> Void = {
                LiveSignal.send(env, LiveCRMPatch.pipelines, LiveCRMPatch.pipelineChange, orgID: org)
                load.reload()
            }
            Section(row.displayTitle) {
                NavigationLink("View deals") { CRMRecords(kind: .deals, filter: ["pipeline_ids": .strings([id])]) }
                if manage {
                    NavigationLink("Rename pipeline") {
                        WorkspaceForm("Pipeline", method: .patch, path: path, initial: row, fields: [.init("name", "Name", required: true)]) { _ in changed() }
                    }
                    NavigationLink("New stage") { CRMNamedColor(title: "Stage", path: "\(path)/stages", saved: changed) }
                } else if let terms {
                    if !external.text("owner_name").isEmpty { LabeledContent("Owner in \(terms.name)", value: external.text("owner_name")) }
                    if let synced = CRMStageFacts.synced(external) { LabeledContent("Last synced", value: synced) }
                    if let url = terms.recordURL(external.text("url")) {
                        Link(destination: url) { Label("Edit in \(terms.name)", systemImage: "arrow.up.right.square") }
                    }
                    Text("Stages, order, probability and outcomes are managed in \(terms.name).").font(.footnote).foregroundStyle(.secondary)
                } else if mode != .native {
                    Text("Changes are unavailable until the workspace\u{2019}s CRM is confirmed.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Stages") {
                let stages = CRMStageFacts.ordered(page.rows)
                if stages.isEmpty, let terms {
                    Text("This pipeline has no deal stages in \(terms.name).").foregroundStyle(.secondary)
                } else {
                    WorkspaceRows(stages, empty: "No stages.") { stage in
                        let stagePath = "\(path)/stages/\(stage.recordID)"
                        DisclosureGroup {
                            NavigationLink("View deals in stage") {
                                CRMRecords(kind: .deals, filter: ["pipeline_ids": .strings([id]), "stage_ids": .strings([stage.recordID])])
                            }
                            if manage {
                                NavigationLink("Edit stage") { CRMNamedColor(title: "Stage", path: stagePath, row: stage, saved: changed) }
                                WorkspaceButton("Delete stage", destructive: true, confirmation: "Delete \(stage.displayTitle)?") {
                                    try await env.api.change(.delete, stagePath)
                                    changed()
                                }
                            }
                        } label: {
                            let deals = stage.int("deal_count")
                            WorkspaceRow(stage.displayTitle, CRMStageFacts.summary(stage), symbol: "circle.fill",
                                         color: WorkspaceColorPicker.color(stage.text("color"), fallback: WTheme.accent),
                                         value: deals == 1 ? "1 deal" : "\(deals) deals")
                        }
                    }
                }
            }
            if manage {
                WorkspaceButton("Delete pipeline", destructive: true, confirmation: "Delete the pipeline “\(row.displayTitle)” and its stages?") {
                    try await env.api.change(.delete, path)
                    LiveSignal.send(env, LiveCRMPatch.pipelines, LiveCRMPatch.pipelineChange, orgID: org)
                    dismiss()
                }
            }
        }
        .crmWorkspaceBound()
    }
}

private struct TaskTypesView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Task types", .init("crm/task-types")) { page, load in
            if env.session.canAct(.manageContacts) {
                NavigationLink("New task type") { CRMNamedColor(title: "Task type", path: "crm/task-types", saved: load.reload) }
            }
            WorkspaceRows(page.rows, empty: "No task types.") { row in
                let path = "crm/task-types/\(row.recordID)"
                if env.session.canAct(.manageContacts) {
                    DisclosureGroup(row.displayTitle) {
                        NavigationLink("Edit task type") { CRMNamedColor(title: "Task type", path: path, row: row, position: true, saved: load.reload) }
                        WorkspaceButton("Delete type", destructive: true, confirmation: "Delete \(row.displayTitle)?") {
                            try await env.api.change(.delete, path)
                            load.reload()
                        }
                    }
                } else { Text(row.displayTitle) }
            }
        }
    }
}

private struct CRMNamedColor: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    let row: WorkspaceDocument
    let position: Bool
    let saved: () -> Void
    @State private var data: WorkspaceDocument

    init(title: String, path: String, row: WorkspaceDocument = [:], position: Bool = false, saved: @escaping () -> Void) {
        self.title = title
        self.path = path
        self.row = row
        self.position = position
        self.saved = saved
        _data = State(initialValue: row.isEmpty ? ["color": .string("#4274EA")] : row.only(position ? ["name", "color", "position"] : ["name", "color"]))
    }

    var body: some View {
        WorkspaceEditor(title, valid: !data.text("name").trimmedField.isEmpty) {
            try await env.api.change(row.isEmpty ? .post : .patch, path, data)
            saved()
        } content: {
            TextField("Name", text: $data.string("name"))
            WorkspaceColorPicker(title: "Color", hex: $data.string("color"))
            if position { WorkspaceFields(data: $data, fields: [.init("position", "Position", .number)]) }
        }
    }
}
