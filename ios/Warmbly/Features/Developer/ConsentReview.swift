import SwiftUI

// The approval screen every access request shares, like the web's: apps, the CLI and AI agents.

/// The approval screens' colours: pale mint and deep lake green, as on the web.
private enum ConsentTone {
    static let pane = Color.dynamic(light: 0xE9F4F1, dark: 0x162D33)
    static let text = Color.dynamic(light: 0x102E36, dark: 0xF3F9F8)
    static let action = Color.dynamic(light: 0x123D47, dark: 0xAFDAD5)
    static let onAction = Color.dynamic(light: 0xFFFFFF, dark: 0x10363A)
    static let field = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.1) : UIColor.white.withAlphaComponent(0.75) })
}

/// Who is asking, what they get beside it (or below, on a phone), and the
/// decision always in reach.
struct ConsentReview<Identity: View, Access: View, Actions: View>: View {
    @ViewBuilder let identity: () -> Identity
    @ViewBuilder let access: () -> Access
    @ViewBuilder let actions: () -> Actions

    static var sideBySideWidth: CGFloat { 640 }
    @State private var wide = false

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width >= Self.sideBySideWidth {
                sideBySide(identityWidth: min(proxy.size.width * 0.39, 360))
            } else {
                stacked
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= Self.sideBySideWidth } action: { wide = $0 }
        .background(WTheme.canvas.ignoresSafeArea())
        // The screen's own heading says more than a bar title would; VoiceOver still reads the title.
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                FlowWordmark(size: 18, color: ConsentTone.text).padding(.leading, wide ? 18 : 6)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
    }

    private func sideBySide(identityWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ScrollView {
                identity()
                    .padding(.horizontal, 28)
                    .padding(.top, 30)
                    .padding(.bottom, 26)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: identityWidth)
            .background { ConsentLake(edge: .bottom).ignoresSafeArea() }
            VStack(spacing: 0) {
                ScrollView {
                    access()
                        .padding(.horizontal, 32)
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                actions()
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
            }
        }
    }

    private var stacked: some View {
        ScrollView {
            VStack(spacing: 0) {
                identity()
                    .environment(\.consentStacked, true)
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        // Runs on under the bar, and when the page is pulled down.
                        ConsentLake(edge: .trailing).padding(.top, -400)
                    }
                access()
                    .padding(.horizontal, 22)
                    .padding(.top, 20)
                    .padding(.bottom, 24)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Rectangle().fill(WTheme.hairline).frame(height: 1)
                actions()
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            }
            .background(WTheme.canvas.ignoresSafeArea())
        }
    }
}

/// The lake behind who is asking, rising out of the flat colour the words sit on.
private struct ConsentLake: View {
    @Environment(\.colorScheme) private var scheme
    let edge: Edge

    var body: some View {
        ConsentTone.pane
            .overlay(alignment: edge == .bottom ? .bottom : .center) {
                GeometryReader { proxy in
                    let height = edge == .bottom ? min(proxy.size.height * 0.55, 350) : 420
                    Image("LakeMist")
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: height)
                        .clipped()
                        .mask {
                            if edge == .bottom {
                                LinearGradient(stops: [
                                    .init(color: .clear, location: 0.1),
                                    .init(color: .black.opacity(0.27), location: 0.34),
                                    .init(color: .black, location: 0.6),
                                ], startPoint: .top, endPoint: .bottom)
                            } else {
                                LinearGradient(stops: [
                                    .init(color: .clear, location: 0.3),
                                    .init(color: .black.opacity(0.6), location: 1),
                                ], startPoint: .leading, endPoint: .trailing)
                            }
                        }
                        .opacity(scheme == .dark ? 0.4 : 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private extension EnvironmentValues {
    /// A phone puts the mark beside the title, which leaves room for what is asked.
    @Entry var consentStacked = false
}

/// Who asks for what, the heading of the review.
struct ConsentIdentity<Mark: View, Details: View>: View {
    @Environment(\.consentStacked) private var stacked
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var titleScale = 1.0
    let title: String
    var eyebrow: String?
    var eyebrowColor = WTheme.warning
    var note: String?
    @ViewBuilder let mark: () -> Mark
    @ViewBuilder let details: () -> Details

    var body: some View {
        VStack(alignment: .leading, spacing: stacked ? 16 : 20) {
            let layout = stacked && !typeSize.isAccessibilitySize
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
            layout {
                mark()
                heading
            }
            VStack(alignment: .leading, spacing: 14) { details() }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let eyebrow {
                Text(eyebrow)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(eyebrowColor)
            }
            Text(title)
                .displayFont((stacked ? 23 : 28) * min(titleScale, 1.4), weight: .semibold)
                .foregroundStyle(ConsentTone.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let note {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(ConsentTone.text.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The asker's mark when it has no logo of its own.
struct ConsentMark: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(ConsentTone.text)
            .frame(width: 52, height: 52)
            .background(ConsentTone.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One fact about the request.
struct ConsentFact: View {
    @ScaledMetric(relativeTo: .title2) private var codeSize = 21.0
    let label: String
    let value: String
    var detail: String?
    var code = false
    /// Replaces what is shown, when it can be replaced.
    var onChange: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.footnote)
                    .foregroundStyle(ConsentTone.text.opacity(0.7))
                Text(value)
                    .font(code ? WFont.code(codeSize).weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(ConsentTone.text)
                    // A code is compared at a glance, so it shrinks rather than wraps.
                    .lineLimit(code ? 1 : nil)
                    .minimumScaleFactor(code ? 0.5 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(ConsentTone.text.opacity(0.7))
                }
            }
            .accessibilityElement(children: .combine)
            if let onChange {
                Button("Use a different \(label.lowercased())", action: onChange)
                    .font(.footnote.weight(.medium))
                    .underline()
                    .foregroundStyle(ConsentTone.text)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .padding(.bottom, -12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The workspace a request reaches, when there is more than one to choose from.
struct ConsentWorkspaceMenu: View {
    let workspaces: [(id: String, name: String)]
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Workspace")
                .font(.footnote)
                .foregroundStyle(ConsentTone.text.opacity(0.7))
                .accessibilityHidden(true)
            Menu {
                Picker("Workspace", selection: $selection) {
                    ForEach(workspaces, id: \.id) { Text($0.name).tag($0.id) }
                }
            } label: {
                HStack(spacing: 10) {
                    Text(workspaces.first { $0.id == selection }?.name ?? "Choose a workspace")
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).opacity(0.6)
                }
                .foregroundStyle(ConsentTone.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                .background(ConsentTone.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Workspace, \(workspaces.first { $0.id == selection }?.name ?? "not chosen")")
        }
    }
}

/// What approving gives: the short version, with the full list one tap away.
struct ConsentAccess<Footer: View>: View {
    let granted: [String]
    let withheld: [String]
    let empty: String
    let listFooter: String
    @ViewBuilder let footer: () -> Footer

    private var asked: Int { granted.count + withheld.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Requested access")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(WTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if asked > 0 {
                    NavigationLink {
                        AccessListView(granted: granted, withheld: withheld, footer: listFooter)
                    } label: {
                        HStack(spacing: 4) {
                            Text(asked == 1 ? "1 permission" : "\(asked) permissions")
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(WTheme.accentDeep)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(asked == 1 ? "See the permission" : "See all \(asked) permissions")
                }
            }
            if granted.isEmpty {
                Text(empty)
                    .font(.subheadline)
                    .foregroundStyle(WTheme.inkSecondary)
                    .padding(.vertical, 8)
            }
            let rows = AccessSummary.rows(granted)
            ForEach(rows) { row in
                if row.id != rows.first?.id { Rectangle().fill(WTheme.hairline).frame(height: 1) }
                AccessRowView(row: row).padding(.vertical, 12)
            }
            footer()
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Deny and Authorize, side by side.
struct ConsentActions: View {
    let note: String
    var noteColor = WTheme.inkSecondary
    var denyDisabled = false
    var approveDisabled = false
    let onDeny: () -> Void
    let onApprove: () -> Void

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button(action: onDeny) {
                    Text("Deny")
                        .foregroundStyle(WTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(WTheme.raised, in: shape)
                        .overlay(shape.strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .disabled(denyDisabled)
                .opacity(denyDisabled ? 0.5 : 1)
                Button(action: onApprove) {
                    Text("Authorize")
                        .foregroundStyle(approveDisabled ? WTheme.inkTertiary : ConsentTone.onAction)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(approveDisabled ? WTheme.fill : ConsentTone.action, in: shape)
                }
                .disabled(approveDisabled)
            }
            .font(.callout.weight(.semibold))
            .buttonStyle(PressableButtonStyle())
            Text(note)
                .font(.footnote)
                .foregroundStyle(noteColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
    }
}

/// Everything that is not the request itself: refused, expired, finished.
struct ConsentStatus<Buttons: View>: View {
    let symbol: String
    var color = WTheme.inkSecondary
    let title: String
    let message: String
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Image(systemName: symbol)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(color)
                        .frame(width: 64, height: 64)
                        .background(color.opacity(0.1), in: Circle())
                        .accessibilityHidden(true)
                    Text(title)
                        .displayFont(24)
                        .foregroundStyle(WTheme.ink)
                        .padding(.top, 18)
                        .accessibilityAddTraits(.isHeader)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                        .padding(.top, 8)
                    VStack(spacing: 10) { buttons() }
                        .buttonStyle(ConsentButtonStyle())
                        .padding(.top, 24)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(WTheme.canvas.ignoresSafeArea())
        .toolbar(removing: .title)
    }
}

/// A wide button under a status; the prominent one is the way on.
struct ConsentButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(prominent ? WTheme.inkInverse : WTheme.ink)
            .padding(.horizontal, 18)
            .frame(maxWidth: 300, minHeight: 50)
            .background(prominent ? WTheme.ink : WTheme.fill, in: Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct ConsentLoading: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Checking the request").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WTheme.canvas.ignoresSafeArea())
        .toolbar(removing: .title)
    }
}

/// A review opens wide enough for its two halves on iPad; other pages keep the system's size.
struct LinkedPageSizing: PresentationSizing {
    let review: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        guard review else { return AutomaticPresentationSizing.automatic.proposedSize(for: root, context: context) }
        return ProposedViewSize(width: 760, height: 640)
    }
}
