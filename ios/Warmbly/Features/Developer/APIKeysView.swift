import Combine
import SwiftUI

/// The status column holds only active or revoked; a key past its expiry still says active while authenticating nothing.
enum DevKeyState: String {
    case active, revoked, expired

    init(_ key: WorkspaceDocument) {
        if key.text("status") != "active" { self = .revoked }
        else if let date = key.devDate("expires_at"), date <= .now { self = .expired }
        else { self = .active }
    }

    var title: String { rawValue.workspaceLabel }
    var color: Color {
        switch self {
        case .active: WTheme.positive
        case .revoked: WTheme.negative
        case .expired: WTheme.warning
        }
    }
}

struct APIKeysView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var load = WorkspaceLoad()
    @State private var usage = WorkspaceLoad()
    @State private var creating = false
    @State private var search = ""
    @State private var summaryRead: Task<Void, Never>?

    private static let summaryQuery = WorkspaceQuery("api-keys/usage/summary")

    var body: some View {
        Group {
            if env.session.can(.manageAPIKeys) {
                list
            } else {
                DevNoAccess(message: "Managing API keys needs the manage API keys permission.")
            }
        }
        // Losing the permission drops what was read with it, so regaining it never flashes old keys.
        .onChange(of: env.session.can(.manageAPIKeys)) { _, allowed in
            guard !allowed else { return }
            summaryRead?.cancel()
            load.reset()
            usage.reset()
            creating = false
            search = ""
        }
    }

    private var list: some View {
        let owner = env.session.workspaceOwner
        let canAct = env.session.canAct(.manageAPIKeys)
        return DevScreen("API keys", .init("api-keys", query: ["limit": "100"]), load: load, domains: [.apiKeys]) { page in
            Section {
                Button { creating = true } label: { Label("Create API key", systemImage: "plus") }
                    .disabled(!canAct)
            } footer: {
                Text(canAct ? "A key calls the Warmbly API as this workspace, with only the permissions you give it." :
                        "Keys can’t be created or changed in this workspace right now. You can still review them.")
            }
            summary(owner: owner)
            keys(page)
        }
        .searchable(text: $search, prompt: "Name or key prefix")
        .task(id: SummaryKey(owner: owner, pulse: env.realtime.pulse(for: .apiKeys))) { readSummary(owner) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in readSummary(env.session.workspaceOwner) }
        // A switch closes the create sheet, so a one-time secret never shows in another workspace or account.
        .onChange(of: owner) { search = ""; creating = false }
        .onDisappear { summaryRead?.cancel() }
        .sheet(isPresented: $creating, onDismiss: changed) {
            NavigationStack { APIKeyCreateView() }
        }
    }

    private struct SummaryKey: Equatable {
        let owner: WorkspaceOwner?
        let pulse: Int
    }

    /// One summary read at a time, bound to the workspace it was asked for; the latest wins.
    private func readSummary(_ owner: WorkspaceOwner?) {
        summaryRead?.cancel()
        guard let owner else { return usage.reset() }
        summaryRead = Task { await usage.refresh(env.api, Self.summaryQuery, owner: owner) }
    }

    private func changed() {
        load.reload()
        readSummary(env.session.workspaceOwner)
    }

    /// A count the server sent, or a dash when it is missing or unreadable; never a made-up zero.
    private func count(_ root: WorkspaceDocument, _ key: String) -> String {
        guard case .number(let value) = root[key] else { return "—" }
        return Int(truncating: value as NSDecimalNumber).formatted()
    }

    @ViewBuilder private func summary(owner: WorkspaceOwner?) -> some View {
        let root = usage.shows(owner) ? usage.page?.root : nil
        Section {
            if let root {
                LabeledContent("Active keys", value: count(root, "active_keys"))
                LabeledContent("Revoked", value: count(root, "revoked_keys"))
                LabeledContent("Expired", value: count(root, "expired_keys"))
                LabeledContent("Requests", value: count(root, "requests_24h"))
                LabeledContent("Errors", value: count(root, "errors_24h"))
                LabeledContent("Average latency", value: root["avg_latency_ms_24h"].map { _ in "\(Int(root.devNumber("avg_latency_ms_24h").rounded())) ms" } ?? "—")
                LabeledContent("Last call", value: root.devWhen("last_call_at"))
                NavigationLink("Requests over time") {
                    APIKeyUsageView(title: "Workspace usage", path: "api-keys/usage/analytics")
                }
            } else if usage.issue == nil {
                HStack { Text("Loading totals").foregroundStyle(WTheme.inkSecondary); Spacer(); ProgressView() }
            }
            if let issue = usage.issue {
                Label(root == nil ? "Couldn’t load the totals. \(issue)" : "Couldn’t refresh the totals. These are the last ones loaded.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(root == nil ? WTheme.negative : WTheme.warning)
                Button("Try again") { readSummary(owner) }.disabled(usage.loading)
            }
        } header: {
            Text("Workspace totals")
        } footer: {
            Text("Requests, errors and latency cover the last 24 hours.")
        }
    }

    private func matches(_ key: WorkspaceDocument) -> Bool {
        let term = search.trimmedField
        guard !term.isEmpty else { return true }
        return [key.text("name"), key.text("key_prefix"), key.text("key_suffix"), key.text("description")]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }

    @ViewBuilder private func keys(_ page: WorkspacePage) -> some View {
        let searching = !search.trimmedField.isEmpty
        let shown = page.rows.filter(matches)
        let active = shown.filter { DevKeyState($0) == .active }
        let inactive = shown.filter { DevKeyState($0) != .active }
        if searching && shown.isEmpty {
            Section {
                ContentUnavailableView.search(text: search.trimmedField)
            } footer: {
                if !page.next.isEmpty { Text("Only the keys loaded so far were searched. Load more to search the rest.") }
            }
        } else {
            Section {
                WorkspaceRows(active, empty: searching ? "No active keys match." : "No active keys.") { key in
                    row(key)
                }
            } header: {
                Text("Active · \(active.count)")
            } footer: {
                if searching, !page.next.isEmpty { Text("Only the keys loaded so far were searched. Load more to search the rest.") }
            }
            if !inactive.isEmpty {
                Section("Revoked and expired · \(inactive.count)") {
                    WorkspaceRows(inactive, empty: "") { key in row(key) }
                }
            }
        }
    }

    private func row(_ key: WorkspaceDocument) -> some View {
        let state = DevKeyState(key)
        return NavigationLink {
            APIKeyDetailView(id: key.recordID, changed: changed)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(key.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                    Text(key.text("key_prefix") + "…" + key.text("key_suffix"))
                        .font(WFont.code(12)).foregroundStyle(WTheme.inkSecondary)
                    Text("Used \(key.devWhen("last_used_at", "never").lowercased())")
                        .font(.footnote).foregroundStyle(WTheme.inkTertiary)
                }
                Spacer()
                if state != .active { DevTag(text: state.title, color: state.color) }
            }
            .padding(.vertical, 2)
            .frame(minHeight: 44)
        }
    }
}

// MARK: - Create

struct APIKeyCreateView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: DevPermissionCatalog?
    @State private var catalogIssue: String?
    @State private var name = ""
    @State private var summary = ""
    @State private var mask: UInt64 = 0
    @State private var expiry = Expiry.never
    @State private var expiresOn = Date.now.addingTimeInterval(30 * 86_400)
    @State private var rateLimit = 60
    @State private var addresses: [String] = []
    @State private var mailboxes: [String] = []
    @State private var created: WorkspaceDocument?
    @State private var stored = false
    @State private var action = WorkspaceAction()
    @State private var confirmingRisk = false
    /// The member and workspace this sheet opened in; the key is made only there.
    @State private var openedFor: WorkspaceOwner?

    private enum Expiry: String, CaseIterable, Identifiable {
        case never, month, quarter, year, date
        var id: Self { self }
        var title: String {
            switch self {
            case .never: "Never"
            case .month: "In 30 days"
            case .quarter: "In 90 days"
            case .year: "In a year"
            case .date: "On a date"
            }
        }
        var days: Int? {
            switch self {
            case .month: 30
            case .quarter: 90
            case .year: 365
            default: nil
            }
        }
    }

    private var expiryDate: Date? {
        if let days = expiry.days { return Date.now.addingTimeInterval(TimeInterval(days) * 86_400) }
        guard expiry == .date else { return nil }
        return Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: expiresOn)
    }

    private var problem: String? {
        if name.trimmedField.isEmpty { return "Name the key." }
        if name.trimmedField.count > 255 { return "Keep the name to 255 characters." }
        if mask == 0 { return "Choose at least one permission." }
        if !(1...10_000).contains(rateLimit) { return "Set a rate limit from 1 to 10,000 a minute." }
        if let bad = addresses.first(where: { !DevAddress.valid($0) }) { return "\(bad) isn’t an IP address or CIDR block." }
        if addresses.count > 64 { return "Allow at most 64 addresses." }
        if mailboxes.count > 128 { return "Choose at most 128 mailboxes." }
        if let date = expiryDate, date <= .now { return "Pick an expiry in the future." }
        return nil
    }

    var body: some View {
        Form {
            if let created {
                Section {
                    DevValueRow(label: "Secret key", value: created.text("secret"), secret: true)
                } header: {
                    Text(created.text("name"))
                } footer: {
                    Text("This is the only time the full key is shown. Keep it in a password manager or your server’s secret store.")
                }
                Section {
                    Toggle("I stored the key", isOn: $stored)
                }
                Section("Key") {
                    LabeledContent("Starts with", value: created.text("key_prefix"))
                    LabeledContent("Permissions", value: "\(created.devMask("permissions").nonzeroBitCount)")
                    LabeledContent("Expires", value: created.devStamp("expires_at", "Never"))
                }
            } else {
                fields
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(created == nil ? "New API key" : "Key created")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if created == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        if catalog?.risk(mask) != nil { confirmingRisk = true } else { create() }
                    }
                    .disabled(problem != nil || catalog == nil || action.busy || !env.session.canAct(.manageAPIKeys))
                    .confirmationDialog("Create a key with powerful access?", isPresented: $confirmingRisk, titleVisibility: .visible) {
                        Button("Create key") { create() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text((catalog?.risk(mask) ?? "") + (addresses.isEmpty ? " It works from any address; allowing only your servers’ addresses limits a leak." : ""))
                    }
                }
            } else {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(!stored) }
            }
        }
        .interactiveDismissDisabled(action.busy || (created != nil && !stored))
        .workspaceAction(action)
        .task {
            if openedFor == nil { openedFor = env.session.workspaceOwner }
            await loadCatalog()
        }
        .onChange(of: env.session.workspaceOwner) { _, now in
            guard let openedFor, now != openedFor else { return }
            created = nil
            dismiss()
        }
    }

    @ViewBuilder private var fields: some View {
        Section("Key") {
            TextField("Name", text: $name)
            TextField("What it’s for (optional)", text: $summary, axis: .vertical).lineLimit(1...4)
        }
        Section {
            if let catalog {
                DevAccessFields(catalog: catalog, allowed: catalog.grantable, mask: $mask)
            } else if let catalogIssue {
                Label(catalogIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await loadCatalog() } }
            } else {
                ProgressView()
            }
        } header: {
            Text("Access")
        } footer: {
            Text("A key can hold only permissions your role in this workspace includes.")
        }
        Section("Expiry") {
            Picker("Expires", selection: $expiry) {
                ForEach(Expiry.allCases) { Text($0.title).tag($0) }
            }
            if expiry == .date {
                DatePicker("Date", selection: $expiresOn, in: Date.now.addingTimeInterval(86_400)..., displayedComponents: .date)
            }
        }
        Section {
            APIKeyRateField(value: $rateLimit)
        } header: {
            Text("Rate limit")
        } footer: {
            Text("Requests a minute, from 1 to 10,000.")
        }
        Section {
            WorkspaceStringList(title: "Allowed IP addresses", values: $addresses)
            WorkspaceSelection(title: "Allowed mailboxes", source: .mailboxes, multiple: true, selected: $mailboxes)
        } header: {
            Text("Restrictions")
        } footer: {
            Text("Leave both empty to allow any address and every mailbox. Addresses take an IP or a CIDR block like 10.0.0.0/8.")
        }
        if !env.session.canAct(.manageAPIKeys) {
            Section { Text("Keys can’t be created in this workspace right now.").foregroundStyle(WTheme.warning) }
        } else if let problem, catalog != nil {
            Section { Text(problem).foregroundStyle(WTheme.warning) }
        }
    }

    private func loadCatalog() async {
        catalogIssue = nil
        do {
            let loaded = try await DevPermissionCatalog.load(env.api)
            if mask == 0 { mask = loaded.readOnly & loaded.grantable }
            catalog = loaded
        } catch {
            catalogIssue = error.localizedDescription
        }
    }

    private func create() {
        guard problem == nil, env.session.canAct(.manageAPIKeys), let openedFor,
              env.session.workspaceOwner == openedFor else { return }
        var draft: WorkspaceDocument = [
            "name": .string(name.trimmedField),
            "permissions": .devMask(mask),
            "rate_limit_per_minute": .integer(rateLimit)
        ]
        if !summary.trimmedField.isEmpty { draft["description"] = .string(summary.trimmedField) }
        if !addresses.isEmpty { draft["allowed_ips"] = .strings(addresses.map(\.trimmedField)) }
        if !mailboxes.isEmpty { draft["allowed_email_accounts"] = .strings(mailboxes) }
        if let date = expiryDate { draft["expires_at"] = .string(date.ISO8601Format()) }
        let fields = draft
        action.run({
            let response = try await env.api.change(.post, "api-keys", fields)
            guard !response.record.text("secret").isEmpty else { throw WorkspaceIssue("The server didn’t return the new key.") }
            created = response.record
        }, in: openedFor.orgID)
    }
}

struct APIKeyRateField: View {
    @Binding var value: Int

    var body: some View {
        LabeledContent("Per minute") {
            HStack(spacing: 12) {
                TextField("Per minute", value: $value, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                Stepper("Per minute", value: $value, in: 1...10_000, step: value >= 100 ? 50 : 10)
                    .labelsHidden()
            }
        }
        Picker("Quick pick", selection: $value) {
            ForEach([30, 60, 120, 600, 1_000], id: \.self) { Text($0.formatted()).tag($0) }
            if ![30, 60, 120, 600, 1_000].contains(value) { Text(value.formatted()).tag(value) }
        }
        .pickerStyle(.segmented)
    }
}
