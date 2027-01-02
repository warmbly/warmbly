import SwiftUI

// The approval screen every access request shares, like the web's: apps, the CLI and AI agents.

/// Who is asking on the sky photo, what they get beside it (or below, on a
/// phone), and the decision always in reach.
struct ConsentReview<Identity: View, Access: View, Actions: View>: View {
    @ViewBuilder let identity: () -> Identity
    @ViewBuilder let access: () -> Access
    @ViewBuilder let actions: () -> Actions

    static var sideBySideWidth: CGFloat { 640 }

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width >= Self.sideBySideWidth {
                sideBySide(identityWidth: min(proxy.size.width * 0.39, 360))
            } else {
                stacked
            }
        }
        .background(WTheme.canvas.ignoresSafeArea())
        // The screen's own heading says more than a bar title would; VoiceOver still reads the title.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
    }

    private func sideBySide(identityWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ScrollView {
                identity()
                    .padding(.horizontal, 26)
                    .padding(.top, 14)
                    .padding(.bottom, 26)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: identityWidth)
            .background { SkyBackdrop(panel: true).ignoresSafeArea() }
            VStack(spacing: 0) {
                ScrollView {
                    access()
                        .padding(.horizontal, 28)
                        .padding(.top, 8)
                        .padding(.bottom, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                VStack(spacing: 0) {
                    Rectangle().fill(WTheme.hairline).frame(height: 1)
                    actions()
                        .padding(.horizontal, 28)
                        .padding(.top, 16)
                        .padding(.bottom, 20)
                }
            }
        }
    }

    private var stacked: some View {
        ScrollView {
            VStack(spacing: 0) {
                identity()
                    .environment(\.consentStacked, true)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        // Runs on under the bar, and when the page is pulled down.
                        SkyBackdrop(panel: true).padding(.top, -400)
                    }
                access()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Rectangle().fill(WTheme.hairline).frame(height: 1)
                actions()
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            }
            .background(WTheme.canvas.ignoresSafeArea())
        }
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
        VStack(alignment: .leading, spacing: 18) {
            let layout = stacked && !typeSize.isAccessibilitySize
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                mark()
                heading
            }
            VStack(alignment: .leading, spacing: 10) { details() }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let eyebrow {
                Text(eyebrow)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(eyebrowColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(WTheme.skyTile(0.16), in: Capsule())
            }
            Text(title)
                .displayFont((stacked ? 23 : 28) * min(titleScale, 1.4))
                .foregroundStyle(WTheme.onSky)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let note {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(WTheme.onSky.opacity(0.72))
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
            .foregroundStyle(WTheme.ink)
            .frame(width: 52, height: 52)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One fact about the request, on a tile of the sky.
struct ConsentFact: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var codeSize = 22.0
    let label: String
    let value: String
    var detail: String?
    var code = false
    /// Replaces what is shown, when it can be replaced.
    var onChange: (() -> Void)?

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            facts
            if let onChange {
                Button("Change", action: onChange)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WTheme.onSky)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Use a different \(label.lowercased())")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(WTheme.skyTile(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.footnote)
                .foregroundStyle(WTheme.onSky.opacity(0.66))
            Text(value)
                .font(code ? WFont.code(codeSize).weight(.semibold) : .subheadline.weight(.semibold))
                .foregroundStyle(WTheme.onSky)
                // A code is compared at a glance, so it shrinks rather than wraps.
                .lineLimit(code ? 1 : nil)
                .minimumScaleFactor(code ? 0.5 : 1)
                .fixedSize(horizontal: false, vertical: true)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(WTheme.onSky.opacity(0.66))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The workspace a request reaches, when there is more than one to choose from.
struct ConsentWorkspaceMenu: View {
    let workspaces: [(id: String, name: String)]
    @Binding var selection: String

    var body: some View {
        Menu {
            Picker("Workspace", selection: $selection) {
                ForEach(workspaces, id: \.id) { Text($0.name).tag($0.id) }
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Workspace")
                        .font(.footnote)
                        .foregroundStyle(WTheme.onSky.opacity(0.66))
                    Text(workspaces.first { $0.id == selection }?.name ?? "Choose a workspace")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WTheme.onSky)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WTheme.onSky.opacity(0.66))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(WTheme.skyTile(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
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
                    .font(.headline)
                    .foregroundStyle(WTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if asked > 0 {
                    NavigationLink {
                        AccessListView(granted: granted, withheld: withheld, footer: listFooter)
                    } label: {
                        HStack(spacing: 4) {
                            Text(asked == 1 ? "See it" : "See all \(asked)")
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(WTheme.accent)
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
            ForEach(AccessSummary.rows(granted)) { row in
                AccessRowView(row: row).padding(.vertical, 11)
                Rectangle().fill(WTheme.hairline).frame(height: 1).padding(.leading, 36)
            }
            footer()
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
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

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button(action: onDeny) {
                    Text("Deny")
                        .foregroundStyle(WTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(WTheme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .disabled(denyDisabled)
                .opacity(denyDisabled ? 0.5 : 1)
                Button(action: onApprove) {
                    Text("Authorize")
                        .foregroundStyle(approveDisabled ? WTheme.inkTertiary : WTheme.inkInverse)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(approveDisabled ? WTheme.fill : WTheme.ink, in: Capsule())
                }
                .disabled(approveDisabled)
            }
            .font(.body.weight(.medium))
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
        return ProposedViewSize(width: 740, height: 680)
    }
}
