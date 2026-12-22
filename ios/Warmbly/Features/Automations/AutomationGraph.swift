import Foundation

/// The stored flow; nodes and edges stay `WorkspaceDocument`s so unknown fields survive. Mirrors web `automationGraph.ts` and backend validation.
struct AutomationGraph: Equatable, Sendable {
    static let triggerID = "trigger"
    static let switchAction = "warmbly.ai_switch"
    static let casePrefix = "label:"

    private(set) var nodes: [WorkspaceDocument]
    private(set) var edges: [WorkspaceDocument]

    init(_ graph: WorkspaceDocument) {
        var nodes = graph.rows("nodes")
        edges = graph.rows("edges").map { edge in
            var edge = edge
            if edge["when"] == nil || edge["when"] == .null { edge["when"] = .string("") }
            if edge.recordID.isEmpty { edge["id"] = .string(Self.newID()) }
            return edge
        }
        if let index = nodes.firstIndex(where: { $0.text("type") == "trigger" }) {
            if index > 0 { nodes.insert(nodes.remove(at: index), at: 0) }
        } else {
            nodes.insert(["id": .string(Self.triggerID), "type": .string("trigger"), "x": .integer(0), "y": .integer(0)], at: 0)
        }
        self.nodes = nodes
    }

    static func newID() -> String { UUID().uuidString.lowercased() }
    static func caseWhen(_ name: String) -> String { casePrefix + name.trimmedField }

    var document: WorkspaceDocument { ["nodes": .records(nodes), "edges": .records(edges)] }
    var triggerNodeID: String { nodes.first { $0.text("type") == "trigger" }?.recordID ?? Self.triggerID }
    var steps: [WorkspaceDocument] { nodes.filter { $0.text("type") != "trigger" } }

    func node(_ id: String) -> WorkspaceDocument? { nodes.first { $0.recordID == id } }
    func outgoing(_ id: String) -> [WorkspaceDocument] { edges.filter { $0.text("source") == id } }
    func incoming(_ id: String) -> [WorkspaceDocument] { edges.filter { $0.text("target") == id } }
    private func targets(_ id: String, _ when: String) -> [String] {
        edges.filter { $0.text("source") == id && $0.text("when") == when }.map { $0.text("target") }
    }

    // MARK: Ports

    enum PortTone: Sendable { case plain, yes, no, branch, error, stale }

    struct Port: Identifiable, Sendable {
        let when: String
        let label: String
        let tone: PortTone
        let targets: [String]
        var id: String { when }
    }

    static func isSwitch(_ node: WorkspaceDocument?) -> Bool {
        node?.text("type") == "action" && node?.text("action") == switchAction
    }

    static func cases(_ node: WorkspaceDocument?) -> [String] {
        (node?.object("config").strings("cases") ?? []).map(\.trimmedField).filter { !$0.isEmpty }
    }

    /// A node's outgoing paths in drawing order, including empty ones a step can be added to.
    func ports(_ id: String) -> [Port] {
        guard let node = node(id) else { return [] }
        switch node.text("type") {
        case "stop": return []
        case "trigger": return [Port(when: "", label: "Next", tone: .plain, targets: targets(id, ""))]
        case "condition":
            return [Port(when: "true", label: "Yes", tone: .yes, targets: targets(id, "true")),
                    Port(when: "false", label: "No", tone: .no, targets: targets(id, "false"))]
        case "action":
            var ports: [Port] = []
            if Self.isSwitch(node) {
                let cases = Self.cases(node)
                let known = Set(cases.map { $0.lowercased() })
                for name in cases {
                    ports.append(Port(when: Self.caseWhen(name), label: name, tone: .branch, targets: targets(id, Self.caseWhen(name))))
                }
                let stale = Set(outgoing(id).map { $0.text("when") }.filter {
                    $0.hasPrefix(Self.casePrefix) && !known.contains(String($0.dropFirst(Self.casePrefix.count)).trimmedField.lowercased())
                })
                for when in stale.sorted() {
                    ports.append(Port(when: when, label: String(when.dropFirst(Self.casePrefix.count)) + " (removed)", tone: .stale,
                                      targets: targets(id, when)))
                }
                ports.append(Port(when: "", label: cases.isEmpty ? "Next" : "Always", tone: .plain, targets: targets(id, "")))
            } else {
                ports.append(Port(when: "", label: "Next", tone: .plain, targets: targets(id, "")))
            }
            ports.append(Port(when: "error", label: "On error", tone: .error, targets: targets(id, "error")))
            return ports
        default:
            // An unknown node type from a newer release keeps whatever it already connects to.
            let whens = Array(Set(outgoing(id).map { $0.text("when") })).sorted()
            return whens.map { Port(when: $0, label: $0.isEmpty ? "Next" : $0.workspaceLabel, tone: .plain, targets: targets(id, $0)) }
        }
    }

    func routeLabel(_ edge: WorkspaceDocument) -> String {
        ports(edge.text("source")).first { $0.when == edge.text("when") }?.label ?? (edge.text("when").isEmpty ? "Next" : edge.text("when"))
    }

    // MARK: Reachability

    func downstream(_ id: String) -> Set<String> {
        var seen = Set<String>()
        var queue = [id]
        while let current = queue.popLast() {
            guard seen.insert(current).inserted else { continue }
            queue.append(contentsOf: outgoing(current).map { $0.text("target") })
        }
        return seen
    }

    var reachable: Set<String> { downstream(triggerNodeID) }
    var detached: [WorkspaceDocument] { nodes.filter { !reachable.contains($0.recordID) } }

    /// Whether any path loops back on itself, which the server refuses.
    var hasCycle: Bool {
        var color: [String: Int] = [:]
        func visit(_ id: String) -> Bool {
            color[id] = 1
            for target in outgoing(id).map({ $0.text("target") }) {
                switch color[target, default: 0] {
                case 1: return true
                case 0: if visit(target) { return true }
                default: break
                }
            }
            color[id] = 2
            return false
        }
        for node in nodes where color[node.recordID, default: 0] == 0 {
            if visit(node.recordID) { return true }
        }
        return false
    }

    /// Steps a path from `source` may jump to without making a loop.
    func gotoTargets(from source: String, when: String) -> [WorkspaceDocument] {
        let taken = Set(targets(source, when))
        return nodes.filter {
            $0.text("type") != "trigger" && $0.recordID != source && !taken.contains($0.recordID) && !downstream($0.recordID).contains(source)
        }
    }

    /// Tree order: depth first from the trigger along the ports, then anything detached.
    var order: [String] {
        var seen = Set<String>()
        var out: [String] = []
        func walk(_ id: String) {
            guard seen.insert(id).inserted else { return }
            out.append(id)
            for port in ports(id) { port.targets.forEach(walk) }
        }
        walk(triggerNodeID)
        for node in nodes where !seen.contains(node.recordID) { walk(node.recordID) }
        return out
    }

    func number(_ id: String) -> Int? { order.firstIndex(of: id) }

    // MARK: Edits

    private mutating func dedupe() {
        var seen = Set<String>()
        edges = edges.filter { edge in
            let key = edge.text("source") + "|" + edge.text("when") + "|" + edge.text("target")
            return edge.text("source") != edge.text("target") && seen.insert(key).inserted
        }
    }

    /// The port a step placed in front of an existing one continues on, so what followed keeps running.
    static func continuePort(_ node: WorkspaceDocument) -> String? {
        switch node.text("type") {
        case "stop": nil
        case "condition": "true"
        default: ""
        }
    }

    /// Adds `item` on `source`'s `when` path; with `before`, it goes between that path and the step it led to.
    @discardableResult
    mutating func insert(_ item: WorkspaceDocument, from source: String, when: String, before: String? = nil) -> Bool {
        guard node(source) != nil, node(item.recordID) == nil else { return false }
        if let before, let index = edges.firstIndex(where: {
            $0.text("source") == source && $0.text("when") == when && $0.text("target") == before
        }), let port = Self.continuePort(item) {
            edges[index]["target"] = .string(item.recordID)
            nodes.append(item)
            edges.append(Self.edge(item.recordID, before, port))
        } else {
            nodes.append(item)
            edges.append(Self.edge(source, item.recordID, when))
        }
        dedupe()
        return true
    }

    /// Adds a detached step; it runs once something leads to it.
    mutating func add(_ item: WorkspaceDocument) {
        guard node(item.recordID) == nil else { return }
        nodes.append(item)
    }

    private static func edge(_ source: String, _ target: String, _ when: String) -> WorkspaceDocument {
        ["id": .string(newID()), "source": .string(source), "target": .string(target), "when": .string(when)]
    }

    @discardableResult
    mutating func connect(_ source: String, to target: String, when: String) -> Bool {
        guard gotoTargets(from: source, when: when).contains(where: { $0.recordID == target }) else { return false }
        edges.append(Self.edge(source, target, when))
        return true
    }

    mutating func unlink(_ edgeID: String) { edges.removeAll { $0.recordID == edgeID } }

    /// Removing a step bridges its single plain path; otherwise the steps only it led to go with it.
    func removal(_ id: String) -> (graph: AutomationGraph, dropped: [String])? {
        guard let item = node(id), item.text("type") != "trigger" else { return nil }
        var next = self
        let out = outgoing(id)
        let plain = Array(Set(out.filter { $0.text("when").isEmpty }.map { $0.text("target") }))
        next.edges.removeAll { $0.text("source") == id }
        if plain.count <= 1, out.allSatisfy({ $0.text("when").isEmpty }) {
            next.edges = next.edges.compactMap { edge in
                guard edge.text("target") == id else { return edge }
                guard let bridge = plain.first else { return nil }
                var edge = edge
                edge["target"] = .string(bridge)
                return edge
            }
            next.nodes.removeAll { $0.recordID == id }
            next.dedupe()
            return (next, [])
        }
        let before = reachable
        next.edges.removeAll { $0.text("target") == id }
        next.nodes.removeAll { $0.recordID == id }
        let after = next.reachable
        let dropped = next.nodes.map(\.recordID).filter { before.contains($0) && !after.contains($0) }
        let gone = Set(dropped)
        next.nodes.removeAll { gone.contains($0.recordID) }
        next.edges.removeAll { gone.contains($0.text("source")) || gone.contains($0.text("target")) }
        return (next, dropped)
    }

    /// A copy placed right after the original on its plain path.
    mutating func duplicate(_ id: String) -> String? {
        guard var copy = node(id), copy.text("type") != "trigger", !Self.isSwitch(copy) else { return nil }
        copy["id"] = .string(Self.newID())
        copy["x"] = .integer(copy.int("x") + 40)
        copy["y"] = .integer(copy.int("y") + 40)
        let next = targets(id, "").first
        return insert(copy, from: id, when: "", before: next) ? copy.recordID : nil
    }

    /// Writes a node back. A switch's case paths follow a renamed case, matched by row.
    mutating func replace(_ item: WorkspaceDocument) {
        guard let index = nodes.firstIndex(where: { $0.recordID == item.recordID }) else { return }
        let previous = nodes[index]
        nodes[index] = item
        if Self.isSwitch(previous), Self.isSwitch(item) {
            let old = previous.object("config").strings("cases").map(\.trimmedField)
            let new = item.object("config").strings("cases").map(\.trimmedField)
            guard old.count == new.count else { return }
            for (before, after) in zip(old, new) where !before.isEmpty && !after.isEmpty && before != after && !new.contains(before) {
                for edgeIndex in edges.indices where edges[edgeIndex].text("source") == item.recordID
                    && edges[edgeIndex].text("when") == Self.caseWhen(before) {
                    edges[edgeIndex]["when"] = .string(Self.caseWhen(after))
                }
            }
        }
        // A node that changed type keeps only the paths its new kind has.
        if previous.text("type") != item.text("type") || (Self.isSwitch(previous) && !Self.isSwitch(item)) {
            let valid = Set(ports(item.recordID).map(\.when))
            edges.removeAll { $0.text("source") == item.recordID && !valid.contains($0.text("when")) }
        }
    }

    mutating func move(_ id: String, x: Double, y: Double) {
        guard let index = nodes.firstIndex(where: { $0.recordID == id }) else { return }
        nodes[index]["x"] = .integer(Int(x.rounded()))
        nodes[index]["y"] = .integer(Int(y.rounded()))
    }

    /// The graph exactly as saved: a path under a case the switch no longer has runs always.
    var healed: AutomationGraph {
        var out = self
        out.edges = edges.map { edge in
            let when = edge.text("when")
            guard when.hasPrefix(Self.casePrefix) else { return edge }
            let known = Self.cases(node(edge.text("source"))).map { $0.lowercased() }
            var edge = edge
            if !known.contains(String(when.dropFirst(Self.casePrefix.count)).trimmedField.lowercased()) { edge["when"] = .string("") }
            return edge
        }
        out.dedupe()
        return out
    }

    // MARK: Layout

    static let cardSize = (width: 240.0, height: 96.0)
    static let gap = (x: 36.0, y: 76.0)

    /// A tidy tree: each step under its first parent, siblings side by side, detached steps on a row below.
    mutating func autoLayout() {
        var depth: [String: Int] = [:]
        for id in order {
            let parents = incoming(id).map { $0.text("source") }.filter { depth[$0] != nil }
            depth[id] = (parents.compactMap { depth[$0] }.max() ?? -1) + 1
        }
        var placed = Set<String>()
        var slot = 0.0
        var column: [String: Double] = [:]
        func place(_ id: String) -> Double {
            placed.insert(id)
            let children = ports(id).flatMap(\.targets).filter { !placed.contains($0) && depth[$0, default: 0] > depth[id, default: 0] }
            var xs: [Double] = []
            for child in children where !placed.contains(child) { xs.append(place(child)) }
            let x: Double
            if xs.isEmpty { x = slot; slot += 1 } else { x = ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2 }
            column[id] = x
            return x
        }
        _ = place(triggerNodeID)
        let maxDepth = depth.values.max() ?? 0
        for id in order where !placed.contains(id) {
            depth[id] = maxDepth + 2
            column[id] = slot
            slot += 1
            placed.insert(id)
        }
        for index in nodes.indices {
            let id = nodes[index].recordID
            nodes[index]["x"] = .integer(Int((column[id] ?? 0) * (Self.cardSize.width + Self.gap.x)))
            nodes[index]["y"] = .integer(Int(Double(depth[id] ?? 0) * (Self.cardSize.height + Self.gap.y)))
        }
    }

    /// Whether the saved coordinates are usable: every card has its own spot.
    var hasLayout: Bool {
        let spots = Set(nodes.map { "\($0.int("x")):\($0.int("y"))" })
        return nodes.count < 2 || spots.count == nodes.count
    }

    /// The coordinate-only body for `PATCH automations/:id/layout`, limited to steps the server has.
    func positions(known: Set<String>) -> [WorkspaceValue] {
        nodes.filter { known.contains($0.recordID) }.map {
            .object(["id": .string($0.recordID), "x": .number(Decimal($0.int("x"))), "y": .number(Decimal($0.int("y")))])
        }
    }

    /// Whether two graphs differ only in where cards sit.
    func sameLogic(as other: AutomationGraph) -> Bool {
        func strip(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] { rows.map { $0.filter { $0.key != "x" && $0.key != "y" } } }
        return strip(nodes) == strip(other.nodes) && edges == other.edges
    }
}

// MARK: - Issues

extension AutomationGraph {
    struct Issue: Identifiable, Sendable {
        let node: String
        let message: String
        let blocking: Bool
        var id: String { node + message }
    }

    /// The first thing stopping a step from running, worded for the person fixing it.
    func issue(_ item: WorkspaceDocument, trigger: String) -> String? {
        switch item.text("type") {
        case "condition":
            let rule = item.object("condition")
            switch rule.text("field") {
            case "": return "Choose what this condition tests."
            case "ai":
                if rule.text("prompt").trimmedField.isEmpty { return "Write the question AI should answer." }
                if rule.text("prompt").count > 2000 { return "Keep the AI question under 2,000 characters." }
            case "expression": if rule.text("expression").trimmedField.isEmpty { return "Write the expression to test." }
            case "field": if rule.text("key").trimmedField.isEmpty { return "Choose the field to test." }
            case "random": if !(0...100).contains(rule.int("value", -1)) { return "Set a split between 0 and 100%." }
            default: break
            }
            return nil
        case "action": break
        default: return nil
        }
        let action = item.text("action")
        let config = item.object("config")
        func text(_ key: String) -> String { config.text(key).trimmedField }
        if action.isEmpty { return "Choose what this step does." }
        guard AutomationVocabulary.isNative(action) else {
            if item.text("connection_id").isEmpty { return "Choose which integration runs this." }
            if action == "slack.notify", text("channel").isEmpty { return "Set the channel to post in." }
            if action == "webhook.ping", text("url").isEmpty { return "Set the webhook URL." }
            return nil
        }
        switch action {
        case "warmbly.add_tag", "warmbly.remove_tag": if text("category_id").isEmpty { return "Pick a label." }
        case "warmbly.label_email":
            if config.strings("label_ids").isEmpty { return "Pick at least one label." }
            if !AutomationVocabulary.carriesThread(trigger) { return "Labelling a conversation only works on a Prospect replies trigger." }
        case "warmbly.create_deal", "warmbly.move_deal_stage":
            if text("deal_pipeline_id").isEmpty || text("deal_stage_id").isEmpty { return "Pick a pipeline and a stage." }
        case "warmbly.run_automation": if text("automation_id").isEmpty { return "Pick the automation to run." }
        case "warmbly.set_variables":
            if !config.rows("set_vars").contains(where: { !$0.text("key").trimmedField.isEmpty }) { return "Name at least one variable." }
        case "warmbly.fire_event": if text("event_name").isEmpty { return "Name the event to fire." }
        case "warmbly.upsert_contact": if text("email").isEmpty { return "Set the contact's email." }
        case "warmbly.add_to_campaign": if text("campaign_id").isEmpty { return "Pick a campaign." }
        case "warmbly.ai_step":
            if text("instruction").isEmpty { return "Write the instruction for AI." }
            switch config.text("mode", "agent") {
            case "agent": if config.strings("allowed_actions").isEmpty { return "Allow the agent at least one action." }
            case "classify": if config.strings("labels").count < 2 { return "Add at least two labels to classify into." }
            case "extract": if config.strings("output_keys").isEmpty { return "Add at least one value to extract." }
            default: break
            }
        case Self.switchAction:
            if Self.cases(item).count < 2 { return "Add at least two cases." }
            if config.text("switch_on", "ai") == "value" {
                if text("switch_value").isEmpty { return "Set the value to match." }
            } else if text("instruction").isEmpty { return "Write the instruction for AI." }
        default: break
        }
        return nil
    }

    private func staleCase(_ item: WorkspaceDocument) -> Bool {
        guard Self.isSwitch(item) else { return false }
        return ports(item.recordID).contains { $0.tone == .stale && !$0.targets.isEmpty }
    }

    /// Every problem in tree order. Blocking ones stop a save; a detached step only warns.
    func issues(trigger: String) -> [Issue] {
        let reach = reachable
        var out: [Issue] = []
        if hasCycle { out.append(Issue(node: triggerNodeID, message: "A path loops back on itself. Remove the link that closes the loop.", blocking: true)) }
        for id in order {
            guard let item = node(id) else { continue }
            if let message = issue(item, trigger: trigger) {
                out.append(Issue(node: id, message: message, blocking: true))
            } else if staleCase(item) {
                out.append(Issue(node: id, message: "A path is under a case that no longer exists. Add the case back or delete the steps under it.", blocking: true))
            } else if !reach.contains(id) {
                out.append(Issue(node: id, message: "Nothing leads here, so this step never runs.", blocking: false))
            }
        }
        return out
    }
}

// MARK: - Labels

extension AutomationGraph {
    func title(_ item: WorkspaceDocument, trigger: String = "") -> String {
        switch item.text("type") {
        case "trigger": return AutomationVocabulary.triggerLabel(trigger)
        case "condition": return AutomationVocabulary.conditionLabel(item.object("condition"))
        case "stop": return "Stop"
        case "action":
            let config = item.object("config")
            let custom = config.firstText(["task_title", "deal_name", "event_name"])
            return custom.isEmpty || custom.contains("{{") ? AutomationVocabulary.actionLabel(item.text("action")) : custom
        default: return item.text("type").workspaceLabel
        }
    }

    func kindLabel(_ item: WorkspaceDocument) -> String {
        switch item.text("type") {
        case "trigger": "When"
        case "condition": "If"
        case "stop": "End"
        case "action":
            if Self.isSwitch(item) { "AI switch" } else if item.text("action").hasPrefix("warmbly.") { "Action" } else { "Integration" }
        default: "Step"
        }
    }

    func symbol(_ item: WorkspaceDocument, trigger: String) -> String {
        switch item.text("type") {
        case "trigger": AutomationVocabulary.triggerSymbol(trigger)
        case "condition": item.object("condition").text("field") == "ai" ? "sparkles" : "arrow.triangle.branch"
        case "stop": "stop.circle"
        case "action": AutomationVocabulary.actionSymbol(item.text("action"))
        default: "questionmark.square.dashed"
        }
    }

    func tone(_ item: WorkspaceDocument) -> Tone {
        switch item.text("type") {
        case "trigger": .sky
        case "condition": .amber
        case "stop": .slate
        case "action": AutomationVocabulary.actionTone(item.text("action"))
        default: .slate
        }
    }

    /// "3. Add a label", the name lists and pickers use for a step.
    func numbered(_ id: String, trigger: String = "") -> String {
        guard let item = node(id) else { return "Missing step" }
        guard let index = number(id) else { return title(item, trigger: trigger) }
        return "\(index). \(title(item, trigger: trigger))"
    }
}
