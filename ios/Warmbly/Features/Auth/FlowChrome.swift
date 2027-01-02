import SwiftUI

// The frame of every step-by-step flow, like the web's sign-in: a plain page with
// the form on it, and a picture beside or above the form when the window has room.

/// How a flow sits in its window.
enum FlowArrangement: Equatable {
    /// The form is the page: a phone, or a sheet on iPad.
    case page
    /// An upright iPad window: the form under the picture.
    case stacked
    /// A wide iPad window: the form beside the picture.
    case split

    static func resolve(_ size: CGSize) -> FlowArrangement {
        // A phone on its side is wide but has no height to spare.
        guard size.width >= 600, size.height >= 600 else { return .page }
        if size.height > size.width { return size.height >= 900 ? .stacked : .page }
        return size.width >= 860 ? .split : .page
    }

    /// The window before the first layout pass, so a flow never opens in the wrong shape.
    @MainActor
    static func windowSize() -> CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.effectiveGeometry.coordinateSpace.bounds.size ?? .zero
    }
}

extension EnvironmentValues {
    @Entry var flowLayout = FlowArrangement.page
}

/// Where a flow shows the picture.
enum FlowPicturePlacement {
    /// A task inside the app: never.
    case none
    /// Beside or above the form, where there is room.
    case beside
    /// The same, and above the form on a phone too: the screen a signed-out person lands on.
    case opening
}

/// The frame of a flow: the bar, the form, and the picture.
struct FlowScreen<Bar: View, Form: View>: View {
    var picture = FlowPicturePlacement.beside
    @ViewBuilder var bar: () -> Bar
    @ViewBuilder var form: () -> Form

    @State private var size = FlowArrangement.windowSize()

    private var layout: FlowArrangement { picture == .none ? .page : .resolve(size) }
    private var opening: Bool { picture == .opening && layout == .page }
    private var pictureCorner: CGFloat { layout == .stacked ? 36 : 28 }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if opening || layout == .stacked {
                    FlowPicture()
                        .clipShape(UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: pictureCorner, bottomTrailing: pictureCorner), style: .continuous))
                        .ignoresSafeArea(edges: .top)
                        .frame(minHeight: 56, maxHeight: layout == .stacked ? size.height * 0.5 : .infinity)
                        // Before the spacers, after the form: it gives way to the keyboard.
                        .layoutPriority(0.5)
                        .transition(.opacity)
                } else {
                    bar()
                }
                if layout != .page { Spacer(minLength: 0) }
                VStack(alignment: .leading, spacing: 0) {
                    if opening || layout != .page {
                        FlowWordmark()
                            .padding(.horizontal, 24)
                            .padding(.top, 26)
                    }
                    // Outside every switch, so a rotation keeps the focused field.
                    form()
                }
                .frame(maxWidth: layout == .page ? 600 : 448)
                .layoutPriority(1)
                if !opening { Spacer(minLength: 0) }
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .top) { if opening || layout == .stacked { bar() } }
            if layout == .split {
                FlowPicture()
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .padding(.vertical, 16)
                    .padding(.trailing, 16)
                    // Half the window, as long as the form keeps its room.
                    .frame(width: min(size.width * 0.5, size.width - 410))
                    .ignoresSafeArea()
            }
        }
        .background(WTheme.canvas.ignoresSafeArea())
        .environment(\.flowLayout, layout)
        .background {
            // Measured under the keyboard too, so typing never changes the layout.
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                .ignoresSafeArea()
        }
    }
}

/// The web's folds of silk, swaying slowly.
struct FlowPicture: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var swayed = false

    var body: some View {
        Color(hex: 0xA9C4E6)
            .overlay {
                // Stretched rather than cropped: a tall panel still shows every fold.
                Image("AuthFolds")
                    .resizable()
                    .scaleEffect(x: swayed ? 1.22 : 1.1, y: 1.1)
                    .rotationEffect(.degrees(swayed ? 1.6 : -1.2), anchor: .top)
            }
            .overlay(Color.black.opacity(scheme == .dark ? 0.35 : 0))
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) { swayed = true }
            }
    }
}

/// The form's margins.
struct FlowFormPadding: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 16)
    }
}

/// The buttons under a scrolling page.
struct FlowFooterPadding: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.top, 12)
            .padding(.bottom, 16)
    }
}

/// A flow page's scroll view. Always one, because swapping it when the keyboard
/// shrinks the space would destroy the focused field. With the picture it is only
/// as tall as its content, so the form sits in the middle.
struct FlowScroll<Content: View>: View {
    @Environment(\.flowLayout) private var layout
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // The first measure is the opening layout, not a change to animate.
                    withAnimation(contentHeight == nil ? nil : .spring(response: 0.45, dampingFraction: 0.86)) { contentHeight = height }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: layout == .page ? .infinity : contentHeight ?? .infinity)
    }
}

/// The bar over the form: back (or what the flow is), the step progress centered, and one trailing action.
struct FlowTopBar<Trailing: View>: View {
    @Environment(\.flowLayout) private var layout
    /// Names a flow opened from inside the app.
    var title: String?
    /// The form shows the logo itself beside or under the picture; elsewhere a first step has it here.
    var showsLogo = true
    var onBack: (() -> Void)?
    var progress: (index: Int, total: Int)?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        ZStack {
            HStack(spacing: 12) {
                if let onBack {
                    FlowBarButton(symbol: "chevron.left", label: "Back", action: onBack)
                        .transition(.opacity.combined(with: .scale(scale: 0.7)))
                } else if let title {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                        .padding(.leading, 8)
                        .transition(.opacity)
                } else if showsLogo, layout == .page {
                    FlowWordmark()
                        .padding(.leading, 8)
                        .transition(.opacity)
                }
                Spacer(minLength: 12)
                trailing()
            }
            if let progress {
                FlowProgress(index: progress.index, total: progress.total)
                    .modifier(FlowBarGlass(inset: 14))
                    .transition(.opacity)
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .padding(.top, title == nil ? 6 : 14)
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: onBack == nil)
    }
}

/// The logo and name.
struct FlowWordmark: View {
    var size: CGFloat = 20
    var color = WTheme.ink

    var body: some View {
        HStack(spacing: 7) {
            WarmblyLogo()
                .fill(color)
                .frame(width: size * 1.2, height: size * 1.25)
            Text("Warmbly")
                .font(.system(size: size, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(color)
                .fixedSize()
        }
        // The mark has air on its left; the name under it does not.
        .padding(.leading, -size * 0.3)
        .accessibilityElement(children: .combine)
    }
}

/// A round glass button in the bar.
struct FlowBarButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WTheme.ink)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }
}

/// A text button in the bar, like Sign out.
struct FlowBarTextButton: View {
    @Environment(\.flowLayout) private var layout
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.system(size: 14.5, weight: .medium))
            .foregroundStyle(layout == .stacked ? WTheme.ink : WTheme.inkSecondary)
            .frame(minHeight: 44)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .modifier(FlowBarGlass(inset: 8))
    }
}

/// Keeps plain bar content readable where the bar lies on the picture.
struct FlowBarGlass: ViewModifier {
    @Environment(\.flowLayout) private var layout
    let inset: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, layout == .stacked ? inset : 0)
            .frame(minHeight: layout == .stacked ? 32 : nil)
            .glassEffect(layout == .stacked ? .regular : .identity, in: Capsule())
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
                    .fill(WTheme.ink.opacity(step <= index ? 0.88 : 0.14))
                    .frame(width: step == index ? 24 : 12, height: 4)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: index)
        .accessibilityElement()
        .accessibilityLabel("Step \(index + 1) of \(total)")
    }
}

/// A page's title and the line under it.
struct FlowTitle<Subtitle: View>: View {
    let title: String
    @ViewBuilder var subtitle: () -> Subtitle

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .displayFont(30)
                .foregroundStyle(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            subtitle()
                .font(.system(size: 15.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 24)
    }
}

extension FlowTitle where Subtitle == Text {
    init(_ title: String, _ subtitle: String) {
        self.init(title: title) { Text(subtitle) }
    }
}

/// The one way on from a page.
struct FlowPrimaryLabel: View {
    let title: String
    var busy = false
    var enabled = true

    var body: some View {
        ZStack {
            Text(title).opacity(busy ? 0 : 1)
            if busy { ProgressView().tint(WTheme.inkInverse) }
        }
        .font(.system(size: 16.5, weight: .medium))
        .foregroundStyle(enabled || busy ? WTheme.inkInverse : WTheme.inkTertiary)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(enabled || busy ? WTheme.ink : WTheme.fill, in: Capsule())
        .animation(.easeOut(duration: 0.18), value: enabled)
    }
}

/// What a text field sits in.
struct FlowFieldSurface: ViewModifier {
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 16.5))
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .flowFieldBox(focused: focused)
    }
}

/// The surface alone, for a field that sets its own size.
struct FlowFieldBox: ViewModifier {
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(focused ? WTheme.accent : WTheme.hairlineStrong, lineWidth: focused ? 1.5 : 1)
            )
            .background {
                // The web's soft ring around the field being typed in.
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(WTheme.accent.opacity(focused ? 0.16 : 0))
                    .padding(-3.5)
            }
            .animation(.easeOut(duration: 0.18), value: focused)
    }
}

extension View {
    func flowField(focused: Bool) -> some View { modifier(FlowFieldSurface(focused: focused)) }

    func flowFieldBox(focused: Bool) -> some View { modifier(FlowFieldBox(focused: focused)) }

    /// A task flow: its own sheet on iPad, full height on a phone.
    func flowSheet() -> some View {
        presentationSizing(FlowSheetSizing())
            .presentationBackground(WTheme.canvas)
    }
}

/// Tall enough for the longest first page without scrolling.
struct FlowSheetSizing: PresentationSizing {
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: 600, height: 740)
    }
}
