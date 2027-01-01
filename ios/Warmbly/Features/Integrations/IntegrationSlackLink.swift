import SwiftUI

/// Links the signed-in member to a Slack account from the code Warmbly sent in Slack. Nothing links until the member confirms the reviewed account.
struct IntegrationSlackLinkView: View {
    @Environment(AppEnvironment.self) private var env
    /// A code from a `/slack/link?code=` link the app was opened with.
    var initialCode = ""
    /// Held only in memory, cleared once read and on any change of account, workspace or access.
    @State private var entered = ""
    @State private var reveal = false
    @State private var review: Review?
    @State private var linked: Linked?
    /// A confirm whose answer was lost; it is inspected, never sent again blindly.
    @State private var uncertain: Review?
    @State private var problem: String?
    @State private var generation = 0
    @State private var openedInitial = false
    @State private var action = WorkspaceAction()

    /// Who, where and under which sign-in a code was read.
    private struct Scope: Equatable {
        let userID: String
        let orgID: String?
        let server: String
        let identity: Int
        let access: String
    }

    /// The exact account, team and workspace the member reviewed.
    private struct Review {
        let code: String
        let preview: WorkspaceDocument
        let scope: Scope
        var orgID: String { preview.text("organization_id") }
        var slackUserID: String { preview.text("slack_user_id") }
        var slackTeamID: String { preview.text("slack_team_id") }
        var expires: Date? { IntegrationSlackMyLinkSection.date(preview.text("expires_at")) }
        var expired: Bool { expires.map { $0 <= .now } ?? false }
        var person: String { preview.text("slack_user_name", "Your Slack account") }
        var team: String { preview.text("slack_team_name", "the Slack workspace") }
        var workspace: String { preview.text("organization_name", "the Warmbly workspace") }
    }

    private struct Linked {
        let review: Review
        let notes: [String]
    }

    private var allowed: Bool { !env.session.restricted && env.session.user != nil }

    var body: some View {
        Form {
            if !allowed {
                Section {
                    Label("Your access in this workspace is limited to specific campaigns and mailboxes, so Slack linking isn't available here. Open a workspace where you have full access, then open the link again.",
                          systemImage: "lock")
                        .foregroundStyle(.secondary)
                }
            } else if let linked {
                done(linked)
            } else if let review {
                reviewSections(review)
            } else {
                entry
            }
            if let problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
        }
        .navigationTitle("Link Slack")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { reset() }
        .onChange(of: env.session.user?.id) { reset() }
        .onChange(of: env.session.shellIdentity) { clearReview(); reveal = false }
        .task {
            guard !openedInitial else { return }
            openedInitial = true
            guard !initialCode.isEmpty, allowed else { return }
            // Opening a link only reads what it names; linking always waits for the member.
            if let code = IntegrationSlackLinkCode.bare(initialCode) {
                read(code)
            } else {
                problem = "This link's code isn't one Warmbly issues. Mention @Warmbly in Slack to get a new link."
            }
        }
    }

    // MARK: Entry

    @ViewBuilder private var entry: some View {
        Section {
            HStack {
                Group {
                    if reveal {
                        TextField("Code or link", text: $entered)
                    } else {
                        SecureField("Code or link", text: $entered)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .submitLabel(.continue)
                .onSubmit { read(entered) }
                Button(reveal ? "Hide" : "Show", systemImage: reveal ? "eye.slash" : "eye") { reveal.toggle() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Button("Review link") { read(entered) }
                .disabled(entered.trimmedField.isEmpty || action.busy)
        } footer: {
            Text("Paste the link or code from the message Warmbly sent you in Slack. It works once, for 15 minutes. Mention @Warmbly in Slack to get a new one. You review the Slack account before anything is linked.")
        }
    }

    /// Reads a typed code or this server's Slack link, then previews it; any other address is refused before a request.
    private func read(_ raw: String) {
        guard allowed, !action.busy else { return }
        problem = nil
        generation += 1
        let ticket = generation
        let api = env.api
        action.run({
            guard let scope = await scopeNow() else { throw RequestScopeError.signedOut }
            let code: String
            if let bare = IntegrationSlackLinkCode.bare(raw) {
                code = bare
            } else if IntegrationSlackLinkCode.looksLikeLink(raw) {
                let base = try? await PastedToken.linkBase(api)
                let dashboard = base?.current == true ? base?.url : nil
                switch IntegrationSlackLinkCode.parse(raw, dashboard: dashboard) {
                case let .success(value):
                    code = value
                case let .failure(.otherServer(host)):
                    problem = "That link is for \(host), not the server this app is signed in to. The app never links or switches servers from a link."
                    return
                case .failure(.unreadable):
                    problem = "That isn't a Slack link from this Warmbly server. Copy the whole link from Warmbly's message in Slack, or just its code."
                    return
                }
            } else {
                problem = "That isn't a Warmbly Slack code. Codes are 43 letters, numbers, dashes and underscores."
                return
            }
            guard ticket == generation, current(scope) else { return }
            await preview(code, scope: scope, ticket: ticket)
        }, in: env.session.currentOrgID, announce: false)
    }

    /// Previews a code for the scope it was read in; a newer read or a scope change discards the answer.
    private func preview(_ code: String, scope: Scope, ticket: Int) async {
        do {
            let answer: WorkspaceValue = try await env.api.get("integrations/slack/link/\(code)")
            guard ticket == generation, current(scope), await env.api.identity == scope.identity else { return }
            entered = ""
            reveal = false
            review = Review(code: code, preview: answer.record, scope: scope)
        } catch let failure as APIError where failure.code == "slack_link_invalid" {
            guard ticket == generation else { return }
            review = nil
            problem = "This link has expired or was already used. Links from Slack work once, for 15 minutes. Mention @Warmbly in Slack for a fresh one."
        } catch is CancellationError {
            return
        } catch {
            guard ticket == generation else { return }
            problem = error.localizedDescription
        }
    }

    // MARK: Review

    @ViewBuilder private func reviewSections(_ review: Review) -> some View {
        Section("Slack account") {
            LabeledContent("Person", value: review.person)
            LabeledContent("Slack workspace", value: review.team)
            if !review.slackUserID.isEmpty { LabeledContent("Member ID", value: review.slackUserID) }
        }
        Section {
            LabeledContent("Workspace", value: review.workspace)
            LabeledContent("Signed in as", value: review.preview.text("user_email", "This account"))
        } header: {
            Text("Warmbly")
        } footer: {
            if !review.orgID.isEmpty, review.orgID != env.session.currentOrgID {
                Text("This links you in \(review.workspace), not the workspace open here. Manage this link from \(review.workspace).")
            }
        }
        if review.preview.flag("is_member") {
            Section("What linking does") {
                Text("The assistant answers \(review.person) in Slack as you, with your permissions in \(review.workspace). What you ask it to do there is done as you.")
                Text("Your Slack member and workspace IDs are saved with your membership, and Warmbly sends you a confirmation in Slack.")
                Text("Notifications as DMs stays off until you turn it on. You can unlink any time from Your Slack account in Notifications.")
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
        Section {
            actions(review)
            Button("Use another code") { clearReview() }
                .disabled(action.busy || uncertain != nil)
        } footer: {
            if let expires = review.expires, !review.expired {
                Text("This link works once and expires at \(expires.formatted(date: .omitted, time: .shortened)).")
            }
        }
    }

    @ViewBuilder private func actions(_ review: Review) -> some View {
        if let pending = uncertain {
            Text("Warmbly didn't answer, so it isn't clear whether your account was linked. Check before trying again.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Check whether it linked", systemImage: "arrow.clockwise") { inspect(pending) }
        } else if review.expired {
            Text("This link has expired. Mention @Warmbly in Slack for a fresh one.").foregroundStyle(.secondary)
        } else if !review.preview.flag("is_member") {
            Text("You aren't a member of \(review.workspace), so you can't link a Slack account to it as \(review.preview.text("user_email", "this account")). Ask an admin to invite you, or sign in with the account that belongs to it.")
                .foregroundStyle(.secondary)
        } else if review.preview.flag("email_matches") {
            Text("Your Slack and Warmbly emails match.").font(.footnote).foregroundStyle(.secondary)
            Button("Link my account", systemImage: "link") { confirm(review, verified: false) }
        } else if review.preview.flag("verify_available") {
            Text("This Slack account uses a different email from your Warmbly account. Sign in with Slack to prove it's yours.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Verify with Slack", systemImage: "person.badge.shield.checkmark") { confirm(review, verified: true) }
        } else {
            Text("This Slack account uses a different email from your Warmbly account, and this server can't verify it another way. Sign in to Warmbly with the email on your Slack profile to link.")
                .foregroundStyle(.secondary)
        }
    }

    private func confirm(_ review: Review, verified: Bool) {
        guard allowed, !action.busy, uncertain == nil else { return }
        guard current(review.scope) else {
            reset()
            problem = WorkspaceAsk<Void>.outdated
            return
        }
        guard !review.expired else { return }
        let api = env.api
        action.run({
            guard await api.identity == review.scope.identity else { throw RequestScopeError.signedOut }
            var body: WorkspaceDocument = ["code": .string(review.code)]
            if verified {
                let via = try await WorkspaceOAuth.prepareReturn()
                let start = try await api.change(.post, "integrations/slack/link/verify", ["code": .string(review.code)], query: via.query)
                guard let url = URL(string: start.record.text("url")), url.scheme?.lowercased() == "https" else {
                    throw WorkspaceIssue("Slack didn't return a sign-in address. Try again.")
                }
                let state = IntegrationOAuth.stateIn(url)
                do {
                    body["slack_code"] = .string(try await WorkspaceOAuth.authorize(url: url, state: state, source: "integration", via: via))
                } catch WorkspaceOAuth.Failure.cancelled {
                    throw CancellationError()
                }
                body["state"] = .string(state)
                // The Slack sign-in took the member away; nothing is sent if the app moved on meanwhile.
                guard current(review.scope), await api.identity == review.scope.identity else { throw RequestScopeError.workspaceChanged }
            }
            let answer: WorkspaceValue
            do {
                answer = try await api.change(.post, "integrations/slack/link", body)
            } catch let failure where IntegrationSlackMyLinkSection.uncertain(failure) {
                uncertain = review
                throw WorkspaceIssue("Warmbly didn't answer, so it isn't clear whether your account was linked. Check before trying again.")
            } catch let failure as APIError where failure.code == "slack_link_invalid" {
                clearReview()
                problem = "This link has expired or was already used. Mention @Warmbly in Slack for a fresh one."
                return
            } catch let failure as APIError where failure.code == "slack_link_email_mismatch" {
                // The Slack profile changed since the review: show the account as it is now.
                problem = failure.localizedDescription
                generation += 1
                await preview(review.code, scope: review.scope, ticket: generation)
                return
            }
            await finish(answer.record, review)
        }, in: env.session.currentOrgID)
    }

    /// Records the link and says what it means here, after checking it is the reviewed account.
    private func finish(_ link: WorkspaceDocument, _ review: Review) async {
        var notes: [String] = []
        let exact = link.text("slack_user_id") == review.slackUserID && link.text("slack_team_id") == review.slackTeamID
            && link.text("organization_id") == review.orgID && link.text("user_id") == review.scope.userID
        if !exact {
            notes.append("Warmbly's answer doesn't match the account you reviewed. Check Your Slack account in \(review.workspace), and unlink it there if it isn't yours.")
        }
        if review.orgID == env.session.currentOrgID, current(review.scope) {
            if let fresh: WorkspaceValue = try? await env.api.get("integrations/slack/status"), current(review.scope) {
                let status = fresh.record
                if !status.flag("interactive_configured") {
                    notes.append("The assistant needs the server operator to finish the Slack app setup, so it won't answer you in Slack yet.")
                } else if status.object("settings").flag("assistant_disabled") {
                    notes.append("The assistant is turned off for this Slack workspace, so it won't answer you until a member who manages settings turns it on.")
                }
            }
            notes.append("Turn on notifications as DMs in Your Slack account whenever you want them.")
        } else {
            notes.append("This link belongs to \(review.workspace), not the workspace open here. Switch to \(review.workspace) to turn on DMs or unlink.")
        }
        uncertain = nil
        self.review = nil
        linked = Linked(review: review, notes: notes)
    }

    /// After a lost answer: reads the member's link, then the code, and never sends the link again on its own.
    private func inspect(_ review: Review) {
        guard current(review.scope), !action.busy else {
            reset()
            return
        }
        let api = env.api
        action.run({
            if review.orgID == env.session.currentOrgID {
                let fresh: WorkspaceValue = try await api.get("integrations/slack/status")
                guard current(review.scope) else { return }
                let mine = fresh.record.object("my_link")
                if mine.text("slack_user_id") == review.slackUserID, mine.text("slack_team_id") == review.slackTeamID {
                    await finish(mine, review)
                    return
                }
            }
            do {
                let _: WorkspaceValue = try await api.get("integrations/slack/link/\(review.code)")
                guard current(review.scope) else { return }
                uncertain = nil
                action.notice = "Your account isn't linked yet. Review the account again, then link."
            } catch let failure as APIError where failure.code == "slack_link_invalid" {
                guard current(review.scope) else { return }
                clearReview()
                problem = review.orgID == env.session.currentOrgID
                    ? "This code is used up or expired and your account isn't linked. Mention @Warmbly in Slack for a fresh link."
                    : "This code is used up or expired. If linking finished, your link shows in Your Slack account in \(review.workspace). Otherwise mention @Warmbly in Slack for a fresh link."
            }
        }, in: env.session.currentOrgID, announce: false)
    }

    // MARK: Done

    @ViewBuilder private func done(_ linked: Linked) -> some View {
        Section {
            WorkspaceRow("Slack account linked", "\(linked.review.person) · \(linked.review.workspace)",
                         symbol: "checkmark.circle.fill", color: WTheme.positive)
            ForEach(linked.notes, id: \.self) { note in
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Scope

    private func scopeNow() async -> Scope? {
        guard let userID = env.session.user?.id else { return nil }
        let orgID = env.session.currentOrgID
        let access = env.session.shellIdentity
        let identity = await env.api.identity
        guard env.session.user?.id == userID, env.session.currentOrgID == orgID, env.session.shellIdentity == access else { return nil }
        return Scope(userID: userID, orgID: orgID, server: APIClient.originKey(), identity: identity, access: access)
    }

    private func current(_ scope: Scope) -> Bool {
        env.session.user?.id == scope.userID && env.session.currentOrgID == scope.orgID
            && APIClient.originKey() == scope.server && env.session.shellIdentity == scope.access
            && !env.session.isSwitchingOrganization
    }

    private func clearReview() {
        generation += 1
        review = nil
        uncertain = nil
        problem = nil
        entered = ""
    }

    /// The account, workspace or access moved: nothing read or typed under the old one stays.
    private func reset() {
        clearReview()
        linked = nil
        reveal = false
    }
}
