import SwiftUI

/// Each step's split per arm (assigned, sent, delivered), naming a winner only once the server's test does.
struct CampaignABAnalysisView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @State private var load = CampaignInsightLoad<CampaignABAnalysis>()
    @State private var names = CampaignStepNames()
    /// The workspace's minimum sample, from the campaign's advanced settings, when this member can read them.
    @State private var minSample: Int?
    @State private var autoPromote: Bool?

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    var body: some View {
        CampaignInsightFrame(title: "A/B analysis", path: "campaigns/\(campaignID)/ab-analysis", load: load) { analysis in
            content(analysis)
        }
        .task(id: env.session.workspaceOwner) {
            names = await CampaignStepNames.load(env.api, campaignID: campaignID, variants: true)
            minSample = nil
            autoPromote = nil
            if access.readExtras, let settings: WorkspaceValue = try? await env.api.get("campaigns/\(campaignID)/advanced") {
                let ab = settings.record.object("ab_testing")
                if ab["min_sample_size"] != nil { minSample = ab.int("min_sample_size") }
                if case .bool(let on) = ab["auto_promote_winner"] { autoPromote = on }
            }
        }
    }

    @ViewBuilder
    private func content(_ analysis: CampaignABAnalysis) -> some View {
        let rule = ABWords.rule(analysis.winningRule)
        let steps = (analysis.steps ?? []).sorted { names.stepPosition($0.stepID) < names.stepPosition($1.stepID) }
        Section {
            LabeledContent("Winner is decided on", value: rule)
            if let minSample, minSample > 0 {
                LabeledContent("Minimum delivered per arm", value: minSample.formatted())
            }
            if let autoPromote {
                LabeledContent("Promote the winner automatically", value: autoPromote ? "On" : "Off")
            }
        } header: {
            Text("How a winner is called")
        } footer: {
            Text("Every arm that sent needs the minimum number of delivered contacts, and the leader has to beat each other arm in a significance test. Rates are over delivered contacts: sent minus bounced.")
        }

        if steps.isEmpty && (analysis.variants ?? []).isEmpty {
            Section {
                Text("No step runs a split yet. Add a variant to a step to compare it with the Original.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }

        ForEach(steps, id: \.stepID) { step in
            Section {
                ABStepVerdict(step: step, rule: rule, promotedName: promotedName(step.stepID))
                ForEach(step.arms ?? [], id: \.key) { arm in
                    NavigationLink {
                        ABArmDetail(title: "\(names.step(step.stepID)) · \(armName(arm))", arm: arm,
                                    weight: weight(step.stepID, arm), winner: step.winner?.key == arm.key)
                    } label: {
                        ABArmRow(name: armName(arm), arm: arm, rule: analysis.winningRule,
                                 winner: step.winner?.key == arm.key, weight: weight(step.stepID, arm))
                    }
                }
            } header: {
                Text(names.step(step.stepID))
            }
        }

        if let variants = analysis.variants, !variants.isEmpty {
            Section {
                ForEach(Array(variants.enumerated()), id: \.offset) { _, stats in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(stats.variantName?.insightNonEmpty ?? names.arm(stats.variantID)).font(.body.weight(.medium))
                            if analysis.winnerID != nil, stats.variantID == analysis.winnerID {
                                Image(systemName: "trophy.fill").foregroundStyle(WTheme.warning).accessibilityLabel("Winner")
                            }
                            Spacer()
                            Text("\(CampaignInsightFormat.count(stats.totalSent)) sent").font(.footnote.monospacedDigit())
                        }
                        Text("Open \(CampaignInsightFormat.rate(stats.openRate)) · Click \(CampaignInsightFormat.rate(stats.clickRate)) · Reply \(CampaignInsightFormat.rate(stats.replyRate)) · Bounce \(CampaignInsightFormat.rate(stats.bounceRate))")
                            .font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Campaign-wide variants")
            } footer: {
                Text("Variants not tied to a step, counted in sends. Confidence: \(ABWords.confidence(analysis.confidence)).")
            }
        }
    }

    private func armName(_ arm: CampaignABAnalysis.Arm) -> String {
        if arm.isControl == true || arm.variantID == nil { return "Original" }
        return arm.name?.insightNonEmpty ?? names.arm(arm.variantID)
    }

    /// The weight the arm is assigned on the step, when a row records it. The Original has a row only once its share was set.
    private func weight(_ stepID: String, _ arm: CampaignABAnalysis.Arm) -> Int? {
        let rows = names.variants.filter { $0.stepID == stepID }
        if arm.variantID == nil { return rows.first { $0.isControl == true }?.weight }
        return rows.first { $0.id == arm.variantID }?.weight
    }

    private func promotedName(_ stepID: String) -> String? {
        guard let row = names.variants.first(where: { $0.stepID == stepID && $0.promotedAt != nil }) else { return nil }
        return row.isControl == true ? "Original" : (row.name?.insightNonEmpty ?? "a variant")
    }
}

private struct ABStepVerdict: View {
    let step: CampaignABAnalysis.Step
    let rule: String
    let promotedName: String?

    var body: some View {
        let sent = (step.arms ?? []).reduce(0) { $0 + ($1.sent ?? 0) }
        VStack(alignment: .leading, spacing: 6) {
            if sent == 0 {
                Text("Results appear as contacts are sent this step. Sends from before results were tracked per arm are not counted.")
            } else if let winner = step.winner {
                Label("\(winner.isControl == true ? "Original" : (winner.name ?? "A variant")) leads on \(rule).", systemImage: "trophy.fill")
                    .foregroundStyle(WTheme.ink)
            } else {
                Text("No winner yet on \(rule).")
            }
            Text(confidenceLine).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            if let promotedName, let at = step.promotedAt {
                Label("Promoted \(at.formatted(date: .abbreviated, time: .omitted)): new contacts get \(promotedName).",
                      systemImage: "arrow.up.circle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var confidenceLine: String {
        var text = "Confidence: \(ABWords.confidence(step.confidence))"
        if let p = step.pValue { text += ", adjusted p = \(p.formatted(.number.precision(.significantDigits(2))))" }
        return text + "."
    }
}

private struct ABArmRow: View {
    let name: String
    let arm: CampaignABAnalysis.Arm
    let rule: String?
    let winner: Bool
    let weight: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(name).font(.body.weight(.medium)).foregroundStyle(arm.isActive == false ? WTheme.inkSecondary : WTheme.ink)
                if winner { Image(systemName: "trophy.fill").foregroundStyle(WTheme.warning).accessibilityLabel("Winner") }
                if arm.isActive == false { Text("Paused").font(.caption).foregroundStyle(WTheme.inkSecondary) }
                Spacer()
                Text(ABWords.ruleRate(rule, arm)).font(.subheadline.monospacedDigit().weight(.semibold))
            }
            Text("\(CampaignInsightFormat.count(arm.sent)) sent · \(CampaignInsightFormat.count(arm.delivered)) delivered\(weight.map { " · weight \($0)" } ?? "")")
                .font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ABArmDetail: View {
    let title: String
    let arm: CampaignABAnalysis.Arm
    let weight: Int?
    let winner: Bool

    var body: some View {
        List {
            Section {
                if winner { Label("Current winner", systemImage: "trophy.fill").foregroundStyle(WTheme.warning) }
                LabeledContent("In the split", value: arm.isActive == false ? "Paused" : "Active")
                LabeledContent("Weight", value: weight.map(String.init) ?? "Default")
            } footer: {
                Text("Contacts are split across a step's active arms by weight when they reach the step.")
            }
            Section("Contacts") {
                LabeledContent("Sent", value: CampaignInsightFormat.count(arm.sent))
                LabeledContent("Bounced", value: "\(CampaignInsightFormat.count(arm.bounced)) · \(CampaignInsightFormat.rate(arm.bounceRate))")
                LabeledContent("Delivered", value: CampaignInsightFormat.count(arm.delivered))
            }
            .monospacedDigit()
            Section {
                LabeledContent("Opened", value: "\(CampaignInsightFormat.count(arm.opened)) · \(CampaignInsightFormat.rate(arm.openRate))")
                LabeledContent("Clicked", value: "\(CampaignInsightFormat.count(arm.clicked)) · \(CampaignInsightFormat.rate(arm.clickRate))")
                LabeledContent("Replied", value: "\(CampaignInsightFormat.count(arm.replied)) · \(CampaignInsightFormat.rate(arm.replyRate))")
            } header: {
                Text("Engagement over delivered")
            } footer: {
                Text("Opens, clicks and replies count toward the step the contact was most recently sent.")
            }
            .monospacedDigit()
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum ABWords {
    static func rule(_ rule: String?) -> String {
        switch rule {
        case "open_rate": "open rate"
        case "click_rate": "click rate"
        case "reply_rate", nil, "": "reply rate"
        case let other?: other.workspaceLabel.lowercased()
        }
    }

    static func ruleRate(_ rule: String?, _ arm: CampaignABAnalysis.Arm) -> String {
        switch rule {
        case "open_rate": CampaignInsightFormat.rate(arm.openRate)
        case "click_rate": CampaignInsightFormat.rate(arm.clickRate)
        default: CampaignInsightFormat.rate(arm.replyRate)
        }
    }

    static func confidence(_ value: String?) -> String {
        switch value {
        case "high": "high"
        case "medium": "medium"
        case "low": "not enough evidence yet"
        case "none", nil, "": "nothing sent yet"
        case let other?: other
        }
    }
}
