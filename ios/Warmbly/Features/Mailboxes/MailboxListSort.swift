import Foundation
import SwiftUI

/// The list's sortable columns, as the web mailbox table orders them.
enum MailboxSortKey: String, CaseIterable, Identifiable, Hashable {
    case mailbox, status, sent, warmup, inbox, health

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mailbox: "Mailbox"
        case .status: "Status"
        case .sent: "Sent today"
        case .warmup: "Warmup"
        case .inbox: "Inbox"
        case .health: "Health"
        }
    }

    var symbol: String {
        switch self {
        case .mailbox: "textformat"
        case .status: "circle.grid.2x1"
        case .sent: "paperplane"
        case .warmup: "flame"
        case .inbox: "tray"
        case .health: "heart"
        }
    }

    /// Text starts A to Z; counts, rates and status start with the most.
    var ascendingFirst: Bool { self == .mailbox }

    /// The two directions, first one first.
    var directions: (first: String, second: String) {
        switch self {
        case .mailbox: ("A to Z", "Z to A")
        case .status: ("Busiest first", "Problems first")
        case .sent, .warmup: ("Most first", "Fewest first")
        case .inbox, .health: ("Highest first", "Lowest first")
        }
    }

    /// What the row metric is called in a note.
    var noun: String {
        switch self {
        case .mailbox: "address"
        case .status: "status"
        case .sent: "campaign count for today"
        case .warmup: "warmup count for today"
        case .inbox: "inbox rate"
        case .health: "health score"
        }
    }

    /// Counts, rates and health come from analytics; warmup also from the Cloud read Manage mailboxes allows.
    func allowed(_ access: MailboxListAccess) -> Bool {
        switch self {
        case .mailbox, .status: true
        case .sent, .inbox, .health: access.analytics
        case .warmup: access.analytics || access.manage
        }
    }
}

/// The chosen column and direction; nil on the screen means the list's own order.
struct MailboxSort: Equatable {
    var key: MailboxSortKey
    /// Flipped from the column's first direction.
    var reverse: Bool

    var ascending: Bool { key.ascendingFirst != reverse }
    var directionTitle: String { reverse ? key.directions.second : key.directions.first }
    var summary: String { "\(key.title), \(directionTitle.lowercased())" }
}

/// One row's place under a sort.
enum MailboxSortValue: Equatable {
    case text(String)
    case number(Double, label: String)
    /// Known to have no number (not warming, too few deliveries); sorts after every number.
    case none(String)
    /// Not read, failed, stale or unconfirmed; always last and counted in the list's note.
    case missing

    var isMissing: Bool { self == .missing }

    /// What the row shows beside the address; nil for the address itself.
    var label: String? {
        switch self {
        case .text: nil
        case .number(_, let label): label
        case .none(let label): label
        case .missing: "–"
        }
    }

    fileprivate var rank: Int {
        switch self {
        case .text, .number: 0
        case .none: 1
        case .missing: 2
        }
    }

    /// Strict order between two known values in the chosen direction; equal values keep the list's order.
    fileprivate func before(_ other: MailboxSortValue, ascending: Bool) -> Bool? {
        if rank != other.rank { return rank < other.rank }
        switch (self, other) {
        case (.text(let a), .text(let b)):
            let order = a.localizedStandardCompare(b)
            return order == .orderedSame ? nil : (order == .orderedAscending) == ascending
        case (.number(let a, _), .number(let b, _)):
            return a == b ? nil : (a < b) == ascending
        default:
            return nil
        }
    }
}

enum MailboxListOrder {
    /// Sorts a copy; the stored rows and their cursor keep the server's order.
    static func sorted(_ rows: [EmailAccount], by sort: MailboxSort, value: (EmailAccount) -> MailboxSortValue) -> [EmailAccount] {
        let keyed = rows.enumerated().map { (index: $0.offset, row: $0.element, value: value($0.element)) }
        return keyed.sorted { a, b in
            a.value.before(b.value, ascending: sort.ascending) ?? (a.index < b.index)
        }.map { $0.row }
    }
}

extension MailboxesStore {
    /// A row's sort value from current reads only; stale health or unreported Cloud numbers read as missing, never zero.
    func sortValue(_ account: EmailAccount, _ key: MailboxSortKey, today: String) -> MailboxSortValue {
        let status = currentStatus(account.id)
        switch key {
        case .mailbox:
            return .text(account.email.lowercased())
        case .status:
            if account.status != nil && account.status != "active" { return .number(-1, label: account.status == "revoked" ? "Reconnect" : "Off") }
            guard let status else { return .missing }
            if !(status.errors ?? []).isEmpty { return .number(-1, label: "Problem") }
            let warming: Bool
            switch warmup(account) {
            case .local(let state): warming = state == .active
            case .cloud(let activity): warming = activity == .active
            case .checking, .unknown: return .missing
            }
            let sending = status.inCampaign == true
            let label = sending && warming ? "Sending, warming" : sending ? "Sending" : warming ? "Warming" : "Idle"
            return .number(Double((sending ? 2 : 0) + (warming ? 1 : 0)), label: label)
        case .sent:
            guard let usage = status?.dailyUsage, usage.isToday, let sent = usage.campaignSent else { return .missing }
            return .number(Double(sent), label: usage.campaignLimit.map { "\(sent)/\($0)" } ?? "\(sent)")
        case .warmup:
            switch warmup(account) {
            case .cloud:
                guard case .cloud(let row)? = cloudRead.map({ MailboxCloudLink.ownership($0, id: account.id) }) else { return .missing }
                let facts = MailboxWarmupFacts(cloud: row)
                guard let today = facts.today, let sent = facts.sentToday else { return .missing }
                return .number(Double(sent), label: "Cloud \(today)")
            case .local(let state):
                guard state == .active, account.status == nil || account.status == "active" else { return .none("Not warming") }
                guard let status else { return .missing }
                let usage = status.dailyUsage?.isToday == true ? status.dailyUsage : nil
                let facts = MailboxWarmupFacts(local: status.warmupStatus, usage: usage, ceiling: account.warmupMax)
                guard let today = facts.today, let sent = facts.sentToday else { return .missing }
                return .number(Double(sent), label: today)
            case .checking, .unknown:
                return .missing
            }
        case .inbox:
            guard let status else { return .missing }
            guard let rate = status.warmupPlacement, (rate.delivered ?? 0) > 0, rate.band != "none" else { return .none("No deliveries") }
            guard let percent = rate.percent else {
                return .none("\(rate.delivered ?? 0)/\(rate.minSample ?? 20)")
            }
            return .number(percent, label: "\(Int(percent.rounded(.down)))%")
        case .health:
            guard let score = status?.health?.score else { return .missing }
            return .number(Double(score), label: "\(score)")
        }
    }

    /// Rows in the chosen order; equal rows keep the list's own order.
    func ordered(_ rows: [EmailAccount], by sort: MailboxSort?) -> [EmailAccount] {
        guard let sort else { return rows }
        let today = MailboxDailyUsage.utcToday()
        return MailboxListOrder.sorted(rows, by: sort) { sortValue($0, sort.key, today: today) }
    }

    /// Rows with no current value for the column, which sit at the end.
    func missingCount(_ rows: [EmailAccount], for key: MailboxSortKey) -> Int {
        let today = MailboxDailyUsage.utcToday()
        return rows.filter { sortValue($0, key, today: today).isMissing }.count
    }
}

/// The small trailing number a row shows for the active sort.
struct MailboxSortMetricView: View {
    let key: MailboxSortKey
    let value: MailboxSortValue

    var body: some View {
        if let label = value.label {
            VStack(alignment: .trailing, spacing: 1) {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(value.isMissing ? WTheme.inkTertiary : WTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(caption)
                    .font(WFont.meta(9.5, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 92, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(key.title)
            .accessibilityValue(spoken)
        }
    }

    private var caption: String {
        switch (key, value) {
        case (.inbox, .none(let text)) where text.contains("/"): "Collecting"
        case (.inbox, _): "Inbox 7d"
        case (.sent, _): "Sent today"
        case (.warmup, _): "Warmup today"
        default: key.title
        }
    }

    private var spoken: String {
        switch value {
        case .missing: "Not available"
        case .none(let text) where key == .inbox && text.contains("/"): "Collecting, \(text.replacingOccurrences(of: "/", with: " of ")) deliveries needed"
        default: value.label ?? ""
        }
    }
}
