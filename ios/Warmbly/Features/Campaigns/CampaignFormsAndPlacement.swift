import SwiftUI

/// GET /campaigns/:id/forms: forms linked from this campaign's emails, with how its recipients used them.
struct CampaignFormsView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @State private var route: Route?

    private struct Route: Hashable, Identifiable {
        let formID: String
        let tab: FormTab
        var id: String { formID + tab.rawValue }
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    var body: some View {
        WorkspaceScreen("Forms", .init("campaigns/\(campaignID)/forms")) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No forms are linked from this campaign's emails yet.") { form in
                    let id = form.text("form_id")
                    VStack(alignment: .leading, spacing: 8) {
                        row(form)
                        if access.openForm, !id.isEmpty {
                            HStack(spacing: 16) {
                                Button("Analytics", systemImage: "chart.bar") { route = Route(formID: id, tab: .analytics) }
                                Button("Submissions", systemImage: "tray.full") { route = Route(formID: id, tab: .submissions) }
                                Button("Open", systemImage: "hammer") { route = Route(formID: id, tab: .build) }
                            }
                            .font(.footnote)
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } footer: {
                Text("Counts cover this campaign's recipients only. Open a form for its full analytics and submissions.")
            }
        }
        .navigationDestination(item: $route) { route in
            FormDetailView(formID: route.formID, tab: route.tab)
        }
    }

    private func row(_ form: WorkspaceDocument) -> some View {
        let sent = form.int("links_sent")
        let submissions = form.int("submissions")
        let rate = sent > 0 ? String(format: "%.0f%%", Double(submissions) / Double(sent) * 100) : ""
        return VStack(alignment: .leading, spacing: 6) {
            WorkspaceRow(form.text("form_name", "Form"), form.text("status").workspaceLabel, symbol: "doc.richtext", value: rate)
            HStack(spacing: 14) {
                stat("Sent", sent)
                stat("Viewed", form.int("viewers"))
                stat("Started", form.int("starters"))
                stat("Submitted", submissions)
            }
            .font(WFont.meta(12))
            .foregroundStyle(WTheme.inkSecondary)
            if let url = URL(string: form.text("share_url")), url.scheme == "https" {
                ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
                    .font(.footnote)
                    .buttonStyle(.borderless)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func stat(_ label: String, _ value: Int) -> some View {
        Text("\(label) \(WFormat.compact(value))")
    }
}

/// GET/PUT/DELETE /campaigns/:id/placement-monitor: a scheduled inbox placement test of this campaign.
struct CampaignPlacementMonitorView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @State private var editing: WorkspaceDocument?

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var path: String { "campaigns/\(campaignID)/placement-monitor" }

    var body: some View {
        WorkspaceScreen("Placement monitor", .init(path)) { page, load in
            let monitor = page.root.object("data")
            if monitor.isEmpty {
                Section {
                    Text("No scheduled test. A monitor sends this campaign's first email to a seed panel on a schedule and reports where it lands.")
                        .foregroundStyle(WTheme.inkSecondary)
                    if access.editPlacementMonitor {
                        Button("Set up a monitor", systemImage: "calendar.badge.plus") {
                            editing = ["enabled": .bool(true), "interval_days": .integer(7), "panel": .string("instance"), "alert_below": .integer(70)]
                        }
                    }
                }
            } else {
                Section {
                    LabeledContent("Status", value: monitor.flag("enabled") ? "On" : "Off")
                    LabeledContent("Every", value: "\(monitor.int("interval_days")) day\(monitor.int("interval_days") == 1 ? "" : "s")")
                    LabeledContent("Panel", value: Self.panels.first { $0.0 == monitor.text("panel") }?.1 ?? monitor.text("panel").workspaceLabel)
                    LabeledContent("Alert below", value: "\(monitor.int("alert_below"))% inbox")
                    LabeledContent("Pause the campaign on alert", value: monitor.flag("pause_on_alert") ? "Yes" : "No")
                    LabeledContent("Last run", value: Self.when(monitor.text("last_run_at"), never: "Not yet"))
                    if monitor.flag("enabled") { LabeledContent("Next run", value: Self.when(monitor.text("next_run_at"), never: "Soon")) }
                    if !monitor.text("last_alert_at").isEmpty { LabeledContent("Last alert", value: Self.when(monitor.text("last_alert_at"), never: "")) }
                    if !monitor.text("last_error").isEmpty {
                        Label(monitor.text("last_error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    }
                }
                if access.editPlacementMonitor {
                    Section {
                        Button("Edit schedule", systemImage: "slider.horizontal.3") { editing = monitor }
                        WorkspaceButton(monitor.flag("enabled") ? "Turn off" : "Turn on", symbol: monitor.flag("enabled") ? "pause.circle" : "play.circle",
                                        confirmation: monitor.flag("enabled") ? "Stop scheduled tests for this campaign?" : "Turn on scheduled tests? Each run sends real test emails from a campaign mailbox.") {
                            try await env.api.change(.put, path, ["enabled": .bool(!monitor.flag("enabled"))])
                            load.reload()
                        }
                        WorkspaceButton("Remove monitor", symbol: "trash", destructive: true,
                                        confirmation: "Remove the scheduled test? Past results stay in placement history.") {
                            try await env.api.change(.delete, path)
                            load.reload()
                        }
                    }
                }
            }
            if env.session.can(.viewAnalytics) {
                Section("Results") {
                    if !monitor.text("last_test_id").isEmpty {
                        NavigationLink { PlacementTestDetail(id: monitor.text("last_test_id")) } label: {
                            Label("Latest test", systemImage: "envelope.badge")
                        }
                    }
                    NavigationLink { PlacementHistory(batch: false, campaign: campaignID) } label: {
                        Label("This campaign's tests", systemImage: "clock.arrow.circlepath")
                    }
                }
            }
        }
        .sheet(item: Binding(get: { editing.map(MonitorDraft.init) }, set: { editing = $0?.data })) { draft in
            NavigationStack {
                MonitorEditor(path: path, initial: draft.data)
            }.environment(\.editorInSheet, true)
        }
    }

    private struct MonitorDraft: Identifiable {
        var data: WorkspaceDocument
        var id: String { data.recordID.isEmpty ? "new" : data.recordID }
    }

    static let panels: [(String, String)] = [("instance", "This instance's seeds"), ("workspace", "Your own seed mailboxes"), ("cloud", "Warmbly Cloud panel")]

    static func when(_ raw: String, never: String) -> String {
        guard let date = CampaignDates.instant(raw) else { return never }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct MonitorEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    let initial: WorkspaceDocument
    @State private var enabled: Bool
    @State private var interval: Int
    @State private var panel: String
    @State private var alertBelow: Int
    @State private var pauseOnAlert: Bool

    init(path: String, initial: WorkspaceDocument) {
        self.path = path
        self.initial = initial
        _enabled = State(initialValue: initial.flag("enabled", true))
        _interval = State(initialValue: min(30, max(1, initial.int("interval_days", 7))))
        _panel = State(initialValue: initial.text("panel", "instance"))
        _alertBelow = State(initialValue: min(100, max(0, initial.int("alert_below", 70))))
        _pauseOnAlert = State(initialValue: initial.flag("pause_on_alert"))
    }

    var body: some View {
        WorkspaceEditor("Placement monitor", confirmation: enabled ? "Save this schedule? Each run sends real test emails from one of the campaign's mailboxes." : nil, save: {
            try await env.api.change(.put, path, [
                "enabled": .bool(enabled), "interval_days": .integer(interval), "panel": .string(panel),
                "alert_below": .integer(alertBelow), "pause_on_alert": .bool(pauseOnAlert),
            ])
        }) {
            Section {
                Toggle("Run on a schedule", isOn: $enabled)
                Stepper("Every \(interval) day\(interval == 1 ? "" : "s")", value: $interval, in: 1...30)
                Picker("Panel", selection: $panel) {
                    ForEach(CampaignPlacementMonitorView.panels, id: \.0) { Text($0.1).tag($0.0) }
                }
            } footer: {
                Text("Each run sends real test emails from one of the campaign's mailboxes. On this instance's seeds a run uses one of the workspace's monthly free placement tests; once they are used up, runs are skipped, never charged, until next month. The Warmbly Cloud panel counts against the linked Cloud workspace's allowance, and your own seed mailboxes use none.")
            }
            Section("Alerts") {
                Stepper("Alert below \(alertBelow)% inbox", value: $alertBelow, in: 0...100, step: 5)
                Toggle("Pause the campaign on alert", isOn: $pauseOnAlert)
            }
            Section {
                Button("Cancel", role: .cancel) { dismiss() }
            }
        }
    }
}
