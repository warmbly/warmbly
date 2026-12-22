import SwiftUI
import UIKit

/// Whether a routing surface is topmost in its own window, reading only that window's presentation chain.
@MainActor
final class AppRoutingProbe {
    fileprivate weak var view: UIView?

    /// Nothing is presented over this surface, and its window's top presentation is not moving.
    var uncovered: Bool {
        guard let view, let window = view.window, let top = Self.top(window) else { return false }
        guard !top.isBeingPresented, !top.isBeingDismissed else { return false }
        return view.isDescendant(of: top.view)
    }

    /// The presentation moving in this surface's window right now, if any.
    var transition: UIViewControllerTransitionCoordinator? {
        guard let window = view?.window else { return nil }
        return Self.top(window)?.transitionCoordinator
    }

    private static func top(_ window: UIWindow) -> UIViewController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

private struct AppRoutingProbeView: UIViewRepresentable {
    let probe: AppRoutingProbe

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        probe.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        probe.view = uiView
    }
}

extension View {
    /// Lets a routed page present what opens from inside it on top of itself rather than waiting to close.
    func appRoutingSurface() -> some View {
        modifier(AppRoutingHost(isShell: false, selectTab: nil))
    }
}

/// A router presentation surface; only the topmost presents, else the request waits in a shell banner.
struct AppRoutingHost: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let isShell: Bool
    let selectTab: ((AppTab) -> Void)?
    @State private var id = UUID()
    @State private var probe = AppRoutingProbe()
    @State private var closeSeen: Int?

    private var presented: AppLinkRequest? { router.presentation(for: id) }

    /// A switch or tab question this surface asks.
    private var asking: AppRoutingOffer? {
        guard let offer = router.offer, offer.host == id else { return nil }
        if case .open = offer.ask { return nil }
        return offer
    }

    func body(content: Content) -> some View {
        // Captured per render, so a callback from an older presentation never closes a newer one.
        let shown = presented
        let ask = asking
        let shownNotice = router.noticeHost == id ? router.notice : nil
        return content
            .background { AppRoutingProbeView(probe: probe).frame(width: 0, height: 0).accessibilityHidden(true) }
            .overlay(alignment: .bottom) {
                if isShell { AppRoutingBanner() }
            }
            .sheet(item: Binding(
                get: { shown.flatMap { $0.route.ownsNavigation ? nil : $0 } },
                set: { if $0 == nil, let shown { router.dismissPresentation(host: id, requestID: shown.id) } }
            )) { request in
                AppLinkSheet(route: request.route)
            }
            .fullScreenCover(item: Binding(
                get: { shown.flatMap { $0.route.ownsNavigation ? $0 : nil } },
                set: { if $0 == nil, let shown { router.dismissPresentation(host: id, requestID: shown.id) } }
            )) { request in
                AppLinkCover(route: request.route)
            }
            .confirmationDialog(
                ask.map { title($0) } ?? "",
                isPresented: Binding(
                    get: { ask != nil },
                    set: { if !$0, let ask { answer(ask, confirmed: false) } }
                ),
                titleVisibility: .visible,
                presenting: ask
            ) { offer in
                Button(confirmLabel(offer)) { answer(offer, confirmed: true) }
                Button("Cancel", role: .cancel) { answer(offer, confirmed: false) }
            } message: { offer in
                Text(message(offer))
            }
            .alert("Can't open that", isPresented: Binding(
                get: { env.session.phase == .ready && shownNotice != nil },
                set: { if !$0, let shownNotice, router.notice == shownNotice { router.notice = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(shownNotice ?? "")
            }
            .onAppear {
                closeSeen = router.closeSurfaces
                router.hostAppeared(id, probe: probe, isShell: isShell)
                guard isShell else { return }
                // A new shell: re-check what was open, and show a review held across a switch.
                router.shellRebuilt()
                takeTab()
            }
            .onDisappear { router.hostDisappeared(id) }
            .onChange(of: router.closeSurfaces) { _, now in
                // Only routed pages close, and only because the member chose to see the tab behind them.
                guard !isShell, let seen = closeSeen, now != seen else { return }
                closeSeen = now
                dismiss()
            }
            .onChange(of: router.tabRequest) { _, _ in if isShell { takeTab() } }
            .onChange(of: scenePhase) { _, phase in if isShell, phase == .active { router.retryOffer() } }
            .onChange(of: WorkspaceActivity.shared.idle) { _, idle in if isShell, idle { router.retryOffer() } }
            .onChange(of: env.session.effectivePermissions) { _, _ in if isShell { router.resolve() } }
    }

    private func takeTab() {
        guard let request = router.tabRequest, let selectTab else { return }
        selectTab(request.tab)
        router.tabHandled()
    }

    private func answer(_ offer: AppRoutingOffer, confirmed: Bool) {
        switch offer.ask {
        case .switchTo: router.answerSwitch(offer.id, confirmed: confirmed)
        case .tab: router.answerTab(offer.id, confirmed: confirmed)
        case .open: break
        }
    }

    private func title(_ offer: AppRoutingOffer) -> String {
        switch offer.ask {
        case let .switchTo(prompt): router.switchTitle(to: prompt.orgID)
        case let .tab(request, _): "Open \(request.route.title)?"
        case let .open(request): request.route.title
        }
    }

    private func confirmLabel(_ offer: AppRoutingOffer) -> String {
        switch offer.ask {
        case .switchTo: "Switch and open"
        case .tab: "Close this page and open"
        case .open: "Open"
        }
    }

    private func message(_ offer: AppRoutingOffer) -> String {
        switch offer.ask {
        case let .switchTo(prompt):
            return router.switchMessage(to: prompt.orgID)
        case let .tab(request, _):
            var text = "\(request.route.title) is in the app behind this page."
            if !WorkspaceActivity.shared.idle { text += " You have an edit open; finish or close it first if you want to keep it." }
            return text
        case .open:
            return ""
        }
    }
}

/// A waiting request or notice on the shell, shown once the covering surface closes, opened only on tap.
private struct AppRoutingBanner: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router

    private var waiting: AppRoutingOffer? {
        guard env.session.phase == .ready, let offer = router.offer, offer.host == nil else { return nil }
        return offer
    }

    private var notice: String? {
        guard env.session.phase == .ready, router.noticeHost == nil else { return nil }
        return router.notice
    }

    var body: some View {
        Group {
            if let waiting {
                card(text: text(waiting), symbol: "arrow.up.forward.app") {
                    Button("Open") { router.retryOffer() }
                        .buttonStyle(.borderedProminent)
                } dismiss: {
                    router.dropOffer(waiting.id)
                }
            } else if let notice {
                card(text: notice, symbol: "exclamationmark.triangle") {
                    EmptyView()
                } dismiss: {
                    router.notice = nil
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: waiting?.id)
    }

    private func text(_ offer: AppRoutingOffer) -> String {
        switch offer.ask {
        case let .switchTo(prompt): "\(offer.request.route.title) opens in \(router.workspaceName(prompt.orgID))."
        case let .open(request), let .tab(request, _): "\(request.route.title) is ready to open."
        }
    }

    private func card<Action: View>(text: String, symbol: String, @ViewBuilder action: () -> Action,
                                    dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(WTheme.accentDeep)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(WTheme.ink)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
            .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(WTheme.hairline))
        .padding(.horizontal, 16)
        // Clear of the bottom tab bar, which sits inside the shell.
        .padding(.bottom, 76)
        .frame(maxWidth: 560)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
