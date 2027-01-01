import SwiftUI

/// How the filtered task list lays out the rows it has loaded.
enum CRMTaskLayout: String, CaseIterable, Identifiable {
    case list, byDue
    var id: String { rawValue }
    var title: String { self == .list ? "List" : "By due date" }
}

/// The dashboard's due-date buckets, in the order they are shown.
enum CRMTaskDueBucket: String, CaseIterable, Identifiable {
    case overdue, today, tomorrow, thisWeek, later, noDue
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overdue: "Overdue"
        case .today: "Today"
        case .tomorrow: "Tomorrow"
        case .thisWeek: "This week"
        case .later: "Later"
        case .noDue: "No due date"
        }
    }

    var color: Color {
        switch self {
        case .overdue: WTheme.negative
        case .today: WTheme.accent
        case .tomorrow, .thisWeek: WTheme.ink
        case .later, .noDue: WTheme.inkSecondary
        }
    }
}

/// One bucket of loaded rows, each loaded task at most once and in the dashboard's order.
struct CRMTaskDueGroup: Identifiable {
    let bucket: CRMTaskDueBucket
    let rows: [WorkspaceKeyedRow]
    var id: String { bucket.rawValue }

    /// The selectable ids in this group: present and unrepeated.
    var ids: [String] { CRMTaskSelection.unique(rows.map(\.row.recordID)) }
}

enum CRMTaskDueGrouping {
    /// Past due and still open, the same rule as the server's `overdue` filter and the row badge.
    static func isActiveOverdue(_ row: WorkspaceDocument, now: Date = .now) -> Bool {
        guard let due = CRMFilterBody.date(row["due_date"]) else { return false }
        return !["completed", "cancelled"].contains(row.text("status")) && due < now
    }

    /// Calendar days in the local time zone; a past day lands in Overdue whatever its status, as on the dashboard.
    static func bucket(_ row: WorkspaceDocument, now: Date = .now, calendar: Calendar = .current) -> CRMTaskDueBucket {
        if isActiveOverdue(row, now: now) { return .overdue }
        guard let due = CRMFilterBody.date(row["due_date"]) else { return .noDue }
        let today = calendar.startOfDay(for: now)
        let day = calendar.startOfDay(for: due)
        if day < today { return .overdue }
        if day == today { return .today }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today), day == tomorrow { return .tomorrow }
        if let weekEnd = calendar.date(byAdding: .day, value: 7, to: today), day <= weekEnd { return .thisWeek }
        return .later
    }

    /// Non-empty buckets over the loaded rows. A repeated id is shown once; within a bucket the earliest due comes first, ties keep the loaded order.
    static func groups(_ rows: [WorkspaceDocument], now: Date = .now, calendar: Calendar = .current) -> [CRMTaskDueGroup] {
        var placed: [CRMTaskDueBucket: [(due: Date?, item: WorkspaceKeyedRow)]] = [:]
        for item in WorkspaceKeyedRow.key(rows) where item.id.hasPrefix("id:") || item.row.recordID.isEmpty {
            placed[bucket(item.row, now: now, calendar: calendar), default: []].append((CRMFilterBody.date(item.row["due_date"]), item))
        }
        return CRMTaskDueBucket.allCases.compactMap { bucket in
            guard let entries = placed[bucket], !entries.isEmpty else { return nil }
            let ordered = entries.sorted { lhs, rhs in
                switch (lhs.due, rhs.due) {
                case let (left?, right?) where left != right: return left < right
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.item.index < rhs.item.index
                }
            }
            return CRMTaskDueGroup(bucket: bucket, rows: ordered.map(\.item))
        }
    }
}

/// Opens the full filtered task list from the Tasks home, carrying its search and scope.
struct CRMTaskFinderLink: View {
    let store: CRMTasksStore

    var body: some View {
        NavigationLink {
            CRMRecords(kind: .tasks, filter: store.recordsFilter)
        } label: {
            Label(store.hasMore ? "Showing the first 200 tasks. Filter to reach the rest." : "Filter every task or group them by due date",
                  systemImage: "line.3.horizontal.decrease.circle")
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
        }
    }
}
