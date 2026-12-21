import Foundation
import SwiftUI

/// One account in a grant's directory, with the connected mailbox it matches (`models.DirectoryUser`).
private struct GrantMoveDirectoryUser: Decodable, Sendable {
    var id: String
    var email: String
    var enabled: Bool
    var connected: Bool
    var upgrade: Bool?
    var emailAccountID: String?

    enum CodingKeys: String, CodingKey {
        case id, email, enabled, connected, upgrade
        case emailAccountID = "email_account_id"
    }
}

/// A mailbox the member asked to move onto a grant.
struct MailboxGrantMoveRequest: Equatable, Sendable {
    let accountID: String
    let email: String
}

/// A fresh, confirmed grant-move preview; its request keeps bytes and key so an unchanged retry replays instead of moving twice.
struct MailboxGrantMovePlan: Identifiable, Equatable {
    struct Skip: Equatable, Hashable {
        let email: String
        let reason: String
    }

    let id = UUID()
    let grantID: String
    let grantName: String
    let owner: WorkspaceOwner
    let identity: Int
    /// The selection the member started from, in order; a different one is a different move.
    let requested: [MailboxGrantMoveRequest]
    /// Addresses the grant takes over, with the directory ids `POST /emails/grants/:id/connect` matches.
    let moving: [MailboxGrantMoveRequest]
    let skipped: [Skip]
    let intent: MailboxImportIntent

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Moves mailboxes onto an admin grant (`POST /emails/grants/:id/connect`) like the web: fresh directory, server-movable only, progress from its import.
@MainActor @Observable
final class MailboxGrantMover {
    enum Phase: Equatable {
        case idle
        case checking
        /// Waiting for the member to confirm `plan`.
        case review
        case sending
        /// Sent without a definite answer; the same request can be sent again by choice.
        case unsettled
        /// Sent without an answer the server still remembers; check before moving again.
        case lost
        case tracking
        case finished
    }

    private(set) var phase = Phase.idle
    private(set) var plan: MailboxGrantMovePlan?
    private(set) var job: MailboxImportJob?
    private(set) var issue: String?
    /// The confirmed request that may have run; reused for an unchanged retry.
    @ObservationIgnored private var pending: MailboxImportIntent?
    @ObservationIgnored private var generation = 0

    /// The server's cap on one import.
    static let maxMailboxes = 5000

    var reviewing: Bool {
        get { phase == .review }
        set { if !newValue, phase == .review { phase = .idle; plan = nil } }
    }

    /// Drops everything when the member, workspace or sign-in changes; a late answer is ignored.
    func reset() {
        generation += 1
        phase = .idle
        plan = nil
        job = nil
        issue = nil
        pending = nil
    }

    /// Reads the grant and its directory now, and offers a plan only when at least one mailbox can move.
    func prepare(_ api: APIClient, session: SessionStore, grantID: String, mailboxes: [MailboxGrantMoveRequest]) async {
        guard phase != .sending, phase != .checking else { return }
        guard session.canAct(.manageEmails), let owner = session.workspaceOwner else {
            issue = "Your role can't move mailboxes onto a grant in this workspace."
            return
        }
        generation += 1
        let mine = generation
        let identity = await api.identity
        phase = .checking
        issue = nil
        struct Users: Decodable { var data: [GrantMoveDirectoryUser] }
        do {
            let (grant, users): (MailboxGrant, Users) = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) {
                    async let g: MailboxGrant = api.get("emails/grants/\(grantID)")
                    async let u: Users = api.get("emails/grants/\(grantID)/users")
                    return try await (g, u)
                }
            }
            guard mine == generation, session.workspaceOwner == owner else { return }
            guard grant.isActive else {
                phase = .idle
                issue = grant.lastError ?? "The grant over \(grant.name) isn't working. An administrator approves it again from Mailbox setup."
                return
            }
            var byEmail: [String: GrantMoveDirectoryUser] = [:]
            for user in users.data { byEmail[user.email.lowercased()] = user }
            var moving: [MailboxGrantMoveRequest] = []
            var ids: [String] = []
            var skipped: [MailboxGrantMovePlan.Skip] = []
            for box in mailboxes {
                guard let user = byEmail[box.email.lowercased()] else {
                    skipped.append(.init(email: box.email, reason: "Not an account in \(grant.name)'s directory, so the grant can't sign it in."))
                    continue
                }
                if !user.enabled {
                    skipped.append(.init(email: box.email, reason: "Suspended in the domain's directory."))
                } else if let linked = user.emailAccountID, linked.lowercased() != box.accountID.lowercased() {
                    skipped.append(.init(email: box.email, reason: "The directory matches it to another mailbox here."))
                } else if user.upgrade != true {
                    skipped.append(.init(email: box.email, reason: user.connected
                        ? "It can't move: it already connects another way, or another workspace manages it."
                        : "It isn't connected here, so there's nothing to move."))
                } else {
                    moving.append(box)
                    ids.append(user.id)
                }
            }
            guard !moving.isEmpty else {
                phase = .idle
                issue = mailboxes.count == 1
                    ? (skipped.first?.reason ?? "This mailbox can't move onto the grant.")
                    : "None of these mailboxes can move onto the grant."
                plan = nil
                return
            }
            guard moving.count <= Self.maxMailboxes else {
                phase = .idle
                issue = "One move takes up to \(Self.maxMailboxes.formatted()) mailboxes. Move them in smaller groups."
                return
            }
            let body = GrantConnectBody(userIDs: ids, options: .init(settings: .init(warmup: nil)))
            guard let intent = MailboxImportIntent.confirm("emails/grants/\(grantID)/connect", body, owner: owner, pending: pending) else {
                phase = .idle
                issue = "The move couldn't be prepared."
                return
            }
            plan = MailboxGrantMovePlan(grantID: grantID, grantName: grant.name, owner: owner, identity: identity,
                                        requested: mailboxes, moving: moving, skipped: skipped, intent: intent)
            phase = .review
        } catch {
            guard mine == generation else { return }
            phase = .idle
            if error is CancellationError { return }
            issue = (error as? APIError)?.httpStatusForMailbox == 403
                ? "Your role can't read this grant."
                : "Couldn't check the grant. \(error.localizedDescription)"
        }
    }

    /// Sends the confirmed plan through `action`, so a fresh sign-in retries these same bytes under this key.
    func confirm(_ plan: MailboxGrantMovePlan, api: APIClient, session: SessionStore, action: WorkspaceAction,
                 selection: [MailboxGrantMoveRequest], onSent: @escaping @MainActor () -> Void) {
        guard self.plan == plan, phase == .review || phase == .unsettled else { return }
        guard plan.requested == selection else {
            reset()
            issue = "The mailboxes changed since you reviewed the move, so nothing was sent. Review it again."
            return
        }
        guard session.workspaceOwner == plan.owner, session.canAct(.manageEmails) else {
            reset()
            issue = "The workspace or your role changed, so nothing was sent."
            return
        }
        let mine = generation
        pending = plan.intent
        phase = .sending
        action.run({ [weak self] in
            // Checked again on a fresh-sign-in retry: same member, workspace, sign-in and role.
            let identity = await api.identity
            guard session.workspaceOwner == plan.owner, session.canAct(.manageEmails), identity == plan.identity else {
                self?.reset()
                throw WorkspaceIssue("Your sign-in, workspace or role changed, so the move wasn't sent.")
            }
            do {
                let started = try await plan.intent.send(api)
                guard let self, mine == self.generation else { return }
                self.pending = nil
                self.job = started
                self.phase = started.isRunning ? .tracking : .finished
                onSent()
            } catch let error as APIError where error.code == "reauth_required" {
                // Refused before it ran; the retry after signing in sends this same request.
                throw error
            } catch {
                guard let self, mine == self.generation else { throw error }
                if MailboxImportIntent.outcomeLost(error) {
                    self.pending = nil
                    self.phase = .lost
                    return
                }
                if MailboxImportIntent.unsettled(error) || error is CancellationError {
                    self.phase = .unsettled
                    return
                }
                // A definite refusal: nothing moved, and the next attempt is a new request.
                self.pending = nil
                self.phase = .review
                throw error
            }
        }, in: plan.owner.orgID)
    }

    /// Follows the import the move started until it reaches an outcome.
    func track(_ api: APIClient, owner: WorkspaceOwner?) async {
        let mine = generation
        while var current = job, current.isRunning, !Task.isCancelled, mine == generation {
            try? await Task.sleep(for: .seconds(2))
            guard let owner, !Task.isCancelled, mine == generation else { return }
            let id = current.id
            guard let fresh: MailboxImportJob = try? await WorkspaceContext.$owner.withValue(owner, operation: {
                try await api.get("emails/imports/\(id)")
            }) else { continue }
            guard mine == generation else { return }
            current = fresh
            job = fresh
        }
        if mine == generation, let job, !job.isRunning { phase = .finished }
    }

    /// What the import reports, never more: "moved" only for rows it marks connected or updated.
    static func outcome(_ job: MailboxImportJob, expected: Int) -> String {
        let moved = job.count("updated") + job.count("connected")
        if job.isRunning {
            return "Moving \(job.finished) of \(job.total). \(moved) moved so far."
        }
        var parts = ["\(moved) of \(job.total) moved onto the grant."]
        let failed = job.count("failed") + job.count("needs_signin")
        if failed > 0 { parts.append("\(failed) didn't move and keep their own sign-in.") }
        if job.count("skipped") > 0 { parts.append("\(job.count("skipped")) skipped.") }
        if job.count("cancelled") > 0 || job.status == "cancelled" { parts.append("The import was cancelled.") }
        if job.total != expected { parts.append("The server took \(job.total) of the \(expected) sent.") }
        return parts.joined(separator: " ")
    }
}

/// The review before a move: the grant, each address that moves or stays, and what changes for them.
struct MailboxGrantMoveReview: View {
    let plan: MailboxGrantMovePlan
    let confirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Grant", value: plan.grantName)
                    LabeledContent("Mailboxes moving", value: "\(plan.moving.count)")
                } footer: {
                    Text("Warmbly stops using each mailbox's own sign-in and signs in through the administrator's grant instead. Its history, warmup, campaigns and settings stay. The person's own account and password aren't changed.")
                }
                Section("Moves") {
                    ForEach(plan.moving, id: \.accountID) { box in
                        Text(box.email).lineLimit(1).textSelection(.enabled)
                    }
                }
                if !plan.skipped.isEmpty {
                    Section {
                        ForEach(plan.skipped, id: \.self) { skip in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skip.email).lineLimit(1)
                                Text(skip.reason).font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    } header: {
                        Text("Stays as it is")
                    } footer: {
                        Text("These keep their own sign-in and aren't sent.")
                    }
                }
            }
            .navigationTitle("Move onto the grant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move \(plan.moving.count)") {
                        confirm()
                        dismiss()
                    }
                }
            }
        }
    }
}

/// The move's state under its button: progress, the import's own counts, or what to do about an unclear answer.
struct MailboxGrantMoveStatus: View {
    let mover: MailboxGrantMover
    let resend: () -> Void

    var body: some View {
        if let issue = mover.issue {
            Text(issue).font(.footnote).foregroundStyle(WTheme.negative)
        }
        switch mover.phase {
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking the grant's directory…").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        case .sending:
            HStack(spacing: 8) {
                ProgressView()
                Text("Starting the move…").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        case .unsettled:
            Text("Warmbly couldn't confirm the move started. Check Imports before trying again. Sending it again repeats the same request, so the server answers with the first result while it still has it.")
                .font(.footnote).foregroundStyle(WTheme.warning)
            Button("Send the same move again", action: resend)
        case .lost:
            Text("The server couldn't say whether the move started. Check Imports and the mailbox's sign-in before moving it again.")
                .font(.footnote).foregroundStyle(WTheme.warning)
        case .tracking, .finished:
            if let job = mover.job, let plan = mover.plan {
                if mover.phase == .tracking {
                    ProgressView(value: Double(job.finished), total: Double(max(job.total, 1))).tint(WTheme.accent)
                }
                Text(MailboxGrantMover.outcome(job, expected: plan.moving.count))
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                ForEach(job.causes ?? [], id: \.self) { cause in
                    Text("\(cause.title) (\(cause.count)): \(cause.fix)").font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
        case .idle, .review:
            EmptyView()
        }
    }
}
