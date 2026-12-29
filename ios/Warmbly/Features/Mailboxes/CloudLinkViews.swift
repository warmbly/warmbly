import SwiftUI

// MARK: - Self-hosted: this server's link to Warmbly Cloud

/// Self-hosted Cloud connection: Manage mailboxes picks what warms; disconnect and adopt need an MFA-verified admin; billing is read only.
struct CloudLinkView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var action = WorkspaceAction()
    @State private var sheet = StoreWebSheet()

    var body: some View {
        WorkspaceScreen("Warmbly Cloud", WorkspaceQuery("cloud-link")) { page, _ in
            let status = page.root
            let link = status.object("link")
            let plan = CloudPlanFacts(status: status)
            if !status.flag("connected"), !status.flag("legacy_connected") {
                Section {
                    StoreNotice(text: "This workspace isn't linked to Warmbly Cloud. Warmbly Cloud no longer accepts new links from self-hosted servers, so an existing link is the only one there is.",
                                symbol: "cloud")
                }
            } else {
                connection(status, link)
                if !status.object("info").object("plan").isEmpty { CloudPlanSection(plan: status.object("info").object("plan")) }
                mailboxes(plan)
                disconnect(status, link)
            }
        }
        .workspaceAction(action)
        .storeWorkspaceBound()
    }

    @ViewBuilder private func connection(_ status: WorkspaceDocument, _ link: WorkspaceDocument) -> some View {
        Section {
            LabeledContent("Cloud workspace", value: link.text("organization_name", "Warmbly Cloud"))
            LabeledContent("Reachable") {
                StoreBadge(status.flag("reachable") ? "Yes" : "No", color: status.flag("reachable") ? WTheme.positive : WTheme.negative)
            }
            if !status.text("error").isEmpty { StoreNotice(text: status.text("error"), symbol: "exclamationmark.triangle", color: WTheme.warning) }
            if !link.text("connected_at").isEmpty { LabeledContent("Connected", value: StoreText.day(link.text("connected_at"))) }
            if !link.text("last_synced_at").isEmpty { LabeledContent("Last synced", value: StoreText.moment(link.text("last_synced_at"))) }
            if !link.text("last_error").isEmpty { StoreNotice(text: link.text("last_error"), symbol: "exclamationmark.triangle", color: WTheme.warning) }
            if link.flag("disconnect_pending") {
                StoreNotice(text: "A disconnect is still finishing on this connection.", symbol: "hourglass", color: WTheme.warning)
            }
            if Self.serverWide(status) {
                StoreNotice(text: "This is a server-wide connection shared by every workspace on this server.", symbol: "server.rack")
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("Warmbly Cloud no longer accepts new links, so a connection that's removed can't be made again.")
        }
    }

    @ViewBuilder private func mailboxes(_ plan: CloudPlanFacts) -> some View {
        let canManage = env.session.canAct(.manageEmails)
        let access = env.session.cloudOperator
        Section {
            NavigationLink {
                CloudLinkMailboxesView()
            } label: {
                WorkspaceRow("Mailboxes", "Enroll, pause and tune what warms in Cloud", symbol: "envelope.badge", color: WTheme.positive)
            }
            if canManage {
                signInButton("gmail", "Google", plan)
                signInButton("outlook", "Microsoft", plan)
                if let refusal = plan.refusal {
                    StoreNotice(text: refusal, symbol: "exclamationmark.circle", color: WTheme.warning)
                }
            } else {
                StoreNotice(text: env.session.workspaceWritable
                    ? "Adding mailboxes through Cloud needs the Manage mailboxes permission in this workspace."
                    : "Your partner paused this workspace, so no mailbox can be added.", symbol: "lock")
            }
            if access.allowed, canManage {
                NavigationLink {
                    CloudWorkspaceMailboxesView()
                } label: {
                    WorkspaceRow("Mailboxes on the Cloud workspace", "Bring in mailboxes already connected there", symbol: "tray.and.arrow.down", color: WTheme.accentDeep)
                }
            } else {
                StoreNotice(text: "Mailboxes already connected on the Cloud workspace are brought in by an administrator of this server. \(access.allowed ? "It also needs Manage mailboxes here." : access.explanation)",
                            symbol: "lock")
            }
        } header: {
            Text("Mailboxes")
        } footer: {
            Text("Enrolling moves a mailbox's warmup from this server to Warmbly Cloud. Bringing in a Cloud mailbox connects one Cloud already warms. Either way, campaigns keep sending from this server.")
        }
    }

    private func signInButton(_ provider: String, _ name: String, _ plan: CloudPlanFacts) -> some View {
        WorkspaceButton("Sign in a \(name) mailbox through Cloud", symbol: "plus.circle",
                        confirmation: "Sign in a \(name) mailbox through Warmbly Cloud? Cloud holds its sign-in and runs disclosed automated warmup sending and receiving for it, including spam rescue, reads, importance and stars or flags where supported. That isn't organic engagement and doesn't guarantee better placement. \(plan.addingLine)") {
            guard env.session.canAct(.manageEmails) else { throw WorkspaceIssue("You can no longer add mailboxes in this workspace.") }
            try await signIn(provider)
        }
        .disabled(plan.refusal != nil)
    }

    @ViewBuilder private func disconnect(_ status: WorkspaceDocument, _ link: WorkspaceDocument) -> some View {
        let access = env.session.cloudOperator
        let expected = Self.linkKey(status)
        let serverWide = Self.serverWide(status)
        Section {
            if !access.allowed {
                StoreNotice(text: access.explanation, symbol: "lock")
            } else if !env.session.workspaceWritable {
                StoreNotice(text: "Your partner paused this workspace, so its Cloud connection can't be changed.", symbol: "lock")
            } else {
                if status.flag("connected") {
                    WorkspaceButton(serverWide ? "Disconnect this server, all workspaces" : "Disconnect this workspace",
                                    symbol: "bolt.slash", destructive: true,
                                    confirmation: serverWide
                                        ? "Disconnect this server from Warmbly Cloud? Mailboxes and redirects using this connection across every workspace on this server stop using Cloud, and its managed mailbox mirrors are removed. Warmbly Cloud no longer accepts new links, so it can't be connected again."
                                        : "Disconnect this workspace from Warmbly Cloud? Mailboxes and redirects using this connection stop using Cloud, and its managed mailbox mirrors are removed. Other workspaces aren't affected. Warmbly Cloud no longer accepts new links, so it can't be connected again.") {
                        try await disconnect(legacy: serverWide, expected: expected)
                    }
                }
                if status.flag("legacy_connected"), !serverWide {
                    WorkspaceButton("Disconnect the shared server connection", symbol: "bolt.slash", destructive: true,
                                    confirmation: "Disconnect the shared server connection? Mailboxes and redirects using it across every workspace on this server stop using Cloud, and its managed mailbox mirrors are removed. This workspace's own connection isn't affected. It can't be connected again.") {
                        try await disconnect(legacy: true, expected: expected)
                    }
                }
            }
        } header: {
            Text("Disconnect")
        } footer: {
            Text(serverWide || status.flag("legacy_connected")
                 ? "A server-wide connection is shared by every workspace here. Needs an administrator of this server signed in with two-factor authentication."
                 : "Needs an administrator of this server signed in with two-factor authentication.")
        }
    }

    /// A connection with no workspace of its own is the older server-wide one.
    private static func serverWide(_ status: WorkspaceDocument) -> Bool {
        status.flag("connected") && status.object("link").text("organization_id").isEmpty
    }

    /// What a disconnect was confirmed against; a different link on a fresh read stops it.
    private static func linkKey(_ status: WorkspaceDocument) -> String {
        let link = status.object("link")
        return [status.flag("connected") ? "1" : "0", status.flag("legacy_connected") ? "1" : "0",
                link.text("instance_id"), link.text("organization_id")].joined(separator: "|")
    }

    private func disconnect(legacy: Bool, expected: String) async throws {
        let access = env.session.cloudOperator
        guard access.allowed else { throw WorkspaceIssue(access.explanation) }
        do {
            let fresh: WorkspaceValue = try await env.api.get("cloud-link")
            guard Self.linkKey(fresh.record) == expected else {
                throw WorkspaceIssue("The Cloud connection changed since this page loaded, so nothing was disconnected. Review it again.")
            }
            // A server-wide link is only reachable through `legacy`; without it the server refuses.
            let query: [String: String?] = legacy ? ["legacy": "true"] : [:]
            _ = try await env.api.change(.delete, "cloud-link", query: query)
        } catch {
            if let refusal = CloudOperatorAccess.refusal(error) { throw WorkspaceIssue(refusal) }
            if let failure = error as? APIError, CloudLinkMailboxDetailView.uncertain(failure) {
                throw WorkspaceIssue("No clear answer arrived, so the disconnect may have gone through. Pull to refresh and check before trying again.")
            }
            throw error
        }
    }

    /// Google or Microsoft consent on Cloud's app; the page ends on this server's dashboard, so on close the server is asked if it signed in.
    private func signIn(_ provider: String) async throws {
        let start = try await env.api.change(.post, "cloud-link/oauth/start", ["provider": .string(provider)]).record
        guard let url = URL(string: start.text("url")), url.scheme == "https", !start.text("session").isEmpty else {
            throw WorkspaceIssue("Warmbly Cloud didn't return a sign-in page. Try again.")
        }
        let ending = try await sheet.run(url, returnHost: await WorkspaceOAuth.dashboardHost(), path: "/cloud-oauth/done")
        if case .returned(let back) = ending {
            let fields = StoreWebSheet.query(back)
            if fields["status"] != "ok" {
                throw WorkspaceIssue(fields["message"].flatMap { $0.isEmpty ? nil : $0 } ?? "The sign-in didn't finish. Try again.")
            }
        }
        do {
            let account = try await env.api.change(.post, "cloud-link/oauth/finish", ["session": .string(start.text("session"))]).record
            action.notice = "\(account.text("email", "The mailbox")) is connected and warms in Warmbly Cloud."
        } catch let failure as APIError where failure.code != "reauth_required" {
            if case .closed = ending { throw WorkspaceIssue("The sign-in didn't finish. When the page says the mailbox is signed in, close it.") }
            throw failure
        }
    }
}

private struct CloudPlanSection: View {
    let plan: WorkspaceDocument

    var body: some View {
        let facts = CloudPlanFacts(status: ["info": .object(["plan": .object(plan)])])
        Section {
            switch plan.text("tier") {
            case "paid": LabeledContent("Pool", value: "Regular pool")
            case "free": LabeledContent("Pool", value: "Free pool")
            default: EmptyView()
            }
            if let enrolled = facts.enrolled {
                LabeledContent("Mailboxes", value: facts.limit.map { "\(enrolled) of \($0)" } ?? "\(enrolled), no limit")
            }
            if case .number? = plan["warming"] { LabeledContent("Warming now", value: plan.int("warming").formatted()) }
            if plan.flag("subscription_required") {
                StoreNotice(text: "Mailboxes already in Warmbly Cloud keep warming. New ones can't be added until the Cloud workspace has a paid plan, which is chosen on Warmbly Cloud.",
                            symbol: "exclamationmark.circle", color: WTheme.warning)
            } else if facts.full {
                StoreNotice(text: "Every mailbox slot on the Cloud workspace's plan is in use, so Cloud may refuse new ones.",
                            symbol: "exclamationmark.circle", color: WTheme.warning)
            }
            if case .bool(false)? = plan["warmup_entitled"] {
                StoreNotice(text: "The Cloud workspace's plan doesn't include warmup.", symbol: "exclamationmark.circle", color: WTheme.warning)
            }
        } header: {
            Text("Plan")
        } footer: {
            Text("Billed on the Warmbly Cloud workspace. Read only here.")
        }
    }
}

// MARK: Mailboxes

struct CloudLinkMailboxesView: View {
    var body: some View {
        WorkspaceScreen("Cloud mailboxes", WorkspaceQuery("cloud-link/mailboxes")) { page, _ in
            let enrolled = page.rows.filter { $0.flag("enrolled") }
            let others = page.rows.filter { !$0.flag("enrolled") }
            Section("In Warmbly Cloud") {
                WorkspaceRows(enrolled, empty: "No mailbox is enrolled yet.") { row in
                    NavigationLink { CloudLinkMailboxDetailView(row: row) } label: { CloudMailboxRow(row: row) }
                }
            }
            Section("On this server") {
                WorkspaceRows(others, empty: "Every mailbox is enrolled.") { row in
                    NavigationLink { CloudLinkMailboxDetailView(row: row) } label: { CloudMailboxRow(row: row) }
                }
            }
        }
        .storeWorkspaceBound()
    }
}

private struct CloudMailboxRow: View {
    let row: WorkspaceDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.text("email")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                Spacer()
                StoreBadge(CloudLinkMailboxDetailView.state(row), color: CloudLinkMailboxDetailView.stateTone(row))
            }
            Text([StoreText.provider(row.text("provider")), row.flag("managed") ? "Signed in through Cloud" : ""]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct CloudLinkMailboxDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    /// Fixed when opened; a refresh never moves this screen to another mailbox.
    private let id: String
    @State private var row: WorkspaceDocument
    @State private var status: WorkspaceDocument?
    @State private var editingParticipation = false
    /// Set when the mailbox can no longer be read here; nothing read earlier stays on screen.
    @State private var lost: String?
    /// The address an enrollment conflict found on Cloud, for the picker.
    @State private var adoptAddress: String?

    init(row: WorkspaceDocument) {
        id = row.recordID
        _row = State(initialValue: row)
    }

    private var cloud: WorkspaceDocument { row.object("cloud") }
    private var activity: CloudWarmupActivity { CloudWarmupActivity(row) }
    private var plan: CloudPlanFacts { CloudPlanFacts(status: status ?? [:]) }

    /// Only an app-password mailbox can be enrolled as it is; one signed in on this server's own Google or Microsoft app can't be refreshed by Cloud.
    private var enrollable: Bool { row.text("provider") == "smtp_imap" }

    var body: some View {
        List {
            if let lost {
                Section { StoreNotice(text: lost, symbol: "exclamationmark.triangle", color: WTheme.warning) }
            } else {
                summary
                if row.flag("enrolled") { standing }
                actions
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(lost == nil ? row.text("email") : "Cloud mailbox")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refresh() }
        .task(id: env.session.workspaceOwner) { await loadStatus() }
        .sheet(isPresented: $editingParticipation) {
            NavigationStack {
                CloudParticipationEditor(id: id, current: cloud.object("participation"),
                                         check: { [expected = Self.signature(row)] in _ = try await current(expected) }) { row = $0 }
            }
        }
        .sheet(item: Binding(get: { adoptAddress.map(CloudAddress.init) }, set: { adoptAddress = $0?.email }),
               onDismiss: { Task { await refresh() } }) { address in
            NavigationStack {
                CloudMailboxPickerView(address: address.email)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { adoptAddress = nil } } }
            }
        }
        .storeWorkspaceBound()
    }

    @ViewBuilder private var summary: some View {
        Section {
            LabeledContent("Address") { Text(row.text("email")).textSelection(.enabled) }
            LabeledContent("Provider", value: StoreText.provider(row.text("provider")))
            LabeledContent("State") { StoreBadge(Self.state(row), color: Self.stateTone(row)) }
            if !row.text("enrolled_at").isEmpty { LabeledContent("Enrolled", value: StoreText.day(row.text("enrolled_at"))) }
            switch activity {
            case .needsCredential:
                StoreNotice(text: "Cloud keeps this mailbox out of warmup until it holds its credential, which never left this server.",
                            symbol: "server.rack", color: WTheme.warning)
            case .connecting:
                StoreNotice(text: "Its enrollment is still finishing. Changes wait until it does.", symbol: "hourglass", color: WTheme.warning)
            case .removing:
                StoreNotice(text: "Its removal from Cloud is still finishing. Changes wait until it does.", symbol: "hourglass", color: WTheme.warning)
            case .unreported:
                StoreNotice(text: "Warmbly Cloud didn't report this mailbox just now, so its activity isn't shown and pausing waits. Pull to check again.",
                            symbol: "wifi.exclamationmark", color: WTheme.warning)
            case .inactive:
                StoreNotice(text: "The mailbox is off on Warmbly Cloud, so nothing is sent or received for its warmup there.", symbol: "moon", color: WTheme.warning)
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var standing: some View {
        if !cloud.isEmpty {
            Section("Warmup in Cloud") {
                LabeledContent("Running") { StoreBadge(activity.title, color: activity.tone) }
                let facts = MailboxWarmupFacts(cloud: row)
                if let today = facts.sentToday {
                    LabeledContent("Today", value: facts.target.map { "\(today.formatted()) of \($0.formatted())" } ?? today.formatted())
                }
                if let ceiling = facts.ceiling { LabeledContent("Ceiling", value: "\(ceiling.formatted()) a day") }
                if let days = facts.daysActive { LabeledContent("Days active", value: days.formatted()) }
            }
            let health = cloud.object("health")
            Section {
                if health.text("reason") == "cloud_evidence_unavailable" {
                    LabeledContent("Standing", value: "Status unavailable")
                } else {
                    if !health.text("state").isEmpty { LabeledContent("Standing") { StoreBadge(health.text("state")) } }
                    if !health.text("reason").isEmpty { Text(health.text("reason")).font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
                }
                if !health.text("blocked_until").isEmpty { LabeledContent("Held until", value: StoreText.day(health.text("blocked_until"))) }
                if let sent = Self.count(cloud, "sent_7d") { LabeledContent("Sent", value: sent) }
                if let replies = Self.count(cloud, "replied_7d") { LabeledContent("Replies", value: replies) }
                if let spam = Self.count(cloud, "spam_placed_7d") { LabeledContent("Landed in spam", value: spam) }
                if !row.text("standing_observed_at").isEmpty {
                    Text("As of \(StoreText.moment(row.text("standing_observed_at")))").font(.caption).foregroundStyle(WTheme.inkTertiary)
                }
            } header: {
                Text("Last 7 days")
            } footer: {
                Text("Automated warmup activity as Cloud reports it. It isn't proof of better placement.")
            }
        }
        let errors = cloud.rows("errors")
        if !errors.isEmpty {
            Section("Problems") {
                ForEach(WorkspaceKeyedRow.key(errors)) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.row.text("title")).font(.body.weight(.medium)).foregroundStyle(WTheme.negative)
                        Text(item.row.text("message")).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        if !item.row.text("action_required").isEmpty {
                            Text(item.row.text("action_required")).font(.caption).foregroundStyle(WTheme.ink)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        let expected = Self.signature(row)
        let email = row.text("email")
        Section {
            if !env.session.canAct(.manageEmails) {
                StoreNotice(text: env.session.workspaceWritable
                    ? "Changing Cloud warmup needs the Manage mailboxes permission in this workspace."
                    : "Your partner paused this workspace, so Cloud warmup can't be changed.", symbol: "lock")
            } else if activity == .notEnrolled {
                if enrollable {
                    WorkspaceButton("Enroll in Warmbly Cloud", symbol: "cloud", confirmation: enrollConsent(email)) {
                        try await enroll(expected, email: email)
                    }
                    .disabled(plan.refusal != nil)
                    if let refusal = plan.refusal {
                        StoreNotice(text: refusal, symbol: "exclamationmark.circle", color: WTheme.warning)
                    }
                } else {
                    StoreNotice(text: "This mailbox signed in through this server's own Google or Microsoft app, which Warmbly Cloud can't refresh. Sign it in through Cloud instead, from the Warmbly Cloud page.",
                                symbol: "info.circle")
                }
            } else {
                if activity == .needsCredential {
                    WorkspaceButton("Hand its credential to Cloud", symbol: "arrow.up.forward.app",
                                    confirmation: "Send \(email)'s SMTP/IMAP credential to Warmbly Cloud so Cloud runs its automated warmup sending and receiving? Warmup on this server stops.") {
                        try await write(expected) { try await env.api.change(.post, "cloud-link/mailboxes/\(id)/enroll", ["executor": .string("cloud")]).record }
                    }
                }
                if activity.pausable {
                    if activity.resumes {
                        // Cloud's resume turns warmup on from off, receiving included, as the mailbox detail says.
                        WorkspaceButton("Resume warmup", symbol: "play",
                                        confirmation: "Resume Cloud warmup for \(email)? \(MailboxWarmupCopy.startConsent(fromOff: activity == .off))") {
                            try await write(expected) { try await env.api.change(.post, "cloud-link/mailboxes/\(id)/resume").record }
                        }
                    } else {
                        WorkspaceButton("Pause warmup", symbol: "pause") {
                            try await write(expected) { try await env.api.change(.post, "cloud-link/mailboxes/\(id)/pause").record }
                        }
                    }
                }
                if !activity.settling, activity != .unreported {
                    if cloud.object("participation").isEmpty {
                        StoreNotice(text: "Test participation controls need an updated Warmbly Cloud. What it reports now isn't taken as consent.", symbol: "info.circle")
                    } else {
                        Button("Test participation", systemImage: "slider.horizontal.3") { editingParticipation = true }
                            .frame(minHeight: 44)
                    }
                }
                WorkspaceButton("Remove from Warmbly Cloud", symbol: "xmark.circle", destructive: true,
                                confirmation: removalText) {
                    _ = try await current(expected)
                    do {
                        _ = try await env.api.change(.delete, "cloud-link/mailboxes/\(id)/enroll")
                    } catch let failure as APIError where Self.uncertain(failure) {
                        await refresh()
                        throw WorkspaceIssue("No clear answer arrived, so it may have been removed. The mailbox was read again; check it before trying again.")
                    }
                    dismiss()
                }
                .disabled(activity.settling)
            }
        } header: {
            Text("Actions")
        } footer: {
            if activity == .notEnrolled, enrollable {
                Text("Enrolling moves this mailbox's warmup to Cloud. A mailbox already connected on your Cloud workspace is brought in from Mailboxes on the Cloud workspace instead.")
            }
        }
    }

    private func enrollConsent(_ email: String) -> String {
        "Send \(email)'s SMTP/IMAP credential to Warmbly Cloud and let it run disclosed automated warmup sending and receiving there, including spam rescue, reads, importance and stars or flags where supported? Warmup on this server stops; campaigns keep sending from here. This isn't organic engagement and doesn't guarantee better placement. \(plan.addingLine)"
    }

    /// Matches what the server does for each kind of enrollment.
    private var removalText: String {
        let email = row.text("email")
        let readd = plan.subscriptionRequired ? " The Cloud workspace can't add it back without a paid plan." : ""
        if row.flag("managed") {
            return "Remove \(email) from this server and stop its Cloud warmup sending and receiving? Its mailbox, sign-in and history stay in your Warmbly Cloud workspace, where warmup can be restarted.\(readd)"
        }
        if row.flag("independent_smtp") || cloud.flag("managed") {
            return "Disconnect Cloud warmup for \(email)? Its Cloud mailbox, credentials and history stay on Cloud, and campaigns here keep their app-password connection. Cloud warmup stops until it's restarted there.\(readd)"
        }
        if row.text("executor") == "instance" {
            return "Stop warming \(email) in Warmbly Cloud? Its credential never left this server, and warmup here takes over.\(readd)"
        }
        return "Stop warming \(email) in Warmbly Cloud? Cloud deletes its copy of the credential right away, and warmup here takes over.\(readd)"
    }

    // MARK: Writes

    private func enroll(_ expected: String, email: String) async throws {
        _ = try await current(expected)
        let fresh: WorkspaceValue = try await env.api.get("cloud-link")
        status = fresh.record
        guard fresh.record.flag("connected") else { throw WorkspaceIssue("This workspace is no longer linked to Warmbly Cloud.") }
        if let refusal = CloudPlanFacts(status: fresh.record).refusal { throw WorkspaceIssue(refusal) }
        do {
            try await write(expected, checked: true) { try await env.api.change(.post, "cloud-link/mailboxes/\(id)/enroll").record }
        } catch let failure as APIError where failure.code == "pool_link_mailbox_conflict" {
            guard env.session.cloudOperator.allowed, env.session.canAct(.manageEmails) else {
                throw WorkspaceIssue("\(email) is already connected on your Warmbly Cloud workspace, so it wasn't enrolled again. An administrator of this server signed in with two-factor authentication can bring in the existing Cloud mailbox, keeping its Cloud history. Don't delete or re-enroll the Cloud mailbox.")
            }
            adoptAddress = email
        }
    }

    /// Checks the mailbox is still what was confirmed, sends the change and shows the row the server returns.
    private func write(_ expected: String, checked: Bool = false, _ send: () async throws -> WorkspaceDocument) async throws {
        if !checked { _ = try await current(expected) }
        do {
            let updated = try await send()
            guard Self.verified(updated, id: id, org: env.session.workspaceOwner?.orgID) else {
                await refresh()
                throw WorkspaceIssue("The answer didn't clearly describe this mailbox, so the change isn't confirmed. The mailbox was read again; check it before trying again.")
            }
            row = updated
        } catch let failure as APIError where Self.uncertain(failure) {
            await refresh()
            throw WorkspaceIssue("No clear answer arrived, so the change may have gone through. The mailbox was read again; check it before trying again.")
        }
    }

    /// The row as the server has it now, refusing when it is gone or changed since it was confirmed.
    private func current(_ expected: String) async throws -> WorkspaceDocument {
        let fresh = try await read()
        guard let fresh else {
            lost = "This mailbox is no longer on this workspace's Cloud list."
            throw WorkspaceIssue("This mailbox is no longer on this workspace's Cloud list, so nothing was done.")
        }
        guard Self.signature(fresh) == expected else {
            row = fresh
            throw WorkspaceIssue("This mailbox changed since you opened it, so nothing was done. Review it again.")
        }
        return fresh
    }

    /// Reads the list for this mailbox; a refusal clears what was shown, and an answer the shared check can't trust is refused.
    private func read() async throws -> WorkspaceDocument? {
        let page: WorkspaceValue
        do {
            page = try await env.api.get("cloud-link/mailboxes")
        } catch let failure as APIError where [403, 404].contains(failure.httpStatusForMailbox) {
            lost = failure.localizedDescription
            throw failure
        }
        let unreadable = WorkspaceIssue("Warmbly Cloud's list answered in a form the app can't read for this mailbox, so nothing was done. Pull to check again.")
        guard case .object(let envelope) = page, case .array(let items)? = envelope["data"] else { throw unreadable }
        let matches = items.map(\.record).filter { $0.recordID.lowercased() == id.lowercased() }
        guard matches.count <= 1 else { throw unreadable }
        guard let match = matches.first else { return nil }
        guard Self.verified(match, id: id, org: env.session.workspaceOwner?.orgID) else { throw unreadable }
        return match
    }

    /// A row that passes the same check the mailbox list and detail use, for exactly this mailbox.
    static func verified(_ row: WorkspaceDocument, id: String, org: String?) -> Bool {
        !id.isEmpty && row.recordID.lowercased() == id.lowercased() && MailboxCloudLink.readable(row, org: org?.lowercased())
    }

    private func refresh() async {
        guard let owner = env.session.workspaceOwner else { return }
        do {
            let fresh = try await WorkspaceContext.$owner.withValue(owner) { try await read() }
            guard owner == env.session.workspaceOwner else { return }
            if let fresh { row = fresh } else { lost = "This mailbox is no longer on this workspace's Cloud list." }
        } catch {
            // A refusal already cleared the screen in `read`; anything else keeps the last answer.
            return
        }
        await loadStatus()
    }

    /// The plan, read for its limits; a failed read leaves it unreported.
    private func loadStatus() async {
        guard let owner = env.session.workspaceOwner else { return }
        let fresh: WorkspaceValue? = try? await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("cloud-link") }
        guard owner == env.session.workspaceOwner else { return }
        status = fresh?.record
    }

    // MARK: Reading

    /// What a confirmation was shown for: the mailbox, its kind of enrollment and its activity.
    static func signature(_ row: WorkspaceDocument) -> String {
        [row.recordID, row.text("email").lowercased(), row.text("provider"), row.flag("enrolled") ? "1" : "0",
         row.flag("managed") ? "1" : "0", row.flag("independent_smtp") ? "1" : "0", row.text("executor"),
         row.text("enrollment_state"), CloudWarmupActivity(row).title].joined(separator: "|")
    }

    /// An answer that leaves open whether the server acted.
    static func uncertain(_ failure: APIError) -> Bool {
        switch failure {
        case .network, .decoding: return true
        case .server(let status, _): return status >= 500
        default: return false
        }
    }

    /// A count Cloud reported, or nil instead of an invented zero.
    private static func count(_ document: WorkspaceDocument, _ key: String) -> String? {
        guard case .number? = document[key] else { return nil }
        return document.int(key).formatted()
    }

    static func state(_ row: WorkspaceDocument) -> String {
        let activity = CloudWarmupActivity(row)
        guard activity == .active else { return activity.title }
        let health = row.object("cloud").object("health")
        if health.text("reason") == "cloud_evidence_unavailable" { return activity.title }
        return health.text("state").isEmpty ? activity.title : health.text("state")
    }

    static func stateTone(_ row: WorkspaceDocument) -> Color {
        let activity = CloudWarmupActivity(row)
        let state = state(row)
        return state == activity.title ? activity.tone : StoreText.tone(state)
    }
}

/// An address an enrollment conflict hands to the Cloud picker.
private struct CloudAddress: Identifiable {
    var email: String
    var id: String { email }
}

/// Whether the mailbox sends and receives Warmbly Cloud's placement tests, and within what limits.
private struct CloudParticipationEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    /// Confirms the mailbox is still the one this editor opened for.
    let check: @MainActor () async throws -> Void
    let saved: (WorkspaceDocument) -> Void
    private let wasSending: Bool
    @State private var on: Bool
    @State private var send: Bool
    @State private var receive: Bool
    @State private var dailyLimit: Int?
    @State private var recipientLimit: Int?

    init(id: String, current: WorkspaceDocument, check: @escaping @MainActor () async throws -> Void, saved: @escaping (WorkspaceDocument) -> Void) {
        self.id = id
        self.check = check
        self.saved = saved
        // Only an explicit diagnostic mode with sending on counts as consent already given.
        let consented = current.text("mode") == "diagnostic"
        wasSending = consented && current.flag("send")
        _on = State(initialValue: consented)
        _send = State(initialValue: consented && current.flag("send"))
        _receive = State(initialValue: consented && current.flag("receive"))
        _dailyLimit = State(initialValue: Self.number(current, "shared_daily_limit"))
        _recipientLimit = State(initialValue: Self.number(current, "rolling_recipient_limit"))
    }

    /// A limit the server set, or nil for its default.
    private static func number(_ document: WorkspaceDocument, _ key: String) -> Int? {
        guard case .number? = document[key] else { return nil }
        return document.int(key)
    }

    var body: some View {
        WorkspaceEditor("Test participation", valid: (dailyLimit ?? 0) >= 0 && (recipientLimit ?? 0) >= 0,
                        confirmation: on && send && !wasSending
                            ? "Authorize automated diagnostic sends and replies from this mailbox in Warmbly Cloud? Provider limits and safety holds still apply, and sent mail can't be recalled."
                            : nil) {
            try await check()
            var body: WorkspaceDocument = ["mode": .string(on ? "diagnostic" : "off"),
                                           "send": .bool(on && send), "receive": .bool(on && receive)]
            body["shared_daily_limit"] = dailyLimit.map(WorkspaceValue.integer) ?? .null
            body["rolling_recipient_limit"] = recipientLimit.map(WorkspaceValue.integer) ?? .null
            let row = try await env.api.change(.patch, "cloud-link/mailboxes/\(id)/participation", body).record
            guard CloudLinkMailboxDetailView.verified(row, id: id, org: env.session.workspaceOwner?.orgID) else {
                throw WorkspaceIssue("The answer didn't clearly describe this mailbox, so the change isn't confirmed. Close this and pull to check the mailbox before trying again.")
            }
            saved(row)
        } content: {
            Section {
                Toggle("Take part in placement tests", isOn: $on)
                if on {
                    Toggle("Send test mail and replies", isOn: $send)
                    Toggle("Receive test mail", isOn: $receive)
                }
            } footer: {
                Text("Receiving lets Cloud rescue test mail from spam and mark it read, important, starred or flagged where the provider supports it. Receiving only doesn't send replies. These are automated actions, not a guaranteed improvement.")
            }
            if on {
                Section {
                    limit("Shared daily limit", $dailyLimit)
                    limit("Recipients at a time", $recipientLimit)
                } footer: {
                    Text("Leave a limit empty to use Warmbly Cloud's default.")
                }
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .storeWorkspaceBound()
    }

    private func limit(_ title: String, _ value: Binding<Int?>) -> some View {
        LabeledContent(title) {
            TextField("Default", value: value, format: .number.grouping(.never))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Mailboxes connected directly on the cloud workspace that this server can bring in, through the shared picker.
struct CloudWorkspaceMailboxesView: View {
    var body: some View {
        CloudMailboxPickerView()
    }
}

// MARK: - Hosted: self-hosted servers linked to this workspace

struct LinkedInstancesView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Linked instances", WorkspaceQuery("pool-link/instances")) { page, _ in
            let plan = page.root.object("plan")
            if !plan.isEmpty { CloudPlanSection(plan: plan) }
            Section {
                WorkspaceRows(page.rows, empty: "No self-hosted server is linked to this workspace.") { instance in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(instance.text("name", "Self-hosted server")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                            Spacer()
                            if !instance.text("revoked_at").isEmpty { StoreBadge("Unlinked", color: WTheme.paused) }
                        }
                        Text([instance.text("url"), instance.text("version").isEmpty ? "" : "v\(instance.text("version"))",
                              StoreText.plural(instance.int("mailbox_count"), "mailbox", "mailboxes")]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        if !instance.text("last_seen_at").isEmpty {
                            Text("Last seen \(StoreText.moment(instance.text("last_seen_at")))").font(.caption).foregroundStyle(WTheme.inkTertiary)
                        }
                        if instance.text("revoked_at").isEmpty, env.session.canAct(.manageSettings) {
                            WorkspaceButton("Unlink", symbol: "bolt.slash", destructive: true,
                                            confirmation: "Unlink \(instance.text("name", "this server"))? Cloud warmup stops for its mailboxes and their links are released. Warmbly Cloud links no new servers, so it can't be linked again.") {
                                _ = try await env.api.change(.delete, "pool-link/instances/\(instance.recordID)")
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("Each server enrolls its own mailboxes. Cloud-managed mailboxes keep their settings and history after unlinking.")
            }
        }
        .storeWorkspaceBound()
    }
}

/// Looks up and declines a self-hosted server's code; Cloud links no new servers, so approval isn't offered.
struct PoolLinkCodeView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var code = ""
    @State private var found: WorkspaceDocument?
    @State private var issue: String?
    @State private var looking = false

    var body: some View {
        Form {
            Section {
                TextField("ABCD-EFGH", text: $code)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .font(.body.monospaced())
                    .onSubmit(look)
                    .onChange(of: code) { found = nil; issue = nil }
                Button {
                    look()
                } label: {
                    HStack { Text("Look up"); if looking { Spacer(); ProgressView() } }
                }
                .disabled(cleaned.count < 8 || looking)
                .frame(minHeight: 44)
            } footer: {
                Text("Warmbly Cloud links no new self-hosted servers. Look up a code to see what asked, and decline it.")
            }
            if let issue {
                Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
            if let found {
                Section("What asked") {
                    LabeledContent("Server", value: found.text("instance_name", "Unnamed"))
                    if !found.text("instance_url").isEmpty { LabeledContent("Address", value: found.text("instance_url")) }
                    if !found.text("instance_version").isEmpty { LabeledContent("Version", value: found.text("instance_version")) }
                    LabeledContent("Status") { StoreBadge(found.text("status")) }
                    if !found.text("expires_at").isEmpty { LabeledContent("Expires", value: StoreText.moment(found.text("expires_at"))) }
                    if found.text("status") == "pending" {
                        WorkspaceButton("Decline", symbol: "xmark.circle", destructive: true,
                                        confirmation: "Decline this code? The server is told no.") {
                            _ = try await env.api.change(.post, "pool-link/codes/\(cleaned)/deny")
                            self.found?["status"] = .string("denied")
                        }
                    }
                }
            }
        }
        .navigationTitle("Link code")
        .navigationBarTitleDisplayMode(.inline)
        .storeWorkspaceBound()
    }

    private var cleaned: String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private func look() {
        let value = cleaned
        guard value.count >= 8, !looking else { return }
        looking = true
        issue = nil
        Task {
            defer { looking = false }
            do {
                let answer: WorkspaceValue = try await env.api.get("pool-link/codes/\(value)")
                guard value == cleaned else { return }
                found = answer.record
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
