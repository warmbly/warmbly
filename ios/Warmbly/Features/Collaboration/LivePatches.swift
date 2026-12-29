import SwiftUI

/// The web dashboard's CRM `live:patch` resources and payloads (`useLivePatch` callers).
enum LiveCRMPatch {
    static let tasks = "crm_tasks"
    static let pipelines = "crm_pipelines"

    static func deals(_ pipelineID: String?) -> String? {
        guard let pipelineID, !pipelineID.isEmpty else { return nil }
        return "crm_deals:\(pipelineID)"
    }

    static let taskChange: [String: LivePatchValue] = ["kind": .string("task_change")]
    static let pipelineChange: [String: LivePatchValue] = ["kind": .string("pipeline_change")]

    static func dealMove(_ dealID: String, stageID: String) -> [String: LivePatchValue] {
        ["kind": .string("deal_move"), "deal_id": .string(dealID), "stage_id": .string(stageID)]
    }

    static func dealDrag(_ dealID: String, on: Bool) -> [String: LivePatchValue] {
        ["kind": .string("deal_drag"), "deal_id": .string(dealID), "on": .bool(on)]
    }
}

extension LivePatch {
    func text(_ key: String) -> String? {
        if case let .string(value)? = data[key] { return value }
        return nil
    }

    func flag(_ key: String) -> Bool? {
        if case let .bool(value)? = data[key] { return value }
        return nil
    }
}

extension LiveEligibility {
    /// Someone else is online in this workspace, so a patch hint has a reader.
    static func hasTeammates(_ realtime: RealtimeService, me: String?) -> Bool {
        realtime.presence.online.contains { $0.id != me }
    }
}

/// Patch hints sent after a successful write; they only ask teammates to refetch and never carry the change itself.
@MainActor
enum LiveSignal {
    /// Sends `data` on `resource` when the write's workspace is still open and sharing activity is allowed.
    static func send(_ env: AppEnvironment, _ resource: String?, _ data: [String: LivePatchValue], orgID: String?) {
        let realtime = env.realtime
        guard let resource, let orgID, realtime.effectivePolicy?.orgID == orgID, realtime.canSendLive,
              LiveEligibility.hasTeammates(realtime, me: env.session.user?.id),
              let room = realtime.live.join(resource) else { return }
        let was = room.broadcasting
        room.broadcasting = true
        room.pushPatch(data)
        if !was { room.broadcasting = false }
        realtime.live.leave(room)
    }
}

/// Runs a refetch once per burst, so patch hints and audit pulses landing together read once.
@MainActor
final class LiveRefreshGate {
    private var pending: Task<Void, Never>?

    func request(after delay: Duration = .milliseconds(300), _ work: @escaping @MainActor () async -> Void) {
        pending?.cancel()
        pending = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

/// Deals a teammate is dragging on this board, each with the web's 20 second deadline.
struct LiveDragMarks: Equatable {
    struct Mark: Equatable {
        let userID: String
        let until: ContinuousClock.Instant
    }

    private(set) var marks: [String: Mark] = [:]
    static let deadline: Duration = .seconds(20)

    var isEmpty: Bool { marks.isEmpty }

    /// Applies a `deal_drag` hint; returns false for any other patch.
    mutating func apply(_ patch: LivePatch) -> Bool {
        guard patch.text("kind") == "deal_drag", let dealID = patch.text("deal_id"), !dealID.isEmpty else { return false }
        if patch.flag("on") == true {
            marks[dealID] = Mark(userID: patch.userID, until: .now + Self.deadline)
        } else {
            marks.removeValue(forKey: dealID)
        }
        return true
    }

    mutating func prune(now: ContinuousClock.Instant = .now) {
        let expired = marks.filter { $0.value.until <= now }.map(\.key)
        expired.forEach { marks.removeValue(forKey: $0) }
    }

    mutating func clear() {
        if !marks.isEmpty { marks = [:] }
    }
}

/// Who is moving a deal, for its ring and its spoken description.
struct LiveDragCue: Equatable {
    let userID: String
    let name: String
    var color: Color { LiveColor.of(userID) }
}

extension View {
    /// Receives and sends patch hints on `resource`; handlers refetch through their scoped store, never applying a hint as data.
    func livePatches(_ resource: String?, room: Binding<LiveRoom?>,
                     perform: @escaping @MainActor (LivePatch) -> Void) -> some View {
        modifier(LivePatchListener(resource: resource, room: room, perform: perform))
    }

    /// A deal-ring overlay: the teammate's color around the card, their name in a tag, and the same words for VoiceOver.
    func liveDragRing(_ cue: LiveDragCue?, cornerRadius: CGFloat = 16) -> some View {
        modifier(LiveDragRing(cue: cue, cornerRadius: cornerRadius))
    }
}

private struct LivePatchListener: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let resource: String?
    @Binding var room: LiveRoom?
    let perform: @MainActor (LivePatch) -> Void

    private var key: String? {
        env.realtime.effectivePolicy?.activity == true ? resource : nil
    }

    private var eligible: Bool {
        room != nil && LiveEligibility.allows(env.realtime, scenePhase: scenePhase,
                                              hasPeers: LiveEligibility.hasTeammates(env.realtime, me: env.session.user?.id))
    }

    func body(content: Content) -> some View {
        content
            .liveRoom(key, room: $room)
            .task(id: room.map { ObjectIdentifier($0) }) {
                guard let room else { return }
                room.broadcasting = eligible
                for await patch in room.patches() {
                    guard !Task.isCancelled else { return }
                    perform(patch)
                }
            }
            .onChange(of: eligible) { _, now in room?.broadcasting = now }
    }
}

private struct LiveDragRing: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let cue: LiveDragCue?
    let cornerRadius: CGFloat
    @State private var dim = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .opacity(cue == nil ? 1 : (dim ? 0.65 : 0.85))
            .overlay {
                if let cue {
                    shape.strokeBorder(cue.color, lineWidth: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let cue {
                    Text("\(cue.name) is moving")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(cue.color, in: Capsule())
                        .offset(x: -8, y: -9)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue(cue.map { "\($0.name) is moving this deal" } ?? "")
            .task(id: cue) {
                dim = false
                guard cue != nil, !reduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.8)) { dim.toggle() }
                }
            }
    }
}
