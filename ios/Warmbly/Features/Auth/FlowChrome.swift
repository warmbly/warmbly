import SwiftUI

// Chrome shared by every full-screen flow: one screen that fits the window,
// one top bar with the step progress, and a sky that never crams.

/// How a flow sits in its window.
enum FlowArrangement: Equatable {
    /// A phone: sky above, a full-width sheet docked to the bottom edge.
    case sheet
    /// An upright iPad or unfolded phone: the form floats on the sky as a card.
    case card
    /// A wide window: the form beside the picture, like the web.
    case split

    static func resolve(_ size: CGSize) -> FlowArrangement {
        // A phone on its side is wide but has no height to spare.
        guard size.height >= 600, size.width >= 640 else { return .sheet }
        return size.width >= 900 && size.width > size.height ? .split : .card
    }

    /// The window before the first layout pass, so a flow never opens in the wrong shape.
    @MainActor
    static func initial() -> FlowArrangement {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return resolve(scene?.effectiveGeometry.coordinateSpace.bounds.size ?? .zero)
    }
}

extension EnvironmentValues {
    @Entry var flowLayout = FlowArrangement.sheet
}

/// The frame of a full-screen flow. `sky` is what a phone shows above its
/// sheet; a bigger window shows it in the picture, or the product showcase
/// where `showcase` is set.
struct FlowScreen<Bar: View, Sky: View, Sheet: View>: View {
    var showcase = false
    @ViewBuilder var bar: () -> Bar
    @ViewBuilder var sky: () -> Sky
    @ViewBuilder var sheet: () -> Sheet

    @State private var layout = FlowArrangement.initial()

    private static var columnWidth: CGFloat { 460 }

    var body: some View {
        ZStack {
            if layout == .split {
                WTheme.canvas.ignoresSafeArea()
            } else {
                SkyBackdrop(fades: layout == .sheet)
            }
            if layout == .card, showcase { HeroFlightScene() }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    bar()
                    switch layout {
                    case .sheet: sky()
                    case .split: Spacer(minLength: 0)
                    case .card:
                        Spacer(minLength: 0)
                        cardStage
                    }
                    // Outside the switch, so a rotation keeps the focused field.
                    sheet()
                        .frame(maxWidth: layout == .sheet ? .infinity : Self.columnWidth)
                        .layoutPriority(1)
                    if layout != .sheet { Spacer(minLength: 20) }
                }
                .frame(maxWidth: .infinity)
                if layout == .split { picture }
            }
        }
        .environment(\.flowLayout, layout)
        .background {
            // Measured under the keyboard too, so typing never changes the layout.
            Color.clear
                .onGeometryChange(for: FlowArrangement.self) { FlowArrangement.resolve($0.size) } action: { layout = $0 }
                .ignoresSafeArea()
        }
    }

    /// Above the card; the keyboard takes this room first.
    private var cardStage: some View {
        Group {
            if showcase {
                GeometryReader { proxy in
                    let height = proxy.size.height
                    if height >= FeatureShowcase.idealHeight * 0.72 {
                        FeatureShowcase()
                            .scaleEffect(min(1, height / FeatureShowcase.idealHeight))
                            .frame(width: proxy.size.width, height: height)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: Self.columnWidth + 10)
            } else {
                sky()
            }
        }
        .frame(minHeight: 0, maxHeight: FeatureShowcase.idealHeight + 16)
        .layoutPriority(0.5)
    }

    private var picture: some View {
        ZStack {
            SkyBackdrop(panel: true)
            if showcase {
                HeroFlightScene()
                FeatureShowcase()
                    .frame(maxWidth: 430)
                    .padding(.horizontal, 32)
            } else {
                sky()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .padding(14)
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(edges: .vertical)
    }
}

/// What a flow's form sits on: a sheet sealed to the bottom edge, a floating card, or nothing beside the picture.
private struct FlowSheetSurface: ViewModifier {
    @Environment(\.flowLayout) private var layout

    func body(content: Content) -> some View {
        content
            .background {
                switch layout {
                case .sheet:
                    let shape = UnevenRoundedRectangle(cornerRadii: .init(topLeading: 34, topTrailing: 34), style: .continuous)
                    // The tail keeps the sheet sealed to the edge while it overshoots the rising keyboard.
                    shape
                        .fill(WTheme.canvas)
                        .overlay(shape.stroke(WTheme.sheetEdge, lineWidth: 1))
                        .padding(.bottom, -600)
                        .ignoresSafeArea()
                case .card:
                    let shape = RoundedRectangle(cornerRadius: 34, style: .continuous)
                    shape
                        .fill(WTheme.canvas.shadow(.drop(color: Color(hex: 0x0F172A).opacity(0.16), radius: 40, y: 18)))
                        .overlay(shape.stroke(WTheme.sheetEdge, lineWidth: 1))
                case .split:
                    EmptyView()
                }
            }
            .geometryGroup()
    }
}

/// The form's inner margins; a card needs as much room below as above.
struct FlowFormPadding: ViewModifier {
    @Environment(\.flowLayout) private var layout

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, layout == .sheet ? 24 : 30)
            .padding(.top, 30)
            .padding(.bottom, layout == .sheet ? 14 : 28)
    }
}

/// The buttons under a scrolling page.
struct FlowFooterPadding: ViewModifier {
    @Environment(\.flowLayout) private var layout

    func body(content: Content) -> some View {
        content
            .padding(.top, 10)
            .padding(.bottom, layout == .sheet ? 14 : 28)
    }
}

extension View {
    func flowSheetSurface() -> some View { modifier(FlowSheetSurface()) }
}

/// A flow page's scroll view. Always one, because swapping it when the keyboard
/// shrinks the space would destroy the focused field. Off the phone it is only as
/// tall as its content, so the card hugs it.
struct FlowScroll<Content: View>: View {
    @Environment(\.flowLayout) private var layout
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { contentHeight = height }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: layout == .sheet ? .infinity : contentHeight ?? .infinity)
    }
}

/// The top bar over the sky: back (or the wordmark on a first step), the
/// step progress centered, and one trailing action.
struct FlowTopBar<Trailing: View>: View {
    @Environment(\.flowLayout) private var layout
    /// Names a flow opened from inside the app; nil shows the wordmark.
    var title: String?
    var onBack: (() -> Void)?
    var progress: (index: Int, total: Int)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        ZStack {
            HStack(spacing: 12) {
                if let onBack {
                    FlowSkyButton(symbol: "chevron.left", label: "Back", action: onBack)
                        .transition(.opacity.combined(with: .scale(scale: 0.7)))
                } else {
                    FlowWordmark(title: title)
                        .transition(.opacity)
                }
                Spacer(minLength: 12)
                trailing()
            }
            if let progress {
                FlowProgress(index: progress.index, total: progress.total)
                    .transition(.opacity)
            }
        }
        .frame(height: 44)
        .padding(.horizontal, layout == .sheet ? 16 : 24)
        .padding(.top, layout == .sheet ? 6 : 12)
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: onBack == nil)
    }
}

/// The logo and name, for the screen a flow opens on.
struct FlowWordmark: View {
    /// Replaces the logo and name, so a longer title clears the step progress on a phone.
    var title: String?

    var body: some View {
        HStack(spacing: 8) {
            if title == nil {
                WarmblyLogo()
                    .fill(WTheme.onSky)
                    .frame(width: 25, height: 26)
            }
            Text(title ?? "Warmbly")
                .font(.system(size: 19, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(WTheme.onSky)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

/// A round glass button on the sky.
struct FlowSkyButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WTheme.onSky)
                .frame(width: 40, height: 40)
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }
}

/// A text pill on the sky, like Sign out.
struct FlowSkyPill: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(WTheme.onSky)
            .padding(.horizontal, 15)
            .frame(height: 36)
            .glassEffect(.regular.interactive(), in: Capsule())
            .buttonStyle(PressableButtonStyle())
    }
}

/// Where a flow is: one segment per step, the current one long.
struct FlowProgress: View {
    let index: Int
    let total: Int

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0 ..< total, id: \.self) { step in
                Capsule()
                    .fill(WTheme.onSky.opacity(step <= index ? 0.88 : 0.18))
                    .frame(width: step == index ? 24 : 12, height: 4)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: index)
        .accessibilityElement()
        .accessibilityLabel("Step \(index + 1) of \(total)")
    }
}

/// The sky between the top bar and the sheet. With room it holds the step's
/// icon and name over the flight ambience; when the keyboard takes the room it
/// is just sky, since the top bar already says where you are.
struct FlowSkyStage: View {
    let icon: String
    let title: String
    var detail: String?
    var onTap: () -> Void = {}

    /// Below this the badge would crowd the top bar, so it steps aside.
    static let roomyHeight: CGFloat = 150

    @State private var appeared = false
    /// The flight scene starts once a cover has slid up, so the two never compete for frames.
    @State private var settled = false

    var body: some View {
        GeometryReader { proxy in
            let roomy = proxy.size.height >= Self.roomyHeight
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
                if roomy {
                    if settled {
                        HeroFlightScene()
                            .transition(.opacity)
                    }
                    badge
                        .scaleEffect(appeared ? 1 : 0.9)
                        .opacity(appeared ? 1 : 0)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(.easeOut(duration: 0.22), value: roomy)
        }
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.75).delay(0.05)) { appeared = true }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(480))
            withAnimation(.easeIn(duration: 0.7)) { settled = true }
        }
    }

    private var badge: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(WTheme.onSky)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 56, height: 56)
                .glassEffect(.regular, in: Circle())
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WTheme.onSky)
                if let detail {
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.onSky.opacity(0.7))
                }
            }
            .contentTransition(.opacity)
        }
        .shadow(color: Color(hex: 0x0C4A6E).opacity(0.18), radius: 8, y: 3)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: icon)
    }
}
