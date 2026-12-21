import SwiftUI

// One inbox vendor account (`/emails/vendors/:id`): import, auto-add, Google reconnect, key and removal.

struct MailboxVendorConnectionView: View {
    let connection: VendorConnection
    var onChange: () -> Void = {}

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var record: WorkspaceDocument = [:]
    @State private var reconnects: [WorkspaceDocument]?
    /// Why the reconnect status stopped being followed; shown with a refresh, never read as finished.
    @State private var followStopped: String?
    /// Bumped by a start or a refresh, so following begins again from a known point.
    @State private var followGeneration = 0
    /// The confirmed every-mailbox reconnect while its answer is unclear; an unchanged retry reuses its key.
    @State private var reconnectAllIntent: MailboxImportIntent?
    @State private var reconnectAllUnsettled = false
    /// The server refused because the account has more Google mailboxes than one request takes.
    @State private var reconnectAllCapped = false
    @State private var issue: String?
    @State private var action = WorkspaceAction()
    @State private var editingKey = false
    @State private var relinking = false
    @State private var relinkAutoAdd = true
    @State private var linking = false
    @State private var unconfirmed: (link: GraphKitLink.Link, approval: GraphKitLink.Approval)?
    /// Linked, but automatic adding could not be set to what was confirmed; kept so it can be retried.
    @State private var autoAddRetry: (connection: VendorConnection, approval: GraphKitLink.Approval, message: String)?

    private struct List_: Decodable { var data: [WorkspaceDocument] }

    private var vendor: String { record.text("vendor", connection.vendor) }
    private var isGraphKit: Bool { vendor.lowercased() == "graphkit" }
    /// Made from an agency's account: its key lives at the agency.
    private var fromAgency: Bool { !record.text("agency_connection_id").isEmpty }
    private var canAct: Bool { env.session.canAct(.manageEmails) }
    /// Automatic adding as the server last said; nil when its answer left it out.
    private var knownAutoAdd: Bool? {
        guard !record.isEmpty else { return connection.autoAdd }
        if case .bool(let value) = record["auto_add"] { return value }
        return nil
    }
    private var title: String { record.text("label", connection.label.isEmpty ? MailboxSourceText.vendorName(vendor) : connection.label) }
    /// This account as the server last described it, so a relink goes to exactly its kind of link.
    private var relinkTarget: VendorConnection {
        var target = connection
        guard !record.isEmpty else { return target }
        target.vendor = vendor
        if case .bool(let independent) = record["graphkit_account"] { target.graphkitAccount = independent } else { target.graphkitAccount = nil }
        if fromAgency { target.agencyConnectionID = record.text("agency_connection_id") }
        return target
    }

    var body: some View {
        List {
            if let issue {
                Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
            Section {
                LabeledContent("Vendor", value: MailboxSourceText.vendorName(vendor))
                LabeledContent("Status") { MailboxSourceStatus(status: record.text("status", connection.status)) }
                LabeledContent("Mailboxes connected", value: "\(record.int("mailboxes", connection.mailboxes ?? 0))")
                if !record.text("last_used_at").isEmpty {
                    LabeledContent("Last used", value: MailboxSourceText.when(record.text("last_used_at")))
                }
                let error = record.text("last_error", connection.lastError ?? "")
                if !error.isEmpty {
                    Text(error).font(.subheadline).foregroundStyle(WTheme.negative)
                }
                if fromAgency {
                    Text("Added from your agency's account. Its key is managed by the agency.")
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
            }

            if canAct, let org = env.session.currentOrgID {
                Section {
                    NavigationLink {
                        MailboxVendorImportView(connectionID: connection.id, organizationID: org)
                    } label: {
                        Label("Choose mailboxes to import", systemImage: "checklist")
                    }
                    if isGraphKit {
                        if let autoAdd = knownAutoAdd {
                            Toggle(isOn: Binding(get: { autoAdd }, set: { setAutoAdd($0) })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Add new mailboxes automatically")
                                    Text("Mailboxes created in the linked workspace are imported as they appear.")
                                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                                }
                            }
                            .disabled(action.busy)
                        } else {
                            unknownAutoAdd
                        }
                    }
                } header: {
                    Text("Mailboxes")
                }
            }

            reconnectSection

            if canAct {
                Section {
                    if !isGraphKit, !fromAgency {
                        Button("Replace the API key", systemImage: "key") { editingKey = true }
                            .frame(minHeight: 44)
                    }
                    if isGraphKit, !fromAgency, record.text("status", connection.status) == "invalid" {
                        Button("Link the workspace again", systemImage: "link") {
                            relinkAutoAdd = knownAutoAdd ?? false
                            relinking = true
                        }
                            .frame(minHeight: 44)
                            .disabled(linking)
                    }
                    WorkspaceButton(isGraphKit ? "Unlink workspace" : "Remove vendor account", symbol: "trash", destructive: true,
                                    confirmation: isGraphKit
                                        ? "Unlink \(title)? The mailboxes it brought in stay in this workspace, but they sign in through the link, so they stop connecting until you link the workspace again. No new mailboxes are added."
                                        : "Remove \(title)? The mailboxes it brought in stay connected, but stop picking up new passwords from the vendor on their own.") {
                        _ = try await env.api.change(.delete, "emails/vendors/\(connection.id)")
                        onChange()
                        dismiss()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .boundToWorkspace()
        .workspaceAction(action)
        .task(id: env.session.workspaceOwner) { await load() }
        .task(id: followKey) { await follow(followKey) }
        .refreshable { await load() }
        .onChange(of: env.session.workspaceOwner) { _, _ in clearReconnectState() }
        .onChange(of: canAct) { _, allowed in if !allowed { clearReconnectState() } }
        .sheet(isPresented: $relinking) {
            GraphKitLinkConfirmSheet(vendor: MailboxSourceText.vendorName(vendor), autoAdd: $relinkAutoAdd,
                                     current: knownAutoAdd, relink: true) {
                relinking = false
                // The choice and the setting it was made against travel with the approval from here on.
                let chosen = relinkAutoAdd
                let current = knownAutoAdd
                Task { await relink(autoAdd: chosen, current: current) }
            }
        }
        .alert("Did you approve Warmbly on GraphKit?", isPresented: Binding(get: { unconfirmed != nil }, set: { if !$0 { unconfirmed = nil } })) {
            Button("I approved it") {
                if let pending = unconfirmed { Task { await finishRelink(pending.link, pending.approval) } }
                unconfirmed = nil
            }
            Button("Not yet", role: .cancel) { unconfirmed = nil }
        } message: {
            Text("This server can't hand the answer back to the app. If GraphKit showed that the workspace is linked, Warmbly checks with GraphKit and links it. Nothing changes otherwise.")
        }
        .alert("Automatic adding wasn't changed", isPresented: Binding(get: { autoAddRetry != nil }, set: { if !$0 { autoAddRetry = nil } }),
               presenting: autoAddRetry) { pending in
            Button("Try again") {
                autoAddRetry = nil
                Task { await applyAutoAdd(pending.connection, pending.approval) }
            }
            Button("Leave it", role: .cancel) { autoAddRetry = nil }
        } message: { pending in
            Text(pending.message)
        }
        .sheet(isPresented: $editingKey) {
            NavigationStack {
                MailboxVendorKeyForm(connectionID: connection.id, vendor: vendor) {
                    onChange()
                    Task { await load() }
                }
            }
        }
    }

    /// The server's answer left automatic adding out, so nothing is assumed and nothing is sent until someone picks.
    @ViewBuilder private var unknownAutoAdd: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add new mailboxes automatically")
            Text("Warmbly couldn't tell whether this is on. Read it again, or choose one.")
                .font(.footnote).foregroundStyle(WTheme.warning)
        }
        .accessibilityElement(children: .combine)
        Button("Read it again", systemImage: "arrow.clockwise") { Task { await load() } }
            .frame(minHeight: 44)
            .disabled(action.busy)
        Button("Turn on", systemImage: "checkmark.circle") { setAutoAdd(true) }
            .frame(minHeight: 44)
            .disabled(action.busy)
        Button("Turn off", systemImage: "xmark.circle") { setAutoAdd(false) }
            .frame(minHeight: 44)
            .disabled(action.busy)
    }

    @ViewBuilder private var reconnectSection: some View {
        Section {
            if let reconnects, !reconnects.isEmpty {
                ForEach(WorkspaceKeyedRow.key(reconnects)) { item in
                    HStack {
                        WorkspaceRow(item.row.text("email"), item.row.text("message"))
                        MailboxSourceStatus(status: item.row.text("status").isEmpty ? "unknown" : item.row.text("status"))
                    }
                }
            }
            if let followStopped {
                Label(followStopped, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                Button("Refresh status", systemImage: "arrow.clockwise") { refreshReconnects() }
                    .frame(minHeight: 44)
            }
            if canAct {
                WorkspaceButton(reconnectAllUnsettled ? "Send the same reconnect again" : "Reconnect every Google mailbox from this vendor",
                                symbol: "arrow.triangle.2.circlepath",
                                confirmation: reconnectAllUnsettled
                                    ? "Send the same request again? While the server still has the first answer it returns that instead of starting twice."
                                    : "Ask \(MailboxSourceText.vendorName(vendor)) to sign in again as every Google mailbox it brought in, not only some? One request takes up to \(VendorReconnectRun.batchSize.formatted()). Each renews in place and keeps its history.") {
                    try await reconnectAll()
                }
                if reconnectAllUnsettled {
                    Text("Warmbly couldn't confirm \(MailboxSourceText.vendorName(vendor)) started. Refresh the status above before sending it again.")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                NavigationLink {
                    MailboxSigninMigrationView(onChange: onChange)
                } label: {
                    Label(reconnectAllCapped ? "Pick mailboxes to reconnect in batches" : "Pick which mailboxes to reconnect", systemImage: "checklist")
                }
            }
        } header: {
            Text("Reconnect")
        } footer: {
            Text(reconnectAllCapped
                 ? "This vendor account has more Google mailboxes than one request takes. Pick them on the sign-in page, which sends them in batches."
                 : "Use this when Google mailboxes from this vendor stopped signing in. To reconnect only some, pick them on the sign-in page.")
        }
    }

    private struct EveryMailbox: Encodable {}

    private struct ReconnectAnswer: Decodable { var data: [WorkspaceDocument] }

    /// Every Google mailbox on the account, on purpose: the body names none. An unclear answer keeps its key.
    private func reconnectAll() async throws {
        guard let owner = env.session.workspaceOwner, env.session.canAct(.manageEmails),
              let intent = MailboxImportIntent.confirm("emails/vendors/\(connection.id)/reconnect", EveryMailbox(),
                                                       owner: owner, pending: reconnectAllIntent) else { return }
        reconnectAllIntent = intent
        do {
            let answer: ReconnectAnswer = try await intent.sendDecoding(env.api)
            guard env.session.workspaceOwner == owner else { return }
            reconnectAllIntent = nil
            reconnectAllUnsettled = false
            reconnectAllCapped = false
            reconnects = answer.data
            followStopped = nil
            followGeneration += 1
            action.notice = Self.startedNote(answer.data, vendor: MailboxSourceText.vendorName(vendor))
            onChange()
        } catch let error as APIError where error.code == "reauth_required" {
            throw error
        } catch {
            if MailboxImportIntent.outcomeLost(error) {
                reconnectAllIntent = nil
                reconnectAllUnsettled = false
                refreshReconnects()
                throw WorkspaceIssue("The server couldn't say whether the vendor started. Check the status above before reconnecting again.")
            }
            if MailboxImportIntent.unsettled(error) || error is CancellationError {
                reconnectAllUnsettled = true
                refreshReconnects()
                return
            }
            reconnectAllIntent = nil
            reconnectAllUnsettled = false
            if case let APIError.server(status, payload) = error, status == 400, payload?.code == "mailbox_vendor_reconnect_none" {
                reconnectAllCapped = true
            }
            throw error
        }
    }

    /// What the answer says, by status; a status this build doesn't know is named, never counted as done.
    private static func startedNote(_ rows: [WorkspaceDocument], vendor: String) -> String {
        var going = 0, done = 0, failed = 0, other = 0
        for row in rows {
            switch row.text("status") {
            case "queued", "trusting", "signing_in": going += 1
            case "connected": done += 1
            case "failed": failed += 1
            default: other += 1
            }
        }
        var parts: [String] = []
        if going > 0 { parts.append("\(MailboxSourceText.mailboxes(going)) signing in again") }
        if done > 0 { parts.append("\(done) already reconnected") }
        if failed > 0 { parts.append("\(failed) couldn't start") }
        if other > 0 { parts.append("\(other) in a state Warmbly doesn't recognize") }
        if parts.isEmpty { return "\(vendor) had no Google mailboxes to reconnect." }
        return "\(vendor): " + parts.joined(separator: "; ") + ". Each mailbox reconnects on its own when it finishes."
    }

    /// Nothing read or confirmed for one member, workspace or role is shown or resent for another.
    private func clearReconnectState() {
        reconnects = nil
        reconnectAllIntent = nil
        reconnectAllUnsettled = false
        reconnectAllCapped = false
        followStopped = nil
    }

    private func relink(autoAdd: Bool, current: Bool?) async {
        guard !linking else { return }
        linking = true
        defer { linking = false }
        do {
            let approval = try await GraphKitLink.start(env, autoAdd: autoAdd, current: current, relinking: relinkTarget)
            switch try await GraphKitLink.approve(approval) {
            case let .returned(link): await finishRelink(link, approval)
            case let .closed(link): unconfirmed = (link, approval)
            }
        } catch GraphKitLink.Failure.cancelled {
            return
        } catch {
            action.error = error.localizedDescription
        }
    }

    private func finishRelink(_ link: GraphKitLink.Link, _ approval: GraphKitLink.Approval) async {
        linking = true
        defer { linking = false }
        do {
            let conn = try await GraphKitLink.complete(link, for: approval, env: env)
            guard await GraphKitLink.isBound(approval, env) else { return }
            onChange()
            if let settled = await applyAutoAdd(conn, approval) {
                action.notice = GraphKitLink.autoAddNote(settled, for: approval) ?? "Linked \(settled.label)."
            }
            guard await GraphKitLink.isBound(approval, env) else { return }
            await load()
        } catch GraphKitLink.Failure.workspaceChanged {
            return
        } catch {
            action.error = error.localizedDescription
        }
    }

    /// Settles auto-add on the approval's choice, keeping a failure with a bound retry; returns the account, or nil if unsettled.
    @discardableResult
    private func applyAutoAdd(_ conn: VendorConnection, _ approval: GraphKitLink.Approval) async -> VendorConnection? {
        do {
            let updated = try await GraphKitLink.applyAutoAdd(to: conn, for: approval, env: env)
            if updated.autoAdd != conn.autoAdd {
                onChange()
                await load()
            }
            return updated
        } catch GraphKitLink.Failure.workspaceChanged {
            return nil
        } catch {
            guard await GraphKitLink.isBound(approval, env) else { return nil }
            autoAddRetry = (conn, approval, GraphKitLink.autoAddFailure(approval.autoAdd, actual: conn.autoAdd, error: error))
            return nil
        }
    }

    private func setAutoAdd(_ enabled: Bool) {
        action.run({
            let result = try await env.api.change(.put, "emails/vendors/\(connection.id)/auto-add", ["enabled": .bool(enabled)])
            if !result.record.isEmpty { record = result.record }
            onChange()
        }, in: env.session.currentOrgID)
    }

    private struct FollowKey: Equatable {
        var owner: WorkspaceOwner?
        var foreground: Bool
        var allowed: Bool
        var generation: Int
    }

    private var followKey: FollowKey {
        FollowKey(owner: env.session.workspaceOwner, foreground: scenePhase == .active,
                  allowed: canAct, generation: followGeneration)
    }

    /// Statuses that end a mailbox's reconnect; anything else, known or not, is still open.
    private static func open(_ rows: [WorkspaceDocument]?) -> Bool {
        rows?.contains { !["connected", "failed"].contains($0.text("status")) } == true
    }

    /// Follows the reconnect while this screen is in front and the member may read it; bounded in time and in failures.
    private func follow(_ key: FollowKey) async {
        guard key.foreground, key.allowed, let owner = key.owner, followStopped == nil else { return }
        let began = Date()
        var failures = 0
        var delay: Double = 4
        while !Task.isCancelled, Self.open(reconnects) {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, env.session.workspaceOwner == owner, canAct else { return }
            if Date().timeIntervalSince(began) > 15 * 60 {
                followStopped = "Still in progress. Refresh to check again."
                return
            }
            switch await readReconnects(owner) {
            case .read:
                failures = 0
                delay = min(delay * 1.5, 30)
            case .refused(let message):
                followStopped = message
                return
            case .failed(let message):
                failures += 1
                if failures >= 3 {
                    followStopped = "Couldn't check the reconnect: \(message)"
                    return
                }
            case .cancelled:
                return
            }
        }
    }

    /// One read on request, then following starts again from it.
    private func refreshReconnects() {
        followStopped = nil
        Task {
            guard let owner = env.session.workspaceOwner, canAct else { return }
            await readOnce(owner)
        }
    }

    private func readOnce(_ owner: WorkspaceOwner) async {
        switch await readReconnects(owner) {
        case let .refused(message): followStopped = message
        case let .failed(message): followStopped = "Couldn't check the reconnect: \(message)"
        case .read, .cancelled: break
        }
        followGeneration += 1
    }

    private func load() async {
        let owner = env.session.workspaceOwner
        do {
            let list: List_ = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("emails/vendors") }
            guard env.session.workspaceOwner == owner else { return }
            guard let found = list.data.first(where: { $0.recordID == connection.id }) else {
                issue = "This vendor account is no longer in the workspace."
                return
            }
            record = found
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard env.session.workspaceOwner == owner else { return }
            issue = error.localizedDescription
        }
        if let owner, canAct {
            followStopped = nil
            await readOnce(owner)
        }
    }

    private enum ReadOutcome {
        case read
        case refused(String)
        case failed(String)
        case cancelled
    }

    /// One read of the reconnect, bound to the member and workspace on screen. A refusal clears what was shown.
    private func readReconnects(_ owner: WorkspaceOwner) async -> ReadOutcome {
        do {
            let result: List_ = try await WorkspaceContext.$owner.withValue(owner) {
                try await env.api.get("emails/vendors/\(connection.id)/reconnect")
            }
            guard env.session.workspaceOwner == owner else { return .cancelled }
            reconnects = result.data
            return .read
        } catch is CancellationError {
            return .cancelled
        } catch let scope as RequestScopeError {
            return scope == .workspaceChanged || scope == .signedOut || scope == .serverChanged ? .cancelled : .failed(scope.localizedDescription)
        } catch {
            if case let APIError.server(status, _) = error, status == 403 || status == 404 {
                reconnects = nil
                return .refused(status == 403 ? "Your role can't check this reconnect any more." : "This vendor account is no longer in the workspace.")
            }
            return .failed(error.localizedDescription)
        }
    }
}

/// Replaces a vendor account's key. The key is checked with the vendor before it is kept, and is never shown again.
private struct MailboxVendorKeyForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let connectionID: String
    let vendor: String
    let saved: () -> Void
    @State private var fields: [VendorField]?
    @State private var values: [String: String] = [:]
    @State private var issue: String?

    private struct Catalog: Decodable { var data: [VendorCatalogEntry] }

    private var valid: Bool {
        guard let fields, !fields.isEmpty else { return false }
        return fields.allSatisfy { !$0.required || !(values[$0.key] ?? "").trimmedField.isEmpty }
    }

    var body: some View {
        WorkspaceEditor("Replace the key", submit: "Save", valid: valid) {
            let trimmed = values.mapValues(\.trimmedField).filter { !$0.value.isEmpty }
            _ = try await env.api.patch("emails/vendors/\(connectionID)", body: UpdateVendorBody(fields: trimmed)) as WorkspaceValue
            values = [:]
            saved()
        } content: {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            }
            if let fields {
                Section {
                    ForEach(fields, id: \.key) { field in
                        let binding = Binding(get: { values[field.key] ?? "" }, set: { values[field.key] = $0 })
                        if field.secret {
                            SecureField(field.label + (field.required ? "" : " (optional)"), text: binding)
                        } else {
                            TextField(field.label + (field.required ? "" : " (optional)"), text: binding)
                        }
                    }
                } footer: {
                    Text(fields.compactMap(\.help).first ?? "Warmbly checks the key with the vendor before keeping it, and never shows it again.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else if issue == nil {
                ProgressView()
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task {
            do {
                let catalog: Catalog = try await env.api.get("emails/vendors/catalog")
                fields = catalog.data.first { $0.id == vendor }?.fields ?? []
                if fields?.isEmpty == true { issue = "This vendor takes no key here." }
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

// MARK: - Picking a vendor's mailboxes

/// Picks and imports a vendor account's mailboxes; works only inside `organizationID`, elsewhere it offers the switch.
struct MailboxVendorImportView: View {
    let connectionID: String
    let organizationID: String

    @Environment(AppEnvironment.self) private var env
    @State private var boxes: [WorkspaceDocument]?
    @State private var issue: String?
    @State private var picked: Set<String> = []
    @State private var search = ""
    @State private var onExisting = "update"
    @State private var defaults = MailboxImportDefaults()
    @State private var action = WorkspaceAction()
    @State private var confirming = false
    @State private var started: StartedImport?
    @State private var switching = false
    /// The import the member confirmed, kept while its outcome is unknown.
    @State private var pending: MailboxImportIntent?
    /// Tracking and redirect choices for the picked mailboxes' domains.
    @State private var domains = ImportDomainChoiceModel()
    /// What the open confirmation shows; only this is ever sent from it.
    @State private var review: ImportReview?

    /// An import as the screen would send it now: exact bytes and what they cover.
    private struct ImportRequest: Equatable {
        var path: String
        var body: Data
        var ids: [String]
        var settings: MailboxImportWarmup
        var chosen: MailboxImportDomainChoices
        var dnsLeft: Int
    }

    /// A shown confirmation, and who, where and under which sign-in it was shown.
    private struct ImportReview: Equatable {
        var request: ImportRequest
        var owner: WorkspaceOwner
        var origin: String
        var identity: Int
        var summary: String
    }

    private struct List_: Decodable { var data: [WorkspaceDocument] }
    struct StartedImport: Identifiable, Hashable { let id: String }

    private var here: Bool { env.session.currentOrgID == organizationID }
    private var membership: OrganizationMember? { env.session.memberships.first { $0.organizationID == organizationID } }

    var body: some View {
        Group {
            if !here {
                elsewhere
            } else if !env.session.canAct(.manageEmails) {
                ContentUnavailableView("You can't add mailboxes here", systemImage: "lock",
                                       description: Text("Adding mailboxes needs the Manage mailboxes permission in this workspace."))
            } else {
                picker
            }
        }
        .navigationTitle("Choose mailboxes")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $started) { MailboxImportDetailView(importID: $0.id) }
    }

    @ViewBuilder private var elsewhere: some View {
        if let membership {
            ContentUnavailableView {
                Label("Open \(membership.organization?.name ?? "the client's workspace")", systemImage: "arrow.left.arrow.right")
            } description: {
                Text("These mailboxes go into \(membership.organization?.name ?? "another workspace"). Switch to it to choose them.")
            } actions: {
                Button(switching ? "Switching…" : "Switch workspace") {
                    switching = true
                    Task {
                        defer { switching = false }
                        do { try await env.session.switchOrganization(organizationID) } catch { action.error = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(switching)
            }
            .workspaceAction(action)
        } else {
            ContentUnavailableView("Not available", systemImage: "lock",
                                   description: Text("You aren't a member of the workspace these mailboxes go into."))
        }
    }

    private var visible: [WorkspaceDocument] {
        let all = boxes ?? []
        let term = search.trimmedField
        guard !term.isEmpty else { return all }
        return all.filter {
            $0.text("email").localizedCaseInsensitiveContains(term) || $0.text("name").localizedCaseInsensitiveContains(term)
                || $0.text("domain").localizedCaseInsensitiveContains(term)
        }
    }

    private var picker: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await load() } }
                }
            }
            if let boxes {
                Section {
                    let fresh = visible.filter { !$0.flag("connected") && !$0.flag("admin") }.map(\.recordID)
                    if !fresh.isEmpty {
                        Button(fresh.allSatisfy(picked.contains) ? "Clear the new ones" : "Pick every new one (\(fresh.count))") {
                            if fresh.allSatisfy(picked.contains) { picked.subtract(fresh) } else { picked.formUnion(fresh) }
                        }
                        .frame(minHeight: 44)
                    }
                    if boxes.isEmpty {
                        Text("The vendor account has no mailboxes yet.").foregroundStyle(WTheme.inkSecondary)
                    }
                    ForEach(WorkspaceKeyedRow.key(visible)) { item in row(item.row) }
                } header: {
                    Text("\(picked.count) of \(boxes.count) picked")
                } footer: {
                    if let limit = MailboxImportLimits.selectionIssue(confirmedIDs.count) {
                        Text(limit).foregroundStyle(WTheme.negative)
                    }
                }

                Section {
                    Picker("If it's already connected", selection: $onExisting) {
                        Text("Update its password and settings").tag("update")
                        Text("Leave it as it is").tag("skip")
                    }
                    MailboxImportWarmupCard(defaults: defaults)
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } header: {
                    Text("Import settings")
                } footer: {
                    Text("Each password is read from the vendor as the mailbox connects; nothing is typed here.")
                }

                if !domains.usable.isEmpty {
                    Section {
                        ImportDomainChoicesCard(model: domains) { Task { await domains.retry(pickedDomains, api: env.api) } }
                            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                    } header: {
                        Text("Domains")
                    } footer: {
                        Text("Applied to each picked mailbox's domain as it connects. Nothing changes on a domain you leave out.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if boxes == nil, issue == nil { ProgressView() } }
        .searchable(text: $search, prompt: "Search mailboxes")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Import") { Task { await openReview() } }
                    .disabled(importIssue != nil || action.busy)
            }
        }
        .confirmationDialog("Import \(MailboxSourceText.mailboxes(review?.request.ids.count ?? 0))?", isPresented: $confirming,
                            titleVisibility: .visible, presenting: review) { shown in
            Button("Import") { Task { await startImport(shown) } }
            Button("Cancel", role: .cancel) {}
        } message: { shown in
            Text(shown.summary)
        }
        // A confirmation shown for one member or workspace never sends for another.
        .onChange(of: env.session.workspaceOwner) { _, _ in
            confirming = false
            review = nil
        }
        .workspaceAction(action)
        .task(id: env.session.currentOrgID) {
            picked = []
            await defaults.load(env)
            await load()
        }
        .task(id: domainKey) {
            // Waits for the picks to settle, then reads only domains not read yet.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await domains.load(pickedDomains, owner: env.session.workspaceOwner, source: "vendor:" + connectionID, api: env.api)
        }
        .refreshable { await load() }
    }

    private func row(_ box: WorkspaceDocument) -> some View {
        let id = box.recordID
        let on = picked.contains(id)
        let notes = [box.text("domain"), box.text("provider").workspaceLabel, box.text("workspace"),
                     box.flag("connected") ? "Already connected" : "", box.flag("authorizing") ? "Vendor still authorizing" : "",
                     box.flag("admin") ? "Domain admin, only imported if you pick it" : ""].filter { !$0.isEmpty }
        return Button {
            if on { picked.remove(id) } else { picked.insert(id) }
        } label: {
            HStack {
                WorkspaceRow(box.text("email"), notes.joined(separator: ", "))
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? WTheme.accentDeep : WTheme.inkTertiary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func load() async {
        guard here, let owner = env.session.workspaceOwner else { return }
        do {
            let list: List_ = try await env.api.get("emails/vendors/\(connectionID)/mailboxes")
            // Another member or workspace owns the screen now.
            guard env.session.workspaceOwner == owner else { return }
            boxes = list.data
            picked.formIntersection(Set(list.data.map(\.recordID)))
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard env.session.workspaceOwner == owner else { return }
            issue = error.localizedDescription
        }
    }

    /// The domains of the picked mailboxes the list still holds.
    private var pickedDomains: [String] {
        let ids = Set(confirmedIDs)
        return Set((boxes ?? []).filter { ids.contains($0.recordID) }.map { box in
            let domain = box.text("domain")
            return (domain.isEmpty ? String(box.text("email").split(separator: "@").last ?? "") : domain).lowercased()
        }).sorted()
    }

    private var domainKey: String { (env.session.currentOrgID ?? "") + "|" + pickedDomains.joined(separator: ",") }

    /// Why the import can't be confirmed yet, or nil.
    private var importIssue: String? {
        if confirmedIDs.isEmpty { return "Pick at least one mailbox." }
        if let limit = MailboxImportLimits.selectionIssue(confirmedIDs.count) { return limit }
        if !defaults.loaded { return "Loading your import choices." }
        if let issue = defaults.settings.issue { return issue }
        return domains.issue
    }

    /// Picked mailboxes the vendor's list still holds, so a row that left is never sent.
    private var confirmedIDs: [String] {
        let listed = Set((boxes ?? []).map(\.recordID))
        return picked.filter(listed.contains).sorted()
    }

    /// The import the screen would send now; throws why not. A pick the list no longer holds is cleared and refused, never dropped silently.
    private func importRequest(_ owner: WorkspaceOwner) throws -> ImportRequest {
        guard let boxes else { throw WorkspaceIssue("The vendor's mailboxes aren't loaded. Nothing was sent.") }
        let listed = Set(boxes.map(\.recordID))
        let gone = picked.subtracting(listed)
        if !gone.isEmpty {
            picked.formIntersection(listed)
            throw WorkspaceIssue("\(MailboxSourceText.mailboxes(gone.count)) you picked \(gone.count == 1 ? "is" : "are") no longer on the vendor account, so \(gone.count == 1 ? "it was" : "they were") cleared. Review the picks; nothing was sent.")
        }
        if let issue = importIssue { throw WorkspaceIssue(issue) }
        let source = "vendor:" + connectionID
        guard domains.covers(pickedDomains, owner: owner, source: source) else {
            throw WorkspaceIssue("Still reading the picked mailboxes' domains. Try again in a moment; nothing was sent.")
        }
        let ids = confirmedIDs
        let settings = defaults.settings.sendable
        // Only reviewed domains of mailboxes still picked, for this member, workspace and account.
        let current = domains.owner == owner && domains.source == source
        let reviewed = current ? domains.infos.filter { pickedDomains.contains($0.domain) } : []
        let chosen = domains.picks.options(reviewed)
        let body = MailboxVendorImportBody(mailboxIDs: ids, options: .init(onExisting: onExisting, settings: settings, domains: chosen))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(body) else { throw WorkspaceIssue("Nothing was sent.") }
        return ImportRequest(path: "emails/vendors/\(connectionID)/import", body: data, ids: ids, settings: settings,
                             chosen: chosen, dnsLeft: domains.picks.dnsFollowUps(reviewed))
    }

    /// Freezes what the confirmation shows, for this member, workspace, server and sign-in.
    private func openReview() async {
        guard here, env.session.canAct(.manageEmails), !action.busy, let owner = env.session.workspaceOwner, owner.orgID == organizationID else { return }
        let identity = await env.api.identity
        guard env.session.workspaceOwner == owner else { return }
        do {
            let request = try importRequest(owner)
            let existing = onExisting == "skip" ? "Mailboxes already here are left as they are." : "Mailboxes already here are updated."
            let summary = (["\(existing) New mailboxes count toward the workspace's mailbox allowance. They connect in the background."] + domains.summary).joined(separator: " ")
            review = ImportReview(request: request, owner: owner, origin: APIClient.originKey(), identity: identity, summary: summary)
            confirming = true
        } catch {
            action.error = error.localizedDescription
        }
    }

    /// Sends the reviewed import only while screen, scope and role still match exactly; an unchanged retry reuses its key.
    private func startImport(_ shown: ImportReview) async {
        review = nil
        guard !action.busy else { return }
        let identity = await env.api.identity
        guard here, env.session.canAct(.manageEmails), env.session.workspaceOwner == shown.owner,
              APIClient.originKey() == shown.origin, identity == shown.identity else {
            action.error = "Your sign-in, server, workspace or role changed since you reviewed this, so nothing was sent. Review it again here."
            return
        }
        do {
            guard try importRequest(shown.owner) == shown.request else {
                action.error = "The picks, their domain choices or the import settings changed since you reviewed them, so nothing was sent. Review and confirm again."
                return
            }
        } catch {
            action.error = error.localizedDescription
            return
        }
        let request = shown.request
        let ids = request.ids
        let settings = request.settings
        let chosen = request.chosen
        let followUps = request.dnsLeft
        let intent: MailboxImportIntent
        if let pending, pending.path == request.path, pending.owner == shown.owner, pending.body == request.body {
            intent = pending
        } else {
            intent = MailboxImportIntent(path: request.path, owner: shown.owner, body: request.body, key: UUID().uuidString)
        }
        pending = intent
        action.run({
            // Checked again before every send, including the one after a fresh sign-in.
            let current = await env.api.identity
            guard env.session.canAct(.manageEmails), env.session.workspaceOwner == shown.owner,
                  APIClient.originKey() == shown.origin, current == shown.identity else {
                throw WorkspaceIssue("Your sign-in, server, workspace or role changed, so nothing was sent. Review it again here.")
            }
            let job: MailboxImportJob
            do {
                job = try await intent.send(env.api)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if MailboxImportIntent.outcomeLost(error) {
                    if pending == intent { pending = nil }
                    throw MailboxImportIntent.Lost()
                }
                if MailboxImportIntent.unsettled(error) { throw MailboxImportIntent.Unsettled() }
                if pending == intent { pending = nil }
                throw error
            }
            if pending == intent { pending = nil }
            picked.subtract(ids)
            var notes: [String] = []
            if let note = await defaults.remember(env, sent: settings) { notes.append(note) }
            if let next = MailboxImportFollowUp.text(chosen, dnsLeft: followUps) { notes.append(next) }
            if !notes.isEmpty { action.notice = notes.joined(separator: " ") }
            started = StartedImport(id: job.id)
        }, in: organizationID)
    }
}

/// `POST /emails/vendors/:id/import`: the picked vendor mailboxes and the import's choices.
struct MailboxVendorImportBody: Encodable {
    struct Options: Encodable {
        var onExisting: String
        var settings: MailboxImportWarmup
        /// Reviewed per-domain choices; nil keeps the key out, so a request without them is unchanged.
        var trackingDomains: [String: String]? = nil
        var redirects: [String: String]? = nil

        init(onExisting: String, settings: MailboxImportWarmup, domains: MailboxImportDomainChoices = MailboxImportDomainChoices()) {
            self.onExisting = onExisting
            self.settings = settings
            trackingDomains = domains.trackingDomains.isEmpty ? nil : domains.trackingDomains
            redirects = domains.redirects.isEmpty ? nil : domains.redirects
        }

        enum CodingKeys: String, CodingKey {
            case settings, redirects
            case onExisting = "on_existing"
            case trackingDomains = "tracking_domains"
        }
    }

    var mailboxIDs: [String]
    var options: Options
    enum CodingKeys: String, CodingKey { case options; case mailboxIDs = "mailbox_ids" }
}
