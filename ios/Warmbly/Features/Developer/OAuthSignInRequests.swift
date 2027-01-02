import SwiftUI

// MARK: - CLI sign-in

/// A workspace the member may approve a CLI into (`ApproveCode`): owned or with API key management, never restricted.
struct DevApprovalWorkspace: Identifiable, Hashable {
    let id: String
    let name: String
    let role: String
    /// Changes with the member's role, permissions, scope or acceptance there, so a review made under the old one lapses.
    let access: String

    /// The name is left out: a rename changes nothing a review decides.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.access == rhs.access }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    @MainActor static func eligible(_ session: SessionStore) -> [DevApprovalWorkspace] {
        guard let userID = session.user?.id else { return [] }
        return session.memberships.compactMap { member in
            guard member.userID.isEmpty || member.userID == userID else { return nil }
            let owner = member.organization?.ownerUserID == userID || member.role == "owner"
            let accepted = member.invitedAt == nil || member.acceptedAt != nil
            guard owner || (accepted && member.accessScope != "restricted" && member.orgPermissions.contains(.manageAPIKeys)) else { return nil }
            let access = [owner ? "owner" : (member.role ?? ""), String(member.permissions ?? 0), member.accessScope ?? "",
                          accepted ? "accepted" : "invited"].joined(separator: "|")
            return DevApprovalWorkspace(id: member.organizationID, name: member.organization?.name ?? "Workspace",
                                        role: owner ? "Owner" : (member.role ?? "Member").workspaceLabel, access: access)
        }
    }
}

/// Approves a code the CLI or an AI agent shows into a chosen workspace; any change to what was reviewed drops the review.
struct CLIAuthorizeView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var code: String
    @State private var review: Review?
    @State private var pickedOrg: String?
    @State private var lookupIssue: String?
    @State private var notice: String?
    @State private var looking = false
    @State private var lookup: Task<Void, Never>?
    @State private var lookupSerial = 0
    @State private var outcome: Outcome?
    @State private var action = WorkspaceAction()
    @State private var confirming: Review?
    @State private var now = Date.now
    /// The code a link brought has been looked up, or couldn't be, so its box may show.
    @State private var opened = false
    @Environment(\.dismiss) private var dismiss

    /// What one lookup showed, and for whom.
    private struct Review: Identifiable, Equatable {
        let input: String
        let code: String
        let target: DevApprovalWorkspace
        let context: SignInApprovalContext
        let serial: Int
        let document: WorkspaceDocument

        var id: Int { serial }
        var granted: [String] { document.strings("granted_scope_names") }
        var expiresAt: Date? { document.devDate("expires_at") }

        static func == (lhs: Review, rhs: Review) -> Bool {
            lhs.serial == rhs.serial && lhs.input == rhs.input && lhs.code == rhs.code && lhs.target == rhs.target && lhs.context == rhs.context
        }
    }

    private enum Outcome: Equatable {
        case approved(workspace: String, scopes: [String], narrowed: Bool)
        case denied
        /// The answer never arrived, so whether a key was made is unknown.
        case unconfirmed(workspace: String)
        /// The answer to a denial never arrived, so whether the code was declined is unknown.
        case denyUnconfirmed
        /// The server answered, but not for what was reviewed.
        case unexpected(workspace: String)
    }

    /// What the field holds: a code, a link to read on the server, or why it is neither.
    private enum Entry: Equatable {
        case code(String)
        case link(String)
        case problem(CLIUserCode.Problem)
    }

    init(code: String = "") {
        _code = State(initialValue: code)
    }

    private var entry: Entry {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("://") || text.hasPrefix("/") { return .link(text) }
        switch CLIUserCode.normalize(text) {
        case let .success(value): return .code(value)
        case let .failure(problem): return .problem(problem)
        }
    }

    private var workspaces: [DevApprovalWorkspace] { DevApprovalWorkspace.eligible(env.session) }
    private var target: DevApprovalWorkspace? { workspaces.first { $0.id == pickedOrg } }
    private var context: SignInApprovalContext? { SignInApprovalContext.current(env.session) }
    private var blocker: String? { SignInApprovalContext.blocker(env.session) }
    private var paused: String? { SignInApprovalContext.pausedReason(env.session) }

    /// The review on screen still describes what approving would do right now.
    private func isCurrent(_ review: Review) -> Bool {
        review.serial == lookupSerial && review.input == code && review.target == target && review.context == context && blocker == nil
    }

    /// Whether an answer for `reviewed` may still change this screen: the same lookup, member, server, sign-in, workspace and access.
    private func owns(_ reviewed: Review) -> Bool {
        reviewed.serial == lookupSerial && reviewed.context == context && reviewed.target == target
    }

    private var current: Review? {
        guard let review, isCurrent(review) else { return nil }
        return review
    }

    private var canLookUp: Bool {
        guard !looking, target != nil, context != nil, blocker == nil else { return false }
        if case .problem = entry { return false }
        return true
    }

    var body: some View {
        // Not a Group: the lookup below must live as long as the screen, whichever part of it shows.
        ZStack {
            if let outcome {
                finished(outcome)
            } else if let blocker {
                ConsentStatus(symbol: "lock", title: "You can’t approve this here", message: blocker) {}
            } else if let review = current {
                details(review)
            } else if looking || (!opened && !code.isEmpty) {
                ConsentLoading()
            } else {
                Form {
                    codeSection
                    if workspaces.count > 1 || (pickedOrg == nil && !workspaces.isEmpty) { workspaceSection }
                }
                .readableMargins(520)
            }
        }
        .navigationTitle("Approve a sign-in")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .task {
            if pickedOrg == nil { pickedOrg = defaultOrg() }
            if review == nil, case .code = entry, canLookUp { find() }
            opened = true
        }
        .task(id: review?.serial) {
            // Redraws when the code on screen expires, so it is never shown as still pending.
            guard let expires = review?.expiresAt, expires > .now else { return }
            try? await Task.sleep(for: .seconds(expires.timeIntervalSinceNow + 0.5))
            now = .now
        }
        .onChange(of: code) {
            // Any edit is a different request: nothing reviewed for the old text carries over.
            guard review?.input != code || looking else { return }
            dropReview()
        }
        .onChange(of: pickedOrg) {
            guard outcome == nil else { return }
            // A lookup still running counts: picking the default workspace must not end the one a link started.
            let looked = review != nil || lookupIssue != nil || looking
            dropReview()
            if looked, canLookUp { find() }
        }
        .onChange(of: context) { old, new in
            guard old?.userID == new?.userID else { return reset() }
            if review != nil || looking {
                dropReview()
                notice = "Your access or workspace changed, so look the code up again."
            }
        }
        .onChange(of: workspaces) {
            if let pickedOrg, !workspaces.contains(where: { $0.id == pickedOrg }) {
                // Never fall back to another workspace on the member's behalf.
                self.pickedOrg = nil
                dropReview()
                notice = "The workspace you picked can’t approve sign-ins anymore. Choose another."
            } else if let review, review.target != target {
                dropReview()
                notice = "Your role in \(review.target.name) changed, so look the code up again."
            }
        }
        .onDisappear {
            lookup?.cancel()
            lookup = nil
            looking = false
        }
    }

    private var codeSection: some View {
        Section {
            TextField("ABCD-EFGH", text: $code)
                .font(WFont.code(20))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .onSubmit { if canLookUp { find() } }
            Button("Look up code", systemImage: "magnifyingglass", action: find)
                .disabled(!canLookUp)
        } header: {
            Text("Your code")
        } footer: {
            if let lookupIssue {
                Text(lookupIssue).foregroundStyle(WTheme.negative)
            } else if case let .problem(problem) = entry, !CLIUserCode.stillTyping(problem) {
                Text(CLIUserCode.message(problem)).foregroundStyle(WTheme.negative)
            } else if let notice {
                Text(notice).foregroundStyle(WTheme.warning)
            } else if workspaces.isEmpty {
                Text("None of your workspaces lets you manage API keys with full access, so you can’t approve a sign-in. Ask an owner or admin.")
            } else {
                Text("The eight characters your terminal or AI agent is showing, or the link it gave you. Codes last ten minutes.")
            }
        }
    }

    private var workspaceSection: some View {
        Section {
            Picker("Workspace", selection: $pickedOrg) {
                if pickedOrg == nil { Text("Choose a workspace").tag(String?.none) }
                ForEach(workspaces) { workspace in
                    VStack(alignment: .leading) {
                        Text(workspace.name)
                        Text(workspace.role).font(.caption).foregroundStyle(WTheme.inkSecondary)
                    }
                    .tag(String?.some(workspace.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(action.busy)
        } header: {
            Text("Sign in to workspace")
        } footer: {
            Text("The key is created in this workspace, with what your role there allows.")
        }
    }

    @ViewBuilder private func details(_ review: Review) -> some View {
        let status = review.document.text("status")
        if status == "pending", (review.expiresAt ?? .distantPast) <= max(now, Date.now) {
            ConsentStatus(symbol: "clock.badge.xmark", title: "This code has expired", message: "Start the sign-in again to get a new one.") { differentCode }
        } else if status == "pending" {
            pending(review)
        } else if status == "denied" {
            ConsentStatus(symbol: "xmark", title: "Request denied", message: "Start the sign-in again if you changed your mind.") { differentCode }
        } else {
            ConsentStatus(symbol: "checkmark", title: "This code was already used",
                          message: "If you’re still being asked for one, start the sign-in again to get a new code.") { differentCode }
        }
    }

    private func pending(_ review: Review) -> some View {
        let request = review.document
        let name = Self.name(request)
        // The name is only a claim, so even the CLI's own is never presented as confirmed.
        let claimsCLI = Self.claimsCLI(name)
        let host = request.text("hostname")
        let granted = review.granted
        let withheld = request.strings("scope_names").filter { !granted.contains($0) }
        return ConsentReview {
            ConsentIdentity(title: "\(name) wants access to \((target ?? review.target).name)", note: host.isEmpty ? nil : "Says it’s on \(host)") {
                ConsentMark(symbol: claimsCLI ? "terminal" : "sparkles")
            } details: {
                ConsentFact(label: "Code", value: review.code, detail: "Expires \(request.devWhen("expires_at", "soon"))", code: true) { startOver() }
                    .disabled(action.busy)
                if workspaces.count > 1 {
                    ConsentWorkspaceMenu(workspaces: workspaces.map { ($0.id, $0.name) },
                                         selection: Binding(get: { pickedOrg ?? "" }, set: { pickedOrg = $0 }))
                        .disabled(action.busy)
                }
            }
        } access: {
            VStack(alignment: .leading, spacing: 16) {
                AccessWarning(text: claimsCLI
                    ? "It says it’s the Warmbly CLI, but could be made by someone else. Authorize it only if you just ran warmbly auth yourself."
                    : "It chose its own name and could be made by someone else. Authorize it only if you trust it and started this yourself.")
                ConsentAccess(granted: granted, withheld: withheld,
                              empty: "Your role in this workspace allows none of what it asked for.",
                              listFooter: "You can revoke access in API keys at any time.") {
                    accessFooter(granted: granted, withheld: withheld)
                }
            }
        } actions: {
            ConsentActions(note: paused ?? "Check that the code you were shown is \(review.code).",
                           noteColor: paused == nil ? WTheme.inkSecondary : WTheme.warning,
                           denyDisabled: action.busy || paused != nil,
                           approveDisabled: granted.isEmpty || action.busy || paused != nil,
                           onDeny: { deny(review) }, onApprove: { confirming = review })
                .confirmationDialog("Approve this sign-in?", isPresented: Binding(
                    get: { confirming != nil },
                    set: { if !$0 { confirming = nil } }
                ), titleVisibility: .visible, presenting: confirming) { review in
                    if isCurrent(review) {
                        Button("Authorize") { approve(review) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { review in
                    Text("It creates an API key in \((target ?? review.target).name) for \(Self.name(review.document)) with the access listed.")
                }
        }
    }

    private var differentCode: some View {
        Button("Use a different code") { startOver() }
            .disabled(action.busy)
    }

    private func startOver() {
        code = ""
        dropReview()
    }

    private static func name(_ request: WorkspaceDocument) -> String { request.text("client_name", "Warmbly CLI") }

    private static func claimsCLI(_ name: String) -> Bool {
        name.range(of: #"\bCLI\b"#, options: .regularExpression) != nil
    }

    private func accessFooter(granted: [String], withheld: [String]) -> Text {
        var lines: [String] = []
        if !granted.isEmpty, AccessSummary.staysInside(granted) {
            let warms = granted.contains { $0.lowercased() == "write_emails" }
            lines.append("It can’t launch campaigns, send messages or buy anything." + (warms ? " Warmup can still send email." : ""))
        }
        if !granted.isEmpty, !withheld.isEmpty {
            lines.append("Your role leaves out \(withheld.count) of the permissions it asked for.")
        }
        return Text(lines.joined(separator: " "))
    }

    @ViewBuilder private func finished(_ outcome: Outcome) -> some View {
        switch outcome {
        case let .approved(workspace, scopes, narrowed):
            ConsentStatus(symbol: "checkmark", color: WTheme.positive, title: "Connected",
                          message: "It can now work in \(workspace). Go back to where you started it."
                              + (narrowed ? " Your role changed meanwhile, so the key holds less than was shown: \(scopes.map(\.workspaceLabel).joined(separator: ", "))." : "")) { closing }
        case .denied:
            ConsentStatus(symbol: "xmark", title: "Request denied", message: "Nothing was shared.") { closing }
        case let .unconfirmed(workspace):
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Couldn’t confirm the approval",
                          message: "If it signed in, you’re done. Otherwise look the code up again, or check API keys in \(workspace).") { lookAgain }
        case .denyUnconfirmed:
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Couldn’t confirm the denial",
                          message: "Look the code up to see whether it’s still waiting before doing anything else.") { lookAgain }
        case let .unexpected(workspace):
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Check your API keys",
                          message: "The server answered in a way Warmbly didn’t expect. Check API keys in \(workspace) before using it, and revoke any key you don’t recognize.") { closing }
        }
    }

    @ViewBuilder private var closing: some View {
        Button("Done") { dismiss() }.buttonStyle(ConsentButtonStyle(prominent: true))
        approveAnother
    }

    @ViewBuilder private var lookAgain: some View {
        Button("Look up the code again") {
            outcome = nil
            if canLookUp { find() }
        }
        .buttonStyle(ConsentButtonStyle(prominent: true))
        approveAnother
    }

    private var approveAnother: some View {
        Button("Approve another code") {
            code = ""
            reset()
        }
    }

    private func defaultOrg() -> String? {
        let options = workspaces
        if let open = env.session.currentOrgID, options.contains(where: { $0.id == open }) { return open }
        return options.count == 1 ? options[0].id : nil
    }

    /// Forgets the lookup on screen; a running decision then fails its own `isCurrent` check.
    private func clearLookup() {
        lookup?.cancel()
        lookup = nil
        lookupSerial += 1
        looking = false
        review = nil
        lookupIssue = nil
        notice = nil
        confirming = nil
    }

    private func dropReview() {
        clearLookup()
        action.abandon()
    }

    private func reset() {
        dropReview()
        outcome = nil
        pickedOrg = defaultOrg()
    }

    private func find() {
        guard let context, blocker == nil, let target else { return }
        let input = code
        let entry = self.entry
        if case let .problem(problem) = entry {
            lookupIssue = CLIUserCode.message(problem)
            return
        }
        clearLookup()
        let serial = lookupSerial
        looking = true
        lookup = Task {
            defer { if serial == lookupSerial { looking = false } }
            do {
                let value: String
                switch entry {
                case let .code(normalized):
                    value = normalized
                case let .link(raw):
                    // A link only from this server's own dashboard, read exactly as the CLI prints it.
                    let base = try await PastedToken.linkBase(env.api)
                    guard base.current else { throw RequestScopeError.serverChanged }
                    value = try Self.code(fromLink: raw, dashboard: base.url)
                case .problem:
                    return
                }
                try Task.checkCancellation()
                guard serial == lookupSerial, input == code, self.context == context, self.target == target else { return }
                let found: WorkspaceDocument = try await env.api.get("auth/cli/codes/\(value)", query: ["organization_id": target.id])
                guard !Task.isCancelled, serial == lookupSerial, input == code, self.context == context, self.target == target else { return }
                if let problem = Self.problem(with: found, code: value) { throw WorkspaceIssue(problem) }
                review = Review(input: input, code: value, target: target, context: context, serial: serial, document: found)
            } catch is CancellationError {
                return
            } catch {
                guard serial == lookupSerial, input == code else { return }
                lookupIssue = error.localizedDescription
            }
        }
    }

    /// The code in a pasted CLI link on this server's dashboard, or why it can't be read.
    private static func code(fromLink raw: String, dashboard: URL?) throws -> String {
        switch AppLinkParser.parse(raw, dashboard: dashboard) {
        case let .success(.cliReview(code)):
            return code
        case let .failure(.otherServer(host)):
            if dashboard == nil {
                throw WorkspaceIssue("This server hasn’t published its dashboard address (APP_URL), so a pasted link can’t be checked. Type the code you were shown instead.")
            }
            throw WorkspaceIssue("That link is for \(host), not the server this app is signed in to. Type the code you were shown instead.")
        case .failure(.malformed):
            throw WorkspaceIssue("That link’s code can’t be read. Type the eight-character code you were shown instead.")
        case .success, .failure(.unsupported):
            throw WorkspaceIssue("That’s a link to this server’s dashboard, but not a sign-in to approve.")
        }
    }

    /// Why a lookup answer can't be shown as the request that was asked for, or nil.
    private static func problem(with found: WorkspaceDocument, code: String) -> String? {
        let unreadable = "The server’s answer couldn’t be read, so nothing is shown. Look the code up again."
        guard found.text("user_code") == code else { return "The server answered for a different code, so nothing is shown. Look it up again." }
        guard found.devDate("expires_at") != nil, ["pending", "approved", "denied"].contains(found.text("status")) else { return unreadable }
        if found.text("status") == "pending" {
            guard found["granted_scopes"] != nil else { return "This server didn’t say what approving would grant, so it can’t be approved here." }
            guard Set(found.strings("granted_scope_names")).isSubset(of: Set(found.strings("scope_names"))) else { return unreadable }
        }
        return nil
    }

    private func approve(_ reviewed: Review) {
        confirming = nil
        guard isCurrent(reviewed) else {
            lookupIssue = "The request on screen changed, so nothing was approved. Review it again."
            return
        }
        action.run({
            guard isCurrent(reviewed), paused == nil else {
                throw WorkspaceIssue("The request on screen changed, so nothing was approved. Review it again.")
            }
            guard (reviewed.expiresAt ?? .distantPast) > .now else {
                throw WorkspaceIssue("This code has expired. Start the sign-in again to get a new one.")
            }
            let answer: WorkspaceValue
            do {
                answer = try await env.api.change(.post, "auth/cli/codes/\(reviewed.code)/approve", ["organization_id": .string(reviewed.target.id)])
            } catch let failure as APIError where failure.code == "reauth_required" {
                throw failure
            } catch let failure where SignInReviewOutcome.refused(failure) {
                // Nothing was approved; a refusal for an older review says nothing about the one on screen.
                guard owns(reviewed) else { return }
                // Resolved elsewhere or expired meanwhile: show what the server holds now.
                if let code = (failure as? APIError)?.code, code == "cli_auth_code_used" || code == "cli_auth_code_not_found" { find() }
                throw failure
            } catch {
                if owns(reviewed) {
                    outcome = .unconfirmed(workspace: reviewed.target.name)
                } else if SignInReviewOutcome.sameMember(reviewed.context, env.session) {
                    notice = "An earlier approval of \(reviewed.code) in \(reviewed.target.name) may have gone through. Look the code up to see its status, or check API keys there."
                }
                return
            }
            guard owns(reviewed) else {
                if SignInReviewOutcome.sameMember(reviewed.context, env.session) {
                    notice = "\(reviewed.code) was approved in \(reviewed.target.name) before your access or workspace changed. Check API keys there and revoke the key if you didn’t mean it."
                }
                return
            }
            outcome = Self.settled(answer.record, reviewed)
        }, announce: true)
    }

    /// The approval as the server recorded it: the code reviewed, in the workspace reviewed, holding no more than was shown.
    private static func settled(_ record: WorkspaceDocument, _ reviewed: Review) -> Outcome {
        let scopes = record.strings("scope_names")
        guard record.text("user_code") == reviewed.code, record.text("status") == "approved",
              record.text("organization_id").lowercased() == reviewed.target.id.lowercased(),
              !scopes.isEmpty, Set(scopes).isSubset(of: Set(reviewed.granted)) else {
            return .unexpected(workspace: reviewed.target.name)
        }
        return .approved(workspace: reviewed.target.name, scopes: scopes, narrowed: scopes.count < reviewed.granted.count)
    }

    private func deny(_ reviewed: Review) {
        guard isCurrent(reviewed) else { return }
        action.run({
            guard isCurrent(reviewed), paused == nil else {
                throw WorkspaceIssue("The request on screen changed, so nothing was declined. Review it again.")
            }
            do {
                _ = try await env.api.change(.post, "auth/cli/codes/\(reviewed.code)/deny")
            } catch let failure where SignInReviewOutcome.refused(failure) {
                guard owns(reviewed) else { return }
                // Already resolved or expired, possibly by an earlier denial: show what the server holds now.
                if (failure as? APIError)?.code == "cli_auth_code_not_found" { find() }
                throw failure
            } catch {
                if owns(reviewed) {
                    outcome = .denyUnconfirmed
                } else if SignInReviewOutcome.sameMember(reviewed.context, env.session) {
                    notice = "Warmbly couldn’t confirm an earlier denial of \(reviewed.code). Look the code up to see its status."
                }
                return
            }
            guard owns(reviewed) else {
                if SignInReviewOutcome.sameMember(reviewed.context, env.session) {
                    notice = "\(reviewed.code) was declined before your access or workspace changed."
                }
                return
            }
            outcome = .denied
        }, announce: false)
    }
}

// MARK: - OAuth consent

/// Takes an app's authorization link, pasted or typed, and opens its consent screen.
struct OAuthConsentEntryView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var link = ""
    @State private var params: [String: String]?
    @State private var issue: String?
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                TextField("https://…/oauth/authorize?client_id=…", text: $link, axis: .vertical)
                    .lineLimit(1...5)
                    .font(WFont.code(13))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                PasteButton(payloadType: String.self) { values in
                    if let first = values.first { link = first }
                }
                Button("Review request", systemImage: "arrow.right.circle") { open() }
                    .disabled(link.trimmedField.isEmpty || checking)
            } header: {
                Text("Authorization link")
            } footer: {
                if let issue {
                    Text(issue).foregroundStyle(WTheme.negative)
                } else {
                    Text("The link an app opens when it asks to connect to Warmbly. Nothing is approved until you choose Authorize.")
                }
            }
        }
        .navigationTitle("Authorization link")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: link) { issue = nil }
        .navigationDestination(item: Binding(get: { params.map(ConsentParams.init) }, set: { params = $0?.values })) { item in
            OAuthConsentView(params: item.values)
        }
    }

    private func open() {
        issue = nil
        let raw = link
        let found: [String: String]
        switch OAuthConsentView.parse(raw) {
        case .success(let values): found = values
        case .failure(let failure):
            issue = failure.message
            return
        }
        checking = true
        Task {
            defer { checking = false }
            do {
                let base = try await PastedToken.linkBase(env.api)
                guard base.current, raw == link else { return }
                if let problem = OAuthConsentView.dashboardIssue(raw, base: base.url) {
                    issue = problem
                    return
                }
                params = found
            } catch {
                guard raw == link else { return }
                issue = error.localizedDescription
            }
        }
    }

    private struct ConsentParams: Hashable, Identifiable {
        let values: [String: String]
        var id: Self { self }
    }
}

/// OAuth consent bound to the scope it loaded in; switching workspace holds it in `PendingSignInReview`.
struct OAuthConsentView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    let params: [String: String]
    @State private var reviewed: Reviewed?
    @State private var loadSerial = 0
    @State private var issue: String?
    @State private var needsWorkspace = false
    @State private var launch = false
    @State private var finished: Finished?
    @State private var openFailed = false
    /// Set once an approval may have reached the server; nothing asks again on this screen.
    @State private var attempted = false
    @State private var action = WorkspaceAction()
    @State private var switchTarget: DevSwitchTarget?
    @State private var switching = false
    @Environment(\.dismiss) private var dismiss

    /// What one load showed, and for whom.
    private struct Reviewed {
        let context: SignInApprovalContext
        let serial: Int
        let info: WorkspaceDocument
    }

    private enum Finished: Equatable {
        case approved(app: String, url: URL)
        case denied(app: String, url: URL?)
        /// The answer never arrived, so whether a code was issued is unknown.
        case unconfirmed(app: String)
        /// The server answered with a return address that isn't the app's registered one.
        case unverified(app: String)
        /// Approved, but the member, workspace or access changed before the app was opened.
        case notReturned(app: String)
    }

    private static let unavailable = "Warmbly can’t confirm the workspace right now. Review the request again in a moment."
    private static let changed = "Your account, workspace or access changed. Review the request again."

    /// Reads an authorize link's parameters as the server's form reader does, refusing a link that repeats one.
    static func parse(_ raw: String) -> Result<[String: String], WorkspaceIssue> {
        guard let parts = URLComponents(string: raw.trimmedField), parts.path.hasSuffix("/oauth/authorize"), parts.fragment == nil,
              let items = OAuthCallback.formItems(parts), !items.isEmpty else {
            return .failure(WorkspaceIssue("That isn’t an authorization link. It ends in /oauth/authorize followed by the app’s details."))
        }
        var found: [String: String] = [:]
        for item in items {
            guard found[item.name] == nil else { return .failure(WorkspaceIssue("The link repeats \(item.name), so it can’t be trusted.")) }
            found[item.name] = item.value
        }
        guard !(found["client_id"] ?? "").isEmpty else { return .failure(WorkspaceIssue("The link doesn’t name an app.")) }
        return .success(found)
    }

    /// Why a link can't be reviewed: it must be at `/oauth/authorize` on the server's published dashboard (`app_url`).
    static func dashboardIssue(_ raw: String, base: URL?) -> String? {
        DevPastedLink.issue(raw, route: "/oauth/authorize", base: base,
                            noBase: "This server hasn’t published its dashboard address (APP_URL), so a pasted link can’t be checked. Start connecting again from the app, on a device signed in to this server.")
    }

    private var context: SignInApprovalContext? { SignInApprovalContext.current(env.session) }

    private func isCurrent(_ reviewed: Reviewed) -> Bool {
        reviewed.serial == loadSerial && reviewed.context == context && SignInApprovalContext.blocker(env.session) == nil
    }

    private var info: WorkspaceDocument? {
        guard let reviewed, reviewed.context == context else { return nil }
        return reviewed.info
    }

    private var scopes: [String] { info?.strings("scopes") ?? [] }
    private var launchOffered: Bool { info?.object("launch_campaigns").flag("allowed") ?? false }
    private var grantLaunch: Bool { launchOffered && launch }
    private var missingPermissions: Bool { (info?.flag("requires_all_scopes") ?? false) && !(info?.strings("withheld_scopes").isEmpty ?? true) }
    private var paused: String? { SignInApprovalContext.pausedReason(env.session) }

    /// The workspace a GraphKit workspace link was made for, when it isn't the one open.
    private var wrongWorkspace: String? {
        guard let info, info.flag("verified"), info.text("client_id") == "wmcid_graphkit_workspace",
              let expected = params["warmbly_organization_id"], !expected.isEmpty,
              expected.lowercased() != info.text("organization_id").lowercased() else { return nil }
        return expected
    }

    private var workspaces: [DevSwitchTarget] {
        env.session.memberships.map {
            DevSwitchTarget(id: $0.organizationID, name: $0.organization?.name ?? "Workspace")
        }
    }

    var body: some View {
        ZStack {
            if let finished {
                finishedStatus(finished)
            } else if let issue {
                issueStatus(issue)
            } else if let info {
                content(info)
            } else {
                ConsentLoading()
            }
        }
        .navigationTitle("Connect an app")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: context) { await review() }
        .workspaceAction(action)
        .disabled(switching)
        .confirmationDialog(
            "Review in \(switchTarget?.name ?? "this workspace")?",
            isPresented: Binding(get: { switchTarget != nil }, set: { if !$0 { switchTarget = nil } }),
            titleVisibility: .visible,
            presenting: switchTarget
        ) { target in
            Button("Switch workspace") { switchWorkspace(to: target) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The app is connected to the workspace you’re in, so Warmbly switches there and shows this request again. Nothing is approved until you choose Authorize.")
        }
    }

    private var workspaceMenu: some View {
        ConsentWorkspaceMenu(workspaces: workspaces.map { ($0.id, $0.name) }, selection: Binding(
            get: { env.session.currentOrgID ?? "" },
            set: { id in
                guard id != env.session.currentOrgID else { return }
                switchTarget = workspaces.first { $0.id == id }
            }
        ))
        .disabled(switching || action.busy || attempted)
    }

    private func issueStatus(_ issue: String) -> some View {
        ConsentStatus(symbol: needsWorkspace ? "building.2" : "exclamationmark.triangle",
                      color: needsWorkspace ? WTheme.inkSecondary : WTheme.negative,
                      title: needsWorkspace ? "Choose a workspace" : "This request can’t be reviewed", message: issue) {
            if workspaces.count > 1 || needsWorkspace {
                Menu(env.session.currentOrg?.name ?? "Choose a workspace") {
                    ForEach(workspaces) { target in
                        Button(target.name) { switchTarget = target }.disabled(target.id == env.session.currentOrgID)
                    }
                }
                .disabled(switching || action.busy || attempted)
            }
            if !needsWorkspace, SignInApprovalContext.blocker(env.session) == nil {
                Button("Try again") { Task { await review() } }.buttonStyle(ConsentButtonStyle(prominent: true))
            }
        }
    }

    private func content(_ info: WorkspaceDocument) -> some View {
        let name = info.text("name", "This app")
        let verified = info.flag("verified")
        let withheld = info.strings("withheld_scopes")
        return ConsentReview {
            ConsentIdentity(title: "\(name) wants access to \(info.text("organization_name", "your workspace"))",
                            eyebrow: verified ? "Verified" : "Unverified app",
                            eyebrowColor: verified ? WTheme.positive : WTheme.warning,
                            note: info.text("description").isEmpty ? nil : info.text("description")) {
                if info.text("logo_url").hasPrefix("https://") {
                    DevLogo(url: info.text("logo_url"), symbol: "puzzlepiece.extension", size: 52)
                } else {
                    ConsentMark(symbol: "puzzlepiece.extension")
                }
            } details: {
                if workspaces.count > 1 { workspaceMenu }
                if DevURL.web(info.text("website_url")) {
                    ConsentFact(label: "Website", value: DevURL.host(info.text("website_url")))
                }
                ConsentFact(label: "Sends you back to", value: Self.sentenceStart(OAuthCallback.destination(info.text("redirect_uri"))))
            }
        } access: {
            VStack(alignment: .leading, spacing: 16) {
                if !verified {
                    AccessWarning(text: (info.flag("self_registered")
                        ? "It chose its own name and could be made by someone else."
                        : "It was made by someone outside Warmbly, and Warmbly has not reviewed it.")
                        + " Authorize it only if you trust it and started this yourself.")
                }
                if let expected = wrongWorkspace { wrongWorkspaceNotice(expected) }
                ConsentAccess(granted: scopes, withheld: withheld, empty: "No permissions your role allows.",
                              listFooter: "You can revoke the app at any time under Apps you’ve authorized.") {
                    if !withheld.isEmpty {
                        Text("Asked for but outside your role, so not granted: \(withheld.map(\.workspaceLabel).joined(separator: ", "))")
                            .foregroundStyle(WTheme.warning)
                    }
                }
                if launchOffered { launchToggle }
            }
        } actions: {
            ConsentActions(note: actionNote(name), noteColor: paused == nil ? WTheme.inkSecondary : WTheme.warning,
                           denyDisabled: switching || attempted,
                           approveDisabled: missingPermissions || wrongWorkspace != nil || (!grantLaunch && scopes.isEmpty) || switching || attempted || paused != nil,
                           onDeny: { if let reviewed { deny(reviewed) } }, onApprove: { if let reviewed { approve(reviewed) } })
        }
    }

    /// "an app on this device" on a line of its own; an address keeps its spelling.
    private static func sentenceStart(_ text: String) -> String {
        text.contains(" ") ? text.prefix(1).uppercased() + text.dropFirst() : text
    }

    private func actionNote(_ name: String) -> String {
        if let paused { return paused }
        if missingPermissions { return "\(name) needs every permission it asked for, and your role doesn’t include all of them." }
        return "You can revoke this access at any time."
    }

    private func wrongWorkspaceNotice(_ expected: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let target = workspaces.first(where: { $0.id.lowercased() == expected.lowercased() }) {
                Text("This link is for another Warmbly workspace.")
                Button("Switch to \(target.name)") { switchTarget = target }
                    .fontWeight(.medium)
                    .frame(minHeight: 44)
                    .disabled(switching || attempted)
            } else {
                Text("Sign in with access to the Warmbly workspace where you started this connection.")
            }
        }
        .font(.subheadline)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var launchToggle: some View {
        Toggle(isOn: $launch) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Launch campaigns and allow sending").font(.subheadline.weight(.semibold)).foregroundStyle(WTheme.ink)
                Text("The app can then launch and pause campaigns, run placement tests and send real email from your mailboxes. You can take this back later without disconnecting it.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(attempted)
        .padding(14)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder private func finishedStatus(_ finished: Finished) -> some View {
        switch finished {
        case let .approved(app, url):
            ConsentStatus(symbol: "checkmark", color: WTheme.positive, title: "Approved",
                          message: returnProblem(url) ?? "\(app) is finishing the connection.") { returnControls(url) }
        case let .denied(app, url):
            ConsentStatus(symbol: "xmark", title: "Request denied",
                          message: "Nothing was shared with \(app)."
                              + (url == nil ? " Close the app’s sign-in window yourself." : returnProblem(url).map { " " + $0 } ?? "")) { returnControls(url) }
        case let .unconfirmed(app):
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Couldn’t confirm the approval",
                          message: "Warmbly won’t ask again for \(app). Start connecting again from the app, and check Apps you’ve authorized.") { done }
        case let .unverified(app):
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Approved, but not opened",
                          message: "The return address didn’t match what \(app) registered, so Warmbly didn’t open it. You can revoke it under Apps you’ve authorized.") { done }
        case let .notReturned(app):
            ConsentStatus(symbol: "exclamationmark.triangle", color: WTheme.warning, title: "Approved, but not opened",
                          message: "Your account, workspace or access changed first, so Warmbly didn’t open \(app). Start connecting again from the app if it’s still waiting.") { done }
        }
    }

    private var done: some View {
        Button("Done") { dismiss() }.buttonStyle(ConsentButtonStyle(prominent: true))
    }

    private func returnProblem(_ url: URL?) -> String? {
        guard openFailed, let url else { return nil }
        return "Warmbly couldn’t open \(OAuthCallback.destination(url.absoluteString)). Switch back to the app yourself."
    }

    @ViewBuilder private func returnControls(_ url: URL?) -> some View {
        done
        if openFailed, let url {
            Button("Try opening it again") { open(url) }
        }
    }

    /// The server's own wording first: OAuth errors carry `error_description`, the rest `message`.
    private static func message(_ error: Error) -> String {
        guard case let APIError.server(_, payload) = error, let payload else { return error.localizedDescription }
        if let message = payload.errorDescription, !message.isEmpty { return message }
        if let message = payload.message, !message.isEmpty { return message }
        switch payload.error ?? "" {
        case "invalid_client": return "This app is unknown, turned off or suspended."
        case "invalid_scope": return "The app asked for permissions it can’t have."
        case "invalid_request": return "This authorization request is invalid or no longer current. Start connecting again from the app."
        case "access_denied": return "You can’t authorize apps in this workspace."
        default: return error.localizedDescription
        }
    }

    private static func noWorkspace(_ error: Error) -> Bool {
        guard case let APIError.server(_, payload) = error else { return false }
        return payload?.message == "no organization selected" || payload?.code == "no_organization"
    }

    /// Why a loaded review isn't the request on screen, for this workspace, or nil.
    private static func mismatch(_ info: WorkspaceDocument, params: [String: String], context: SignInApprovalContext) -> String? {
        guard info.text("organization_id").lowercased() == context.orgID.lowercased(), !info.text("issuer").isEmpty,
              info.text("client_id") == (params["client_id"] ?? ""), info.text("state") == (params["state"] ?? "") else {
            return unavailable
        }
        guard info.text("redirect_uri") == (params["redirect_uri"] ?? ""), OAuthCallback.registered(info.text("redirect_uri")) != nil else {
            return "This app’s return address isn’t one Warmbly can open."
        }
        return nil
    }

    private func review() async {
        loadSerial += 1
        let serial = loadSerial
        let context = self.context
        issue = nil
        needsWorkspace = false
        if reviewed?.context != context { reviewed = nil }
        guard env.session.currentOrgID != nil else {
            needsWorkspace = true
            issue = "Choose a workspace to review this request in."
            return
        }
        // Still switching or loading: the task runs again when the session settles.
        guard let context else { return }
        if let blocker = SignInApprovalContext.blocker(env.session) {
            needsWorkspace = env.session.restricted
            issue = blocker
            return
        }
        // A held request is done once it shows for the member, server and workspace it was held for.
        if let held = PendingSignInReview.shared.entry, held.request == .oauth(params: params),
           held.userID == context.userID, held.origin == context.origin, held.orgID == context.orgID {
            PendingSignInReview.shared.consume(.oauth(params: params))
        }
        do {
            let loaded: WorkspaceDocument = try await env.api.get("oauth/authorize/details", query: params.mapValues { Optional($0) })
            guard !Task.isCancelled, serial == loadSerial, self.context == context else { return }
            if let problem = Self.mismatch(loaded, params: params, context: context) { throw WorkspaceIssue(problem) }
            launch = loaded.object("launch_campaigns").flag("default")
            reviewed = Reviewed(context: context, serial: serial, info: loaded)
        } catch is CancellationError {
            return
        } catch {
            guard serial == loadSerial, self.context == context else { return }
            reviewed = nil
            needsWorkspace = Self.noWorkspace(error)
            issue = needsWorkspace ? "Choose a workspace to review this request in." : Self.message(error)
        }
    }

    private func switchWorkspace(to target: DevSwitchTarget) {
        guard !switching, !attempted, let userID = env.session.user?.id else { return }
        switching = true
        reviewed = nil
        action.abandon()
        PendingSignInReview.shared.hold(.oauth(params: params), userID: userID, origin: APIClient.originKey(), orgID: target.id)
        Task {
            defer { switching = false }
            do {
                try await env.session.switchOrganization(target.id)
            } catch {
                PendingSignInReview.shared.clear()
                issue = error.localizedDescription
            }
        }
    }

    private func approve(_ reviewed: Reviewed) {
        guard isCurrent(reviewed), !attempted else {
            issue = Self.changed
            return
        }
        let info = reviewed.info
        let org = reviewed.context.orgID
        let scopes = info.strings("scopes")
        let withLaunch = grantLaunch
        // A launch-only approval names launching explicitly.
        let granted = withLaunch && (!info.flag("self_registered") || scopes.isEmpty) ? scopes + ["send_campaigns"] : scopes
        var consent: WorkspaceDocument = [
            "response_type": .string(params["response_type"] ?? "code"),
            "client_id": .string(params["client_id"] ?? ""),
            "redirect_uri": .string(params["redirect_uri"] ?? ""),
            "scope": .string(granted.joined(separator: " ")),
            "state": .string(params["state"] ?? ""),
            "code_challenge": .string(params["code_challenge"] ?? ""),
            "code_challenge_method": .string(params["code_challenge_method"] ?? "")
        ]
        if info["launch_campaigns"] != nil { consent["launch_campaigns"] = .bool(withLaunch) }
        let issuer = info.text("issuer")
        let app = info.text("name", "The app")
        let body: WorkspaceDocument = ["organization_id": .string(org), "issuer": .string(issuer), "consent": .object(consent)]
        action.run({
            guard isCurrent(reviewed), !attempted, paused == nil, wrongWorkspace == nil, grantLaunch == withLaunch else { throw WorkspaceIssue(Self.changed) }
            let response: WorkspaceValue
            do {
                response = try await env.api.change(.post, "oauth/authorize", body)
            } catch let failure as APIError where failure.code == "reauth_required" {
                throw failure
            } catch let failure where SignInReviewOutcome.refused(failure) {
                // Nothing was issued; a refusal for an older review says nothing about the one on screen.
                guard isCurrent(reviewed) else { return }
                throw WorkspaceIssue(Self.message(failure))
            } catch {
                // A code may have been issued, so this member never asks again from this screen.
                guard SignInReviewOutcome.sameMember(reviewed.context, env.session) else { return }
                attempted = true
                finished = .unconfirmed(app: app)
                return
            }
            // Issued from here on: this screen never asks again, and only the review it answers may open the app.
            guard SignInReviewOutcome.sameMember(reviewed.context, env.session) else { return }
            attempted = true
            guard let url = OAuthCallback.approved(response.record.text("redirect_url"), registered: info.text("redirect_uri"),
                                                   issuer: issuer, state: params["state"] ?? "") else {
                finished = .unverified(app: app)
                return
            }
            guard !Task.isCancelled, isCurrent(reviewed) else {
                finished = .notReturned(app: app)
                return
            }
            finished = .approved(app: app, url: url)
            open(url)
        }, in: org)
    }

    /// Denies like the web: redirects to the server-matched app address with `error=access_denied`, the issuer and state.
    private func deny(_ reviewed: Reviewed) {
        guard isCurrent(reviewed), !attempted else {
            issue = Self.changed
            return
        }
        let info = reviewed.info
        let app = info.text("name", "the app")
        let url = OAuthCallback.denied(registered: info.text("redirect_uri"), issuer: info.text("issuer"), state: info.text("state"))
        action.abandon()
        finished = .denied(app: app, url: url)
        if let url { open(url) }
    }

    private func open(_ url: URL) {
        openFailed = false
        openURL(url) { accepted in
            if !accepted { openFailed = true }
        }
    }
}

/// A workspace the consent screen can switch to.
struct DevSwitchTarget: Identifiable, Hashable {
    let id: String
    let name: String
}
