import Foundation
import PhotosUI
import SwiftUI
import UIKit

// MARK: - Shared outcome

/// What one request said about one mailbox.
enum MailboxStepResult: Equatable, Sendable {
    case ok
    /// The server answered and refused; nothing changed for this mailbox.
    case refused(String)
    /// Sent, but no clear answer came back: it may or may not have applied.
    case unknown(String)
    /// The server lost this key's outcome: the same request under the same key can't settle it.
    case unsettled(String)

    var isOK: Bool { self == .ok }
    var isUnknown: Bool {
        switch self {
        case .unknown, .unsettled: true
        case .ok, .refused: false
        }
    }

    /// Sending the same request under the same key again can only replay or finish it.
    var isReplayable: Bool { if case .unknown = self { true } else { false } }

    var message: String {
        switch self {
        case .ok: ""
        case let .refused(text), let .unknown(text), let .unsettled(text): text
        }
    }

    /// Sorts a thrown error into refused or unknown. A fresh sign-in request is not an outcome and returns nil.
    static func from(_ error: Error) -> MailboxStepResult? {
        if let api = error as? APIError {
            if api.code == "reauth_required" { return nil }
            switch api {
            // The server records a request the client hung up on as uncertain; its key only ever answers that.
            case .server(409, _) where api.code == "idempotency_outcome_unknown", .server(499, _):
                return .unsettled("Warmbly couldn't tell whether it applied. Check the mailbox before setting it again.")
            // The bare `conflict` 409 is the key's own (still processing, or reused); a refusal names its reason.
            case .server(409, _) where api.code == nil || api.code == "conflict":
                return .unknown("The server was still working on it.")
            case let .server(status, _) where status == 408 || status >= 500:
                return .unknown("The server didn't confirm it (\(status)).")
            case .server, .unauthorized, .rateLimited, .notConfigured:
                return .refused(api.errorDescription ?? "Refused.")
            case .network, .decoding:
                return .unknown("The answer didn't arrive. It may have applied.")
            }
        }
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return .unknown("Stopped while it was being sent.")
        }
        if error is RequestScopeError {
            return .unknown("The workspace changed while it was being sent.")
        }
        return .unknown(error.localizedDescription)
    }
}

/// Binds every request of a run to the member, workspace and sign-in it was confirmed under.
struct MailboxRunBinding: Sendable {
    let owner: WorkspaceOwner
    let identity: Int

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$owner.withValue(owner) { try await operation() }
        }
    }
}

private func mailboxes(_ n: Int) -> String { "\(n) mailbox\(n == 1 ? "" : "es")" }

// MARK: - Start warmup

/// The settings the start sheet can apply first, as one `PATCH /emails/:id` body (`POST /emails/bulk/update`).
struct MailboxWarmupStartSettings: Equatable {
    enum Volume: String { case auto, manual }
    enum Placement: String, CaseIterable { case folder, inbox, archive }

    var volume = Volume.auto
    var base = 10
    var increase = 1
    var ceiling = 40
    var replyRate = 30
    var start = 8 * 60
    var end = 20 * 60
    /// 0 follows the sending plan; otherwise a Monday-first bitmask (bit 0 = Monday).
    var days = 0
    var placement = Placement.folder
    var folder = ""

    static let folderMax = 64
    /// Off and the 50% floor are the two reply rates that do not apply as typed.
    static let replyShortcuts = [PreciseIntegerShortcut(label: "Off", value: 0), PreciseIntegerShortcut(label: "Reply floor", value: 50)]

    /// The rate as saved and what the warmup actually aims at.
    static func replyLabel(_ rate: Int) -> String {
        if rate == 0 { return "0% (replies off)" }
        if rate < 50 { return "\(rate)% (aims at 50%)" }
        return "\(rate)%"
    }
    static let folderForbidden = CharacterSet(charactersIn: "/\\.%*\"")

    var problem: String? {
        if volume == .manual, base > ceiling { return "The starting volume can't be above the maximum." }
        if end <= start { return "Warmup hours have to end after they start, on the same day." }
        let name = folder.trimmingCharacters(in: .whitespaces)
        if placement == .folder, name.count > Self.folderMax { return "The folder name can be at most \(Self.folderMax) characters." }
        if placement == .folder, name.rangeOfCharacter(from: Self.folderForbidden) != nil || name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
            return "The folder name can't contain / \\ . % * or quotes."
        }
        return nil
    }

    /// States, not deltas, so applying it twice converges. The filter tag is never sent.
    var changes: WorkspaceDocument {
        var doc: WorkspaceDocument = [
            "warmup_volume_mode": .string(volume.rawValue),
            "warmup_reply_rate": .integer(replyRate),
            "warmup_start_time": .string(MailboxClock.text(start)),
            "warmup_end_time": .string(MailboxClock.text(end)),
            "warmup_days": .integer(days),
            "warmup_placement": .string(placement.rawValue),
        ]
        if volume == .manual {
            doc["warmup_base"] = .integer(base)
            doc["warmup_increase"] = .integer(increase)
            doc["warmup_max"] = .integer(ceiling)
        }
        if placement == .folder { doc["warmup_folder"] = .string(folder.trimmingCharacters(in: .whitespaces)) }
        return doc
    }
}

/// Applies reviewed settings, then starts only mailboxes whose settings were accepted; per-mailbox outcomes keep retries from repeating.
@MainActor @Observable
final class MailboxWarmupStartRun {
    enum Phase { case form, running, done }

    struct Row: Identifiable {
        let id: String
        let email: String
        /// Nil when the run keeps each mailbox's own settings, or they were not sent yet.
        var settings: MailboxStepResult?
        var start: MailboxStepResult?
        /// Left out before sending, with why (Warmbly Cloud rules); never sent by this run.
        var skipped: String?

        var started: Bool { start == .ok }
        var startUnknown: Bool { start?.isUnknown == true }
        var settingsUnknown: Bool { settings?.isUnknown == true }
        var refused: Bool {
            if case .refused? = settings { return true }
            if case .refused? = start { return true }
            return false
        }
        var unsent: Bool { start == nil && settings == nil && skipped == nil }
        var appliedNotStarted: Bool { settings == .ok && !started }

        var summary: String {
            if let skipped { return "Not started. \(skipped)" }
            if case let .refused(why)? = settings { return "Settings refused, not started. \(why)" }
            if let settings, settings.isUnknown { return "Settings unconfirmed, not started. Check its settings before starting it. \(settings.message)" }
            switch start {
            case .ok?: return "Started"
            case let .refused(why)?: return (settings == .ok ? "Settings applied, not started. " : "Not started. ") + why
            case let .unknown(why)?, let .unsettled(why)?: return (settings == .ok ? "Settings applied, start unconfirmed. " : "Start unconfirmed. ") + why
            case nil: return settings == .ok ? "Settings applied, not started: the run stopped first." : "Not sent."
            }
        }
    }

    private enum Stage { case settings, start }

    private(set) var phase = Phase.form
    private(set) var rows: [Row] = []
    private(set) var stepTitle = ""
    private(set) var sent = 0
    private(set) var total = 0
    private(set) var stopping = false
    private(set) var notice: String?
    var needsReauth = false
    /// Whether the confirmed run applies settings first; fixed for every retry of it.
    private(set) var appliesSettings = false
    @ObservationIgnored private var changes: WorkspaceDocument = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var scope: MailboxRunGuard?
    @ObservationIgnored private var requestCount = 0
    /// What a fresh sign-in resumes: the run's ids and the requests still to send, the first with its original bytes and key.
    @ObservationIgnored private var resumeIDs: [String] = []
    @ObservationIgnored private var pendingSettings: [MailboxBulkRequest]?
    @ObservationIgnored private var pendingStart: [MailboxBulkRequest]?

    var started: [Row] { rows.filter(\.started) }
    var startUnknown: [Row] { rows.filter(\.startUnknown) }
    var settingsUnknown: [Row] { rows.filter { $0.settingsUnknown && $0.start == nil } }
    var skipped: [Row] { rows.filter { $0.skipped != nil } }
    /// Not started and safe to try again by choice: refused or unsent. Anything unconfirmed is checked first.
    var retryable: [Row] { rows.filter { !$0.started && !$0.startUnknown && !$0.settingsUnknown && $0.skipped == nil } }
    var isRunning: Bool { phase == .running }

    func prepare(_ accounts: [EmailAccount]) {
        guard phase == .form else { return }
        var seen = Set<String>()
        rows = accounts.filter { seen.insert($0.id.lowercased()).inserted }.map { Row(id: $0.id, email: $0.email) }
    }

    /// `skipped` (lowercased id to why) is left out of this run and every retry of it.
    func confirm(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, applySettings: Bool,
                 changes: WorkspaceDocument, skipped: [String: String] = [:]) {
        guard phase == .form else { return }
        appliesSettings = applySettings
        self.changes = changes
        scope = MailboxRunGuard(binding)
        for index in rows.indices { rows[index].skipped = skipped[rows[index].id.lowercased()] }
        let ids = rows.filter { $0.skipped == nil }.map(\.id)
        guard !ids.isEmpty else {
            notice = "Nothing was sent: every selected mailbox was left as it is."
            phase = .done
            return
        }
        launch(api, binding: binding, session: session, ids: ids, settings: nil, start: nil)
    }

    /// The member chose to try the refused and unsent rows again; confirmed steps and unconfirmed ones are left alone.
    func retry(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        let ids = retryable.map(\.id)
        guard phase == .done, !ids.isEmpty else { return }
        launch(api, binding: binding, session: session, ids: ids, settings: nil, start: nil)
    }

    /// After a fresh sign-in: only what was not answered in the interrupted attempt goes out, unchanged.
    func resume(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore) {
        guard !resumeIDs.isEmpty, pendingSettings != nil || pendingStart != nil else { return }
        launch(api, binding: binding, session: session, ids: resumeIDs, settings: pendingSettings, start: pendingStart)
    }

    func stop() {
        stopping = true
    }

    func abandon() {
        stopping = true
        task?.cancel()
    }

    /// Re-reads unconfirmed starts by whoever warms each: warming counts as started, clear not-warming is retryable, else unchanged.
    func reconcile(with read: MailboxListRead) {
        let byID = Dictionary(read.accounts.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for index in rows.indices where rows[index].startUnknown {
            guard let account = byID[rows[index].id.lowercased()] else { continue }
            switch read.owner(account.id) {
            case .notApplicable?, .local?:
                rows[index].start = account.isWarmingActive ? .ok : .refused("Not warming when checked.")
            case .cloud(let row)?:
                switch CloudWarmupActivity(row) {
                case .active: rows[index].start = .ok
                case .paused: rows[index].start = .refused("Not warming in Warmbly Cloud when checked.")
                default: continue
                }
            default:
                continue
            }
        }
    }

    private func launch(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, ids: [String],
                        settings: [MailboxBulkRequest]?, start: [MailboxBulkRequest]?) {
        guard task == nil else { return }
        let wanted = Set(ids.map { $0.lowercased() })
        // A resumed request keeps its rows' state; a fresh one clears only what isn't confirmed.
        if settings == nil && start == nil {
            for index in rows.indices where wanted.contains(rows[index].id.lowercased()) {
                if rows[index].settings != .ok { rows[index].settings = nil }
                rows[index].start = nil
            }
        }
        phase = .running
        stopping = false
        needsReauth = false
        notice = nil
        resumeIDs = ids
        pendingSettings = nil
        pendingStart = nil
        task = Task { [weak self] in
            await self?.perform(api, binding: binding, session: session, ids: ids, settings: settings, start: start)
            guard let self else { return }
            self.task = nil
            self.phase = .done
        }
    }

    private func row(_ id: String) -> Row? { rows.first { $0.id.lowercased() == id.lowercased() } }

    private func build(_ path: String, _ ids: [String], _ extra: WorkspaceDocument) -> [MailboxBulkRequest]? {
        do {
            let built = try MailboxBulkWire.build(path: path, ids: ids, extra: extra, first: requestCount)
            requestCount += built.count
            return built
        } catch {
            notice = "The request couldn't be prepared, so nothing more was sent. \(error.localizedDescription)"
            return nil
        }
    }

    private func perform(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore, ids: [String],
                         settings: [MailboxBulkRequest]?, start: [MailboxBulkRequest]?) async {
        if appliesSettings, start == nil {
            // Settings a mailbox already confirmed are not sent again.
            let need = ids.filter { row($0)?.settings != .ok }
            let queue = settings ?? (need.isEmpty ? [] : build("update", need, ["changes": .object(changes)]) ?? [])
            if !queue.isEmpty {
                stepTitle = "Applying settings"
                guard await send(api, binding: binding, session: session, queue: queue, stage: .settings) else { return }
            }
        }
        guard !stopping, !Task.isCancelled else { return }
        let ready = ids.filter { id in
            guard let r = row(id) else { return false }
            return (!appliesSettings || r.settings == .ok) && r.start == nil
        }
        let queue = start ?? (ready.isEmpty ? [] : build("warmup", ready, ["action": .string("start")]) ?? [])
        guard !queue.isEmpty else { return }
        stepTitle = "Starting warmup"
        _ = await send(api, binding: binding, session: session, queue: queue, stage: .start)
    }

    /// Sends the queue one request at a time. False when the run stopped for a fresh sign-in or a changed scope.
    private func send(_ api: APIClient, binding: MailboxRunBinding, session: SessionStore,
                      queue: [MailboxBulkRequest], stage: Stage) async -> Bool {
        let index = Dictionary(rows.indices.map { (rows[$0].id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        sent = 0
        total = queue.reduce(0) { $0 + $1.ids.count }
        for (position, request) in queue.enumerated() {
            if stopping || Task.isCancelled { return true }
            guard let scope, await scope.holds(session, api) else {
                stopping = true
                notice = "Your access, workspace, server or sign-in changed, so the rest weren't sent."
                return false
            }
            if stopping || Task.isCancelled { return true }
            let answer = await MailboxBulkWire.send(api, binding: binding, request)
            switch answer {
            case .reauth:
                // Stop was pressed: nothing after it is offered again through the sign-in prompt.
                if stopping { return false }
                // The refusal released the key, so the same bytes and key go out after the sign-in.
                pendingSettings = stage == .settings ? Array(queue[position...]) : []
                pendingStart = stage == .start ? Array(queue[position...]) : nil
                needsReauth = true
                return false
            case .rows(let results):
                for id in request.ids {
                    guard let r = index[id.lowercased()], let result = results[id.lowercased()] else { continue }
                    if stage == .settings { rows[r].settings = result } else { rows[r].start = result }
                }
            case let .whole(result, fenced):
                for id in request.ids {
                    guard let r = index[id.lowercased()] else { continue }
                    if stage == .settings { rows[r].settings = result } else { rows[r].start = result }
                }
                // The fence refuses everything after a switch; what follows stays unsent rather than unconfirmed.
                if fenced { stopping = true }
            }
            sent += request.ids.count
        }
        return true
    }
}

/// Bulk warmup start with optional reviewed settings first, like the web dialog; nothing sends until confirmed.
struct MailboxWarmupStartSheet: View {
    let accounts: [EmailAccount]
    /// Called on close with the ids that did not start, so the selection keeps them for another try.
    let finished: @MainActor ([String]) async -> Void
    /// Re-reads the list and answers the rows now loaded, for checking unconfirmed starts.
    let refresh: @MainActor () async -> MailboxListRead

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var run = MailboxWarmupStartRun()
    @State private var customize = false
    @State private var settings = MailboxWarmupStartSettings()
    @State private var customDays = false
    /// The member picked the days themselves, so a later Cloud read never replaces them.
    @State private var daysTouched = false
    @State private var confirming = false
    @State private var confirmDiscard = false
    @State private var binding: MailboxRunBinding?
    @State private var checking = false
    /// Which selected mailboxes Warmbly Cloud warms, from the latest read.
    @State private var cloud: MailboxBulkCloud?
    @State private var cloudReading = false
    @State private var cloudGeneration = 0
    @State private var selfHosted: Bool??
    /// What the confirmation described; a change since then asks again.
    @State private var review: Review?
    @State private var issue: String?

    private struct Review: Equatable {
        var customize: Bool
        var changes: WorkspaceDocument
        var skipped: [String: String]
    }

    private static let dayNames = MailboxWeekdays.names
    private var count: Int { accounts.count }
    private var ids: [String] { accounts.map(\.id) }
    private var canManage: Bool { env.session.canAct(.manageEmails) }

    /// Follow sending plan applies only where this server warms the mailbox; Warmbly Cloud warms its own every day.
    private enum Follow: Equatable { case allowed, checking, cloud(Int), unknown(Int) }
    private var follow: Follow {
        if selfHosted == .some(false) { return .allowed }
        guard let cloud else { return .checking }
        let enrolled = cloud.enrolled(ids).count
        if enrolled > 0 { return .cloud(enrolled) }
        let unknown = cloud.unknown(ids).count
        return unknown > 0 ? .unknown(unknown) : .allowed
    }

    private var problem: String? {
        if !canManage { return "Your role can't change mailboxes in this workspace." }
        if accounts.isEmpty { return "No mailboxes are selected." }
        guard customize else { return nil }
        if let problem = settings.problem { return problem }
        if settings.days == 0 {
            switch follow {
            case .allowed: break
            case .checking: return "Checking whether Warmbly Cloud warms any of these before following the sending plan."
            case .cloud(let n): return "\(mailboxes(n)) warmed by Warmbly Cloud need explicit days. Choose the days to warm."
            case .unknown(let n): return "Warmbly couldn't confirm whether Warmbly Cloud warms \(mailboxes(n)), so choose explicit days or check again."
            }
        }
        if MailboxCloudZero.needsCheck(settings.changes), cloud == nil, selfHosted != .some(false) {
            return "Checking whether Warmbly Cloud warms any of these before setting a value to 0."
        }
        return nil
    }
    private var dirty: Bool { run.phase == .form && customize && settings != MailboxWarmupStartSettings() }

    /// Mailboxes left out up front: a 0 Warmbly Cloud can't take, or handling that couldn't be confirmed.
    private var skipped: [String: String] {
        guard customize else { return [:] }
        let doc = settings.changes
        // A hosted server warms everything itself; an unread link blocks Start through `problem` instead.
        guard MailboxCloudZero.needsCheck(doc), selfHosted != .some(false), let cloud else { return [:] }
        var out: [String: String] = [:]
        for account in accounts {
            if let why = MailboxCloudZero.refusal(doc, account: account, cloud: cloud) { out[account.id.lowercased()] = why }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            Group {
                if run.phase == .form { form } else { report }
            }
            .navigationTitle("Start warmup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .interactiveDismissDisabled(dirty || run.isRunning)
        .onAppear {
            run.prepare(accounts)
        }
        .task {
            if binding == nil, let owner = env.session.workspaceOwner {
                binding = MailboxRunBinding(owner: owner, identity: await env.api.identity)
            }
            await readCloud()
        }
        .onDisappear { run.abandon() }
        .onChange(of: env.session.workspaceOwner) { _, now in
            // Nothing chosen for one workspace is sent in another.
            if now != binding?.owner { run.abandon(); dismiss() }
        }
        .onChange(of: follow) { _, now in
            // Only an untouched default moves to explicit days; a deliberate choice stays and is explained instead.
            if now != .allowed, now != .checking, settings.days == 0, !daysTouched { settings.days = MailboxWeekdays.every }
        }
        .onChange(of: settings) { _, _ in review = nil }
        .onChange(of: customize) { _, _ in review = nil }
        .confirmationDialog("Start warmup on \(mailboxes(count - (review?.skipped.count ?? 0)))?",
                            isPresented: $confirming, titleVisibility: .visible, presenting: review) { reviewed in
            if reviewed.skipped.count < count {
                Button("Start warmup") { begin(reviewed) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { reviewed in
            Text(confirmText(reviewed) + " " + MailboxWarmupCopy.startConsent(fromOff: accounts.contains(where: \.isWarmupOff)))
        }
        .confirmationDialog("Discard these settings?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { close() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(isPresented: $run.needsReauth) {
            ReauthSheet(reason: "Starting warmup needs a recent sign-in.", actionTitle: "Confirm and continue") {
                if let binding { run.resume(env.api, binding: binding, session: env.session) }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch run.phase {
        case .form:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if dirty { confirmDiscard = true } else { close() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Start") {
                    issue = nil
                    review = Review(customize: customize, changes: customize ? settings.changes : [:], skipped: skipped)
                    confirming = true
                }
                .disabled(problem != nil || binding == nil || checking)
            }
        case .running:
            ToolbarItem(placement: .cancellationAction) {
                Button("Stop") { run.stop() }.disabled(run.stopping)
            }
        case .done:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { close() }
            }
        }
    }

    // MARK: Form

    private var form: some View {
        Form {
            Section {
                Toggle("Use the same settings for every mailbox", isOn: $customize.animation()).tint(WTheme.accent)
                    .frame(minHeight: 44)
            } footer: {
                Text(customize
                     ? "The settings below replace each selected mailbox's own warmup settings before it starts."
                     : "Each mailbox starts with the warmup settings it already has.")
            }
            if customize {
                volumeSection
                scheduleSection
                filingSection
                cloudSection
            }
            Section {
                Text("Starting authorizes disclosed automated sending; Off mailboxes also enable receiving tests. This is not organic engagement or a proven reputation benefit.")
                Text("A mailbox the plan, its partner or its state doesn't let warm is listed after the run and not started. Pause, Resume and Stop stay in the selection menu.")
                if let problem { Text(problem).foregroundStyle(WTheme.negative) }
                if let issue { Text(issue).foregroundStyle(WTheme.negative) }
            }
            .font(.footnote)
            .foregroundStyle(WTheme.inkSecondary)
        }
    }

    private var volumeSection: some View {
        Section {
            Picker("Volume", selection: $settings.volume.animation()) {
                Text("Automatic").tag(MailboxWarmupStartSettings.Volume.auto)
                Text("Manual").tag(MailboxWarmupStartSettings.Volume.manual)
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            if settings.volume == .manual {
                PreciseIntegerField(title: "Start at", state: .whole(settings.base), range: 1...100, unit: "a day", steps: [1, 5]) {
                    if let n = $0 { settings.base = n }
                }
                PreciseIntegerField(title: "Add each day", state: .whole(settings.increase), range: 0...100, unit: "a day", steps: [1, 5]) {
                    if let n = $0 { settings.increase = n }
                }
                PreciseIntegerField(title: "Up to", state: .whole(settings.ceiling), range: 1...100, unit: "a day", steps: [1, 5, 10]) {
                    if let n = $0 { settings.ceiling = n }
                }
            }
            PreciseIntegerField(title: "Replies", state: .whole(settings.replyRate), range: 0...100, unit: "%",
                                format: MailboxWarmupStartSettings.replyLabel, steps: [1, 5, 10],
                                shortcuts: MailboxWarmupStartSettings.replyShortcuts,
                                note: "Share of warmup sends that get a reply. Anything from 1 to 49% aims at 50%; 0% turns replies off.") {
                if let n = $0 { settings.replyRate = n }
            }
        } header: {
            Text("Volume")
        } footer: {
            Text(settings.volume == .auto
                 ? "Recommended. Warmbly sets the ramp and makes room for live campaigns. Anything below 50% replies aims at 50%; 0% turns replies off."
                 : "Your start, daily increase and maximum apply exactly. Anything below 50% replies aims at 50%; 0% turns replies off.")
        }
    }

    private var scheduleSection: some View {
        Section {
            DatePicker("From", selection: clock(\.start), displayedComponents: .hourAndMinute)
            DatePicker("Until", selection: clock(\.end), displayedComponents: .hourAndMinute)
            Picker("Days", selection: dayChoice) {
                // Offered only where every selected mailbox is warmed here, or while it is the current choice.
                if follow == .allowed || settings.days == 0 { Text("Follow sending plan").tag(0) }
                Text("Every day").tag(MailboxWeekdays.every)
                Text("Weekdays").tag(31)
                Text("Choose days").tag(-1)
            }
            .frame(minHeight: 44)
            if customDays {
                HStack(spacing: 6) {
                    ForEach(0 ..< 7, id: \.self) { bit in
                        let on = settings.days & (1 << bit) != 0
                        Button {
                            let next = settings.days ^ (1 << bit)
                            if next != 0 {
                                settings.days = next
                                daysTouched = true
                            }
                        } label: {
                            Text(Self.dayNames[bit])
                                .font(WFont.meta(10.5, weight: .medium))
                                .foregroundStyle(on ? WTheme.inkInverse : WTheme.inkSecondary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(on ? WTheme.ink : WTheme.raised, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Self.dayNames[bit])
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
        } header: {
            Text("Schedule")
        } footer: {
            Text(daysFooter)
        }
    }

    /// The days every selected mailbox will actually warm on.
    private var daysFooter: String {
        let hours = "\(MailboxClock.text(settings.start)) to \(MailboxClock.text(settings.end)), in each mailbox's timezone."
        if settings.days == 0 {
            return "\(hours) Each mailbox follows its sending-plan days, or every day where it has a fixed schedule."
        }
        let cloudNote: String
        switch follow {
        case .cloud(let n): cloudNote = " Includes \(mailboxes(n)) warmed by Warmbly Cloud, which keep these days there."
        case .unknown: cloudNote = " Explicit days apply the same whether or not Warmbly Cloud warms a mailbox."
        default: cloudNote = ""
        }
        return "\(hours) Every selected mailbox warms on \(MailboxWeekdays.text(settings.days)), including weekends where chosen. Campaign working days stay separate.\(cloudNote)"
    }

    private var filingSection: some View {
        Section {
            Picker("Warmup mail", selection: $settings.placement.animation()) {
                Text("Its own folder").tag(MailboxWarmupStartSettings.Placement.folder)
                Text("Leave it in the inbox").tag(MailboxWarmupStartSettings.Placement.inbox)
                Text("Archive it").tag(MailboxWarmupStartSettings.Placement.archive)
            }
            .frame(minHeight: 44)
            if settings.placement == .folder {
                TextField("Folder name (Warmbly)", text: $settings.folder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
            }
        } header: {
            Text("In the mailbox")
        } footer: {
            switch settings.placement {
            case .folder: Text("Everything warmup lands in one folder you can open, search and ignore. Empty uses the default folder.")
            case .inbox: Text("Warmup mail stays where the provider put it. Mail that landed in spam is still rescued.")
            case .archive: Text("Out of the inbox with no folder of its own. Findable by search only.")
            }
        }
    }

    /// What Warmbly Cloud handling means for these settings, and a way to read it again.
    @ViewBuilder
    private var cloudSection: some View {
        if selfHosted != .some(false) {
            let left = skipped.count
            let unknown = cloud.map { $0.unknown(ids).count } ?? 0
            if cloudReading || cloud == nil || left > 0 || unknown > 0 || follow != .allowed {
                Section {
                    if cloudReading || cloud == nil {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Checking Warmbly Cloud handling…").foregroundStyle(WTheme.inkSecondary)
                        }
                        .frame(minHeight: 44)
                    } else {
                        if case .cloud(let n) = follow { Text("\(mailboxes(n)) warmed by Warmbly Cloud.") }
                        if left > 0 { Text("\(mailboxes(left)) will be left as they are and not started: Warmbly Cloud can't take 0 there, or its handling couldn't be confirmed.") }
                        if unknown > 0 { Text("\(mailboxes(unknown)) couldn't be checked.\(cloud?.reason.map { " \($0)" } ?? "")") }
                        Button {
                            Task { await readCloud() }
                        } label: {
                            Label("Check again", systemImage: "arrow.clockwise").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    }
                } header: {
                    Text("Warmbly Cloud")
                } footer: {
                    Text("Warmbly Cloud keeps the volume, replies, hours and days of a mailbox it warms. It can't take 0 for a value that isn't 0 already.")
                }
            }
        }
    }

    private var dayChoice: Binding<Int> {
        Binding(
            get: { customDays ? -1 : settings.days },
            set: { value in
                daysTouched = true
                withAnimation {
                    if value == -1 {
                        customDays = true
                        if settings.days == 0 { settings.days = 31 }
                    } else {
                        customDays = false
                        settings.days = value
                    }
                }
            }
        )
    }

    private func clock(_ key: WritableKeyPath<MailboxWarmupStartSettings, Int>) -> Binding<Date> {
        Binding(get: { MailboxClock.date(settings[keyPath: key]) }, set: { settings[keyPath: key] = MailboxClock.minutes($0) })
    }

    // MARK: Report

    private var report: some View {
        Form {
            Section {
                if run.isRunning {
                    ProgressView(value: Double(run.sent), total: Double(max(run.total, 1))) {
                        Text(run.stopping ? "Stopping after this batch…" : "\(run.stepTitle)…")
                    } currentValueLabel: {
                        Text("\(run.sent) / \(run.total)").monospacedDigit()
                    }
                    .tint(WTheme.accent)
                } else {
                    LabeledContent("Started", value: "\(run.started.count) of \(run.rows.count)")
                    let applied = run.rows.filter(\.appliedNotStarted).count
                    if applied > 0 { LabeledContent("Settings applied, not started", value: "\(applied)") }
                    if !run.startUnknown.isEmpty { LabeledContent("Start unconfirmed", value: "\(run.startUnknown.count)") }
                    if !run.settingsUnknown.isEmpty { LabeledContent("Settings unconfirmed", value: "\(run.settingsUnknown.count)") }
                    if !run.skipped.isEmpty { LabeledContent("Left as they are", value: "\(run.skipped.count)") }
                }
            } footer: {
                if !run.isRunning {
                    Text("Nothing was undone: settings a mailbox accepted stay applied even where it didn't start. Mailboxes not started stay selected when you close this.")
                }
            }
            if !run.isRunning {
                if let notice = run.notice { Section { Text(notice).foregroundStyle(WTheme.negative) } }
                let open = run.rows.filter { !$0.started }
                if !open.isEmpty {
                    Section("Not started") {
                        ForEach(open) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.email).font(.body).lineLimit(1).truncationMode(.middle)
                                Text(row.summary).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if !run.startUnknown.isEmpty {
                    Section {
                        Button {
                            Task {
                                checking = true
                                run.reconcile(with: await refresh())
                                checking = false
                            }
                        } label: {
                            Label(checking ? "Checking…" : "Check \(mailboxes(run.startUnknown.count)) again", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .disabled(checking)
                    } footer: {
                        Text("These may have started. They're never sent again on their own; checking reads where each one is now.")
                    }
                }
                if !run.retryable.isEmpty, let binding, canManage {
                    Section {
                        Button {
                            run.retry(env.api, binding: binding, session: env.session)
                        } label: {
                            Label("Try \(mailboxes(run.retryable.count)) again", systemImage: "flame")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    } footer: {
                        Text(run.appliesSettings
                             ? "Applies the same settings where they aren't confirmed yet, then starts only those that accept them."
                             : "Starts them again with their own settings.")
                    }
                }
            }
        }
    }

    // MARK: Actions

    /// Reads which selected mailboxes Warmbly Cloud warms; an older read landing late changes nothing.
    private func readCloud() async {
        guard let binding else { return }
        cloudGeneration += 1
        let mine = cloudGeneration
        cloudReading = true
        defer { if mine == cloudGeneration { cloudReading = false } }
        if selfHosted == nil { selfHosted = .some(await StoreServer.selfHosted(env.api)) }
        if selfHosted == .some(false) { return }
        let read = await MailboxBulkCloud.read(env.api, binding: binding, ids: ids, selfHosted: selfHosted ?? nil)
        guard mine == cloudGeneration, binding.owner == env.session.workspaceOwner else { return }
        cloud = read
    }

    /// The exact settings and days the confirmation names.
    private func confirmText(_ reviewed: Review) -> String {
        guard reviewed.customize else { return "Each mailbox starts with the warmup settings it already has." }
        var parts: [String] = []
        if settings.volume == .manual {
            parts.append("Manual volume: \(settings.base) a day, +\(settings.increase) a day, up to \(settings.ceiling)")
        } else {
            parts.append("Automatic volume")
        }
        parts.append("Replies \(MailboxWarmupStartSettings.replyLabel(settings.replyRate))")
        parts.append("\(MailboxClock.text(settings.start)) to \(MailboxClock.text(settings.end))")
        parts.append(settings.days == 0 ? "Days follow each sending plan" : "Days: \(MailboxWeekdays.text(settings.days))")
        switch settings.placement {
        case .folder:
            let name = settings.folder.trimmingCharacters(in: .whitespaces)
            parts.append("Filed in \(name.isEmpty ? "the default folder" : "\"\(name)\"")")
        case .inbox: parts.append("Left in the inbox")
        case .archive: parts.append("Archived")
        }
        var text = parts.joined(separator: ". ") + ". These replace each mailbox's own warmup settings first; a mailbox whose settings are refused is not started."
        if !reviewed.skipped.isEmpty {
            text += " \(mailboxes(reviewed.skipped.count)) \(reviewed.skipped.count == 1 ? "is" : "are") left as \(reviewed.skipped.count == 1 ? "it is" : "they are") and not started."
        }
        return text
    }

    /// Reads Warmbly Cloud handling again when it matters; a change since the review is shown instead of sent.
    private func begin(_ reviewed: Review) {
        guard problem == nil, let binding, binding.owner == env.session.workspaceOwner,
              reviewed.customize == customize, reviewed.changes == (customize ? settings.changes : [:]) else { return }
        let needsCloud = reviewed.customize && selfHosted != .some(false)
            && (MailboxCloudZero.needsCheck(reviewed.changes) || reviewed.changes["warmup_days"] == .integer(0))
        Task {
            if needsCloud {
                checking = true
                await readCloud()
                checking = false
                guard binding.owner == env.session.workspaceOwner else { return }
                let current = customize ? settings.changes : [:]
                if reviewed.customize != customize || reviewed.changes != current || skipped != reviewed.skipped || problem != nil {
                    issue = "Which mailboxes Warmbly Cloud warms changed since you reviewed, so nothing was sent. Review the settings and start again."
                    review = nil
                    return
                }
            }
            run.confirm(env.api, binding: binding, session: env.session, applySettings: reviewed.customize,
                        changes: reviewed.changes, skipped: reviewed.skipped)
        }
    }

    private func close() {
        let remaining = run.phase == .form ? accounts.map(\.id) : run.rows.filter { !$0.started }.map(\.id)
        let ran = run.phase != .form
        dismiss()
        guard ran else { return }
        Task { await finished(remaining) }
    }
}

// MARK: - Profile photo

/// One store photo for every selected bought mailbox: one upload, then `PUT /store/mailboxes/:id/photo` each; the whole selection must qualify.
@MainActor @Observable
final class MailboxPhotoRun {
    enum Phase: Equatable { case checking, blocked, ready, running, done }

    struct Target: Identifiable {
        /// The connected mailbox (`email_accounts.id`).
        let id: String
        let email: String
        let storeID: String
        let provider: String
        var result: MailboxStepResult?
        /// Kept per mailbox, so sending an unconfirmed one again replays rather than repeats it.
        var key = UUID().uuidString
        /// When `key` first went out without a settled answer; nil until then and after a refusal frees it.
        var firstSent: Date?
    }

    struct Blocker: Identifiable {
        let id: String
        let email: String
        let reason: String
    }

    private(set) var phase = Phase.checking
    private(set) var targets: [Target] = []
    private(set) var blockers: [Blocker] = []
    private(set) var notice: String?
    private(set) var photoID: String?
    /// The exact bytes every mailbox's request carries, fixed once the photo is uploaded.
    @ObservationIgnored private var photoBody: Data?
    private(set) var sent = 0
    private(set) var total = 0
    private(set) var stopping = false
    var needsReauth = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var resumeIDs: [String] = []
    /// The exact choice confirmed; every upload and retry of this run uses it and nothing else.
    @ObservationIgnored private(set) var choice: StorePhotoChoice?
    /// Whether the member, workspace, server and permission it was confirmed under still hold.
    @ObservationIgnored private var holds: @MainActor () -> Bool = { false }

    /// Few at a time: each call waits on the mailbox provider.
    static let width = 3
    /// Statuses `store.photoable` accepts; cancelled and failed have ended.
    static let photoable: Set<String> = ["provisioning", "active", "suspended", "cancelling"]

    var done: [Target] { targets.filter { $0.result == .ok } }
    var unknown: [Target] { targets.filter { $0.result?.isUnknown == true } }
    var refused: [Target] { targets.filter { if case .refused? = $0.result { true } else { false } } }
    var unsent: [Target] { targets.filter { $0.result == nil } }
    /// Unconfirmed ones whose key can still be answered by sending it again.
    var replayable: [Target] {
        targets.filter { target in target.result?.isReplayable == true && (target.firstSent.map { SendAttempt.keyIsLive(since: $0) } ?? true) }
    }

    /// One mailbox's request, everything it needs captured so it can run off the main actor.
    private struct Job: Sendable {
        let id: String
        let storeID: String
        let key: String
    }

    private struct Outcome: Sendable {
        let id: String
        /// Nil when the server asked for a fresh sign-in instead of answering.
        let result: MailboxStepResult?
        let fenced: Bool
    }

    /// Reads the store fresh and matches every selected mailbox to exactly one live bought mailbox.
    func check(_ api: APIClient, binding: MailboxRunBinding, accounts: [EmailAccount], partnerManaged: Set<String>, canManage: Bool) async {
        phase = .checking
        guard canManage else {
            notice = "Your role can't change bought mailboxes in this workspace."
            phase = .blocked
            return
        }
        do {
            let status: WorkspaceValue = try await binding.run { try await api.get("store/status") }
            guard status.record.flag("enabled"), status.record.flag("photos") else {
                notice = status.record.flag("enabled")
                    ? "Profile photos can't be set on this server."
                    : "Bought mailboxes aren't managed here, so their photos can't be set."
                phase = .blocked
                return
            }
            let wanted = Set(accounts.map { $0.id.lowercased() })
            var rows: [String: [WorkspaceDocument]] = [:]
            var cursor: String?
            var pages = 0
            repeat {
                var query: [String: String?] = ["limit": "100"]
                if let cursor { query["cursor"] = cursor }
                let page: WorkspaceValue = try await binding.run { [query] in try await api.get("store/mailboxes", query: query) }
                for row in page.record.rows("data") {
                    let account = row.text("email_account_id").lowercased()
                    if wanted.contains(account) { rows[account, default: []].append(row) }
                }
                let next = page.record.object("pagination").text("next_cursor")
                cursor = next.isEmpty || next == cursor ? nil : next
                pages += 1
            } while cursor != nil && pages < 200 && rows.count < wanted.count
            var found: [Target] = []
            var blocked: [Blocker] = []
            for account in accounts {
                let matches = rows[account.id.lowercased()] ?? []
                let live = matches.filter { Self.photoable.contains($0.text("status")) }
                if partnerManaged.contains(account.id) {
                    blocked.append(Blocker(id: account.id, email: account.email, reason: "Attached by a partner, which manages it."))
                } else if matches.isEmpty {
                    blocked.append(Blocker(id: account.id, email: account.email, reason: "Not bought in this workspace's store, so Warmbly can't set its provider photo."))
                } else if live.isEmpty {
                    blocked.append(Blocker(id: account.id, email: account.email, reason: "This bought mailbox has ended or never finished, so its photo can't change."))
                } else if live.count > 1 {
                    blocked.append(Blocker(id: account.id, email: account.email, reason: "More than one bought mailbox points at it, so the right one isn't clear."))
                } else {
                    found.append(Target(id: account.id, email: account.email, storeID: live[0].recordID, provider: live[0].text("provider")))
                }
            }
            targets = found
            blockers = blocked
            notice = blocked.isEmpty ? nil : "Every selected mailbox has to be one bought here and still running."
            phase = blocked.isEmpty && !found.isEmpty ? .ready : .blocked
        } catch {
            if error is CancellationError { return }
            notice = "Couldn't check the bought mailboxes. \(error.localizedDescription)"
            phase = .blocked
        }
    }

    func confirm(_ api: APIClient, binding: MailboxRunBinding, choice: StorePhotoChoice, holds: @escaping @MainActor () -> Bool) {
        guard phase == .ready, photoID == nil || self.choice == choice else { return }
        self.choice = choice
        self.holds = holds
        launch(api, binding: binding, ids: targets.map(\.id))
    }

    /// Refused and unsent ones go again with the photo already uploaded, each under a new key.
    func retry(_ api: APIClient, binding: MailboxRunBinding) {
        let ids = Set((refused + unsent).map(\.id))
        for index in targets.indices where ids.contains(targets[index].id) {
            targets[index].key = UUID().uuidString
            targets[index].firstSent = nil
        }
        launch(api, binding: binding, ids: Array(ids))
    }

    /// Chosen by the member: unconfirmed ones go again under the key they were first sent with.
    func resend(_ api: APIClient, binding: MailboxRunBinding) {
        launch(api, binding: binding, ids: replayable.map(\.id))
    }

    /// After a fresh sign-in, only for the choice it was confirmed with.
    func resume(_ api: APIClient, binding: MailboxRunBinding, choice current: StorePhotoChoice?) {
        guard let choice, photoID != nil || current == choice else { return }
        let ids = Set(resumeIDs)
        launch(api, binding: binding, ids: targets.filter { ids.contains($0.id) && ($0.result == nil || $0.result?.isReplayable == true) }.map(\.id))
    }

    func stop() { stopping = true }

    func abandon() {
        stopping = true
        task?.cancel()
    }

    private func launch(_ api: APIClient, binding: MailboxRunBinding, ids: [String]) {
        guard task == nil, !ids.isEmpty, let choice, holds() else { return }
        let wanted = Set(ids)
        // An unanswered replay keeps its unconfirmed result until an answer replaces it, so a stop never makes it look unsent.
        for index in targets.indices where wanted.contains(targets[index].id) && targets[index].firstSent == nil { targets[index].result = nil }
        phase = .running
        stopping = false
        needsReauth = false
        resumeIDs = ids
        sent = 0
        total = ids.count
        task = Task { [weak self] in
            await self?.perform(api, binding: binding, ids: ids, choice: choice)
            guard let self else { return }
            self.task = nil
            self.phase = self.photoID == nil && self.done.isEmpty && self.unknown.isEmpty && self.refused.isEmpty ? .ready : .done
        }
    }

    private func perform(_ api: APIClient, binding: MailboxRunBinding, ids: [String], choice: StorePhotoChoice) async {
        if photoID == nil {
            do {
                let photo: WorkspaceValue
                switch choice {
                case .profile:
                    let body = try APIClient.encoder.encode(["from": "profile"])
                    photo = try await binding.run {
                        try await api.request(.post, "store/photos", bodyData: body, idempotencyKey: UUID().uuidString)
                    }
                case let .cropped(cropped):
                    let jpeg = cropped.jpeg
                    photo = try await binding.run {
                        try await api.postMultipart("store/photos", fields: [:],
                                                    file: .init(field: "file", filename: "photo.jpg", mimeType: "image/jpeg", data: jpeg))
                    }
                }
                let id = photo.record.recordID
                guard !id.isEmpty else { throw WorkspaceIssue("The photo didn't upload. Try again.") }
                guard holds(), self.choice == choice else {
                    notice = "Your access, workspace or photo changed while it uploaded, so no mailbox changed."
                    return
                }
                photoBody = try APIClient.encoder.encode(["photo_id": id])
                photoID = id
            } catch {
                if (error as? APIError)?.code == "reauth_required" {
                    needsReauth = true
                } else if !(error is CancellationError) {
                    notice = "The photo didn't upload, so no mailbox changed. \(error.localizedDescription)"
                }
                return
            }
        }
        guard photoID != nil, let body = photoBody else { return }
        let wanted = Set(ids)
        // A replay whose key the server may have forgotten is never sent; it is checked first.
        for index in targets.indices where wanted.contains(targets[index].id) {
            if let first = targets[index].firstSent, !SendAttempt.keyIsLive(since: first) {
                targets[index].result = .unsettled("No answer came back, and too much time has passed to ask again safely.")
            }
        }
        // Queue, stop and sign-in state stay on the main actor; only the Sendable job crosses into a child task.
        var pending = targets.filter { wanted.contains($0.id) && ($0.result == nil || $0.result?.isReplayable == true) }
            .map { Job(id: $0.id, storeID: $0.storeID, key: $0.key) }[...]
        sent = wanted.count - pending.count
        // Mailboxes whose key went out for the first time in this pass.
        var fresh = Set<String>()
        var reauth = false
        await withTaskGroup(of: Outcome.self) { group in
            var inFlight = 0
            while true {
                if !stopping, !pending.isEmpty, !holds() {
                    stopping = true
                    notice = "Your access or workspace changed, so the rest weren't sent."
                }
                while inFlight < Self.width, !stopping, !reauth, !Task.isCancelled, let job = pending.popFirst() {
                    if let index = targets.firstIndex(where: { $0.id == job.id }), targets[index].firstSent == nil {
                        targets[index].firstSent = Date()
                        fresh.insert(job.id)
                    }
                    group.addTask { await Self.setPhoto(job, body: body, api: api, binding: binding) }
                    inFlight += 1
                }
                guard inFlight > 0, let outcome = await group.next() else { break }
                inFlight -= 1
                if outcome.fenced { stopping = true }
                // Answers arrive in any order, so each lands on its own mailbox by id.
                if let index = targets.firstIndex(where: { $0.id == outcome.id }) {
                    let replay = !fresh.contains(outcome.id)
                    switch outcome.result {
                    case nil:
                        // Refused before the key was read: a first try starts its clock again, a replay stays one.
                        if replay {
                            targets[index].result = .unknown("A fresh sign-in was needed before the server answered again. The earlier attempt may have applied.")
                        } else {
                            targets[index].firstSent = nil
                        }
                        reauth = true
                    case let .refused(why)? where replay:
                        // A refused replay says nothing about the earlier attempt, which may have applied.
                        targets[index].result = .unknown("Asking again was refused, and the earlier attempt may have applied. \(why)")
                    case let result?:
                        targets[index].result = result
                        if case .refused = result { targets[index].firstSent = nil }
                    }
                }
                sent += 1
            }
        }
        // Stop or a changed scope wins over the sign-in prompt, so nothing after it resumes from there.
        if reauth, !stopping {
            resumeIDs = (unsent + replayable.filter { wanted.contains($0.id) }).map(\.id)
            needsReauth = true
        }
    }

    private nonisolated static func setPhoto(_ job: Job, body: Data, api: APIClient, binding: MailboxRunBinding) async -> Outcome {
        do {
            let _: WorkspaceValue = try await binding.run {
                try await api.request(.put, "store/mailboxes/\(job.storeID)/photo", bodyData: body, idempotencyKey: job.key, timeout: 60)
            }
            return Outcome(id: job.id, result: .ok, fenced: false)
        } catch {
            return Outcome(id: job.id, result: MailboxStepResult.from(error), fenced: error is RequestScopeError)
        }
    }
}

struct MailboxBulkPhotoSheet: View {
    let accounts: [EmailAccount]
    let partnerManaged: Set<String>
    /// Called on close with the ids that were not confirmed, so the selection keeps them.
    let finished: @MainActor ([String]) async -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var run = MailboxPhotoRun()
    @State private var picker = StorePhotoPicker()
    @State private var confirming = false
    @State private var binding: MailboxRunBinding?
    /// Member, workspace, server, role and permission when the sheet opened.
    @State private var opened: String?

    private var count: Int { accounts.count }
    private var providers: String {
        let names = Set(run.targets.map { StoreText.provider($0.provider) }).sorted()
        return names.isEmpty ? "the provider" : names.joined(separator: " and ")
    }

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle("Profile photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .storePhotoPicking(picker)
        }
        .interactiveDismissDisabled(run.phase == .running || (picker.choice != nil && run.phase == .ready))
        .task {
            guard binding == nil, let owner = env.session.workspaceOwner else { return }
            opened = StorePhotoScope.key(env.session)
            let bound = MailboxRunBinding(owner: owner, identity: await env.api.identity)
            binding = bound
            await run.check(env.api, binding: bound, accounts: accounts, partnerManaged: partnerManaged,
                            canManage: env.session.canAct(.manageEmails))
        }
        .onDisappear { run.abandon() }
        .onChange(of: env.session.workspaceOwner) { _, now in
            if now != binding?.owner { run.abandon(); dismiss() }
        }
        .onChange(of: StorePhotoScope.key(env.session)) { _, now in
            if let opened, now != opened { run.abandon(); picker.drop(); dismiss() }
        }
        .onChange(of: run.phase) { _, phase in picker.lock(phase != .ready) }
        .confirmationDialog("Set this photo on \(mailboxes(count))?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Set photo") { begin() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Recipients see it next to the sender name at \(providers). It replaces each mailbox's current photo and can take a while to show.")
        }
        .sheet(isPresented: $run.needsReauth) {
            ReauthSheet(reason: "Setting photos needs a recent sign-in.", actionTitle: "Confirm and continue") {
                if let binding { run.resume(env.api, binding: binding, choice: picker.choice) }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch run.phase {
        case .running:
            ToolbarItem(placement: .cancellationAction) {
                Button("Stop") { run.stop() }.disabled(run.stopping)
            }
        case .done, .blocked:
            ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } }
        case .checking, .ready:
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { close() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Set photo") { confirming = true }
                    .disabled(run.phase != .ready || picker.choice == nil || picker.reading || binding == nil || !scopeHolds)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch run.phase {
        case .checking:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking the selected mailboxes…").foregroundStyle(WTheme.inkSecondary)
                }
                .frame(minHeight: 44)
            }
        case .blocked:
            Section {
                Text(run.notice ?? "These mailboxes can't take a profile photo here.")
            } footer: {
                Text("Nothing was changed. Select only mailboxes bought here that are still running.")
            }
            if !run.blockers.isEmpty {
                Section("Can't take a photo") {
                    ForEach(run.blockers) { blocker in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(blocker.email).font(.system(size: 15)).lineLimit(1)
                            Text(blocker.reason).font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        case .ready:
            pickSection
            if let notice = run.notice {
                Section { Text(notice).foregroundStyle(WTheme.negative) }
            }
        case .running, .done:
            reportSections
        }
    }

    private var scopeHolds: Bool { opened != nil && opened == StorePhotoScope.key(env.session) }

    private var pickSection: some View {
        Group {
            Section {
                StorePhotoPickRows(picker: picker)
            } header: {
                Text("Photo")
            } footer: {
                Text("Cropped to a 512 px square on this device. Nothing is uploaded until you confirm.")
            }
            Section {
                LabeledContent("Mailboxes", value: "\(count)")
                ForEach(run.targets.prefix(5)) { target in
                    Text(target.email).font(.subheadline).lineLimit(1).truncationMode(.middle)
                }
                if run.targets.count > 5 {
                    Text("and \(run.targets.count - 5) more").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                }
                Text("\(count == 1 ? "This mailbox shows" : "All \(count) mailboxes show") this photo at \(providers). People who get mail from them see it next to the sender name. It replaces each one's current photo and can take a while to appear.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            } header: {
                Text("Who sees it")
            }
        }
    }

    @ViewBuilder
    private var reportSections: some View {
        Section {
            if run.phase == .running {
                ProgressView(value: Double(run.sent), total: Double(max(run.total, 1))) {
                    Text(run.photoID == nil ? "Uploading the photo…" : run.stopping ? "Stopping after the ones in flight…" : "Setting photos…")
                } currentValueLabel: {
                    Text("\(run.sent) / \(run.total)").monospacedDigit()
                }
                .tint(WTheme.accent)
            } else {
                LabeledContent("Photo sent", value: "\(run.done.count) of \(run.targets.count)")
                if !run.unknown.isEmpty { LabeledContent("Unconfirmed", value: "\(run.unknown.count)") }
                if !run.refused.isEmpty { LabeledContent("Kept their photo", value: "\(run.refused.count)") }
                if !run.unsent.isEmpty { LabeledContent("Not sent", value: "\(run.unsent.count)") }
            }
        } footer: {
            if run.phase == .done {
                Text("Nothing was rolled back. A sent photo can take a while to show at \(providers).")
            }
        }
        if run.phase == .done {
            if let notice = run.notice { Section { Text(notice).foregroundStyle(WTheme.negative) } }
            let open = run.targets.filter { $0.result != .ok }
            if !open.isEmpty {
                Section("Not confirmed") {
                    ForEach(open) { target in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.email).font(.system(size: 15)).lineLimit(1)
                            Text(target.result.map { $0.isUnknown ? "Unconfirmed. \($0.message)" : "Kept its photo. \($0.message)" } ?? "Not sent.")
                                .font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if let binding, run.photoID != nil {
                let retry = run.refused.count + run.unsent.count
                if retry > 0 {
                    Section {
                        Button {
                            run.retry(env.api, binding: binding)
                        } label: {
                            Label("Try \(mailboxes(retry)) again", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    } footer: {
                        Text("Uses the photo already uploaded.")
                    }
                }
                if !run.replayable.isEmpty {
                    Section {
                        Button {
                            run.resend(env.api, binding: binding)
                        } label: {
                            Label("Send \(mailboxes(run.replayable.count)) again", systemImage: "paperplane")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    } footer: {
                        Text("These may already have the photo. Sending again repeats the same request, so a mailbox that got it isn't changed twice.")
                    }
                }
                if run.unknown.count > run.replayable.count {
                    Section {
                        Text("Warmbly couldn't tell whether \(mailboxes(run.unknown.count - run.replayable.count)) got the photo, and sending the same request again can't settle it. Check those mailboxes at the provider before setting a photo on them again.")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
        }
    }

    private func begin() {
        guard let binding, binding.owner == env.session.workspaceOwner, let choice = picker.choice, let opened, scopeHolds else { return }
        let origin = APIClient.originKey()
        run.confirm(env.api, binding: binding, choice: choice) { [env, picker] in
            StorePhotoScope.key(env.session) == opened && APIClient.originKey() == origin && picker.choice == choice
        }
    }

    private func close() {
        let ran = run.phase == .done || run.phase == .running
        let remaining = ran ? run.targets.filter { $0.result != .ok }.map(\.id) : accounts.map(\.id)
        dismiss()
        guard ran else { return }
        Task { await finished(remaining) }
    }
}
