import SwiftUI

// MARK: - Orders, read only

/// What the workspace bought and how far each order got. Nothing here charges or changes a charge.
struct StoreOrdersView: View {
    var body: some View {
        WorkspaceScreen("Orders", WorkspaceQuery("store/orders", query: ["limit": "25"])) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No orders yet.") { order in
                    if let id = AppLinkParser.uuid(order.recordID) {
                        NavigationLink {
                            StoreOrderDetailView(id: id)
                        } label: {
                            row(order)
                        }
                    } else {
                        row(order)
                    }
                }
            } footer: {
                Text("Shows what was bought and where each order is. Orders aren't placed in the app.")
            }
        }
        .storeWorkspaceBound()
    }

    private func row(_ order: WorkspaceDocument) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(StoreOrderText.title(order)).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                Spacer()
                StoreBadge(order.text("status"))
            }
            Text([StoreText.day(order.text("created_at")),
                  StoreOrderText.amount(order, order.int("charged_micros") > 0 ? "charged_micros" : "due_now_micros")]
                .joined(separator: " · "))
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

enum StoreOrderText {
    /// A micro-dollar amount the server sent as a number; an omitted or malformed one is never shown as $0.
    static func amount(_ order: WorkspaceDocument, _ key: String) -> String {
        guard case .number? = order[key] else { return "Not reported" }
        return StoreText.money(order.int(key))
    }

    static func title(_ order: WorkspaceDocument) -> String {
        let domains = order.rows("domains").map { $0.text("name") }.filter { !$0.isEmpty }
        let mailboxes = order.int("mailbox_count", order.rows("mailboxes").count)
        var parts: [String] = []
        if !domains.isEmpty { parts.append(domains.count > 2 ? "\(domains[0]) and \(domains.count - 1) more" : domains.joined(separator: ", ")) }
        if mailboxes > 0 { parts.append(StoreText.plural(mailboxes, "mailbox", "mailboxes")) }
        return parts.isEmpty ? "Order" : parts.joined(separator: " · ")
    }

    static func step(_ key: String) -> String {
        switch key {
        case "register": "Register the domain"
        case "dns": "Set up DNS"
        case "mail_auth": "Mail authentication"
        case "mailboxes": "Create mailboxes"
        case "delegation": "Connect to Warmbly"
        case "ready": "Ready"
        default: key.workspaceLabel
        }
    }
}

struct StoreOrderDetailView: View {
    let id: String

    var body: some View {
        if let id = AppLinkParser.uuid(id) {
            screen(id)
        } else {
            AppLinkUnavailable(title: "Order not found", message: "This link doesn't name an order.")
        }
    }

    private func screen(_ id: String) -> some View {
        // The order is the response root; amounts and links follow only a current read of exactly it.
        WorkspaceScreen("Order", WorkspaceQuery("store/orders/\(id)"), record: .root("order", id: id, presence: nil)) { page, _ in
            let order = page.root
            Section {
                LabeledContent("Status") { StoreBadge(order.text("status")) }
                LabeledContent("Placed", value: StoreText.moment(order.text("created_at")))
                if !order.text("completed_at").isEmpty { LabeledContent("Finished", value: StoreText.moment(order.text("completed_at"))) }
            }
            let steps = order.rows("steps")
            if !steps.isEmpty {
                Section("Progress") {
                    ForEach(WorkspaceKeyedRow.key(steps)) { item in
                        let step = item.row
                        HStack {
                            Image(systemName: Self.symbol(step.text("status")))
                                .foregroundStyle(StoreText.tone(step.text("status")))
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(StoreOrderText.step(step.text("key"))).foregroundStyle(WTheme.ink)
                                if !step.text("at").isEmpty {
                                    Text(StoreText.moment(step.text("at"))).font(.caption).foregroundStyle(WTheme.inkSecondary)
                                }
                            }
                            Spacer()
                            Text(step.text("status").workspaceLabel).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Section {
                LabeledContent("Due at checkout", value: StoreOrderText.amount(order, "due_now_micros"))
                LabeledContent("Charged", value: StoreOrderText.amount(order, "charged_micros"))
                if order.int("refunded_micros") > 0 { LabeledContent("Refunded", value: StoreText.money(order.int("refunded_micros"))) }
                if order.int("recurring_monthly_micros") > 0 {
                    LabeledContent("Then monthly", value: StoreText.money(order.int("recurring_monthly_micros")))
                }
                if order.int("after_first_year_increase_micros") > 0 {
                    LabeledContent("Added after the first year", value: StoreText.money(order.int("after_first_year_increase_micros")) + " a month")
                }
            } header: {
                Text("Amounts")
            } footer: {
                Text("Read only in the app.")
            }
            let domains = order.rows("domains")
            if !domains.isEmpty {
                Section("Domains") {
                    ForEach(WorkspaceKeyedRow.key(domains)) { item in
                        let label = HStack {
                            Text(item.row.text("name")).foregroundStyle(WTheme.ink)
                            Spacer()
                            StoreBadge(item.row.text("status"))
                        }
                        if let domainID = AppLinkParser.uuid(item.row.recordID) {
                            NavigationLink {
                                StoreDomainDetailView(id: domainID, name: item.row.text("name"))
                            } label: {
                                label
                            }
                        } else {
                            label
                        }
                    }
                }
            }
            let mailboxes = order.rows("mailboxes")
            if !mailboxes.isEmpty {
                Section("Mailboxes") {
                    ForEach(WorkspaceKeyedRow.key(mailboxes)) { item in
                        NavigationLink {
                            StoreMailboxDetailView(mailbox: item.row, photos: false)
                        } label: {
                            HStack {
                                Text(item.row.text("email")).foregroundStyle(WTheme.ink).lineLimit(1)
                                Spacer()
                                StoreBadge(StoreMailboxDetailView.state(item.row), color: StoreMailboxDetailView.stateTone(item.row))
                            }
                        }
                    }
                }
            }
        }
        .storeWorkspaceBound()
    }

    static func symbol(_ status: String) -> String {
        switch status {
        case "done": "checkmark.circle.fill"
        case "failed": "xmark.circle.fill"
        case "running": "arrow.triangle.2.circlepath"
        case "skipped": "minus.circle"
        default: "circle"
        }
    }
}

// MARK: - Cloudflare accounts

/// The workspace's Cloudflare accounts, where Warmbly writes a connected domain's records. Nothing here is charged.
struct StoreCloudflareAccountsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var addingToken = false
    @State private var phase = Phase.idle
    @State private var result: Outcome?
    @State private var task: Task<Void, Never>?
    @State private var runID = 0
    /// Nil until known: whether Cloudflare's page can come back to the app on its own.
    @State private var returnsHere: Bool?

    private enum Phase: Equatable { case idle, starting, waiting, checking }

    private struct Outcome: Equatable {
        let text: String
        let symbol: String
        let color: Color
    }

    var body: some View {
        let manage = StoreAccess(env.session).manage
        WorkspaceScreen("Cloudflare accounts", WorkspaceQuery("store/cloudflare-accounts")) {
            Section {
                Button {
                    signIn()
                } label: {
                    HStack {
                        Label("Sign in with Cloudflare", systemImage: "person.badge.key")
                        if phase != .idle { Spacer(); ProgressView() }
                    }
                }
                .disabled(!manage || phase != .idle)
                .frame(minHeight: 44)
                Button("Connect with an API token", systemImage: "key") { addingToken = true }
                    .disabled(!manage || phase != .idle)
                    .frame(minHeight: 44)
            } footer: {
                Text(footer(manage))
            }
            if let result {
                Section { StoreNotice(text: result.text, symbol: result.symbol, color: result.color) }
            }
        } content: { page, _ in
            Section("Connected") {
                WorkspaceRows(page.rows, empty: "No Cloudflare account connected.") { account in
                    HStack {
                        WorkspaceRow(account.text("account_name", "Cloudflare account"),
                                     [account.text("kind") == "oauth" ? "Signed in" : "API token",
                                      "Added \(StoreText.day(account.text("created_at")))"].joined(separator: " · "),
                                     symbol: "cloud.bolt", color: WTheme.warning)
                        StoreBadge(account.text("status"))
                    }
                }
            }
            if !page.rows.isEmpty, manage {
                Section {
                    ForEach(WorkspaceKeyedRow.key(page.rows)) { item in
                        WorkspaceButton("Disconnect \(item.row.text("account_name", "account"))", symbol: "trash", destructive: true,
                                        confirmation: "Disconnect \(item.row.text("account_name", "this Cloudflare account"))? A domain still connected through it has to be removed or moved first.") {
                            _ = try await env.api.change(.delete, "store/cloudflare-accounts/\(item.row.recordID)")
                        }
                    }
                } footer: {
                    Text("Records Warmbly already wrote stay in Cloudflare.")
                }
            }
        }
        .sheet(isPresented: $addingToken) {
            NavigationStack { CloudflareTokenView() }
        }
        // Another member, workspace, server or role: the sign-in stops and its answer is never shown here.
        .onChange(of: StoreFlowScope.key(env.session)) {
            stop()
            result = nil
            addingToken = false
        }
        .task { returnsHere = await WorkspaceOAuth.dashboardHost() != nil }
        .storeWorkspaceBound()
    }

    private func footer(_ manage: Bool) -> String {
        guard manage else { return "Connecting a Cloudflare account needs permission to manage mailboxes." }
        var text = "Warmbly only writes the records mail needs in the zones you connect."
        if phase == .waiting, returnsHere == false { text += " " + StoreProviderSheet.selfHostClose }
        return text
    }

    private func stop() {
        task?.cancel()
        task = nil
        runID += 1
        phase = .idle
    }

    private func signIn() {
        guard StoreAccess(env.session).manage, phase == .idle else { return }
        runID += 1
        let mine = runID
        phase = .starting
        result = nil
        task = Task {
            guard let scope = await StoreFlowScope.current(env) else {
                return finish(mine, Outcome(text: StoreFlowScope.changed.localizedDescription, symbol: "lock", color: WTheme.negative))
            }
            do {
                // What was there before, so only an account this sign-in added counts as its result.
                let before = try await scope.run { try await WorkspaceQuery("store/cloudflare-accounts").fetchAll(env.api) }
                let start = try await scope.run {
                    try await env.api.change(.post, "store/cloudflare-accounts/sign-in", ["return_to": .string(Self.returnPath)]).record
                }
                guard let url = StoreProviderSheet.trusted(start.text("authorize_url")) else {
                    throw WorkspaceIssue("Cloudflare didn't return a sign-in page. Connect with an API token instead.")
                }
                let host = await WorkspaceOAuth.dashboardHost()
                guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
                phase = .waiting
                let ending = try await StoreProviderSheet.present(url, returnHost: host, path: Self.returnPath)
                guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
                phase = .checking
                let after = try await scope.run { try await WorkspaceQuery("store/cloudflare-accounts").fetchAll(env.api) }
                guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
                let known = Set(before.map(\.recordID))
                let added = StoreCloudflareAccountPicker.usable(after).filter { !known.contains($0.recordID) }
                finish(mine, Self.outcome(ending, host: host, added: added))
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
            } catch is CancellationError {
                return
            } catch let failure as APIError where failure.code == "cloudflare_sign_in_unavailable" {
                finish(mine, Outcome(text: "Signing in with Cloudflare isn't available right now. Connect with an API token instead.",
                                     symbol: "key", color: WTheme.warning))
            } catch {
                finish(mine, Outcome(text: error.localizedDescription, symbol: "exclamationmark.triangle", color: WTheme.negative))
            }
        }
    }

    private func finish(_ mine: Int, _ outcome: Outcome) {
        guard mine == runID else { return }
        result = outcome
        phase = .idle
        task = nil
    }

    /// Cloudflare's answer from the return page plus the accounts list now; a close is never success and new accounts are reported as seen.
    private static func outcome(_ ending: StoreProviderSheet.Ending, host: String?, added: [WorkspaceDocument]) -> Outcome {
        let seen = added.isEmpty ? nil
            : "Now connected: \(added.map { $0.text("account_name", "Cloudflare account") }.joined(separator: ", ")). Pick it when you connect a domain."
        let answer: Outcome
        var finished = false
        switch ending {
        case .closed, .expired:
            answer = Outcome(text: "The sign-in was closed before it came back here, so the app can't tell how it ended.",
                             symbol: "questionmark.circle", color: WTheme.inkSecondary)
        case let .returned(back):
            let fields = host.flatMap {
                StoreProviderSheet.returnFields(back, host: $0, path: returnPath, keys: ["dns_connection", "dns_connection_error"])
            }
            let error = fields?["dns_connection_error"] ?? ""
            let connection = fields?["dns_connection"] ?? ""
            if fields == nil || (!error.isEmpty && !connection.isEmpty) {
                answer = Outcome(text: "The page came back to an unexpected address, so nothing is read from it.",
                                 symbol: "exclamationmark.triangle", color: WTheme.warning)
            } else if !error.isEmpty {
                answer = Outcome(text: signInError(error), symbol: "exclamationmark.triangle", color: WTheme.negative)
            } else if !connection.isEmpty {
                finished = true
                answer = Outcome(text: "Cloudflare finished the sign-in.", symbol: "checkmark.circle", color: WTheme.inkSecondary)
            } else {
                answer = Outcome(text: "Cloudflare came back without an answer.", symbol: "questionmark.circle", color: WTheme.inkSecondary)
            }
        }
        if let seen {
            return Outcome(text: answer.text + " " + seen, symbol: "checkmark.circle", color: WTheme.positive)
        }
        let none = finished
            ? "No new account shows yet; if that account was already connected, nothing changed."
            : "No new Cloudflare account shows yet."
        return Outcome(text: answer.text + " " + none, symbol: answer.symbol, color: answer.color)
    }

    /// Cloudflare's reason codes, in the dashboard's words; anything else reads as an unfinished sign-in.
    private static func signInError(_ code: String) -> String {
        switch code {
        case "access_denied": "Cloudflare access was not granted. Try again, or connect with an API token."
        case "unavailable": "Signing in with Cloudflare is not available right now. Connect with an API token instead."
        default: "Cloudflare did not finish the sign-in. Try again, or connect with an API token."
        }
    }

    /// Cloudflare returns the browser to this dashboard page; the app catches it where it is linked to the dashboard.
    static let returnPath = "/app/emails/domains"
}

private struct CloudflareTokenView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""

    var body: some View {
        WorkspaceEditor("API token", submit: "Connect", valid: !token.trimmedField.isEmpty && token.count <= 512) {
            _ = try await env.api.change(.post, "store/cloudflare-accounts", ["api_token": .string(token.trimmedField)])
            token = ""
        } content: {
            Section {
                SecureField("Cloudflare API token", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .privacySensitive()
            } footer: {
                Text("Create it in Cloudflare from the \"Edit zone DNS\" template with Zone: Read and DNS: Edit. Warmbly keeps it on the server and never shows it again.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .storeWorkspaceBound()
    }
}
