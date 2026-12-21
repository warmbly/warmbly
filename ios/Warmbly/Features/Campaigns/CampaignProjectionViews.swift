import SwiftUI

// MARK: - Status

/// Loading, refusal and retry for an estimate, as list sections.
struct CampaignEstimateStatusSections: View {
    let loader: CampaignEstimateLoader
    let retry: () -> Void

    var body: some View {
        if let failure = loader.failure {
            Section {
                Label(failure.message, systemImage: failure.retryable ? "exclamationmark.triangle" : "info.circle")
                    .foregroundStyle(failure.retryable ? WTheme.negative : WTheme.inkSecondary)
                if failure.retryable {
                    Button("Try again", action: retry).frame(minHeight: 44)
                }
            }
        } else if loader.loading {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Estimating with the latest settings…").foregroundStyle(WTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Result

/// Everything one estimate reported, as list sections; long lists open in full on their own pages.
struct CampaignEstimateSections: View {
    let projection: CampaignProjection
    let request: CampaignEstimateRequest?
    var updatedAt: Date?

    private static let previewDays = 14
    private static let previewSenders = 5

    var body: some View {
        let p = projection
        Section {
            LabeledContent("Recipients", value: CampaignProjection.count(p.recipients))
            LabeledContent("Emails each", value: CampaignProjection.count(p.steps))
            LabeledContent("Total sends", value: CampaignProjection.count(p.totalSends))
            LabeledContent("Last first email", value: p.firstTouchText)
            LabeledContent("Finishes", value: p.finishText)
            if let days = p.sendingDays { LabeledContent("Sending days needed", value: days.formatted()) }
        } header: {
            Text("Projection")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let request { Text(request.zoneNote) }
                if let updatedAt { Text("Estimated \(updatedAt.formatted(date: .omitted, time: .shortened)). An estimate, not a promise.") }
            }
        }
        if let notes = request?.notes, !notes.isEmpty {
            Section("What this covers") {
                ForEach(notes, id: \.self) { Text($0).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
            }
        }
        Section("Capacity") {
            LabeledContent("Mailboxes", value: CampaignProjection.count(p.mailboxes))
            LabeledContent("Per sending day today", value: CampaignProjection.count(p.dailyCapacity))
            LabeledContent("Left today", value: CampaignProjection.count(p.remainingToday))
            if let steady = p.steadyCapacity { LabeledContent("Per day once warmed", value: steady.formatted()) }
            if let full = p.fullCapacityAt { LabeledContent("Full capacity", value: full.label) }
            if let ramping = p.ramping { LabeledContent("Still warming up", value: ramping.formatted()) }
            if let held = p.held { LabeledContent("Held today", value: held.formatted()) }
            if let other = p.otherCampaignsPerDay, other > 0 {
                LabeledContent("Other campaigns a day", value: other.formatted())
            }
        }
        if let limit = CampaignProjection.bottlenecks[p.bottleneck] {
            Section("What holds it back") { Text(limit).foregroundStyle(WTheme.inkSecondary) }
        } else if !p.bottleneck.isEmpty {
            Section("What holds it back") { Text(p.bottleneck.workspaceLabel).foregroundStyle(WTheme.inkSecondary) }
        }
        if let warmup = p.warmup, (warmup.mailboxes ?? 0) > 0 {
            Section {
                LabeledContent("Warmup emails a day", value: CampaignProjection.count(warmup.perDay))
                if let without = warmup.perDayWithout { LabeledContent("Without this campaign", value: without.formatted()) }
                if let rate = warmup.replyRate { LabeledContent("Partners answer at least", value: "\(rate)%") }
            } header: {
                Text("Warmup alongside")
            } footer: {
                Text("Warmup keeps running on \(CampaignProjection.count(warmup.mailboxes)) of these mailboxes and shares their spacing.")
            }
        }
        if !p.timeline.isEmpty {
            Section {
                ForEach(p.timeline.prefix(Self.previewDays)) { CampaignEstimateDayRow(day: $0) }
                if p.timeline.count > Self.previewDays {
                    NavigationLink("All \(p.timeline.count) days") { CampaignEstimateTimelineList(projection: p) }
                }
            } header: {
                Text("Day by day")
            }
        }
        if let scenarios = p.scenarios {
            Section("Would finish sooner") {
                if scenarios.isEmpty {
                    Text("No simulated change would finish sooner.").foregroundStyle(WTheme.inkSecondary)
                }
                ForEach(scenarios) { s in
                    LabeledContent(CampaignProjection.scenarioLabel(s), value: s.finish?.label ?? "Not within the horizon")
                }
            }
        }
        if !p.senders.isEmpty {
            Section {
                ForEach(p.senders.prefix(Self.previewSenders)) { CampaignEstimateSenderRow(sender: $0) }
                if p.senders.count > Self.previewSenders {
                    NavigationLink("All \(p.senders.count) mailboxes") { CampaignEstimateSendersList(projection: p) }
                }
            } header: {
                Text("Mailboxes")
            } footer: {
                if let total = p.mailboxes, total > p.senders.count {
                    Text("Listing \(p.senders.count.formatted()) of \(total.formatted()) mailboxes; an estimate lists at most \(CampaignProjection.sendersMax).")
                }
            }
        }
    }
}

struct CampaignEstimateDayRow: View {
    let day: CampaignProjection.Day

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(day.day?.short ?? day.raw)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if day.sendingDay {
                    Text("\(CampaignProjection.count(day.firstEmails)) new · \(CampaignProjection.count(day.followUps)) follow-ups")
                        .font(WFont.meta(12)).foregroundStyle(WTheme.inkSecondary)
                    if let sends = day.sends, let capacity = day.capacity {
                        Text("\(sends.formatted()) of \(capacity.formatted()) slots")
                            .font(WFont.meta(11)).foregroundStyle(WTheme.inkTertiary)
                    }
                } else {
                    Text("No sending").font(WFont.meta(12)).foregroundStyle(WTheme.inkTertiary)
                }
                if let warmup = day.warmup, warmup > 0 {
                    Text("\(warmup.formatted()) warmup").font(WFont.meta(11)).foregroundStyle(WTheme.inkTertiary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct CampaignEstimateSenderRow: View {
    let sender: CampaignProjection.Sender

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(sender.email.isEmpty ? "Mailbox" : sender.email).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(CampaignProjection.stateLabel(sender.state))
                    .font(WFont.meta(12))
                    .foregroundStyle(sender.state == "ready" ? WTheme.positive : WTheme.warning)
            }
            Text(detail).font(WFont.meta(12)).foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = ["First day \(CampaignProjection.count(sender.firstDayCap))"]
        if let steady = sender.steadyCap { parts.append("then \(steady.formatted())/day") }
        if let warmup = sender.warmupPerDay {
            let without = sender.warmupWithout.map { " (\($0.formatted()) without)" } ?? ""
            parts.append("warmup \(warmup.formatted())\(without)")
        }
        if let full = sender.fullCapAt { parts.append("full \(full.short)") }
        return parts.joined(separator: " · ")
    }
}

struct CampaignEstimateTimelineList: View {
    let projection: CampaignProjection

    var body: some View {
        List {
            Section {
                ForEach(projection.timeline) { CampaignEstimateDayRow(day: $0) }
            } footer: {
                if projection.timeline.count >= CampaignProjection.timelineMax {
                    Text("An estimate lists at most \(CampaignProjection.timelineMax) days from the start; the finish day above still counts beyond them.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Day by day")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct CampaignEstimateSendersList: View {
    let projection: CampaignProjection

    var body: some View {
        List {
            Section {
                ForEach(projection.senders) { CampaignEstimateSenderRow(sender: $0) }
            } footer: {
                if let total = projection.mailboxes, total > projection.senders.count {
                    Text("Listing \(projection.senders.count.formatted()) of \(total.formatted()) mailboxes; an estimate lists at most \(CampaignProjection.sendersMax).")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Mailboxes")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Creation preview

/// Live read-only estimate for a draft (estimate field names); waits for edits to settle, asks only for the latest, keeps nothing.
struct CampaignProjectionPreview: View {
    @Environment(AppEnvironment.self) private var env
    let draft: WorkspaceDocument
    @State private var loader = CampaignEstimateLoader()
    @State private var showFull = false
    @State private var retries = 0

    private struct Key: Equatable {
        let request: CampaignEstimateRequest
        let scope: String
        let unavailable: String?
        let retries: Int
    }

    private var request: CampaignEstimateRequest { .draft(draft) }
    private var unavailable: String? { CampaignEstimateLoader.unavailable(env.session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let unavailable {
                Label(unavailable, systemImage: "lock").foregroundStyle(WTheme.inkSecondary)
            } else if let failure = loader.failure {
                Label(failure.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(failure.retryable ? WTheme.negative : WTheme.warning)
                if failure.retryable { Button("Try again") { retries += 1 }.frame(minHeight: 44) }
            } else if let p = loader.result {
                summary(p)
                Button("See full estimate") { showFull = true }.frame(minHeight: 44)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Estimating…").foregroundStyle(WTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.footnote)
        .task(id: Key(request: request, scope: env.session.shellIdentity, unavailable: unavailable, retries: retries)) {
            loader.reset()
            guard unavailable == nil else { return }
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let asked = request
            await loader.load(session: env.session, api: env.api) { asked }
        }
        .sheet(isPresented: $showFull) {
            CampaignEstimateSheet(loader: loader) { retries += 1 }
        }
    }

    @ViewBuilder private func summary(_ p: CampaignProjection) -> some View {
        Label("\(CampaignProjection.count(p.recipients)) recipients · \(CampaignProjection.count(p.steps)) email\(p.steps == 1 ? "" : "s") each",
              systemImage: "person.2")
        Label(p.finish != nil ? "Finishes about \(p.finishText)" : p.finishText, systemImage: "flag.checkered")
        Label("\(CampaignProjection.count(p.dailyCapacity)) a sending day from \(CampaignProjection.count(p.mailboxes)) mailbox\(p.mailboxes == 1 ? "" : "es")",
              systemImage: "calendar.badge.clock")
        if let limit = CampaignProjection.bottlenecks[p.bottleneck] {
            Text("Held back by: \(limit)").foregroundStyle(WTheme.inkTertiary)
        }
        if let notes = loader.request?.notes, !notes.isEmpty {
            ForEach(notes, id: \.self) { Text($0).foregroundStyle(WTheme.warning) }
        }
    }
}

/// The full estimate in a sheet, following the loader that produced it.
struct CampaignEstimateSheet: View {
    @Environment(\.dismiss) private var dismiss
    let loader: CampaignEstimateLoader
    let retry: () -> Void

    var body: some View {
        NavigationStack {
            List {
                CampaignEstimateStatusSections(loader: loader, retry: retry)
                if let p = loader.result {
                    CampaignEstimateSections(projection: p, request: loader.request, updatedAt: loader.updatedAt)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Sending estimate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
