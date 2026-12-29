import SwiftUI

/// Top countries, mail clients and devices among the period's human opens and clicks; nil `breakdown` means the server left it out.
struct CampaignEngagementView: View {
    let breakdown: CampaignEngagementBreakdown?
    /// A period is selected, so empty lists mean none of its sends engaged.
    var scoped: Bool

    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Kind: String, CaseIterable, Identifiable {
        case countries, clients, devices
        var id: String { rawValue }

        var title: String {
            switch self {
            case .countries: "Country"
            case .clients: "Mail client"
            case .devices: "Device"
            }
        }
    }

    private func rows(_ kind: Kind) -> [CampaignEngagementBucket] {
        switch kind {
        case .countries: breakdown?.countries ?? []
        case .clients: breakdown?.clients ?? []
        case .devices: breakdown?.surfaces ?? breakdown?.devices ?? []
        }
    }

    var body: some View {
        if breakdown == nil {
            Text("Where people opened and clicked wasn't in this answer.")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
        } else if Kind.allCases.allSatisfy({ rows($0).isEmpty }) {
            VStack(alignment: .leading, spacing: 4) {
                Text(scoped ? "No opens or clicks on this period's sends" : "No opens or clicks yet")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Text("Once people open and click, this shows which countries, mail clients and devices they did it from.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Kind.allCases) { kind in
                    group(kind)
                }
                if rows(.devices).contains(where: { $0.key == "hidden" }) {
                    Text("Hidden by image proxy: Gmail, Yahoo Mail, Apple Mail Privacy Protection and a few other providers load images through their own servers, which hides the reader's device.")
                        .font(.system(size: 12))
                        .foregroundStyle(WTheme.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func group(_ kind: Kind) -> some View {
        let list = rows(kind)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(kind.title.uppercased())
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !typeSize.isAccessibilitySize {
                    Text("OPENS").frame(width: 56, alignment: .trailing)
                    Text("CLICKS").frame(width: 56, alignment: .trailing)
                }
            }
            .font(.system(size: 10, weight: .medium))
            .tracking(1.2)
            .foregroundStyle(WTheme.inkTertiary)
            .padding(.bottom, 6)
            .accessibilityHidden(true)
            if list.isEmpty {
                Text("Nothing yet")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .padding(.vertical, 6)
                    .accessibilityLabel("\(kind.title): nothing yet")
            } else {
                ForEach(Array(list.enumerated()), id: \.offset) { index, bucket in
                    if index > 0 { Hairline() }
                    row(kind, bucket)
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ kind: Kind, _ bucket: CampaignEngagementBucket) -> some View {
        let name = Self.label(kind, bucket.key ?? "")
        let opens = bucket.opens.map { $0.formatted() } ?? "–"
        let clicks = bucket.clicks.map { $0.formatted() } ?? "–"
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(WTheme.ink)
                    Text("\(opens) opens · \(clicks) clicks")
                        .foregroundStyle(WTheme.inkSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    Text(name)
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(opens)
                        .foregroundStyle(WTheme.special)
                        .frame(width: 56, alignment: .trailing)
                    Text(clicks)
                        .foregroundStyle(Tone.indigo.color)
                        .frame(width: 56, alignment: .trailing)
                }
            }
        }
        .font(.system(size: 13.5))
        .monospacedDigit()
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kind.title), \(name)")
        .accessibilityValue("\(opens) opens, \(clicks) clicks")
    }

    private static let surfaces: [String: String] = [
        "mobile_app": "Mobile app",
        "desktop_app": "Desktop app",
        "tablet_app": "Tablet app",
        "webmail": "Webmail",
        "mobile": "Mobile",
        "desktop": "Desktop",
        "tablet": "Tablet",
        "hidden": "Hidden by image proxy",
    ]

    /// The web's labels: country names from the locale, readable surfaces, the client as named, "Unknown" for empty.
    private static func label(_ kind: Kind, _ key: String) -> String {
        guard !key.isEmpty else { return "Unknown" }
        switch kind {
        case .countries:
            return Locale.current.localizedString(forRegionCode: key.uppercased()) ?? key
        case .devices:
            return surfaces[key] ?? key.prefix(1).uppercased() + key.dropFirst()
        case .clients:
            return key
        }
    }
}

/// Replies by class; human classes plus unclassified sum to the reply count, and automated answers never count as replies.
struct CampaignReplyClassesView: View {
    let breakdown: CampaignReplyBreakdown
    let replies: Int?

    private var human: [(String, Int?, Color)] {
        [
            ("Positive", breakdown.positive, Tone.orange.color),
            ("Neutral", breakdown.neutral, WTheme.accent),
            ("Negative", breakdown.negative, WTheme.negative),
            ("Unsubscribe", breakdown.unsubscribe, WTheme.warning),
            ("Unclassified", breakdown.unclassified, WTheme.inkTertiary),
        ]
    }

    private var automated: [(String, Int?)] {
        [("Out of office", breakdown.outOfOffice), ("Auto-reply", breakdown.autoReply)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(human.enumerated()), id: \.offset) { index, item in
                if index > 0 { Hairline() }
                line(item.0, item.1, dot: item.2, share: true)
            }
            ForEach(Array(automated.enumerated()), id: \.offset) { _, item in
                Hairline()
                line(item.0, item.1, dot: nil, share: false)
            }
        }
    }

    private func line(_ label: String, _ value: Int?, dot: Color?, share: Bool) -> some View {
        let total = replies ?? 0
        let percent: String? = if share, let value, total > 0 {
            "\(Int((Double(value) / Double(total) * 100).rounded()))%"
        } else {
            nil
        }
        return HStack(spacing: 8) {
            Circle()
                .fill(dot ?? .clear)
                .overlay(Circle().strokeBorder(dot == nil ? WTheme.hairlineStrong : .clear, lineWidth: 1))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(label)
                .foregroundStyle(dot == nil ? WTheme.inkSecondary : WTheme.ink)
            if dot == nil {
                Text("not counted")
                    .font(WFont.meta(10.5))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            Spacer(minLength: 8)
            Text(value.map { $0.formatted() } ?? "–")
                .foregroundStyle(WTheme.inkSecondary)
            if share {
                Text(percent ?? "–")
                    .font(WFont.meta(11))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
        }
        .font(.system(size: 13.5))
        .monospacedDigit()
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(
            [value.map { $0.formatted() } ?? "unknown", percent.map { "\($0) of replies" }, dot == nil ? "automated, not counted as a reply" : nil]
                .compactMap { $0 }.joined(separator: ", ")
        )
    }
}
