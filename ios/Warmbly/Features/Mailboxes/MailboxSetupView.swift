import Foundation
import SwiftUI

/// Mailbox setup hub: connecting, grants, sign-in migration, sign-in apps and other sources.
struct MailboxSetupView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var config: MailboxGrantConfig?
    @State private var grants: [MailboxGrant]?
    /// nil while unread; a failed read keeps the route open with a retry instead of reading as zero.
    @State private var migration: MigrationCount?
    @State private var issue: String?
    @State private var connecting = false
    @State private var revision = 0
    @State private var loadedOrg: String?
    /// Bumped by every read; only the latest one for the same server, sign-in and access may change the screen.
    @State private var loadSerial = 0

    private struct GrantList: Decodable { var data: [MailboxGrant] }
    private struct MigrationList: Decodable { var total: Int? }
    private enum MigrationCount: Equatable {
        case total(Int)
        case failed(String)
    }

    var body: some View {
        List {
            Section {
                Button {
                    connecting = true
                } label: {
                    WorkspaceRow("Add a mailbox", "Google, Microsoft, IMAP, a vendor or a file", symbol: "plus", color: WTheme.accentDeep)
                }
            }

            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }

            grantsSection

            migrationSection

            Section {
                NavigationLink {
                    MailboxOAuthAppsView()
                } label: {
                    WorkspaceRow("Sign-in apps", "The workspace's own Google and Microsoft clients", symbol: "key.horizontal", color: .indigo)
                }
            } header: {
                Text("Sign-in")
            }

            // Reachable without View campaigns, which the mailbox list needs and tag writes do not.
            if GroupRegistry.canWrite("tags", session: env.session) {
                Section {
                    NavigationLink {
                        WorkspaceGroups(title: "Mailbox tags", noun: "tag", key: "tags", editable: true)
                    } label: {
                        let count = env.session.user?.tags?.count ?? 0
                        WorkspaceRow("Manage tags", count == 0 ? "Group mailboxes by purpose, region or client"
                                     : "\(count) \(count == 1 ? "tag" : "tags") shared across this workspace",
                                     symbol: "tag", color: WTheme.accentDeep)
                    }
                } header: {
                    Text("Organize")
                }
            }

            Section {
                NavigationLink {
                    MailboxSourcesView()
                } label: {
                    WorkspaceRow("Vendors, links and imports", "Inbox vendors, client sign-in links and import history",
                                 symbol: "tray.and.arrow.down", color: WTheme.positive)
                }
                NavigationLink {
                    MailboxResourcesView()
                } label: {
                    WorkspaceRow("Store and cloud", env.session.partnerManaged == nil ? "Bought domains and mailboxes, Warmbly Cloud" : "Warmbly Cloud",
                                 symbol: "cloud", color: WTheme.special)
                }
            } header: {
                Text("More sources")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Mailbox setup")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(revision)-\(VendorReconnectScope.shell(env.session))") { await load() }
        .refreshable { await load() }
        .fullScreenCover(isPresented: $connecting) {
            MailboxConnectFlow(
                onClose: { connecting = false; revision += 1 },
                onConnected: { _ in revision += 1 },
                onImported: { revision += 1 }
            )
        }
    }

    @ViewBuilder private var migrationSection: some View {
        switch migration {
        case let .total(total) where total > 0:
            Section {
                NavigationLink {
                    MailboxSigninMigrationView(onChange: { revision += 1 })
                } label: {
                    WorkspaceRow("Move off Google sign-in",
                                 "\(total) \(total == 1 ? "mailbox signs" : "mailboxes sign") in on their own",
                                 symbol: "arrow.triangle.swap", color: WTheme.warning)
                }
            } footer: {
                Text("A domain grant, an app password or the vendor that made a mailbox keeps it connected without its own sign-in.")
            }
        case let .failed(message):
            Section {
                NavigationLink {
                    MailboxSigninMigrationView(onChange: { revision += 1 })
                } label: {
                    WorkspaceRow("Move off Google sign-in", "Couldn't check which mailboxes still sign in on their own",
                                 symbol: "arrow.triangle.swap", color: WTheme.inkSecondary)
                }
                Button("Check again", systemImage: "arrow.clockwise") { revision += 1 }
                    .frame(minHeight: 44)
            } footer: {
                Text(message)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var grantsSection: some View {
        Section {
            if let grants {
                ForEach(grants) { grant in
                    NavigationLink {
                        MailboxGrantDetailView(grant: grant, onChange: { revision += 1 })
                    } label: {
                        WorkspaceRow(grant.name,
                                     grant.isActive ? "\(grant.mailboxes ?? 0) connected" : (grant.lastError ?? "Not working"),
                                     symbol: grant.provider == .google ? "building.columns" : "building.2",
                                     color: grant.isActive ? WTheme.positive : WTheme.negative)
                    }
                }
            } else if issue == nil {
                HStack { ProgressView(); Text("Loading…").foregroundStyle(WTheme.inkSecondary) }
            }
            NavigationLink {
                MailboxGrantSetupView(provider: .google, config: config, onCreated: { _ in revision += 1 })
            } label: {
                Label("Connect a Google Workspace domain", systemImage: "plus.circle")
            }
            NavigationLink {
                MailboxGrantSetupView(provider: .microsoft, config: config, onCreated: { _ in revision += 1 })
            } label: {
                Label("Connect a Microsoft 365 organization", systemImage: "plus.circle")
            }
        } header: {
            Text("Domain grants")
        } footer: {
            Text(grantFooter)
        }
    }

    private var grantFooter: String {
        guard let config else { return "An administrator approves Warmbly once, then every mailbox on the domain connects without a password." }
        switch (config.googleEnabled, config.microsoftEnabled) {
        case (true, true): return "An administrator approves Warmbly once, then every mailbox on the domain connects without a password."
        case (false, false): return "This server isn't set up for domain grants. Its operator adds them in the server's configuration."
        case (true, false): return "This server takes Google Workspace grants; Microsoft 365 isn't set up."
        case (false, true): return "This server takes Microsoft 365 grants; Google Workspace isn't set up."
        }
    }

    private func readMigration() async -> Result<MigrationList, Error> {
        do { return .success(try await env.api.get("emails/grants/migration")) } catch { return .failure(error) }
    }

    private func load() async {
        loadSerial += 1
        let serial = loadSerial
        let scope = VendorReconnectScope.shell(env.session)
        func latest() -> Bool { serial == loadSerial && scope == VendorReconnectScope.shell(env.session) }
        issue = nil
        // Another workspace's grants never show while this one's load.
        let org = env.session.currentOrgID
        if org != loadedOrg {
            grants = nil
            config = nil
            migration = nil
            loadedOrg = org
        }
        async let configLoad: MailboxGrantConfig = env.api.get("emails/grants/config")
        async let grantLoad: GrantList = env.api.get("emails/grants")
        async let migrationLoad = readMigration()
        do {
            let loaded = try await (configLoad, grantLoad)
            guard latest() else { return }
            config = loaded.0
            grants = loaded.1.data
        } catch is CancellationError {
            return
        } catch {
            guard latest() else { return }
            issue = error.localizedDescription
        }
        let counted = await migrationLoad
        guard latest(), org == env.session.currentOrgID else { return }
        switch counted {
        case let .success(list):
            if let total = list.total { migration = .total(total) } else { migration = .failed("The server didn't say how many there are.") }
        case let .failure(error):
            if error is CancellationError { return }
            // A refusal means this role can't open the page either, so nothing is offered.
            if case let APIError.server(status, _) = error, status == 403 || status == 404 { migration = .total(0); return }
            migration = .failed(error.localizedDescription)
        }
    }
}

/// Mailboxes on per-mailbox Google sign-in by domain, and where each moves (grant, app password or vendor reconnect).
struct MailboxSigninMigrationView: View {
    var onChange: () -> Void = {}

    @Environment(AppEnvironment.self) private var env
    @State private var groups: [SigninMigrationGroup]?
    @State private var issue: String?
    @State private var config: MailboxGrantConfig?
    @State private var action = WorkspaceAction()
    @State private var reconnecting: EmailAccount?
    @State private var opening: String?
    /// One move at a time, shown under the domain it belongs to.
    @State private var mover = MailboxGrantMover()
    @State private var movingDomain: String?
    @State private var loadedOwner: WorkspaceOwner?
    /// Vendor reconnects run apart from `action`, so the list stays usable (and stoppable) while batches go out.
    @State private var vendorAction = WorkspaceAction()
    /// The reviewed reconnect for each vendor account, kept while any batch is unanswered.
    @State private var vendorRuns: [String: VendorReconnectRun] = [:]
    /// Each vendor account's picked mailboxes, made when its review first opens.
    @State private var vendorPicks: [String: Set<String>] = [:]
    @State private var reviewingVendor: VendorReconnectCandidate?
    @State private var vendorLabels: [String: String] = [:]
    @State private var preparing = false
    /// What each open or confirmed review listed, and the session it was made under.
    @State private var vendorReviews: [String: VendorReview] = [:]
    /// A resume whose unsent batches name mailboxes the fresh list no longer covers, waiting on the member.
    @State private var reconciling: VendorReconcile?
    /// Bumped by every list read; only the latest one may change the screen.
    @State private var loadSerial = 0

    private struct VendorReview: Equatable {
        let scope: String
        let owner: WorkspaceOwner
        let listed: Set<String>
        /// The API sign-in the review was opened under; the first send and every resume require it.
        let identity: Int
    }

    private struct VendorReconcile: Identifiable {
        let id: String
        let run: VendorReconnectRun
        let present: Set<String>
        let uncovered: Int
        let remaining: Int
        let serial: Int
        let scope: String
    }

    private struct Page: Decodable { var data: [SigninMigrationGroup] }
    private struct VendorList: Decodable { var data: [VendorConnection] }

    var body: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { _ = await load() } }
                }
            }
            if let groups {
                if groups.isEmpty, vendorRuns.isEmpty {
                    ContentUnavailableView("Nothing to move", systemImage: "checkmark.seal",
                                           description: Text("No mailbox depends on its own Google sign-in."))
                }
                vendorSection(groups)
                ForEach(groups) { group in groupSection(group) }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if groups == nil, issue == nil { ProgressView() } }
        .navigationTitle("Move off Google sign-in")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: readScope) { _ = await load() }
        .refreshable { _ = await load() }
        .workspaceAction(action)
        .background { Color.clear.workspaceAction(vendorAction) }
        .sheet(item: $reconnecting) { account in
            MailboxReconnectSheet(account: account) { _ in
                onChange()
                Task { _ = await load() }
            }
        }
        .sheet(isPresented: $mover.reviewing) {
            if let plan = mover.plan {
                MailboxGrantMoveReview(plan: plan) { sendMove(plan) }
            }
        }
        .sheet(item: $reviewingVendor) { candidate in
            VendorReconnectReviewSheet(candidate: candidate, vendorName: vendorTitle(candidate),
                                       picked: Binding(get: { vendorPicks[candidate.id] ?? [] },
                                                       set: { vendorPicks[candidate.id] = $0 })) {
                startVendorReconnect(candidate)
            }
        }
        .task(id: mover.job?.id) {
            guard mover.phase == .tracking else { return }
            await mover.track(env.api, owner: mover.plan?.owner)
            if mover.phase == .finished {
                onChange()
                _ = await load()
            }
        }
        // Nothing prepared for one member, workspace or role is sent for another.
        .onChange(of: env.session.workspaceOwner) { _, _ in forgetPending() }
        .onChange(of: env.session.canAct(.manageEmails)) { _, allowed in if !allowed { forgetPending() } }
        .confirmationDialog("Some picked mailboxes aren't listed anymore", isPresented: Binding(
            get: { reconciling != nil },
            set: { if !$0 { reconciling = nil } }
        ), titleVisibility: .visible, presenting: reconciling) { pending in
            if pending.remaining > 0 {
                Button("Continue with the other \(count(pending.remaining))") { continueReconciled(pending) }
            } else {
                Button("Leave them out") { continueReconciled(pending) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("\(count(pending.uncovered)) you picked and not yet sent \(pending.uncovered == 1 ? "is" : "are") no longer listed for this vendor account; they may have reconnected or moved. They are left out of what's sent; batches already sent or unclear keep their original request.")
        }
        .onChange(of: vendorRunning) { was, now in
            // The list catches up once a run stops: mailboxes that reconnected drop off it.
            if was, !now { Task { _ = await load() } }
        }
    }

    private func forgetPending() {
        mover.reset()
        movingDomain = nil
        vendorAction.abandon()
        vendorRuns = [:]
        vendorPicks = [:]
        vendorLabels = [:]
        reviewingVendor = nil
        vendorReviews = [:]
        reconciling = nil
    }

    /// The server, sign-in, member, workspace and role a read or review belongs to.
    private var readScope: String { VendorReconnectScope.shell(env.session) }

    /// The domain's mailboxes as this screen lists them now.
    private func selection(_ domain: String) -> [MailboxGrantMoveRequest] {
        (groups?.first { $0.domain == domain }?.mailboxes ?? []).map { MailboxGrantMoveRequest(accountID: $0.id, email: $0.email) }
    }

    private var canManage: Bool { env.session.canAct(.manageEmails) }
    private var vendorRunning: Bool { vendorRuns.values.contains { $0.running } }

    private func vendorTitle(_ candidate: VendorReconnectCandidate) -> String {
        let name = MailboxSourceText.vendorName(candidate.vendor.isEmpty ? "vendor" : candidate.vendor)
        guard let label = vendorLabels[candidate.id], !label.isEmpty, label.caseInsensitiveCompare(name) != .orderedSame else { return name }
        return "\(name) (\(label))"
    }

    // MARK: Vendor reconnects

    @ViewBuilder private func vendorSection(_ groups: [SigninMigrationGroup]) -> some View {
        let candidates = VendorReconnectCandidate.from(groups)
        // A run whose mailboxes all left the list still shows until it is dismissed.
        let orphans = vendorRuns.keys.filter { id in !candidates.contains { $0.id == id } }.sorted()
        if !candidates.isEmpty || !orphans.isEmpty {
            Section {
                ForEach(candidates) { candidate in vendorRows(candidate) }
                ForEach(orphans, id: \.self) { id in
                    if let run = vendorRuns[id] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vendorLabels[id].map { "\(MailboxSourceText.vendorName(run.vendor)) (\($0))" } ?? MailboxSourceText.vendorName(run.vendor))
                                .font(.headline)
                            Text("None of the reviewed mailboxes still signs in on its own.").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                        runStatus(run, id: id)
                    }
                }
            } header: {
                Text("Reconnect through a vendor")
            } footer: {
                Text("The vendor that made these mailboxes signs in again as each one you pick, across every domain it covers. Each renews in place and keeps its history.")
            }
        }
    }

    @ViewBuilder private func vendorRows(_ candidate: VendorReconnectCandidate) -> some View {
        let domains = candidate.domains.count
        let picked = vendorPicks[candidate.id].map { set in candidate.boxes.filter { set.contains($0.id) }.count }
        VStack(alignment: .leading, spacing: 2) {
            Text(vendorTitle(candidate)).font(.headline)
            Text("\(MailboxSourceText.mailboxes(candidate.boxes.count)) across \(domains == 1 ? "1 domain" : "\(domains) domains")"
                 + (picked.map { " · \($0) picked" } ?? ""))
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
        .accessibilityElement(children: .combine)
        if let run = vendorRuns[candidate.id] {
            runStatus(run, id: candidate.id)
        } else if canManage {
            Button("Review and reconnect…", systemImage: "checklist") { review(candidate) }
                .frame(minHeight: 44)
                .disabled(vendorRunning || vendorAction.busy || preparing)
        }
    }

    @ViewBuilder private func runStatus(_ run: VendorReconnectRun, id: String) -> some View {
        VendorReconnectRunStatus(run: run, vendorName: MailboxSourceText.vendorName(run.vendor),
                                 busy: !canManage || vendorAction.busy || (vendorRunning && !run.running) || preparing,
                                 resume: { resumeVendorReconnect(id) },
                                 inspect: { Task { await run.inspect(api: env.api, session: env.session) } },
                                 discard: { if !run.running { vendorRuns[id] = nil } })
    }

    private func review(_ candidate: VendorReconnectCandidate) {
        guard canManage, !vendorRunning, !preparing, let owner = env.session.workspaceOwner else { return }
        let scope = readScope
        preparing = true
        Task {
            defer { preparing = false }
            let identity = await env.api.identity
            guard scope == readScope, env.session.workspaceOwner == owner, canManage, !vendorRunning else { return }
            openReview(candidate, owner: owner, scope: scope, identity: identity)
        }
    }

    private func openReview(_ candidate: VendorReconnectCandidate, owner: WorkspaceOwner, scope: String, identity: Int) {
        let listed = Set(candidate.boxes.map(\.id))
        vendorReviews[candidate.id] = VendorReview(scope: scope, owner: owner, listed: listed, identity: identity)
        // First open picks every listed mailbox; later opens keep what was chosen that is still listed.
        if let kept = vendorPicks[candidate.id] {
            vendorPicks[candidate.id] = kept.intersection(listed)
        } else {
            vendorPicks[candidate.id] = listed
        }
        reviewingVendor = candidate
    }

    /// Sends exactly the reviewed mailboxes, after a fresh read shows each still on this vendor account, for the member, sign-in, server, workspace and role the review was made under.
    private func startVendorReconnect(_ candidate: VendorReconnectCandidate) {
        guard !preparing, !vendorRunning, !vendorAction.busy, canManage, vendorRuns[candidate.id] == nil else { return }
        let changed = "Your sign-in, server, workspace or role changed after you reviewed these mailboxes, so nothing was sent. Review them again."
        guard let reviewed = vendorReviews[candidate.id], reviewed.scope == readScope, env.session.workspaceOwner == reviewed.owner,
              reviewed.listed == Set(candidate.boxes.map(\.id)) else {
            vendorAction.error = changed
            return
        }
        let picked = vendorPicks[candidate.id] ?? []
        guard !picked.isEmpty else {
            vendorAction.error = "Pick at least one mailbox. Nothing was sent."
            return
        }
        guard picked.isSubset(of: reviewed.listed) else {
            vendorAction.error = "The picked mailboxes don't match the review, so nothing was sent. Review them again."
            return
        }
        preparing = true
        Task {
            defer { preparing = false }
            let identity = await env.api.identity
            guard reviewed.scope == readScope, identity == reviewed.identity else {
                vendorAction.error = changed
                return
            }
            // Only a successful read for this same session may start a run.
            guard let fresh = await load() else {
                vendorAction.error = "Warmbly couldn't read the current mailbox list, so nothing was sent. Try again."
                return
            }
            let now = await env.api.identity
            guard now == reviewed.identity, reviewed.scope == readScope, env.session.workspaceOwner == reviewed.owner, canManage else {
                vendorAction.error = changed
                return
            }
            let present = Set(VendorReconnectCandidate.from(fresh).first { $0.id == candidate.id }?.boxes.map(\.id) ?? [])
            let gone = picked.subtracting(present)
            guard gone.isEmpty else {
                vendorAction.error = "\(count(gone.count)) you picked \(gone.count == 1 ? "is" : "are") no longer listed for this vendor account, so nothing was sent. Review the mailboxes again."
                return
            }
            guard vendorRuns[candidate.id] == nil, !vendorRunning, !vendorAction.busy else { return }
            let scope = VendorReconnectScope(owner: reviewed.owner, origin: APIClient.originKey(), identity: reviewed.identity,
                                             connectionID: candidate.id, shell: reviewed.scope)
            guard let run = VendorReconnectRun(scope: scope, vendor: candidate.vendor.isEmpty ? "vendor" : candidate.vendor, ids: picked) else {
                vendorAction.error = "Nothing was sent."
                return
            }
            vendorRuns[candidate.id] = run
            vendorPicks[candidate.id] = nil
            vendorReviews[candidate.id] = nil
            run.run(api: env.api, session: env.session, action: vendorAction) { onChange() }
        }
    }

    /// Reads the list again and continues only after that read succeeds for the run's own member, sign-in, server, workspace and role.
    private func resumeVendorReconnect(_ id: String) {
        guard let run = vendorRuns[id], !run.running, !vendorRunning, !vendorAction.busy, !preparing, canManage else { return }
        preparing = true
        Task {
            defer { preparing = false }
            let identity = await env.api.identity
            guard let fresh = await load() else {
                vendorAction.error = "Warmbly couldn't read the current mailbox list, so nothing was sent. Try again."
                return
            }
            let now = await env.api.identity
            guard vendorRuns[id] === run, !run.running, now == identity, identity == run.scope.identity, readScope == run.scope.shell,
                  APIClient.originKey() == run.scope.origin, env.session.workspaceOwner == run.scope.owner, canManage else {
                vendorAction.error = "Your sign-in, server, workspace or role changed, so nothing more was sent. Review the mailboxes again here."
                return
            }
            // Mailboxes in answered or unclear batches may have left the list; only unsent ones must still be on it.
            let present = Set(VendorReconnectCandidate.from(fresh).first { $0.id == id }?.boxes.map(\.id) ?? [])
            let waiting = run.waitingIDs
            let uncovered = waiting.subtracting(present)
            guard uncovered.isEmpty else {
                reconciling = VendorReconcile(id: id, run: run, present: present, uncovered: uncovered.count,
                                              remaining: waiting.count - uncovered.count, serial: loadSerial, scope: readScope)
                return
            }
            run.run(api: env.api, session: env.session, action: vendorAction) { onChange() }
        }
    }

    /// Leaves out the unsent mailboxes the member agreed to drop, then continues, if nothing was read or changed since.
    private func continueReconciled(_ pending: VendorReconcile) {
        reconciling = nil
        guard vendorRuns[pending.id] === pending.run, !pending.run.running, !vendorRunning, !vendorAction.busy, !preparing,
              pending.serial == loadSerial, pending.scope == readScope, canManage else {
            vendorAction.error = "The list or your access changed, so nothing was sent. Try again."
            return
        }
        pending.run.narrowWaiting(to: pending.present)
        guard !pending.run.finished else { return }
        pending.run.run(api: env.api, session: env.session, action: vendorAction) { onChange() }
    }

    // MARK: Domains

    @ViewBuilder private func groupSection(_ group: SigninMigrationGroup) -> some View {
        Section {
            ForEach(group.mailboxes) { box in
                Button {
                    open(box)
                } label: {
                    HStack {
                        WorkspaceRow(box.email, box.vendor.map { "Through \(MailboxSourceText.vendorName($0))" } ?? box.name, symbol: "envelope")
                        if opening == box.id { ProgressView() }
                    }
                }
            }
            if group.kind == "workspace" {
                if let grantID = group.grantID {
                    Button("Move \(count(group.mailboxes.count)) onto the grant…") { moveToGrant(grantID, domain: group.domain) }
                        .disabled(!canManage || [.checking, .sending, .tracking].contains(mover.phase))
                    if movingDomain == group.domain {
                        MailboxGrantMoveStatus(mover: mover) {
                            if let plan = mover.plan { sendMove(plan) }
                        }
                    }
                } else {
                    NavigationLink("Connect the \(group.domain) grant first") {
                        MailboxGrantSetupView(provider: .google, config: config, domainHint: group.domain) { _ in
                            onChange()
                            Task { _ = await load() }
                        }
                    }
                }
            }
        } header: {
            Text(group.domain)
        } footer: {
            let vendorCount = group.mailboxes.filter { $0.vendorConnectionID != nil }.count
            Text((group.kind == "workspace"
                  ? "A Workspace domain moves onto an administrator's grant; each mailbox keeps its history."
                  : "A shared address like gmail.com moves to an app password. Tap a mailbox to switch it.")
                 + (vendorCount > 0 ? " \(count(vendorCount)) here can also reconnect through its vendor, above." : ""))
        }
    }

    private func count(_ n: Int) -> String { "\(n) \(n == 1 ? "mailbox" : "mailboxes")" }

    /// Reads the list; returns it only when it is still the latest read for the same server, sign-in, member, workspace and role.
    @discardableResult private func load() async -> [SigninMigrationGroup]? {
        loadSerial += 1
        let serial = loadSerial
        let scope = readScope
        issue = nil
        let owner = env.session.workspaceOwner
        // Another workspace's mailboxes never show while this one's load.
        if owner != loadedOwner {
            groups = nil
            config = nil
            loadedOwner = owner
            forgetPending()
        }
        // A run confirmed against another server is never resumed here.
        let origin = APIClient.originKey()
        vendorRuns = vendorRuns.filter { $0.value.running || $0.value.scope.origin == origin }
        func latest() -> Bool { serial == loadSerial && scope == readScope && owner == env.session.workspaceOwner }
        do {
            let page: Page = try await env.api.get("emails/grants/migration")
            guard latest() else { return nil }
            groups = page.data
            if config == nil, let loaded: MailboxGrantConfig = try? await env.api.get("emails/grants/config"), latest() { config = loaded }
            await loadVendorLabels(owner, isLatest: latest)
            return latest() ? page.data : nil
        } catch is CancellationError {
            return nil
        } catch {
            guard latest() else { return nil }
            if case let APIError.server(status, _) = error, status == 403 || status == 404 {
                // This role can't read the list any more: nothing it showed or prepared is kept.
                groups = nil
                forgetPending()
            }
            issue = error.localizedDescription
            return nil
        }
    }

    /// The vendor accounts' own names, so two accounts at one vendor can be told apart. Only for members who manage mailboxes.
    private func loadVendorLabels(_ owner: WorkspaceOwner?, isLatest: () -> Bool) async {
        guard canManage, let groups, groups.contains(where: { $0.mailboxes.contains { $0.vendorConnectionID != nil } }) else { return }
        guard let list: VendorList = try? await env.api.get("emails/vendors"), owner == env.session.workspaceOwner, isLatest() else { return }
        vendorLabels = Dictionary(list.data.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
    }

    private func open(_ box: SigninMigrationGroup.Mailbox) {
        guard opening == nil else { return }
        opening = box.id
        Task {
            defer { opening = nil }
            do {
                reconnecting = try await env.api.get("emails/\(box.id)")
            } catch {
                action.error = error.localizedDescription
            }
        }
    }

    /// Reads the grant's directory fresh, then asks the member to review exactly what moves.
    private func moveToGrant(_ grantID: String, domain: String) {
        if movingDomain != domain {
            mover.reset()
            movingDomain = domain
        }
        let boxes = selection(domain)
        Task { await mover.prepare(env.api, session: env.session, grantID: grantID, mailboxes: boxes) }
    }

    private func sendMove(_ plan: MailboxGrantMovePlan) {
        guard let domain = movingDomain else { return }
        mover.confirm(plan, api: env.api, session: env.session, action: action, selection: selection(domain)) { onChange() }
    }
}
