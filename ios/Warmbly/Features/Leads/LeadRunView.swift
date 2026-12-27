import SwiftUI

/// One enrichment run, refreshed every two seconds while it is queued or running (as the dashboard polls).
struct LeadRunView: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    var initial: WorkspaceDocument = [:]
    @State private var run: WorkspaceDocument = [:]
    @State private var issue: String?

    static func active(_ run: WorkspaceDocument) -> Bool { ["queued", "running"].contains(run.text("status")) }

    var body: some View {
        List {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
            if run.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                LeadRunSummary(run: run)
                Section("What it does") {
                    LabeledContent("Verify addresses", value: run.flag("verify") ? "On" : "Off")
                    LabeledContent("Find people", value: run.flag("people") ? "On" : "Off")
                    LabeledContent("Web search", value: run.flag("web_search") ? "On" : "Off")
                }
                Section("Timing") {
                    LabeledContent("Requested", value: LeadText.date(run.text("created_at")))
                    if !run.text("started_at").isEmpty { LabeledContent("Started", value: LeadText.date(run.text("started_at"))) }
                    if !run.text("finished_at").isEmpty { LabeledContent("Finished", value: LeadText.date(run.text("finished_at"))) }
                }
            }
        }
        .navigationTitle("Enrichment run")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) { await follow() }
        .refreshable { await fetch() }
        .onAppear { if run.isEmpty { run = initial } }
    }

    private func fetch() async {
        do {
            let fresh: WorkspaceDocument = try await env.api.get("leads/enrichments/\(id)")
            let finished = Self.active(run) && !Self.active(fresh)
            run = fresh
            issue = nil
            // The run touched every lead it read; lists refetch once when it ends.
            if finished { NotificationCenter.default.post(name: .workspaceDidChange, object: nil) }
        } catch is CancellationError {
        } catch {
            issue = run.isEmpty ? error.localizedDescription : "Couldn't refresh. Showing the last progress loaded."
        }
    }

    private func follow() async {
        await fetch()
        while !Task.isCancelled, run.isEmpty || Self.active(run) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await fetch()
        }
    }
}

/// Progress, counts, charge and failure of one run.
struct LeadRunSummary: View {
    let run: WorkspaceDocument

    var body: some View {
        let total = max(run.int("total"), 1)
        let processed = run.int("processed")
        let status = run.text("status")
        Section {
            HStack {
                Label(LeadText.runStatus(status), systemImage: LeadRunView.active(run) ? "arrow.triangle.2.circlepath" : status == "error" ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(status == "error" ? WTheme.negative : LeadRunView.active(run) ? WTheme.accentDeep : WTheme.positive)
                Spacer()
                Text("\(processed.formatted()) of \(run.int("total").formatted())").monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: Double(min(processed, total)), total: Double(total))
                .accessibilityLabel("Websites read")
                .accessibilityValue("\(processed) of \(run.int("total"))")
            LabeledContent("Addresses found", value: run.int("emails_found").formatted())
            LabeledContent("People found", value: run.int("people_found").formatted())
            if run.int("no_website") > 0 { LabeledContent("No website", value: run.int("no_website").formatted()) }
            if run.int("failed") > 0 { LabeledContent("Couldn't read", value: run.int("failed").formatted()) }
            LabeledContent(LeadRunView.active(run) ? "Charged so far" : "Charged", value: LeadMoney.charged(run))
            if !run.text("last_error").isEmpty {
                Label(run.text("last_error"), systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning).font(.footnote)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if LeadRunView.active(run) {
                    Text("It keeps running if you leave this screen. Businesses update as each website is read.")
                }
                if let charged = LeadMoney.amount(run, "charged_usd"), charged > 0 {
                    Text("The charge is net of refunds: a site that couldn't be read and an address search that confirmed nothing are given back.")
                }
                if status == "error", run.text("last_error").localizedCaseInsensitiveContains("balance") || run.text("last_error").localizedCaseInsensitiveContains("limit") {
                    Text("It stopped because the workspace balance or spend limit ran out. Businesses not reached weren't charged. Billing is read-only in this app.")
                }
            }
        }
    }
}

/// The runs still going, each opening its own live progress.
struct LeadRunsView: View {
    var body: some View {
        WorkspaceScreen("Enrichment activity", .init("leads/enrichments")) { page, load in
            Section {
                WorkspaceRows(page.rows, empty: "No enrichment is running.") { run in
                    NavigationLink { LeadRunView(id: run.recordID, initial: run) } label: {
                        WorkspaceRow(LeadText.runStatus(run.text("status")), LeadText.date(run.text("created_at")),
                                     symbol: LeadRunView.active(run) ? "arrow.triangle.2.circlepath" : "checkmark.circle",
                                     value: "\(run.int("processed")) / \(run.int("total"))")
                    }
                }
            } footer: {
                Text("Runs show here while they work and for a minute after they finish.")
            }
            .task(id: page.rows.contains(where: LeadRunView.active)) {
                // Keep the list current while anything here is still working.
                guard page.rows.contains(where: LeadRunView.active) else { return }
                try? await Task.sleep(for: .seconds(3))
                load.reload()
            }
        }
    }
}

enum LeadText {
    static func runStatus(_ status: String) -> String {
        switch status {
        case "queued": "Waiting to start"
        case "running": "Reading websites"
        case "done": "Finished"
        case "error": "Stopped"
        default: status.workspaceLabel
        }
    }

    static func date(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        return parsed?.formatted(date: .abbreviated, time: .shortened) ?? raw
    }
}
