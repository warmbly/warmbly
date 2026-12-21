import os
import SwiftUI

/// An import's warmup choices and the layout `/me/views/mailbox_import` remembers; nil keeps each row's own value.
struct MailboxImportWarmup: Codable, Equatable, Sendable {
    var warmup: Bool?
    var start: Int?
    var max: Int?
    var increase: Int?
    var replyRate: Int?

    enum CodingKeys: String, CodingKey {
        case warmup
        case start = "warmup_start"
        case max = "warmup_max"
        case increase = "warmup_increase"
        case replyRate = "warmup_reply_rate"
    }

    /// The dashboard's suggestions, shown until a member picks their own.
    static let suggested = (start: 10, max: 40, increase: 1, replyRate: 30)

    var isEmpty: Bool { self == Self() }

    /// Numbers only travel with warmup on; off or unchanged sends none.
    var sendable: Self {
        guard warmup == true else { return Self(warmup: warmup) }
        return self
    }

    /// The server's own bounds: 0 to 100 each, and a start no higher than the maximum.
    var issue: String? {
        guard warmup == true else { return nil }
        if [start, max, increase, replyRate].contains(where: { ($0 ?? 0) < 0 || ($0 ?? 0) > 100 }) {
            return "Warmup numbers are between 0 and 100."
        }
        if let start, let max, start > max { return "The starting volume can't be higher than the maximum." }
        return nil
    }
}

/// `options` on a file preview or import, with the full warmup settings.
struct MailboxFileImportOptions: Encodable {
    var hasHeader: Bool?
    var sharedPassword: String?
    var onExisting: String?
    var saveMapping: Bool?
    var settings: MailboxImportWarmup?
    /// A tracking host per sending domain, applied as each mailbox connects; nil sends none.
    var trackingDomains: [String: String]? = nil
    /// A website per sending domain its root redirects to; nil sends none.
    var redirects: [String: String]? = nil

    /// Sets both maps from reviewed choices; an empty map stays out of the request.
    mutating func apply(_ domains: MailboxImportDomainChoices) {
        trackingDomains = domains.trackingDomains.isEmpty ? nil : domains.trackingDomains
        redirects = domains.redirects.isEmpty ? nil : domains.redirects
    }

    enum CodingKeys: String, CodingKey {
        case settings, redirects
        case hasHeader = "has_header"
        case sharedPassword = "shared_password"
        case onExisting = "on_existing"
        case saveMapping = "save_mapping"
        case trackingDomains = "tracking_domains"
    }
}

/// A confirmed grant or vendor import with its scope, bytes and key; an unchanged retry reuses the key to get the first import.
struct MailboxImportIntent: Equatable, Sendable {
    let path: String
    let owner: WorkspaceOwner
    let body: Data
    let key: String
    /// When this key first went out, shared by every copy of this intent and by nothing else.
    private let dispatch = FirstDispatch()

    init(path: String, owner: WorkspaceOwner, body: Data, key: String) {
        self.path = path
        self.owner = owner
        self.body = body
        self.key = key
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.owner == rhs.owner && lhs.body == rhs.body && lhs.key == rhs.key
    }

    /// One intent's first-dispatch time; set once, never cleared, so an expired key stays expired in every copy.
    private final class FirstDispatch: Sendable {
        private let first = OSAllocatedUnfairLock<Date?>(initialState: nil)

        var date: Date? { first.withLock { $0 } }

        /// Records now on the first call; returns the first dispatch time.
        func mark() -> Date {
            first.withLock { value in
                if let value { return value }
                let now = Date()
                value = now
                return now
            }
        }
    }

    /// `pending` again when the same member confirms the same bytes for the same target in the same workspace.
    static func confirm<B: Encodable>(_ path: String, _ body: B, owner: WorkspaceOwner, pending: MailboxImportIntent?) -> MailboxImportIntent? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(body) else { return nil }
        if let pending, pending.path == path, pending.owner == owner, pending.body == data { return pending }
        return MailboxImportIntent(path: path, owner: owner, body: data, key: UUID().uuidString)
    }

    /// Whether a resend can still ask the server for the first answer; true until the key first goes out.
    var keyLive: Bool {
        guard let first = dispatch.date else { return true }
        return SendAttempt.keyIsLive(since: first)
    }

    /// Sends exactly what was confirmed, bound to the member and workspace that confirmed it.
    func send(_ api: APIClient) async throws -> MailboxImportJob {
        try await sendDecoding(api)
    }

    /// `send` for an answer that isn't an import job; throws `Lapsed` unsent when the key is older than the server remembers.
    func sendDecoding<T: Decodable>(_ api: APIClient) async throws -> T {
        guard SendAttempt.keyIsLive(since: dispatch.mark()) else { throw Lapsed() }
        return try await WorkspaceContext.$owner.withValue(owner) {
            try await api.request(.post, path, bodyData: body, idempotencyKey: key)
        }
    }

    /// An unanswered request whose key the server may have forgotten; it may still have applied.
    struct Lapsed: LocalizedError {
        var errorDescription: String? { "Too long has passed to ask the server how the earlier attempt ended, so nothing was sent. It may still have applied: check before starting it again." }
    }

    /// Whether the request may have run (lost answer, timeout, server fault, key in progress); a definite refusal returns false.
    static func unsettled(_ error: Error) -> Bool {
        guard let error = error as? APIError else { return false }
        switch error {
        case .network, .decoding:
            return true
        case let .server(status, payload):
            if status == 408 || status >= 500 { return true }
            // The bare `conflict` 409 is the idempotency key's own: still processing, or reused.
            return status == 409 && (payload?.code == nil || payload?.code == "conflict" || payload?.code == "idempotency_outcome_unknown")
        default:
            return false
        }
    }

    /// The server lost this key's outcome, or the key lapsed, so sending it again can't settle it; check before a new attempt.
    static func outcomeLost(_ error: Error) -> Bool {
        if error is Lapsed { return true }
        // The server records a request the client hung up on as uncertain, so its key only ever answers that.
        if case .server(499, _)? = error as? APIError { return true }
        return (error as? APIError)?.code == "idempotency_outcome_unknown"
    }

    /// Shown when `outcomeLost`: the intent is dropped, so only a new review and confirmation starts again.
    struct Lost: LocalizedError {
        var errorDescription: String? { "Warmbly can't tell whether the import started, and the server can no longer answer for that attempt. It may have applied: check Imports before starting it again." }
    }

    /// Shown instead of the transport error, so the member checks before choosing again.
    struct Unsettled: LocalizedError {
        var errorDescription: String? { "Warmbly couldn't confirm the import started. Check Imports before trying again. Trying again unchanged sends the same request, which the server answers with the first result while it still has it." }
    }
}

/// One member's remembered import warmup for the workspace, dropped on a switch.
@MainActor @Observable
final class MailboxImportDefaults {
    private(set) var saved = MailboxImportWarmup()
    var draft: MailboxImportWarmup?
    /// Whether this import's choices become the next one's starting point.
    var rememberNext = true
    private(set) var canWarmup = true
    private(set) var loaded = false
    private(set) var loadFailed = false
    private var owner: String?

    var settings: MailboxImportWarmup {
        guard canWarmup else { return MailboxImportWarmup() }
        return draft ?? saved
    }

    var changed: Bool { settings.sendable != saved.sendable }
    var hasSaved: Bool { !saved.isEmpty }

    func edit(_ change: (inout MailboxImportWarmup) -> Void) {
        var next = settings
        change(&next)
        draft = next
    }

    func load(_ env: AppEnvironment) async {
        let key = Self.owner(env)
        if key != owner {
            owner = key
            saved = MailboxImportWarmup()
            draft = nil
            loaded = false
            loadFailed = false
        }
        guard key != nil else { return }
        struct Features: Decodable { var canUseWarmup: Bool?
            enum CodingKeys: String, CodingKey { case canUseWarmup = "can_use_warmup" } }
        struct Envelope: Decodable {
            struct Preferences: Decodable { var layout: MailboxImportWarmup? }
            var preferences: Preferences
        }
        if let features: Features = try? await env.api.get("subscription/features") {
            canWarmup = features.canUseWarmup != false
        }
        guard Self.owner(env) == key else { return }
        guard canWarmup else { loaded = true; return }
        do {
            let result: Envelope = try await env.api.get("me/views/mailbox_import")
            guard Self.owner(env) == key else { return }
            saved = result.preferences.layout ?? MailboxImportWarmup()
            loadFailed = false
        } catch is CancellationError {
            return
        } catch {
            loadFailed = true
        }
        loaded = true
    }

    /// Saves an accepted import's choices only (no rows, passwords or cancelled drafts); with `sent`, only if the card still matches.
    func remember(_ env: AppEnvironment, sent: MailboxImportWarmup? = nil) async -> String? {
        let key = Self.owner(env)
        guard key != nil, key == owner, canWarmup, loaded, !loadFailed, changed, rememberNext else { return nil }
        if let sent, sent != settings.sendable { return nil }
        let layout = settings.sendable
        struct Body: Encodable { var layout: MailboxImportWarmup }
        do {
            _ = try await env.api.put("me/views/mailbox_import", body: Body(layout: layout)) as WorkspaceValue
            guard Self.owner(env) == key else { return nil }
            saved = layout
            draft = nil
            return nil
        } catch {
            return "The import started, but your warmup choices weren't saved for next time."
        }
    }

    /// Back to what is remembered, or to leaving warmup as it is when nothing is.
    func reset() { draft = nil }

    private static func owner(_ env: AppEnvironment) -> String? {
        guard let user = env.session.user?.id, let org = env.session.currentOrgID else { return nil }
        return user + ":" + org
    }
}

/// The warmup card of a file import: leave as each row says, on with numbers, or off.
struct MailboxImportWarmupCard: View {
    @Bindable var defaults: MailboxImportDefaults

    private enum Mode: Hashable { case rows, on, off }

    private var mode: Mode {
        switch defaults.settings.warmup {
        case .some(true): .on
        case .some(false): .off
        case .none: .rows
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !defaults.canWarmup {
                Text("Warmup isn't part of this workspace's plan, so the import leaves it off.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
            } else {
                Text("Warmup")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Picker("Warmup", selection: Binding(get: { mode }, set: { set($0) })) {
                    Text("As each row says").tag(Mode.rows)
                    Text("On").tag(Mode.on)
                    Text("Off").tag(Mode.off)
                }
                .pickerStyle(.segmented)
                Text(hint)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if mode == .on {
                    number("Start", \.start, MailboxImportWarmup.suggested.start, range: 1 ... 100, suffix: "a day")
                    number("Maximum", \.max, MailboxImportWarmup.suggested.max, range: 1 ... 100, suffix: "a day")
                    number("Daily increase", \.increase, MailboxImportWarmup.suggested.increase, range: 0 ... 100, suffix: "a day")
                    number("Reply rate", \.replyRate, MailboxImportWarmup.suggested.replyRate, range: 0 ... 100, suffix: "%")
                }
                if let issue = defaults.settings.issue {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                }
                if defaults.loadFailed {
                    Text("Your saved choices couldn't be loaded, so nothing is remembered from this import.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.warning)
                } else if defaults.changed {
                    Toggle("Use these next time", isOn: $defaults.rememberNext)
                        .font(.system(size: 14))
                        .tint(WTheme.ink)
                }
                if defaults.draft != nil, defaults.changed {
                    Button(defaults.hasSaved ? "Back to my saved choices" : "Leave warmup as it is") { defaults.reset() }
                        .font(.system(size: 13.5, weight: .medium))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        .animation(.snappy, value: mode)
    }

    private var hint: String {
        switch mode {
        case .rows: "Each mailbox keeps the warmup its row or its current settings say."
        case .on: "Starts warmup on each mailbox as it connects or updates, unless its row says off."
        case .off: "Warmup is off on every mailbox this import touches."
        }
    }

    private func set(_ mode: Mode) {
        defaults.edit { value in
            switch mode {
            case .rows: value.warmup = nil
            case .on:
                value.warmup = true
                let s = MailboxImportWarmup.suggested
                value.start = value.start ?? s.start
                value.max = value.max ?? s.max
                value.increase = value.increase ?? s.increase
                value.replyRate = value.replyRate ?? s.replyRate
            case .off: value.warmup = false
            }
        }
    }

    private func number(_ title: String, _ key: WritableKeyPath<MailboxImportWarmup, Int?>, _ fallback: Int,
                        range: ClosedRange<Int>, suffix: String) -> some View {
        let current = defaults.settings[keyPath: key] ?? fallback
        return Stepper(value: Binding(get: { current }, set: { new in defaults.edit { $0[keyPath: key] = new } }), in: range) {
            HStack {
                Text(title).foregroundStyle(WTheme.ink)
                Spacer()
                Text("\(current) \(suffix)").monospacedDigit().foregroundStyle(WTheme.inkSecondary)
            }
            .font(.system(size: 14))
        }
        .frame(minHeight: 44)
    }
}
