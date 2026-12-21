import Foundation
import Observation

/// Sends a confirmed bulk plan one request at a time, bound to the member, workspace, access, sign-in and server it was confirmed under.
@MainActor @Observable
final class DomainBulkRun {
    enum Phase: Equatable { case idle, running, paused, stopping, finished }

    private struct Scope: Equatable {
        let owner: WorkspaceOwner
        let access: String
        let identity: Int
        let origin: String
    }

    private(set) var phase: Phase = .idle
    private(set) var outcomes: [String: DomainBulkOutcome] = [:]
    private(set) var order: [String] = []
    private(set) var sent = 0
    private(set) var total = 0
    /// Why the run stopped early, if it did.
    private(set) var stopReason: String?
    private(set) var rereading = false
    private(set) var rereadIssue: String?
    /// A request asked for a fresh sign-in; the run waits for it.
    var needsReauth = false

    @ObservationIgnored private var queue: [DomainBulkJob] = []
    @ObservationIgnored private var scope: Scope?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopAsked = false
    @ObservationIgnored private weak var session: SessionStore?
    @ObservationIgnored private var api: APIClient?

    var running: Bool { phase == .running || phase == .paused || phase == .stopping }
    var results: [DomainBulkOutcome] { order.compactMap { outcomes[$0] } }
    var failedRows: [DomainBulkOutcome] { results.filter(\.failed) }

    /// Starts a confirmed plan; nothing is sent if the member, workspace or access changed since it was confirmed.
    func start(_ jobs: [DomainBulkJob], confirmedAccess: String, session: SessionStore, api: APIClient) {
        guard !running, !jobs.isEmpty else { return }
        guard let owner = session.workspaceOwner, session.shellIdentity == confirmedAccess, !session.isSwitchingOrganization else {
            stopReason = WorkspaceAsk<Void>.outdated
            phase = .finished
            return
        }
        self.session = session
        self.api = api
        queue = jobs
        total = jobs.count
        sent = 0
        stopAsked = false
        stopReason = nil
        rereadIssue = nil
        outcomes = [:]
        order = []
        for job in jobs {
            for (domain, value) in job.values {
                if outcomes[domain] == nil { outcomes[domain] = DomainBulkOutcome(domain: domain); order.append(domain) }
                outcomes[domain]?[job.kind] = DomainBulkPart(kind: job.kind, asked: value, server: job.server, state: .notSent)
            }
        }
        phase = .running
        task = Task {
            let scope = Scope(owner: owner, access: confirmedAccess, identity: await api.identity, origin: APIClient.originKey())
            self.scope = scope
            await drain()
        }
    }

    /// Stops after the request in flight; that one is never cancelled, so its answer is still recorded.
    func stop() {
        guard running else { return }
        stopAsked = true
        if phase == .paused { finish("Stopped before the remaining requests were sent.") } else { phase = .stopping }
    }

    /// The fresh sign-in was confirmed: the request that asked for it is sent again with the rest.
    func resumeAfterReauth() {
        guard phase == .paused else { return }
        needsReauth = false
        phase = .running
        task = Task { await drain() }
    }

    func reauthDismissed() {
        guard phase == .paused, !needsReauth else { return }
        finish("A recent sign-in was not confirmed, so the remaining requests were not sent.")
    }

    /// Whether the run may send another request on behalf of who confirmed it.
    private func scopeProblem() async -> String? {
        guard let scope, let session, let api else { return RequestScopeError.signedOut.localizedDescription }
        if session.workspaceOwner != scope.owner || session.isSwitchingOrganization { return RequestScopeError.workspaceChanged.localizedDescription }
        if APIClient.originKey() != scope.origin { return RequestScopeError.serverChanged.localizedDescription }
        if await api.identity != scope.identity { return RequestScopeError.signedOut.localizedDescription }
        if session.shellIdentity != scope.access || !session.canAct(.manageEmails) {
            return "Your access in this workspace changed, so the remaining requests were not sent."
        }
        return nil
    }

    private func drain() async {
        while let job = queue.first {
            if stopAsked { return finish("Stopped before the remaining requests were sent.") }
            if let problem = await scopeProblem() { return finish(problem) }
            guard let scope, let api else { return }
            do {
                let value = try await WorkspaceContext.$identity.withValue(scope.identity) {
                    try await WorkspaceContext.$owner.withValue(scope.owner) {
                        try await api.change(.post, "emails/domains/bulk", job.body, timeout: DomainTimeout.bulk)
                    }
                }
                record(job, rows: value.record.rows("data"))
            } catch let failure as APIError where failure.code == "reauth_required" {
                phase = .paused
                needsReauth = true
                return
            } catch let failure as APIError {
                session?.notePartnerRefusal(failure.code, in: scope.owner.orgID)
                recordFailure(job, failure)
                if case .server(let status, _) = failure, status == 403 {
                    return finish("Warmbly refused the request for this workspace (\(failure.localizedDescription)), so the remaining requests were not sent.")
                }
            } catch let failure as RequestScopeError {
                // It may have been refused before sending or its answer discarded after, so it is not known either way.
                mark(job, .unknown, failure.localizedDescription)
                return finish(failure.localizedDescription)
            } catch is CancellationError {
                mark(job, .unknown, "The request was interrupted before its answer arrived.")
                return finish("Interrupted. Re-check these domains before repeating anything.")
            } catch {
                mark(job, .unknown, error.localizedDescription)
            }
            queue.removeFirst()
            sent += 1
        }
        finish(nil)
    }

    private func finish(_ reason: String?) {
        if reason != nil { stopReason = reason }
        queue = []
        needsReauth = false
        phase = .finished
        task = nil
        NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        Task { await reread() }
    }

    /// Merges one answer: a row the server left out is not counted as done.
    private func record(_ job: DomainBulkJob, rows: [WorkspaceDocument]) {
        var answered = Set<String>()
        for row in rows {
            let domain = row.text("domain").lowercased()
            let part = row.object(job.kind.rawValue)
            guard job.domains.contains(domain), !part.isEmpty else { continue }
            answered.insert(domain)
            let error = part.text("error")
            update(domain, job.kind) {
                $0.state = error.isEmpty ? .applied : .refused
                $0.result = part
                $0.message = error.isEmpty ? part.text("note") : error
            }
        }
        for domain in job.domains where !answered.contains(domain) {
            update(domain, job.kind) {
                $0.state = .unknown
                $0.message = "The answer did not include this domain, so whether it changed is not known."
            }
        }
    }

    /// A 4xx answer means the server checked the request before doing anything; anything else may have run.
    private func recordFailure(_ job: DomainBulkJob, _ failure: APIError) {
        switch failure {
        case .server(let status, _) where (400 ..< 500).contains(status) && status != 408:
            mark(job, .refused, failure.localizedDescription)
        case .rateLimited, .unauthorized, .notConfigured:
            mark(job, .notSent, failure.localizedDescription)
        default:
            let detail = (failure.localizedDescription) + " Some of these domains may have changed; re-check them before trying again."
            mark(job, .unknown, detail)
        }
    }

    private func mark(_ job: DomainBulkJob, _ state: DomainBulkPart.State, _ message: String) {
        for domain in job.domains {
            update(domain, job.kind) {
                $0.state = state
                $0.message = message
            }
        }
    }

    private func update(_ domain: String, _ kind: DomainBulkPart.Kind, _ change: (inout DomainBulkPart) -> Void) {
        guard var part = outcomes[domain]?[kind] else { return }
        change(&part)
        outcomes[domain]?[kind] = part
    }

    /// The failed parts sent again with exactly what was asked; applied parts never repeat, unconfirmed ones only when chosen.
    func retryJobs(includeUnconfirmed: Bool) -> [DomainBulkJob] {
        var groups: [(kind: DomainBulkPart.Kind, server: String, values: [(String, String)])] = []
        for outcome in results {
            for part in outcome.parts where part.retryable && (part.state != .unknown || includeUnconfirmed) {
                if let index = groups.firstIndex(where: { $0.kind == part.kind && $0.server == part.server }) {
                    groups[index].values.append((outcome.domain, part.asked))
                } else {
                    groups.append((kind: part.kind, server: part.server, values: [(outcome.domain, part.asked)]))
                }
            }
        }
        return groups.sorted { $0.kind == .tracking && $1.kind == .redirect }.flatMap { group in
            stride(from: 0, to: group.values.count, by: DomainBulk.chunk).map { start in
                DomainBulkJob(kind: group.kind, server: group.server,
                              values: Array(group.values[start ..< min(start + DomainBulk.chunk, group.values.count)]))
            }
        }
    }

    /// Reads the domains again after the run; an unanswered part whose asked value is now in place is shown as such, never as applied.
    func reread() async {
        guard let session, let api, let scope, session.workspaceOwner == scope.owner else { return }
        rereading = true
        rereadIssue = nil
        defer { rereading = false }
        do {
            let fresh = try await WorkspaceContext.$owner.withValue(scope.owner) {
                try await WorkspaceQuery("emails/domains").fetchAll(api)
            }
            guard session.workspaceOwner == scope.owner else { return }
            let rows = Dictionary(fresh.map { ($0.text("domain").lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            for domain in order {
                guard let row = rows[domain] else { continue }
                for kind in [DomainBulkPart.Kind.tracking, .redirect] {
                    guard let part = outcomes[domain]?[kind], part.state == .unknown else { continue }
                    let inPlace = kind == .tracking
                        ? row.rows("tracking_domains").contains { $0.text("host").lowercased() == part.asked }
                        : DomainBulk.sameURL(row.object("redirect").text("target_url"), part.asked)
                            || DomainBulk.sameURL(row.object("vendor_domain").text("forwarding"), part.asked)
                    update(domain, kind) { $0.confirmedByReread = inPlace }
                }
            }
        } catch {
            rereadIssue = "Could not read the domains again: \(error.localizedDescription)"
        }
    }
}
