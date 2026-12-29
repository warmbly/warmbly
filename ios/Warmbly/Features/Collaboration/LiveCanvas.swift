import SwiftUI

/// A card on a shared canvas: its persisted id, a readable label and its frame in the canvas's wire space.
struct LiveCanvasNode: Identifiable, Equatable {
    let id: String
    let label: String
    let frame: CGRect
}

/// Wire space to the overlay's own points: `point * scale + offset`.
struct LiveCanvasTransform: Equatable {
    var scale: CGFloat
    var offset: CGPoint

    func screen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + offset.x, y: point.y * scale + offset.y)
    }

    func screen(_ rect: CGRect) -> CGRect {
        CGRect(origin: screen(rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale))
    }

    func wire(_ point: CGPoint) -> LivePoint {
        let safe = scale > 0 ? scale : 1
        return LivePoint(x: ((point.x - offset.x) / safe).rounded(), y: ((point.y - offset.y) / safe).rounded())
    }
}

extension View {
    /// Shares pointer, chat and selection on canvas `resource` (nil shares nothing); never changes the canvas content.
    func liveCanvas(_ resource: String?, room: Binding<LiveRoom?>, selection: [String], nodes: [LiveCanvasNode],
                    transform: LiveCanvasTransform) -> some View {
        modifier(LiveCanvasModifier(resource: resource, room: room, selection: selection, nodes: nodes, transform: transform))
    }
}

private struct LiveCanvasModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let resource: String?
    @Binding var room: LiveRoom?
    let selection: [String]
    let nodes: [LiveCanvasNode]
    let transform: LiveCanvasTransform

    @State private var mode: Mode = .off
    @State private var draft = ""
    @State private var sendFailed = false
    @State private var announced: [String: String] = [:]
    @State private var hovering = false
    @FocusState private var chatFocused: Bool

    enum Mode { case off, pointing, chatting }

    private var realtime: RealtimeService { env.realtime }

    /// The room key, only while this workspace shares activity.
    private var key: String? {
        realtime.effectivePolicy?.activity == true ? resource.flatMap(LiveLimits.resource) : nil
    }

    private var peers: [PresenceMember] {
        guard let key else { return [] }
        return realtime.presence.viewers(of: key, excluding: env.session.user?.id)
    }

    private var eligible: Bool {
        room != nil && LiveEligibility.allows(realtime, scenePhase: scenePhase, hasPeers: !peers.isEmpty)
    }

    /// The selection limited to cards this canvas shows, so an id from another record never goes out.
    private var shared: [String] {
        let known = Set(nodes.map(\.id))
        return selection.filter { known.contains($0) }
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { geo in
                    if let room { layer(room, size: geo.size) }
                }
            }
            .onContinuousHover { phase in hover(phase) }
            .liveRoom(key, room: $room)
            .suppressesLivePageLayer(room != nil)
            .onChange(of: room?.resource) { _, _ in
                endMode()
                sync()
            }
            // Background, a dropped socket, a policy change or the last teammate leaving ends sharing; a return re-arms it.
            .onChange(of: eligible) { _, now in
                if !now { endMode() }
                sync()
            }
            .onChange(of: shared) { _, ids in
                if eligible { room?.pushSelection(ids) }
            }
            .onChange(of: LiveEligibility.sharingKey(realtime)) { _, _ in
                endMode()
                announced = [:]
            }
            .onChange(of: chatAllowed) { _, now in
                if !now { revokeChat(); announced = [:] }
            }
            .onChange(of: draft) { _, _ in sendFailed = false }
            .onDisappear {
                endMode()
                room?.pushSelection([])
            }
    }

    private func sync() {
        guard let room else { return }
        room.broadcasting = eligible
        if eligible { room.pushSelection(shared) }
    }

    /// A trackpad or mouse pointer is shared as on the web; a finger never moves it.
    private func hover(_ phase: HoverPhase) {
        guard let room, mode == .off else { return }
        switch phase {
        case let .active(location):
            guard eligible else { return }
            hovering = true
            room.pushCursor(transform.wire(location))
        case .ended:
            if hovering { room.clearCursor() }
            hovering = false
        }
    }

    // MARK: Layer

    private func layer(_ room: LiveRoom, size: CGSize) -> some View {
        let here = Set(peers.map(\.id))
        // Text shows only where chat is readable now, whatever a frame carried.
        let readable = LiveEligibility.chatAllows(realtime, resource: room.resource)
        let cursors = room.cursors.values.filter { here.contains($0.userID) }.sorted { $0.userID < $1.userID }.map { cursor in
            var cursor = cursor
            if !readable { cursor.chat = nil }
            return cursor
        }
        var pointers = cursors.map { cursor in
            LivePointerModel(id: cursor.userID, name: name(cursor.userID), color: LiveColor.of(cursor.userID), chat: cursor.chat,
                             point: transform.screen(CGPoint(x: cursor.point.x, y: cursor.point.y)))
        }
        if let local = room.localPoint, mode != .off, eligible {
            pointers.append(LivePointerModel(id: "self", name: "You", color: LiveColor.of(env.session.user?.id ?? ""), chat: readable ? room.localChat : nil,
                                             point: transform.screen(CGPoint(x: local.x, y: local.y))))
        }
        let selections = room.selections.values.filter { here.contains($0.userID) }.sorted { $0.userID < $1.userID }
        return ZStack(alignment: .bottomLeading) {
            outlines(selections)
            ghosts(room, here: here)
            LivePointerField(pointers: pointers)
            if eligible {
                if mode == .pointing { pointerSurface(room) }
                controls(room, cursors: cursors, selections: selections, width: size.width)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .onChange(of: cursors.map { "\($0.userID)|\($0.chat ?? "")" }) { _, _ in announce(cursors) }
    }

    /// Colored outlines around the cards each teammate has selected, with their name on the topmost one.
    private func outlines(_ selections: [LiveSelection]) -> some View {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ZStack(alignment: .topLeading) {
            ForEach(Array(selections.enumerated()), id: \.element.userID) { index, selection in
                let boxes = selection.ids.compactMap { byID[$0] }
                let pad = 5 + CGFloat(index % 3) * 3
                let top = boxes.min { $0.frame.minY < $1.frame.minY }?.id
                let color = LiveColor.of(selection.userID)
                ForEach(boxes) { node in
                    let rect = transform.screen(node.frame).insetBy(dx: -pad, dy: -pad)
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(color, lineWidth: 2)
                        .frame(width: rect.width, height: rect.height)
                        .overlay(alignment: .topLeading) {
                            if node.id == top {
                                Text(name(selection.userID))
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                    .fixedSize()
                                    .background(color, in: RoundedRectangle(cornerRadius: 4))
                                    .offset(y: -19)
                            }
                        }
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Where a teammate is dragging a card: a dashed outline only; the saved position never changes from it.
    private func ghosts(_ room: LiveRoom, here: Set<String>) -> some View {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let moves = room.movingNodes.values.filter { here.contains($0.userID) && byID[$0.nodeID] != nil }.sorted { $0.nodeID < $1.nodeID }
        return ZStack(alignment: .topLeading) {
            ForEach(moves) { move in
                if let node = byID[move.nodeID] {
                    let rect = transform.screen(CGRect(origin: CGPoint(x: move.point.x, y: move.point.y), size: node.frame.size))
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(LiveColor.of(move.userID), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(LiveColor.of(move.userID).opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Pointing

    /// Only in pointing mode does the overlay take touches; otherwise the canvas pans, zooms and edits as usual.
    private func pointerSurface(_ room: LiveRoom) -> some View {
        Color.black.opacity(0.02)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                room.pushCursor(transform.wire(value.location))
            })
            .accessibilityElement()
            .accessibilityLabel("Pointer area")
            .accessibilityHint("Drag to show teammates a spot, or use the actions to point at a step")
            .accessibilityActions {
                ForEach(nodes.prefix(30)) { node in
                    Button("Point at \(node.label)") {
                        room.pushCursor(LivePoint(x: node.frame.midX.rounded(), y: node.frame.midY.rounded()))
                    }
                }
            }
    }

    /// Chat is offered only where the member's chat surfaces cover this room, as the server gates it.
    private var chatAllowed: Bool {
        eligible && LiveEligibility.chatAllows(realtime, resource: room?.resource)
    }

    @ViewBuilder
    private func controls(_ room: LiveRoom, cursors: [LiveCursor], selections: [LiveSelection], width: CGFloat) -> some View {
        switch mode {
        case .off:
            Menu {
                Button { start(room, chat: false) } label: { Label("Point", systemImage: "hand.point.up.left") }
                if chatAllowed {
                    Button { start(room, chat: true) } label: { Label("Chat", systemImage: "text.bubble") }
                }
                let lines = summary(cursors: cursors, selections: selections)
                if !lines.isEmpty {
                    Section("On this canvas") {
                        ForEach(lines, id: \.self) { Text($0) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    HStack(spacing: -6) {
                        ForEach(peers.prefix(3)) { member in
                            WAvatar(name: name(member.id), seed: member.id, size: 20)
                                .overlay(Circle().stroke(LiveColor.of(member.id), lineWidth: 2))
                        }
                    }
                    Text(peers.count == 1 ? "1 here" : "\(peers.count) here")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WTheme.ink)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(WTheme.hairlineStrong, lineWidth: 1))
                .contentShape(Capsule())
            }
            .accessibilityLabel(peers.count == 1 ? "1 teammate on this canvas" : "\(peers.count) teammates on this canvas")
            .accessibilityValue(summary(cursors: cursors, selections: selections).joined(separator: ". "))
            .accessibilityHint(chatAllowed ? "Point at a step or send a short message" : "Point at a step")
            .padding(12)
        case .pointing:
            LivePointBar(width: width, chatAvailable: chatAllowed,
                         onChat: { start(room, chat: true) }, onDone: { endMode() })
        case .chatting:
            LiveChatBar(draft: $draft, focused: $chatFocused, width: width, failed: sendFailed, surface: "canvas",
                        onSend: { send(room) }, onClose: { endMode() })
        }
    }

    // MARK: Actions

    /// An explicit start re-arms a room the background left silent, and places the pointer on the selected card.
    private func start(_ room: LiveRoom, chat: Bool) {
        guard eligible, !chat || chatAllowed else { return }
        if !room.broadcasting { room.broadcasting = true }
        guard room.isLive else { return }
        hovering = false
        if room.localPoint == nil { room.pushCursor(anchor) }
        sendFailed = false
        mode = chat ? .chatting : .pointing
        if chat { chatFocused = true }
    }

    /// Where a new pointer starts: the selected card, else the first card, else the canvas origin.
    private var anchor: LivePoint {
        let node = shared.first.flatMap { id in nodes.first { $0.id == id } } ?? nodes.first
        guard let frame = node?.frame else { return LivePoint(x: 0, y: 0) }
        return LivePoint(x: frame.midX.rounded(), y: frame.minY.rounded())
    }

    /// Sends the line, which the room clears after a few seconds; a declined line stays in the field to retry.
    private func send(_ room: LiveRoom) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .chatting, !text.isEmpty, chatAllowed else { return }
        if room.sendChat(text, at: anchor) {
            draft = ""
            sendFailed = false
        } else {
            sendFailed = true
            AccessibilityNotification.Announcement("Message not sent").post()
        }
    }

    /// Chat stopped being allowed here: the line, error and focus go, and pointing carries on while it may.
    private func revokeChat() {
        draft = ""
        sendFailed = false
        chatFocused = false
        room?.clearChat()
        if mode == .chatting { mode = eligible ? .pointing : .off }
    }

    private func endMode() {
        draft = ""
        sendFailed = false
        chatFocused = false
        if mode != .off || hovering { room?.clearCursor() }
        hovering = false
        mode = .off
    }

    // MARK: Words

    private func name(_ userID: String) -> String {
        realtime.presence.identity(of: userID)?.name ?? "Teammate"
    }

    /// The card nearest a spot, for saying where a teammate points instead of coordinates.
    private func nearest(_ point: LivePoint) -> LiveCanvasNode? {
        let spot = CGPoint(x: point.x, y: point.y)
        return nodes.min { distance($0.frame, spot) < distance($1.frame, spot) }
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    private func summary(cursors: [LiveCursor], selections: [LiveSelection]) -> [String] {
        let labels = Dictionary(nodes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        var lines: [String] = []
        for selection in selections {
            let names = selection.ids.compactMap { labels[$0] }
            guard !names.isEmpty else { continue }
            lines.append("\(name(selection.userID)) selected \(names.prefix(3).joined(separator: ", "))")
        }
        for cursor in cursors {
            guard let node = nearest(cursor.point) else { continue }
            lines.append("\(name(cursor.userID)) is pointing near \(node.label)")
        }
        return lines
    }

    /// Reads a new chat line aloud once, for members who cannot see the bubble.
    private func announce(_ cursors: [LiveCursor]) {
        var next: [String: String] = [:]
        for cursor in cursors {
            guard let chat = cursor.chat else { continue }
            next[cursor.userID] = chat
            if announced[cursor.userID] != chat {
                AccessibilityNotification.Announcement("\(name(cursor.userID)) says: \(chat)").post()
            }
        }
        announced = next
    }
}
