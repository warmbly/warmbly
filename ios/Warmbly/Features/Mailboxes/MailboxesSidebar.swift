import SwiftUI

/// Navigation drawer for the mailboxes browser, mirroring the contacts /
/// campaigns / unibox sidebars: an ink header on the canvas wash with live
/// fleet totals as hairline chips, then the warmup status scopes as rows. The
/// selected row's fill slides between rows and rows cascade in on open.
struct MailboxesSidebar: View {
    let store: MailboxesStore
    let selection: MailboxScope
    let topInset: CGFloat
    let revealed: Bool
    var tags: [UserGroup] = []
    var selectedTag: String?
    /// Issues, Reconnect and Paused sending read analytics, which this member cannot see.
    var hidesAnalyticsScopes = false
    var onSelectTag: (String) -> Void = { _ in }
    /// Opens the workspace tag registry; nil without Manage mailboxes as an action.
    var onManageTags: (() -> Void)? = nil
    var onCheckAddress: (() -> Void)? = nil
    /// Opens the mailbox allowance; nil without Manage mailboxes.
    var onAllowance: (() -> Void)? = nil
    let onSelect: (MailboxScope) -> Void

    @Namespace private var activeNS

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hero
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sectionLabel("Status")
                    scopeRows
                    if !tags.isEmpty || onManageTags != nil {
                        sectionLabel("Tags")
                        tagRows
                    }
                    if let onManageTags {
                        toolRow("Manage tags", symbol: "tag", action: onManageTags)
                            .accessibilityHint("Create, rename, recolor, reorder or delete this workspace's mailbox tags")
                    }
                    if onCheckAddress != nil || onAllowance != nil {
                        sectionLabel("Tools")
                    }
                    if let onCheckAddress {
                        toolRow("Check an address", symbol: "checkmark.seal", action: onCheckAddress)
                    }
                    if let onAllowance {
                        toolRow("Mailbox allowance", symbol: "gauge.with.dots.needle.33percent", action: onAllowance)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
        }
        .background(WTheme.canvas)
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

    private var visibleScopes: [MailboxScope] {
        hidesAnalyticsScopes ? MailboxScope.allCases.filter { !$0.needsAnalytics } : MailboxScope.allCases
    }

    /// Tag filters run server-side; the chosen one shows a check and a second tap clears it.
    @ViewBuilder
    private var tagRows: some View {
        ForEach(tags) { tag in
            let selected = selectedTag == tag.id
            Button {
                onSelectTag(tag.id)
            } label: {
                HStack(spacing: 12) {
                    Circle()
                        .fill(Color(uniboxHex: tag.color) ?? WTheme.accent)
                        .frame(width: 9, height: 9)
                        .frame(width: 22)
                    Text(tag.name ?? "Tag")
                        .font(.system(size: 15, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? WTheme.ink : WTheme.inkSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WTheme.fill)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(TapScaleStyle())
            .accessibilityLabel("Tag \(tag.name ?? "")")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .opacity(revealed ? 1 : 0)
        }
    }

    @ViewBuilder
    private var scopeRows: some View {
        ForEach(Array(visibleScopes.enumerated()), id: \.element) { index, scope in
            row(index: index, scope: scope)
        }
    }

    private func row(index: Int, scope: MailboxScope) -> some View {
        let selected = selection == scope
        let count = store.count(for: scope)
        // Warming stays orange and issues stay rose, mirroring the stat strip.
        let countColor: Color? = switch scope {
        case .warming: count > 0 ? Tone.orange.color : nil
        case .issues: count > 0 ? Tone.rose.color : nil
        default: nil
        }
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
                // The same floor the status tiles use: rows still unread, or health missing for a status scope.
                if count > 0 || store.countIsFloor(scope) {
                    Text(WFormat.compact(count) + (store.countIsFloor(scope) ? "+" : ""))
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
                        .matchedGeometryEffect(id: "mailboxdrawer-active", in: activeNS)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(scope.title), \(store.countIsFloor(scope) ? "at least " : "")\(count)")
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

extension MailboxesSidebar {
    fileprivate func toolRow(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(TapScaleStyle())
        .opacity(revealed ? 1 : 0)
    }
}
