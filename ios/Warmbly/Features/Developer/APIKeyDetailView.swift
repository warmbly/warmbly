import SwiftUI
import Charts

struct APIKeyDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    var changed: () -> Void = {}
    @State private var load = WorkspaceLoad()
    @State private var catalog: DevPermissionCatalog?
    @State private var revoking = false
    @State private var reason = ""
    @State private var action = WorkspaceAction()
    /// Where the open revoke prompt was asked; it never revokes in another workspace.
    @State private var revokeIn: WorkspaceOwner?

    var body: some View {
        let canAct = env.session.canAct(.manageAPIKeys)
        DevScreen("API key", .init("api-keys/\(id)"), load: load, domains: [.apiKeys]) { page in
            let key = page.root
            let state = DevKeyState(key)
            let addresses = key.strings("allowed_ips")
            let mailboxes = key.strings("allowed_email_accounts")
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(key.text("name")).font(.headline).foregroundStyle(WTheme.ink)
                        Spacer()
                        DevTag(text: state.title, color: state.color)
                    }
                    if !key.text("description").isEmpty {
                        Text(key.text("description")).foregroundStyle(WTheme.inkSecondary)
                    }
                    Text(key.text("key_prefix") + "…" + key.text("key_suffix"))
                        .font(WFont.code(13)).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
            Section("Details") {
                LabeledContent("Created", value: key.devStamp("created_at"))
                LabeledContent("Last used", value: key.devWhen("last_used_at"))
                if !key.text("last_request_ip").isEmpty {
                    LabeledContent("Last address", value: key.text("last_request_ip"))
                }
                LabeledContent("Expires", value: key.devStamp("expires_at", "Never"))
                LabeledContent("Rate limit", value: "\(key.int("rate_limit_per_minute")) a minute")
                if state == .revoked {
                    LabeledContent("Revoked", value: key.devStamp("revoked_at"))
                    if !key.text("revoked_reason").isEmpty {
                        LabeledContent("Reason", value: key.text("revoked_reason"))
                    }
                }
            }
            Section("Access") {
                NavigationLink {
                    DevGrantedList(title: "Permissions", mask: key.devMask("permissions"), catalog: catalog)
                } label: {
                    LabeledContent("Permissions", value: "\(key.devMask("permissions").nonzeroBitCount)")
                }
                LabeledContent("IP addresses", value: addresses.isEmpty ? "Any" : "\(addresses.count)")
                ForEach(addresses, id: \.self) { address in
                    Text(address).font(WFont.code(13)).foregroundStyle(WTheme.inkSecondary)
                }
                LabeledContent("Mailboxes", value: mailboxes.isEmpty ? "All" : "\(mailboxes.count)")
            }
            Section("Usage") {
                NavigationLink("Requests over time") {
                    APIKeyUsageView(title: key.text("name"), path: "api-keys/\(id)/analytics")
                }
                NavigationLink("Recent requests") { APIKeyLogsView(id: id) }
            }
            if !canAct {
                Section { Text("Keys can’t be changed in this workspace right now. You can still review this one.").foregroundStyle(WTheme.inkSecondary) }
            } else if state == .active {
                Section {
                    NavigationLink("Edit key") {
                        APIKeyEditView(key: key) {
                            load.reload()
                            changed()
                        }
                    }
                    Button("Revoke key", role: .destructive) {
                        revokeIn = env.session.workspaceOwner
                        revoking = true
                    }
                } footer: {
                    Text("Revoking stops the key on its next request and can’t be undone. Changing access asks you to confirm it’s you.")
                }
            } else {
                Section {
                    WorkspaceButton("Delete permanently", destructive: true,
                                    confirmation: "Delete this key? It no longer appears anywhere.") {
                        try await env.api.change(.delete, "api-keys/\(id)/permanent")
                        changed()
                        dismiss()
                    }
                }
            }
        }
        .alert("Revoke this key?", isPresented: $revoking) {
            TextField("Reason (optional)", text: $reason)
            Button("Revoke", role: .destructive) { revoke() }
            Button("Cancel", role: .cancel) { reason = "" }
        } message: {
            Text("Anything using it stops working right away.")
        }
        .workspaceAction(action)
        .onChange(of: env.session.workspaceOwner) { revoking = false; reason = "" }
        .task(id: env.session.workspaceOwner) {
            catalog = nil
            catalog = try? await DevPermissionCatalog.load(env.api)
        }
    }

    private func revoke() {
        let note = reason.trimmedField
        reason = ""
        guard let owner = revokeIn, owner == env.session.workspaceOwner, env.session.canAct(.manageAPIKeys) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        action.run({
            try await env.api.change(.delete, "api-keys/\(id)", query: ["reason": note.isEmpty ? nil : note])
            load.reload()
            changed()
        }, in: owner.orgID)
    }
}

// MARK: - Edit

struct APIKeyEditView: View {
    @Environment(AppEnvironment.self) private var env
    let key: WorkspaceDocument
    let saved: () -> Void
    @State private var catalog: DevPermissionCatalog?
    @State private var name: String
    @State private var summary: String
    @State private var mask: UInt64
    @State private var rateLimit: Int
    @State private var addresses: [String]
    @State private var mailboxes: [String]
    /// The member and workspace the key was read in; a save never lands anywhere else.
    @State private var openedFor: WorkspaceOwner?

    init(key: WorkspaceDocument, saved: @escaping () -> Void) {
        self.key = key
        self.saved = saved
        _name = State(initialValue: key.text("name"))
        _summary = State(initialValue: key.text("description"))
        _mask = State(initialValue: key.devMask("permissions"))
        _rateLimit = State(initialValue: key.int("rate_limit_per_minute", 60))
        _addresses = State(initialValue: key.strings("allowed_ips"))
        _mailboxes = State(initialValue: key.strings("allowed_email_accounts"))
    }

    private var problem: String? {
        if name.trimmedField.isEmpty { return "Name the key." }
        if mask == 0 { return "Keep at least one permission." }
        if !(1...10_000).contains(rateLimit) { return "Set a rate limit from 1 to 10,000 a minute." }
        if let bad = addresses.first(where: { !DevAddress.valid($0) }) { return "\(bad) isn’t an IP address or CIDR block." }
        if addresses.count > 64 { return "Allow at most 64 addresses." }
        if mailboxes.count > 128 { return "Choose at most 128 mailboxes." }
        // A session edit sends the whole mask, and the server refuses one that holds anything beyond the caller's role.
        if let catalog, mask != key.devMask("permissions"), mask & ~catalog.grantable != 0 {
            return "This key holds permissions your role doesn’t include. Remove them to change its access, or leave its access as it is."
        }
        return nil
    }

    private var confirmation: String? {
        catalog?.risk(mask, over: key.devMask("permissions")).map { "Give this key more access? \($0)" }
    }

    var body: some View {
        WorkspaceEditor("Edit key", valid: problem == nil && catalog != nil && env.session.canAct(.manageAPIKeys), confirmation: confirmation, save: save) {
            Section("Key") {
                TextField("Name", text: $name)
                TextField("What it’s for (optional)", text: $summary, axis: .vertical).lineLimit(1...4)
            }
            Section("Access") {
                if let catalog {
                    // Bits the key already holds stay editable even when the caller's role no longer reaches them.
                    DevAccessFields(catalog: catalog, allowed: catalog.grantable | key.devMask("permissions"), mask: $mask)
                } else {
                    ProgressView()
                }
            }
            Section("Rate limit") {
                APIKeyRateField(value: $rateLimit)
            }
            Section {
                WorkspaceStringList(title: "Allowed IP addresses", values: $addresses)
                WorkspaceSelection(title: "Allowed mailboxes", source: .mailboxes, multiple: true, selected: $mailboxes)
            } header: {
                Text("Restrictions")
            } footer: {
                Text("Leave both empty to allow any address and every mailbox.")
            }
            if let problem {
                Section { Text(problem).foregroundStyle(WTheme.warning) }
            }
        }
        .task {
            if openedFor == nil { openedFor = env.session.workspaceOwner }
            catalog = try? await DevPermissionCatalog.load(env.api)
        }
    }

    private func save() async throws {
        guard let openedFor, env.session.workspaceOwner == openedFor else { throw RequestScopeError.workspaceChanged }
        var changes: WorkspaceDocument = [:]
        if name.trimmedField != key.text("name") { changes["name"] = .string(name.trimmedField) }
        if summary.trimmedField != key.text("description") { changes["description"] = .string(summary.trimmedField) }
        if mask != key.devMask("permissions") { changes["permissions"] = .devMask(mask) }
        if rateLimit != key.int("rate_limit_per_minute", 60) { changes["rate_limit_per_minute"] = .integer(rateLimit) }
        let cleaned = addresses.map(\.trimmedField)
        if cleaned != key.strings("allowed_ips") { changes["allowed_ips"] = .strings(cleaned) }
        if mailboxes != key.strings("allowed_email_accounts") { changes["allowed_email_accounts"] = .strings(mailboxes) }
        guard !changes.isEmpty else { return }
        try await env.api.change(.patch, "api-keys/\(key.recordID)", changes)
        saved()
    }
}

// MARK: - Usage

struct APIKeyUsageView: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    @State private var span = Span.day
    @State private var anchor = Date.now
    @State private var load = WorkspaceLoad()

    enum Span: String, CaseIterable, Identifiable {
        case day, week, month, quarter
        var id: Self { self }
        var title: String {
            switch self {
            case .day: "24 hours"
            case .week: "7 days"
            case .month: "30 days"
            case .quarter: "90 days"
            }
        }
        var seconds: TimeInterval {
            switch self {
            case .day: 86_400
            case .week: 7 * 86_400
            case .month: 30 * 86_400
            case .quarter: 90 * 86_400
            }
        }
        var interval: String { self == .day || self == .week ? "hour" : "day" }
        var unit: Calendar.Component { self == .day || self == .week ? .hour : .day }
    }

    private var query: WorkspaceQuery {
        // The window is pinned to `anchor` so each render asks for the same range.
        .init(path, query: [
            "from": anchor.addingTimeInterval(-span.seconds).ISO8601Format(),
            "to": anchor.ISO8601Format(),
            "interval": span.interval
        ])
    }

    var body: some View {
        DevScreen(title, query, load: load, domains: [.apiKeys]) { page in
            let data = page.root
            Section {
                Picker("Range", selection: Binding(get: { span }, set: { span = $0; anchor = .now })) {
                    ForEach(Span.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Requests", value: data.int("total").formatted())
                LabeledContent("Errors", value: data.int("errors").formatted())
            }
            Section("Requests") {
                APIKeyUsageChart(buckets: data.rows("buckets"), unit: span.unit)
            }
            Section("Endpoints") {
                WorkspaceRows(Array(data.rows("endpoints").prefix(12)), empty: "No requests in this range.") { endpoint in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(endpoint.text("method") + " " + endpoint.text("endpoint"))
                            .font(WFont.code(12)).foregroundStyle(WTheme.ink)
                        Text("\(endpoint.int("count").formatted()) requests · \(endpoint.int("error_count").formatted()) errors · \(Int(endpoint.devNumber("avg_latency_ms").rounded())) ms")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

private struct APIKeyUsageChart: View {
    struct Point: Identifiable {
        let id: String
        let date: Date
        let count: Int
        let kind: String
    }

    let buckets: [WorkspaceDocument]
    let unit: Calendar.Component

    private var points: [Point] {
        buckets.flatMap { bucket -> [Point] in
            guard let date = bucket.devDate("bucket") else { return [] }
            let stamp = bucket.text("bucket")
            return [
                Point(id: stamp + "s", date: date, count: bucket.int("success"), kind: "Succeeded"),
                Point(id: stamp + "c", date: date, count: bucket.int("client_errors"), kind: "Client errors"),
                Point(id: stamp + "e", date: date, count: bucket.int("server_errors"), kind: "Server errors")
            ]
        }
    }

    var body: some View {
        if points.allSatisfy({ $0.count == 0 }) {
            Text("No requests in this range.").foregroundStyle(WTheme.inkSecondary)
        } else {
            Chart(points) { point in
                BarMark(x: .value("Time", point.date, unit: unit), y: .value("Requests", point.count))
                    .foregroundStyle(by: .value("Result", point.kind))
            }
            .chartForegroundStyleScale([
                "Succeeded": WTheme.positive,
                "Client errors": WTheme.warning,
                "Server errors": WTheme.negative
            ])
            .frame(height: 180)
            .padding(.vertical, 6)
            .accessibilityLabel("Requests over time")
        }
    }
}

struct APIKeyLogsView: View {
    let id: String
    @State private var load = WorkspaceLoad()

    var body: some View {
        DevScreen("Recent requests", .init("api-keys/\(id)/logs", query: ["limit": "50"]), load: load, domains: [.apiKeys]) { page in
            Section {
                WorkspaceRows(page.rows, empty: "No requests yet.") { entry in
                    let code = entry.int("response_code")
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(entry.text("method") + " " + entry.text("endpoint"))
                                .font(WFont.code(12)).foregroundStyle(WTheme.ink).lineLimit(2)
                            Spacer()
                            DevTag(text: "\(code)", color: code >= 500 ? WTheme.negative : code >= 400 ? WTheme.warning : WTheme.positive)
                        }
                        Text("\(entry.devWhen("created_at")) · \(entry.int("response_time_ms")) ms · \(entry.text("ip_address"))")
                            .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        if !entry.text("user_agent").isEmpty {
                            Text(entry.text("user_agent")).font(.caption).foregroundStyle(WTheme.inkTertiary).lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}
