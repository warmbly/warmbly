import SwiftUI

/// One mailbox's health, backed by GET analytics/accounts/:id and seeded with
/// the list row so the push renders at once: its score and issues, today's
/// sending, its warmup ramp and standing, where warmup landed, and errors.
struct AnalyticsAccountDetailView: View {
    @Environment(AppEnvironment.self) private var env
    let account: AccountHealthRow

    @State private var slot = AnalyticsSlot<AccountHealthRow>()
    @State private var seedContext: String?
    @State private var ticket = 0
    @State private var shown = false

    private var access: AnalyticsAccess { AnalyticsAccess(session: env.session) }
    /// The list row seeds the screen only in the context it was loaded in; after a switch it is not shown.
    private var current: AccountHealthRow? {
        slot.value ?? (slot.failure == nil && (seedContext == nil || seedContext == access.context) ? account : nil)
    }
    private var presenceKey: String { "mailbox:\(account.id)" }

    var body: some View {
        SettingsPage(title: "Mailbox health", spacing: 16) {
            if let failure = slot.failure, slot.value != nil {
                AnalyticsStaleNotice(failure: failure, loadedAt: slot.loadedAt) { await load() }
            }
            if let current {
                heroCard(current).reveal(shown, 0)
                sendingCard(current)
                if let usage = current.dailyUsage {
                    todayCard(usage, current).reveal(shown, 1)
                }
                if current.warmupStatus?.enabled == true || current.warmupHealth?.state != nil {
                    warmupCard(current).reveal(shown, 2)
                }
                if let placement = current.warmupPlacement, (placement.delivered ?? 0) > 0 || (placement.otherDelivered ?? 0) > 0 {
                    placementCard(placement).reveal(shown, 3)
                }
                if let errors = current.errors, !errors.isEmpty {
                    errorsCard(errors).reveal(shown, 4)
                }
            } else if let failure = slot.failure {
                AnalyticsFailureCard(failure: failure, what: "this mailbox's health") { await load() }
            } else {
                AnalyticsLoadingCards()
            }
        }
        .task(id: access.context) {
            if seedContext == nil { seedContext = access.context }
            shown = true
            await load()
        }
        .refreshable { await load() }
        .onChange(of: env.realtime.pulse(for: .emailAccounts)) {
            Task { await load() }
        }
        .presenceResource(presenceKey)
    }

    /// Latest wins; an answer for another sign-in, workspace or role is dropped, and a passing failure keeps the last answer marked stale.
    private func load() async {
        let access = access
        guard access.canView else { slot.fail(access.context, .noAccess("Mailbox health needs the View analytics permission.")); return }
        ticket += 1
        let mine = ticket
        slot.begin(access.context)
        do {
            let fresh: AccountHealthRow = try await env.api.get("analytics/accounts/\(account.id)")
            guard mine == ticket, access.context == self.access.context else { return }
            withAnimation(.snappy) { slot.succeed(access.context, fresh) }
        } catch {
            guard mine == ticket, access.context == self.access.context else { return }
            guard let failure = AnalyticsFailure(error) else { slot.cancel(); return }
            slot.fail(access.context, failure)
        }
    }

    // MARK: Hero

    private func heroCard(_ current: AccountHealthRow) -> some View {
        let tone = AnalyticsToneMap.health(current.health?.status)
        let score = current.health?.score ?? 0
        let issues = current.health?.issues ?? []
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                MailboxAvatar(email: current.email ?? "", avatarURL: account.avatarURL, brand: account.resolvedBrand, seed: current.id, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(current.email ?? "Mailbox")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle(current))
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                ResourceViewers(resource: presenceKey)
            }
            Hairline()
            HStack(spacing: 18) {
                SweepRing(fraction: Double(score) / 100, color: tone.color, shown: shown, lineWidth: 9) {
                    CountUpText(value: shown ? Double(score) : 0, format: { "\(Int($0.rounded()))" })
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .animation(.easeOut(duration: 1.1).delay(0.15), value: shown)
                }
                .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 6) {
                    StatusPill(text: healthLabel(current), tone: tone)
                    Text(issues.isEmpty ? "Nothing needs attention" : "\(issues.count) \(issues.count == 1 ? "thing" : "things") to look at")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WTheme.ink)
                    Text("Health score out of 100")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Spacer(minLength: 0)
            }
            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(issues, id: \.self) { issue in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(WTheme.warning)
                                .padding(.top, 1)
                            Text(issue)
                                .font(.system(size: 14.5))
                                .foregroundStyle(WTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .coverCard()
    }

    private func subtitle(_ current: AccountHealthRow) -> String {
        var parts = [account.providerLabel]
        if let synced = current.lastSyncedAt { parts.append("synced \(WFormat.ago(synced)) ago") }
        if current.inCampaign == true { parts.append("in a campaign") }
        return parts.joined(separator: "  ·  ")
    }

    private func healthLabel(_ current: AccountHealthRow) -> String {
        switch current.health?.status {
        case "healthy": "Healthy"
        case "warning": "Warning"
        case "error": "Needs fixing"
        default: "Unknown"
        }
    }

    // MARK: Today

    private func todayCard(_ usage: AnalyticsAccountUsage, _ current: AccountHealthRow) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            CardTitle("Today", caption: "Sends against this mailbox's daily limits")
            usageRow("Campaign", symbol: "paperplane.fill", sent: usage.campaignSent ?? 0, limit: usage.campaignLimit ?? 0, color: WTheme.accent, delay: 0.2)
            if let warmupLimit = usage.warmupLimit, warmupLimit > 0 {
                usageRow("Warmup", symbol: "flame.fill", sent: usage.warmupSent ?? 0, limit: warmupLimit, color: Tone.orange.color, delay: 0.3)
            }
            if let ramp = current.coldRamp, let ceiling = ramp.ceiling, let cap = ramp.mailboxCap {
                note(ramp.held == true
                    ? "The cold limit is held at \(ceiling) of its \(cap) cap while a recent spam placement settles."
                    : "The cold limit climbs from \(ceiling) toward its \(cap) cap" + ((ramp.daysToFullCap ?? 0) > 0 ? ", \(ramp.daysToFullCap ?? 0) more clean \((ramp.daysToFullCap ?? 0) == 1 ? "day" : "days")." : " today."),
                     symbol: "chart.line.uptrend.xyaxis", tone: ramp.held == true ? .amber : .slate)
            }
        }
        .coverCard()
    }

    private func note(_ text: String, symbol: String, tone: Tone) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tone == .slate ? WTheme.inkTertiary : tone.color)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Sending

    /// A provider pause, a safety hold or time out of cold rotation, as the server recorded each; nothing when sending normally.
    @ViewBuilder
    private func sendingCard(_ current: AccountHealthRow) -> some View {
        let pause = current.sendPause
        let hold = current.sendRecoveryReason.flatMap { $0.isEmpty ? nil : $0 }
        let lifecycle = current.sendLifecycle
        if pause != nil || hold != nil || lifecycle != nil {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle("Sending", caption: "Why this mailbox isn't sending as usual")
                if let pause {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(pause.reasonLabel)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(pause.held == true ? WTheme.negative : WTheme.ink)
                        if let until = pause.until {
                            Text("Paused until \(until.formatted(date: .abbreviated, time: .shortened))")
                        }
                        if let retry = pause.retryAt {
                            Text("Warmbly tries one send on its own at \(retry.formatted(date: .abbreviated, time: .shortened))")
                        }
                        if let message = pause.providerMessage, !message.isEmpty {
                            Text(message)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(WTheme.inkSecondary)
                                .textSelection(.enabled)
                        }
                    }
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let hold, pause == nil {
                    note(Self.holdLabel(hold), symbol: "hand.raised.fill", tone: .rose)
                }
                if let lifecycle {
                    let since = lifecycle.since.map { " since \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
                    note("Out of cold rotation (\((lifecycle.state ?? "resting").replacingOccurrences(of: "_", with: " ")))\(since)." +
                        ((lifecycle.reason ?? "").isEmpty ? "" : " \(lifecycle.reason ?? "")"),
                         symbol: "moon.zzz.fill", tone: .slate)
                }
            }
            .coverCard()
        }
    }

    /// Warmup send failure as the dashboard reads it: a loading worker shows after an hour, provider throttling never, anything else for a day.
    @ViewBuilder
    private func sendFailureNote(_ failure: AnalyticsWarmupSendFailure, provider: String?, cloud: Bool) -> some View {
        let now = Date.now
        let who = cloud ? "Warmbly Cloud" : "Warmbly"
        if let at = failure.at, at <= now {
            if failure.isLoading {
                if now.timeIntervalSince(at) < 3600, let first = failure.firstFailureAt, now.timeIntervalSince(first) >= 3600 {
                    note("\(who) has repeatedly been unable to load this mailbox for warmup for at least an hour, and no later warmup send was confirmed. This is not a sign that the credentials are wrong; active mailboxes reload on their own. Last failure \(at.formatted(date: .abbreviated, time: .shortened)).",
                         symbol: "exclamationmark.triangle.fill", tone: .rose)
                }
            } else if failure.isThrottle {
                if now.timeIntervalSince(at) < 86400 {
                    let host = provider == "gmail" ? "Google" : provider == "outlook" ? "Microsoft" : "The mail server"
                    note("\(host) asked this mailbox to slow down, so \(who) held one warmup email at \(at.formatted(date: .omitted, time: .shortened)). Warmup keeps to the provider's pace; nothing needs doing.",
                         symbol: "tortoise.fill", tone: .slate)
                }
            } else if now.timeIntervalSince(at) < 86400 {
                VStack(alignment: .leading, spacing: 4) {
                    note("\(who) reported a failed warmup send from this mailbox, and no later one was confirmed. Last failure \(at.formatted(date: .abbreviated, time: .shortened)).",
                         symbol: "exclamationmark.triangle.fill", tone: .rose)
                    if let message = failure.message, !message.isEmpty {
                        Text(message)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(WTheme.inkSecondary)
                            .textSelection(.enabled)
                            .padding(.leading, 21)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(provider == "smtp_imap"
                        ? "If it reports a connection problem, check the SMTP host, port and password in the mailbox's settings."
                        : "Temporary worker or provider failures are retried automatically. Reconnect only if the provider reports a sign-in or permission error.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .padding(.leading, 21)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func holdLabel(_ reason: String) -> String {
        switch reason {
        case "authentication": "Sending is held until the mailbox signs in again."
        case "permanent": "Sending is held after the provider refused it permanently."
        case "domain_auth": "Sending is held while the domain's authentication fails."
        case "conflict": "Sending is held because another connection is using this mailbox."
        default: "Sending is held for safety."
        }
    }

    private func usageRow(_ label: String, symbol: String, sent: Int, limit: Int, color: Color, delay: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 18)
                Text(label)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.ink)
                Spacer()
                Text("\(Text("\(sent)").foregroundStyle(WTheme.ink).fontWeight(.semibold)) of \(limit)")
                    .font(.system(size: 14))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
            }
            GrowBar(fraction: limit > 0 ? Double(sent) / Double(limit) : 0, color: color, shown: shown, delay: delay, height: 8)
                .padding(.leading, 26)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Warmup

    private func warmupCard(_ current: AccountHealthRow) -> some View {
        let status = current.warmupStatus
        let ceiling = max(1, status?.maxVolume ?? 40)
        let today = min(ceiling, status?.targetVolume ?? 0)
        let paused = status?.paused == true
        let health = current.warmupHealth
        return VStack(alignment: .leading, spacing: 16) {
            CardTitle(title: "Warmup", caption: paused ? "Paused" : "Day \(status?.daysActive ?? 0) of the ramp") {
                if let state = health?.state {
                    StatusPill(text: Self.standing(state), tone: AnalyticsToneMap.warmupState(state))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                WarmupBar(progress: shown ? Double(today) / Double(ceiling) : 0, paused: paused)
                    .frame(height: 10)
                HStack {
                    Text("\(Text("\(today)").foregroundStyle(WTheme.ink).fontWeight(.semibold)) a day now")
                    Spacer()
                    Text("ceiling \(ceiling)")
                }
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(WTheme.inkSecondary)
            }
            HStack(spacing: 0) {
                AnalyticsMiniStat(label: "Sent today", value: "\(status?.currentVolume ?? 0)")
                // The configured share of warmup sends that get a reply, not a measured rate.
                AnalyticsMiniStat(label: "Replies set", value: "\(status?.replyRate ?? 0)%")
                AnalyticsMiniStat(label: "Days", value: "\(status?.daysActive ?? 0)")
            }
            if let failure = status?.sendFailure {
                sendFailureNote(failure, provider: current.provider, cloud: health?.source == "cloud")
            }
            if let hold = status?.rampHold {
                note("The ramp is paused: \(hold.placements ?? 0) spam \((hold.placements ?? 0) == 1 ? "placement" : "placements") in \(hold.sends ?? 0) sends over 48 hours." +
                    (hold.volumeCut == true ? " Today's volume is also reduced." : "") +
                    (hold.resumesAt.map { " It climbs again \($0.formatted(date: .abbreviated, time: .shortened)) if nothing else lands." } ?? ""),
                     symbol: "pause.circle.fill", tone: .amber)
            }
            if let limit = status?.partnerLimit {
                note("Today's target is \(limit.reachable ?? 0) because that many partners can be reached; the ramp alone would send \(limit.rampTarget ?? 0).",
                     symbol: "person.2.fill", tone: .slate)
            }
            if let next = status?.nextSendAt, !paused {
                note("Next warmup send \(next.formatted(date: .omitted, time: .shortened)).", symbol: "clock", tone: .slate)
            }
            if let health, (health.partnerMailboxes7d ?? 0) + (health.received7d ?? 0) > 0 {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], alignment: .leading, spacing: 10) {
                    AnalyticsMiniStat(label: "Partners, 7d", value: (health.partnerMailboxes7d ?? 0).formatted())
                    AnalyticsMiniStat(label: "Domains", value: (health.partnerDomains7d ?? 0).formatted())
                    AnalyticsMiniStat(label: "Workspaces", value: (health.partnerOrganizations7d ?? 0).formatted())
                    AnalyticsMiniStat(label: "Received, 7d", value: (health.received7d ?? 0).formatted())
                    AnalyticsMiniStat(label: "From", value: "\((health.senders7d ?? 0).formatted()) senders")
                }
                Text("Partners are confirmed warmup deliveries this mailbox made; received is verified arrivals from the pool." +
                    (health.poolType.map { " Pool: \($0 == "premium" ? "Regular" : $0.capitalized)." } ?? "") +
                    (health.source == "cloud" ? " Standing reported by Warmbly Cloud." : ""))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = health?.reason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let until = health?.blockedUntil {
                Label("Held until \(until.formatted(.dateTime.month(.abbreviated).day().hour().minute()))", systemImage: "clock")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WTheme.negative)
            }
        }
        .coverCard()
    }

    static func standing(_ state: String) -> String {
        switch state {
        case "healthy": "Good standing"
        case "watch": "Watched"
        case "throttled": "Slowed down"
        case "quarantined": "Quarantined"
        case "blocked": "Blocked"
        default: state.prefix(1).uppercased() + state.dropFirst()
        }
    }

    // MARK: Placement

    private func placementCard(_ placement: AnalyticsPlacement) -> some View {
        let delivered = max(1, placement.delivered ?? 1)
        let parts: [(String, Int, Color)] = [
            ("Inbox", placement.inbox ?? 0, WTheme.positive),
            ("Tabs", placement.tabs ?? 0, WTheme.accent),
            ("Spam", placement.spam ?? 0, WTheme.negative),
        ]
        let rate = placement.inboxRate ?? 0
        // No rate below the sample floor; a 0% there would read as every message in spam.
        let rated = placement.inboxRate != nil
        return VStack(alignment: .leading, spacing: 14) {
            CardTitle(title: "Where warmup landed", caption: "\(placement.delivered ?? 0) verified at Google, Microsoft and Yahoo, last \(placement.windowDays ?? 7) days") {
                Text(rated ? String(format: "%.0f%%", rate) : "Too few to rate")
                    .font(rated ? .system(size: 22, weight: .semibold, design: .rounded) : .system(size: 13.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(!rated ? WTheme.inkSecondary : rate >= 90 ? WTheme.positive : rate >= 80 ? WTheme.warning : WTheme.negative)
            }
            GeometryReader { proxy in
                HStack(spacing: 3) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        if part.1 > 0 {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(part.2)
                                .frame(width: shown ? max(6, (proxy.size.width - 6) * CGFloat(part.1) / CGFloat(delivered)) : 0)
                                .animation(.spring(response: 0.9, dampingFraction: 0.8).delay(0.25 + Double(index) * 0.1), value: shown)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 12)
            HStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(part.2).frame(width: 7, height: 7)
                            Text(part.0)
                                .font(.system(size: 13))
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        Text("\(part.1)")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(WTheme.ink)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !rated {
                Text("The rate shows once \(placement.minSample ?? 20) deliveries at Google, Microsoft and Yahoo are verified.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            if let other = placement.otherDelivered, other > 0 {
                Text("\(other.formatted()) more at other mail hosts" + (placement.otherInboxRate.map { ", \(AnalyticsFmt.rate($0)) not in spam" } ?? "") +
                    ". Other hosts run their own filters, so they are shown and never counted in the rate.")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !env.session.restricted {
                NavigationLink {
                    WarmupPlacementView(initialMailboxID: account.id)
                } label: {
                    HStack {
                        Text("Placement by day and provider").font(.system(size: 15, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                    }
                    .foregroundStyle(WTheme.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .coverCard()
    }

    // MARK: Errors

    private func errorsCard(_ errors: [AnalyticsAccountError]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            CardTitle("Errors").padding(.bottom, 8)
            ForEach(Array(errors.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Hairline().padding(.leading, 46) }
                HStack(alignment: .top, spacing: 12) {
                    SettingsIcon(symbol: "exclamationmark.triangle.fill", color: severityTone(item.severity).color, size: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title ?? item.errorCode ?? "Error")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                        if let message = item.message, !message.isEmpty {
                            Text(message)
                                .font(.system(size: 13.5))
                                .foregroundStyle(WTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let action = item.actionRequired, !action.isEmpty {
                            Text(action)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(WTheme.warning)
                        }
                    }
                    Spacer(minLength: 4)
                    if let created = item.createdAt {
                        Text(WFormat.ago(created))
                            .font(.system(size: 13))
                            .monospacedDigit()
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .coverCard()
    }

    private func severityTone(_ raw: String?) -> Tone {
        switch raw {
        case "critical", "error": .rose
        case "warning": .amber
        default: .slate
        }
    }
}
