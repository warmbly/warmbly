import SwiftUI

/// The flow as an ordered list with the canvas's editing, for VoiceOver, Switch Control and one-handed use.
struct AutomationStepList: View {
    let graph: AutomationGraph
    let trigger: String
    let canEdit: Bool
    let selection: String?
    var trace: [String: String] = [:]
    let perform: (AutomationIntent) -> Void

    var body: some View {
        List {
            ForEach(graph.order, id: \.self) { id in
                if let node = graph.node(id) { section(node) }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func section(_ node: WorkspaceDocument) -> some View {
        let id = node.recordID
        let issue = graph.issue(node, trigger: trigger)
        let detached = !graph.reachable.contains(id)
        return Section {
            Button {
                perform(node.text("type") == "trigger" ? .select(id) : .edit(id))
            } label: {
                HStack(spacing: 12) {
                    let tone = graph.tone(node)
                    Image(systemName: graph.symbol(node, trigger: trigger))
                        .foregroundStyle(tone.color)
                        .frame(width: 34, height: 34)
                        .background(tone.background, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(graph.kindLabel(node).uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                        Text(graph.title(node, trigger: trigger)).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                        if let issue {
                            Label(issue, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(WTheme.warning)
                        } else if detached {
                            Label("Nothing leads here yet", systemImage: "link.badge.plus").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                        if let status = trace[id] {
                            Text("Test: " + status.replacingOccurrences(of: "_", with: " ")).font(.footnote)
                                .foregroundStyle(status == "error" ? WTheme.negative : WTheme.positive)
                        }
                    }
                    Spacer(minLength: 0)
                    if node.text("type") != "trigger" {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(selection == id ? WTheme.accentSoft : nil)
            .accessibilityAddTraits(selection == id ? .isSelected : [])
            .swipeActions(edge: .trailing) {
                if canEdit, node.text("type") != "trigger" {
                    Button("Delete", systemImage: "trash", role: .destructive) { perform(.delete(id)) }
                    if !AutomationGraph.isSwitch(node) {
                        Button("Duplicate", systemImage: "plus.square.on.square") { perform(.duplicate(id)) }.tint(WTheme.accentDeep)
                    }
                }
            }
            .contextMenu { StepMenuItems(graph: graph, id: id, canEdit: canEdit, perform: perform) }
            ForEach(graph.ports(id)) { port in
                portRows(node, port)
            }
        } header: {
            if let number = graph.number(id), number > 0 { Text("Step \(number)") } else { Text("Trigger") }
        }
    }

    @ViewBuilder private func portRows(_ node: WorkspaceDocument, _ port: AutomationGraph.Port) -> some View {
        let id = node.recordID
        ForEach(port.targets, id: \.self) { target in
            let edge = graph.edges.first { $0.text("source") == id && $0.text("when") == port.when && $0.text("target") == target }
            HStack(spacing: 8) {
                Text(port.label).font(.subheadline.weight(.medium)).foregroundStyle(color(port.tone))
                Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(graph.numbered(target, trigger: trigger)).font(.subheadline).foregroundStyle(WTheme.ink).lineLimit(2)
                Spacer(minLength: 0)
                if canEdit, let edge {
                    Menu {
                        Button("Insert a step before it", systemImage: "plus") { perform(.add(from: id, when: port.when, before: target)) }
                        Button("Remove this link", systemImage: "scissors", role: .destructive) { perform(.unlink(edge.recordID)) }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Options for the \(port.label) link")
                }
            }
            .accessibilityElement(children: .combine)
            .swipeActions(edge: .trailing) {
                if canEdit, let edge {
                    Button("Unlink", systemImage: "scissors", role: .destructive) { perform(.unlink(edge.recordID)) }
                }
            }
        }
        if canEdit, port.tone != .stale {
            Menu {
                Button("New step", systemImage: "plus") { perform(.add(from: id, when: port.when, before: nil)) }
                if !graph.gotoTargets(from: id, when: port.when).isEmpty {
                    Button("Go to an existing step", systemImage: "arrow.uturn.down") { perform(.connect(from: id, when: port.when)) }
                }
            } label: {
                Label(port.targets.isEmpty ? "Add on \(port.label)" : "Add another on \(port.label)", systemImage: "plus.circle")
                    .font(.subheadline)
                    .foregroundStyle(color(port.tone))
                    .frame(minHeight: 36)
            }
        }
    }

    private func color(_ tone: AutomationGraph.PortTone) -> Color {
        switch tone {
        case .yes: WTheme.positive
        case .no: WTheme.inkSecondary
        case .error, .stale: WTheme.negative
        case .branch: Tone.indigo.color
        case .plain: WTheme.accentDeep
        }
    }
}

/// The actions for one step, shared by the list's context menu and the selection bar.
struct StepMenuItems: View {
    let graph: AutomationGraph
    let id: String
    let canEdit: Bool
    let perform: (AutomationIntent) -> Void

    var body: some View {
        if let node = graph.node(id) {
            if node.text("type") != "trigger" {
                Button(canEdit ? "Edit" : "View settings", systemImage: canEdit ? "pencil" : "eye") { perform(.edit(id)) }
            }
            if canEdit {
                let ports = graph.ports(id)
                if !ports.isEmpty {
                    Menu("Add a step", systemImage: "plus") {
                        ForEach(ports) { port in
                            Button(port.label) { perform(.add(from: id, when: port.when, before: nil)) }
                        }
                    }
                    let connectable = ports.filter { !graph.gotoTargets(from: id, when: $0.when).isEmpty }
                    if !connectable.isEmpty {
                        Menu("Go to an existing step", systemImage: "arrow.uturn.down") {
                            ForEach(connectable) { port in
                                Button(port.label) { perform(.connect(from: id, when: port.when)) }
                            }
                        }
                    }
                }
                let links = graph.outgoing(id)
                if !links.isEmpty {
                    Menu("Remove a link", systemImage: "scissors") {
                        ForEach(links, id: \.recordID) { edge in
                            Button(graph.routeLabel(edge) + " → " + graph.numbered(edge.text("target")), role: .destructive) {
                                perform(.unlink(edge.recordID))
                            }
                        }
                    }
                }
                if node.text("type") != "trigger" {
                    if !AutomationGraph.isSwitch(node) {
                        Button("Duplicate", systemImage: "plus.square.on.square") { perform(.duplicate(id)) }
                    }
                    Divider()
                    Button("Delete step", systemImage: "trash", role: .destructive) { perform(.delete(id)) }
                }
            }
        }
    }
}

/// What a new step on a path becomes.
enum AutomationStepChoice: Hashable {
    case condition, stop
    case native(String)
    case integration(connection: String, action: String)
    case goto(String)
}

struct AutomationStepPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env
    let graph: AutomationGraph
    let source: String
    let when: String
    let trigger: String
    let connections: [WorkspaceDocument]
    let pick: (AutomationStepChoice) -> Void
    @State private var search = ""

    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }

    private var portLabel: String { graph.ports(source).first { $0.when == when }?.label ?? "Next" }

    var body: some View {
        NavigationStack {
            List {
                Section("Logic") {
                    if matches("Condition if branch") {
                        row("Condition", "Split the path into Yes and No.", "arrow.triangle.branch", .amber) { choose(.condition) }
                    }
                    if matches("Stop end") {
                        row("Stop", "End this path here.", "stop.circle", .slate) { choose(.stop) }
                    }
                }
                let natives = AutomationVocabulary.nativeActions.filter {
                    (!AutomationVocabulary.isAI($0) || env.session.can(.useAI)) && matches(AutomationVocabulary.actionLabel($0))
                }
                if !natives.isEmpty {
                    Section("Warmbly") {
                        ForEach(natives, id: \.self) { action in
                            row(AutomationVocabulary.actionLabel(action), AutomationVocabulary.actionDescriptions[action] ?? "",
                                AutomationVocabulary.actionSymbol(action), AutomationVocabulary.actionTone(action)) { choose(.native(action)) }
                        }
                    }
                }
                let usable = connections.filter { ["connected", "degraded"].contains($0.text("status")) }
                let integrationRows = usable.flatMap { connection in
                    (AutomationVocabulary.providerActions[connection.text("provider")] ?? []).map { (connection, $0) }
                }.filter { matches(AutomationNodeEditor.connectionLabel($0.0) + " " + AutomationVocabulary.actionLabel($0.1)) }
                Section {
                    ForEach(integrationRows, id: \.1) { connection, action in
                        row(AutomationVocabulary.actionLabel(action), AutomationNodeEditor.connectionLabel(connection),
                            AutomationVocabulary.actionSymbol(action), AutomationVocabulary.actionTone(action)) {
                            choose(.integration(connection: connection.recordID, action: action))
                        }
                    }
                    if integrationRows.isEmpty && search.isEmpty {
                        Text("Connect Slack, a CRM, Clay or a webhook in Integrations to use it here.").font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Integrations")
                }
                let gotos = graph.gotoTargets(from: source, when: when).filter { matches(graph.title($0, trigger: trigger)) }
                if !gotos.isEmpty {
                    Section {
                        ForEach(gotos, id: \.recordID) { target in
                            row(graph.numbered(target.recordID, trigger: trigger), "Continue into a step that already exists.",
                                "arrow.uturn.down", .slate) { choose(.goto(target.recordID)) }
                        }
                    } header: {
                        Text("Go to an existing step")
                    }
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search steps")
            .navigationTitle("Add on \(portLabel)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func choose(_ choice: AutomationStepChoice) {
        dismiss()
        pick(choice)
    }

    private func row(_ title: String, _ detail: String, _ symbol: String, _ tone: Tone, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(tone.color)
                    .frame(width: 34, height: 34)
                    .background(tone.background, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(WTheme.ink)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}
