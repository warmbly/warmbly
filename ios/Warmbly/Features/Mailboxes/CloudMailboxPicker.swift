import SwiftUI

/// A mailbox already connected on the linked Warmbly Cloud workspace (`GET /cloud-link/workspace-mailboxes`).
struct CloudPickerMailbox: Identifiable, Hashable {
    var id: String
    var email: String
    var name: String
    var provider: String
    var status: String
    var mailHost: String

    init(_ row: WorkspaceDocument) {
        id = row.recordID
        email = row.text("email")
        name = row.text("name")
        provider = row.text("provider")
        status = row.text("status")
        mailHost = row.text("mail_host")
    }

    var family: CloudPickerFilter {
        switch provider {
        case "gmail": return .google
        case "outlook": return .microsoft
        default:
            if ["gmail", "google_workspace"].contains(mailHost) { return .google }
            if ["outlook", "microsoft365"].contains(mailHost) { return .microsoft }
            return .other
        }
    }

    var appPassword: Bool { provider == "smtp_imap" }
}

enum CloudPickerFilter: String, CaseIterable, Identifiable {
    case all, google, microsoft, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All"
        case .google: "Google"
        case .microsoft: "Microsoft"
        case .other: "Other"
        }
    }
}

/// What happened to one selected mailbox in a run.
enum CloudPickerOutcome: Equatable {
    case connected(String)
    case failed(String)
    /// The request may have reached the server and nothing confirmed it either way.
    case unknown(String)
}

/// Imports linked Cloud workspace mailboxes in bulk with review and per-mailbox results; needs an MFA-verified admin and Manage mailboxes.
struct CloudMailboxPickerView: View {
    /// Narrows to one provider family, as the connect screen's Google or Microsoft page does.
    var family: CloudPickerFilter = .all
    /// Starts filtered to one address, as an enrollment conflict asks.
    var address: String = ""
    /// Called once per mailbox this server confirmed it connected.
    var onConnected: ((EmailAccount) -> Void)? = nil

    private enum Load: Equatable { case idle, loading, loaded, failed(String), refused(String) }

    /// The exact records the member reviewed, with who and where they were reviewed and which list they came from.
    private struct Review {
        var mailboxes: [CloudPickerMailbox]
        var owner: WorkspaceOwner
        var listVersion: Int
    }

    @Environment(AppEnvironment.self) private var env
    @State private var action = WorkspaceAction()
    @State private var load = Load.idle
    @State private var mailboxes: [CloudPickerMailbox] = []
    @State private var search = ""
    @State private var filter = CloudPickerFilter.all
    @State private var selected: Set<String> = []
    @State private var outcomes: [String: CloudPickerOutcome] = [:]
    @State private var known: [String: CloudPickerMailbox] = [:]
    @State private var review: Review?
    @State private var stopRequested = false
    @State private var progress: (done: Int, total: Int, current: String)?
    @State private var loadedFor: WorkspaceOwner?
    /// Bumped by every read; an answer to an older one is dropped.
    @State private var readID = 0
    /// Bumped whenever the list on screen is replaced, so a review of an older list is refused.
    @State private var listVersion = 0
    @State private var prepared = false

    private var access: CloudOperatorAccess { env.session.cloudOperator }
    private var canManage: Bool { env.session.canAct(.manageEmails) }
    private var usable: Bool { access.allowed && canManage }

    var body: some View {
        List {
            if !access.allowed {
                Section {
                    MailboxNote(text: "Bringing in mailboxes from the Cloud workspace is for an administrator of this server signed in with two-factor authentication. \(access.explanation)", symbol: "lock")
                }
            } else if !canManage {
                Section {
                    MailboxNote(text: env.session.workspaceWritable
                        ? "Bringing in Cloud mailboxes needs the Manage mailboxes permission in this workspace."
                        : "Your partner paused this workspace, so no mailbox can be added.", symbol: "lock")
                }
            } else {
                content
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Cloud workspace mailboxes")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search Cloud mailboxes")
        .refreshable { await pullToRefresh() }
        .task(id: env.session.workspaceOwner) {
            if loadedFor != env.session.workspaceOwner { reset() }
            if usable, load == .idle { await reload() }
        }
        .onChange(of: env.session.workspaceOwner) { _, _ in
            stopRequested = true
            review = nil
        }
        .onChange(of: usable) { _, now in
            // Lost access hides what was read under it; regained access reads again.
            stopRequested = !now || stopRequested
            reset()
            if now { Task { await reload() } }
        }
        .confirmationDialog(reviewTitle, isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
                            titleVisibility: .visible, presenting: review) { review in
            Button("Connect \(review.mailboxes.count == 1 ? "it" : "\(review.mailboxes.count)")") { start(review) }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text(reviewMessage(review.mailboxes))
        }
        .workspaceAction(action)
        .storeWorkspaceBound()
        .onAppear {
            guard !prepared else { return }
            prepared = true
            if filter == .all { filter = family }
            if search.isEmpty { search = address }
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        Section {
            Text("These mailboxes are already connected on your Warmbly Cloud workspace. Bringing one in keeps its Cloud warmup and history, and campaigns then send from this server. Nothing is bought and no plan changes.")
                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
        switch load {
        case .idle where mailboxes.isEmpty, .loading where mailboxes.isEmpty:
            Section { HStack { ProgressView(); Text("Loading Cloud mailboxes…").foregroundStyle(WTheme.inkSecondary) }.frame(minHeight: 44) }
        case .refused(let message):
            Section {
                MailboxNote(text: message, tone: .amber, symbol: "lock")
                Button("Try again") { Task { await reload() } }.frame(minHeight: 44)
            }
        case .failed(let message) where mailboxes.isEmpty:
            Section {
                MailboxNote(text: "Your Cloud mailboxes couldn't be loaded. \(message)", tone: .amber, symbol: "exclamationmark.triangle")
                Button("Try again") { Task { await reload() } }.frame(minHeight: 44)
            }
        default:
            listContent
        }
    }

    @ViewBuilder private var listContent: some View {
        if case .failed(let message) = load {
            Section {
                MailboxNote(text: "The list couldn't be read again, so it may be out of date. \(message)", tone: .amber, symbol: "exclamationmark.triangle")
            }
        }
        if let progress {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(progress.done), total: Double(Swift.max(progress.total, 1)))
                    Text("Connecting \(Swift.min(progress.done + 1, progress.total)) of \(progress.total)\(progress.current.isEmpty ? "" : ": \(progress.current)")")
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    Button("Stop after this one", role: .destructive) { stopRequested = true }
                        .disabled(stopRequested)
                        .frame(minHeight: 44)
                }
            }
        }
        if !outcomes.isEmpty { resultsSection }
        if families.count > 1 {
            Section {
                Picker("Provider", selection: $filter) {
                    ForEach([CloudPickerFilter.all] + families) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        Section {
            if visible.isEmpty {
                Text(mailboxes.isEmpty ? "Nothing on the Cloud workspace is waiting to be brought in." : "No Cloud mailbox matches.")
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(minHeight: 44)
            }
            ForEach(visible) { mailbox in row(mailbox) }
        } header: {
            HStack {
                Text("\(visible.count) available")
                Spacer()
                if !visible.isEmpty, progress == nil {
                    Button(allVisibleSelected ? "Clear" : (search.isEmpty && filter == .all ? "Select all" : "Select matching")) {
                        if allVisibleSelected { selected.subtract(visible.map(\.id)) } else { selected.formUnion(visible.map(\.id)) }
                    }
                    .font(.footnote.weight(.medium))
                    .textCase(nil)
                    .frame(minHeight: 44)
                }
            }
        } footer: {
            if !address.isEmpty, search == address {
                Text("Showing the Cloud mailbox for \(address). Clear the search to see the rest.")
            }
        }
        if !chosen.isEmpty, progress == nil {
            Section {
                Button {
                    ask(chosen)
                } label: {
                    Label("Review \(chosen.count) \(chosen.count == 1 ? "mailbox" : "mailboxes")", systemImage: "tray.and.arrow.down")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(InkButtonStyle(size: .regular, fullWidth: true))
                .disabled(action.busy)
                .listRowBackground(Color.clear)
            }
        }
    }

    private func row(_ mailbox: CloudPickerMailbox) -> some View {
        let on = selected.contains(mailbox.id)
        return Button {
            if on { selected.remove(mailbox.id) } else { selected.insert(mailbox.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(on ? WTheme.accent : WTheme.inkTertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mailbox.email).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1).truncationMode(.middle)
                    Text(mailbox.appPassword ? "App password · keeps its local connection" : "\(StoreText.provider(mailbox.provider)) · warmup stays on Cloud")
                        .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    if !mailbox.status.isEmpty, mailbox.status != "active" {
                        Text("Off on Cloud (\(mailbox.status))").font(.caption).foregroundStyle(WTheme.warning)
                    }
                    if case .failed(let message)? = outcomes[mailbox.id] {
                        Text(message).font(.caption).foregroundStyle(WTheme.negative)
                    } else if case .unknown(let message)? = outcomes[mailbox.id] {
                        Text(message).font(.caption).foregroundStyle(WTheme.warning)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(progress != nil)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var resultsSection: some View {
        let connected = outcomes.filter { if case .connected = $0.value { return true }; return false }.count
        let failed = outcomes.filter { if case .failed = $0.value { return true }; return false }.count
        let unknown = outcomes.filter { if case .unknown = $0.value { return true }; return false }
        Section {
            if connected > 0 {
                Label("\(connected) connected. Their Cloud warmup history is kept.", systemImage: "checkmark.circle")
                    .foregroundStyle(WTheme.positive)
            }
            if failed > 0 {
                Label("\(failed) not connected. Each shows why below.", systemImage: "xmark.circle")
                    .foregroundStyle(WTheme.negative)
            }
            if !unknown.isEmpty {
                Label("\(unknown.count) unconfirmed. Check Mailboxes on this server for them before trying again.", systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
                // Ones no longer offered can't be shown in the list, so they're named here.
                ForEach(unknown.keys.sorted().filter { id in !mailboxes.contains { $0.id == id } }, id: \.self) { id in
                    if case .unknown(let message)? = outcomes[id] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(known[id]?.email ?? "A Cloud mailbox").font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink)
                            Text(message).font(.caption).foregroundStyle(WTheme.warning)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            let retryable = mailboxes.filter { if case .failed? = outcomes[$0.id] { return true }; if case .unknown? = outcomes[$0.id] { return true }; return false }
            if !retryable.isEmpty, progress == nil {
                Button("Review the \(retryable.count) to try again") { ask(retryable) }
                    .disabled(action.busy)
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Last run")
        }
    }

    // MARK: Derived

    private var families: [CloudPickerFilter] {
        CloudPickerFilter.allCases.filter { family in family != .all && mailboxes.contains { $0.family == family } }
    }

    private var visible: [CloudPickerMailbox] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        return mailboxes.filter { mailbox in
            (filter == .all || mailbox.family == filter)
                && (needle.isEmpty || "\(mailbox.email) \(mailbox.name)".lowercased().contains(needle))
        }
    }

    private var allVisibleSelected: Bool { !visible.isEmpty && visible.allSatisfy { selected.contains($0.id) } }

    /// Only selections still in the list are acted on.
    private var chosen: [CloudPickerMailbox] { mailboxes.filter { selected.contains($0.id) } }

    private var reviewTitle: String {
        guard let review else { return "Connect Cloud mailboxes?" }
        return review.mailboxes.count == 1 ? "Connect \(review.mailboxes.first?.email ?? "this mailbox")?" : "Connect \(review.mailboxes.count) Cloud mailboxes?"
    }

    private func reviewMessage(_ batch: [CloudPickerMailbox]) -> String {
        let smtpOnly = batch.allSatisfy(\.appPassword)
        let credential = smtpOnly
            ? "Each keeps its existing local app-password connection; the passwords don't have to match."
            : "A matching local app-password mailbox switches to Cloud access for a Google or Microsoft sign-in, keeping its campaigns and messages. Cloud app-password mailboxes keep their local connection."
        let names = batch.count <= 5 && batch.count > 1 ? " (\(batch.map(\.email).joined(separator: ", ")))" : ""
        let unsure = batch.filter { if case .unknown? = outcomes[$0.id] { return true }; return false }.count
        let caution = unsure > 0 ? " \(unsure == 1 ? "One of these" : "\(unsure) of these") may already have connected; check Mailboxes first." : ""
        return "They come from your linked Cloud workspace\(names). Cloud keeps sending and receiving their automated warmup, with its history; campaigns send from this server. \(credential) They're connected one at a time, and you can stop between them. Nothing is bought.\(caution)"
    }

    // MARK: Loading

    private func reset() {
        readID += 1
        listVersion += 1
        mailboxes = []
        selected = []
        outcomes = [:]
        known = [:]
        review = nil
        progress = nil
        load = .idle
        loadedFor = env.session.workspaceOwner
    }

    // Reads progress on the main actor; a refresh during a connect run does nothing.
    @MainActor private func pullToRefresh() async {
        if progress == nil { await reload() }
    }

    private func reload() async {
        guard usable, let owner = env.session.workspaceOwner else { return }
        readID += 1
        let id = readID
        load = .loading
        do {
            let page: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("cloud-link/workspace-mailboxes") }
            guard id == readID, owner == env.session.workspaceOwner, usable else { return }
            let rows = page.record.rows("data").map(CloudPickerMailbox.init).filter { !$0.id.isEmpty }
            for mailbox in rows { known[mailbox.id] = mailbox }
            let ids = Set(rows.map(\.id))
            // Leaving the list isn't proof this request connected it; it stays unconfirmed with a pointer to check.
            for (mailboxID, outcome) in outcomes where !ids.contains(mailboxID) {
                if case .unknown = outcome {
                    outcomes[mailboxID] = .unknown("No longer offered here, which suggests it came in, but that isn't confirmed. Check Mailboxes for it.")
                }
            }
            if rows != mailboxes { listVersion += 1 }
            mailboxes = rows
            selected.formIntersection(ids)
            loadedFor = owner
            load = .loaded
        } catch is CancellationError {
            if id == readID, load == .loading { load = mailboxes.isEmpty ? .idle : .loaded }
        } catch {
            guard id == readID, owner == env.session.workspaceOwner else { return }
            if let refusal = Self.refusal(error) {
                // A refusal hides what was read before it.
                listVersion += 1
                mailboxes = []
                selected = []
                load = .refused(refusal)
            } else {
                load = .failed(error.localizedDescription)
            }
        }
    }

    /// A refusal that stops this screen rather than one mailbox.
    private static func refusal(_ error: Error) -> String? {
        if let operatorRefusal = CloudOperatorAccess.refusal(error) { return operatorRefusal }
        guard let error = error as? APIError else { return nil }
        switch error.code {
        case "organization_cancelled", "organization_suspended", "partner_read_only": return error.localizedDescription
        default: break
        }
        if case .unauthorized = error { return error.localizedDescription }
        switch error.httpStatusForMailbox {
        case 403: return error.localizedDescription
        case 404, 501: return "This workspace isn't linked to a Warmbly Cloud workspace."
        default: return nil
        }
    }

    // MARK: Running

    private func ask(_ batch: [CloudPickerMailbox]) {
        guard !batch.isEmpty, !action.busy, progress == nil, usable, let owner = env.session.workspaceOwner else { return }
        review = Review(mailboxes: batch, owner: owner, listVersion: listVersion)
    }

    /// Runs only what was reviewed, only while the same member, workspace, access and list are on screen.
    private func start(_ confirmed: Review) {
        review = nil
        guard !action.busy, progress == nil else { return }
        guard confirmed.owner == env.session.workspaceOwner, usable, confirmed.listVersion == listVersion,
              confirmed.mailboxes.allSatisfy({ mailbox in mailboxes.contains(mailbox) }) else {
            action.error = "The list or your access changed since you reviewed it, so nothing was connected. Review it again."
            return
        }
        stopRequested = false
        let batch = confirmed.mailboxes
        action.run({ try await run(batch, owner: confirmed.owner) }, in: confirmed.owner.orgID)
    }

    /// Connects one at a time. A retry after a fresh sign-in skips what already has an answer.
    private func run(_ batch: [CloudPickerMailbox], owner: WorkspaceOwner) async throws {
        let pending = batch.filter { mailbox in
            if case .connected? = outcomes[mailbox.id] { return false }
            return true
        }
        defer {
            progress = nil
            Task { await reload() }
        }
        for (index, mailbox) in pending.enumerated() {
            guard !stopRequested else { return }
            guard env.session.workspaceOwner == owner, usable else {
                throw WorkspaceIssue("Your access or workspace changed, so the remaining mailboxes weren't connected. Those already connected stay connected.")
            }
            progress = (index, pending.count, mailbox.email)
            do {
                let account: EmailAccount = try await env.api.post("cloud-link/workspace-mailboxes/\(mailbox.id)/adopt")
                outcomes[mailbox.id] = .connected(account.email)
                selected.remove(mailbox.id)
                mailboxes.removeAll { $0.id == mailbox.id }
                listVersion += 1
                if env.session.workspaceOwner == owner { onConnected?(account) }
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                outcomes[mailbox.id] = .unknown("Stopped while it was being sent, so it may have connected. Check Mailboxes before trying again.")
                throw CancellationError()
            } catch let error as RequestScopeError {
                outcomes[mailbox.id] = .unknown("Stopped while it was being sent, so it may have connected. Check Mailboxes before trying again.")
                throw error
            } catch {
                if let unsure = Self.uncertainty(error) {
                    outcomes[mailbox.id] = .unknown(unsure)
                    throw WorkspaceIssue("\(mailbox.email) may or may not have connected, so nothing else was sent. Check Mailboxes for it before reviewing a retry.")
                }
                if let stop = Self.refusal(error) {
                    outcomes[mailbox.id] = .failed(stop)
                    throw WorkspaceIssue("\(stop) The remaining mailboxes weren't connected.")
                }
                outcomes[mailbox.id] = .failed(error.localizedDescription)
            }
        }
    }

    /// Answers that leave it open whether the server connected the mailbox.
    private static func uncertainty(_ error: Error) -> String? {
        guard let error = error as? APIError else { return "No readable answer arrived, so it may have connected. Check Mailboxes." }
        switch error {
        case .network: return "No answer arrived, so it may have connected. Check Mailboxes."
        case .decoding: return "The server answered, but its reply couldn't be read, so it may have connected. Check Mailboxes."
        case .server(let status, _) where status >= 500: return "The server failed partway (\(status)), so it may have connected. Check Mailboxes."
        default: return nil
        }
    }
}
