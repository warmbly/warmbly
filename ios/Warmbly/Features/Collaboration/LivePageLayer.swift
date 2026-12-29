import SwiftUI

/// A teammate's stable color, the same hash and palette as the web's `cursorColor`.
enum LiveColor {
    private static let palette: [UInt32] = [0x0EA5E9, 0x8B5CF6, 0xEC4899, 0xF97316, 0x10B981, 0xEAB308, 0xEF4444, 0x14B8A6]

    static func of(_ userID: String) -> Color {
        var hash: UInt32 = 0
        for unit in userID.utf16 { hash = hash &* 31 &+ UInt32(unit) }
        let rgb = palette[Int(hash % UInt32(palette.count))]
        return Color(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

/// Holds one live room for as long as the view is on screen with that resource (nil leaves it).
struct LiveRoomModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let resource: String?
    @Binding var room: LiveRoom?

    func body(content: Content) -> some View {
        content
            .onAppear { sync(resource) }
            .onChange(of: resource) { _, next in sync(next) }
            .onDisappear { sync(nil) }
    }

    private func sync(_ next: String?) {
        let key = next.flatMap(LiveLimits.resource)
        if room?.resource == key, key != nil { return }
        if room == nil, key == nil { return }
        if let room { env.realtime.live.leave(room) }
        room = key.flatMap { env.realtime.live.join($0) }
    }
}

extension View {
    /// Joins the shared live room for `resource` (a canvas, a board) while on screen; pair with the room's push and stream APIs.
    func liveRoom(_ resource: String?, room: Binding<LiveRoom?>) -> some View {
        modifier(LiveRoomModifier(resource: resource, room: room))
    }

    /// Silences the page pointer layer while this surface (with a pointer layer of its own) is shown.
    func suppressesLivePageLayer(_ active: Bool = true) -> some View {
        modifier(LivePageSuppression(active: active))
    }
}

private struct LivePageSuppression: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let active: Bool
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { env.realtime.suppressLivePage(token, active) }
            .onChange(of: active) { _, value in env.realtime.suppressLivePage(token, value) }
            .onDisappear { env.realtime.suppressLivePage(token, false) }
    }
}

/// Teammates' approximate pointers on this page plus a touch pointer and chat mode; off-screen spots pin to an edge arrow.
struct LivePageLayer: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    @State private var room: LiveRoom?
    @State private var mode: Mode = .off
    @State private var draft = ""
    @State private var sendFailed = false
    @State private var announced: [String: String] = [:]
    @FocusState private var chatFocused: Bool

    enum Mode { case off, pointing, chatting }

    private var realtime: RealtimeService { env.realtime }

    /// The shared page room, only while someone else is on the same page and activity may be shared.
    private var resource: String? {
        guard realtime.livePageSuppressors.isEmpty, realtime.effectivePolicy?.activity == true,
              realtime.connectionState == .connected, let page = realtime.currentPage, !peers.isEmpty else { return nil }
        return "page:\(page)"
    }

    private var peers: [PresenceMember] {
        guard let page = realtime.currentPage else { return [] }
        let me = env.session.user?.id
        return realtime.presence.online.filter { $0.id != me && realtime.presence.identity(of: $0.id)?.page == page }
    }

    /// Frames may leave now: a room, a teammate here, an active scene, a live socket and activity sharing.
    private var eligible: Bool {
        room != nil && LiveEligibility.allows(realtime, scenePhase: scenePhase, hasPeers: !peers.isEmpty)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if let room {
                    cursors(room, size: geo.size)
                    if eligible {
                        if mode == .pointing {
                            pointerSurface(room, size: geo.size)
                        }
                        controls(room, size: geo.size)
                    }
                }
            }
        }
        .liveRoom(resource, room: $room)
        .onChange(of: room?.resource) { _, _ in
            endMode()
            room?.broadcasting = eligible
        }
        // Background, a dropped socket or a policy change ends sharing; returning re-arms it without a pointer.
        .onChange(of: eligible) { _, now in
            if !now { endMode() }
            room?.broadcasting = now
        }
        .onChange(of: LiveEligibility.sharingKey(realtime)) { _, _ in
            endMode()
            announced = [:]
        }
        .onChange(of: chatAllowed) { _, now in
            if !now { revokeChat(); announced = [:] }
        }
        .onChange(of: draft) { _, _ in sendFailed = false }
        .onDisappear { endMode() }
    }

    // MARK: Remote pointers

    private func cursors(_ room: LiveRoom, size: CGSize) -> some View {
        // Text shows only where chat is readable now, whatever a frame carried.
        let readable = LiveEligibility.chatAllows(realtime, resource: room.resource)
        let list = room.cursors.values.sorted { $0.userID < $1.userID }.map { cursor in
            var cursor = cursor
            if !readable { cursor.chat = nil }
            return cursor
        }
        var pointers = list.map { cursor in
            LivePointerModel(id: cursor.userID, name: realtime.presence.identity(of: cursor.userID)?.name ?? "Teammate",
                             color: LiveColor.of(cursor.userID), chat: cursor.chat, point: CGPoint(x: cursor.point.x, y: cursor.point.y))
        }
        if let local = room.localPoint, mode != .off, eligible {
            pointers.append(LivePointerModel(id: "self", name: "You", color: LiveColor.of(env.session.user?.id ?? ""),
                                             chat: readable ? room.localChat : nil, point: CGPoint(x: local.x, y: local.y)))
        }
        return LivePointerField(pointers: pointers)
            .frame(width: size.width, height: size.height)
            .clipped()
            .onChange(of: list.map { "\($0.userID)|\($0.chat ?? "")" }) { _, _ in announceChats(list) }
    }

    /// Reads a new chat line aloud once, for members who cannot see the bubble.
    private func announceChats(_ list: [LiveCursor]) {
        var next: [String: String] = [:]
        for cursor in list {
            guard let chat = cursor.chat else { continue }
            next[cursor.userID] = chat
            if announced[cursor.userID] != chat {
                let name = realtime.presence.identity(of: cursor.userID)?.name ?? "A teammate"
                AccessibilityNotification.Announcement("\(name) says: \(chat)").post()
            }
        }
        announced = next
    }

    // MARK: Pointer mode

    /// Only in pointer mode does this layer take touches; otherwise the page scrolls and taps as usual.
    private func pointerSurface(_ room: LiveRoom, size: CGSize) -> some View {
        Color.black.opacity(0.02)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                room.pushCursor(LivePoint(x: value.location.x, y: value.location.y))
            })
            .accessibilityElement()
            .accessibilityLabel("Pointer area")
            .accessibilityHint("Drag to show teammates a spot on this page")
            .accessibilityAction(named: "Point at the middle") {
                room.pushCursor(LivePoint(x: size.width / 2, y: size.height / 2))
            }
    }

    // MARK: Controls

    /// Chat is offered only where the member's chat surfaces cover this room, as the server gates it.
    private var chatAllowed: Bool {
        eligible && LiveEligibility.chatAllows(realtime, resource: room?.resource)
    }

    @ViewBuilder
    private func controls(_ room: LiveRoom, size: CGSize) -> some View {
        switch mode {
        case .off:
            Menu {
                Button { startPointing(room, size: size) } label: { Label("Point", systemImage: "hand.point.up.left") }
                if chatAllowed {
                    Button { startChat(room, size: size) } label: { Label("Chat", systemImage: "text.bubble") }
                }
            } label: {
                HStack(spacing: 6) {
                    HStack(spacing: -6) {
                        ForEach(peers.prefix(3)) { member in
                            WAvatar(name: realtime.presence.identity(of: member.id)?.name ?? "?", seed: member.id, size: 20)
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
            .accessibilityLabel(peers.count == 1 ? "1 teammate on this page" : "\(peers.count) teammates on this page")
            .accessibilityHint(chatAllowed ? "Point at something or send a short message" : "Point at something")
            .padding(12)
        case .pointing:
            LivePointBar(width: size.width, chatAvailable: chatAllowed,
                         onChat: { startChat(room, size: size) }, onDone: { endMode() })
        case .chatting:
            LiveChatBar(draft: $draft, focused: $chatFocused, width: size.width, failed: sendFailed, surface: "page",
                        onSend: { send(room, size: size) }, onClose: { endMode() })
        }
    }

    private func startPointing(_ room: LiveRoom, size: CGSize) {
        guard arm(room) else { return }
        mode = .pointing
        if room.localPoint == nil { room.pushCursor(LivePoint(x: size.width / 2, y: size.height / 3)) }
    }

    private func startChat(_ room: LiveRoom, size: CGSize) {
        guard arm(room), chatAllowed else { return }
        if room.localPoint == nil { room.pushCursor(LivePoint(x: size.width / 2, y: size.height / 3)) }
        sendFailed = false
        mode = .chatting
        chatFocused = true
    }

    /// An explicit start re-arms a room the background left silent, only while sharing is allowed.
    private func arm(_ room: LiveRoom) -> Bool {
        guard eligible else { return false }
        if !room.broadcasting { room.broadcasting = true }
        return room.isLive
    }

    /// Sends the line, which the room clears after a few seconds; a declined line stays in the field to retry.
    private func send(_ room: LiveRoom, size: CGSize) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .chatting, !text.isEmpty, chatAllowed else { return }
        if room.sendChat(text, at: LivePoint(x: size.width / 2, y: size.height / 3)) {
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
        if mode != .off { room?.clearCursor() }
        mode = .off
    }
}
