import SwiftUI

/// The sequence at its saved canvas positions; editors drag cards, saved through PATCH /campaigns/:id/step-layout, which is cosmetic only.
struct CampaignSequenceCanvas: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let store: CampaignStepsStore
    @State private var positions: [String: CGPoint] = [:]
    @State private var dragging: String?
    @State private var dragOffset: CGSize = .zero
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var open: String?
    @State private var confirmArrange = false
    @State private var saveError: String?
    @State private var liveRoom: LiveRoom?
    /// The scroll position, so teammates' cues land on the visible canvas.
    @State private var scrollOffset: CGPoint = .zero

    private static let card = CGSize(width: 220, height: 86)
    private static let margin: CGFloat = 40

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var canMove: Bool { access.editSteps }
    private var steps: [CampaignStep] { store.steps }
    private var zoom: CGFloat { min(1.6, max(0.4, scale * pinch)) }

    var body: some View {
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                canvas
                    .frame(width: extent.width * zoom, height: extent.height * zoom, alignment: .topLeading)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
            }
            .background(WTheme.canvas)
            .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }) { _, value in scrollOffset = value }
            .liveCanvas("campaign:\(campaignID)", room: $liveRoom, selection: dragging.map { [$0] } ?? [],
                        nodes: liveNodes, transform: liveTransform)
        }
        .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
            .onEnded { scale = min(1.6, max(0.4, scale * $0.magnification)) })
        .presenceResource("campaign:\(campaignID)", action: canMove ? "editing" : "viewing")
        .navigationTitle("Canvas")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("Zoom in", systemImage: "plus.magnifyingglass") { scale = min(1.6, scale + 0.2) }
                    Button("Zoom out", systemImage: "minus.magnifyingglass") { scale = max(0.4, scale - 0.2) }
                    Button("Actual size", systemImage: "1.magnifyingglass") { scale = 1 }
                    if canMove {
                        Divider()
                        Button("Arrange automatically", systemImage: "rectangle.3.group") { confirmArrange = true }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Canvas options")
            }
        }
        .navigationDestination(item: $open) { id in
            if let step = steps.first(where: { $0.id == id }), access.editSteps && (!access.restricted || step.scopeEditable) {
                CampaignStepEditor(campaignID: campaignID, store: store, step: step)
            } else {
                if let step = steps.first(where: { $0.id == id }) { CampaignStepReader(step: step, all: steps) }
            }
        }
        .confirmationDialog("Arrange the steps automatically?", isPresented: $confirmArrange, titleVisibility: .visible) {
            Button("Arrange") { arrange() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Every card moves to a tidy layout for everyone on the team. Who receives what does not change.") }
        .alert("Couldn't save the layout", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveError ?? "") }
        .onAppear(perform: seed)
        .onChange(of: steps.map(\.id)) { seed() }
        .task { if !store.hasLoaded { await store.load(env.api, campaignID: campaignID) } }
        .onChange(of: env.realtime.pulse(for: .campaigns)) {
            guard dragging == nil else { return }
            Task { await store.load(env.api, campaignID: campaignID); seed() }
        }
    }

    // MARK: Drawing

    private var canvas: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for step in steps {
                    guard let from = point(step.id) else { continue }
                    for (index, branch) in step.branches.enumerated() {
                        guard let target = branch.targetStepID, let to = point(target) else { continue }
                        let start = CGPoint(x: from.x + Self.card.width / 2, y: from.y + Self.card.height)
                        let end = CGPoint(x: to.x + Self.card.width / 2, y: to.y)
                        var path = Path()
                        path.move(to: start)
                        let bend = max(40, abs(end.y - start.y) / 2)
                        path.addCurve(to: end, control1: CGPoint(x: start.x, y: start.y + bend), control2: CGPoint(x: end.x, y: end.y - bend))
                        let conditional = !(branch.conditions ?? []).isEmpty
                        context.stroke(path, with: .color(conditional ? WTheme.accent : WTheme.hairlineStrong),
                                       style: StrokeStyle(lineWidth: 1.5, dash: conditional && index > 0 ? [5, 4] : []))
                        var head = Path()
                        head.move(to: CGPoint(x: end.x - 5, y: end.y - 7))
                        head.addLine(to: end)
                        head.addLine(to: CGPoint(x: end.x + 5, y: end.y - 7))
                        context.stroke(head, with: .color(conditional ? WTheme.accent : WTheme.hairlineStrong), lineWidth: 1.5)
                    }
                }
            }
            .frame(width: extent.width, height: extent.height)
            ForEach(steps) { step in
                if let origin = point(step.id) {
                    node(step)
                        .frame(width: Self.card.width, height: Self.card.height)
                        .offset(x: origin.x, y: origin.y)
                }
            }
        }
        .frame(width: extent.width, height: extent.height, alignment: .topLeading)
        .scaleEffect(zoom, anchor: .topLeading)
    }

    private func node(_ step: CampaignStep) -> some View {
        let tone = StepMeta.tone(step)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: StepMeta.icon(step)).foregroundStyle(tone.color)
                Text(StepMeta.title(step)).font(.system(size: 14, weight: .medium)).foregroundStyle(WTheme.ink).lineLimit(1)
            }
            Text(step.isEmail ? (step.subject?.isEmpty == false ? step.subject! : step.bodyPreview) : StepMeta.actionSummary(step))
                .font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
            if (step.waitAfter ?? 0) > 0 {
                Text("After \(step.waitAfter ?? 0) day\(step.waitAfter == 1 ? "" : "s")").font(WFont.meta(11)).foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(dragging == step.id ? WTheme.accent : WTheme.hairlineStrong, lineWidth: dragging == step.id ? 2 : 1))
        .shadow(color: .black.opacity(dragging == step.id ? 0.15 : 0), radius: 8, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { open = step.id }
        .gesture(moveGesture(step), isEnabled: canMove)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(canMove ? "Opens the step. Touch and hold, then drag to move it." : "Opens the step.")
        .accessibilityAction(named: "Open") { open = step.id }
    }

    private func moveGesture(_ step: CampaignStep) -> some Gesture {
        LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                dragging = step.id
                dragOffset = drag?.translation ?? .zero
                if let start = positions[step.id] {
                    let at = CGPoint(x: max(0, start.x + dragOffset.width / zoom), y: max(0, start.y + dragOffset.height / zoom))
                    liveRoom?.pushNode(id: step.id, at: wire(at), dragging: true)
                }
            }
            .onEnded { value in
                guard case .second(true, let drag) = value, let drag, let start = positions[step.id] else {
                    // A cancelled move tells teammates the card stayed put.
                    if dragging == step.id, let start = positions[step.id] { liveRoom?.pushNode(id: step.id, at: wire(start), dragging: false) }
                    dragging = nil
                    dragOffset = .zero
                    return
                }
                let moved = CGPoint(x: max(0, start.x + drag.translation.width / zoom), y: max(0, start.y + drag.translation.height / zoom))
                positions[step.id] = moved
                dragging = nil
                dragOffset = .zero
                liveRoom?.pushNode(id: step.id, at: wire(moved), dragging: false)
                save([step.id])
            }
    }

    // MARK: Live

    /// A canvas position in the dashboard's saved space, which every native canvas shares; the web lays steps out itself.
    private func wire(_ local: CGPoint) -> LivePoint {
        LivePoint(x: (local.x + offset.x).rounded(), y: (local.y + offset.y).rounded())
    }

    private var liveNodes: [LiveCanvasNode] {
        steps.compactMap { step in
            guard let local = positions[step.id] else { return nil }
            let number = (steps.firstIndex { $0.id == step.id } ?? 0) + 1
            return LiveCanvasNode(id: step.id, label: "Step \(number), \(StepMeta.title(step))",
                                  frame: CGRect(origin: CGPoint(x: local.x + offset.x, y: local.y + offset.y), size: Self.card))
        }
    }

    /// Saved space to the visible viewport: shift to the drawn origin, zoom, then subtract the scroll.
    private var liveTransform: LiveCanvasTransform {
        LiveCanvasTransform(scale: zoom, offset: CGPoint(x: (Self.margin - offset.x) * zoom - scrollOffset.x,
                                                         y: (Self.margin - offset.y) * zoom - scrollOffset.y))
    }

    // MARK: Layout

    private func point(_ id: String) -> CGPoint? {
        guard let base = positions[id] else { return nil }
        let shifted = CGPoint(x: base.x + Self.margin, y: base.y + Self.margin)
        guard dragging == id else { return shifted }
        return CGPoint(x: shifted.x + dragOffset.width / zoom, y: shifted.y + dragOffset.height / zoom)
    }

    private var extent: CGSize {
        let maxX = positions.values.map(\.x).max() ?? 0
        let maxY = positions.values.map(\.y).max() ?? 0
        return CGSize(width: maxX + Self.card.width + Self.margin * 2 + 120, height: maxY + Self.card.height + Self.margin * 2 + 120)
    }

    /// Last-written or server position in dashboard space; (0, 0) means never placed, and `save` never writes it.
    private func saved(_ step: CampaignStep) -> CGPoint? {
        if let written = written[step.id] { return written.point }
        let x = step.x ?? 0, y = step.y ?? 0
        return x == 0 && y == 0 ? nil : CGPoint(x: x, y: y)
    }

    /// Saved positions shifted to the margin with unplaced steps below; with nothing placed, a tree layout.
    private func seed() {
        guard dragging == nil else { return }
        // A write the server now reflects no longer needs to stand in for it.
        for step in steps {
            if let mine = written[step.id], !mine.inFlight, step.x == Double(mine.point.x), step.y == Double(mine.point.y) {
                written[step.id] = nil
            }
        }
        let placed = steps.compactMap { step in saved(step).map { (step.id, $0) } }
        if placed.isEmpty {
            positions = autoLayout()
            return
        }
        let minX = placed.map(\.1.x).min() ?? 0
        let minY = placed.map(\.1.y).min() ?? 0
        offset = CGPoint(x: minX, y: minY)
        let known = Dictionary(placed, uniquingKeysWith: { first, _ in first })
        var out: [String: CGPoint] = [:]
        var spare = (placed.map(\.1.y).max() ?? 0) - minY + Self.card.height + 60
        for step in steps {
            if let point = known[step.id] {
                out[step.id] = CGPoint(x: point.x - minX, y: point.y - minY)
            } else {
                out[step.id] = CGPoint(x: 0, y: spare)
                spare += Self.card.height + 50
            }
        }
        positions = out
    }

    /// Where saved coordinates start, so a moved card writes back in the dashboard's own space.
    @State private var offset: CGPoint = .zero
    /// Written positions kept until a reload shows them, so a racing reload can't snap a card back; `generation` picks the latest.
    @State private var written: [String: (point: CGPoint, generation: Int, inFlight: Bool)] = [:]
    @State private var generation = 0
    /// Layout writes run one after another so a later drag always lands after an earlier one.
    @State private var saveChain: Task<Void, Never>?

    private func autoLayout() -> [String: CGPoint] {
        // Arranged cards start inside the dashboard's space, so none is written at the unplaced (0, 0).
        offset = CGPoint(x: Self.margin, y: Self.margin)
        var depth: [String: Int] = [:]
        var queue: [String] = []
        let targets = Set(steps.flatMap { $0.branches.compactMap(\.targetStepID) })
        for root in steps where !targets.contains(root.id) {
            depth[root.id] = 0
            queue.append(root.id)
        }
        if queue.isEmpty, let first = steps.first { depth[first.id] = 0; queue.append(first.id) }
        var cursor = 0
        while cursor < queue.count {
            let id = queue[cursor]
            cursor += 1
            guard let step = steps.first(where: { $0.id == id }) else { continue }
            for target in step.branches.compactMap(\.targetStepID) where depth[target] == nil {
                depth[target] = (depth[id] ?? 0) + 1
                queue.append(target)
            }
        }
        var next = (depth.values.max() ?? -1) + 1
        for step in steps where depth[step.id] == nil {
            depth[step.id] = next
            next += 1
        }
        var columnCount: [Int: Int] = [:]
        var out: [String: CGPoint] = [:]
        for step in steps {
            let row = depth[step.id] ?? 0
            let column = columnCount[row, default: 0]
            columnCount[row] = column + 1
            out[step.id] = CGPoint(x: CGFloat(column) * (Self.card.width + 40), y: CGFloat(row) * (Self.card.height + 70))
        }
        return out
    }

    private func arrange() {
        positions = autoLayout()
        save(steps.map(\.id))
    }

    /// Writes the moved cards, plus any card still unplaced so it stays where it is shown on the next open.
    private func save(_ ids: [String]) {
        let org = env.session.currentOrgID
        let unplaced = steps.filter { saved($0) == nil && !ids.contains($0.id) }.map(\.id)
        generation += 1
        let gen = generation
        var sent: [String] = []
        var rows: [WorkspaceDocument] = []
        for id in ids + unplaced {
            guard let local = positions[id] else { continue }
            var point = CGPoint(x: local.x + offset.x, y: local.y + offset.y)
            // (0, 0) reads back as never placed; one point lower is the same spot on screen.
            if point.x == 0, point.y == 0 { point.y = 1 }
            written[id] = (point, gen, true)
            sent.append(id)
            rows.append(["id": .string(id), "x": .number(Decimal(Double(point.x))), "y": .number(Decimal(Double(point.y)))])
        }
        guard !rows.isEmpty else { return }
        let previous = saveChain
        saveChain = Task {
            await previous?.value
            do {
                guard org == env.session.currentOrgID else { throw CancellationError() }
                try await env.api.change(.patch, "campaigns/\(campaignID)/step-layout", ["positions": .records(rows)])
                for id in sent where written[id]?.generation == gen {
                    written[id]?.inFlight = false
                    confirmed[id] = written[id]?.point
                }
            } catch {
                // Only the latest write for a card decides it; an older failure under a newer move changes nothing.
                for id in sent where written[id]?.generation == gen {
                    written[id] = confirmed[id].map { ($0, gen, false) }
                }
                seed()
                if !(error is CancellationError) { saveError = error.localizedDescription }
            }
        }
    }

    /// The last position each card's save was accepted at, what a failed later move falls back to.
    @State private var confirmed: [String: CGPoint] = [:]
}
