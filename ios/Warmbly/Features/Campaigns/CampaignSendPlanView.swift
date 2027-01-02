import SwiftUI

/// Today's plan: the scheduler's waterfall from mailbox caps, the window on the campaign's clock, due leads and each mailbox's day.
struct CampaignSendPlanView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @State private var load = CampaignInsightLoad<CampaignSendPlan>()

    var body: some View {
        CampaignInsightFrame(title: "Sending plan", path: "campaigns/\(campaignID)/send-plan", load: load) { plan in
            CampaignSendPlanContent(plan: plan)
        }
    }
}

private struct CampaignSendPlanContent: View {
    @Environment(AppEnvironment.self) private var env
    let plan: CampaignSendPlan
    @State private var search = ""
    @State private var stateFilter = "all"

    private var zone: TimeZone { plan.clock }
    private var mailboxes: [CampaignSendPlan.Mailbox] { plan.mailboxes ?? [] }
    private var running: Bool { plan.status == "active" }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(CampaignInsightFormat.count(plan.projectedToday))
                        .font(.largeTitle.weight(.semibold).monospacedDigit())
                    Text(running ? "today" : "a day once running").foregroundStyle(WTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
                if let projected = plan.projectedToday, projected > 0 {
                    CampaignShareBar(label: "Sent of today's projection", value: Double(plan.sentToday ?? 0) / Double(projected))
                }
                Text("\(CampaignInsightFormat.count(plan.sentToday)) sent · \(CampaignInsightFormat.count(plan.expectedRemaining)) still to go")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(WTheme.inkSecondary)
                Text(SendPlanWords.headline(plan)).font(.subheadline)
            }
            .padding(.vertical, 4)
            if plan.stale == true {
                Label("These are the last figures worked out. The campaign changed since, and fresh ones follow shortly.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        } footer: {
            Text(footer)
        }

        Section("From your settings to today") {
            LabeledContent("Mailbox caps added up", value: CampaignInsightFormat.count(plan.configuredCeiling))
                .monospacedDigit()
            ForEach(plan.limits ?? [], id: \.self) { limit in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(SendPlanWords.limit(limit.kind))
                        Spacer()
                        Text("−\(CampaignInsightFormat.count(limit.emails))")
                            .monospacedDigit().foregroundStyle(WTheme.negative)
                    }
                    let detail = [SendPlanWords.limitHint(limit.kind),
                                  (limit.mailboxes ?? 0) > 0 ? "\(limit.mailboxes ?? 0) of the mailboxes" : nil]
                        .compactMap { $0 }.joined(separator: " ")
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                }
                .accessibilityElement(children: .combine)
            }
            if (plan.sentToday ?? 0) > 0 {
                LabeledContent("Sent today", value: "−\(CampaignInsightFormat.count(plan.sentToday))").monospacedDigit()
            }
            LabeledContent { Text(CampaignInsightFormat.count(plan.expectedRemaining)).monospacedDigit().bold() } label: {
                Text("Still to go today").bold()
            }
            if plan.limits?.isEmpty != false, (plan.sentToday ?? 0) == 0 {
                Text("Nothing lowers the number today.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }

        Section {
            if let window = plan.window {
                LabeledContent("Window", value: SendPlanWords.window(window, zone: zone))
                if window.openNow == true, let minutes = window.minutesLeft {
                    LabeledContent("Sending time left today", value: CampaignInsightFormat.duration(minutes: minutes))
                }
                if let ends = window.endsAt {
                    LabeledContent("Campaign ends", value: CampaignInsightFormat.moment(ends, in: zone))
                }
            }
            if let wake = plan.nextWakeAt {
                LabeledContent("Next pass", value: CampaignInsightFormat.moment(wake, in: zone))
            }
            if let org = plan.organization {
                LabeledContent("Plan allowance today",
                               value: "\(CampaignInsightFormat.count(org.sentToday)) of \(CampaignInsightFormat.count(org.dailyLimit)) · \(CampaignInsightFormat.count(org.remaining)) left")
            }
        } header: {
            Text("Calendar")
        } footer: {
            Text("Times are on the campaign's clock, \(zone.identifier). Daily counts reset at midnight UTC\(plan.day.map { " (budget day \($0))" } ?? "").")
        }

        if let leads = plan.leads {
            Section {
                LabeledContent("Due now", value: CampaignInsightFormat.count(leads.dueNow))
                LabeledContent("Due later today", value: CampaignInsightFormat.count(leads.dueLaterToday))
                LabeledContent("First emails among them", value: CampaignInsightFormat.count(leads.newLeadsDueToday))
                if (leads.maxNewLeadsPerDay ?? 0) > 0 {
                    LabeledContent("New leads started today",
                                   value: "\(CampaignInsightFormat.count(leads.newLeadsStartedToday)) of \(CampaignInsightFormat.count(leads.maxNewLeadsPerDay))")
                }
                LabeledContent("Waiting on a later step", value: CampaignInsightFormat.count(leads.waitingOnStep))
                LabeledContent("In a branch window", value: CampaignInsightFormat.count(leads.waitingOnCondition))
                LabeledContent("Waiting for their own mailbox", value: CampaignInsightFormat.count(leads.waitingOnSender))
                if let waiting = leads.waitingOnProviderLimit, waiting > 0 {
                    LabeledContent("Past their provider's daily limit", value: CampaignInsightFormat.count(waiting))
                }
                LabeledContent("Held", value: CampaignInsightFormat.count(leads.held))
                if let next = leads.nextDueAt {
                    LabeledContent("Next lead due", value: CampaignInsightFormat.moment(next, in: zone))
                }
            } header: {
                Text("Leads")
            } footer: {
                Text("Each contact keeps the mailbox they first heard from, so a due step waits for that mailbox rather than moving to another.")
            }
            .monospacedDigit()
        }

        Section {
            if mailboxes.count > 1 {
                Picker("Show", selection: $stateFilter) {
                    Text("All mailboxes").tag("all")
                    ForEach(states, id: \.self) { state in Text(SendPlanWords.state(state)).tag(state) }
                }
                TextField("Filter by address", text: $search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if mailboxes.isEmpty {
                Text("No mailbox is attached to this campaign.").foregroundStyle(WTheme.inkSecondary)
            } else if shown.isEmpty {
                Text("No mailbox matches.").foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(shown) { mailbox in
                NavigationLink {
                    CampaignMailboxPlanView(mailbox: mailbox, zone: zone)
                } label: {
                    MailboxPlanRow(mailbox: mailbox)
                }
            }
        } header: {
            Text("\(mailboxes.count) \(mailboxes.count == 1 ? "mailbox" : "mailboxes")")
        }
        .onChange(of: env.session.currentOrgID) { search = ""; stateFilter = "all" }
    }

    private var states: [String] {
        var seen: [String] = []
        for mailbox in mailboxes { if let state = mailbox.state, !seen.contains(state) { seen.append(state) } }
        return seen
    }

    private var shown: [CampaignSendPlan.Mailbox] {
        let term = search.trimmedField
        return mailboxes.filter { mailbox in
            (stateFilter == "all" || mailbox.state == stateFilter)
                && (term.isEmpty || (mailbox.email ?? "").localizedCaseInsensitiveContains(term))
        }
    }

    private var footer: String {
        var parts = ["Worked out through the scheduler's own limits and never stored."]
        if let computed = plan.computedAt {
            parts.append("Figures from \(computed.formatted(date: .omitted, time: .shortened)).")
        }
        return parts.joined(separator: " ")
    }
}

private struct MailboxPlanRow: View {
    let mailbox: CampaignSendPlan.Mailbox

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(mailbox.email ?? "Mailbox").lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(SendPlanWords.state(mailbox.state ?? ""))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(SendPlanWords.tone(mailbox.state).opacity(0.14), in: Capsule())
                    .foregroundStyle(SendPlanWords.tone(mailbox.state))
            }
            Text(usage).font(.footnote.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var usage: String {
        var text = "\(mailbox.sentToday ?? 0) sent"
        if let other = mailbox.sentByOtherCampaigns, other > 0 { text += " + \(other) by other campaigns" }
        text += " of \(mailbox.capToday ?? 0) today"
        if let configured = mailbox.configuredCap, configured != mailbox.capToday { text += " (cap \(configured))" }
        return text
    }
}

/// One mailbox's day on this campaign, from the plan, with a way into the mailbox for members who manage mailboxes.
struct CampaignMailboxPlanView: View {
    @Environment(AppEnvironment.self) private var env
    let mailbox: CampaignSendPlan.Mailbox
    let zone: TimeZone

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: SendPlanWords.state(mailbox.state ?? ""))
                if let hint = SendPlanWords.stateHint(mailbox.state) {
                    Text(hint).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                if let reopens = mailbox.reopensAt {
                    LabeledContent("Reopens", value: CampaignInsightFormat.moment(reopens, in: zone))
                }
                if let health = mailbox.health, !health.isEmpty {
                    LabeledContent("Warmup health", value: health.workspaceLabel)
                }
                if let provider = mailbox.provider, !provider.isEmpty {
                    LabeledContent("Provider", value: SendPlanWords.provider(provider))
                }
            }
            Section("Today") {
                LabeledContent("Own daily cap", value: CampaignInsightFormat.count(mailbox.configuredCap))
                LabeledContent("Cap for this campaign today", value: CampaignInsightFormat.count(mailbox.capToday))
                LabeledContent("Set by", value: SendPlanWords.limitedBy(mailbox.limitedBy))
                LabeledContent("Sent by this campaign", value: CampaignInsightFormat.count(mailbox.sentToday))
                LabeledContent("Sent by other campaigns", value: CampaignInsightFormat.count(mailbox.sentByOtherCampaigns))
                LabeledContent("Expected still to send", value: CampaignInsightFormat.count(mailbox.expectedRemaining))
                if let gap = mailbox.minGapSeconds, gap > 0 {
                    LabeledContent("Gap between sends", value: CampaignInsightFormat.gap(seconds: gap))
                }
            }
            .monospacedDigit()
            if let graduation = mailbox.graduation {
                Section {
                    LabeledContent("Today's ceiling", value: CampaignInsightFormat.count(graduation.ceiling))
                    LabeledContent("Mailbox cap it climbs to", value: CampaignInsightFormat.count(graduation.mailboxCap))
                    LabeledContent("Clean days to full cap", value: CampaignInsightFormat.count(graduation.daysToFullCap))
                    if graduation.held == true {
                        Label("The climb is paused.", systemImage: "pause.circle").foregroundStyle(WTheme.warning)
                    }
                } header: {
                    Text("Easing out of warmup")
                } footer: {
                    Text("The gap between sends is shared with this mailbox's warmup mail.")
                }
            }
            if CampaignAccess(session: env.session).openMailbox {
                Section {
                    NavigationLink("Open mailbox") { CampaignMailboxLoader(id: mailbox.id) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(mailbox.email ?? "Mailbox")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Fetches the mailbox by id for its own detail screen.
private struct CampaignMailboxLoader: View {
    let id: String
    @State private var load = CampaignInsightLoad<EmailAccount>()

    var body: some View {
        Group {
            if let account = load.value {
                MailboxDetailView(account: account)
            } else {
                CampaignInsightFrame(title: "Mailbox", path: "emails/\(id)", load: load) { _ in EmptyView() }
            }
        }
    }
}

/// The plan's kinds and states in words. Unknown values from a newer server read as themselves.
enum SendPlanWords {
    static func limit(_ kind: String) -> String {
        switch kind {
        case "campaign_daily_limit": "Campaign daily limit"
        case "campaign_ramp": "Campaign ramp-up"
        case "warmup_graduation": "Easing out of warmup"
        case "workspace_risk": "Workspace sending posture"
        case "domain_auth": "Domain authentication failing"
        case "resting": "Resting or in reserve"
        case "warmup_health_hold": "Held by warmup health"
        case "cloud_status_hold": "Waiting for Warmbly Cloud status"
        case "send_recovery": "Send recovery hold"
        case "send_cooldown": "Provider cooldown"
        case "other_campaigns": "Shared with other campaigns"
        case "warmup_health_pace": "Slowed by warmup health"
        case "mailbox_hours": "Outside the mailbox's hours"
        case "sending_behavior": "Sending behaviour plan"
        case "spacing": "Minimum gap between sends"
        case "sending_window": "Outside the sending window"
        case "not_running": "Campaign not running"
        case "org_daily_limit": "Plan's daily allowance"
        case "new_lead_cap": "New leads per day"
        case "leads": "Not enough leads due"
        case "budget_spent": "Today's budget is used"
        default: kind.workspaceLabel
        }
    }

    static func limitHint(_ kind: String) -> String? {
        switch kind {
        case "campaign_daily_limit": "This campaign caps each mailbox below the mailbox's own daily cap."
        case "campaign_ramp": "The campaign's daily ramp-up is still climbing toward its ceiling."
        case "warmup_graduation": "A mailbox that finished warming starts cold sending low and climbs each clean day."
        case "workspace_risk": "The workspace is restricted, so every mailbox sends a fraction of its cap."
        case "domain_auth": "A sending domain has failed SPF or DMARC past its grace period; nothing is sent from it."
        case "resting": "A mailbox is out of cold rotation; it keeps warming and sends nothing cold."
        case "warmup_health_hold": "A mailbox is quarantined or blocked by its warmup health and sends nothing cold until that lifts."
        case "cloud_status_hold": "Warmbly Cloud has not reported a current status for a mailbox it warms. This is not a block."
        case "send_recovery": "A mailbox has an unresolved send or provider refusal. Healthy mailboxes stay available."
        case "send_cooldown": "A mailbox is paused after a provider refusal and is checked again when its cooldown ends."
        case "other_campaigns": "Other campaigns have sent or reserved these slots. Open Shared senders in the campaign's settings to see the forecast and adjust priority."
        case "warmup_health_pace": "A mailbox on watch or throttled has its sends spaced wider today."
        case "mailbox_hours": "A mailbox in another timezone, or with its own workday, is closed for the rest of today."
        case "sending_behavior": "A mailbox's workday plan gives it fewer sends today than its cap."
        case "spacing": "The gap between two sends from one mailbox no longer fits in the time left today."
        case "sending_window": "The campaign's schedule has no sending time left today."
        case "not_running": "Nothing goes out until the campaign is started."
        case "org_daily_limit": "The workspace's plan caps campaign emails per day across every campaign."
        case "new_lead_cap": "Only this many contacts may get their first email today; follow-ups keep going."
        case "leads": "The mailboxes could send more, but no more steps are due today."
        default: nil
        }
    }

    static func state(_ state: String) -> String {
        switch state {
        case "sending": "Sending"
        case "budget_spent": "Budget used"
        case "hours_closed": "Closed"
        case "no_working_day": "Day off"
        case "domain_auth": "Auth failing"
        case "resting": "Resting"
        case "health_hold": "Health hold"
        case "cloud_status_hold": "Waiting for Cloud"
        case "send_recovery": "Send recovery"
        case "send_cooldown": "Cooling down"
        case "send_authority": "Send unavailable"
        case "no_worker": "Reconnecting"
        case "window_closed": "Window closed"
        case "": "Unknown"
        default: state.workspaceLabel
        }
    }

    static func stateHint(_ state: String?) -> String? {
        switch state {
        case "budget_spent": "It has sent everything this campaign can take from it today."
        case "hours_closed": "It is outside its own sending hours."
        case "no_working_day": "Today is not one of its working days."
        case "domain_auth": "Its domain is failing SPF or DMARC, so nothing cold is sent from it."
        case "resting": "It is out of cold rotation and keeps warming."
        case "health_hold": "Its warmup health is holding cold sending until that lifts."
        case "cloud_status_hold": "Warmbly Cloud has not reported a current status for it yet."
        case "send_recovery": "A send or provider refusal on it is unresolved."
        case "send_cooldown": "It is cooling down after a provider refusal."
        case "send_authority": "Sending from it is not available right now."
        case "no_worker": "No sending worker holds it right now; it is being placed again."
        case "window_closed": "The campaign's sending window is closed."
        default: nil
        }
    }

    static func tone(_ state: String?) -> Color {
        switch state {
        case "sending": WTheme.positive
        case "domain_auth", "health_hold", "send_recovery": WTheme.negative
        case "hours_closed", "cloud_status_hold", "send_cooldown", "send_authority", "no_worker", "window_closed": WTheme.warning
        default: WTheme.inkSecondary
        }
    }

    static func limitedBy(_ kind: String?) -> String {
        switch kind {
        case "mailbox_daily_cap", nil, "": "Its own daily cap"
        case "campaign_daily_limit": "The campaign daily limit"
        case "campaign_ramp": "The campaign ramp-up"
        case "warmup_graduation": "Easing out of warmup"
        case "workspace_risk": "The workspace sending posture"
        default: (kind ?? "").workspaceLabel
        }
    }

    static func provider(_ provider: String) -> String {
        switch provider {
        case "gmail": "Google"
        case "outlook": "Microsoft"
        case "smtp_imap": "SMTP and IMAP"
        default: provider.workspaceLabel
        }
    }

    static func window(_ window: CampaignSendPlan.Window, zone: TimeZone) -> String {
        if let starts = window.startsAt, starts > .now { return "Starts \(CampaignInsightFormat.moment(starts, in: zone))" }
        if window.sendingDay == false {
            return window.opensAt.map { "Not a sending day. Opens \(CampaignInsightFormat.moment($0, in: zone))" } ?? "Not a sending day"
        }
        if window.openNow == true {
            return window.closesAt.map { "Open until \(CampaignInsightFormat.moment($0, in: zone))" } ?? "Open"
        }
        return window.opensAt.map { "Opens \(CampaignInsightFormat.moment($0, in: zone))" } ?? "Closed for today"
    }

    /// The one sentence under the number: what decided it.
    static func headline(_ plan: CampaignSendPlan) -> String {
        let zone = plan.clock
        if plan.mailboxes?.isEmpty != false { return "No mailbox is attached to this campaign, so nothing can go out." }
        if plan.status != "active" {
            let held = plan.limits?.first { $0.kind == "not_running" }?.emails ?? 0
            return "Once started, this campaign would send about \(((plan.expectedRemaining ?? 0) + held).formatted()) today."
        }
        switch plan.bottleneck ?? "" {
        case "":
            return plan.projectedToday == plan.configuredCeiling ? "Nothing is holding it below your settings." : "Every mailbox is sending at its cap."
        case "budget_spent":
            return "Every mailbox has used its budget for today; sending resumes on the next budget day."
        case "leads":
            let due = (plan.leads?.dueNow ?? 0) + (plan.leads?.dueLaterToday ?? 0)
            return "Only \(due.formatted()) steps are due today; the mailboxes could send more."
        case "sending_window":
            if let starts = plan.window?.startsAt, starts > .now {
                return "The campaign starts \(CampaignInsightFormat.moment(starts, in: zone)) (\(CampaignInsightFormat.zoneName(zone)) time); nothing goes out before then."
            }
            return plan.window?.opensAt.map { "Outside the sending window; it opens \(CampaignInsightFormat.moment($0, in: zone))." } ?? "Outside the sending window."
        case "new_lead_cap":
            return "The new-leads-per-day limit (\((plan.leads?.maxNewLeadsPerDay ?? 0).formatted())) holds it; follow-ups keep going."
        case "org_daily_limit":
            return "Your plan allows \((plan.organization?.dailyLimit ?? 0).formatted()) campaign emails a day across the workspace."
        case let kind:
            return "\(limit(kind)) is holding it below the \((plan.configuredCeiling ?? 0).formatted()) your settings allow."
        }
    }
}
