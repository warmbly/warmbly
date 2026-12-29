import CoreFoundation
import Foundation
import Observation

// MARK: - Policy

/// Surfaces whose cursor-chat text this member may read, mirroring the server's `can_see_live_chat?`.
struct LiveChatSurfaces: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let unibox = LiveChatSurfaces(rawValue: 1 << 0)
    static let campaigns = LiveChatSurfaces(rawValue: 1 << 1)
    static let contacts = LiveChatSurfaces(rawValue: 1 << 2)
    static let mailboxes = LiveChatSurfaces(rawValue: 1 << 3)
    static let settings = LiveChatSurfaces(rawValue: 1 << 4)

    /// Whether chat typed on `resource` may be shown; unknown surfaces are allowed, as on the server.
    func allows(_ resource: String) -> Bool {
        func on(_ prefixes: [String]) -> Bool { prefixes.contains { resource.hasPrefix($0) } }
        if on(["thread:", "page:/app/unibox"]) { return contains(.unibox) }
        if on(["campaign:", "page:/app/campaigns"]) { return contains(.campaigns) }
        if on(["contact:", "deal:", "task:", "page:/app/contacts", "page:/app/crm"]) { return contains(.contacts) }
        if on(["mailbox:", "page:/app/emails"]) { return contains(.mailboxes) }
        if on(["page:/app/settings"]) { return contains(.settings) }
        return true
    }
}

/// What the member on screen may share and see in the open workspace; nil means nothing at all.
struct CollaborationPolicy: Equatable, Sendable {
    var userID: String
    var orgID: String
    /// Teammates online at all; false for a restricted member, whom the server never tracks.
    var presence: Bool
    /// Page, record, pointers, chat, selections and patches; false when the workspace hides activity or in a client view.
    var activity: Bool
    var chatSurfaces: LiveChatSurfaces
}

// MARK: - Wire limits

/// The server's sanitizers (`org_channel.ex`), applied before sending so nothing is cut differently on the wire.
enum LiveLimits {
    static let resourceGraphemes = 160
    static let resourceBytes = 640
    static let chatGraphemes = 120
    static let chatBytes = 480
    static let selectionCount = 100
    static let idGraphemes = 64
    static let idBytes = 256
    static let patchKeys = 20
    static let patchString = 200
    /// Pointer and node frames, about 22 a second like the web.
    static let frameInterval: Duration = .milliseconds(45)
    static let cursorHeartbeat: Duration = .milliseconds(2500)
    static let cursorTTL: Duration = .seconds(5)
    static let selectionHeartbeat: Duration = .seconds(5)
    static let selectionTTL: Duration = .seconds(12)
    static let nodeTTL: Duration = .seconds(3)
    /// Kept under the channel's 50 a second, burst 60 bucket so throttled frames are not dropped there.
    static let sendRate = 40.0
    static let sendBurst = 48.0

    static func bounded(_ raw: String, graphemes: Int, bytes: Int) -> String {
        var text = String(raw.prefix(graphemes))
        while text.utf8.count > bytes { text.removeLast() }
        return text
    }

    /// A trimmed, bounded identifier, or nil when nothing is left.
    static func resource(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let value = bounded(trimmed, graphemes: resourceGraphemes, bytes: resourceBytes)
        return value.isEmpty ? nil : value
    }

    static func chat(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let value = bounded(raw, graphemes: chatGraphemes, bytes: chatBytes)
        return value.isEmpty ? nil : value
    }

    /// Room left in a chat line in single-byte characters, never negative; zero when either wire limit is reached.
    static func chatRoom(_ text: String) -> Int {
        let bytesLeft = max(0, chatBytes - text.utf8.count)
        return max(0, min(chatGraphemes - text.count, (bytesLeft * chatGraphemes + chatBytes - 1) / chatBytes))
    }

    static func ids(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in raw.prefix(150) {
            let value = bounded(id, graphemes: idGraphemes, bytes: idBytes)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            out.append(value)
            if out.count == selectionCount { break }
        }
        return out
    }

    static func coordinate(_ value: Double) -> Double {
        value.isFinite ? min(max(value, -1_000_000), 1_000_000) : 0
    }
}

// MARK: - Values

/// A point in the surface's own space: canvas space on a canvas, the page's content area in points elsewhere.
struct LivePoint: Equatable, Hashable, Sendable {
    var x: Double
    var y: Double
}

struct LiveCursor: Identifiable, Equatable, Sendable {
    var id: String { userID }
    let userID: String
    var point: LivePoint
    /// Chat riding this teammate's frames; nil when not chatting or not readable here.
    var chat: String?
    var lastSeen: ContinuousClock.Instant
}

struct LiveSelection: Identifiable, Equatable, Sendable {
    var id: String { userID }
    let userID: String
    /// Never empty: an empty frame removes the entry.
    var ids: [String]
    var lastSeen: ContinuousClock.Instant
}

struct LiveNodeMove: Identifiable, Equatable, Sendable {
    var id: String { nodeID }
    let userID: String
    let nodeID: String
    var point: LivePoint
    /// False on the final position of a drag.
    var dragging: Bool
    var receivedAt: ContinuousClock.Instant
}

enum LivePatchValue: Equatable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)

    fileprivate var wire: Any {
        switch self {
        case let .string(text): LiveLimits.bounded(text, graphemes: LiveLimits.patchString, bytes: LiveLimits.patchString * 4)
        case let .number(value): value.isFinite ? value : 0
        case let .bool(value): value
        }
    }

    fileprivate static func parse(_ raw: Any) -> LivePatchValue? {
        if let number = raw as? NSNumber {
            // JSON booleans arrive as NSNumber too; CFBoolean tells them apart.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        }
        if let text = raw as? String { return .string(String(text.prefix(LiveLimits.patchString))) }
        return nil
    }
}

/// A teammate's hint about shared state; the durable refetch stays the source of truth.
struct LivePatch: Equatable, Sendable {
    let userID: String
    let data: [String: LivePatchValue]
    let receivedAt: ContinuousClock.Instant
}

// MARK: - Room

/// One shared surface (`resource`): teammates' pointers, selections, node moves and patches, and this member's outgoing frames.
@MainActor
@Observable
final class LiveRoom {
    let resource: String
    private(set) var cursors: [String: LiveCursor] = [:]
    private(set) var selections: [String: LiveSelection] = [:]
    /// Nodes teammates are dragging or just dropped, by node id.
    private(set) var movingNodes: [String: LiveNodeMove] = [:]
    /// Whether this member broadcasts here; owners turn it on when someone is on the surface.
    var broadcasting = false {
        didSet { if oldValue, !broadcasting { stopLocal(announce: true) } }
    }
    /// This member's pointer as last sent, for drawing it locally; nil when not placed.
    private(set) var localPoint: LivePoint?
    private(set) var localChat: String?

    @ObservationIgnored fileprivate weak var store: LiveStore?
    @ObservationIgnored fileprivate var refs = 0
    @ObservationIgnored private var nodeStreams: [UUID: AsyncStream<LiveNodeMove>.Continuation] = [:]
    @ObservationIgnored private var patchStreams: [UUID: AsyncStream<LivePatch>.Continuation] = [:]

    @ObservationIgnored private var cursorSentAt: ContinuousClock.Instant?
    @ObservationIgnored private var cursorPending: LivePoint?
    @ObservationIgnored private var cursorTimer: Task<Void, Never>?
    @ObservationIgnored private var cursorHeartbeat: Task<Void, Never>?
    @ObservationIgnored private var nodeSentAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var nodePending: [String: (LivePoint, Bool)] = [:]
    @ObservationIgnored private var nodeTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var selectionSent: [String] = []
    @ObservationIgnored private var selectionHeartbeat: Task<Void, Never>?
    @ObservationIgnored private var chatExpiry: Task<Void, Never>?

    /// How long a sent line rides the pointer before it clears.
    static let chatLinger: Duration = .milliseconds(3500)

    fileprivate init(resource: String) {
        self.resource = resource
    }

    /// Whether frames leave this device now: policy, socket and the owner's `broadcasting` all allow it.
    var isLive: Bool { broadcasting && (store?.canSend ?? false) }

    /// Whether chat may be typed and sent here now: live, and the member's chat surfaces cover this resource.
    var canChat: Bool { isLive && (store?.chatAllowed(resource) ?? false) }

    // MARK: Incoming streams

    /// Teammates' node moves on this surface, in arrival order; ends when the room is left.
    func nodeMoves() -> AsyncStream<LiveNodeMove> {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveNodeMove.self, bufferingPolicy: .bufferingNewest(64))
        nodeStreams[UUID()] = continuation
        return stream
    }

    /// Teammates' patch hints on this surface; ends when the room is left.
    func patches() -> AsyncStream<LivePatch> {
        let (stream, continuation) = AsyncStream.makeStream(of: LivePatch.self, bufferingPolicy: .bufferingNewest(32))
        patchStreams[UUID()] = continuation
        return stream
    }

    // MARK: Outgoing

    /// Moves this member's pointer; leading and trailing throttled, so the resting spot is always sent.
    func pushCursor(_ point: LivePoint) {
        guard isLive else { return }
        let point = LivePoint(x: LiveLimits.coordinate(point.x), y: LiveLimits.coordinate(point.y))
        let now = ContinuousClock.now
        if let sent = cursorSentAt, now - sent < LiveLimits.frameInterval {
            cursorPending = point
            guard cursorTimer == nil else { return }
            let wait = LiveLimits.frameInterval - (now - sent)
            cursorTimer = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard let self, !Task.isCancelled else { return }
                self.cursorTimer = nil
                if let pending = self.cursorPending { self.cursorPending = nil; self.sendCursor(pending, throttled: true) }
            }
            return
        }
        cursorPending = nil
        sendCursor(point, throttled: true)
    }

    /// Takes this member's pointer off the surface for everyone.
    func clearCursor() {
        cursorTimer?.cancel(); cursorTimer = nil
        cursorPending = nil
        cursorHeartbeat?.cancel(); cursorHeartbeat = nil
        chatExpiry?.cancel(); chatExpiry = nil
        let wasPlaced = localPoint != nil
        localPoint = nil
        localChat = nil
        if wasPlaced { store?.send(kind: "cursor", ["resource": resource, "x": 0, "y": 0, "gone": true], essential: true) }
    }

    /// Sends a chat line at the pointer (or `fallback`) that clears after `chatLinger`; false when chat is disallowed or declined.
    @discardableResult
    func sendChat(_ text: String, at fallback: LivePoint? = nil) -> Bool {
        // A throttled pending position is the newer touch, so it wins over the last one sent.
        guard canChat, let line = LiveLimits.chat(text), let rawPoint = cursorPending ?? localPoint ?? fallback else { return false }
        let point = LivePoint(x: LiveLimits.coordinate(rawPoint.x), y: LiveLimits.coordinate(rawPoint.y))
        let payload: [String: Any] = ["resource": resource, "x": point.x, "y": point.y, "chat": line]
        guard store?.send(kind: "cursor", payload, essential: true) == true else { return false }
        cursorTimer?.cancel(); cursorTimer = nil
        cursorPending = nil
        cursorSentAt = .now
        localPoint = point
        localChat = line
        armCursorHeartbeat()
        chatExpiry?.cancel()
        chatExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.chatLinger)
            guard let self, !Task.isCancelled else { return }
            self.chatExpiry = nil
            if self.localChat == line { self.clearChat() }
        }
        return true
    }

    /// Takes the line off the pointer; teammates see it go with the next frame, or now when one can be sent.
    func clearChat() {
        chatExpiry?.cancel(); chatExpiry = nil
        guard localChat != nil else { return }
        localChat = nil
        if isLive, let point = localPoint {
            store?.send(kind: "cursor", ["resource": resource, "x": point.x, "y": point.y], essential: true)
        }
    }

    /// Broadcasts a node position; a drop (`dragging == false`) goes at once and replaces any pending frame.
    func pushNode(id rawID: String, at point: LivePoint, dragging: Bool) {
        guard isLive, let id = LiveLimits.ids([rawID]).first else { return }
        let point = LivePoint(x: LiveLimits.coordinate(point.x), y: LiveLimits.coordinate(point.y))
        let now = ContinuousClock.now
        if dragging, let sent = nodeSentAt[id], now - sent < LiveLimits.frameInterval {
            nodePending[id] = (point, true)
            guard nodeTimers[id] == nil else { return }
            let wait = LiveLimits.frameInterval - (now - sent)
            nodeTimers[id] = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard let self, !Task.isCancelled else { return }
                self.nodeTimers[id] = nil
                if let pending = self.nodePending.removeValue(forKey: id) { self.sendNode(id, pending.0, pending.1) }
            }
            return
        }
        nodeTimers.removeValue(forKey: id)?.cancel()
        nodePending.removeValue(forKey: id)
        sendNode(id, point, dragging)
        if !dragging { nodeSentAt.removeValue(forKey: id) }
    }

    /// Broadcasts this member's selection; unchanged lists are not resent, an empty one clears it for teammates.
    func pushSelection(_ rawIDs: [String]) {
        guard isLive else { return }
        let ids = LiveLimits.ids(rawIDs)
        guard ids != selectionSent else { return }
        selectionSent = ids
        store?.send(kind: "select", ["resource": resource, "ids": ids], essential: true)
        selectionHeartbeat?.cancel(); selectionHeartbeat = nil
        guard !ids.isEmpty else { return }
        selectionHeartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: LiveLimits.selectionHeartbeat)
                guard let self, !Task.isCancelled, self.isLive, !self.selectionSent.isEmpty else { return }
                self.store?.send(kind: "select", ["resource": self.resource, "ids": self.selectionSent], essential: false)
            }
        }
    }

    /// Sends a small scalar hint (at most 20 keys) to teammates on this surface. Nothing is saved by it.
    func pushPatch(_ data: [String: LivePatchValue]) {
        guard isLive else { return }
        var wire: [String: Any] = [:]
        for key in data.keys.sorted().prefix(LiveLimits.patchKeys) {
            guard let name = LiveLimits.resource(key), let value = data[key] else { continue }
            wire[name] = value.wire
        }
        guard !wire.isEmpty else { return }
        store?.send(kind: "patch", ["resource": resource, "data": wire], essential: true)
    }

    private func sendCursor(_ point: LivePoint, throttled: Bool) {
        guard isLive else { return }
        var payload: [String: Any] = ["resource": resource, "x": point.x, "y": point.y]
        if let chat = currentChat() { payload["chat"] = chat }
        guard store?.send(kind: "cursor", payload, essential: !throttled) == true else { return }
        cursorSentAt = .now
        localPoint = point
        armCursorHeartbeat()
    }

    private func armCursorHeartbeat() {
        guard cursorHeartbeat == nil else { return }
        cursorHeartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: LiveLimits.cursorHeartbeat)
                guard let self, !Task.isCancelled else { return }
                guard self.isLive, let point = self.localPoint else { self.cursorHeartbeat = nil; return }
                var payload: [String: Any] = ["resource": self.resource, "x": point.x, "y": point.y]
                if let chat = self.currentChat() { payload["chat"] = chat }
                self.store?.send(kind: "cursor", payload, essential: false)
            }
        }
    }

    /// The accepted line to ride the next frame, dropped (without sending) once chat is not allowed here.
    private func currentChat() -> String? {
        guard let localChat else { return nil }
        guard store?.chatAllowed(resource) == true else { dropChat(); return nil }
        return localChat
    }

    private func sendNode(_ id: String, _ point: LivePoint, _ dragging: Bool) {
        guard isLive else { return }
        if store?.send(kind: "node", ["resource": resource, "id": id, "x": point.x, "y": point.y, "dragging": dragging],
                       essential: !dragging) == true {
            nodeSentAt[id] = .now
        }
    }

    /// Ends this member's outgoing state; `announce` tells teammates where the socket still allows it.
    fileprivate func stopLocal(announce: Bool) {
        if announce, store?.canSend == true {
            if localPoint != nil { store?.send(kind: "cursor", ["resource": resource, "x": 0, "y": 0, "gone": true], essential: true) }
            if !selectionSent.isEmpty { store?.send(kind: "select", ["resource": resource, "ids": [String]()], essential: true) }
            for (id, pending) in nodePending where pending.1 {
                store?.send(kind: "node", ["resource": resource, "id": id, "x": pending.0.x, "y": pending.0.y, "dragging": false], essential: true)
            }
        }
        cursorTimer?.cancel(); cursorTimer = nil
        cursorHeartbeat?.cancel(); cursorHeartbeat = nil
        chatExpiry?.cancel(); chatExpiry = nil
        selectionHeartbeat?.cancel(); selectionHeartbeat = nil
        nodeTimers.values.forEach { $0.cancel() }
        nodeTimers = [:]
        nodePending = [:]
        nodeSentAt = [:]
        cursorPending = nil
        cursorSentAt = nil
        selectionSent = []
        localPoint = nil
        localChat = nil
    }

    // MARK: Incoming

    fileprivate func clearRemote() {
        if !cursors.isEmpty { cursors = [:] }
        if !selections.isEmpty { selections = [:] }
        if !movingNodes.isEmpty { movingNodes = [:] }
    }

    fileprivate func finish() {
        nodeStreams.values.forEach { $0.finish() }
        patchStreams.values.forEach { $0.finish() }
        nodeStreams = [:]
        patchStreams = [:]
    }

    fileprivate func receiveCursor(_ userID: String, _ payload: [String: Any], chatReadable: Bool) {
        if payload["gone"] as? Bool == true {
            cursors.removeValue(forKey: userID)
            return
        }
        let chat = chatReadable ? LiveLimits.chat(payload["chat"] as? String) : nil
        cursors[userID] = LiveCursor(userID: userID, point: Self.point(payload), chat: chat, lastSeen: .now)
    }

    fileprivate func receiveSelection(_ userID: String, _ payload: [String: Any]) {
        let ids = LiveLimits.ids((payload["ids"] as? [Any] ?? []).compactMap { $0 as? String })
        if ids.isEmpty {
            selections.removeValue(forKey: userID)
        } else {
            selections[userID] = LiveSelection(userID: userID, ids: ids, lastSeen: .now)
        }
    }

    fileprivate func receiveNode(_ userID: String, _ payload: [String: Any]) {
        guard let raw = payload["id"] as? String, let id = LiveLimits.ids([raw]).first else { return }
        let move = LiveNodeMove(userID: userID, nodeID: id, point: Self.point(payload),
                                dragging: payload["dragging"] as? Bool == true, receivedAt: .now)
        movingNodes[id] = move
        // A listener that stopped iterating is dropped on the next frame.
        for (key, continuation) in nodeStreams {
            if case .terminated = continuation.yield(move) { nodeStreams.removeValue(forKey: key) }
        }
    }

    fileprivate func receivePatch(_ userID: String, _ payload: [String: Any]) {
        guard let raw = payload["data"] as? [String: Any] else { return }
        var data: [String: LivePatchValue] = [:]
        for (key, value) in raw.prefix(LiveLimits.patchKeys) {
            if let parsed = LivePatchValue.parse(value) { data[key] = parsed }
        }
        guard !data.isEmpty else { return }
        let patch = LivePatch(userID: userID, data: data, receivedAt: .now)
        for (key, continuation) in patchStreams {
            if case .terminated = continuation.yield(patch) { patchStreams.removeValue(forKey: key) }
        }
    }

    /// Drops what went quiet; returns whether anything is left to watch.
    fileprivate func prune(now: ContinuousClock.Instant) -> Bool {
        let staleCursors = cursors.values.filter { now - $0.lastSeen > LiveLimits.cursorTTL }.map(\.userID)
        if !staleCursors.isEmpty { staleCursors.forEach { cursors.removeValue(forKey: $0) } }
        let staleSelections = selections.values.filter { now - $0.lastSeen > LiveLimits.selectionTTL }.map(\.userID)
        if !staleSelections.isEmpty { staleSelections.forEach { selections.removeValue(forKey: $0) } }
        let staleNodes = movingNodes.values.filter { now - $0.receivedAt > ($0.dragging ? LiveLimits.nodeTTL : .seconds(1)) }.map(\.nodeID)
        if !staleNodes.isEmpty { staleNodes.forEach { movingNodes.removeValue(forKey: $0) } }
        return !cursors.isEmpty || !selections.isEmpty || !movingNodes.isEmpty
    }

    /// Chat here stopped being readable: drop shown and outgoing chat without sending a frame.
    fileprivate func dropChat() {
        chatExpiry?.cancel(); chatExpiry = nil
        if localChat != nil { localChat = nil }
        for (id, cursor) in cursors where cursor.chat != nil { cursors[id]?.chat = nil }
    }

    /// Drops everything a member who left the workspace's presence still had here.
    fileprivate func forget(_ userID: String) {
        cursors.removeValue(forKey: userID)
        selections.removeValue(forKey: userID)
        for (id, move) in movingNodes where move.userID == userID { movingNodes.removeValue(forKey: id) }
    }

    private static func point(_ payload: [String: Any]) -> LivePoint {
        LivePoint(x: LiveLimits.coordinate((payload["x"] as? NSNumber)?.doubleValue ?? 0),
                  y: LiveLimits.coordinate((payload["y"] as? NSNumber)?.doubleValue ?? 0))
    }
}

// MARK: - Store

/// Ephemeral `live:*` frames for the member, workspace and socket on screen. Nothing here is logged or saved.
@MainActor
final class LiveStore {
    /// Sends one `live:<kind>` frame on the open org topic, or returns false when policy or socket refuse.
    var transport: ((_ kind: String, _ payload: [String: Any]) -> Bool)?
    /// Whether sending is allowed right now (policy, socket, scope).
    var canSendProvider: (() -> Bool)?
    /// The chat surfaces in force for the open scope; nil while no policy matches it, which denies chat.
    var chatSurfacesProvider: (() -> LiveChatSurfaces?)?

    private var rooms: [String: LiveRoom] = [:]
    private var pruneTask: Task<Void, Never>?
    private var tokens = LiveLimits.sendBurst
    private var tokensAt = ContinuousClock.now

    var canSend: Bool { canSendProvider?() ?? false }

    /// Whether chat on `resource` may be sent or shown under the current policy, as the server gates it.
    func chatAllowed(_ resource: String) -> Bool {
        chatSurfacesProvider?()?.allows(resource) ?? false
    }

    /// The room for `resource`, shared by every view on it; pair each call with `leave`.
    func join(_ resource: String) -> LiveRoom? {
        guard let key = LiveLimits.resource(resource) else { return nil }
        let room = rooms[key] ?? LiveRoom(resource: key)
        room.store = self
        room.refs += 1
        rooms[key] = room
        return room
    }

    func leave(_ room: LiveRoom) {
        guard rooms[room.resource] === room else { return }
        room.refs -= 1
        guard room.refs <= 0 else { return }
        room.stopLocal(announce: true)
        room.clearRemote()
        room.finish()
        rooms.removeValue(forKey: room.resource)
    }

    /// The open room for `resource`, if a view holds one.
    func room(_ resource: String) -> LiveRoom? { rooms[resource] }

    /// Scope changed (member, workspace, socket or policy): every remote and local state goes, nothing is announced.
    func reset() {
        for room in rooms.values {
            room.stopLocal(announce: false)
            room.clearRemote()
        }
        pruneTask?.cancel(); pruneTask = nil
        tokens = LiveLimits.sendBurst
    }

    /// The member lost chat on some surfaces while activity stays: chat in those rooms goes, nothing is sent.
    func dropChat(outside allowed: LiveChatSurfaces) {
        for room in rooms.values where !allowed.allows(room.resource) { room.dropChat() }
    }

    /// The app went to the background: tell teammates this member left each surface, then drop what was shown.
    func suspend() {
        for room in rooms.values {
            room.broadcasting = false
            room.stopLocal(announce: true)
            room.clearRemote()
        }
    }

    /// A teammate left presence; their pointers and selections go at once.
    func forget(_ userID: String) {
        rooms.values.forEach { $0.forget(userID) }
    }

    /// Applies an accepted, already scoped frame (`LIVE_*`) from `userID`.
    func receive(event: String, userID: String, payload: [String: Any], chatSurfaces: LiveChatSurfaces) {
        guard let resource = payload["resource"] as? String, let room = rooms[resource] else { return }
        switch event {
        case "LIVE_CURSOR": room.receiveCursor(userID, payload, chatReadable: chatSurfaces.allows(resource))
        case "LIVE_SELECT": room.receiveSelection(userID, payload)
        case "LIVE_NODE": room.receiveNode(userID, payload)
        case "LIVE_PATCH": room.receivePatch(userID, payload)
        default: return
        }
        armPrune()
    }

    /// Sends through the transport; throttled frames wait for the client bucket, essential ones always go.
    @discardableResult
    fileprivate func send(kind: String, _ payload: [String: Any], essential: Bool) -> Bool {
        guard canSend, let transport else { return false }
        // Last check on every path: chat never leaves for a surface the policy does not cover.
        if payload["chat"] != nil, !chatAllowed(payload["resource"] as? String ?? "") { return false }
        let now = ContinuousClock.now
        let elapsed = now - tokensAt
        tokensAt = now
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        tokens = min(LiveLimits.sendBurst, tokens + seconds * LiveLimits.sendRate)
        if !essential, tokens < 1 { return false }
        tokens = max(0, tokens - 1)
        return transport(kind, payload)
    }

    private func armPrune() {
        guard pruneTask == nil else { return }
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                var busy = false
                for room in self.rooms.values where room.prune(now: now) { busy = true }
                if !busy { self.pruneTask = nil; return }
            }
        }
    }
}

// MARK: - Presence keys

/// Record keys the web dashboard uses for presence (`usePresenceResource`), and the page each opens on the web.
enum PresenceKey {
    /// The web dashboard path for a record key, or nil for one without a page of its own.
    static func page(for resource: String) -> String? {
        let parts = resource.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        let id = parts[1]
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
        switch parts[0] {
        case "campaign": return safe.isEmpty ? "/app/campaigns" : "/app/campaigns/\(safe)"
        case "automation": return safe.isEmpty ? "/app/automations" : "/app/automations/\(safe)"
        case "form": return safe.isEmpty ? "/app/forms" : "/app/forms/\(safe)"
        case "report": return safe.isEmpty ? "/app/reports" : "/app/reports/\(safe)"
        case "thread": return "/app/unibox"
        case "social": return "/app/unibox/social"
        case "contact": return "/app/contacts"
        case "deal": return "/app/crm/deals"
        case "task": return "/app/crm/tasks"
        case "mailbox": return "/app/emails"
        case "template": return "/app/templates"
        case "integration_connection": return "/app/integrations"
        case "lead": return "/app/leads"
        default: return nil
        }
    }
}
