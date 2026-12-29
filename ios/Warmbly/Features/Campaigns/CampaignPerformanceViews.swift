import SwiftUI

/// All-time step totals with each rate over that step's own sends (opens and clicks over tracked ones) so steps compare.
struct CampaignStepTotalsView: View {
    let steps: [CampaignAnalyticsStep]

    private var ordered: [CampaignAnalyticsStep] {
        steps.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, step in
                if index > 0 { Hairline() }
                row(step)
                    .padding(.vertical, 12)
            }
        }
    }

    private func row(_ step: CampaignAnalyticsStep) -> some View {
        let sent = step.emailsSent ?? 0
        let opens = step.opens ?? 0
        let machine = min(step.machineOpens ?? 0, opens)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Step \(step.position ?? 0)")
                    .font(WFont.meta(11, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                Text(step.name?.isEmpty == false ? step.name ?? "" : "Email")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(sent.formatted()) sent")
                    .font(WFont.meta(12))
                    .foregroundStyle(WTheme.inkSecondary)
            }
            HStack(alignment: .top, spacing: 0) {
                metric("Opens", opens - machine, rate: tracked(step.openRate, step.openTrackedSent))
                metric("Clicks", step.clicks ?? 0, rate: tracked(step.clickRate, step.clickTrackedSent))
                metric("Replies", step.replies ?? 0, rate: step.replyRate)
                metric("Bounces", step.bounces ?? 0, rate: step.bounceRate)
            }
            let autos = autoNote(step, machineOpens: machine)
            if !autos.isEmpty {
                Text(autos)
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Nil when nothing this step sent carried the tracking the rate needs.
    private func tracked(_ rate: Double?, _ trackedSent: Int?) -> Double? {
        if let trackedSent, trackedSent == 0 { return nil }
        return rate
    }

    private func autoNote(_ step: CampaignAnalyticsStep, machineOpens: Int) -> String {
        var parts: [String] = []
        if machineOpens > 0 { parts.append("\(machineOpens.formatted()) automated open\(machineOpens == 1 ? "" : "s")") }
        if let clicks = step.machineClicks, clicks > 0 { parts.append("\(clicks.formatted()) scanner-only click\(clicks == 1 ? "" : "s")") }
        return parts.isEmpty ? "" : parts.joined(separator: " and ") + " not counted"
    }

    private func metric(_ label: String, _ count: Int, rate: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(WTheme.inkTertiary)
            Text(count.formatted())
                .font(.system(size: 15))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
            Text(rate.map { String(format: "%.1f%%", $0) } ?? "–")
                .font(WFont.meta(11))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Social results (invites, acceptances, messages, InMails, voice notes, replies), per network when more than one ran.
struct CampaignSocialResultsView: View {
    let stats: CampaignSocialStats

    private static let order = ["linkedin", "instagram", "whatsapp", "telegram", "facebook"]

    private var channels: [String] {
        let present = stats.byChannel ?? [:]
        return Self.order.filter { present[$0] != nil } + present.keys.filter { !Self.order.contains($0) }.sorted()
    }

    /// From the counts, so the rate always agrees with the numbers beside it.
    private var acceptance: String {
        let sent = stats.invitesSent ?? 0
        guard sent > 0 else { return "–" }
        return String(format: "%.1f%%", Double(stats.invitesAccepted ?? 0) / Double(sent) * 100)
    }

    private var cells: [(String, String)] {
        var cells: [(String, String)] = [
            ("Invites sent", (stats.invitesSent ?? 0).formatted()),
            ("Accepted", (stats.invitesAccepted ?? 0).formatted()),
            ("Acceptance", acceptance),
            ("Messages", (stats.messagesSent ?? 0).formatted()),
            ("InMails", (stats.inmailsSent ?? 0).formatted()),
        ]
        if let voice = stats.voiceNotesSent, voice > 0 { cells.append(("Voice notes", voice.formatted())) }
        cells.append(("Replies", (stats.replies ?? 0).formatted()))
        return cells
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 14) {
                ForEach(cells, id: \.0) { cell in
                    VStack(alignment: .leading, spacing: 3) {
                        EyebrowLabel(cell.0)
                        Text(cell.1)
                            .font(.system(size: 19))
                            .monospacedDigit()
                            .foregroundStyle(WTheme.ink)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if channels.count > 1, let byChannel = stats.byChannel {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(channels, id: \.self) { channel in
                        let row = byChannel[channel]
                        let replies = row?.replies ?? 0
                        HStack {
                            Text(CampaignSocialNames.label(channel))
                                .font(.system(size: 14))
                                .foregroundStyle(WTheme.ink)
                            Spacer(minLength: 8)
                            Text("\((row?.actionsSent ?? 0).formatted()) sent · \(replies.formatted()) \(replies == 1 ? "reply" : "replies")")
                                .font(WFont.meta(12))
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        .padding(.vertical, 9)
                        .overlay(alignment: .top) { Hairline() }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}
