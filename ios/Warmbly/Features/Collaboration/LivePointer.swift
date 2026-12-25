import SwiftUI

/// One pointer to draw: who, where in the layer's own points, and any chat riding it.
struct LivePointerModel: Identifiable, Equatable {
    let id: String
    let name: String
    let color: Color
    let chat: String?
    let point: CGPoint
}

/// Teammates' pointers over a surface; each stays fully on screen, and one beyond the edge points toward its spot.
struct LivePointerField: View {
    let pointers: [LivePointerModel]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(pointers) { pointer in
                    LivePointerPlacement(point: pointer.point) {
                        LivePointerArrow(color: pointer.color, direction: direction(pointer.point, in: geo.size))
                        LivePointerTag(name: pointer.name, color: pointer.color, chat: pointer.chat)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pointer.point)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The angle toward a spot beyond the visible area, or nil when it is on screen.
    private func direction(_ point: CGPoint, in size: CGSize) -> Angle? {
        let x = min(max(point.x, 0), max(size.width - LivePointerPlacement.arrowSize, 0))
        let y = min(max(point.y, 0), max(size.height - LivePointerPlacement.arrowSize, 0))
        guard x != point.x || y != point.y else { return nil }
        return .radians(atan2(point.y - y, point.x - x) + .pi / 2)
    }
}

/// Places the arrow at the spot (clamped to the bounds) and its tag beside it, flipped so the whole tag stays inside.
struct LivePointerPlacement: Layout {
    static let arrowSize: CGFloat = 18
    let point: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let arrow = subviews[0].sizeThatFits(.unspecified)
        let tag = subviews[1].sizeThatFits(ProposedViewSize(width: min(220, bounds.width), height: nil))
        let ax = min(max(point.x, 0), max(bounds.width - arrow.width, 0))
        let ay = min(max(point.y, 0), max(bounds.height - arrow.height, 0))
        subviews[0].place(at: CGPoint(x: bounds.minX + ax, y: bounds.minY + ay), proposal: .unspecified)
        var tx = ax + arrow.width * 0.6
        var ty = ay + arrow.height
        if tx + tag.width > bounds.width { tx = ax - tag.width + arrow.width * 0.4 }
        if ty + tag.height > bounds.height { ty = ay - tag.height }
        tx = min(max(tx, 0), max(bounds.width - tag.width, 0))
        ty = min(max(ty, 0), max(bounds.height - tag.height, 0))
        subviews[1].place(at: CGPoint(x: bounds.minX + tx, y: bounds.minY + ty),
                          proposal: ProposedViewSize(width: tag.width, height: tag.height))
    }
}

private struct LivePointerArrow: View {
    let color: Color
    /// Set when the spot is off screen: the arrow turns toward it.
    let direction: Angle?

    var body: some View {
        Image(systemName: direction == nil ? "location.north.fill" : "arrow.up.circle.fill")
            .font(.system(size: 14, weight: .bold))
            .rotationEffect(direction ?? .degrees(-30))
            .foregroundStyle(color)
            .frame(width: LivePointerPlacement.arrowSize, height: LivePointerPlacement.arrowSize)
    }
}

private struct LivePointerTag: View {
    let name: String
    let color: Color
    let chat: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
            if let chat {
                Text(chat)
                    .font(.system(size: 12))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: 200, alignment: .leading)
        .background(color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Whether live frames may go out: workspace policy, a live socket, an active scene and a teammate on the same surface.
@MainActor
enum LiveEligibility {
    static func allows(_ realtime: RealtimeService, scenePhase: ScenePhase, hasPeers: Bool) -> Bool {
        hasPeers && scenePhase == .active && realtime.connectionState == .connected && realtime.effectivePolicy?.activity == true
    }

    /// Whether chat on `resource` is offered: activity is shared and the member's chat surfaces cover it, as the server gates it.
    static func chatAllows(_ realtime: RealtimeService, resource: String?) -> Bool {
        guard let resource, let policy = realtime.effectivePolicy, policy.activity else { return false }
        return policy.chatSurfaces.allows(resource)
    }

    /// Like `scopeKey` but blind to chat surfaces, so losing chat alone keeps pointing.
    static func sharingKey(_ realtime: RealtimeService) -> String {
        guard let policy = realtime.effectivePolicy else { return "" }
        return "\(policy.userID)|\(policy.orgID)|\(policy.activity)"
    }

    /// Changes whenever the member, workspace or what they may share changes, so local cues end at once.
    static func scopeKey(_ realtime: RealtimeService) -> String {
        guard let policy = realtime.effectivePolicy else { return "" }
        return "\(policy.userID)|\(policy.orgID)|\(policy.activity)|\(policy.chatSurfaces.rawValue)"
    }
}

// MARK: - Mode bars

/// The bar shown while pointing: what a drag does, Chat when it is allowed here, and Done.
struct LivePointBar: View {
    let width: CGFloat
    let chatAvailable: Bool
    let onChat: () -> Void
    let onDone: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = LiveBarLayout.stacked(width: width, typeSize: typeSize)
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        LiveBarChrome {
            layout {
                Label {
                    Text("Drag to point. Spots are approximate on other layouts.")
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "hand.point.up.left").foregroundStyle(WTheme.accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }
                    VStack(alignment: .leading, spacing: 8) { actions }
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if chatAvailable {
            Button(action: onChat) { Label("Chat", systemImage: "text.bubble").liveTarget() }
                .buttonStyle(.bordered)
                .accessibilityHint("Send a short message beside your pointer")
        }
        Button(action: onDone) { Text("Done").fontWeight(.semibold).liveTarget() }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.cancelAction)
            .accessibilityHint("Stops pointing and removes your pointer for teammates")
    }
}

/// The bar shown while chatting: the line, the room left in it, Send and Close, stacking when space or text size needs it.
struct LiveChatBar: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let width: CGFloat
    /// The last Send was declined; the line stays for another try.
    let failed: Bool
    /// "page" or "canvas", for the hint.
    let surface: String
    let onSend: () -> Void
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var room: Int { LiveLimits.chatRoom(draft) }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let layout = LiveBarLayout.stacked(width: width, typeSize: typeSize)
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        LiveBarChrome {
            VStack(alignment: .leading, spacing: 6) {
                layout {
                    TextField("Message teammates here", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .frame(minHeight: 44)
                        .focused(focused)
                        .submitLabel(.send)
                        .onSubmit { if !empty { onSend() } }
                        .onKeyPress(.escape) { onClose(); return .handled }
                        .accessibilityLabel("Message")
                        .accessibilityHint("Shown next to your pointer for a few seconds, only to teammates on this \(surface). Nothing is saved.")
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { counter; Spacer(minLength: 0); close; send }
                        VStack(alignment: .leading, spacing: 8) { counter; HStack(spacing: 8) { close; send } }
                        VStack(alignment: .leading, spacing: 8) { counter; send; close }
                    }
                }
                if failed {
                    Label("Not sent. Check your connection and try again.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: draft) { _, value in
            // Both wire limits apply in the field, so what is shown is exactly what can be sent.
            let bounded = LiveLimits.bounded(value, graphemes: LiveLimits.chatGraphemes, bytes: LiveLimits.chatBytes)
            guard bounded != value else { return }
            draft = bounded
            AccessibilityNotification.Announcement("Message length limit reached").post()
        }
    }

    private var counter: some View {
        Text(room == 0 ? "Full" : "\(room) left")
            .font(.footnote.monospacedDigit())
            .foregroundStyle(room == 0 ? WTheme.ink : WTheme.inkTertiary)
            .accessibilityLabel(room == 0 ? "Message is at its length limit" : "Room for \(room) more characters")
    }

    private var send: some View {
        Button(action: onSend) { Text(failed ? "Retry" : "Send").fontWeight(.semibold).liveTarget() }
            .buttonStyle(.borderedProminent)
            .disabled(empty)
            .accessibilityLabel(failed ? "Retry sending" : "Send message")
    }

    private var close: some View {
        Button(action: onClose) { Text("Close").liveTarget() }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close chat")
            .accessibilityHint("Discards the message and removes your pointer")
    }
}

/// When a mode bar stacks: narrow surfaces and accessibility text sizes.
enum LiveBarLayout {
    static func stacked(width: CGFloat, typeSize: DynamicTypeSize) -> Bool {
        typeSize.isAccessibilitySize || width < 520
    }
}

private struct LiveBarChrome<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(WTheme.hairlineStrong, lineWidth: 1))
            .frame(maxWidth: 560, alignment: .leading)
            .padding(12)
    }
}

private extension View {
    /// A 44 point minimum touch target.
    func liveTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}
