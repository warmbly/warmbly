import SwiftUI

// Read-only balance-tab parts: AI spend, balance and draws, automatic reload and Premium pool; nothing buys or changes.

// MARK: - Shared pieces

/// The windows the dashboard offers for the AI usage graph (`GET subscription/credits/usage?days=`).
enum BillingUsageRange: Int, CaseIterable, Identifiable, Sendable {
    case week = 7
    case month = 30
    case quarter = 90

    var id: Int { rawValue }
    var label: String { "\(rawValue) days" }
}

/// A row whose detail may run to several lines, for facts too long for `SettingsRow`'s two-line subtitle.
struct BillingFactRow: View {
    let icon: String
    let color: Color
    let title: String
    var value: String?
    var valueColor: Color = WTheme.ink
    var detail: String?
    var detailColor: Color = WTheme.inkSecondary

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIcon(symbol: icon, color: color)
            VStack(alignment: .leading, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        titleText
                        Spacer(minLength: 8)
                        valueText
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        titleText
                        valueText
                    }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(detailColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 16))
            .foregroundStyle(WTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var valueText: some View {
        if let value {
            Text(value)
                .font(.system(size: 15, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
    }
}

enum BillingReadFormat {
    /// "Mar 4", with the year when it is not this year.
    static func day(_ date: Date) -> String {
        Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// "Mar 4, 3:20 PM", or "today at 3:20 PM".
    static func moment(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? "today at \(date.formatted(date: .omitted, time: .shortened))"
            : "\(day(date)) at \(date.formatted(date: .omitted, time: .shortened))"
    }

    /// The dashboard's runway: nil per-day means nothing draws on the balance.
    static func runway(balance: Double, perDay: Double) -> String {
        guard perDay > 0 else { return "Nothing is drawing on it yet" }
        let days = max(0, Int((balance / perDay).rounded(.down)))
        if days == 0 { return "Runs out today at this rate" }
        if days > 365 { return "Lasts over a year at this rate" }
        return "Lasts about \(days) \(days == 1 ? "day" : "days") at this rate"
    }

    static func ordinal(_ n: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .ordinal
        return formatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    static func tokens(_ n: Int64) -> String {
        n.formatted(.number.notation(.compactName))
    }
}

// MARK: - AI spend

/// Balance and AI spend per UTC day, ISO week and month against limits, with the window series and breakdowns.
struct BillingAISpendCard: View {
    let credits: CreditBalance?
    let usage: CreditUsage?
    /// The window `usage` was read for; differs from `range` while a new window loads.
    let usageDays: Int?
    @Binding var range: BillingUsageRange
    /// `subscription/balance`, for included usage spent this month.
    let balance: WorkspaceDocument?
    let shown: Bool

    @State private var allFeatures = false
    @State private var allModels = false

    private static let collapsedRows = 6

    /// Dollars from a backend with the balance, credits from one before it.
    private var inDollars: Bool {
        credits?.balanceUSD != nil || usage?.spentMonthUSD != nil
    }

    private var unlimited: Bool { credits?.unlimited == true }

    private func money(_ value: Double) -> String {
        inDollars ? WFormat.usd(value) : "\(Int(value.rounded()).formatted()) credits"
    }

    /// A figure the server sent, in the unit the page shows; nil when it sent neither.
    private func figure(_ usd: Double?, _ legacy: Int?) -> Double? {
        inDollars ? usd : legacy.map(Double.init)
    }

    private func amount(_ bucket: CreditUsage.Bucket) -> Double {
        figure(bucket.amountUSD, bucket.credits) ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            EyebrowLabel(inDollars || credits == nil ? "AI spend" : "AI credits")
                .padding(.leading, 16)
            VStack(alignment: .leading, spacing: 0) {
                header
                if !unlimited {
                    included
                    windows
                        .padding(.top, 14)
                }
                rangePicker
                    .padding(.top, 16)
                chart
                    .padding(.top, 12)
            }
            .padding(16)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .surfaceCard(in: RoundedRectangle(cornerRadius: 20, style: .continuous))

            breakdown("By feature", rows: usage?.byReason, expanded: $allFeatures, label: BillingReason.label)
            if usage?.byModel != nil {
                breakdown("By model", rows: usage?.byModel, expanded: $allModels) { $0.isEmpty ? "No AI model" : $0 }
            }
            if let footer {
                Text(footer)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
            }
        }
        .reveal(shown, 2)
    }

    // Balance

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Balance")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
            Text(balanceText)
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
                .accessibilityLabel(balanceText == "–" ? "Balance not reported" : balanceText)
        }
        .accessibilityElement(children: .combine)
    }

    private var balanceText: String {
        if unlimited { return "Not metered" }
        guard let credits, let value = figure(credits.balanceUSD, credits.balance) else { return "–" }
        return money(value)
    }

    /// Included usage spent against the allowance, and AI paid from added money, this month.
    @ViewBuilder private var included: some View {
        let used = BillingView.number(balance, "monthly_used_usd")
        let allowance = BillingView.number(balance, "monthly_allowance_usd") ?? credits?.monthlyAllowanceUSD
        let fromBalance = usage?.aiFromBalanceMonthUSD
        if inDollars, (used != nil && (allowance ?? 0) > 0) || fromBalance != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let used, let allowance, allowance > 0 {
                    Text("Included AI: \(WFormat.usd(used)) of \(WFormat.usd(allowance)) used")
                }
                if let fromBalance {
                    Text("From the balance: \(WFormat.usd(fromBalance)) this month")
                }
            }
            .font(.system(size: 13.5))
            .monospacedDigit()
            .foregroundStyle(WTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
        }
    }

    // Windows

    private struct Window {
        let label: String
        let spent: Double?
        let limit: Double?
    }

    private var windowRows: [Window] {
        [
            Window(label: "Today", spent: figure(usage?.spentTodayUSD, usage?.spentToday), limit: inDollars ? usage?.limitDailyUSD : nil),
            Window(label: "This week", spent: figure(usage?.spentWeekUSD, usage?.spentWeek), limit: inDollars ? usage?.limitWeeklyUSD : nil),
            Window(label: "This month", spent: figure(usage?.spentMonthUSD, usage?.spentMonth), limit: inDollars ? usage?.limitMonthlyUSD : nil),
        ]
    }

    private var windows: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(windowRows, id: \.label) { windowCell($0) }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(windowRows, id: \.label) { windowCell($0) }
            }
        }
    }

    private func windowCell(_ window: Window) -> some View {
        let fraction: Double? = if let spent = window.spent, let limit = window.limit, limit > 0 { min(1, spent / limit) } else { nil }
        let tint = (fraction ?? 0) >= 0.9 ? WTheme.negative : (fraction ?? 0) >= 0.7 ? WTheme.warning : SettingsPalette.analytics
        return VStack(alignment: .leading, spacing: 3) {
            Text(window.label)
                .font(.system(size: 12))
                .foregroundStyle(WTheme.inkSecondary)
            Text(window.spent.map(money) ?? "–")
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(WTheme.ink)
            if let limit = window.limit, limit > 0 {
                Text("of \(WFormat.usd(limit)) limit")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
            if let fraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(WTheme.fill)
                        Capsule().fill(tint).frame(width: max(4, proxy.size.width * fraction))
                    }
                }
                .frame(height: 4)
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.fill.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // Chart

    private var rangePicker: some View {
        Picker("Window", selection: $range) {
            ForEach(BillingUsageRange.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private var days: [(date: Date, amount: Double)] {
        let count = usageDays ?? range.rawValue
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.timeZone = calendar.timeZone
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        var byDay: [Date: Double] = [:]
        for point in usage?.series ?? [] {
            if let date = parser.date(from: point.date) {
                byDay[calendar.startOfDay(for: date), default: 0] += figure(point.amountUSD, point.credits) ?? 0
            }
        }
        let today = calendar.startOfDay(for: .now)
        return (0..<count).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today).map { ($0, byDay[$0] ?? 0) }
        }
    }

    @ViewBuilder private var chart: some View {
        let loading = usageDays != nil && usageDays != range.rawValue
        if usage == nil {
            Text("AI use over time didn't load.")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
        } else {
            let series = days
            let total = series.map(\.amount).reduce(0, +)
            let peak = max(inDollars ? 0.01 : 1, series.map(\.amount).max() ?? 0)
            let spacing: CGFloat = series.count > 30 ? 1 : series.count > 14 ? 2 : 4
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .bottom, spacing: spacing) {
                    ForEach(Array(series.enumerated()), id: \.offset) { index, day in
                        let isToday = index == series.count - 1
                        UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2, style: .continuous)
                            .fill(day.amount > 0 ? (isToday ? SettingsPalette.analytics : SettingsPalette.analytics.opacity(0.55)) : WTheme.fill)
                            .frame(height: shown ? max(3, 64 * CGFloat(day.amount / peak)) : 3)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 64, alignment: .bottom)
                .opacity(loading ? 0.4 : 1)
                .overlay { if loading { ProgressView() } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("AI spend over the last \(series.count) days, \(money(total)) in total")
                HStack {
                    Text(series.first.map { BillingReadFormat.day($0.date) } ?? "")
                    Spacer()
                    Text("Today (UTC)")
                }
                .font(.system(size: 11.5))
                .foregroundStyle(WTheme.inkTertiary)
                Text(total > 0 ? "\(money(total)) over the last \(series.count) days" : "No AI use in the last \(series.count) days.")
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    // Breakdowns

    @ViewBuilder
    private func breakdown(_ title: String, rows: [CreditUsage.Bucket]?, expanded: Binding<Bool>, label: @escaping (String) -> String) -> some View {
        let sorted = (rows ?? []).filter { amount($0) > 0 || ($0.count ?? 0) > 0 }.sorted { amount($0) > amount($1) }
        if usage != nil {
            let visible = expanded.wrappedValue ? sorted : Array(sorted.prefix(Self.collapsedRows))
            let total = sorted.map { amount($0) }.reduce(0, +)
            VStack(alignment: .leading, spacing: 8) {
                EyebrowLabel(title)
                    .padding(.leading, 16)
                    .padding(.top, 6)
                MoreCard(dividerLeading: 16) {
                    if sorted.isEmpty {
                        Text("No AI use in this window yet.")
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, bucket in
                        bucketRow(bucket, label: label(bucket.key), share: total > 0 ? amount(bucket) / total : 0)
                    }
                    if sorted.count > Self.collapsedRows {
                        Button {
                            withAnimation(.snappy) { expanded.wrappedValue.toggle() }
                        } label: {
                            Text(expanded.wrappedValue ? "Show fewer" : "Show all \(sorted.count)")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(WTheme.accent)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(MoreRowPressStyle())
                    }
                }
            }
        }
    }

    private func bucketRow(_ bucket: CreditUsage.Bucket, label: String, share: Double) -> some View {
        var facts: [String] = []
        if let tokens = bucket.tokens, tokens > 0 { facts.append("\(BillingReadFormat.tokens(tokens)) tokens") }
        if let count = bucket.count, count > 0 { facts.append("\(count.formatted()) \(count == 1 ? "run" : "runs")") }
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    Text(label).foregroundStyle(WTheme.ink)
                    Spacer(minLength: 8)
                    Text(money(amount(bucket))).fontWeight(.medium).monospacedDigit().foregroundStyle(WTheme.ink)
                    Text("\(Int((share * 100).rounded()))%")
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).foregroundStyle(WTheme.ink)
                    Text("\(money(amount(bucket))) · \(Int((share * 100).rounded()))%")
                        .fontWeight(.medium).monospacedDigit().foregroundStyle(WTheme.ink)
                }
            }
            .font(.system(size: 15))
            if !facts.isEmpty {
                Text(facts.joined(separator: " · "))
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(WTheme.fill)
                    Capsule()
                        .fill(SettingsPalette.analytics.opacity(0.7))
                        .frame(width: max(4, proxy.size.width * share))
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private var footer: String? {
        if unlimited {
            return "AI drafting, research and analysis are not metered on this instance."
        }
        var parts: [String] = []
        if let credits {
            if let allowance = figure(credits.monthlyAllowanceUSD, credits.monthlyAllowance), allowance > 0 {
                var line = "\(money(allowance)) of AI included each month"
                if let reset = credits.nextResetAt { line += ", next on \(BillingReadFormat.day(reset))" }
                parts.append(line + ".")
            }
            if let purchased = figure(credits.purchasedUSD, credits.purchasedBalance), purchased > 0 {
                parts.append(inDollars ? "\(money(purchased)) added that never expires." : "\(money(purchased)) bought that never expire.")
            }
        }
        parts.append("Days, weeks (Monday to Sunday) and months are counted in UTC.")
        return parts.joined(separator: " ")
    }
}

// MARK: - Balance

/// Balance, daily draw, card on file and auto reload (`?include=burn`), only for workspaces Warmbly bills directly.
struct BillingBalanceCard: View {
    let balance: WorkspaceDocument
    let shown: Bool

    var body: some View {
        SettingsSection("Balance", footer: footer) {
            if let total = BillingView.number(balance, "balance_usd") {
                SettingsRow(
                    icon: "dollarsign.circle.fill", color: SettingsPalette.billing, title: "Available",
                    subtitle: breakdown, value: WFormat.usd(total), valueColor: WTheme.ink, accessory: .none
                )
            } else {
                SettingsRow(icon: "dollarsign.circle", color: WTheme.paused, title: "Available", value: "Not reported", accessory: .none)
            }
            if let agency = BillingView.number(balance, "agency_usd"), agency > 0 {
                SettingsRow(
                    icon: "building.2.crop.circle.fill", color: SettingsPalette.agency, title: "From your agency",
                    subtitle: "Covers AI here", value: WFormat.usd(agency), accessory: .none
                )
            }
            burnRow
            mailboxBillRow
            paymentMethodRow
            autoReloadRow
            if balance.flag("charge_in_progress") {
                SettingsRow(icon: "hourglass", color: WTheme.warning, title: "A charge is being processed", accessory: .none)
            }
        }
        .reveal(shown, 3)
    }

    private var breakdown: String? {
        var parts: [String] = []
        if let monthly = BillingView.number(balance, "monthly_usd"), monthly > 0 { parts.append("\(WFormat.usd(monthly)) included") }
        if let added = BillingView.number(balance, "purchased_usd"), added > 0 { parts.append("\(WFormat.usd(added)) added") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var footer: String? {
        var parts: [String] = []
        if let low = BillingView.number(balance, "low_balance_usd"), low > 0 {
            parts.append("Billing managers are told when the balance falls below \(WFormat.usd(low)).")
        }
        if let reset = BillingView.date(balance, "next_reset_at") {
            parts.append("Included usage renews on \(BillingReadFormat.day(reset)).")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Last month's daily draw and runway; an older server without `burn` shows nothing rather than "nothing draws".
    @ViewBuilder private var burnRow: some View {
        let burn = balance.object("burn")
        if !burn.isEmpty, let perDay = BillingView.number(burn, "per_day_usd") {
            let parts: [String] = [
                ("mailboxes", BillingView.number(burn, "mailboxes_per_day_usd")),
                ("renewals", BillingView.number(burn, "renewals_per_day_usd")),
                ("AI", BillingView.number(burn, "ai_per_day_usd")),
            ].compactMap { (name: String, value: Double?) -> String? in
                guard let value, value > 0 else { return nil }
                return "\(name) \(WFormat.usd(value))"
            }
            let runway = BillingView.number(balance, "balance_usd").map { BillingReadFormat.runway(balance: $0, perDay: perDay) }
            BillingFactRow(
                icon: "flame.fill", color: Tone.orange.color,
                title: runway ?? "Daily draw",
                value: perDay > 0 ? "\(WFormat.usd(perDay)) a day" : nil,
                detail: parts.isEmpty ? nil : "An average day of \(ListFormatter.localizedString(byJoining: parts))."
            )
        }
    }

    /// What the mailboxes cost each month and the day it is paid from the balance.
    @ViewBuilder private var mailboxBillRow: some View {
        let burn = balance.object("burn")
        let monthly = BillingView.number(burn, "mailboxes_monthly_usd") ?? 0
        let due = BillingView.number(burn, "renewals_due_usd") ?? 0
        if monthly > 0 || due > 0 {
            BillingFactRow(
                icon: "envelope.fill", color: SettingsPalette.mailboxes, title: "Mailboxes",
                value: monthly > 0 ? "\(WFormat.usd(monthly)) a month" : nil,
                detail: Self.mailboxBillDetail(day: burn.int("billing_day"), due: due)
            )
        }
    }

    private static func mailboxBillDetail(day: Int, due: Double) -> String? {
        var details: [String] = []
        if day > 0 { details.append("Paid from the balance on the \(BillingReadFormat.ordinal(day)) of each month.") }
        if due > 0 { details.append("\(WFormat.usd(due)) of renewals coming up.") }
        return details.isEmpty ? nil : details.joined(separator: " ")
    }

    /// The saved card when the server reported one; a missing key (an instance without card payments) shows nothing.
    @ViewBuilder private var paymentMethodRow: some View {
        if balance["payment_method"] != nil {
            let card = balance.object("payment_method")
            if !card.isEmpty {
                let month = card.int("exp_month"), year = card.int("exp_year")
                let expiry = month > 0 && year > 0 ? String(format: "Expires %02d/%02d", month, year % 100) : nil
                SettingsRow(
                    icon: "creditcard.fill", color: SettingsPalette.security, title: BillingView.cardLabel(card),
                    subtitle: expiry, value: "On file", accessory: .none
                )
            } else {
                SettingsRow(icon: "creditcard", color: WTheme.paused, title: "Card on file", value: "None", accessory: .none)
            }
        }
    }

    @ViewBuilder private var autoReloadRow: some View {
        let reload = balance.object("auto_reload")
        if !reload.isEmpty {
            let on = reload.flag("enabled")
            let failure = reload.text("failure_code")
            BillingFactRow(
                icon: "arrow.clockwise.circle.fill", color: SettingsPalette.billing,
                title: "Automatic reload",
                value: on ? "On" : (failure.isEmpty ? "Off" : "Stopped"),
                valueColor: on ? WTheme.positive : (failure.isEmpty ? WTheme.inkTertiary : WTheme.negative),
                detail: reloadDetail(reload),
                detailColor: !on && !failure.isEmpty ? WTheme.negative : WTheme.inkSecondary
            )
            if on, let retry = BillingView.date(reload, "retry_at") {
                BillingFactRow(
                    icon: "exclamationmark.triangle.fill", color: WTheme.warning,
                    title: "Reload declined for now",
                    detail: "The bank declined the last reload. It is tried again \(BillingReadFormat.moment(retry)), and automatic reload stays on."
                )
            }
        }
    }

    /// Why automatic reload turned itself off (`models.Reload*` codes), stated without asking anyone to act here.
    static func reloadFailure(_ code: String) -> String {
        switch code {
        case "card_declined": "The card was declined, so nothing was charged."
        case "authentication_required": "The bank asked to confirm the payment, which can't happen automatically."
        case "no_payment_method": "There's no saved card."
        case "payment_failed": "The payment didn't go through."
        case "unavailable": "Adding money isn't available right now."
        default: "A reload failed."
        }
    }

    private func reloadDetail(_ reload: WorkspaceDocument) -> String? {
        let on = reload.flag("enabled")
        var parts: [String] = []
        let failure = reload.text("failure_code")
        if !on, !failure.isEmpty {
            let when = BillingView.date(reload, "failed_at").map { " on \(BillingReadFormat.day($0))" } ?? ""
            parts.append("Stopped\(when). \(Self.reloadFailure(failure))")
        }
        if on {
            // Below the trigger it adds the larger of the minimum and the shortfall; a store-managed trigger follows the mailbox bill.
            if let amount = BillingView.number(reload, "amount_usd"), let threshold = BillingView.number(reload, "threshold_usd") {
                let trigger = reload.flag("store_managed") ? "When added funds fall below" : "When the balance falls below"
                parts.append("\(trigger) \(WFormat.usd(threshold)), adds at least \(WFormat.usd(amount)).")
            }
            if let limit = BillingView.number(reload, "monthly_limit_usd"), limit > 0 {
                let used = BillingView.number(reload, "reloaded_this_month_usd")
                parts.append(used.map { "\(WFormat.usd($0)) of the \(WFormat.usd(limit)) monthly ceiling used." }
                             ?? "At most \(WFormat.usd(limit)) a month.")
            }
        }
        // `last_reload` is null until one completes; an older server leaves the key out, which says nothing.
        if reload["last_reload"] != nil {
            let last = reload.object("last_reload")
            if let amount = BillingView.number(last, "amount_usd") {
                let when = BillingView.date(last, "at").map { " on \(BillingReadFormat.day($0))" } ?? ""
                parts.append("Last reload\(when): \(WFormat.usd(amount)).")
            } else if on {
                parts.append("No reloads yet.")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

// MARK: - Premium pool

/// Premium pool slots held, qualifying and holding mailboxes, the per-workspace cap and last fill time.
struct BillingPremiumPoolCard: View {
    let pool: WorkspaceDocument
    let shown: Bool

    var body: some View {
        let effective = pool.int("effective")
        let size = pool.int("size")
        let included = pool.int("included")
        let cap = pool.int("share_cap")
        SettingsSection("Premium pool", footer: footer(effective: effective)) {
            SettingsRow(
                icon: "flame.fill", color: Tone.orange.color, title: "Slots",
                subtitle: slotsDetail(size: size, included: included),
                value: effective.formatted(), accessory: .none
            )
            if effective > 0 {
                SettingsRow(
                    icon: "checkmark.seal.fill", color: WTheme.positive, title: "Holding a slot",
                    value: "\(pool.int("admitted").formatted()) of \(effective.formatted())", accessory: .none
                )
            }
            SettingsRow(
                icon: "envelope.badge.shield.half.filled", color: SettingsPalette.mailboxes, title: "Mailboxes that qualify",
                value: pool.int("qualifying").formatted(), accessory: .none
            )
            if cap > 0, effective > cap {
                BillingFactRow(
                    icon: "gauge.with.dots.needle.67percent", color: WTheme.warning, title: "Held at most",
                    value: cap.formatted(),
                    detail: "While the Premium pool is its current size, one workspace holds at most \(cap.formatted()) slots. The rest fill as the pool grows."
                )
            }
        }
        .reveal(shown, 4)
    }

    private func slotsDetail(size: Int, included: Int) -> String? {
        var parts: [String] = []
        if included > 0 { parts.append("\(included.formatted()) included with the plan") }
        if size > included {
            parts.append("\(size.formatted()) on the subscription, billed \(pool.flag("yearly") ? "yearly" : "monthly")")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func footer(effective: Int) -> String {
        var text = effective > 0
            ? "Mailboxes that clear the bar fill the slots on their own, checked every 15 minutes."
            : "This workspace holds no Premium pool slots."
        // `swept_at` is the server's last fill; it is absent until one has run since the server started.
        if let swept = BillingView.date(pool, "swept_at") {
            text += " Last filled \(BillingReadFormat.moment(swept))."
        }
        return text
    }
}
