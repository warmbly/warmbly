import Foundation

/// Whole UTC days as the campaign analytics endpoints count them, without a shared formatter.
enum CampaignDay {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    static func today(_ now: Date = .now) -> Date { utc.startOfDay(for: now) }

    static func adding(_ days: Int, to date: Date) -> Date? { utc.date(byAdding: .day, value: days, to: date) }

    /// "yyyy-MM-dd" as that UTC day, or nil for anything else (including a day the calendar doesn't have).
    static func parse<S: StringProtocol>(_ raw: S) -> Date? {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard raw.count == 10, parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { ("0" ... "9").contains($0) } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = utc.date(from: DateComponents(year: year, month: month, day: day))
        else { return nil }
        let back = utc.dateComponents([.year, .month, .day], from: date)
        return back.year == year && back.month == month && back.day == day ? date : nil
    }

    static func string(_ date: Date) -> String {
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// The remembered choices. A custom range is never remembered, like the web.
enum CampaignPeriodPreset: String, CaseIterable, Identifiable, Sendable {
    case week = "7d"
    case fortnight = "14d"
    case month = "30d"
    case quarter = "90d"
    case all

    var id: String { rawValue }

    var days: Int? {
        switch self {
        case .week: 7
        case .fortnight: 14
        case .month: 30
        case .quarter: 90
        case .all: nil
        }
    }

    var label: String { days.map { "Last \($0) days" } ?? "All time" }
    var short: String { days.map { "\($0)d" } ?? "All time" }

    private static let storageKey = "campaign.period"
    /// What the trend picker stored before periods existed: 7, 14, 30 or 90.
    private static let legacyKey = "campaign.trend.range"

    /// The last preset chosen on this device, a valid older choice, or all time.
    static func stored(_ defaults: UserDefaults = .standard) -> CampaignPeriodPreset {
        if let raw = defaults.string(forKey: storageKey), let preset = CampaignPeriodPreset(rawValue: raw) { return preset }
        if defaults.object(forKey: legacyKey) != nil,
           let preset = allCases.first(where: { $0.days != nil && $0.days == defaults.integer(forKey: legacyKey) }) {
            return preset
        }
        return .all
    }

    static func remember(_ preset: CampaignPeriodPreset, _ defaults: UserDefaults = .standard) {
        defaults.set(preset.rawValue, forKey: storageKey)
    }
}

/// The one period every campaign figure on the page is read for.
enum CampaignPeriod: Equatable, Sendable {
    case preset(CampaignPeriodPreset)
    case custom(CampaignTrendWindow)

    var isAllTime: Bool { self == .preset(.all) }

    var name: String {
        switch self {
        case let .preset(preset): preset.label
        case .custom: "Custom range"
        }
    }

    /// Stable text naming the period, for request signatures, share bindings and file names.
    var id: String {
        switch self {
        case let .preset(preset): preset.rawValue
        case let .custom(window): "custom-\(CampaignDay.string(window.from))-\(CampaignDay.string(window.to))"
        }
    }

    /// The days to ask for, ending on `today` for a preset; nil is all time, which sends none.
    func window(today: Date) -> CampaignTrendWindow? {
        switch self {
        case let .custom(window): return window
        case let .preset(preset):
            guard let days = preset.days, let from = CampaignDay.adding(-(days - 1), to: today) else { return nil }
            return CampaignTrendWindow(from: from, to: today)
        }
    }
}

/// The summary read for one period, with the days the server confirmed it covers.
struct CampaignPeriodReport: Sendable {
    let period: CampaignPeriod
    /// The window asked for; nil for all time.
    let asked: CampaignTrendWindow?
    /// `asked`, or all time as the server resolved it; nil only when an older server gave no usable range.
    let covered: CampaignTrendWindow?
    let analytics: CampaignAnalytics
    let readAt: Date
}

/// One UTC day's counts, never negative. A day the server left out was quiet (0); a field missing from a row it did send is nil.
struct CampaignDayPoint: Identifiable, Equatable, Sendable {
    let date: Date
    var sent: Int?
    var opens: Int?
    var clicks: Int?
    var replies: Int?
    var positive: Int?

    var id: Date { date }
}

extension Sequence where Element == Int {
    /// The sum, or nil when it would overflow; a daily total never traps.
    var checkedSum: Int? {
        var total = 0
        for value in self {
            let (next, overflow) = total.addingReportingOverflow(value)
            if overflow { return nil }
            total = next
        }
        return total
    }
}

/// The daily rows for exactly one window, every day present.
struct CampaignDailySeries: Sendable {
    let period: CampaignPeriod
    let window: CampaignTrendWindow
    let days: [CampaignDayPoint]
    let readAt: Date

    /// The most days the chart draws, which bounds an all-time window too.
    static let maxDays = 1100

    /// Every day of `window`, or why the answer can't be trusted (missing, malformed, out-of-window, repeated or negative); empty is a quiet window.
    static func points(_ page: CampaignDailyPage, window: CampaignTrendWindow) -> Result<[CampaignDayPoint], CampaignDailyProblem> {
        guard let rows = page.data else { return .failure(.missing) }
        var byDay: [Date: CampaignDailyStat] = [:]
        for row in rows {
            guard let raw = row.date, let day = CampaignDay.parse(raw) else { return .failure(.badDate) }
            guard day >= window.from, day <= window.to else { return .failure(.outside) }
            guard byDay[day] == nil else { return .failure(.duplicate) }
            let counts = [row.sent, row.opens, row.clicks, row.replies, row.positiveReplies]
            guard !counts.contains(where: { ($0 ?? 0) < 0 }) else { return .failure(.badCount) }
            byDay[day] = row
        }
        let count = window.dayCount
        guard count > 0, count <= maxDays else { return .failure(.outside) }
        var points: [CampaignDayPoint] = []
        points.reserveCapacity(count)
        for offset in 0 ..< count {
            guard let date = CampaignDay.adding(offset, to: window.from) else { return .failure(.badDate) }
            if let row = byDay[date] {
                points.append(CampaignDayPoint(date: date, sent: row.sent, opens: row.opens, clicks: row.clicks,
                                               replies: row.replies, positive: row.positiveReplies))
            } else {
                points.append(CampaignDayPoint(date: date, sent: 0, opens: 0, clicks: 0, replies: 0, positive: 0))
            }
        }
        return .success(points)
    }
}

enum CampaignDailyProblem: Error {
    case missing, badDate, outside, duplicate, badCount

    var message: String {
        switch self {
        case .missing: "The daily numbers weren't in the answer."
        case .badDate: "A day in the answer wasn't a date."
        case .outside: "The daily numbers fall outside the days asked for."
        case .duplicate: "The answer listed the same day twice."
        case .badCount: "A day in the answer had a count below zero."
        }
    }
}
