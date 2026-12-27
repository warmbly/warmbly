import Foundation
import SwiftUI

// MARK: - Scope

/// Who, where and with what authority a bulk run was confirmed; every send checks it again.
struct MailboxRunGuard: Sendable, Equatable {
    let owner: WorkspaceOwner
    let identity: Int
    let origin: String

    init(_ binding: MailboxRunBinding) {
        owner = binding.owner
        identity = binding.identity
        origin = APIClient.originKey()
    }

    /// Same member, workspace, server and sign-in, still allowed to change mailboxes (a reseller pause revokes that).
    @MainActor
    func holds(_ session: SessionStore, _ api: APIClient) async -> Bool {
        guard session.workspaceOwner == owner, session.canAct(.manageEmails), APIClient.originKey() == origin else { return false }
        let now = await api.identity
        return now == identity && session.workspaceOwner == owner && session.canAct(.manageEmails) && APIClient.originKey() == origin
    }
}

// MARK: - Wire

/// One request of a bulk route, kept byte for byte with its key so an unclear answer can be asked for again.
struct MailboxBulkRequest: Identifiable, Sendable {
    let id: Int
    let path: String
    /// Unique ids, in the order they were sent.
    let ids: [String]
    let body: Data
    let key: String
    /// When it first went out; the key protects a resend only within `SendAttempt.keyLifetime` of this.
    var firstSent: Date?
    /// The last send had no answer at all, so the same bytes under the same key can still return the first one.
    var awaitingAnswer = false

    var keyAlive: Bool { firstSent.map { SendAttempt.keyIsLive(since: $0) } ?? true }
    var replayable: Bool { awaitingAnswer && keyAlive }
}

enum MailboxBulkWire {
    /// `handler.BulkMailboxMax`.
    static let chunk = 500

    enum Answer: Sendable {
        /// One outcome per sent id (lowercased).
        case rows([String: MailboxStepResult])
        /// The whole request had one outcome; `fenced` when the app refused it for a changed scope.
        case whole(MailboxStepResult, fenced: Bool)
        /// The server asked for a fresh sign-in; the key was released, nothing applied.
        case reauth
    }

    /// Unique ids (case-insensitively) in their first order.
    static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Server-sized requests, each with its own bytes and key, numbered from `first`.
    static func build(path: String, ids: [String], extra: WorkspaceDocument, first: Int) throws -> [MailboxBulkRequest] {
        let all = unique(ids)
        var out: [MailboxBulkRequest] = []
        var start = 0
        while start < all.count {
            let slice = Array(all[start ..< min(start + chunk, all.count)])
            var body = extra
            body["email_ids"] = .strings(slice)
            out.append(MailboxBulkRequest(id: first + out.count, path: path, ids: slice,
                                          body: try APIClient.encoder.encode(body), key: UUID().uuidString))
            start += chunk
        }
        return out
    }

    static func send(_ api: APIClient, binding: MailboxRunBinding, _ request: MailboxBulkRequest) async -> Answer {
        do {
            let path = "emails/bulk/\(request.path)", body = request.body, key = request.key
            let response: MailboxBulkResponse = try await binding.run {
                try await api.request(.post, path, bodyData: body, idempotencyKey: key, timeout: 120)
            }
            return .rows(read(response, asked: request.ids))
        } catch {
            guard let result = MailboxStepResult.from(error) else { return .reauth }
            return .whole(result, fenced: error is RequestScopeError)
        }
    }

    /// Exactly one row per asked id counts; a missing or repeated row is never read as done, extra rows are ignored.
    static func read(_ response: MailboxBulkResponse, asked: [String]) -> [String: MailboxStepResult] {
        var rows: [String: [MailboxBulkResult]] = [:]
        for row in response.results ?? [] { rows[row.id.lowercased(), default: []].append(row) }
        var out: [String: MailboxStepResult] = [:]
        for id in asked.map({ $0.lowercased() }) {
            let answered = rows[id] ?? []
            switch answered.count {
            case 1:
                let row = answered[0]
                out[id] = row.ok ? .ok : .refused(row.message ?? row.code ?? "Refused.")
            case 0:
                out[id] = .unsettled("The server's answer left this mailbox out. Check it before trying again.")
            default:
                out[id] = .unsettled("The server answered for this mailbox more than once. Check it before trying again.")
            }
        }
        return out
    }
}

// MARK: - Warmbly Cloud handling of a selection

/// Which selected mailboxes Warmbly Cloud warms, read once for one bulk review.
struct MailboxBulkCloud: Equatable {
    enum Owner: Equatable {
        case local
        /// Enrolled; `settings` when Cloud already keeps its warmup values (zero rules apply).
        case cloud(settings: Bool)
        case unknown(String)
    }

    var owners: [String: Owner]

    func owner(_ id: String) -> Owner { owners[id.lowercased()] ?? .unknown("Not checked yet.") }
    func enrolled(_ ids: [String]) -> [String] { ids.filter { if case .cloud = owner($0) { true } else { false } } }
    func keepsSettings(_ ids: [String]) -> [String] { ids.filter { owner($0) == .cloud(settings: true) } }
    func unknown(_ ids: [String]) -> [String] { ids.filter { if case .unknown = owner($0) { true } else { false } } }
    var reason: String? {
        for value in owners.values { if case let .unknown(why) = value { return why } }
        return nil
    }

    /// A hosted server warms everything itself; elsewhere the link is read, and nothing unread counts as local.
    static func read(_ api: APIClient, binding: MailboxRunBinding, ids: [String], selfHosted: Bool?) async -> MailboxBulkCloud {
        let keys = ids.map { $0.lowercased() }
        if selfHosted == false { return MailboxBulkCloud(owners: Dictionary(keys.map { ($0, .local) }, uniquingKeysWith: { a, _ in a })) }
        let read = (try? await binding.run { await MailboxCloudLink.read(api) }) ?? .failed("The workspace changed.")
        var owners: [String: Owner] = [:]
        for id in ids {
            let key = id.lowercased()
            switch MailboxCloudLink.ownership(read, id: id) {
            case .notApplicable, .local: owners[key] = .local
            case .cloud(let row): owners[key] = .cloud(settings: MailboxCloudLink.ownsSettings(row))
            case .hidden: owners[key] = .unknown("Your role can't read this server's Warmbly Cloud link.")
            case .checking: owners[key] = .unknown("Still checking.")
            case .unknown(let why): owners[key] = .unknown(why)
            }
        }
        return MailboxBulkCloud(owners: owners)
    }
}

/// The 0 values Warmbly Cloud refuses on a mailbox it keeps settings for, unless that value is 0 already.
enum MailboxCloudZero {
    struct Field {
        let key: String
        let name: String
        let current: @Sendable (EmailAccount) -> Int?
    }

    static let fields = [
        Field(key: "warmup_base", name: "Starting volume") { $0.warmupBase },
        Field(key: "warmup_increase", name: "Daily increase") { $0.warmupIncrease },
        Field(key: "warmup_max", name: "Maximum") { $0.warmupMax },
        Field(key: "warmup_reply_rate", name: "Replies") { $0.warmupReplyRate },
    ]

    /// Whether these changes set any Cloud-ruled value to 0, so ownership has to be known first.
    static func needsCheck(_ changes: WorkspaceDocument) -> Bool {
        fields.contains { changes[$0.key] == .integer(0) }
    }

    /// Why Cloud would refuse this mailbox, or nil when it takes these changes. Unknown handling is refused here too.
    static func refusal(_ changes: WorkspaceDocument, account: EmailAccount, cloud: MailboxBulkCloud) -> String? {
        let zeroed = fields.filter { changes[$0.key] == .integer(0) }
        guard !zeroed.isEmpty else { return nil }
        switch cloud.owner(account.id) {
        case .local, .cloud(settings: false): return nil
        case .unknown(let why):
            return "Left as it is: Warmbly couldn't confirm whether Warmbly Cloud warms it, and Cloud can't take 0. \(why)"
        case .cloud(settings: true):
            let blocked = zeroed.filter { ($0.current(account) ?? 1) != 0 }
            guard !blocked.isEmpty else { return nil }
            let names = blocked.map { "\($0.name) (now \($0.current(account).map(String.init) ?? "set"))" }
            return "Left as it is: Warmbly Cloud warms it and can't take 0 for \(names.joined(separator: ", ")). Use 1 or more, or change it in Warmbly Cloud."
        }
    }
}

/// Monday-first day masks, as the warmup schedule stores them.
enum MailboxWeekdays {
    static let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    static let every = 127

    static func text(_ mask: Int) -> String {
        if mask == every { return "every day" }
        if mask == 31 { return "Mon to Fri" }
        let picked = (0 ..< 7).filter { mask & (1 << $0) != 0 }.map { names[$0] }
        return picked.isEmpty ? "no days" : picked.joined(separator: ", ")
    }
}

// MARK: - Run

/// What a bulk run does to each mailbox; the routes and values are the server's.
enum MailboxBulkKind: Equatable {
    case pause, resume, stop, switchOn, switchOff
    case update(WorkspaceDocument)

    var path: String {
        switch self {
        case .pause, .resume, .stop: "warmup"
        case .switchOn, .switchOff: "status"
        case .update: "update"
        }
    }

    var extra: WorkspaceDocument {
        switch self {
        case .pause: ["action": .string("pause")]
        case .resume: ["action": .string("resume")]
        case .stop: ["action": .string("stop")]
        case .switchOn: ["status": .string("active")]
        case .switchOff: ["status": .string("inactive")]
        case .update(let changes): ["changes": .object(changes)]
        }
    }

    var title: String {
        switch self {
        case .pause: "Pause warmup"
        case .resume: "Resume warmup"
        case .stop: "Stop warmup"
        case .switchOn: "Switch on"
        case .switchOff: "Switch off"
        case .update: "Edit mailboxes"
        }
    }

    var progress: String {
        switch self {
        case .pause: "Pausing warmup"
        case .resume: "Resuming warmup"
        case .stop: "Stopping warmup"
        case .switchOn: "Switching on"
        case .switchOff: "Switching off"
        case .update: "Applying settings"
        }
    }

    var done: String {
        switch self {
        case .pause: "Paused"
        case .resume: "Resumed"
        case .stop: "Stopped"
        case .switchOn: "Switched on"
        case .switchOff: "Switched off"
        case .update: "Updated"
        }
    }

    /// A re-read row shows whether it applied (lifecycle and status do, a settings edit doesn't).
    var rowShowsOutcome: Bool { if case .update = self { false } else { true } }

    /// Whether a re-read row shows this already applied; nil when a row can't tell.
    func applied(_ account: EmailAccount) -> Bool? {
        switch self {
        // A paused anchor, or no anchor at all: nothing is sent or received either way.
        case .pause: account.warmupState == .paused || account.warmupState == .off
        case .resume: account.isWarmingActive
        // Stop keeps the anchor and sets participation off; an older server cleared the anchor instead.
        case .stop: account.isWarmupOff
        case .switchOn: account.status == "active"
        case .switchOff: account.status == "inactive"
        case .update: nil
        }
    }

    /// The same question for a Cloud-warmed mailbox from Cloud's report; Cloud takes no Stop, and an incomplete report can't tell.
    func applied(cloud activity: CloudWarmupActivity) -> Bool? {
        switch self {
        case .pause:
            switch activity {
            case .paused: return true
            case .active, .receiveOnly: return false
            default: return nil
            }
        case .resume:
            switch activity {
            case .active: return true
            case .paused: return false
            default: return nil
            }
        default:
            return nil
        }
    }
}

/// One bulk route over a frozen selection in sequential server-sized requests; a confirmed mailbox is never resent.
@MainActor @Observable
final class MailboxBulkActionRun {
    enum Phase { case ready, running, done }

    struct Row: Identifiable {
        let id: String
        let email: String
        var result: MailboxStepResult?
        /// Left out before sending, with why (Cloud rules); never sent by this run.
        var skipped: String?
        /// The request that last carried it.
        var request: Int?

        var summary: String {
            if let skipped { return skipped }
            switch result {
            case .ok?: return "Done"
            case let .refused(why)?: return "Refused. \(why)"
            case let .unknown(why)?: return "Unconfirmed. \(why)"
            case let .unsettled(why)?: return "Check first. \(why)"
            case nil: return "Not sent."
            }
        }
    }

    let kind: MailboxBulkKind
    private(set) var phase = Phase.ready
    private(set) var rows: [Row]
    private(set) var requests: [MailboxBulkRequest] = []
    private(set) var sent = 0
    private(set) var total = 0
    private(set) var stopping = false
    private(set) var notice: String?
    var needsReauth = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Requests still to send after a fresh sign-in, the first one with its original bytes and key.
    @ObservationIgnored private var pending: [Int] = []
    @ObservationIgnored private var scope: MailboxRunGuard?

    init(kind: MailboxBulkKind, accounts: [EmailAccount], skipped: [String: String] = [:]) {
        self.kind = kind
        var seen = Set<String>()
        rows = accounts.filter { seen.insert($0.id.lowercased()).inserted }
            .map { Row(id: $0.id, email: $0.email, skipped: skipped[$0.id.lowercased()]) }
    }

    var isRunning: Bool { phase == .running }
    var done: [Row] { rows.filter { $0.result == .ok } }
    var refused: [Row] { rows.filter { if case .refused? = $0.result { true } else { false } } }
    var unknown: [Row] { rows.filter { $0.result?.isUnknown == true } }
    var unsent: [Row] { rows.filter { $0.result == nil && $0.skipped == nil } }
    var skipped: [Row] { rows.filter { $0.skipped != nil } }
    /// Not done and safe to send again by choice: refused, or never sent.
    var retryable: [Row] { refused + unsent }
    /// Requests that got no answer and can still be asked again under the same key.
    var replayable: [MailboxBulkRequest] {
        requests.filter { request in
            let carried = rows.filter { $0.request == request.id }
            return request.replayable && !carried.isEmpty && carried.allSatisfy { $0.result?.isReplayable == true }
        }
    }
    /// Every mailbox not confirmed done, kept selected so it can be looked at or tried again.
    var remainingIDs: [String] { rows.filter { $0.result != .ok }.map(\.id) }

    /// Sends every row not skipped, after the member confirmed.
    func start(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        guard phase == .ready, task == nil else { return }
        let ids = rows.filter { $0.skipped == nil }.map(\.id)
        guard !ids.isEmpty else {
            notice = "Nothing was sent: every selected mailbox was left as it is."
            phase = .done
            return
        }
        scope = MailboxRunGuard(binding)
        launch(api, binding: binding, session: session, fresh: ids)
    }

    /// The member chose to send refused and unsent rows again, as new requests under new keys.
    func retry(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        let ids = retryable.map(\.id)
        guard phase == .done, !ids.isEmpty else { return }
        launch(api, binding: binding, session: session, fresh: ids)
    }

    /// The member chose to ask again for unanswered requests: the same bytes under the same key, within its lifetime.
    func resend(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        let ids = replayable.map(\.id)
        guard phase == .done, !ids.isEmpty else { return }
        launch(api, binding: binding, session: session, queue: ids)
    }

    /// After a fresh sign-in: the interrupted request and the ones after it, unchanged.
    func resume(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        let queue = pending
        guard !queue.isEmpty else { return }
        launch(api, binding: binding, session: session, queue: queue)
    }

    func stop() { stopping = true }

    func abandon() {
        stopping = true
        task?.cancel()
    }

    /// Settles unconfirmed rows from a fresh read, judging warmup by whoever warms the mailbox; unknown or settling Cloud stays unknown.
    func reconcile(with read: MailboxListRead) {
        let byID = Dictionary(read.accounts.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for index in rows.indices where rows[index].result?.isUnknown == true {
            guard let account = byID[rows[index].id.lowercased()] else { continue }
            let applied: Bool?
            switch kind {
            case .pause, .resume, .stop:
                switch read.owner(account.id) {
                case .notApplicable?, .local?: applied = kind.applied(account)
                case .cloud(let row)?: applied = kind.applied(cloud: CloudWarmupActivity(row))
                default: applied = nil
                }
            default:
                applied = kind.applied(account)
            }
            guard let applied else { continue }
            rows[index].result = applied ? .ok : .refused("Not applied when checked.")
        }
    }

    private func launch(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, fresh ids: [String]) {
        let built: [MailboxBulkRequest]
        do {
            built = try MailboxBulkWire.build(path: kind.path, ids: ids, extra: kind.extra, first: requests.count)
        } catch {
            notice = "The request couldn't be prepared, so nothing was sent. \(error.localizedDescription)"
            phase = .done
            return
        }
        requests += built
        let wanted = Set(ids.map { $0.lowercased() })
        for index in rows.indices where wanted.contains(rows[index].id.lowercased()) && rows[index].result != .ok {
            rows[index].result = nil
        }
        launch(api, binding: binding, session: session, queue: built.map(\.id))
    }

    private func launch(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, queue: [Int]) {
        guard task == nil, !queue.isEmpty else { return }
        let carried = Set(queue.flatMap { id in requests.first { $0.id == id }?.ids.map { $0.lowercased() } ?? [] })
        phase = .running
        stopping = false
        needsReauth = false
        notice = nil
        pending = []
        sent = 0
        total = carried.count
        task = Task { [weak self] in
            await self?.perform(api, binding: binding, session: session, queue: queue)
            guard let self else { return }
            self.task = nil
            self.phase = .done
        }
    }

    private func perform(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, queue: [Int]) async {
        let index = Dictionary(rows.indices.map { (rows[$0].id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for (position, requestID) in queue.enumerated() {
            guard let slot = requests.firstIndex(where: { $0.id == requestID }) else { continue }
            if stopping || Task.isCancelled { return }
            guard let scope, await scope.holds(session, api) else {
                stopping = true
                notice = "Your access, workspace, server or sign-in changed, so the rest weren't sent."
                return
            }
            if stopping || Task.isCancelled { return }
            // Confirmed rows never ride a request again; a request that would carry one is not sent.
            let request = requests[slot]
            if request.ids.contains(where: { id in index[id.lowercased()].map { rows[$0].result == .ok } ?? false }) {
                sent += request.ids.count
                continue
            }
            // A replay of an unanswered request, checked again right before it goes out, including after a fresh sign-in.
            let replay = requests[slot].awaitingAnswer
            if replay, !requests[slot].keyAlive {
                for id in request.ids {
                    if let row = index[id.lowercased()], rows[row].result?.isReplayable == true {
                        rows[row].result = .unsettled("No answer came back, and too much time has passed to ask again safely.")
                    }
                }
                sent += request.ids.count
                continue
            }
            let stamped = requests[slot].firstSent == nil
            if stamped { requests[slot].firstSent = .now }
            requests[slot].awaitingAnswer = false
            for id in request.ids { if let row = index[id.lowercased()] { rows[row].request = requestID } }
            let answer = await MailboxBulkWire.send(api, binding: binding, request)
            switch answer {
            case .reauth:
                // Refused before the key was read: a replay stays a replay, and nothing after Stop is offered again.
                requests[slot].awaitingAnswer = replay
                if stamped { requests[slot].firstSent = nil }
                if stopping { return }
                pending = Array(queue[position...])
                needsReauth = true
                return
            case .rows(let results):
                for id in request.ids {
                    if let row = index[id.lowercased()], let result = results[id.lowercased()] { rows[row].result = result }
                }
            case let .whole(result, fenced):
                // A refusal of a replay says nothing about the earlier attempt, which may have applied.
                var settled = result
                if replay, case let .refused(why) = result {
                    settled = .unknown("Asking again was refused, and the earlier attempt may have applied. \(why)")
                }
                if case .unknown = settled {
                    // Expired keys are never replayed; the member checks those first.
                    requests[slot].awaitingAnswer = true
                }
                for id in request.ids {
                    if let row = index[id.lowercased()] {
                        rows[row].result = settled.isReplayable && !requests[slot].keyAlive
                            ? .unsettled("No answer came back, and too much time has passed to ask again safely.") : settled
                    }
                }
                // A scope fence refuses everything after it; the rest stay unsent.
                if fenced { stopping = true }
            }
            sent += request.ids.count
        }
    }
}

// MARK: - Report

/// Progress, per-mailbox outcomes and the deliberate next steps of a bulk run, as Form sections.
struct MailboxBulkReport: View {
    let run: MailboxBulkActionRun
    let binding: MailboxRunBinding?
    let canManage: Bool
    /// Re-reads the list and answers the rows now loaded, for checking unconfirmed ones.
    let refresh: @MainActor () async -> MailboxListRead

    @Environment(AppEnvironment.self) private var env
    @State private var checking = false

    var body: some View {
        Section {
            if run.isRunning {
                ProgressView(value: Double(run.sent), total: Double(max(run.total, 1))) {
                    Text(run.stopping ? "Stopping after this batch…" : "\(run.kind.progress)…")
                } currentValueLabel: {
                    Text("\(run.sent) / \(run.total)").monospacedDigit()
                }
                .tint(WTheme.accent)
            } else {
                LabeledContent(run.kind.done, value: "\(run.done.count) of \(run.rows.count)")
                if !run.refused.isEmpty { LabeledContent("Refused", value: "\(run.refused.count)") }
                if !run.unknown.isEmpty { LabeledContent("Unconfirmed", value: "\(run.unknown.count)") }
                if !run.unsent.isEmpty { LabeledContent("Not sent", value: "\(run.unsent.count)") }
                if !run.skipped.isEmpty { LabeledContent("Left as they are", value: "\(run.skipped.count)") }
            }
        } footer: {
            if !run.isRunning {
                Text("Nothing was undone. Mailboxes not confirmed stay selected when you close this.")
            }
        }
        if !run.isRunning {
            if let notice = run.notice { Section { Text(notice).foregroundStyle(WTheme.negative) } }
            let open = run.rows.filter { $0.result != .ok }
            if !open.isEmpty {
                Section("Not confirmed") {
                    ForEach(open) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.email).font(.body).lineLimit(1).truncationMode(.middle)
                            Text(row.summary).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if !run.unknown.isEmpty {
                Section {
                    Button {
                        Task {
                            checking = true
                            run.reconcile(with: await refresh())
                            checking = false
                        }
                    } label: {
                        Label(checking ? "Checking…" : "Check \(Self.count(run.unknown.count)) again", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .disabled(checking)
                } footer: {
                    Text(!run.kind.rowShowsOutcome
                         ? "These may have changed. Re-reading refreshes the list; open each one to confirm its settings before setting them again."
                         : "These may have changed. They're never sent again on their own; checking reads where each one is now. One Warmbly Cloud warms is checked against Cloud's report and stays unconfirmed while that report isn't available.")
                }
            }
            if let binding, canManage {
                if !run.replayable.isEmpty {
                    let count = run.rows.filter { row in run.replayable.contains { $0.id == row.request } && row.result?.isReplayable == true }.count
                    Section {
                        Button {
                            run.resend(env.api, binding: binding, session: env.session)
                        } label: {
                            Label("Ask again for \(Self.count(count))", systemImage: "paperplane")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    } footer: {
                        Text("Repeats the same request under the same key, so a change that already applied isn't applied twice.")
                    }
                }
                if !run.retryable.isEmpty {
                    Section {
                        Button {
                            run.retry(env.api, binding: binding, session: env.session)
                        } label: {
                            Label("Try \(Self.count(run.retryable.count)) again", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    } footer: {
                        Text("Only refused and unsent mailboxes go again. Confirmed and unconfirmed ones aren't sent.")
                    }
                }
            }
        }
    }

    static func count(_ n: Int) -> String { "\(n) mailbox\(n == 1 ? "" : "es")" }
}

/// Runs one bulk lifecycle or status change once on open (destructive ones already confirmed) and shows each outcome.
struct MailboxBulkActionSheet: View {
    let kind: MailboxBulkKind
    let accounts: [EmailAccount]
    /// Called on close with the ids not confirmed, so the selection keeps them.
    let finished: @MainActor ([String]) async -> Void
    let refresh: @MainActor () async -> MailboxListRead

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var run: MailboxBulkActionRun?
    @State private var binding: MailboxRunBinding?

    var body: some View {
        NavigationStack {
            Form {
                if let run {
                    MailboxBulkReport(run: run, binding: binding, canManage: env.session.canAct(.manageEmails), refresh: refresh)
                } else {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Preparing…").foregroundStyle(WTheme.inkSecondary)
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if run?.isRunning == true {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Stop") { run?.stop() }.disabled(run?.stopping == true)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } }
                }
            }
        }
        .interactiveDismissDisabled(run?.isRunning != false)
        .task {
            guard run == nil, let owner = env.session.workspaceOwner else { return }
            let bound = MailboxRunBinding(owner: owner, identity: await env.api.identity)
            guard owner == env.session.workspaceOwner else { dismiss(); return }
            let made = MailboxBulkActionRun(kind: kind, accounts: accounts)
            binding = bound
            run = made
            made.start(env.api, binding: bound, session: env.session)
        }
        .onDisappear { run?.abandon() }
        .onChange(of: env.session.workspaceOwner) { _, now in
            if now != binding?.owner { run?.abandon(); dismiss() }
        }
        .sheet(isPresented: Binding(get: { run?.needsReauth == true }, set: { run?.needsReauth = $0 })) {
            ReauthSheet(reason: "\(kind.title) needs a recent sign-in.", actionTitle: "Confirm and continue") {
                if let binding { run?.resume(env.api, binding: binding, session: env.session) }
            }
        }
    }

    private func close() {
        let remaining = run?.remainingIDs ?? accounts.map(\.id)
        let ran = run != nil
        dismiss()
        guard ran else { return }
        Task { await finished(remaining) }
    }
}
