import SwiftUI

/// Navigation drawer for the analytics browser, mirroring the mailboxes /
/// contacts / campaigns sidebars: an ink header on the canvas wash with live
/// totals as hairline chips, then the analytics sections as rows. The
/// selected row's fill slides between rows and rows cascade in on open.
struct AnalyticsSidebar: View {
    let store: AnalyticsStore
    let selection: AnalyticsScope
    let topInset: CGFloat
    let revealed: Bool
    let onSelect: (AnalyticsScope) -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.drawerPinned) private var drawerPinned
    @Namespace private var activeNS
    /// The page a "More" row opened; held here so closing the drawer does not dismiss it.
    @State private var destination: MoreDestination?

    private enum MoreDestination: String, Identifiable {
        case compare, reports, advisor
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hero
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sectionLabel("Sections")
                    scopeRows
                    sectionLabel("More")
                    moreRows
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
        }
        .background(WTheme.canvas)
        .navigationDestination(item: $destination) { page in
            switch page {
            case .compare:
                WorkspaceAnalyticsView(openDeliverability: {
                    destination = nil
                    onSelect(.deliverability)
                })
            case .reports: if !env.session.restricted { ClientReportsView() }
            case .advisor: if !env.session.restricted { AdvisorView() }
            }
        }
    }

    // MARK: Hero

    private var hero: some View {
        DrawerWorkspaceHeader(topInset: topInset)
    }

    private func sectionLabel(_ text: String) -> some View {
        EyebrowLabel(text)
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    // MARK: Rows

    /// Restricted members reach campaign comparisons only; reports and the Advisor read the whole workspace.
    @ViewBuilder
    private var moreRows: some View {
        moreLink("Compare and trends", icon: "chart.xyaxis.line", tone: .sky, to: .compare)
        if !env.session.restricted {
            moreLink("Client reports", icon: "doc.text.fill", tone: .orange, to: .reports)
            moreLink("Advisor", icon: "lightbulb.fill", tone: .emerald, to: .advisor)
        }
    }

    private func moreLink(_ title: String, icon: String, tone: Tone, to page: MoreDestination) -> some View {
        Button {
            destination = page
            // The phone drawer folds away behind the pushed page (re-selecting the current section closes it); a pinned one stays.
            if !drawerPinned { onSelect(selection) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tone.color)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text(title).font(.body).foregroundStyle(WTheme.ink)
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
    }

    @ViewBuilder
    private var scopeRows: some View {
        let scopes = AnalyticsScope.available(restricted: env.session.restricted)
        ForEach(Array(scopes.enumerated()), id: \.element) { index, scope in
            row(index: index, scope: scope)
        }
    }

    private func row(index: Int, scope: AnalyticsScope) -> some View {
        let selected = selection == scope
        // Only the accounts row carries a count; rose when any account has issues.
        let count = scope == .accounts ? store.accounts.count : 0
        let countColor: Color? = scope == .accounts && store.issueCount > 0 ? Tone.rose.color : nil
        return Button {
            onSelect(scope)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: scope.icon)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(selected ? WTheme.ink : WTheme.inkTertiary)
                    .frame(width: 22)
                Text(scope.title)
                    .font(.system(size: 15, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? WTheme.ink : WTheme.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if count > 0 {
                    Text(WFormat.compact(count) + (scope == .accounts && !store.accountsExtent.isComplete ? "+" : ""))
                        .font(WFont.meta(12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(countColor ?? (selected ? WTheme.ink : WTheme.inkTertiary))
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(WTheme.fill)
                        .matchedGeometryEffect(id: "analyticsdrawer-active", in: activeNS)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 0 ? "\(scope.title), \(count)\(store.accountsExtent.isComplete ? "" : " or more")" : scope.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .opacity(revealed ? 1 : 0)
        .offset(x: revealed ? 0 : -18)
        .animation(
            .spring(response: 0.42, dampingFraction: 0.82)
                .delay(revealed ? 0.03 + min(Double(index), 14) * 0.024 : 0),
            value: revealed
        )
    }
}
