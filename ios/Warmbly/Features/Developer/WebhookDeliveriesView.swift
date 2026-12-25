import SwiftUI

private func deliveryColor(_ status: String) -> Color {
    switch status {
    case "delivered": WTheme.positive
    case "failed", "abandoned": WTheme.negative
    case "in_flight": WTheme.accentDeep
    default: WTheme.warning
    }
}

/// A delivery log, workspace-wide, per endpoint, or across an OAuth app's installs.
struct WebhookDeliveriesView: View {
    let title: String
    let path: String
    let events: [DevEvent]
    var redeliver = false
    @State private var status = ""
    @State private var eventType = ""
    @State private var load = WorkspaceLoad()

    private static let statuses = ["pending", "in_flight", "delivered", "failed", "abandoned"]

    private var query: WorkspaceQuery {
        var params = ["limit": "50"]
        if !status.isEmpty { params["status"] = status }
        if !eventType.isEmpty { params["event_type"] = eventType }
        return .init(path, query: params)
    }

    var body: some View {
        DevScreen(title, query, load: load, domains: [.settings, .integrations]) { page in
            Section {
                Picker("Status", selection: $status) {
                    Text("Any").tag("")
                    ForEach(Self.statuses, id: \.self) { Text($0.workspaceLabel).tag($0) }
                }
                if !events.isEmpty {
                    Picker("Event", selection: $eventType) {
                        Text("Any").tag("")
                        ForEach(events) { Text($0.type).tag($0.type) }
                    }
                }
            }
            Section {
                WorkspaceRows(page.rows, empty: "No deliveries match.") { delivery in
                    NavigationLink {
                        WebhookDeliveryView(delivery: delivery, redeliver: redeliver)
                    } label: {
                        WebhookDeliveryRow(delivery: delivery)
                    }
                }
            }
        }
    }
}

struct WebhookDeliveryRow: View {
    let delivery: WorkspaceDocument

    var body: some View {
        let status = delivery.text("status")
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(delivery.text("event_type")).font(WFont.code(13)).foregroundStyle(WTheme.ink).lineLimit(1)
                Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            Spacer()
            DevTag(text: status.workspaceLabel, color: deliveryColor(status))
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        var parts = ["Attempt \(delivery.int("attempt_count")) of \(delivery.int("max_attempts"))"]
        if delivery.int("response_status") > 0 { parts.append("HTTP \(delivery.int("response_status"))") }
        parts.append(delivery.devWhen("created_at", ""))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct WebhookDeliveryView: View {
    @Environment(AppEnvironment.self) private var env
    let delivery: WorkspaceDocument
    var redeliver = false
    @State private var action = WorkspaceAction()

    var body: some View {
        let status = delivery.text("status")
        List {
            Section {
                LabeledContent("Status") { DevTag(text: status.workspaceLabel, color: deliveryColor(status)) }
                LabeledContent("Event") { Text(delivery.text("event_type")).font(WFont.code(13)) }
                LabeledContent("Event ID") {
                    Text(delivery.text("event_id")).font(WFont.code(12)).textSelection(.enabled).lineLimit(1)
                }
                LabeledContent("Created", value: delivery.devStamp("created_at"))
            }
            Section("Attempts") {
                LabeledContent("Made", value: "\(delivery.int("attempt_count")) of \(delivery.int("max_attempts"))")
                LabeledContent("Last attempt", value: delivery.devStamp("last_attempt_at", "Not yet"))
                if status == "pending" || status == "failed" {
                    LabeledContent("Next attempt", value: delivery.devStamp("next_attempt_at", "None"))
                }
                if delivery.int("response_status") > 0 {
                    LabeledContent("Response", value: "HTTP \(delivery.int("response_status"))")
                }
                if !delivery.text("error_reason").isEmpty {
                    Text(delivery.text("error_reason")).font(.footnote).foregroundStyle(WTheme.negative)
                }
            }
            if !delivery.text("response_body_excerpt").isEmpty {
                Section("Response body") {
                    Text(delivery.text("response_body_excerpt"))
                        .font(WFont.code(12)).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                }
            }
            let payload = delivery.object("payload")
            if !payload.isEmpty {
                Section("Payload") {
                    WorkspaceBreakdown(record: payload)
                }
            }
            // One still being attempted would only be queued twice.
            if redeliver, status != "in_flight", status != "pending" {
                Section {
                    Button("Redeliver", systemImage: "arrow.clockwise") {
                        action.run {
                            try await env.api.change(.post, "webhooks/deliveries/\(delivery.recordID)/redeliver")
                            action.notice = "Queued for redelivery."
                        }
                    }
                } footer: {
                    Text("Sends this event to the endpoint again.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Delivery")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
    }
}

struct WebhookDropsView: View {
    @State private var load = WorkspaceLoad()

    var body: some View {
        DevScreen("Throttled events", .init("webhooks/throttle-drops", key: "drops"), load: load, domains: [.settings]) { page in
            Section {
                WorkspaceRows(page.rows, empty: "Nothing was held back.") { drop in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(drop.text("event_type")).font(WFont.code(13)).foregroundStyle(WTheme.ink)
                        Text("\(drop.int("dropped_windows")) windows held back on \(drop.devDate("day")?.formatted(date: .abbreviated, time: .omitted) ?? drop.text("day")) · last \(drop.devWhen("last_dropped_at"))")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("High-volume events have a delivery limit. When one goes over it, the time windows that were held back are counted here by day.")
            }
        }
    }
}

struct WebhookCatalogView: View {
    let events: [DevEvent]
    @State private var search = ""

    var body: some View {
        let shown = events.filter {
            !$0.deprecated && (search.isEmpty || ($0.type + " " + $0.detail + " " + $0.category).localizedCaseInsensitiveContains(search))
        }
        let categories = shown.map(\.category).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        List {
            if shown.isEmpty {
                Text(events.isEmpty ? "The event catalog didn’t load." : "No events match.").foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(categories, id: \.self) { category in
                Section(category.workspaceLabel) {
                    ForEach(shown.filter { $0.category == category }) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(event.type).font(WFont.code(13)).foregroundStyle(WTheme.ink).textSelection(.enabled)
                                if event.firehose { DevTag(text: "High volume", color: WTheme.warning) }
                            }
                            if !event.detail.isEmpty {
                                Text(event.detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Find an event")
        .navigationTitle("Event catalog")
        .navigationBarTitleDisplayMode(.inline)
    }
}
