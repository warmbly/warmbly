import SwiftUI

/// The activity feed by day, newest first; search and severity filter what's loaded, "Load more" reads further back.
struct CampaignLogsView: View {
    let campaignID: String
    @State private var search = ""
    @State private var level = "all"

    var body: some View {
        WorkspaceScreen("Campaign logs", .init("campaigns/\(campaignID)/logs", query: ["limit": "50"])) {
            Section {
                Picker("Severity", selection: $level) {
                    Text("All").tag("all")
                    Text("Errors").tag("error")
                    Text("Warnings").tag("warn")
                    Text("Info").tag("info")
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Show severity")
            } footer: {
                Text(search.isEmpty ? "Filters apply to the entries loaded so far." : "Searching the entries loaded so far. Load more to search further back.")
            }
        } content: { page, _ in
            let rows = page.rows.filter(matches)
            if page.rows.isEmpty {
                Text("Nothing has happened on this campaign yet.").foregroundStyle(WTheme.inkSecondary)
            } else if rows.isEmpty {
                Text("No loaded entry matches.").foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(days(rows), id: \.day) { group in
                Section(group.title) {
                    ForEach(WorkspaceKeyedRow.key(group.rows)) { item in
                        NavigationLink {
                            CampaignLogDetail(entry: item.row)
                        } label: {
                            CampaignLogRow(entry: item.row)
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search loaded entries")
    }

    private func matches(_ row: WorkspaceDocument) -> Bool {
        if level != "all", CampaignLogWords.level(row) != level { return false }
        let term = search.trimmedField
        guard !term.isEmpty else { return true }
        return row.text("message").localizedCaseInsensitiveContains(term)
            || CampaignLogWords.event(row.text("event_type")).localizedCaseInsensitiveContains(term)
    }

    private struct Day {
        var day: String
        var title: String
        var rows: [WorkspaceDocument]
    }

    private func days(_ rows: [WorkspaceDocument]) -> [Day] {
        var out: [Day] = []
        for row in rows {
            let date = CampaignLogWords.date(row)
            let key = date.map { Calendar.current.startOfDay(for: $0).ISO8601Format() } ?? "unknown"
            if out.last?.day == key {
                out[out.count - 1].rows.append(row)
            } else {
                let title = date.map { $0.formatted(.dateTime.weekday(.wide).month().day().year()) } ?? "Undated"
                out.append(Day(day: key, title: title, rows: [row]))
            }
        }
        return out
    }
}

private struct CampaignLogRow: View {
    let entry: WorkspaceDocument

    var body: some View {
        let level = CampaignLogWords.level(entry)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: CampaignLogWords.symbol(level))
                .foregroundStyle(CampaignLogWords.tone(level))
                .frame(width: 22)
                .accessibilityLabel(CampaignLogWords.levelName(level))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.text("message", CampaignLogWords.event(entry.text("event_type"))))
                    .lineLimit(3)
                HStack(spacing: 6) {
                    Text(CampaignLogWords.event(entry.text("event_type")))
                    if let date = CampaignLogWords.date(entry) {
                        Text("·")
                        Text(date.formatted(date: .omitted, time: .shortened))
                    }
                }
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct CampaignLogDetail: View {
    let entry: WorkspaceDocument

    var body: some View {
        let level = CampaignLogWords.level(entry)
        List {
            Section {
                Text(entry.text("message", "No message")).textSelection(.enabled)
                LabeledContent("Event", value: CampaignLogWords.event(entry.text("event_type")))
                LabeledContent("Severity", value: CampaignLogWords.levelName(level))
                if let date = CampaignLogWords.date(entry) {
                    LabeledContent("When", value: date.formatted(date: .abbreviated, time: .standard))
                }
            }
            let metadata = entry.object("metadata").filter { $0.key != "level" }
            if !metadata.isEmpty {
                Section("Details") { WorkspaceBreakdown(record: metadata) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Log entry")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum CampaignLogWords {
    /// The severity the server recorded; an entry without one is informational.
    static func level(_ entry: WorkspaceDocument) -> String {
        switch entry.object("metadata").text("level") {
        case "error": "error"
        case "warn", "warning": "warn"
        default: "info"
        }
    }

    static func levelName(_ level: String) -> String {
        switch level {
        case "error": "Error"
        case "warn": "Warning"
        default: "Info"
        }
    }

    static func symbol(_ level: String) -> String {
        switch level {
        case "error": "xmark.octagon.fill"
        case "warn": "exclamationmark.triangle.fill"
        default: "info.circle"
        }
    }

    static func tone(_ level: String) -> Color {
        switch level {
        case "error": WTheme.negative
        case "warn": WTheme.warning
        default: WTheme.inkSecondary
        }
    }

    static func event(_ type: String) -> String {
        type.isEmpty ? "Activity" : type.workspaceLabel
    }

    static func date(_ entry: WorkspaceDocument) -> Date? {
        let raw = entry.text("created_at")
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }
}
