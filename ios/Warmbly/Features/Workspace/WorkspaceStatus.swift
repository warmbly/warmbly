import Combine
import SwiftUI

/// `GET organization/current/risk` (`orgRiskResponse`): the workspace's sending posture. Not readable by a restricted member.
struct WorkspaceRisk: Decodable, Sendable, Equatable {
    var state: String?
    var restricted: Bool?
    var suspended: Bool?
    var reason: String?
}

/// `GET me/danger-zone` and `GET organization/current/danger-zone` (`models.DangerZoneStatus`).
struct DeletionStanding: Decodable, Sendable, Equatable {
    var resourceID: String?
    var resourceName: String?
    /// Only `GetActive`'s pending record; its private reason is never shown in the banner.
    var pendingDeletion: PendingAccountDeletion?
    /// A pending deletion is present but couldn't be read, so nothing about it is offered.
    var pendingUnreadable = false

    enum CodingKeys: String, CodingKey {
        case resourceID = "resource_id"
        case resourceName = "resource_name"
        case pendingDeletion = "pending_deletion"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resourceID = try? c.decodeIfPresent(String.self, forKey: .resourceID)
        resourceName = try? c.decodeIfPresent(String.self, forKey: .resourceName)
        guard c.contains(.pendingDeletion), (try? c.decodeNil(forKey: .pendingDeletion)) == false else { return }
        if let pending = try? c.decode(PendingAccountDeletion.self, forKey: .pendingDeletion) {
            pendingDeletion = pending
        } else {
            pendingUnreadable = true
        }
    }

    /// Whether a deletion is recorded at all, readable or not.
    var hasPending: Bool { pendingDeletion != nil || pendingUnreadable }

    /// A pending record that can be told apart from a replacement: an id, or for an older payload a date.
    var cancellable: PendingAccountDeletion? {
        guard !pendingUnreadable, let pending = pendingDeletion, pending.phase == .pending,
              pending.id != nil || pending.scheduledAt != nil || pending.executeAfter != nil else { return nil }
        return pending
    }
}

/// One thing about the open workspace or account a member should know right now.
struct WorkspaceStatusNote: Identifiable, Equatable {
    /// Ordered most urgent first.
    enum Kind: Int, Comparable {
        case workspaceDeletion, partnerPaused, sendingSuspended, accountDeletion, sendingRestricted, planLimited
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    let kind: Kind
    let title: String
    let detail: String
    let symbol: String
    let critical: Bool
    var id: Kind { kind }
}

/// Exactly the pending deletion a member confirmed cancelling, and who, where and how they saw it.
struct DeletionCancelTarget: Equatable, Identifiable {
    let kind: WorkspaceStatusNote.Kind
    fileprivate let scope: WorkspaceStatusStore.Scope
    let resourceID: String?
    let deletionID: String?
    let scheduledAt: Date?
    let executeAfter: Date?
    var id: WorkspaceStatusNote.Kind { kind }

    var path: String { kind == .workspaceDeletion ? "organization/current/danger-zone" : "me/danger-zone" }
    var subject: String { kind == .workspaceDeletion ? "workspace" : "account" }
}

/// Where a cancellation from the status banner stands; the text never claims more than was observed.
struct DeletionCancelOutcome: Equatable {
    enum Phase: Equatable { case checking, cancelling, confirming, done, notice, problem }

    let phase: Phase
    let message: String

    var busy: Bool { phase == .checking || phase == .cancelling || phase == .confirming }
}

/// Reseller pause, sending posture and pending deletions, scope-bound; one load at a time, queuing at most one more.
@MainActor @Observable
final class WorkspaceStatusStore {
    fileprivate struct Scope: Equatable {
        var owner: WorkspaceOwner
        var identity: Int
        var origin: String
        var restricted: Bool
        /// Role, ownership, restriction and preview as the shell saw them (`SessionStore.shellIdentity`).
        var access: String
    }

    private enum Outcome<T: Sendable>: Sendable {
        case value(T)
        /// The server refused the read for this member: nothing about it stays on screen.
        case refused
        /// Unreachable or unreadable: what was shown is kept and marked stale.
        case failed
        case skipped
    }

    private enum Match { case same, absent, different, unreadable }

    private(set) var risk: WorkspaceRisk?
    private(set) var workspaceDeletion: DeletionStanding?
    private(set) var accountDeletion: DeletionStanding?
    /// `subscription/features` for the open workspace; read by every member, also used by the Limits page.
    private(set) var features: WorkspacePlanFeatures?
    /// The last load could not read everything, so what is shown may be out of date.
    private(set) var stale = false
    private(set) var loading = false
    /// The latest cancellation per deletion, kept after its note goes so the result stays readable.
    private(set) var cancelOutcomes: [WorkspaceStatusNote.Kind: DeletionCancelOutcome] = [:]
    /// A cancellation that asked for a recent sign-in; it runs again only through `resumeCancel`.
    var reauthTarget: DeletionCancelTarget?
    /// Cancellations whose answer was unknown: no cancel is offered until a read settles them.
    private var unresolved: [WorkspaceStatusNote.Kind: DeletionCancelTarget] = [:]
    @ObservationIgnored private var scope: Scope?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var again = false
    /// Numbers each load; a read numbered below `freshFrom` began before that deletion's last cancellation and never settles it.
    @ObservationIgnored private var readSerial = 0
    @ObservationIgnored private var freshFrom: [WorkspaceStatusNote.Kind: Int] = [:]

    /// Reads everything again. Calls while a load runs collapse into one follow-up.
    func refresh(_ session: SessionStore) {
        if task != nil {
            again = true
            return
        }
        task = Task {
            loading = true
            repeat {
                again = false
                await load(session)
            } while again && !Task.isCancelled
            loading = false
            task = nil
        }
    }

    /// Pull to refresh: asks like `refresh` and returns once that read, and any pass queued behind it, has finished.
    func refreshed(_ session: SessionStore) async {
        refresh(session)
        await task?.value
    }

    private static func access(_ session: SessionStore) -> String { session.shellIdentity }

    /// Whether what is held was read for the member, workspace and scope now open.
    private func matches(_ session: SessionStore) -> Bool {
        guard let scope, let owner = session.workspaceOwner else { return false }
        return scope.owner == owner && scope.restricted == session.restricted
            && scope.access == Self.access(session) && scope.origin == APIClient.originKey()
    }

    private func clear() {
        risk = nil
        workspaceDeletion = nil
        accountDeletion = nil
        features = nil
        stale = false
        cancelOutcomes = [:]
        unresolved = [:]
        freshFrom = [:]
        reauthTarget = nil
    }

    /// Only reads begun from now on may speak for this deletion.
    private func requireFreshRead(_ kind: WorkspaceStatusNote.Kind) {
        freshFrom[kind] = readSerial
    }

    /// Blocks further cancels until a read begun after this point answers.
    private func markUnresolved(_ target: DeletionCancelTarget) {
        if unresolved[target.kind] == nil { requireFreshRead(target.kind) }
        unresolved[target.kind] = target
    }

    private func load(_ session: SessionStore) async {
        guard let owner = session.workspaceOwner, !session.isSwitchingOrganization else {
            clear()
            scope = nil
            return
        }
        // The server's billing switch, coalesced and cached by the session; never awaited here.
        Task { await session.refreshServerBilling() }
        let api = session.api
        let next = Scope(owner: owner, identity: await api.identity, origin: APIClient.originKey(),
                         restricted: session.restricted, access: Self.access(session))
        // Never show one workspace's or member's standing under another.
        if scope != next {
            clear()
            scope = next
        }
        let serial = readSerial
        readSerial += 1
        let restricted = next.restricted
        let reads = await WorkspaceContext.$owner.withValue(owner) {
            await WorkspaceContext.$identity.withValue(next.identity) {
                async let org: Void = session.refreshCurrentOrg()
                // Neither workspace read is open to a restricted member (`scopeAwareRoutes`).
                async let risk: Outcome<WorkspaceRisk> = restricted ? .skipped : Self.read { try await api.get("organization/current/risk") }
                async let workspace: Outcome<DeletionStanding> = restricted ? .skipped : Self.read { try await api.get("organization/current/danger-zone") }
                async let account: Outcome<DeletionStanding> = Self.read { try await api.get("me/danger-zone") }
                // Open to restricted members too (`scopeAwareRoutes`).
                async let plan: Outcome<WorkspacePlanFeatures> = Self.read { try await api.get("subscription/features") }
                _ = await org
                return await (risk, workspace, account, plan)
            }
        }
        // A switch, sign-out or scope change since it was asked owns the screen now.
        guard scope == next, await current(next, session) else { return }
        var failed = false
        apply(reads.0, to: &risk, failed: &failed)
        // A deletion read begun before its latest cancellation went out is older than what is held.
        let workspaceFresh = serial >= freshFrom[.workspaceDeletion, default: 0]
        let accountFresh = serial >= freshFrom[.accountDeletion, default: 0]
        if workspaceFresh { apply(reads.1, to: &workspaceDeletion, failed: &failed) }
        if accountFresh { apply(reads.2, to: &accountDeletion, failed: &failed) }
        apply(reads.3, to: &features, failed: &failed)
        // A deletion answer for another resource than the one open is not this member's or workspace's.
        if !DeletionRequest.sameResource(workspaceDeletion?.resourceID, owner.orgID) { workspaceDeletion = nil }
        if !DeletionRequest.sameResource(accountDeletion?.resourceID, owner.userID) { accountDeletion = nil }
        stale = failed
        // A result about an earlier deletion gives way once another one is pending.
        for (kind, outcome) in cancelOutcomes where !outcome.busy && standing(kind)?.hasPending == true && unresolved[kind] == nil
            && outcome.phase == .done { cancelOutcomes[kind] = nil }
        if workspaceFresh, case .value = reads.1 { settle(.workspaceDeletion) }
        if accountFresh, case .value = reads.2 { settle(.accountDeletion) }
    }

    private func current(_ scope: Scope, _ session: SessionStore) async -> Bool {
        guard session.workspaceOwner == scope.owner, session.restricted == scope.restricted,
              Self.access(session) == scope.access, APIClient.originKey() == scope.origin else { return false }
        return await session.api.identity == scope.identity
    }

    private func apply<T>(_ outcome: Outcome<T>, to slot: inout T?, failed: inout Bool) {
        switch outcome {
        case .value(let value): slot = value
        case .refused, .skipped: slot = nil
        case .failed: failed = true
        }
    }

    nonisolated private static func read<T: Sendable>(_ call: () async throws -> T) async -> Outcome<T> {
        do {
            return .value(try await call())
        } catch let error as APIError {
            if case let .server(status, _) = error, status == 403 || status == 404 { return .refused }
            return .failed
        } catch {
            return .failed
        }
    }

    // MARK: Cancelling from the banner

    private func standing(_ kind: WorkspaceStatusNote.Kind) -> DeletionStanding? {
        kind == .workspaceDeletion ? workspaceDeletion : accountDeletion
    }

    private func setStanding(_ kind: WorkspaceStatusNote.Kind, _ value: DeletionStanding?) {
        if kind == .workspaceDeletion { workspaceDeletion = value } else { accountDeletion = value }
    }

    /// Whether this member may cancel that deletion here, by the rules the server holds.
    private static func permitted(_ kind: WorkspaceStatusNote.Kind, _ session: SessionStore) -> Bool {
        switch kind {
        case .workspaceDeletion: session.isOwner && !session.restricted && session.workspaceWritable
        case .accountDeletion: true
        default: false
        }
    }

    /// The exact deletion shown now, if this member may cancel it here and nothing about it is in doubt.
    func cancelTarget(_ kind: WorkspaceStatusNote.Kind, _ session: SessionStore) -> DeletionCancelTarget? {
        guard matches(session), let scope, unresolved[kind] == nil, cancelOutcomes[kind]?.busy != true,
              Self.permitted(kind, session), let standing = standing(kind), let pending = standing.cancellable else { return nil }
        return DeletionCancelTarget(kind: kind, scope: scope, resourceID: standing.resourceID, deletionID: pending.id,
                                    scheduledAt: pending.scheduledAt, executeAfter: pending.executeAfter)
    }

    /// The plan's gates, only when they were read for the member, workspace and access open now.
    func planFeatures(_ session: SessionStore) -> WorkspacePlanFeatures? {
        matches(session) ? features : nil
    }

    /// Whether a cancellation for `kind` waits on a status read before anything more is sent.
    func awaitingCheck(_ kind: WorkspaceStatusNote.Kind) -> Bool { unresolved[kind] != nil }

    /// Cancels exactly what was confirmed, if the member, sign-in, server, workspace, role and record still match.
    func cancel(_ target: DeletionCancelTarget, _ session: SessionStore) {
        guard cancelOutcomes[target.kind]?.busy != true, unresolved[target.kind] == nil else { return }
        reauthTarget = nil
        cancelOutcomes[target.kind] = DeletionCancelOutcome(phase: .checking, message: "Checking the latest status…")
        Task { await runCancel(target, session) }
    }

    /// After a fresh sign-in: the same confirmed target, checked again from the start.
    func resumeCancel(_ session: SessionStore) {
        guard let target = reauthTarget else { return }
        reauthTarget = nil
        cancel(target, session)
    }

    /// The fresh sign-in was dismissed: nothing is sent and the deletion stays as it was.
    func dropReauth() {
        guard let target = reauthTarget else { return }
        reauthTarget = nil
        if cancelOutcomes[target.kind]?.phase == .notice { cancelOutcomes[target.kind] = nil }
    }

    private func report(_ target: DeletionCancelTarget, _ phase: DeletionCancelOutcome.Phase, _ message: String) {
        cancelOutcomes[target.kind] = DeletionCancelOutcome(phase: phase, message: message)
    }

    private func runCancel(_ target: DeletionCancelTarget, _ session: SessionStore) async {
        let api = session.api
        // Bound again just before each request: a switch, sign-out, role change or new server sends nothing.
        guard scope == target.scope, await current(target.scope, session), Self.permitted(target.kind, session) else {
            report(target, .problem, DeletionReviewError.changed.errorDescription ?? "")
            return
        }
        let before: DeletionStanding
        do {
            before = try await Self.bound(target) { try await api.get(target.path) }
        } catch {
            guard await current(target.scope, session) else { return outcomeCleared(target) }
            report(target, .problem, DeletionReviewError.statusUnread.errorDescription ?? "")
            return
        }
        guard scope == target.scope, await current(target.scope, session), Self.permitted(target.kind, session) else {
            return outcomeCleared(target)
        }
        switch Self.match(before, target) {
        case .absent:
            setStanding(target.kind, before)
            report(target, .notice, notPendingText(target, sent: false))
            announce()
            return
        case .different, .unreadable:
            setStanding(target.kind, before)
            report(target, .problem, DeletionReviewError.changed.errorDescription ?? "")
            return
        case .same:
            break
        }
        report(target, .cancelling, "Cancelling the deletion…")
        requireFreshRead(target.kind)
        do {
            try await Self.bound(target) { _ = try await api.change(.delete, target.path + "/delete", [:]) }
        } catch let error as APIError where error.code == "reauth_required" {
            guard await current(target.scope, session) else { return outcomeCleared(target) }
            report(target, .notice, "Confirm it's you to cancel the deletion. Nothing was sent yet.")
            reauthTarget = target
            return
        } catch let error as APIError where Self.status(error) == 400 {
            // The server found nothing pending to cancel.
            guard await current(target.scope, session) else { return outcomeCleared(target) }
            report(target, .notice, notPendingText(target, sent: false))
            refresh(session)
            return
        } catch let error where DeletionRequest.isUncertain(error) || error is RequestScopeError {
            // Never resent: the answer is settled by a read begun after it, now or on the next refresh.
            markUnresolved(target)
            guard await current(target.scope, session) else { return outcomeCleared(target) }
            report(target, .confirming, "Checking whether the cancellation went through…")
            await reconcile(target, session, accepted: false)
            return
        } catch {
            guard await current(target.scope, session) else { return outcomeCleared(target) }
            session.notePartnerRefusal((error as? APIError)?.code, in: target.scope.owner.orgID)
            report(target, .problem, error.localizedDescription)
            refresh(session)
            return
        }
        guard await current(target.scope, session) else { return outcomeCleared(target) }
        report(target, .confirming, "Confirming the cancellation…")
        await reconcile(target, session, accepted: true)
    }

    /// Reads the status after a cancellation; an unknown answer stays blocked until some read lands.
    private func reconcile(_ target: DeletionCancelTarget, _ session: SessionStore, accepted: Bool) async {
        let api = session.api
        let after: DeletionStanding?
        do {
            after = try await Self.bound(target) { try await api.get(target.path) }
        } catch {
            after = nil
        }
        guard scope == target.scope, await current(target.scope, session) else { return outcomeCleared(target) }
        guard let after else {
            stale = true
            if accepted {
                // The server answered OK, so nothing was pending when it ran; the follow-up read failed.
                if var held = standing(target.kind) {
                    held.pendingDeletion = nil
                    held.pendingUnreadable = false
                    setStanding(target.kind, held)
                }
                report(target, .done, acceptedText(target) + " The status couldn't be refreshed yet.")
                announce()
            } else {
                markUnresolved(target)
                report(target, .problem, DeletionReviewError.unresolved.errorDescription ?? "")
            }
            return
        }
        setStanding(target.kind, after)
        if !accepted { markUnresolved(target) }
        settle(target.kind, accepted: accepted, fallback: target)
        announce()
    }

    /// Resolves a cancellation by what a successful read now shows.
    private func settle(_ kind: WorkspaceStatusNote.Kind, accepted: Bool = false, fallback: DeletionCancelTarget? = nil) {
        guard let target = unresolved.removeValue(forKey: kind) ?? (accepted ? fallback : nil),
              let standing = standing(kind) else { return }
        switch Self.match(standing, target) {
        case .absent:
            report(target, .done, accepted ? acceptedText(target) : notPendingText(target, sent: true))
        case .same:
            report(target, .problem, DeletionReviewError.stillScheduled.errorDescription ?? "")
        case .different, .unreadable:
            report(target, .problem, "A different deletion record is showing now. Review it before doing anything else.")
        }
    }

    private func acceptedText(_ target: DeletionCancelTarget) -> String {
        if Self.pastDeadline(target) {
            return "The server answered and no pending deletion is showing now. If the removal had already started, it couldn't be stopped. Check again later."
        }
        return target.kind == .workspaceDeletion
            ? "Deletion cancelled. The workspace stays as it is."
            : "Deletion cancelled. Your account stays as it is."
    }

    private func notPendingText(_ target: DeletionCancelTarget, sent: Bool) -> String {
        let lead = sent
            ? "No pending deletion is showing for this \(target.subject) now."
            : "No pending deletion is showing for this \(target.subject) now, so nothing was sent."
        guard Self.pastDeadline(target) else { return lead }
        return lead + " If its removal had already started, it can't be stopped here. Check again later."
    }

    private static func pastDeadline(_ target: DeletionCancelTarget) -> Bool {
        guard let date = target.executeAfter else { return true }
        return date <= .now
    }

    private func outcomeCleared(_ target: DeletionCancelTarget) {
        cancelOutcomes[target.kind] = nil
    }

    private func announce() {
        NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
    }

    private static func status(_ error: APIError) -> Int? {
        if case let .server(status, _) = error { return status }
        return nil
    }

    /// Whether a fresh read shows the confirmed deletion, none, or something it can't be told apart from.
    private static func match(_ fresh: DeletionStanding, _ target: DeletionCancelTarget) -> Match {
        let expected = target.kind == .workspaceDeletion ? target.scope.owner.orgID : target.scope.owner.userID
        guard DeletionRequest.sameResource(fresh.resourceID, expected),
              DeletionRequest.sameResource(fresh.resourceID, target.resourceID) else { return .different }
        guard !fresh.pendingUnreadable else { return .unreadable }
        guard let pending = fresh.pendingDeletion else { return .absent }
        guard pending.phase == .pending else { return .different }
        if let id = target.deletionID {
            return pending.id?.lowercased() == id.lowercased() ? .same : .different
        }
        // An older payload without an id: every stable detail must match, and one with an id now is a replacement.
        guard pending.id == nil, target.scheduledAt != nil || target.executeAfter != nil,
              pending.scheduledAt == target.scheduledAt, pending.executeAfter == target.executeAfter else { return .different }
        return .same
    }

    nonisolated private static func bound<T: Sendable>(_ target: DeletionCancelTarget, _ call: () async throws -> T) async throws -> T {
        try await WorkspaceContext.$origin.withValue(target.scope.origin) {
            try await WorkspaceContext.$identity.withValue(target.scope.identity) {
                try await WorkspaceContext.$owner.withValue(target.scope.owner) { try await call() }
            }
        }
    }

    // MARK: Notes

    /// What to tell this member about the open workspace and their account, most urgent first.
    func notes(_ session: SessionStore, now: Date = .now) -> [WorkspaceStatusNote] {
        var notes: [WorkspaceStatusNote] = []
        if let partner = session.partnerManaged, partner.paused {
            notes.append(Self.partnerNote(partner))
        }
        guard matches(session) else { return notes }
        if let risk {
            if risk.suspended == true {
                notes.append(WorkspaceStatusNote(
                    kind: .sendingSuspended,
                    title: "Sending is paused while this workspace is reviewed.",
                    detail: Self.join([
                        "Campaigns and warmup do not send from this workspace until the review is resolved. You can still read and edit.",
                        Self.reason(risk.reason),
                        "Contact support if you think this is wrong.",
                    ]),
                    symbol: "xmark.octagon.fill", critical: true))
            } else if risk.restricted == true {
                notes.append(WorkspaceStatusNote(
                    kind: .sendingRestricted,
                    title: "Sending is limited while this workspace is reviewed.",
                    detail: Self.join([
                        "Daily volume per mailbox is reduced and warmup runs in the shared free pool.",
                        Self.reason(risk.reason),
                        "Contact support if you think this is wrong.",
                    ]),
                    symbol: "exclamationmark.triangle.fill", critical: false))
            }
        }
        if let standing = workspaceDeletion, standing.hasPending {
            let name = DeletionRequest.nonEmpty(standing.resourceName) ?? "This workspace"
            notes.append(Self.deletionNote(.workspaceDeletion, standing, now: now,
                                           title: "This workspace", lead: name, who: workspaceWho(session, standing)))
        }
        if let standing = accountDeletion, standing.hasPending {
            let who = "Cancelling keeps your account and the workspaces you own as they are."
            notes.append(Self.deletionNote(.accountDeletion, standing, now: now,
                                           title: "Your account", lead: "Your account and every workspace you own", who: who))
        }
        // A plan note is shown only when the server's gates prove it; never over a reseller pause.
        if let features, let plan = WorkspacePlanStanding.of(features, session), let note = plan.note(features, session) {
            notes.append(WorkspaceStatusNote(kind: .planLimited, title: note.title, detail: note.detail,
                                             symbol: "info.circle.fill", critical: false))
        }
        return notes.sorted { $0.kind < $1.kind }
    }

    private func workspaceWho(_ session: SessionStore, _ standing: DeletionStanding) -> String {
        if !session.isOwner {
            return "Only the workspace owner can cancel it. Reach out to them if it should stay."
        }
        if !session.workspaceWritable {
            // A paused workspace refuses every write, on any device, so only the reseller can unlock the cancel.
            let brand = session.partnerManaged?.brand ?? "your reseller"
            return "While it is paused, the deletion can't be cancelled here or on the web. Ask \(brand) to resume the workspace, then cancel the deletion while it is still pending."
        }
        return "Cancelling keeps everything as it is."
    }

    /// Wording from `DeletionTiming`: a grace window or "on or after", never "today", and nothing guessed for a missing date.
    private static func deletionNote(_ kind: WorkspaceStatusNote.Kind, _ standing: DeletionStanding, now: Date,
                                     title subject: String, lead: String, who: String) -> WorkspaceStatusNote {
        let symbol = kind == .workspaceDeletion ? "trash.circle.fill" : "person.crop.circle.badge.xmark"
        guard let pending = standing.pendingDeletion, !standing.pendingUnreadable else {
            return WorkspaceStatusNote(kind: kind, title: "\(subject) has a deletion on record.",
                                       detail: "Its details couldn't be read here, so it can't be changed from this screen. Check it again later.",
                                       symbol: symbol, critical: true)
        }
        switch pending.phase {
        case .running:
            return WorkspaceStatusNote(kind: kind, title: "\(subject) is being deleted.",
                                       detail: "The removal has started and can no longer be cancelled.",
                                       symbol: symbol, critical: true)
        case .other:
            return WorkspaceStatusNote(kind: kind, title: "\(subject) has a deletion on record.",
                                       detail: "Its status isn't one this app knows, so it can't be changed here. Check it again later.",
                                       symbol: symbol, critical: true)
        case .pending:
            break
        }
        let left = DeletionTiming.remaining(until: pending.executeAfter, now: now)
        let title: String
        let when: String
        if let date = pending.executeAfter, !left.elapsed {
            title = "\(subject) is scheduled for deletion: \(left.text) left."
            when = "\(lead) is deleted on or after \(DeletionTiming.date(date)) while the deletion stays pending."
        } else if let date = pending.executeAfter {
            title = "\(subject)'s deletion grace period is over."
            when = "The grace period ended \(DeletionTiming.date(date)). \(lead) can be removed at any time now; it is still pending, so it can be cancelled until the removal starts."
        } else {
            title = "\(subject) is scheduled for deletion."
            when = "The date it runs isn't available."
        }
        return WorkspaceStatusNote(kind: kind, title: title, detail: "\(when) \(who)", symbol: symbol, critical: true)
    }

    static func partnerNote(_ partner: PartnerManaged) -> WorkspaceStatusNote {
        let title = partner.suspendedReason == "billing" && !partner.cancelled
            ? "Paused: billing through \(partner.brand)."
            : "Paused by \(partner.brand)."
        let ending = if partner.cancelled, let date = partner.deletesAt {
            "It is deleted on \(stamp(date)) unless \(partner.brand) restores it."
        } else {
            "It resumes when \(partner.brand) reactivates it. Plan and payment are managed there, not in Warmbly."
        }
        return WorkspaceStatusNote(
            kind: .partnerPaused, title: title,
            detail: "Sending and warmup are stopped and this workspace is read-only. \(ending)",
            symbol: "pause.circle.fill", critical: partner.cancelled)
    }

    private static func reason(_ reason: String?) -> String {
        guard let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else { return "" }
        return reason.hasSuffix(".") ? "Reason: \(reason)" : "Reason: \(reason)."
    }

    private static func join(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " ") }

    static func stamp(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
}

/// A one-line attention bar opening every note; owns the refresh triggers, so attach it once per shell.
struct WorkspaceStatusBanner: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let store: WorkspaceStatusStore
    @State private var showing = false

    private var notes: [WorkspaceStatusNote] { store.notes(env.session) }

    var body: some View {
        Group {
            if !notes.isEmpty {
                // Re-read each minute so the time left and an elapsed grace window stay truthful.
                TimelineView(.everyMinute) { context in
                    let live = store.notes(env.session, now: context.date)
                    if let first = live.first {
                        bar(first, more: live.count - 1)
                    }
                }
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task { store.refresh(env.session) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.refresh(env.session) }
        }
        .onChange(of: env.session.currentOrgID) { store.refresh(env.session) }
        .onChange(of: env.session.user?.id) { store.refresh(env.session) }
        .onChange(of: env.session.shellIdentity) { store.refresh(env.session) }
        .onChange(of: env.realtime.pulse(for: .settings)) { store.refresh(env.session) }
        .onChange(of: env.realtime.pulse(for: .billing)) { store.refresh(env.session) }
        .onChange(of: env.realtime.pulse(for: .me)) { store.refresh(env.session) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in store.refresh(env.session) }
        .sheet(isPresented: $showing) {
            NavigationStack { WorkspaceStatusSheet(store: store) }
                .presentationDetents([.medium, .large])
        }
        // A cancellation's result stays open until it is read.
        .onChange(of: notes.isEmpty) { _, empty in if empty, store.cancelOutcomes.isEmpty { showing = false } }
    }

    private func bar(_ note: WorkspaceStatusNote, more: Int) -> some View {
        let tint = note.critical ? WTheme.negative : WTheme.warning
        return Button { showing = true } label: {
            HStack(spacing: 10) {
                Image(systemName: note.symbol)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(note.title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if more > 0 {
                    Text("+\(more)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.14), in: Capsule())
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WTheme.inkSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(tint.opacity(0.1))
            .overlay(alignment: .bottom) { Rectangle().fill(tint.opacity(0.25)).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(note.title)
        .accessibilityValue(more > 0 ? "\(more) more \(more == 1 ? "notice" : "notices")" : "")
        .accessibilityHint("Shows details and what you can do")
        .accessibilityAddTraits(.isButton)
    }
}

/// Every note with its dates and the actions this member may take; also used inside Workspace standing.
struct WorkspaceStatusSections: View {
    @Environment(AppEnvironment.self) private var env
    let store: WorkspaceStatusStore
    /// Kinds another section on the same page already shows.
    var excluding: Set<WorkspaceStatusNote.Kind> = []
    /// The deletion the member is being asked about, exactly as it was shown.
    @State private var asking: DeletionCancelTarget?
    /// Cancellations confirmed from this copy of the sections.
    @State private var started: Set<WorkspaceStatusNote.Kind> = []

    private static let deletionKinds: [WorkspaceStatusNote.Kind] = [.workspaceDeletion, .accountDeletion]

    var body: some View {
        let notes = store.notes(env.session).filter { !excluding.contains($0.kind) }
        let shownKinds = Set(notes.map(\.kind))
        ForEach(notes) { note in
            Section {
                TimelineView(.everyMinute) { context in
                    let live = store.notes(env.session, now: context.date).first { $0.kind == note.kind } ?? note
                    VStack(alignment: .leading, spacing: 8) {
                        Label {
                            Text(live.title).font(.subheadline.weight(.semibold))
                        } icon: {
                            Image(systemName: live.symbol).foregroundStyle(live.critical ? WTheme.negative : WTheme.warning)
                        }
                        Text(live.detail).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                outcomeRow(note.kind)
                action(note.kind)
            }
        }
        // A cancellation's result outlives the note it removed.
        ForEach(Self.deletionKinds.filter { !shownKinds.contains($0) && !excluding.contains($0) && store.cancelOutcomes[$0] != nil }, id: \.self) { kind in
            Section(kind == .workspaceDeletion ? "Workspace deletion" : "Account deletion") {
                outcomeRow(kind)
            }
        }
        if store.stale {
            Section {
                Label("Some of this couldn't be refreshed and may be out of date.", systemImage: "wifi.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    private func confirmText(_ target: DeletionCancelTarget) -> String {
        let when = target.executeAfter.map { " set for on or after \(DeletionTiming.date($0))" } ?? ""
        return target.kind == .accountDeletion
            ? "This cancels your account's scheduled deletion\(when). Your account and the workspaces you own stay as they are."
            : "This cancels the workspace's scheduled deletion\(when). Everything stays as it is."
    }

    @ViewBuilder private func outcomeRow(_ kind: WorkspaceStatusNote.Kind) -> some View {
        if let outcome = store.cancelOutcomes[kind] {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if outcome.busy {
                    ProgressView().accessibilityHidden(true)
                } else {
                    Image(systemName: Self.symbol(outcome.phase))
                        .foregroundStyle(Self.tint(outcome.phase))
                        .accessibilityHidden(true)
                }
                Text(outcome.message)
                    .font(.footnote)
                    .foregroundStyle(outcome.phase == .problem ? WTheme.negative : WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            // Only the copy that started the cancellation asks for the sign-in.
            .sheet(isPresented: Binding(get: { store.reauthTarget?.kind == kind && started.contains(kind) },
                                        set: { if !$0 { store.dropReauth() } })) {
                ReauthSheet(reason: "Cancelling this deletion needs a recent sign-in.", actionTitle: "Confirm and continue") {
                    store.resumeCancel(env.session)
                }
            }
        }
    }

    private static func symbol(_ phase: DeletionCancelOutcome.Phase) -> String {
        switch phase {
        case .done: "checkmark.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        default: "info.circle"
        }
    }

    private static func tint(_ phase: DeletionCancelOutcome.Phase) -> Color {
        switch phase {
        case .done: WTheme.positive
        case .problem: WTheme.negative
        default: WTheme.inkSecondary
        }
    }

    @ViewBuilder private func action(_ kind: WorkspaceStatusNote.Kind) -> some View {
        if Self.deletionKinds.contains(kind) {
            if store.awaitingCheck(kind) {
                Button {
                    store.refresh(env.session)
                } label: {
                    if store.loading { ProgressView() } else { Label("Check status", systemImage: "arrow.clockwise") }
                }
                .disabled(store.loading)
                .frame(minHeight: 44)
            } else if let target = store.cancelTarget(kind, env.session) {
                Button {
                    asking = target
                } label: {
                    Label(kind == .accountDeletion ? "Keep my account" : "Keep this workspace", systemImage: "arrow.uturn.backward")
                }
                .frame(minHeight: 44)
                .confirmationDialog(kind == .accountDeletion ? "Keep your account?" : "Keep this workspace?",
                                    isPresented: Binding(get: { asking?.kind == kind }, set: { if !$0 { asking = nil } }),
                                    titleVisibility: .visible, presenting: asking) { asked in
                    Button("Cancel deletion") {
                        started.insert(asked.kind)
                        store.cancel(asked, env.session)
                    }
                    Button("Not now", role: .cancel) {}
                } message: { asked in
                    Text(confirmText(asked))
                }
            }
        }
    }
}

/// The banner's detail: all notes at once, refreshable by hand.
struct WorkspaceStatusSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: WorkspaceStatusStore

    var body: some View {
        List {
            WorkspaceStatusSections(store: store)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Workspace status")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refreshSheet() }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .topBarLeading) {
                if store.loading {
                    ProgressView().accessibilityLabel("Refreshing")
                } else {
                    Button { store.refresh(env.session) } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        // The sheet belongs to the workspace it opened in.
        .onChange(of: env.session.currentOrgID) { dismiss() }
    }

    @MainActor
    private func refreshSheet() async {
        await store.refreshed(env.session)
    }
}
