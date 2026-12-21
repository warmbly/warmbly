import SwiftUI

/// Where each step's copy landed in senders' warmup, per arm with receipt counts; a report, never a forecast.
struct CampaignWarmupPlacementView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @State private var load = CampaignInsightLoad<CampaignWarmupPlacement>()
    @State private var names = CampaignStepNames()

    var body: some View {
        CampaignInsightFrame(title: "Warmup placement", path: "campaigns/\(campaignID)/warmup-placement", load: load) { report in
            content(report)
        }
        .task(id: env.session.workspaceOwner) {
            names = await CampaignStepNames.load(env.api, campaignID: campaignID, variants: true)
        }
    }

    @ViewBuilder
    private func content(_ report: CampaignWarmupPlacement) -> some View {
        let rows = report.data ?? []
        let steps = Dictionary(grouping: rows, by: \.sequenceID)
            .map { StepRows(id: $0.key, rows: $0.value) }
            .sorted { names.stepPosition($0.id) < names.stepPosition($1.id) }
        let window = report.days.map { "Last \($0) days" } ?? "Recent window"
        Section {
            Text("When warmup opens a thread with a running campaign's copy, the recipient's mailbox reports where it landed. Only business inboxes on Google Workspace and Microsoft 365 report; other recipients are not counted.")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        } header: {
            Text(window)
        }
        if rows.isEmpty {
            Section {
                Text("No step's copy has been carried by warmup in this window yet.").foregroundStyle(WTheme.inkSecondary)
            }
        }
        ForEach(steps) { step in
            let stepID = step.id
            Section(names.step(stepID)) {
                ForEach(step.rows.sorted { ($0.variantID == nil ? 0 : 1) < ($1.variantID == nil ? 0 : 1) }, id: \.variantID) { row in
                    NavigationLink {
                        WarmupArmPlacementView(title: "\(names.step(stepID)) · \(names.arm(row.variantID))", row: row, window: window.lowercased())
                    } label: {
                        ArmPlacementSummary(name: names.arm(row.variantID), counts: row.placement)
                    }
                }
            }
        }
    }

    private struct StepRows: Identifiable {
        var id: String
        var rows: [CampaignWarmupPlacement.Row]
    }
}

private struct ArmPlacementSummary: View {
    let name: String
    let counts: CampaignWarmupPlacement.Counts?

    var body: some View {
        let reported = counts?.reported ?? 0
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).font(.body.weight(.medium))
                Spacer()
                Text("\(reported.formatted()) of \((counts?.sent ?? 0).formatted()) reported")
                    .font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
            }
            if reported > 0 {
                PlacementStack(counts: counts)
                Text(PlacementWords.summary(counts)).font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
            } else {
                Text("No receipts yet, so there is no placement to show.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Inbox, tabs and spam as one bar over the reported receipts.
private struct PlacementStack: View {
    let counts: CampaignWarmupPlacement.Counts?

    var body: some View {
        let reported = Double(max(counts?.reported ?? 0, 1))
        let parts: [(Double, Color)] = [
            (Double(counts?.inbox ?? 0) / reported, WTheme.positive),
            (Double(counts?.tabs ?? 0) / reported, WTheme.accent),
            (Double(counts?.spam ?? 0) / reported, WTheme.negative),
        ]
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Rectangle().fill(part.1).frame(width: max(0, min(1, part.0)) * proxy.size.width)
                }
                Spacer(minLength: 0)
            }
            .background(WTheme.inkTertiary.opacity(0.2))
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

private struct WarmupArmPlacementView: View {
    let title: String
    let row: CampaignWarmupPlacement.Row
    let window: String

    var body: some View {
        List {
            Section {
                counts(row.placement)
            } header: {
                Text("All reporting recipients")
            } footer: {
                Text("Rates are over the \((row.placement?.reported ?? 0).formatted()) sends whose recipient reported where it landed, not over every send.")
            }
            ForEach(Array((row.byGroup ?? []).enumerated()), id: \.offset) { _, group in
                Section(PlacementWords.group(group.group)) { counts(group) }
            }
            Section {
                Text("These figures describe where warmup copies landed in the \(window). They do not predict where campaign mail will land.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func counts(_ counts: CampaignWarmupPlacement.Counts?) -> some View {
        let reported = counts?.reported
        LabeledContent("Sent", value: CampaignInsightFormat.count(counts?.sent))
        LabeledContent("Reported", value: CampaignInsightFormat.count(reported))
        if (reported ?? 0) == 0 {
            Text("No receipts in this group yet.").foregroundStyle(WTheme.inkSecondary)
        } else {
            LabeledContent("Inbox", value: line(counts?.inbox, of: reported))
            LabeledContent("Tabs", value: line(counts?.tabs, of: reported))
            LabeledContent("Spam", value: line(counts?.spam, of: reported))
            LabeledContent("Confirmed rescues", value: line(counts?.rescued, of: reported))
        }
    }

    private func line(_ value: Int?, of whole: Int?) -> String {
        "\(CampaignInsightFormat.count(value)) · \(CampaignInsightFormat.percent(value, of: whole))"
    }
}

enum PlacementWords {
    static func group(_ group: String?) -> String {
        switch group {
        case "google": "Google Workspace"
        case "microsoft": "Microsoft 365"
        case let other?: other.workspaceLabel
        case nil: "Other"
        }
    }

    static func summary(_ counts: CampaignWarmupPlacement.Counts?) -> String {
        let reported = counts?.reported
        var parts = ["Inbox \(CampaignInsightFormat.percent(counts?.inbox, of: reported))"]
        if (counts?.tabs ?? 0) > 0 { parts.append("tabs \(CampaignInsightFormat.percent(counts?.tabs, of: reported))") }
        parts.append("spam \(CampaignInsightFormat.percent(counts?.spam, of: reported))")
        return parts.joined(separator: " · ")
    }
}
