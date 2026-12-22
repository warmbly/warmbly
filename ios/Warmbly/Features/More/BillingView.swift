import SwiftUI

/// Plan, usage, balance, invoices, discounts and limits, strictly read-only: nothing buys, changes or pays.
struct BillingView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var subscription: SubscriptionInfo?
    @State private var trial: TrialInfo?
    @State private var usage: OrgUsageSnapshot?
    @State private var credits: CreditBalance?
    @State private var creditUsage: CreditUsage?
    /// The window `creditUsage` was read for, and the one asked for; they differ while a new window loads.
    @State private var usageDays: Int?
    @State private var range = BillingUsageRange.month
    /// Advanced by every usage read, so a window switched away from never lands.
    @State private var usageGeneration = 0
    @State private var balance: WorkspaceDocument?
    @State private var pool: WorkspaceDocument?
    @State private var discounts: [WorkspaceDocument] = []
    /// Parts of the page whose read failed this load (not refused), named so the gap is visible.
    @State private var missing: [String] = []
    /// The plan itself failed to refresh while an earlier answer is on screen.
    @State private var stale = false
    @State private var loaded = false
    @State private var errorMessage: String?
    @State private var shown = false
    /// Advanced by every load and every reset, so only the newest read for the open key lands.
    @State private var generation = 0
    /// The member, workspace, server and Billing access the rows on screen were read under.
    @State private var loadedFor: BillingReadKey?
    /// The server refused billing to this member here; nothing read before stays on screen.
    @State private var refused: String?

    private var currentKey: BillingReadKey { BillingReadKey(env.session) }

    var body: some View {
        Group {
            if currentKey.context.kind == .off {
                ContentUnavailableView(
                    "No billing on this server",
                    systemImage: "checkmark.seal",
                    description: Text("This server runs without a billing provider, so there is no plan, trial or balance to show. Your role and the server's own settings still decide what you can use.")
                )
            } else if !currentKey.allowed || refused != nil {
                ContentUnavailableView(
                    "No access to billing",
                    systemImage: "lock",
                    description: Text(refused ?? "Your roles in this workspace no longer include billing.")
                )
            } else if !loaded, !hasPrimary, errorMessage == nil {
                SkeletonRows(rows: 5)
                    .padding(.top, 8)
            } else if let errorMessage, !hasPrimary {
                ErrorStateView(title: "Couldn't load billing", message: errorMessage) {
                    await refresh()
                }
            } else {
                content
            }
        }
        .navigationTitle("Billing")
        .surfaceTitleDisplayMode()
        .task(id: currentKey) {
            // Another member, workspace, server, sign-in or billing view: nothing read before stays.
            if loadedFor != currentKey {
                reset()
                loadedFor = currentKey
            }
            // The first open waits for the server's answer once; later ones revalidate it alongside.
            if env.session.billingEnabled == nil {
                await env.session.refreshServerBilling()
            } else {
                Task { await env.session.refreshServerBilling() }
            }
            guard loadedFor == currentKey, !Task.isCancelled else { return }
            await load()
        }
        .onChange(of: env.realtime.pulse(for: .billing)) { _, _ in
            Task { await load() }
        }
        .onChange(of: range) { _, _ in
            Task { await loadUsage() }
        }
    }

    // MARK: Content

    private var content: some View {
        let kind = currentKey.context.kind
        return SettingsPage(title: "Billing") {
            if kind == .full {
                planCard
            }
            ForEach(notices, id: \.title) { notice in
                noticeView(notice)
            }
            // The balance-only view follows the dashboard's Balance tab: no plan usage, pool or discounts.
            if kind != .balance {
                usageSection
            }
            if kind != .partner, credits != nil || creditUsage != nil {
                BillingAISpendCard(
                    credits: credits, usage: creditUsage, usageDays: usageDays, range: $range,
                    balance: reseller == nil ? balance : nil, shown: shown
                )
            }
            // A reseller bills this workspace: its balance, card and discounts are not this customer's to pay.
            if kind != .partner, reseller == nil, let balance, !balance.flag("unlimited") {
                BillingBalanceCard(balance: balance, shown: shown)
            }
            if kind == .full, let pool, pool.flag("available") {
                BillingPremiumPoolCard(pool: pool, shown: shown)
            }
            if kind == .full, reseller == nil {
                discountsSection
            }
            detailsSection
        }
        .refreshable { await refresh() }
        .onAppear { shown = true }
    }

    /// Pull to refresh: the server's billing answer and this member's view are checked again before the reads.
    private func refresh() async {
        await env.session.refreshServerBilling(force: true)
        guard loadedFor == currentKey else { return }
        await load()
    }

    /// The read the page cannot stand without: the plan for the owner, the balance for the balance view.
    private var hasPrimary: Bool {
        switch currentKey.context.kind {
        case .full: subscription != nil
        case .balance: credits != nil || balance != nil
        default: loaded
        }
    }

    // MARK: Plan card

    private var planCard: some View {
        let style = planStyle
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 14) {
                    SettingsIcon(symbol: style.symbol, color: style.color, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your plan")
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                        Text(planName)
                            .displayFont(26, weight: .semibold)
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    Spacer(minLength: 8)
                    if reseller == nil, let status = statusChip {
                        chip(status.label, tone: status.tone)
                    }
                }
                Text(style.tagline)
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                if let reseller {
                    Label("Billed through \(reseller)", systemImage: "person.2.badge.gearshape.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .padding(.top, 12)
                } else {
                    priceLine
                }
            }
            .padding(18)
            Hairline()
            HStack(spacing: 0) {
                ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                    if index > 0 {
                        Rectangle().fill(WTheme.hairline).frame(width: 1).padding(.vertical, 12)
                    }
                    factCell(fact.caption, fact.value)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .surfaceCard(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .reveal(shown, 0)
        .animation(.snappy, value: usage != nil)
    }

    /// The plan's price as the server named it, for a workspace that pays Warmbly itself.
    @ViewBuilder private var priceLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(priceAmount)
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
            if let unit = priceUnit {
                Text(unit)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.inkSecondary)
            }
            if let savings = priceSavings {
                Text(savings)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WTheme.positive)
                    .padding(.leading, 4)
            }
        }
        .padding(.top, 12)
        .accessibilityElement(children: .combine)
        if let note = priceNote {
            Text(note)
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func factCell(_ caption: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(caption)
                .font(.system(size: 12))
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 14.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func chip(_ label: String, tone: Tone) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tone.color)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(tone.background, in: Capsule())
    }

    // MARK: Notices

    private struct Notice {
        let tone: Tone
        let symbol: String
        let title: String
        let body: String
    }

    /// The plan's standing in plain words. Nothing here asks to buy or pay.
    private var notices: [Notice] {
        var list: [Notice] = []
        if stale {
            list.append(Notice(
                tone: .amber, symbol: "arrow.clockwise", title: "Couldn't refresh",
                body: "Showing what was last loaded. Pull down to try again."
            ))
        }
        if !missing.isEmpty {
            list.append(Notice(
                tone: .slate, symbol: "exclamationmark.circle", title: "Some details didn't load",
                body: "\(ListFormatter.localizedString(byJoining: missing)) couldn't be read this time. Pull down to try again."
            ))
        }
        let kind = currentKey.context.kind
        if kind == .partner, let partner = env.session.partnerManaged {
            // The dashboard's partner view: who bills, and whether they paused the workspace. Nothing of its money.
            let brand = partner.brand
            list.append(Notice(
                tone: .indigo, symbol: "person.2.badge.gearshape.fill", title: "Billed through \(brand)",
                body: "\(brand) manages this workspace's plan, mailboxes, balance and invoices. Changes to any of them are made there, not here. Usage below is for reference."
            ))
            if partner.paused {
                let deletes = partner.cancelled ? partner.deletesAt.map { " Unless \(brand) restores it, the workspace is deleted on \($0.formatted(.dateTime.month(.wide).day().year()))." } ?? "" : ""
                list.append(Notice(
                    tone: .amber, symbol: "pause.circle.fill", title: "Paused by \(brand)",
                    body: "Sending and warmup are stopped and the workspace is read only until it is resumed there.\(deletes)"
                ))
            }
        } else if kind == .full, let reseller {
            // Plan standing, renewal and trial are the reseller's to settle, so none is shown as this customer's.
            list.append(Notice(
                tone: .indigo, symbol: "person.2.badge.gearshape.fill", title: "Billed through \(reseller)",
                body: "Plan, payment and balance for this workspace are managed by \(reseller). Usage and limits here are for reference."
            ))
        } else if kind == .balance, currentKey.context.agency == nil {
            list.append(Notice(
                tone: .slate, symbol: "wallet.bifold.fill", title: "Workspace balance",
                body: "Your roles cover this workspace's balance and AI spend. Its plan and payment method are managed by the workspace owner."
            ))
        } else if subscription?.status == "past_due" || subscription?.status == "unpaid" {
            list.append(Notice(
                tone: .rose, symbol: "exclamationmark.triangle.fill", title: "Payment failed",
                body: "The latest charge for the plan didn't go through. The workspace's billing managers can see and settle it."
            ))
        }
        if kind == .full, reseller == nil, subscription?.cancelAtPeriodEnd == true, subscription?.status != "canceled" {
            let end = subscription?.currentPeriodEnd.map { $0.formatted(.dateTime.month(.wide).day()) }
            list.append(Notice(
                tone: .amber, symbol: "calendar.badge.exclamationmark",
                title: end.map { "Ends on \($0)" } ?? "Ends with this period",
                body: "The plan stays fully active until then."
            ))
        }
        if kind == .full, reseller == nil, trial?.isExpired == true, subscription?.status != "active" {
            list.append(Notice(
                tone: .slate, symbol: "hourglass", title: "Trial ended",
                body: "Sending and warmup are limited until the workspace is on a plan."
            ))
        }
        if kind == .full, let reason = subscription?.managedReason, !reason.isEmpty {
            let until = subscription?.managedUntil.map { " until \($0.formatted(.dateTime.month(.wide).day().year()))" } ?? ""
            list.append(Notice(
                tone: .sky, symbol: "person.badge.shield.checkmark.fill", title: "Set by Warmbly support\(until)",
                body: reason
            ))
        }
        if kind == .balance, let name = currentKey.context.agency {
            // The dashboard's agency view: the agency owns the plan and invoices; the workspace's own balance stays here.
            let covered = Self.number(balance, "agency_usd").map { " Its balance adds \(WFormat.usd($0)) for AI here; mailboxes and domains are paid from this workspace's own balance." } ?? ""
            let leave = env.session.isOwner ? " Taking this workspace out of the agency is in Workspace settings." : ""
            list.append(Notice(
                tone: .indigo, symbol: "building.2.crop.circle.fill", title: "Billed through \(name)",
                body: "This workspace's plan comes from \(name), and its campaign sends count toward the agency's shared monthly pool. The agency's owner and admins manage the plan, top-ups and invoices.\(covered)\(leave)"
            ))
        }
        if kind == .balance, balance?.flag("unlimited") == true || credits?.unlimited == true {
            list.append(Notice(
                tone: .slate, symbol: "infinity", title: "AI use isn't metered",
                body: "This server doesn't charge for AI, so there is nothing to pay for here."
            ))
        }
        return list
    }

    private func noticeView(_ notice: Notice) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: notice.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(notice.tone.color)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(notice.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
                Text(notice.body)
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(notice.tone.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: Usage

    /// A limit the server enforces, one it left unmetered, or one this page could not read.
    private enum MeterLimit {
        case capped(Double)
        case unlimited
        case unknown
    }

    private struct Meter: Identifiable {
        let id: String
        let icon: String
        let color: Color
        let label: String
        /// Nil when the count was not read; never shown as zero.
        let used: Double?
        let limit: MeterLimit
        var format: (Double) -> String = { WFormat.compact(Int($0)) }
    }

    /// In `limits` an absent key is unmetered, but only when the object itself was read.
    private static func limit(_ value: Int?, read: Bool) -> MeterLimit {
        guard read else { return .unknown }
        return value.map { MeterLimit.capped(Double($0)) } ?? .unlimited
    }

    private var meters: [Meter] {
        // The billing read first; the workspace as the session loaded it while that is out.
        let counts = usage?.counts ?? env.session.currentOrg?.counts
        let limits = usage?.limits ?? env.session.currentOrg?.limits
        let read = limits != nil
        let mailboxLimit: MeterLimit = if let box = usage?.mailboxes {
            box.allowance.map { MeterLimit.capped(Double($0)) } ?? .unlimited
        } else {
            Self.limit(limits?.maxEmailAccounts, read: read)
        }
        var rows: [Meter] = [
            Meter(
                id: "mailboxes", icon: "envelope.fill", color: SettingsPalette.mailboxes, label: "Mailboxes",
                used: (usage?.mailboxes?.used ?? counts?.emailAccounts).map(Double.init), limit: mailboxLimit
            ),
            Meter(
                id: "sent", icon: "paperplane.fill", color: SettingsPalette.analytics, label: "Sent today",
                used: counts?.emailsSentToday.map(Double.init), limit: Self.limit(limits?.dailyCampaignLimit, read: read)
            ),
            Meter(
                id: "campaigns", icon: "megaphone.fill", color: SettingsPalette.deals, label: "Active campaigns",
                used: counts?.activeCampaigns.map(Double.init), limit: Self.limit(limits?.maxActiveCampaigns, read: read)
            ),
            Meter(
                id: "contacts", icon: "person.crop.rectangle.stack.fill", color: SettingsPalette.tasks, label: "Contacts",
                used: counts?.totalContacts.map(Double.init), limit: Self.limit(limits?.maxContacts, read: read)
            ),
            Meter(
                id: "members", icon: "person.2.fill", color: SettingsPalette.members, label: "Members",
                used: counts?.totalMembers.map(Double.init), limit: Self.limit(limits?.maxTeamMembers, read: read)
            ),
        ]
        if let storage = usage?.storage, let limit = storage.limitBytes, limit > 0 {
            rows.append(Meter(
                id: "storage", icon: "externaldrive.fill", color: SettingsPalette.activity, label: "Storage",
                used: storage.usedBytes.map(Double.init), limit: .capped(Double(limit)),
                format: { Self.bytes(Int64($0)) }
            ))
        }
        return rows
    }

    private static func bytes(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: count)
    }

    private var usageSection: some View {
        SettingsSection(
            "Usage",
            footer: "Live counts against the limits this workspace is held to. \"Sent today\" counts the server's day (UTC).",
            dividerLeading: 58
        ) {
            ForEach(Array(meters.enumerated()), id: \.element.id) { index, meter in
                meterRow(meter, index: index)
            }
        }
        .reveal(shown, 1)
    }

    private func meterRow(_ meter: Meter, index: Int) -> some View {
        let fraction: Double? = if case let .capped(limit) = meter.limit, let used = meter.used { limit > 0 ? min(1, used / limit) : 1 } else { nil }
        let limitText: String = switch meter.limit {
        case .capped(let limit): "of \(meter.format(limit))"
        case .unlimited: "· No limit"
        case .unknown: "· Limit not loaded"
        }
        let tint = (fraction ?? 0) >= 1 ? WTheme.negative : (fraction ?? 0) >= 0.85 ? WTheme.warning : meter.color
        return HStack(alignment: .center, spacing: 12) {
            SettingsIcon(symbol: meter.icon, color: meter.color)
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(meter.label)
                        .font(.system(size: 16))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(meter.used.map(meter.format) ?? "–")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                            .contentTransition(.numericText())
                            .accessibilityLabel(meter.used == nil ? "Not loaded" : meter.used.map(meter.format) ?? "")
                        Text(limitText)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WTheme.inkTertiary)
                    }
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                if let fraction {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(WTheme.fill)
                            Capsule()
                                .fill(tint)
                                .frame(width: shown ? max(5, proxy.size.width * fraction) : 0)
                                .animation(.spring(response: 0.9, dampingFraction: 0.85).delay(0.15 + Double(index) * 0.06), value: shown)
                        }
                    }
                    .frame(height: 5)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    // MARK: AI, balance and pool

    /// Dollars from a backend with the balance, credits from one before it.
    private var inDollars: Bool {
        credits?.balanceUSD != nil || creditUsage?.spentMonthUSD != nil
    }

    // MARK: Discounts

    @ViewBuilder
    private var discountsSection: some View {
        if !discounts.isEmpty {
            SettingsSection("Discounts") {
                ForEach(Array(discounts.enumerated()), id: \.offset) { _, row in
                    SettingsRow(
                        icon: "tag.fill", color: row.text("status") == "canceled" ? WTheme.paused : WTheme.positive,
                        title: Self.discountTitle(row),
                        subtitle: Self.discountDetail(row),
                        value: Self.discountStatus(row.text("status")), accessory: .none
                    )
                }
            }
            .reveal(shown, 5)
        }
    }

    /// The customer list carries no code (only the admin join does), so the discount is named by what it gives.
    private static func discountTitle(_ row: WorkspaceDocument) -> String {
        let code = row.text("code")
        if !code.isEmpty { return code }
        switch row.text("type") {
        case "percent" where row.int("percent_off") > 0: return "\(row.int("percent_off"))% off"
        case "fixed":
            if let amount = number(row, "amount_off"), amount > 0 {
                let currency = row.text("currency", "usd").uppercased()
                return "\(amount.formatted(.currency(code: currency))) off"
            }
            return "Amount off"
        case "trial_extension" where row.int("trial_extension_days") > 0:
            return "\(row.int("trial_extension_days")) more trial days"
        default: return "Discount"
        }
    }

    /// `pending` waits for the next checkout or invoice; `applied` took effect; `canceled` never will.
    private static func discountStatus(_ status: String) -> String {
        switch status {
        case "applied": "Applied"
        case "pending": "Pending"
        case "canceled": "Canceled"
        default: status.capitalized
        }
    }

    private static func discountDetail(_ row: WorkspaceDocument) -> String {
        if let when = date(row, "applied_at") {
            return "Applied \(when.formatted(.dateTime.month(.abbreviated).day().year()))"
        }
        if let when = date(row, "redeemed_at") {
            return "Redeemed \(when.formatted(.dateTime.month(.abbreviated).day().year()))"
        }
        return ""
    }

    // MARK: Details

    private var detailsFooter: String {
        let context = currentKey.context
        if context.kind == .partner, let partner = env.session.partnerManaged {
            return "Billing is read only in the app. Plans, payments and the balance are managed by \(partner.brand)."
        }
        if let agency = context.agency {
            return "Billing is read only in the app. The plan and invoices are managed by \(agency); the balance by this workspace's billing managers."
        }
        return reseller.map { "Billing is read only in the app. Plans, payments and the balance are managed by \($0)." }
            ?? "Billing is read only in the app. Plans, payments and the balance are managed by your workspace's billing managers."
    }

    private var detailsSection: some View {
        let context = currentKey.context
        return SettingsSection(context.showsBalance ? "History and limits" : "Limits", footer: detailsFooter) {
            // Each page stays open only for the member, workspace and billing view it was opened under.
            let session = env.session
            if context.showsBalance {
                NavigationLink { BillingGate(session) { BillingActivityView() } } label: {
                    SettingsRow(icon: "list.bullet.rectangle.fill", color: SettingsPalette.analytics, title: "Balance activity", subtitle: "AI use, additions and renewals")
                }
                .buttonStyle(MoreRowPressStyle())
            }
            if context.showsInvoices {
                NavigationLink { BillingGate(session) { key in BillingInvoicesView(key: key) } } label: {
                    SettingsRow(icon: "doc.text.fill", color: SettingsPalette.organization, title: "Invoices", subtitle: "Details and PDFs")
                }
                .buttonStyle(MoreRowPressStyle())
            }
            if context.showsBalance, credits?.unlimited != true {
                NavigationLink { BillingGate(session) { BillingSpendLimitsView() } } label: {
                    SettingsRow(icon: "slider.horizontal.3", color: SettingsPalette.billing, title: "Spend limits", subtitle: "AI caps and the low-balance notice")
                }
                .buttonStyle(MoreRowPressStyle())
            }
            NavigationLink { BillingGate(session) { BillingLimitsView() } } label: {
                SettingsRow(icon: "gauge.with.dots.needle.67percent", color: SettingsPalette.security, title: "Limits and features")
            }
            .buttonStyle(MoreRowPressStyle())
            // A reseller sets the plan, so Warmbly's catalogue and offers are not this customer's to choose from.
            if context.showsPlan, reseller == nil {
                NavigationLink { BillingGate(session) { BillingPlansView(currentPlanID: subscription?.planID ?? subscription?.plan?.id) } } label: {
                    SettingsRow(icon: "square.stack.3d.up.fill", color: SettingsPalette.templates, title: "Plans", subtitle: "What each plan includes")
                }
                .buttonStyle(MoreRowPressStyle())
            }
        }
        .reveal(shown, 6)
    }

    // MARK: Reading documents

    /// Same names as the dashboard: "Visa •••• 4242", "Apple Pay (Visa •••• 4242)".
    static func cardLabel(_ card: WorkspaceDocument) -> String {
        let brands = [
            "visa": "Visa", "mastercard": "Mastercard", "amex": "American Express", "discover": "Discover",
            "diners": "Diners Club", "jcb": "JCB", "unionpay": "UnionPay", "cartes_bancaires": "Cartes Bancaires",
            "link": "Link", "sepa_debit": "SEPA Direct Debit", "us_bank_account": "Bank account",
        ]
        let wallets = ["apple_pay": "Apple Pay", "google_pay": "Google Pay", "link": "Link"]
        let raw = card.text("brand")
        let brand = brands[raw] ?? (raw.isEmpty ? "Card" : raw.replacingOccurrences(of: "_", with: " ").capitalized)
        let last4 = card.text("last4")
        let label = last4.isEmpty ? brand : "\(brand) •••• \(last4)"
        return wallets[card.text("wallet")].map { "\($0) (\(label))" } ?? label
    }

    nonisolated static func number(_ doc: WorkspaceDocument?, _ key: String) -> Double? {
        guard let doc, case let .number(value)? = doc[key] else { return nil }
        return NSDecimalNumber(decimal: value).doubleValue
    }

    nonisolated static func date(_ doc: WorkspaceDocument?, _ key: String) -> Date? {
        guard let raw = doc?.text(key), !raw.isEmpty else { return nil }
        return MoreDate.parse(raw)
    }

    /// Dollars with cents only when there are cents: "$49", "$37.50".
    static func dollars(_ value: Double) -> String {
        let whole = (value * 100).rounded().truncatingRemainder(dividingBy: 100) == 0
        return value.formatted(.currency(code: "USD").precision(.fractionLength(whole ? 0 : 2)))
    }

    /// The plan's stored name with its first letter raised ("growth" reads "Growth"); nil reads "Free".
    static func planTitle(_ raw: String?) -> String {
        guard let raw, let first = raw.trimmingCharacters(in: .whitespaces).first else { return "Free" }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return first.uppercased() + trimmed.dropFirst()
    }

    // MARK: Derived

    /// The reseller that bills this workspace: the workspace's own `partner`, else its reseller plan. Nil when Warmbly bills it.
    private var reseller: String? {
        if let partner = env.session.partnerManaged { return partner.brand }
        let id = (subscription?.plan?.id ?? subscription?.planID)?.lowercased()
        return id == PlanStyle.managedID ? "your reseller" : nil
    }

    /// A plan the server could not load reads as unknown, never as the free tier.
    private var planName: String {
        if subscription?.plan == nil, subscription?.planID?.isEmpty == false { return "Plan unavailable" }
        return Self.planTitle(subscription?.plan?.name)
    }

    private var isTrialing: Bool {
        subscription?.status == "trialing" || trial?.isInTrial == true
    }

    private var statusChip: (label: String, tone: Tone)? {
        if isTrialing { return ("Trial", .sky) }
        switch subscription?.status {
        case "past_due": return ("Payment due", .rose)
        case "unpaid": return ("Unpaid", .rose)
        case "incomplete": return ("Incomplete", .amber)
        case "incomplete_expired": return ("Expired", .slate)
        case "paused": return ("Paused", .slate)
        case "canceled": return ("Canceled", .slate)
        case "active":
            return subscription?.cancelAtPeriodEnd == true ? ("Ending", .amber) : ("Active", .emerald)
        default: return nil
        }
    }

    private var planStyle: PlanStyle {
        PlanStyle(subscription?.plan?.name ?? (subscription?.planID?.isEmpty == false ? "" : nil), id: subscription?.plan?.id ?? subscription?.planID, trialing: isTrialing)
    }

    /// Billed interval from the charged price id, then the period length; nil when neither says.
    private var billedInterval: BillingInterval? {
        guard let sub = subscription, sub.managed != true else { return nil }
        if let charged = sub.stripePriceID, !charged.isEmpty, let plan = sub.plan {
            if charged == plan.stripePriceIDYearly { return .year }
            if charged == plan.stripePriceID { return .month }
        }
        guard let start = sub.currentPeriodStart, let end = sub.currentPeriodEnd, end > start else { return nil }
        let days = end.timeIntervalSince(start) / 86_400
        if days > 62 { return .year }
        return days >= 27 ? .month : nil
    }

    /// The plan's own price for the billed period; the yearly figure only when the plan has one.
    private var billedPrice: Double? {
        guard let plan = subscription?.plan, let price = plan.price, price > 0 else { return nil }
        switch billedInterval {
        case .year: return plan.priceYearly.flatMap { $0 > 0 ? $0 : nil }
        case .month: return plan.duration == "year" ? nil : price
        case nil: return nil
        }
    }

    private var priceAmount: String {
        if let billedPrice { return Self.dollars(billedPrice) }
        guard let plan = subscription?.plan else {
            // The subscription named a plan the server could not load; that is not the free tier.
            return subscription?.planID?.isEmpty == false ? "–" : "Free"
        }
        guard let price = plan.price, price > 0 else { return planStyle.unpriced }
        return Self.dollars(price)
    }

    private var priceUnit: String? {
        if billedPrice != nil { return billedInterval == .year ? "/ year" : "/ month" }
        guard (subscription?.plan?.price ?? 0) > 0 else { return nil }
        return subscription?.plan?.duration == "year" ? "/ year" : "/ month"
    }

    /// Shown when the figure is the plan's listed price rather than a period the server said is billed.
    private var priceNote: String? {
        guard billedPrice == nil, (subscription?.plan?.price ?? 0) > 0 else { return nil }
        if subscription?.managed == true { return "Listed plan price. This plan was granted to the workspace, so it may not be what is charged." }
        return "Listed plan price. The billing period wasn't returned, so this may not match the bill."
    }

    /// What paying yearly saves against twelve months, worked out from the two prices the server sent.
    private var priceSavings: String? {
        guard billedInterval == .year, billedPrice != nil, let plan = subscription?.plan,
              let monthly = plan.price, monthly > 0, let yearly = plan.priceYearly, yearly > 0 else { return nil }
        let percent = Int(((1 - yearly / (monthly * 12)) * 100).rounded(.down))
        return percent > 0 ? "Save \(percent)%" : nil
    }

    private var facts: [(caption: String, value: String)] {
        let date: (Date) -> String = { $0.formatted(.dateTime.month(.abbreviated).day()) }
        var first: (String, String)
        if reseller == nil, isTrialing, let ends = trial?.trialEndsAt ?? subscription?.trialEnd ?? subscription?.freeTrialEndsAt {
            first = ("Trial ends", date(ends))
        } else if reseller == nil, let end = subscription?.currentPeriodEnd {
            first = (subscription?.cancelAtPeriodEnd == true ? "Active until" : "Renews", date(end))
        } else {
            first = ("Mailboxes", usage == nil ? "–" : usage?.mailboxes?.allowance.map { "Up to \($0)" } ?? "No cap")
        }
        let sends: String = if let limit = usage?.limits?.dailyCampaignLimit {
            limit.formatted()
        } else {
            usage == nil ? "–" : "Unlimited"
        }
        let allowanceUSD = subscription?.plan?.monthlyAllowanceUSD ?? credits?.monthlyAllowanceUSD
        let aiCredits: String = if credits?.unlimited == true {
            "Unlimited"
        } else if let allowanceUSD, allowanceUSD > 0 {
            "\(Self.dollars(allowanceUSD)) a month"
        } else if !inDollars, let monthly = subscription?.plan?.monthlyCredits, monthly > 0 {
            "\(WFormat.compact(monthly)) a month"
        } else if credits == nil || subscription?.plan == nil {
            "–"
        } else {
            "Pay as you go"
        }
        return [first, ("Daily sends", sends), (inDollars || allowanceUSD != nil ? "AI included" : "AI credits", aiCredits)]
    }

    // MARK: Load

    private func reset() {
        generation += 1
        subscription = nil
        trial = nil
        usage = nil
        credits = nil
        creditUsage = nil
        usageDays = nil
        usageGeneration += 1
        balance = nil
        pool = nil
        discounts = []
        missing = []
        stale = false
        errorMessage = nil
        refused = nil
        loaded = false
    }

    /// One optional read: its value, or whether its failure is worth naming.
    private enum Part<T: Sendable>: Sendable {
        case value(T)
        /// Refused (403/404, an instance without the feature) or superseded: the part stays hidden.
        case absent
        case failed

        /// `absentOn`: statuses that say the part is refused or not offered (the Premium pool answers 409 when it is off).
        init(absentOn: Set<Int> = [403, 404, 501], _ read: () async throws -> T) async {
            do { self = .value(try await read()) } catch { self = Self.classify(error, absentOn: absentOn) }
        }

        static func classify(_ error: Error, absentOn: Set<Int>) -> Self {
            if error is RequestScopeError || error is CancellationError { return .absent }
            if case let .server(status, _)? = error as? APIError, absentOn.contains(status) { return .absent }
            return .failed
        }

        var value: T? { if case let .value(v) = self { v } else { nil } }
        var failed: Bool { if case .failed = self { true } else { false } }
    }

    /// Scope-bound reads; the newest load wins, refused parts stay hidden and failed parts are named.
    private func load() async {
        let key = currentKey
        guard key.allowed, let userID = key.userID, let org = key.org else { return }
        switch key.context.kind {
        case .partner: return await loadPartner(key, owner: WorkspaceOwner(userID: userID, orgID: org))
        case .balance: return await loadBalance(key, owner: WorkspaceOwner(userID: userID, orgID: org))
        default: break
        }
        generation += 1
        let request = generation
        let api = env.api
        let owner = WorkspaceOwner(userID: userID, orgID: org)
        let identity = await api.identity
        // A reseller's balance and discounts are not shown, so they are not read.
        let resold = env.session.partnerManaged != nil
        let days = range.rawValue
        let (plan, parts) = await WorkspaceContext.$owner.withValue(owner) {
            await WorkspaceContext.$identity.withValue(identity) {
                async let sub: SubscriptionInfo = api.get("subscription")
                async let tr = Part<TrialInfo> { try await api.get("subscription/trial") }
                async let lim = Part<OrgUsageSnapshot> { try await api.get("organization/current/limits") }
                async let bal = Part<CreditBalance> { try await api.get("subscription/credits") }
                async let use = Part<CreditUsage> { try await api.get("subscription/credits/usage", query: ["days": String(days)]) }
                async let money = resold ? Part<WorkspaceValue>.absent
                    : Part<WorkspaceValue> { try await api.get("subscription/balance", query: ["include": "burn"]) }
                async let premium = Part<WorkspaceValue>(absentOn: [403, 404, 409, 501]) { try await api.get("subscription/premium-pool") }
                async let codes = resold ? Part<WorkspaceValue>.absent
                    : Part<WorkspaceValue> { try await api.get("subscription/discounts", query: ["limit": "20"]) }
                let parts = await (tr, lim, bal, use, money, premium, codes)
                let plan: Result<SubscriptionInfo, Error>
                do { plan = .success(try await sub) } catch { plan = .failure(error) }
                return (plan, parts)
            }
        }
        // A newer load, a reset, or another member, workspace, server, sign-in or Billing access owns the page now.
        guard request == generation, key == currentKey, identity == (await api.identity) else { return }

        switch plan {
        case .failure(let error):
            if error is RequestScopeError || error is CancellationError { return }
            if case .unauthorized? = error as? APIError { return }
            if case let .server(status, _)? = error as? APIError, status == 403 || status == 404 {
                // A definitive refusal: what an earlier answer showed is no longer this member's to see.
                reset()
                refused = (error as? APIError)?.errorDescription ?? "Billing isn't available to you in this workspace."
                loaded = true
                return
            }
            if subscription == nil {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
            } else {
                stale = true
            }
        case .success(let fresh):
            var gaps: [String] = []
            if parts.0.failed { gaps.append("Trial") }
            if parts.1.failed { gaps.append("Usage") }
            if parts.2.failed || parts.3.failed { gaps.append("AI spend") }
            if parts.4.failed { gaps.append("Balance") }
            if parts.5.failed { gaps.append("Premium pool") }
            if parts.6.failed { gaps.append("Discounts") }
            withAnimation(.snappy) {
                subscription = fresh
                errorMessage = nil
                refused = nil
                stale = false
                missing = gaps
                // A failed part keeps what was last read; a refused one is cleared.
                if !parts.0.failed { trial = parts.0.value }
                if !parts.1.failed { usage = parts.1.value }
                if !parts.2.failed { credits = parts.2.value }
                if !parts.3.failed {
                    usageGeneration += 1
                    creditUsage = parts.3.value
                    usageDays = parts.3.value == nil ? nil : days
                }
                if !parts.4.failed { balance = parts.4.value?.record }
                if !parts.5.failed { pool = parts.5.value?.record }
                if !parts.6.failed { discounts = parts.6.value?.record.rows("data") ?? [] }
            }
        }
        loaded = true
    }
}

extension BillingView {
    /// Reads AI usage for the picked window; a failure keeps the last one marked, a refusal clears it.
    fileprivate func loadUsage() async {
        let key = currentKey
        guard key.context.showsBalance, loadedFor == key, let userID = key.userID, let org = key.org else { return }
        usageGeneration += 1
        let request = usageGeneration
        let days = range.rawValue
        let api = env.api
        let identity = await api.identity
        let part = await WorkspaceContext.$owner.withValue(WorkspaceOwner(userID: userID, orgID: org)) {
            await WorkspaceContext.$identity.withValue(identity) {
                await Part<CreditUsage> { try await api.get("subscription/credits/usage", query: ["days": String(days)]) }
            }
        }
        guard request == usageGeneration, key == currentKey, days == range.rawValue, identity == (await api.identity) else { return }
        if part.failed {
            if !missing.contains("AI spend") { missing.append("AI spend") }
            return
        }
        missing.removeAll { $0 == "AI spend" }
        withAnimation(.snappy) {
            creditUsage = part.value
            usageDays = part.value == nil ? nil : days
        }
    }

    /// The read-only Balance tab; `subscription/credits` decides access, and older servers may omit the balance.
    fileprivate func loadBalance(_ key: BillingReadKey, owner: WorkspaceOwner) async {
        generation += 1
        let request = generation
        let api = env.api
        let identity = await api.identity
        let days = range.rawValue
        let (bal, use, money) = await WorkspaceContext.$owner.withValue(owner) {
            await WorkspaceContext.$identity.withValue(identity) {
                async let bal: Result<CreditBalance, Error> = Self.result { try await api.get("subscription/credits") }
                async let use = Part<CreditUsage> { try await api.get("subscription/credits/usage", query: ["days": String(days)]) }
                async let money = Part<WorkspaceValue> { try await api.get("subscription/balance", query: ["include": "burn"]) }
                return await (bal, use, money)
            }
        }
        guard request == generation, key == currentKey, identity == (await api.identity) else { return }
        switch bal {
        case .failure(let error):
            if error is RequestScopeError || error is CancellationError { return }
            if case .unauthorized? = error as? APIError { return }
            if case let .server(status, _)? = error as? APIError, status == 403 || status == 404 {
                reset()
                refused = (error as? APIError)?.errorDescription ?? "Billing isn't available to you in this workspace."
                loaded = true
                return
            }
            if credits == nil, balance == nil, money.value == nil {
                errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
            } else {
                stale = true
            }
            // What did arrive still lands, named honestly.
            if let value = money.value { balance = value.record }
        case .success(let fresh):
            var gaps: [String] = []
            if use.failed { gaps.append("AI spend") }
            if money.failed { gaps.append("Balance") }
            withAnimation(.snappy) {
                credits = fresh
                errorMessage = nil
                refused = nil
                stale = false
                missing = gaps
                if !use.failed {
                    usageGeneration += 1
                    creditUsage = use.value
                    usageDays = use.value == nil ? nil : days
                }
                if !money.failed { balance = money.value?.record }
            }
        }
        loaded = true
    }

    /// A reseller bills this workspace, so only its limits are read; no balance, card, invoice, discount or renewal.
    fileprivate func loadPartner(_ key: BillingReadKey, owner: WorkspaceOwner) async {
        generation += 1
        let request = generation
        let api = env.api
        let identity = await api.identity
        let lim = await WorkspaceContext.$owner.withValue(owner) {
            await WorkspaceContext.$identity.withValue(identity) {
                await Part<OrgUsageSnapshot> { try await api.get("organization/current/limits") }
            }
        }
        guard request == generation, key == currentKey, identity == (await api.identity) else { return }
        missing = lim.failed ? ["Usage"] : []
        if !lim.failed {
            withAnimation(.snappy) { usage = lim.value }
        }
        loaded = true
    }

    nonisolated private static func result<T: Sendable>(_ read: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await read()) } catch { return .failure(error) }
    }
}

/// Whose billing a read belongs to: the member, the workspace, the server and which billing view is open to them.
struct BillingReadKey: Equatable, Hashable {
    var userID: String?
    var org: String?
    var origin: String
    /// The billing view the member gets here; any change resets every page opened under the old one.
    var context: BillingContext
    /// The reseller billing the workspace and its state; a change hides or shows balance and discounts.
    var partner: String?
    /// The agency the workspace is a client of, whose balance the page mentions.
    var agency: String?
    /// The sign-in the reads go out under.
    var signIn: Int

    var allowed: Bool { context.allowed }

    @MainActor init(_ session: SessionStore) {
        userID = session.phase == .ready ? session.user?.id : nil
        org = session.phase == .ready ? session.currentOrgID : nil
        partner = session.partnerManaged.map { "\($0.displayName)|\($0.state)|\($0.deletesAt?.timeIntervalSince1970 ?? 0)" }
        agency = session.phase == .ready ? session.currentAgency?.id : nil
        origin = APIClient.originKey()
        context = BillingContext(session)
        signIn = session.clientPreviewSignIn
    }
}

/// A plan's glyph, colour, tagline (`web/src/lib/plans.ts`) and zero-price wording; private plans match by id.
private struct PlanStyle {
    let symbol: String
    let color: Color
    let tagline: String
    /// What the price reads when the plan itself costs nothing here.
    let unpriced: String

    static let warmupID = "00000000-0000-0000-0000-000000000002"
    static let partnershipID = "00000000-0000-0000-0000-000000000003"
    static let managedID = "00000000-0000-0000-0000-0000000000c1"
    static let agencyIDs: Set<String> = ["00000000-0000-0000-0000-0000000000a1", "00000000-0000-0000-0000-0000000000a2"]

    init(_ name: String?, id: String?, trialing: Bool) {
        let key = (name ?? "free").lowercased().trimmingCharacters(in: .whitespaces)
        let id = id?.lowercased()
        unpriced = switch id {
        case Self.managedID?: "Via reseller"
        case let id? where Self.agencyIDs.contains(id): "Via agency"
        default: key.hasPrefix("enterprise") ? "Custom" : "Free"
        }
        if trialing || key.contains("trial") {
            symbol = "sparkles"; color = WTheme.accent
            tagline = "A trial is running on this workspace."
        } else if id == Self.managedID {
            symbol = "person.2.badge.gearshape.fill"; color = SettingsPalette.agency
            tagline = "A plan set and billed by the reseller that manages this workspace."
        } else if let id, Self.agencyIDs.contains(id) {
            symbol = "building.2.crop.circle.fill"; color = SettingsPalette.agency
            tagline = "Billed through the agency that manages this workspace."
        } else if id == Self.partnershipID || key == "partnership" {
            symbol = "flame.fill"; color = Tone.orange.color
            tagline = "The Regular warmup pool and no mailbox cap, offered by Warmbly to partners."
        } else if id == Self.warmupID || key == "warmup" || key == "warmup pool" || key == "self-hosted pool" {
            symbol = "flame.fill"; color = Tone.orange.color
            tagline = "Better deliverability for every mailbox: the Regular warmup pool, reputation protection and no mailbox cap."
        } else if key.hasPrefix("starter") {
            symbol = "paperplane.fill"; color = WTheme.positive
            tagline = "Great for small businesses with a small budget."
        } else if key.hasPrefix("grow") {
            symbol = "chart.line.uptrend.xyaxis"; color = Tone.orange.color
            tagline = "Ideal for growing businesses scaling their outreach."
        } else if key.hasPrefix("business") {
            symbol = "building.2.fill"; color = WTheme.accent
            tagline = "For established teams that need higher limits and advanced features."
        } else if key.hasPrefix("enterprise") {
            symbol = "crown.fill"; color = WTheme.ink
            tagline = "Large orgs with custom volume and dedicated support."
        } else if key == "free" {
            symbol = "leaf.fill"; color = WTheme.paused
            tagline = "Look around the dashboard. Mailboxes and warmup start with a plan."
        } else {
            symbol = "square.stack.3d.up.fill"; color = WTheme.accent
            tagline = "The plan this workspace is on."
        }
    }
}

/// A billing period the server's data names.
private enum BillingInterval {
    case month
    case year
}
