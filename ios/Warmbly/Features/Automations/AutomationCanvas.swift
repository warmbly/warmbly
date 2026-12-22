import SwiftUI

/// What a tap on the canvas or the step list asks the builder to do.
enum AutomationIntent: Equatable {
    case select(String?)
    case edit(String)
    case add(from: String, when: String, before: String?)
    case connect(from: String, when: String)
    case connectTo(String)
    case unlink(String)
    case duplicate(String)
    case delete(String)
    case move(String, x: Double, y: Double)
}

/// The flow on a pannable, zoomable plane; card positions are the server's `x`/`y` in canvas points, only scaled and offset here.
struct AutomationCanvas: View {
    let graph: AutomationGraph
    let trigger: String
    let canEdit: Bool
    let selection: String?
    var trace: [String: String] = [:]
    var connecting: (source: String, when: String)?
    /// Bumped by the builder to fit the whole flow on screen, as after tidying it up.
    var refit = 0
    /// `automation:<id>` once saved; nil keeps the canvas private.
    var liveResource: String? = nil
    /// Saved card ids, the only ones shared with teammates.
    var sharedIDs: Set<String> = []
    let perform: (AutomationIntent) -> Void

    @State private var liveRoom: LiveRoom?

    @State private var scale: CGFloat = 1
    @State private var pan: CGSize = .zero
    /// Where the current pan or pinch began, keyed by its start point so a cancelled gesture never carries into the next.
    @State private var panStart: (at: CGPoint, pan: CGSize)?
    @State private var scaleStart: (at: CGPoint, scale: CGFloat)?
    /// The card being dragged; gesture state, so it resets on its own when the system cancels the drag.
    @GestureState private var live: Move?

    private struct Move: Equatable {
        var id: String
        var delta: CGSize
    }

    private var moving: String? { live?.id }
    private var moveDelta: CGSize { live?.delta ?? .zero }
    @State private var viewport: CGSize = .zero
    @State private var fitted = false
    @State private var fitRequest = 0

    private let card = CGSize(width: AutomationGraph.cardSize.width, height: AutomationGraph.cardSize.height)
    private static let zoomRange: ClosedRange<CGFloat> = 0.3...2
    private static let nudges: [(String, Double, Double)] = [("Move left", -40, 0), ("Move right", 40, 0), ("Move up", 0, -40), ("Move down", 0, 40)]

    // MARK: Geometry

    private func origin(_ node: WorkspaceDocument) -> CGPoint {
        var point = CGPoint(x: Double(node.int("x")), y: Double(node.int("y")))
        if moving == node.recordID {
            point.x += moveDelta.width / scale
            point.y += moveDelta.height / scale
        }
        return point
    }

    private func screen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + pan.width, y: point.y * scale + pan.height)
    }

    /// Ports drawn on the card: empty error and catch-all paths stay hidden until used, as on the web.
    private func visiblePorts(_ node: WorkspaceDocument) -> [AutomationGraph.Port] {
        let isSwitch = AutomationGraph.isSwitch(node)
        return graph.ports(node.recordID).filter { port in
            if port.tone == .error { return !port.targets.isEmpty }
            if isSwitch, port.when.isEmpty { return !port.targets.isEmpty || AutomationGraph.cases(node).isEmpty }
            return true
        }
    }

    private func anchor(_ node: WorkspaceDocument, port: String) -> CGPoint {
        let ports = visiblePorts(node)
        let index = ports.firstIndex { $0.when == port } ?? 0
        let o = origin(node)
        let share = CGFloat(index + 1) / CGFloat(ports.count + 1)
        return CGPoint(x: o.x + card.width * share, y: o.y + card.height)
    }

    private func entry(_ node: WorkspaceDocument) -> CGPoint {
        let o = origin(node)
        return CGPoint(x: o.x + card.width / 2, y: o.y)
    }

    private var bounds: CGRect {
        let points = graph.nodes.map { CGPoint(x: Double($0.int("x")), y: Double($0.int("y"))) }
        let minX = points.map(\.x).min() ?? 0, minY = points.map(\.y).min() ?? 0
        let maxX = (points.map(\.x).max() ?? 0) + card.width, maxY = (points.map(\.y).max() ?? 0) + card.height + 60
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func fit() {
        guard viewport.width > 0, viewport.height > 0 else { return }
        let box = bounds.insetBy(dx: -32, dy: -32)
        let next = min(viewport.width / box.width, (viewport.height - 80) / box.height, 1.1)
        scale = min(max(next, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        pan = CGSize(width: (viewport.width - box.width * scale) / 2 - box.minX * scale,
                     height: max(16, (viewport.height - 80 - box.height * scale) / 2) - box.minY * scale)
    }

    private func zoom(to value: CGFloat, around point: CGPoint) {
        let next = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let ratio = next / scale
        pan = CGSize(width: point.x - (point.x - pan.width) * ratio, height: point.y - (point.y - pan.height) * ratio)
        scale = next
    }

    /// Brings a card into view when it is selected off screen, as after adding a step.
    private func reveal(_ id: String?) {
        guard let id, let node = graph.node(id), viewport.width > 0 else { return }
        let rect = CGRect(origin: screen(origin(node)), size: CGSize(width: card.width * scale, height: card.height * scale))
        let visible = CGRect(origin: .zero, size: viewport).insetBy(dx: 12, dy: 12)
        guard !visible.contains(rect) else { return }
        withAnimation(.snappy) {
            pan.width += visible.midX - rect.midX
            pan.height += visible.midY - rect.midY
        }
    }

    // MARK: Live

    /// Saved cards in server space, for teammates' outlines and pointer labels.
    private var liveNodes: [LiveCanvasNode] {
        graph.nodes.filter { sharedIDs.contains($0.recordID) }.map { node in
            LiveCanvasNode(id: node.recordID, label: graph.numbered(node.recordID, trigger: trigger),
                           frame: CGRect(x: Double(node.int("x")), y: Double(node.int("y")), width: card.width, height: card.height))
        }
    }

    @State private var sharedMove: String?

    /// Shows teammates a held card in motion; a drop or a cancelled drag sends the card's current spot as the final frame.
    private func shareMove(_ move: Move?) {
        guard let liveRoom else { return }
        if let move, sharedIDs.contains(move.id), let node = graph.node(move.id) {
            sharedMove = move.id
            let at = LivePoint(x: Double(node.int("x")) + move.delta.width / scale, y: Double(node.int("y")) + move.delta.height / scale)
            liveRoom.pushNode(id: move.id, at: at, dragging: true)
        } else if let id = sharedMove {
            sharedMove = nil
            guard let node = graph.node(id) else { return }
            liveRoom.pushNode(id: id, at: LivePoint(x: Double(node.int("x")), y: Double(node.int("y"))), dragging: false)
        }
    }

    // MARK: Body

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Rectangle().fill(WTheme.surface)
                    .contentShape(Rectangle())
                    .onTapGesture { perform(.select(nil)) }
                    .accessibilityHidden(true)
                grid
                edges
                edgeControls
                ForEach(graph.nodes, id: \.recordID) { node in
                    nodeCard(node)
                        .frame(width: card.width, height: card.height)
                        .scaleEffect(scale)
                        .position(screen(CGPoint(x: origin(node).x + card.width / 2, y: origin(node).y + card.height / 2)))
                        .zIndex(moving == node.recordID ? 3 : 1)
                }
                portButtons
            }
            .coordinateSpace(.named("canvas"))
            .clipped()
            .simultaneousGesture(panGesture)
            .simultaneousGesture(magnifyGesture)
            .liveCanvas(liveResource, room: $liveRoom, selection: selection.map { [$0] } ?? [], nodes: liveNodes,
                        transform: LiveCanvasTransform(scale: scale, offset: CGPoint(x: pan.width, y: pan.height)))
            .overlay(alignment: .bottomTrailing) { zoomControls }
            .onAppear {
                viewport = proxy.size
                if !fitted { fit(); fitted = true }
            }
            .onChange(of: proxy.size) { _, size in
                viewport = size
                fit()
            }
            .onChange(of: fitRequest) { withAnimation(.snappy) { fit() } }
            .onChange(of: refit) { withAnimation(.snappy) { fit() } }
            .onChange(of: selection) { _, id in reveal(id) }
            .sensoryFeedback(.selection, trigger: moving)
            .onChange(of: live) { _, move in shareMove(move) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Flow canvas")
    }

    private var grid: some View {
        Canvas { context, size in
            let step = 24 * scale
            guard step >= 8 else { return }
            let offsetX = pan.width.truncatingRemainder(dividingBy: step)
            let offsetY = pan.height.truncatingRemainder(dividingBy: step)
            var path = Path()
            var x = offsetX
            while x < size.width {
                var y = offsetY
                while y < size.height {
                    path.addEllipse(in: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5))
                    y += step
                }
                x += step
            }
            context.fill(path, with: .color(WTheme.hairlineStrong))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func portColor(_ tone: AutomationGraph.PortTone) -> Color {
        switch tone {
        case .yes: WTheme.positive
        case .no: WTheme.inkSecondary
        case .error, .stale: WTheme.negative
        case .branch: Tone.indigo.color
        case .plain: WTheme.accentDeep
        }
    }

    private var edges: some View {
        Canvas { context, _ in
            for node in graph.nodes {
                let ports = visiblePorts(node)
                for port in ports {
                    let start = screen(anchor(node, port: port.when))
                    let showLabel = ports.count > 1 || !port.when.isEmpty
                    for target in port.targets {
                        guard let to = graph.node(target) else { continue }
                        let end = screen(entry(to))
                        let lit = selection == node.recordID || selection == target
                        let dimmed = !trace.isEmpty && (trace[node.recordID] == nil || trace[target] == nil)
                        let color = portColor(port.tone).opacity(dimmed ? 0.25 : lit ? 1 : 0.6)
                        var path = Path()
                        path.move(to: start)
                        let bend = max(40 * scale, abs(end.y - start.y) / 2)
                        path.addCurve(to: end, control1: CGPoint(x: start.x, y: start.y + bend),
                                      control2: CGPoint(x: end.x, y: end.y - bend))
                        let style = StrokeStyle(lineWidth: lit ? 2.5 : 1.5, lineCap: .round,
                                                dash: end.y < start.y ? [5, 4] : [])
                        context.stroke(path, with: .color(color), style: style)
                        var head = Path()
                        head.move(to: CGPoint(x: end.x - 5, y: end.y - 8))
                        head.addLine(to: end)
                        head.addLine(to: CGPoint(x: end.x + 5, y: end.y - 8))
                        context.stroke(head, with: .color(color), style: StrokeStyle(lineWidth: lit ? 2.5 : 1.5, lineCap: .round))
                    }
                    if showLabel, scale > 0.45 {
                        let text = Text(port.label).font(.system(size: 11 * min(scale, 1.2), weight: .semibold))
                            .foregroundStyle(portColor(port.tone))
                        let resolved = context.resolve(text)
                        let size = resolved.measure(in: CGSize(width: 200, height: 40))
                        let center = CGPoint(x: start.x, y: start.y + 14 * scale)
                        let pill = CGRect(x: center.x - size.width / 2 - 6, y: center.y - size.height / 2 - 2,
                                          width: size.width + 12, height: size.height + 4)
                        context.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2), with: .color(WTheme.raised))
                        context.stroke(Path(roundedRect: pill, cornerRadius: pill.height / 2),
                                       with: .color(portColor(port.tone).opacity(0.4)), lineWidth: 1)
                        context.draw(resolved, at: center)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// One control on each link: insert a step there, or remove the link.
    @ViewBuilder private var edgeControls: some View {
        if canEdit, scale > 0.4, connecting == nil {
            ForEach(graph.edges, id: \.recordID) { edge in
                if let from = graph.node(edge.text("source")), let to = graph.node(edge.text("target")),
                   visiblePorts(from).contains(where: { $0.when == edge.text("when") }) {
                    let start = screen(anchor(from, port: edge.text("when")))
                    let end = screen(entry(to))
                    Menu {
                        Button("Insert a step here", systemImage: "plus") {
                            perform(.add(from: from.recordID, when: edge.text("when"), before: to.recordID))
                        }
                        Button("Remove this link", systemImage: "scissors", role: .destructive) { perform(.unlink(edge.recordID)) }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(WTheme.accentDeep)
                            .frame(width: 26, height: 26)
                            .background(WTheme.raised, in: Circle())
                            .overlay(Circle().stroke(WTheme.hairlineStrong))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .position(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 + 6)
                    .accessibilityLabel("Link from \(graph.numbered(from.recordID, trigger: trigger)) to \(graph.numbered(to.recordID, trigger: trigger))")
                }
            }
        }
    }

    /// An add button under every empty path, so each branch can be grown where it starts.
    @ViewBuilder private var portButtons: some View {
        if canEdit, connecting == nil {
            ForEach(graph.nodes, id: \.recordID) { node in
                let ports = visiblePorts(node).filter(\.targets.isEmpty)
                ForEach(ports) { port in
                    let point = screen(anchor(node, port: port.when))
                    Button {
                        perform(.add(from: node.recordID, when: port.when, before: nil))
                    } label: {
                        Label(port.when.isEmpty ? "Add" : port.label, systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .foregroundStyle(portColor(port.tone))
                            .background(WTheme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(portColor(port.tone).opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .scaleEffect(min(max(scale, 0.7), 1.1))
                    .position(x: point.x, y: point.y + 34 * scale)
                    .accessibilityLabel("Add a step on \(port.label) after \(graph.numbered(node.recordID, trigger: trigger))")
                }
            }
        }
    }

    // MARK: Cards

    private func nodeCard(_ node: WorkspaceDocument) -> some View {
        let id = node.recordID
        let selected = selection == id
        let issue = graph.issue(node, trigger: trigger)
        let detached = !graph.reachable.contains(id)
        let targetable = connecting.map { pending in
            graph.gotoTargets(from: pending.source, when: pending.when).contains { $0.recordID == id }
        }
        let status = trace[id]
        let dimmed = (!trace.isEmpty && status == nil && node.text("type") != "trigger") || targetable == false
        let tone = graph.tone(node)
        let border: Color = targetable == true ? WTheme.positive : selected ? WTheme.accent : issue != nil ? WTheme.warning : WTheme.hairlineStrong
        return Button {
            if connecting != nil {
                if targetable == true { perform(.connectTo(id)) }
            } else {
                perform(.select(id))
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: graph.symbol(node, trigger: trigger))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tone.color)
                    .frame(width: 32, height: 32)
                    .background(tone.background, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if let number = graph.number(id), number > 0 {
                            Text("\(number)").font(.caption2.monospacedDigit()).foregroundStyle(WTheme.inkTertiary)
                        }
                        Text(graph.kindLabel(node).uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                        Spacer(minLength: 0)
                        if let status { traceBadge(status) }
                        else if issue != nil { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(WTheme.warning).font(.caption) }
                        else if detached { Image(systemName: "link.badge.plus").foregroundStyle(WTheme.inkTertiary).font(.caption) }
                    }
                    Text(graph.title(node, trigger: trigger))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let issue {
                        Text(issue).font(.caption2).foregroundStyle(WTheme.warning).lineLimit(1)
                    } else if let subtitle = subtitle(node) {
                        Text(subtitle).font(.caption2).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                    }
                }
            }
            .padding(12)
            .frame(width: card.width, height: card.height, alignment: .topLeading)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(border, style: StrokeStyle(lineWidth: selected || targetable == true ? 2 : 1, dash: detached ? [5, 4] : [])))
            .shadow(color: .black.opacity(moving == id ? 0.18 : selected ? 0.08 : 0.03), radius: moving == id ? 14 : 6, y: moving == id ? 8 : 2)
            .opacity(dimmed ? 0.4 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        // Simultaneous, so a quick tap still selects; only a held press becomes a move.
        .simultaneousGesture(moveGesture(node), including: canEdit && connecting == nil ? .all : .subviews)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(node, issue: issue, status: status))
        .accessibilityHint(connecting != nil ? (targetable == true ? "Connects the path here." : "Can't connect here.")
            : "Selects this step. Press and hold to move it.")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            if canEdit, connecting == nil {
                if node.text("type") != "trigger" { Button("Edit") { perform(.edit(id)) } }
                if let port = graph.ports(id).first(where: { $0.targets.isEmpty }) {
                    Button("Add a step on \(port.label)") { perform(.add(from: id, when: port.when, before: nil)) }
                }
                ForEach(Self.nudges, id: \.0) { name, dx, dy in
                    Button(name) { perform(.move(id, x: Double(node.int("x")) + dx, y: Double(node.int("y")) + dy)) }
                }
                if node.text("type") != "trigger" { Button("Delete") { perform(.delete(id)) } }
            }
        }
    }

    private func subtitle(_ node: WorkspaceDocument) -> String? {
        switch node.text("type") {
        case "trigger": return "Starts the flow"
        case "action":
            if !node.text("connection_id").isEmpty {
                let provider = AutomationVocabulary.providerActions.first { $0.value.contains(node.text("action")) }?.key ?? ""
                return AutomationVocabulary.providerLabels[provider]
            }
            let config = node.object("config")
            if AutomationGraph.isSwitch(node) { return AutomationGraph.cases(node).joined(separator: " · ") }
            if node.text("action") == "warmbly.ai_step" { return config.text("mode", "agent").workspaceLabel + " mode" }
            return nil
        default: return nil
        }
    }

    private func traceBadge(_ status: String) -> some View {
        let (symbol, color): (String, Color) = switch status {
        case "error": ("xmark.circle.fill", WTheme.negative)
        case "skipped": ("circle.dashed", WTheme.inkTertiary)
        case "branch_false": ("arrow.turn.down.right", WTheme.inkSecondary)
        default: ("checkmark.circle.fill", WTheme.positive)
        }
        return Image(systemName: symbol).foregroundStyle(color).font(.caption)
    }

    private func accessibilityLabel(_ node: WorkspaceDocument, issue: String?, status: String?) -> String {
        var parts = [graph.number(node.recordID).map { "Step \($0)" } ?? "Step", graph.kindLabel(node), graph.title(node, trigger: trigger)]
        let next = graph.ports(node.recordID).flatMap { port in
            port.targets.map { "\(port.label) goes to \(graph.numbered($0, trigger: trigger))" }
        }
        parts += next
        if let issue { parts.append("Needs setup: " + issue) }
        if !graph.reachable.contains(node.recordID) { parts.append("Not connected") }
        if let status { parts.append("Test result: " + status.replacingOccurrences(of: "_", with: " ")) }
        return parts.joined(separator: ". ")
    }

    // MARK: Gestures

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("canvas"))
            .onChanged { value in
                if panStart?.at != value.startLocation { panStart = (value.startLocation, pan) }
                guard let start = panStart?.pan else { return }
                // A held card moves instead; any pan it began before the hold registered is undone.
                guard moving == nil else { pan = start; return }
                pan = CGSize(width: start.width + value.translation.width, height: start.height + value.translation.height)
            }
            .onEnded { _ in panStart = nil }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if scaleStart?.at != value.startLocation { scaleStart = (value.startLocation, scale) }
                guard moving == nil, let start = scaleStart?.scale else { return }
                zoom(to: start * value.magnification, around: value.startLocation)
            }
            .onEnded { _ in scaleStart = nil }
    }

    private func moveGesture(_ node: WorkspaceDocument) -> some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("canvas")))
            .updating($live) { value, state, _ in
                if case .second(true, let drag) = value {
                    state = Move(id: node.recordID, delta: drag?.translation ?? .zero)
                }
            }
            .onEnded { value in
                if case .second(true, let drag?) = value {
                    let grid = 12.0
                    let x = ((Double(node.int("x")) + drag.translation.width / scale) / grid).rounded() * grid
                    let y = ((Double(node.int("y")) + drag.translation.height / scale) / grid).rounded() * grid
                    perform(.move(node.recordID, x: x, y: y))
                }
            }
    }

    // MARK: Controls

    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(.snappy) { zoom(to: scale / 1.25, around: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) }
            } label: {
                Label("Zoom out", systemImage: "minus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(scale <= Self.zoomRange.lowerBound)
            Button {
                withAnimation(.snappy) { zoom(to: 1, around: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) }
            } label: {
                Text("\(Int((scale * 100).rounded()))%").font(.footnote.monospacedDigit()).frame(minWidth: 44, minHeight: 44)
            }
            .keyboardShortcut("0", modifiers: .command)
            .accessibilityLabel("Reset zoom to 100 percent")
            Button {
                withAnimation(.snappy) { zoom(to: scale * 1.25, around: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) }
            } label: {
                Label("Zoom in", systemImage: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(scale >= Self.zoomRange.upperBound)
            Divider().frame(height: 20)
            Button { fitRequest += 1 } label: {
                Label("Fit to screen", systemImage: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44).contentShape(Rectangle())
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .frame(height: 44)
        .padding(.horizontal, 8)
        .glassEffect(in: Capsule())
        .padding(12)
    }
}
