import SwiftUI

/// The contact's Salesforce records (GET /contacts/:id/salesforce) with opportunities, tasks and sync state, plus sync now and unlink.
struct ContactSalesforceView: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String
    @State private var connectionID = ""
    @State private var createAs = ""

    private var path: String { "contacts/\(contactID)/salesforce" }

    var body: some View {
        WorkspaceScreen("Salesforce", .init(path, key: "records")) { page, load in
            let connections = page.root.rows("connections")
            let canSync = env.session.can(.useIntegrations) && page.root.flag("can_sync") && !connections.isEmpty
            if connections.isEmpty {
                Section {
                    Text("No Salesforce account is connected to this workspace.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
            if canSync {
                Section {
                    if connections.count > 1 {
                        Picker("Account", selection: $connectionID) {
                            Text("All connected accounts").tag("")
                            ForEach(connections, id: \.recordID) { row in
                                Text(row.text("label", row.text("instance_url"))).tag(row.recordID)
                            }
                        }
                    }
                    Picker("If no match is found", selection: $createAs) {
                        Text("Link existing records only").tag("")
                        Text("Create a lead").tag("lead")
                        Text("Create a contact").tag("contact")
                    }
                    WorkspaceButton("Sync with Salesforce", symbol: "arrow.triangle.2.circlepath",
                                    confirmation: createAs.isEmpty
                                        ? "Match this contact in Salesforce and send its mapped fields?"
                                        : "Match this contact in Salesforce, creating a \(createAs) if none matches, and send its mapped fields?") {
                        var body: WorkspaceDocument = [:]
                        if !connectionID.isEmpty { body["connection_id"] = .string(connectionID) }
                        if !createAs.isEmpty { body["create_as"] = .string(createAs) }
                        try await env.api.change(.post, "\(path)/sync", body)
                        load.reload()
                    }
                } footer: {
                    Text("Fields follow the mapping set on the Salesforce integration.")
                }
            }
            if page.rows.isEmpty, !connections.isEmpty {
                Section {
                    Text("This contact isn't linked to a Salesforce record yet.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
            ForEach(Array(page.rows.enumerated()), id: \.offset) { _, record in
                SalesforceRecordSection(record: record, multipleAccounts: connections.count > 1,
                                        canUnlink: env.session.can(.useIntegrations)) {
                    try await env.api.change(.delete, "\(path)/links/\(record.text("link_id"))")
                    load.reload()
                }
            }
        }
    }
}

private struct SalesforceRecordSection: View {
    let record: WorkspaceDocument
    let multipleAccounts: Bool
    let canUnlink: Bool
    let unlink: @MainActor () async throws -> Void

    private var objectName: String { record.text("object", "Record") }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.text("name", objectName)).font(.system(size: 16, weight: .semibold)).foregroundStyle(WTheme.ink)
                let line = [record.text("title"), record.text("company")].filter { !$0.isEmpty }.joined(separator: " · ")
                if !line.isEmpty { Text(line).font(.system(size: 13.5)).foregroundStyle(WTheme.inkSecondary) }
            }
            .padding(.vertical, 2)
            fact("Type", objectName + (record.flag("is_converted") ? " (converted)" : ""))
            if multipleAccounts { fact("Account", record.text("connection_label")) }
            fact("Email", record.text("email"))
            fact("Phone", record.text("phone"))
            fact("Status", record.text("status"))
            fact("Lead source", record.text("lead_source"))
            fact("Owner", record.object("owner").text("name"))
            fact("Company account", record.object("account").text("name"))
            if record.flag("opted_out") { fact("Email opt-out", "Opted out in Salesforce") }
            fact("Linked by", record.text("linked_by").workspaceLabel)
            fact("Last synced", Self.when(record.text("last_synced_at")))
            fact("Last pushed", Self.when(record.text("last_pushed_at")))
            syncState
            if let url = URL(string: record.text("url")), url.scheme == "https" {
                Link(destination: url) { Label("Open in Salesforce", systemImage: "arrow.up.right.square") }
            }
            if canUnlink, !record.text("link_id").isEmpty {
                WorkspaceButton("Unlink record", symbol: "link.badge.minus", destructive: true,
                                confirmation: "Unlink this \(objectName.lowercased()) from the contact? Nothing is deleted in Salesforce or Warmbly; future syncs may match it again.",
                                perform: unlink)
            }
        } header: {
            Text(objectName)
        }
        let opportunities = record.rows("opportunities")
        if !opportunities.isEmpty {
            Section("Opportunities") {
                ForEach(Array(opportunities.enumerated()), id: \.offset) { _, item in
                    externalRow(item.text("name"), [item.text("stage"), Self.amount(item), Self.closeState(item)], url: item.text("url"))
                }
            }
        }
        let tasks = record.rows("tasks")
        if !tasks.isEmpty {
            Section("Tasks") {
                ForEach(Array(tasks.enumerated()), id: \.offset) { _, item in
                    externalRow(item.text("subject", "Task"),
                                [item.text("status"), item.text("date"), item.text("owner_name"), item.flag("from_warmbly") ? "From Warmbly" : ""],
                                url: item.text("url"))
                }
            }
        }
    }

    @ViewBuilder
    private var syncState: some View {
        let sync = record.object("sync")
        let pending = sync.int("pending")
        let failed = sync.int("failed")
        if pending > 0 || failed > 0 {
            fact("Sync queue", [pending > 0 ? "\(pending) pending" : "", failed > 0 ? "\(failed) failed" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
        }
        let problem = record.text("error", sync.text("last_error"))
        if !problem.isEmpty {
            Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
        } else if record.flag("stale") {
            Label("Showing the last saved copy; Salesforce couldn't be reached just now.", systemImage: "clock")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
    }

    @ViewBuilder
    private func fact(_ title: String, _ value: String) -> some View {
        if !value.isEmpty { LabeledContent(title, value: value) }
    }

    @ViewBuilder
    private func externalRow(_ title: String, _ parts: [String], url: String) -> some View {
        let subtitle = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        if let link = URL(string: url), link.scheme == "https" {
            Link(destination: link) { WorkspaceRow(title, subtitle, symbol: "arrow.up.right.square") }
        } else {
            WorkspaceRow(title, subtitle)
        }
    }

    private static func when(_ raw: String) -> String {
        guard let date = ContactsWire.date(raw) else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func amount(_ item: WorkspaceDocument) -> String {
        guard case let .number(value)? = item["amount"] else { return "" }
        return NSDecimalNumber(decimal: value).doubleValue.formatted(.number.precision(.fractionLength(0 ... 2)))
    }

    private static func closeState(_ item: WorkspaceDocument) -> String {
        if item.flag("is_won") { return "Won" }
        if item.flag("is_closed") { return "Closed" }
        let date = item.text("close_date")
        return date.isEmpty ? "" : "Closes \(date)"
    }
}

/// CompanyEnrich lookup of the contact's person or company from its own address and company; never changes consent or campaigns.
struct ContactCompanyEnrichView: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String
    @State private var connectionID = ""
    @State private var kind = "person"
    @State private var overwrite = false
    @State private var result: WorkspaceDocument?
    /// The request the shown result answered, so it is marked when the choices change after it.
    @State private var resultRequest: WorkspaceDocument?
    @State private var resultConnection = ""
    /// The exact lookup the open confirmation describes, fixed when it was asked.
    @State private var asked: Ask?
    @State private var action = WorkspaceAction()

    struct Ask {
        let connectionID: String
        let request: WorkspaceDocument
        let tap: KeptAttempt.Dispatch
    }

    private static func path(_ connectionID: String) -> String { "integrations/companyenrich/\(connectionID)/enrich-contact" }

    var body: some View {
        WorkspaceScreen("CompanyEnrich", .init("integrations/connections", key: "connections")) { page, _ in
            let accounts = page.rows.filter {
                $0.text("provider") == "companyenrich" && ["connected", "degraded"].contains($0.text("status"))
            }
            if accounts.isEmpty {
                Section {
                    Text("No CompanyEnrich account is connected to this workspace. An admin can connect one under Integrations.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            } else {
                let chosen = connectionID.isEmpty ? accounts[0].recordID : connectionID
                // A chosen account that is no longer connected is never swapped for another one silently.
                let available = accounts.contains { $0.recordID == chosen }
                if let notice = ConnectorCharge.at(Self.path(chosen)).notice(for: env.session.workspaceOwner) {
                    Section { Label(notice, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning) }
                }
                Section {
                    if accounts.count > 1 {
                        Picker("Account", selection: $connectionID) {
                            ForEach(accounts, id: \.recordID) { Text($0.displayTitle).tag($0.recordID) }
                        }
                        .onAppear { if connectionID.isEmpty { connectionID = accounts[0].recordID } }
                    }
                    Picker("Look up", selection: $kind) {
                        Text("The person").tag("person")
                        Text("Their company").tag("company")
                    }
                    .pickerStyle(.segmented)
                    Toggle("Replace fields that already have a value", isOn: $overwrite)
                    if !available {
                        Text("The chosen account is no longer connected. Choose another one.").foregroundStyle(WTheme.warning)
                    } else if canEnrich {
                        Button("Enrich contact", systemImage: "sparkle.magnifyingglass") { ask(chosen) }
                            .disabled(action.busy)
                    } else {
                        Text("Enriching needs permission to use integrations and manage contacts.").foregroundStyle(WTheme.inkSecondary)
                    }
                } footer: {
                    Text("The lookup uses the contact's own email and company. Consent, verification and campaigns are never changed.")
                }
            }
            if let result {
                Section {
                    let fields = result.strings("updated_fields")
                    if fields.isEmpty {
                        Text("Nothing new was found to save.").foregroundStyle(WTheme.inkSecondary)
                    } else {
                        ForEach(fields, id: \.self) { Label($0.workspaceLabel, systemImage: "checkmark.circle") }
                    }
                    if case let .number(credits)? = result["credits_consumed"] {
                        LabeledContent("Credits used", value: NSDecimalNumber(decimal: credits).stringValue)
                    }
                } header: {
                    Text("Result")
                } footer: {
                    if let resultRequest, resultRequest.text("kind") != kind || resultRequest.flag("overwrite") != overwrite
                        || (!resultConnection.isEmpty && resultConnection != (connectionID.isEmpty ? resultConnection : connectionID)) {
                        Text("From the last lookup, before the choices above changed.")
                    }
                }
            }
        }
        .confirmationDialog("Enrich this contact?", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button(ask.tap.replays ? "Ask for that answer" : (ask.tap.startsOver ? "Send a new lookup" : "Enrich contact")) { run(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(Self.question(ask))
        }
        .workspaceAction(action)
        .onChange(of: env.session.workspaceOwner) { result = nil; resultRequest = nil; asked = nil }
    }

    private static func question(_ ask: Ask) -> String {
        if ask.tap.replays {
            return "This sends the earlier lookup again under its original key. While the server still remembers it, it answers with that result instead of running another."
        }
        let earlier = ask.tap.startsOver ? "An earlier lookup may already have run and used credits. Check the contact first. This sends a new one. " : ""
        let what = ask.request.text("kind") == "company" ? "company" : "person"
        let fields = ask.request.flag("overwrite") ? "Existing values are replaced." : "Only empty fields are filled in."
        return earlier + "Look up this \(what) with CompanyEnrich? Your CompanyEnrich account is charged credits for the lookup. \(fields)"
    }

    /// Enriching spends provider credits and writes the contact, so it takes both action gates.
    private var canEnrich: Bool {
        IntegrationAccess.canOperate(env.session) && env.session.canAct(.useIntegrations) && env.session.canAct(.manageContacts)
    }

    /// Freezes the exact body and what it would do against the attempt this account shares with the integrations directory.
    private func ask(_ chosen: String) {
        guard !action.busy, canEnrich else { return }
        guard ConnectorAnswer.uuid(.string(contactID)) != nil else {
            action.error = "This contact can't be enriched, so nothing was sent."
            return
        }
        let request = CompanyEnrichContactView.request(contactID: contactID, kind: kind, overwrite: overwrite)
        let path = Self.path(chosen)
        guard let bytes = try? ConnectorCharge.encode(request),
              let tap = ConnectorCharge.at(path).dispatch(path, body: bytes, owner: env.session.workspaceOwner) else {
            action.error = "Warmbly couldn't prepare this lookup for this workspace, so nothing was sent."
            return
        }
        asked = Ask(connectionID: chosen, request: request, tap: tap)
    }

    /// Sends exactly what was confirmed. A fresh-sign-in rerun of this closure carries the tap's key.
    private func run(_ ask: Ask) {
        guard !action.busy else { return }
        let session = env.session
        let contactID = ask.request.text("contact_id"), owner = session.workspaceOwner
        let charge = ConnectorCharge.at(Self.path(ask.connectionID))
        action.run({
            let answer = try await charge.send(session.api, ask.tap, accept: { ConnectorAnswer.companyEnrichContact($0, contactID: contactID) }) {
                guard IntegrationAccess.canOperate(session), session.canAct(.useIntegrations), session.canAct(.manageContacts) else {
                    throw WorkspaceIssue("Your role no longer allows enriching contacts, so nothing was sent.")
                }
            }
            // A switch of member or workspace meanwhile: the answer is not shown under the new one.
            guard session.workspaceOwner == owner else { return }
            result = answer.record
            resultRequest = ask.request
            resultConnection = ask.connectionID
        }, in: env.session.currentOrgID)
    }
}
