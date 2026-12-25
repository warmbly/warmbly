import SwiftUI

/// What the workspace's mailboxes could send a day at the chosen pace, before the campaign exists.
struct CampaignPaceEstimate: View {
    @Environment(AppEnvironment.self) private var env
    let dailyLimit: Int
    @State private var loader = CampaignEstimateLoader()
    @State private var retries = 0
    /// The current key's load returned, so an empty answer is not still on its way.
    @State private var settled = false

    private struct Key: Equatable { let limit: Int; let scope: String; let allowed: Bool; let retries: Int }

    private var allowed: Bool { CampaignEstimateLoader.unavailable(env.session) == nil }

    /// A real container, so the task below mounts even before the first answer has anything to show.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !allowed {
                EmptyView()
            } else if let failure = loader.failure {
                HStack {
                    Label(failure.message, systemImage: "exclamationmark.triangle")
                    if failure.retryable { Button("Try again") { retries += 1 } }
                }
            } else if let result = loader.result {
                if let mailboxes = result.mailboxes, mailboxes > 0 {
                    Label("\(mailboxes.formatted()) mailbox\(mailboxes == 1 ? "" : "es") could send about \(CampaignProjection.count(result.dailyCapacity)) a sending day at this pace.",
                          systemImage: "calendar.badge.clock")
                } else if result.mailboxes == 0 {
                    Label("No active mailboxes yet. Connect one before you start.", systemImage: "tray")
                } else {
                    Label("Sending capacity isn't known yet for this pace.", systemImage: "calendar.badge.clock")
                }
            } else if settled, !loader.loading {
                HStack {
                    Label("Capacity couldn't be estimated just now.", systemImage: "calendar.badge.clock")
                    Button("Try again") { retries += 1 }
                }
            } else {
                // Also shown in the debounce before loading starts, so the row never collapses to nothing.
                Label("Estimating capacity…", systemImage: "calendar.badge.clock")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.footnote)
        .foregroundStyle(WTheme.inkSecondary)
        .task(id: Key(limit: dailyLimit, scope: env.session.shellIdentity, allowed: allowed, retries: retries)) {
            loader.reset()
            settled = false
            guard allowed else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let asked = CampaignEstimateRequest.draft(["segment_ids": .array([]), "daily_limit": .integer(dailyLimit)])
            await loader.load(session: env.session, api: env.api) { asked }
            if !Task.isCancelled { settled = true }
        }
    }
}

/// A draft's remaining setup, each item opening the page that completes it.
struct CampaignSetupChecklist: View {
    @Environment(AppEnvironment.self) private var env
    let detail: CampaignDetailStore
    let steps: CampaignStepsStore
    let senders: CampaignSendersStore
    let leadCount: Int?
    let openLeads: () -> Void

    private var campaign: Campaign { detail.campaign }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    private var hasEmail: Bool { steps.steps.contains(where: \.isEmail) }
    private var hasSchedule: Bool { campaign.windows.contains { !$0.isEmpty } || campaign.simpleSchedule != nil }
    private var hasSenders: Bool {
        !senders.senders.isEmpty || (campaign.senderStrategy == "tags" && !(campaign.emailTags ?? []).isEmpty)
    }

    /// Each item is its own list row, so every link opens only its own page.
    var body: some View {
        Group {
            EyebrowLabel("Finish setting up")
                .padding(.top, 14)
                .padding(.bottom, 6)
            item("Write the first email", done: hasEmail, symbol: "envelope") {
                CampaignSequencePage(campaignID: campaign.id, store: steps, detail: detail)
            }
            if access.readExtras {
                item("Choose senders", done: hasSenders, symbol: "tray.full",
                     note: hasSenders ? nil : "With none chosen, every active mailbox may send.") {
                    CampaignSendersPageView(detail: detail, store: senders)
                }
            }
            if access.readLeads {
                Button(action: openLeads) {
                    row("Add leads", done: (leadCount ?? 0) > 0, symbol: "person.2", note: nil)
                }
                .buttonStyle(.plain)
            }
            item("Set the schedule", done: hasSchedule, symbol: "calendar",
                 note: hasSchedule ? nil : "Choose the days and hours it sends.") {
                CampaignSchedulePage(store: detail)
            }
            if access.estimate {
                item("Check the estimate", done: false, symbol: "calendar.badge.clock", optional: true) {
                    CampaignEstimateView(campaign: campaign)
                }
            }
            if access.preflight {
                item("Run preflight", done: false, symbol: "checkmark.shield", optional: true) {
                    CampaignToolsView(detail: detail)
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
    }

    private func item<Destination: View>(_ title: String, done: Bool, symbol: String, note: String? = nil, optional: Bool = false,
                                         @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            row(title, done: done, symbol: symbol, note: note, optional: optional)
        }
        .buttonStyle(.plain)
    }

    private func row(_ title: String, done: Bool, symbol: String, note: String?, optional: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : (optional ? symbol : "circle"))
                .font(.system(size: 18))
                .foregroundStyle(done ? WTheme.positive : WTheme.inkTertiary)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15)).foregroundStyle(done ? WTheme.inkSecondary : WTheme.ink)
                if let note { Text(note).font(.system(size: 12.5)).foregroundStyle(WTheme.inkTertiary) }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium)).foregroundStyle(WTheme.inkTertiary)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : (optional ? "Optional" : "To do"))
    }
}
