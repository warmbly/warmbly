import Foundation
import Observation

/// What a domain list holds for one domain name.
enum DomainLookup: Equatable {
    case absent
    /// The list repeats the name with different settings, so no single row can be trusted.
    case ambiguous
    case row(WorkspaceDocument)
}

/// One check or change on one domain, bound to what its row showed when the member reviewed it.
struct DomainStep: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        /// Saves the one pending tracking host again as is, which re-checks its CNAME.
        case recheckTracking
        case verifyRedirect
        case clearTracking
        case deleteRedirect
        /// Asks the vendor to stop forwarding the root.
        case unforward
        /// Moves a blocked self-hosted redirect onto Warmbly Cloud with the same website and www choice.
        case serveFromCloud
    }

    let domain: String
    let kind: Kind
    /// The row's fingerprint for this kind at review; a different one when applying skips the step.
    let reviewed: String
    /// What the review showed for it, such as the host cleared or the website kept.
    let detail: String
    let mailboxes: Int

    /// The domain as the server normalizes it, so two spellings of one name are one step.
    var key: String { Self.normalize(domain) }
    var id: String { key + "|" + kind.rawValue }
    /// Changes what visitors or mailboxes get; an unanswered one is never repeated without a new review.
    var destructive: Bool { ![.recheckTracking, .verifyRedirect].contains(kind) }
    /// Writes every mailbox on the domain, so a different mailbox count is a different change.
    var coversMailboxes: Bool { [.recheckTracking, .clearTracking].contains(kind) }

    var label: String {
        switch kind {
        case .recheckTracking: "Tracking host check"
        case .verifyRedirect: "Redirect check"
        case .clearTracking: "Clear tracking host"
        case .deleteRedirect: "Remove redirect"
        case .unforward: "Stop vendor forwarding"
        case .serveFromCloud: "Serve from Warmbly Cloud"
        }
    }

    /// Mirrors the server's `normalizeDomain`: trimmed, lowercased, no trailing dot or leading www.
    static func normalize(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("www.") { name.removeFirst(4) }
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// The list by normalized name; a name repeated with different rows is ambiguous.
    static func index(_ rows: [WorkspaceDocument]) -> [String: DomainLookup] {
        var out: [String: DomainLookup] = [:]
        for row in rows {
            let key = normalize(row.text("domain"))
            guard !key.isEmpty else { continue }
            switch out[key] {
            case nil: out[key] = .row(row)
            case .row(let seen)? where seen == row: break
            default: out[key] = .ambiguous
            }
        }
        return out
    }

    /// The state this kind acts on, or nil when it no longer applies to the row.
    static func fingerprint(_ kind: Kind, _ row: WorkspaceDocument) -> String? {
        let hosts = row.rows("tracking_domains")
        let redirect = row.object("redirect")
        let vendor = row.object("vendor_domain")
        switch kind {
        case .recheckTracking:
            guard hosts.count == 1, let host = hosts.first, !host.flag("verified"), !host.text("host").isEmpty,
                  host.int("mailboxes") >= row.int("mailboxes") else { return nil }
            return host.text("host").lowercased()
        case .verifyRedirect:
            guard !redirect.isEmpty, !redirect.flag("verified") else { return nil }
            return redirectKey(redirect)
        case .clearTracking:
            guard !hosts.isEmpty else { return nil }
            return hosts.map { $0.text("host").lowercased() }.sorted().joined(separator: " ")
        case .deleteRedirect:
            guard !redirect.isEmpty else { return nil }
            return redirectKey(redirect)
        case .unforward:
            guard redirect.isEmpty, vendor.flag("can_unforward"), !vendor.text("forwarding").isEmpty else { return nil }
            return vendor.text("forwarding")
        case .serveFromCloud:
            guard rescuable(row) else { return nil }
            return redirectKey(redirect)
        }
    }

    /// A verified self-served redirect visitors do not get, which Cloud could serve instead.
    static func rescuable(_ row: WorkspaceDocument) -> Bool {
        let redirect = row.object("redirect")
        // Cloudflare refusing the records is fixed in DNS, not by moving servers.
        return !redirect.isEmpty && redirect.text("served_by") != "cloud" && redirect["target_active"] != .bool(false)
            && SendingDomain.redirectBlocked(redirect) && !["edge_record", "edge_inactive"].contains(redirect.object("reach").text("hint"))
    }

    private static func redirectKey(_ redirect: WorkspaceDocument) -> String {
        [redirect.text("target_url"), redirect.flag("include_www") ? "www" : "root", redirect.text("served_by", "instance")].joined(separator: "|")
    }

    static func make(_ kind: Kind, _ row: WorkspaceDocument) -> DomainStep? {
        guard !normalize(row.text("domain")).isEmpty, let print = fingerprint(kind, row) else { return nil }
        let redirect = row.object("redirect")
        let detail: String
        switch kind {
        case .recheckTracking, .clearTracking: detail = row.rows("tracking_domains").map { $0.text("host") }.joined(separator: ", ")
        case .verifyRedirect, .deleteRedirect, .serveFromCloud:
            detail = SendingDomain.short(redirect.text("target_url")) + (redirect.flag("include_www") ? " · with www" : "")
        case .unforward: detail = SendingDomain.short(row.object("vendor_domain").text("forwarding"))
        }
        return DomainStep(domain: row.text("domain"), kind: kind, reviewed: print, detail: detail, mailboxes: row.int("mailboxes"))
    }

    /// Why the fresh row no longer takes this step, or nil when it still matches the review.
    func skipReason(_ lookup: DomainLookup) -> String? {
        let fresh: WorkspaceDocument
        switch lookup {
        case .absent: return "No mailbox in this workspace uses this domain any more."
        case .ambiguous: return "The list now shows this domain more than once with different settings, so nothing was sent for it."
        case .row(let row): fresh = row
        }
        if Self.fingerprint(kind, fresh) == reviewed {
            guard coversMailboxes, fresh.int("mailboxes") != mailboxes else { return nil }
            return "It has \(fresh.int("mailboxes")) mailboxes now, not the \(mailboxes) you reviewed, so nothing was changed."
        }
        switch kind {
        case .recheckTracking:
            return fresh.rows("tracking_domains").allSatisfy { $0.flag("verified") } && !fresh.rows("tracking_domains").isEmpty
                ? "Its tracking host is verified now." : "Its tracking hosts changed since you reviewed them."
        case .verifyRedirect:
            return fresh.object("redirect").flag("verified") ? "Its redirect is verified now." : "Its redirect changed since you reviewed it."
        case .clearTracking: return "Its tracking hosts changed since you reviewed them, so nothing was cleared."
        case .deleteRedirect, .unforward: return "Its redirect changed since you reviewed it, so nothing was removed."
        case .serveFromCloud:
            let redirect = fresh.object("redirect")
            if redirect.flag("verified") && !SendingDomain.redirectBlocked(redirect) { return "It reaches visitors now, so it stays where it is." }
            return "Its redirect changed since you reviewed it, so it was not moved."
        }
    }

    /// Whether a fresh row shows this change in place, for a step whose answer was missing or never arrived.
    func inPlace(_ lookup: DomainLookup) -> Bool {
        guard case .row(let fresh) = lookup else { return false }
        let redirect = fresh.object("redirect")
        switch kind {
        case .recheckTracking, .verifyRedirect: return false
        case .clearTracking: return fresh.rows("tracking_domains").isEmpty
        case .deleteRedirect: return redirect.isEmpty
        case .unforward: return redirect.isEmpty && fresh.object("vendor_domain").text("forwarding").isEmpty
        case .serveFromCloud:
            let parts = reviewed.components(separatedBy: "|")
            guard parts.count >= 3 else { return false }
            return redirect.text("served_by") == "cloud" && redirect.text("target_url") == parts.dropLast(2).joined(separator: "|")
                && redirect.flag("include_www") == (parts[parts.count - 2] == "www")
        }
    }
}

/// What happened to one step.
struct DomainStepOutcome: Equatable {
    enum State: Equatable {
        case waiting, sending
        case done
        /// The server checked it and refused; nothing changed.
        case refused
        /// No answer arrived, so it may or may not have happened.
        case unknown
        /// The server found nothing to act on; never counted as done unless the list read afterwards shows it in place.
        case missing
        /// Its row changed since the review, so it was not sent.
        case skipped
        case notSent
    }

    var state: State = .waiting
    var message = ""
}

/// Sends confirmed domain steps a few at a time, bound to the member, workspace, access, sign-in and server they were confirmed under.
@MainActor @Observable
final class DomainSelectionRun {
    enum Phase: Equatable { case idle, revalidating, running, paused, stopping, finished }

    private struct Scope: Equatable {
        let owner: WorkspaceOwner
        let access: String
        let identity: Int
        let origin: String
    }

    typealias Preflight = @MainActor ([DomainStep]) async -> String?

    private(set) var phase: Phase = .idle
    private(set) var steps: [DomainStep] = []
    private(set) var outcomes: [String: DomainStepOutcome] = [:]
    private(set) var stopReason: String?
    /// The list read after the run, for a retry reviewed against what is there now; nil while unread or after a failed read.
    private(set) var latest: [WorkspaceDocument]?
    private(set) var rereadIssue: String?
    private(set) var rereading = false
    var needsReauth = false

    @ObservationIgnored private var queue: [DomainStep] = []
    @ObservationIgnored private var scope: Scope?
    @ObservationIgnored private var limit = 4
    @ObservationIgnored private var stopAsked = false
    /// A request asked for a recent sign-in; the prompt waits until every request in flight has answered.
    @ObservationIgnored private var reauthPending = false
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var preflight: Preflight?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var rereadTask: Task<Void, Never>?
    @ObservationIgnored private weak var session: SessionStore?
    @ObservationIgnored private var api: APIClient?

    var running: Bool { [.revalidating, .running, .paused, .stopping].contains(phase) }
    var finishedCount: Int { outcomes.values.filter { ![.waiting, .sending].contains($0.state) }.count }

    func outcome(_ step: DomainStep) -> DomainStepOutcome { outcomes[step.id] ?? DomainStepOutcome() }

    /// Domains (as listed) whose every step went through; only these leave the selection.
    var succeeded: Set<String> {
        let byDomain = Dictionary(grouping: steps, by: \.key)
        return Set(byDomain.filter { key, steps in !key.isEmpty && steps.allSatisfy { outcome($0).state == .done } }
            .values.flatMap { $0.map { $0.domain.lowercased() } })
    }

    /// Starts confirmed steps. `preflight` runs after each fresh read and before anything is sent; a message stops the run.
    func start(_ steps: [DomainStep], limit: Int, confirmedAccess: String, session: SessionStore, api: APIClient, preflight: Preflight? = nil) {
        guard phase == .idle, !steps.isEmpty else { return }
        // One step per domain and kind; a pair listed twice with different reviews is refused rather than guessed.
        var order: [String] = []
        var groups: [String: [DomainStep]] = [:]
        for step in steps {
            if groups[step.id] == nil { order.append(step.id) }
            groups[step.id, default: []].append(step)
        }
        self.steps = order.compactMap { groups[$0]?.first }
        outcomes = [:]
        for id in order {
            guard let group = groups[id], let first = group.first else { continue }
            if first.key.isEmpty {
                outcomes[id] = DomainStepOutcome(state: .skipped, message: "It has no domain name, so nothing was sent.")
            } else if group.contains(where: { $0.reviewed != first.reviewed || $0.mailboxes != first.mailboxes }) {
                outcomes[id] = DomainStepOutcome(state: .skipped, message: "It was listed more than once with different settings, so nothing was sent for it.")
            } else {
                outcomes[id] = DomainStepOutcome()
            }
        }
        stopReason = nil
        latest = nil
        rereadIssue = nil
        guard let owner = session.workspaceOwner, session.shellIdentity == confirmedAccess, !session.isSwitchingOrganization,
              session.canAct(.manageEmails) else {
            return finish(WorkspaceAsk<Void>.outdated)
        }
        self.session = session
        self.api = api
        self.limit = max(1, limit)
        self.preflight = preflight
        stopAsked = false
        reauthPending = false
        phase = .revalidating
        let candidates = self.steps.filter { outcome($0).state == .waiting }
        task = Task {
            let scope = Scope(owner: owner, access: confirmedAccess, identity: await api.identity, origin: APIClient.originKey())
            self.scope = scope
            guard let ready = await revalidate(candidates, before: "before changing them") else { return }
            queue = ready
            phase = .running
            await drain()
        }
    }

    /// Stops after the requests in flight; those are never cancelled, so their answers are still recorded.
    func stop() {
        guard running else { return }
        stopAsked = true
        if stopReason == nil { stopReason = "Stopped before the remaining changes were sent." }
        switch phase {
        case .paused: finish(nil)
        case .running, .revalidating: phase = .stopping
        default: break
        }
    }

    /// Re-reads the list after a confirmed sign-in and sends only the queued steps that still match their review.
    func resumeAfterReauth() {
        guard phase == .paused, !draining else { return }
        needsReauth = false
        phase = .revalidating
        let candidates = queue
        queue = []
        task = Task {
            guard let ready = await revalidate(candidates, before: "after the sign-in") else { return }
            queue = ready
            phase = .running
            await drain()
        }
    }

    func reauthDismissed() {
        guard phase == .paused, !needsReauth else { return }
        finish("A recent sign-in was not confirmed, so the remaining changes were not sent.")
    }

    private func scopeProblem() async -> String? {
        guard let scope, let session, let api else { return RequestScopeError.signedOut.localizedDescription }
        if session.workspaceOwner != scope.owner || session.isSwitchingOrganization { return RequestScopeError.workspaceChanged.localizedDescription }
        if APIClient.originKey() != scope.origin { return RequestScopeError.serverChanged.localizedDescription }
        if await api.identity != scope.identity { return RequestScopeError.signedOut.localizedDescription }
        if session.shellIdentity != scope.access || !session.canAct(.manageEmails) {
            return "Your access in this workspace changed, so the remaining changes were not sent."
        }
        return nil
    }

    private func bound<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        guard let scope else { throw RequestScopeError.signedOut }
        return try await WorkspaceContext.$identity.withValue(scope.identity) {
            try await WorkspaceContext.$owner.withValue(scope.owner) { try await work() }
        }
    }

    /// Reads the list again and marks every candidate whose row changed as skipped; nil when the run ended instead.
    private func revalidate(_ candidates: [DomainStep], before moment: String) async -> [DomainStep]? {
        if let problem = await scopeProblem() {
            finish(problem)
            return nil
        }
        guard let api else { return nil }
        let fresh: [WorkspaceDocument]
        do {
            fresh = try await bound { try await WorkspaceQuery("emails/domains").fetchAll(api) }
        } catch {
            finish("The domains could not be read again \(moment), so nothing more was sent: \(error.localizedDescription)")
            return nil
        }
        if stopAsked {
            finish(nil)
            return nil
        }
        let index = DomainStep.index(fresh)
        var ready: [DomainStep] = []
        for step in candidates {
            if let reason = step.skipReason(index[step.key] ?? .absent) {
                outcomes[step.id] = DomainStepOutcome(state: .skipped, message: reason)
            } else {
                ready.append(step)
            }
        }
        if let preflight, !ready.isEmpty, let problem = await preflight(ready) {
            finish(problem)
            return nil
        }
        if stopAsked {
            finish(nil)
            return nil
        }
        if let problem = await scopeProblem() {
            finish(problem)
            return nil
        }
        if stopAsked {
            finish(nil)
            return nil
        }
        return ready
    }

    /// The one drain of a run; it returns only once every request it started has answered.
    private func drain() async {
        guard !draining, phase == .running else { return }
        draining = true
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< min(limit, max(queue.count, 1)) {
                group.addTask { await self.worker() }
            }
        }
        draining = false
        // A stop or a refusal outranks a sign-in prompt.
        if stopAsked { return finish(nil) }
        if reauthPending, !queue.isEmpty {
            reauthPending = false
            phase = .paused
            needsReauth = true
            return
        }
        finish(nil)
    }

    private func worker() async {
        while !stopAsked, !reauthPending, phase == .running, !queue.isEmpty {
            if let problem = await scopeProblem() {
                halt(problem)
                return
            }
            guard !stopAsked, !reauthPending, phase == .running, !queue.isEmpty else { return }
            let step = queue.removeFirst()
            await perform(step)
        }
    }

    private func halt(_ reason: String) {
        if stopReason == nil { stopReason = reason }
        stopAsked = true
    }

    private func perform(_ step: DomainStep) async {
        guard let api else { return }
        outcomes[step.id]?.state = .sending
        do {
            let value = try await bound { try await Self.send(step, api) }
            outcomes[step.id] = Self.answered(step, value.record)
        } catch let failure as APIError where failure.code == "reauth_required" {
            if stopAsked {
                outcomes[step.id] = DomainStepOutcome(state: .notSent, message: "It needed a recent sign-in after the run had stopped, so it was not sent.")
            } else {
                // Nothing changed, so the same step is sent again once the sign-in is confirmed.
                outcomes[step.id] = DomainStepOutcome()
                queue.insert(step, at: 0)
                reauthPending = true
            }
        } catch let failure as APIError {
            session?.notePartnerRefusal(failure.code, in: scope?.owner.orgID)
            switch failure {
            case .server(404, _):
                outcomes[step.id] = DomainStepOutcome(state: .missing, message: Self.missingMessage(step))
            case .server(let status, _) where (400 ..< 500).contains(status) && status != 408:
                outcomes[step.id] = DomainStepOutcome(state: .refused, message: failure.localizedDescription)
                if status == 403 { halt("Warmbly refused a change for this workspace (\(failure.localizedDescription)), so the rest were not sent.") }
            case .rateLimited, .unauthorized, .notConfigured:
                outcomes[step.id] = DomainStepOutcome(state: .notSent, message: failure.localizedDescription)
                halt(failure.localizedDescription)
            default:
                outcomes[step.id] = DomainStepOutcome(state: .unknown, message: failure.localizedDescription + " It may have gone through; check the domain before repeating it.")
            }
        } catch let failure as RequestScopeError {
            outcomes[step.id] = DomainStepOutcome(state: .unknown, message: failure.localizedDescription)
            halt(failure.localizedDescription)
        } catch {
            outcomes[step.id] = DomainStepOutcome(state: .unknown, message: error.localizedDescription + " It may have gone through; check the domain before repeating it.")
        }
    }

    private static func send(_ step: DomainStep, _ api: APIClient) async throws -> WorkspaceValue {
        let path = "emails/domains/\(step.domain)"
        switch step.kind {
        case .recheckTracking: return try await api.change(.put, "\(path)/tracking", ["host": .string(step.reviewed)])
        case .verifyRedirect: return try await api.change(.post, "\(path)/redirect/verify")
        case .clearTracking: return try await api.change(.put, "\(path)/tracking", ["host": .string("")])
        case .deleteRedirect: return try await api.change(.delete, "\(path)/redirect")
        case .unforward: return try await api.change(.put, "\(path)/vendor-forwarding", ["url": .string("")], timeout: DomainTimeout.vendor)
        case .serveFromCloud:
            // The fingerprint holds the exact website and www choice the member reviewed.
            let parts = step.reviewed.components(separatedBy: "|")
            guard parts.count >= 3 else { throw WorkspaceIssue("The reviewed redirect could not be read back.") }
            // The website itself may hold a "|", so only the last two parts are the flags.
            let target = parts.dropLast(2).joined(separator: "|")
            return try await api.change(.put, "\(path)/redirect", ["target_url": .string(target), "include_www": .bool(parts[parts.count - 2] == "www"),
                                                                   "served_by": .string("cloud")])
        }
    }

    /// The outcome an answer supports; a reply that does not show the change is not counted as done.
    private static func answered(_ step: DomainStep, _ result: WorkspaceDocument) -> DomainStepOutcome {
        let applied = result.int("mailboxes")
        let reach = applied == step.mailboxes ? "" : " It applied to \(applied) \(applied == 1 ? "mailbox" : "mailboxes"), not the \(step.mailboxes) reviewed."
        switch step.kind {
        case .recheckTracking:
            let tracking = result.object("tracking")
            let text = tracking.flag("tracking_domain_verified") ? "Verified." : ("Still waiting for DNS. " + tracking.text("message")).trimmedField
            return DomainStepOutcome(state: .done, message: text + reach)
        case .verifyRedirect:
            return DomainStepOutcome(state: .done, message: result.flag("verified") ? "Verified." : ("Still waiting for DNS. " + result.text("last_error")).trimmedField)
        case .clearTracking:
            guard result.object("tracking").text("tracking_domain").isEmpty else {
                return DomainStepOutcome(state: .unknown, message: "The answer still names a tracking host. Open the domain to check it.")
            }
            return DomainStepOutcome(state: .done, message: "Back on the shared tracking host." + reach)
        case .deleteRedirect: return DomainStepOutcome(state: .done, message: "Redirect removed. Remove its records at the DNS provider too.")
        case .unforward:
            return DomainStepOutcome(state: .done, message: result.flag("forwarding_reviewed") ? "Asked; the vendor's staff apply it by hand." : "Vendor forwarding stopped.")
        case .serveFromCloud:
            guard result.text("served_by") == "cloud" else {
                return DomainStepOutcome(state: .unknown, message: "The answer does not show it served from Warmbly Cloud. Open the domain to check it.")
            }
            return DomainStepOutcome(state: .done, message: "Served from Warmbly Cloud. Replace its root records with the ones the domain lists.")
        }
    }

    private static func missingMessage(_ step: DomainStep) -> String {
        switch step.kind {
        case .recheckTracking, .clearTracking: "Warmbly found no mailbox on this domain in the workspace, so no tracking host was changed."
        case .verifyRedirect: "Warmbly found no redirect on it to check."
        case .deleteRedirect: "Warmbly found no redirect it could remove. It may already be gone, or a linked instance may manage it."
        case .unforward: "Warmbly found no vendor forwarding it could stop."
        case .serveFromCloud: "Warmbly found no mailbox or redirect for it, so it was not moved."
        }
    }

    /// Ends the run once; whatever was not answered is shown as not sent.
    private func finish(_ reason: String?) {
        guard phase != .finished else { return }
        if let reason, stopReason == nil { stopReason = reason }
        for step in steps where [DomainStepOutcome.State.waiting, .sending].contains(outcomes[step.id]?.state ?? .waiting) {
            outcomes[step.id] = DomainStepOutcome(state: .notSent, message: "Not sent.")
        }
        queue = []
        needsReauth = false
        reauthPending = false
        task = nil
        let changed = outcomes.values.contains { [.done, .unknown, .missing].contains($0.state) }
        phase = .finished
        if changed { NotificationCenter.default.post(name: .workspaceDidChange, object: nil) }
        Task { await reread() }
    }

    /// Reads the domains after the run, joining a read already in flight, so a retry is reviewed against what is there now.
    func reread() async {
        if let rereadTask { return await rereadTask.value }
        let read = Task { await performReread() }
        rereadTask = read
        await read.value
        rereadTask = nil
    }

    private func performReread() async {
        guard scope != nil, let api else { return }
        rereadIssue = nil
        rereading = true
        defer { rereading = false }
        if let problem = await scopeProblem() {
            latest = nil
            rereadIssue = problem
            return
        }
        do {
            let rows = try await bound { try await WorkspaceQuery("emails/domains").fetchAll(api) }
            // An answer from before a switch, sign-out or access change is dropped.
            if let problem = await scopeProblem() {
                latest = nil
                rereadIssue = problem
                return
            }
            latest = rows
            settle(DomainStep.index(rows))
        } catch {
            latest = nil
            rereadIssue = "Could not read the domains again, so a retry waits for a fresh read: \(error.localizedDescription)"
        }
    }

    /// Confirms a missing or unanswered change the fresh list shows in place; anything else keeps its result.
    private func settle(_ index: [String: DomainLookup]) {
        for step in steps where step.destructive {
            let current = outcome(step)
            guard [.missing, .unknown].contains(current.state) else { continue }
            let lookup = index[step.key] ?? .absent
            if step.inPlace(lookup) {
                outcomes[step.id] = DomainStepOutcome(state: .done, message: current.state == .missing
                    ? "Nothing was left to change; the domain now shows it done." : "No answer arrived, but the domain now shows the change in place.")
            } else if current.state == .missing, lookup == .absent {
                outcomes[step.id] = DomainStepOutcome(state: .missing, message: "No mailbox in this workspace uses this domain now, so nothing was changed.")
            }
        }
    }

    /// Why a retry cannot be reviewed now, or nil when the fresh list was read in this run's scope.
    func retryProblem() async -> String? {
        guard phase == .finished else { return "Wait for the run to finish." }
        if rereading || rereadTask != nil { return "The domains are still being read again." }
        if let problem = await scopeProblem() { return problem }
        return latest == nil ? "Read the domains again before reviewing a retry." : nil
    }

    /// Steps that may be reviewed again: refused or unsent ones, unanswered checks, and unanswered changes only when asked.
    func retrySteps(includeUnconfirmed: Bool) -> [DomainStep] {
        steps.filter {
            guard !$0.key.isEmpty else { return false }
            switch outcome($0).state {
            case .refused, .notSent: return true
            case .unknown: return includeUnconfirmed || !$0.destructive
            default: return false
            }
        }
    }
}
