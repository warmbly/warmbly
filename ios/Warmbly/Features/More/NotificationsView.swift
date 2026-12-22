import SwiftUI
import UIKit

/// The account, sign-in and server a notification read or write began under; user-scoped, so no workspace.
struct NotificationScope: Equatable, Sendable {
    let userID: String
    let identity: Int
    let origin: String

    @MainActor
    static func current(_ env: AppEnvironment) async -> NotificationScope? {
        guard env.session.phase != .loggedOut, let userID = env.session.user?.id else { return nil }
        let identity = await env.api.identity
        guard env.session.phase != .loggedOut, env.session.user?.id == userID else { return nil }
        return NotificationScope(userID: userID, identity: identity, origin: APIClient.originKey())
    }

    /// Runs requests the client refuses once the sign-in or server changed.
    @MainActor
    func run<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        guard origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        return try await WorkspaceContext.$identity.withValue(identity) {
            try await WorkspaceContext.$origin.withValue(origin) { try await operation() }
        }
    }
}

/// The server-confirmed unread total per account, sign-in and server; Settings mirrors it, never a guess.
@MainActor @Observable
final class NotificationUnreadSignal {
    static let shared = NotificationUnreadSignal()

    struct Reading: Equatable {
        let scope: NotificationScope
        let unread: Int
        /// Increases with every reading, so a listener can tell a new one from a repeat of the same count.
        let serial: Int
    }

    private(set) var latest: Reading?
    @ObservationIgnored private var serial = 0

    fileprivate func publish(_ unread: Int, scope: NotificationScope) {
        serial += 1
        latest = Reading(scope: scope, unread: unread, serial: serial)
    }
}

/// Something the member should know about a mark or save that did not clearly land.
struct NotificationsNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    /// The answer was lost, so the server may have done it: offer a fresh read instead of guessing.
    let offersRefresh: Bool
}

enum NotificationChannel: String, CaseIterable, Sendable {
    case email, slack, push
}

@MainActor
@Observable
final class MoreNotificationsStore {
    enum Filter: String, CaseIterable, Identifiable {
        case unread = "Unread"
        case all = "All"
        var id: String { rawValue }
    }

    enum ChannelState { case on, off, mixed }

    // MARK: Feed state

    private(set) var filter: Filter = .unread
    private var rows: [Filter: [UserNotification]] = [:]
    private var readFilters: Set<Filter> = []
    /// The server's unread total; nil while unknown (not read yet, or an older server that does not say).
    private(set) var unread: Int?
    private(set) var feedLoading = false
    private(set) var feedError: String?
    private(set) var markingAll = false
    private(set) var marking: Set<String> = []
    var notice: NotificationsNotice?

    var items: [UserNotification] { rows[filter] ?? [] }
    var feedLoaded: Bool { readFilters.contains(filter) }
    /// Whether "Read all" has anything to do, from the count when known and the rows otherwise.
    var hasUnread: Bool { unread.map { $0 > 0 } ?? rows.values.contains { $0.contains(where: \.isUnread) } }

    // MARK: Preference state

    /// Categories as the server last confirmed them, unknown ones included; nothing is seeded locally.
    private(set) var serverPrefs: [String: MoreCategoryPref] = [:]
    private(set) var serverWindow = NotificationPreferences.emailWindowMin
    private(set) var windowMin = NotificationPreferences.emailWindowMin
    private(set) var windowMax = NotificationPreferences.emailWindowMax
    private(set) var prefsLoaded = false
    private(set) var prefsLoading = false
    private(set) var prefsError: String?
    /// Servers since v0.8.0 keep what a PUT omits (they return `inbound_positive_reply`); older ones need every key.
    private var mergesOmitted = true

    private enum PrefField: Hashable {
        case enabled(String)
        case channel(String, NotificationChannel)
        case window
    }

    private enum PrefValue: Equatable {
        case flag(Bool)
        case minutes(Int)
    }

    /// Edits not sent yet, and the batch being written; both show over the confirmed values until settled.
    private var pending: [PrefField: PrefValue] = [:]
    private var inFlight: [PrefField: PrefValue] = [:]
    private(set) var saving = false
    var hasUnsavedChanges: Bool { !pending.isEmpty || !inFlight.isEmpty }

    // MARK: Scope

    private(set) var scope: NotificationScope?
    @ObservationIgnored private var shell: String?
    @ObservationIgnored private var feedGen = 0
    @ObservationIgnored private var feedRunning: Int?
    @ObservationIgnored private var feedAgain = false
    @ObservationIgnored private var prefsGen = 0
    /// Bumped by each preference write, so a read that began before it cannot replace what it saved.
    @ObservationIgnored private var writeSerial = 0

    /// Ties everything to one account, sign-in and server; `shell` is the member's access, after which rows are read again.
    func bind(_ scope: NotificationScope?, shell: String, api: APIClient) {
        if scope != self.scope {
            self.scope = scope
            feedGen += 1
            prefsGen += 1
            writeSerial += 1
            feedRunning = nil
            feedAgain = false
            rows = [:]
            readFilters = []
            unread = nil
            feedLoading = false
            feedError = nil
            markingAll = false
            marking = []
            notice = nil
            serverPrefs = [:]
            serverWindow = NotificationPreferences.emailWindowMin
            prefsLoaded = false
            prefsLoading = false
            prefsError = nil
            pending = [:]
            inFlight = [:]
            saving = false
        } else if shell != self.shell {
            // Same account with other access: rows are read again; the member's own unsaved edits stay.
            feedGen += 1
            feedRunning = nil
            rows = [:]
            readFilters = []
            feedLoading = false
            feedError = nil
        }
        self.shell = shell
        guard scope != nil else { return }
        requestFeed(api)
        Task { await loadPreferences(api) }
    }

    // MARK: Feed

    func select(_ next: Filter, api: APIClient) {
        guard next != filter else { return }
        filter = next
        feedError = nil
        requestFeed(api, restart: true)
    }

    /// Reads the feed again; while one read runs, further asks fold into a single follow-up read.
    func requestFeed(_ api: APIClient, restart: Bool = false) {
        guard scope != nil else { return }
        if restart { feedGen += 1 }
        if feedRunning == feedGen {
            feedAgain = true
            return
        }
        let gen = feedGen
        feedRunning = gen
        Task { await runFeed(gen, api) }
    }

    /// Pull to refresh: a fresh read the caller waits for.
    func reloadFeed(_ api: APIClient) async {
        guard scope != nil else { return }
        feedGen += 1
        let gen = feedGen
        feedRunning = gen
        await runFeed(gen, api)
    }

    private func runFeed(_ gen: Int, _ api: APIClient) async {
        defer { if feedRunning == gen { feedRunning = nil } }
        repeat {
            feedAgain = false
            await readFeed(gen, api)
        } while feedAgain && gen == feedGen
    }

    private func readFeed(_ gen: Int, _ api: APIClient) async {
        guard let scope, gen == feedGen else { return }
        let filter = self.filter
        var query: [String: String?] = ["limit": "50"]
        if filter == .unread { query["unread"] = "1" }
        let request = query
        feedLoading = true
        do {
            let feed: MoreNotificationFeed = try await scope.run { try await api.get("auth/me/notifications", query: request) }
            guard gen == feedGen, scope == self.scope, filter == self.filter else { return }
            feedLoading = false
            feedError = nil
            var read = feed.notifications ?? []
            // A server that ignores `unread` sends everything; only unread rows belong in this list.
            if filter == .unread { read = read.filter(\.isUnread) }
            withAnimation(.snappy) { rows[filter] = read }
            readFilters.insert(filter)
            unread = feed.unread.map { max(0, $0) }
            // The app icon follows the server's count, for this account and sign-in only.
            if let count = unread, await api.identity == scope.identity, scope == self.scope, gen == feedGen {
                PushManager.shared.setBadge(count, for: scope.userID)
                NotificationUnreadSignal.shared.publish(count, scope: scope)
            }
        } catch {
            guard gen == feedGen, scope == self.scope else { return }
            feedLoading = false
            if error is CancellationError || error is RequestScopeError { return }
            feedError = error.localizedDescription
        }
    }

    // MARK: Marking read

    /// Marks one row read once the server saved it; a refusal or a lost answer is said, never shown as done.
    func markRead(_ item: UserNotification, api: APIClient) async {
        guard let scope, item.isUnread, !marking.contains(item.id) else { return }
        marking.insert(item.id)
        defer { if scope == self.scope { marking.remove(item.id) } }
        do {
            let _: MoreOkResponse = try await scope.run { try await api.post("auth/me/notifications/\(item.id)/read") }
            guard scope == self.scope else { return }
            let wasUnread = rows.values.contains { list in list.contains { $0.id == item.id && $0.isUnread } }
            applyRead { $0.id == item.id }
            if wasUnread, let count = unread { unread = max(0, count - 1) }
            // The count and icon badge are taken from the server, not from this arithmetic.
            requestFeed(api, restart: true)
        } catch {
            guard scope == self.scope, !(error is RequestScopeError), !(error is CancellationError) else { return }
            let uncertain = Self.uncertain(error)
            notice = NotificationsNotice(
                title: uncertain ? "Couldn't confirm it was marked read" : "Couldn't mark it read",
                message: uncertain
                    ? "The server didn't answer, so it may or may not be read. Refresh to see where it stands."
                    : error.localizedDescription,
                offersRefresh: uncertain
            )
        }
    }

    func markAllRead(_ api: APIClient) async {
        guard let scope, !markingAll else { return }
        markingAll = true
        defer { if scope == self.scope { markingAll = false } }
        do {
            // PUT on the collection marks everything read; the handler reads no body.
            let _: MoreOkResponse = try await scope.run { try await api.put("auth/me/notifications", body: EmptyBody()) }
            guard scope == self.scope else { return }
            applyRead { _ in true }
            if unread != nil { unread = 0 }
            requestFeed(api, restart: true)
        } catch {
            guard scope == self.scope, !(error is RequestScopeError), !(error is CancellationError) else { return }
            let uncertain = Self.uncertain(error)
            notice = NotificationsNotice(
                title: uncertain ? "Couldn't confirm everything was marked read" : "Couldn't mark everything read",
                message: uncertain
                    ? "The server didn't answer, so some may already be read. Refresh to see where they stand."
                    : error.localizedDescription,
                offersRefresh: uncertain
            )
        }
    }

    private func applyRead(_ match: (UserNotification) -> Bool) {
        let now = Date()
        withAnimation(.snappy) {
            for filter in Array(rows.keys) {
                guard var list = rows[filter] else { continue }
                for index in list.indices where list[index].isUnread && match(list[index]) {
                    list[index].readAt = now
                }
                rows[filter] = filter == .unread ? list.filter(\.isUnread) : list
            }
        }
    }

    /// The request may have reached the server: timed out, cancelled in flight (499), a server fault or no answer.
    static func uncertain(_ error: Error) -> Bool {
        switch error {
        case let APIError.server(status, _): return status == 408 || status == 499 || status >= 500
        case APIError.network, APIError.decoding: return true
        case is URLError: return true
        default: return false
        }
    }

    // MARK: Preferences

    func loadPreferences(_ api: APIClient) async {
        guard let scope else { return }
        prefsGen += 1
        let gen = prefsGen
        let serial = writeSerial
        prefsLoading = true
        do {
            let envelope: MoreNotificationPreferencesEnvelope = try await scope.run {
                try await api.get("auth/me/notification-preferences")
            }
            guard gen == prefsGen, scope == self.scope else { return }
            prefsLoading = false
            prefsError = nil
            // A save began since this read did; its echo is newer than this answer.
            guard serial == writeSerial, !saving else {
                prefsLoaded = prefsLoaded || !serverPrefs.isEmpty
                return
            }
            apply(envelope)
        } catch {
            guard gen == prefsGen, scope == self.scope else { return }
            prefsLoading = false
            if error is CancellationError || error is RequestScopeError { return }
            prefsError = error.localizedDescription
        }
    }

    private func apply(_ envelope: MoreNotificationPreferencesEnvelope) {
        if let prefs = envelope.preferences {
            serverPrefs = prefs.categories
            serverWindow = prefs.emailDigestMinutes
            mergesOmitted = prefs.categories["inbound_positive_reply"] != nil
        }
        if let delivery = envelope.emailDelivery {
            if let low = delivery.minMinutes, low > 0 { windowMin = low }
            if let high = delivery.maxMinutes, high >= windowMin { windowMax = high }
        }
        prefsLoaded = true
    }

    private func value(_ field: PrefField) -> PrefValue? {
        pending[field] ?? inFlight[field]
    }

    func enabled(_ key: String) -> Bool {
        if case let .flag(on)? = value(.enabled(key)) { return on }
        return serverPrefs[key]?.enabled ?? false
    }

    private func channel(_ key: String, _ channel: NotificationChannel) -> Bool {
        if case let .flag(on)? = value(.channel(key, channel)) { return on }
        let saved = serverPrefs[key]?.channels
        switch channel {
        case .email: return saved?.email ?? false
        case .slack: return saved?.slack ?? false
        case .push: return saved?.push ?? false
        }
    }

    /// A channel reads on when every category the server returned delivers to it, like the web settings page.
    func channelState(_ channel: NotificationChannel) -> ChannelState {
        let keys = serverPrefs.keys
        guard !keys.isEmpty else { return .off }
        let on = keys.filter { self.channel($0, channel) }.count
        if on == keys.count { return .on }
        return on == 0 ? .off : .mixed
    }

    var emailWindow: Int {
        if case let .minutes(minutes)? = value(.window) { return minutes }
        return serverWindow
    }

    func setEnabled(_ key: String, _ on: Bool, api: APIClient) {
        guard serverPrefs[key] != nil else { return }
        pending[.enabled(key)] = .flag(on)
        flush(api)
    }

    /// Applies to every category the server returned, the same all-or-nothing switch as the web.
    func setChannel(_ channel: NotificationChannel, _ on: Bool, api: APIClient) {
        guard !serverPrefs.isEmpty else { return }
        for key in serverPrefs.keys {
            pending[.channel(key, channel)] = .flag(on)
        }
        flush(api)
    }

    func setEmailWindow(_ minutes: Int, api: APIClient) {
        guard minutes != emailWindow, minutes >= windowMin, minutes <= windowMax else { return }
        pending[.window] = .minutes(minutes)
        flush(api)
    }

    /// One write at a time; edits made meanwhile go in the next one, in order.
    private func flush(_ api: APIClient) {
        guard !saving, !pending.isEmpty, let scope else { return }
        let batch = pending
        pending = [:]
        inFlight = batch
        saving = true
        writeSerial += 1
        let body = patch(for: batch)
        Task { await write(body, scope: scope, api: api) }
    }

    private func write(_ body: MorePreferencesPatchBody, scope: NotificationScope, api: APIClient) async {
        do {
            let echoed: MoreNotificationPreferencesEnvelope = try await scope.run {
                try await api.put("auth/me/notification-preferences", body: body)
            }
            guard scope == self.scope else { return }
            apply(echoed)
            inFlight = [:]
        } catch {
            guard scope == self.scope else { return }
            // The failed batch goes back to the saved values; anything changed since stays queued.
            inFlight = [:]
            if !(error is RequestScopeError), !(error is CancellationError) {
                let uncertain = Self.uncertain(error)
                notice = NotificationsNotice(
                    title: uncertain ? "Couldn't confirm your notification settings saved" : "Couldn't save notification settings",
                    message: uncertain
                        ? "The server didn't answer, so the change may or may not have saved. Refresh to see what's saved."
                        : error.localizedDescription,
                    offersRefresh: uncertain
                )
            }
        }
        saving = false
        flush(api)
    }

    private func patch(for batch: [PrefField: PrefValue]) -> MorePreferencesPatchBody {
        var patch = MorePreferencesPatch()
        if !mergesOmitted {
            // An older server replaces the whole object, so it gets back every key it sent, changed where edited.
            patch.categories = serverPrefs
            patch.emailDigestMinutes = serverWindow
        }
        for (field, value) in batch {
            switch (field, value) {
            case let (.enabled(key), .flag(on)):
                var pref = patch.categories[key] ?? MoreCategoryPref()
                pref.enabled = on
                patch.categories[key] = pref
            case let (.channel(key, channel), .flag(on)):
                var pref = patch.categories[key] ?? MoreCategoryPref()
                var channels = pref.channels ?? MoreChannelPrefs()
                switch channel {
                case .email: channels.email = on
                case .slack: channels.slack = on
                case .push: channels.push = on
                }
                pref.channels = channels
                patch.categories[key] = pref
            case let (.window, .minutes(minutes)):
                patch.emailDigestMinutes = minutes
            default:
                break
            }
        }
        return MorePreferencesPatchBody(preferences: patch)
    }
}

private enum MoreNotificationMeta {
    static func icon(_ category: String?) -> String {
        switch category {
        case "inbound_reply", "inbound_positive_reply": return "arrowshape.turn.up.left.fill"
        case "inbound_out_of_office": return "moon.zzz.fill"
        case "health_bounce": return "arrow.uturn.left.circle.fill"
        case "health_complaint": return "flag.fill"
        case "health_worker_downtime": return "bolt.slash.fill"
        case "health_domain_auth": return "checkmark.shield.fill"
        case "inbox_action_required": return "tray.full.fill"
        case "campaign_paused": return "pause.circle.fill"
        case "placement_alert": return "exclamationmark.triangle.fill"
        case "placement_finished": return "checkmark.seal.fill"
        case "security_new_signin": return "lock.shield.fill"
        case "billing_alert": return "creditcard.fill"
        case "team_activity": return "person.2.fill"
        default: return "bell.fill"
        }
    }

    static func tone(_ category: String?) -> Tone {
        switch category {
        case "inbound_reply", "inbound_positive_reply", "placement_finished": return .emerald
        case "inbound_out_of_office": return .slate
        case "health_bounce", "health_complaint", "health_domain_auth", "inbox_action_required",
             "campaign_paused", "placement_alert": return .rose
        case "health_worker_downtime": return .amber
        case "security_new_signin": return .indigo
        case "billing_alert": return .orange
        default: return .sky
        }
    }

    static func label(_ key: String) -> String {
        switch key {
        case "inbound_positive_reply": return "Positive replies"
        case "inbound_reply": return "All replies"
        case "inbound_out_of_office": return "Out of office"
        case "health_bounce": return "Bounces"
        case "health_complaint": return "Spam complaints"
        case "health_worker_downtime": return "Worker downtime"
        case "inbox_action_required": return "Mail that needs action"
        case "health_domain_auth": return "Domain authentication failing"
        case "campaign_paused": return "Campaign auto-paused"
        case "placement_alert": return "Placement monitor alerts"
        case "placement_finished": return "Placement test finished"
        case "security_new_signin": return "New sign-ins"
        case "billing_alert": return "Trial and billing"
        case "team_activity": return "Teammate joined"
        default:
            let pretty = key.replacingOccurrences(of: "_", with: " ")
            return pretty.prefix(1).uppercased() + pretty.dropFirst()
        }
    }

    static func caption(_ key: String) -> String? {
        switch key {
        case "inbound_positive_reply": return "A contact answers your outreach with interest"
        case "inbound_reply": return "Every reply a person writes to your outreach, positive ones included. Auto-replies have their own setting"
        case "inbound_out_of_office": return "Auto-replies detected on your sends"
        case "health_bounce": return "A campaign starts bouncing"
        case "health_complaint": return "A recipient marks your mail as spam"
        case "health_worker_downtime": return "A sending worker stops responding"
        case "inbox_action_required": return "A mailbox got automated mail someone has to act on, like a failed payment"
        case "health_domain_auth": return "A sending domain lost its SPF or DMARC record"
        case "campaign_paused": return "A guardrail stopped a campaign"
        case "placement_alert": return "A scheduled placement test came back below its threshold"
        case "placement_finished": return "A placement test you started has its verdict"
        case "security_new_signin": return "Your account signs in from a new device"
        case "billing_alert": return "Your trial is ending or the workspace was paused"
        case "team_activity": return "A new member accepted an invite"
        default: return nil
        }
    }

    static let knownGroups: [(title: String, keys: [String])] = [
        ("Inbound", ["inbound_positive_reply", "inbound_reply", "inbound_out_of_office"]),
        ("Health", ["health_bounce", "health_complaint", "health_worker_downtime", "inbox_action_required",
                    "health_domain_auth", "campaign_paused", "placement_alert", "placement_finished"]),
        ("Security", ["security_new_signin"]),
        ("Billing", ["billing_alert"]),
        ("Team", ["team_activity"]),
    ]

    // Bundling-window presets in minutes; the server's bounds decide which are offered.
    static let windowOptions: [(minutes: Int, label: String, caption: String)] = [
        (30, "Every 30 minutes", "The fastest option. Skips anything you already read."),
        (60, "Every hour", "At most one bundled email per hour."),
        (180, "Every 3 hours", "A few bundles across a working day."),
        (360, "Every 6 hours", "Morning, afternoon, evening."),
        (720, "Every 12 hours", "Twice a day at most."),
        (1440, "Once a day", "One daily summary of everything unread."),
    ]

    static func windowLabel(_ minutes: Int) -> String {
        if let match = windowOptions.first(where: { $0.minutes == minutes }) {
            return match.label
        }
        if minutes % 60 == 0 {
            return "Every \(minutes / 60) hours"
        }
        return "Every \(minutes) minutes"
    }

    static func windowCaption(_ minutes: Int) -> String {
        windowOptions.first(where: { $0.minutes == minutes })?.caption
            ?? "Bundles everything unread into one email per window."
    }
}

/// Everything Warmbly told you, grouped by day with the unread ones marked, and
/// what it may tell you and where, as switches.
struct NotificationsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = MoreNotificationsStore()
    @State private var tab = Tab.feed
    @Namespace private var tabSpace

    private enum Tab: String, CaseIterable {
        case feed = "Inbox"
        case preferences = "Preferences"
    }

    /// The account, sign-in, server and access every read here belongs to.
    private var bindKey: String {
        [
            env.session.phase == .loggedOut ? "out" : "in",
            env.session.shellIdentity,
            String(env.session.clientPreviewSignIn),
            APIClient.originKey(),
        ].joined(separator: "|")
    }

    var body: some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) { tabSwitcher }
            .background(GroupedSurface.page)
            .navigationTitle("Notifications")
            .surfaceTitleDisplayMode()
            .toolbarBackground(GroupedSurface.page, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if tab == .feed, store.feedLoaded, store.hasUnread {
                        if store.markingAll {
                            ProgressView()
                                .accessibilityLabel("Marking all read")
                        } else {
                            Button("Read all") {
                                Task { await store.markAllRead(env.api) }
                            }
                        }
                    }
                }
            }
            .task(id: bindKey) {
                #if DEBUG
                if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_NOTIFICATIONS"] == "preferences" { tab = .preferences }
                #endif
                let scope = await NotificationScope.current(env)
                guard !Task.isCancelled else { return }
                store.bind(scope, shell: bindKey, api: env.api)
                await PushManager.shared.refreshAuthorization()
            }
            .onChange(of: env.realtime.pulse(for: .notifications)) {
                store.requestFeed(env.api)
            }
            .onChange(of: scenePhase) { _, phase in
                // Back from iOS Settings: the push permission shown matches the device again.
                guard phase == .active else { return }
                Task { await PushManager.shared.refreshAuthorization() }
            }
            .alert(
                store.notice?.title ?? "",
                isPresented: Binding(
                    get: { store.notice != nil },
                    set: { if !$0 { store.notice = nil } }
                ),
                presenting: store.notice
            ) { notice in
                if notice.offersRefresh {
                    Button("Refresh") { Task { await refreshAll() } }
                }
                Button("OK", role: .cancel) {}
            } message: { notice in
                Text(notice.message)
            }
    }

    private func refreshAll() async {
        await store.reloadFeed(env.api)
        await store.loadPreferences(env.api)
    }

    /// Pull to refresh reads only the tab on screen.
    private func refreshTab() async {
        switch tab {
        case .feed:
            await store.reloadFeed(env.api)
        case .preferences:
            await store.loadPreferences(env.api)
            await PushManager.shared.refreshAuthorization()
        }
    }

    private var tabSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { option in
                Button {
                    withAnimation(.snappy) { tab = option }
                } label: {
                    HStack(spacing: 6) {
                        Text(option.rawValue)
                            .font(.system(size: 14.5, weight: tab == option ? .semibold : .medium))
                        if option == .feed, let unread = store.unread, unread > 0 {
                            Text(unread > 99 ? "99+" : "\(unread)")
                                .font(.system(size: 11.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(WTheme.negative, in: Capsule())
                                .contentTransition(.numericText())
                        }
                    }
                    .foregroundStyle(tab == option ? WTheme.ink : WTheme.inkSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 34)
                    .background {
                        if tab == option {
                            Capsule()
                                .fill(GroupedSurface.card)
                                .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
                                .matchedGeometryEffect(id: "tab", in: tabSpace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tabAccessibilityLabel(option))
                .accessibilityAddTraits(tab == option ? .isSelected : [])
            }
        }
        .padding(3)
        .background(WTheme.fill, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(GroupedSurface.page)
        .sensoryFeedback(.selection, trigger: tab)
    }

    private func tabAccessibilityLabel(_ option: Tab) -> String {
        guard option == .feed, let unread = store.unread, unread > 0 else { return option.rawValue }
        return "\(option.rawValue), \(unread) unread"
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .feed:
            if !store.feedLoaded, let message = store.feedError {
                VStack(spacing: 0) {
                    filterPicker.padding(.horizontal, 16).padding(.top, 8)
                    ErrorStateView(title: "Couldn't load notifications", message: message) {
                        await store.reloadFeed(env.api)
                    }
                }
            } else if !store.feedLoaded {
                VStack(spacing: 0) {
                    filterPicker.padding(.horizontal, 16).padding(.top, 8)
                    SkeletonRows()
                }
            } else {
                scroller { feed }
            }
        case .preferences:
            if !store.prefsLoaded, let message = store.prefsError {
                ErrorStateView(title: "Couldn't load your notification settings", message: message) {
                    await store.loadPreferences(env.api)
                }
            } else if !store.prefsLoaded {
                SkeletonRows()
            } else {
                scroller { preferences }
            }
        }
    }

    private func scroller<Inner: View>(@ViewBuilder _ inner: () -> Inner) -> some View {
        ScrollView {
            inner()
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 120)
                .transition(.opacity)
        }
        .scrollIndicators(.hidden)
        .refreshable { await refreshTab() }
        .readableMargins()
    }

    // MARK: Feed

    private var filterPicker: some View {
        Picker("Show", selection: Binding(
            get: { store.filter },
            set: { store.select($0, api: env.api) }
        )) {
            ForEach(MoreNotificationsStore.Filter.allCases) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .pickerStyle(.segmented)
    }

    private var dayGroups: [(title: String, items: [UserNotification])] {
        let calendar = Calendar.current
        var groups: [(title: String, items: [UserNotification])] = []
        for item in store.items {
            let date = item.createdAt ?? .distantPast
            let title: String
            if calendar.isDateInToday(date) {
                title = "Today"
            } else if calendar.isDateInYesterday(date) {
                title = "Yesterday"
            } else if let week = calendar.date(byAdding: .day, value: -7, to: .now), date > week {
                title = "This week"
            } else {
                title = "Earlier"
            }
            if groups.last?.title == title {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append((title, [item]))
            }
        }
        return groups
    }

    @ViewBuilder
    private var feed: some View {
        VStack(alignment: .leading, spacing: 18) {
            filterPicker
            if let error = store.feedError {
                // Rows from the last good read stay; this says they may be behind.
                Label("Couldn't refresh: \(error)", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if store.items.isEmpty {
                SettingsHero(
                    symbol: "bell.badge.fill",
                    color: SettingsPalette.notifications,
                    title: store.filter == .unread ? "All caught up" : "Nothing here yet",
                    subtitle: store.filter == .unread
                        ? "Nothing unread. Replies, deliverability alerts and sign-in notices land here."
                        : "Replies, deliverability alerts and sign-in notices land here."
                )
                .padding(.top, 40)
            } else {
                VStack(alignment: .leading, spacing: 26) {
                    ForEach(dayGroups, id: \.title) { group in
                        SettingsSection(group.title, dividerLeading: 62) {
                            ForEach(group.items) { item in
                                feedRow(item)
                            }
                        }
                    }
                    if store.items.count >= 50 {
                        Text("Showing the 50 most recent.")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkTertiary)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private func feedRow(_ item: UserNotification) -> some View {
        let tone = MoreNotificationMeta.tone(item.category)
        let hasLink = !(item.link ?? "").isEmpty
        return Button {
            // Marked read once the server agrees; a failure is said even if the link opened.
            if item.isUnread { Task { await store.markRead(item, api: env.api) } }
            // Opens where the row leads, in the workspace the row names; the router asks before any switch.
            if let link = item.link, !link.isEmpty {
                router.open(link: link, userID: item.userID, orgID: item.organizationID)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                SettingsIcon(symbol: MoreNotificationMeta.icon(item.category), color: tone.color, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.title ?? "Notification")
                            .font(.system(size: 15.5, weight: item.isUnread ? .semibold : .regular))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(3)
                        Spacer(minLength: 4)
                        if let created = item.createdAt {
                            HStack(spacing: 5) {
                                Text(WFormat.ago(created))
                                    .font(.system(size: 13))
                                    .monospacedDigit()
                                    .foregroundStyle(item.isUnread ? WTheme.accent : WTheme.inkTertiary)
                                if store.marking.contains(item.id) {
                                    ProgressView().controlSize(.mini)
                                } else if item.isUnread {
                                    Circle().fill(WTheme.accent).frame(width: 8, height: 8)
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                        }
                    }
                    if let body = item.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .animation(.snappy, value: item.isUnread)
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.isUnread ? "Unread" : "")
        .accessibilityHint(hasLink ? "Opens it and marks it read" : (item.isUnread ? "Marks it read" : ""))
        .contextMenu {
            if item.isUnread {
                Button("Mark as read", systemImage: "envelope.open") {
                    Task { await store.markRead(item, api: env.api) }
                }
            }
        }
    }

    // MARK: Preferences

    private var extraKeys: [String] {
        let known = Set(MoreNotificationMeta.knownGroups.flatMap(\.keys))
        return store.serverPrefs.keys.filter { !known.contains($0) }.sorted()
    }

    private var pushSubtitle: String {
        let base = "The first alert right away, a burst as one summary"
        switch PushManager.shared.authorization {
        case .denied: return "Saved for your account. iOS has notifications off for Warmbly on this device"
        case .notDetermined: return "\(base). This device hasn't allowed notifications yet"
        default: return base
        }
    }

    private func mixedNote(_ channel: NotificationChannel, _ subtitle: String) -> String {
        store.channelState(channel) == .mixed ? "On for some alerts. \(subtitle)" : subtitle
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 28) {
            if store.hasUnsavedChanges || store.prefsError != nil {
                HStack(spacing: 8) {
                    if store.hasUnsavedChanges {
                        ProgressView().controlSize(.small)
                        Text("Saving changes…")
                    } else if let error = store.prefsError {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("Couldn't refresh: \(error)")
                    }
                }
                .font(.footnote)
                .foregroundStyle(WTheme.inkSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            SettingsSection("Delivered to", footer: "Each channel applies to every kind of alert you keep on below.") {
                SettingsRow(
                    icon: "app.badge.fill", color: WTheme.accent, title: "In the app",
                    value: "Always", accessory: .none
                )
                SettingsToggleRow(
                    icon: "iphone.radiowaves.left.and.right", color: SettingsPalette.notifications, title: "Push",
                    subtitle: mixedNote(.push, pushSubtitle),
                    isOn: channelBinding(.push)
                )
                if PushManager.shared.authorization == .denied {
                    Button {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        SettingsRow(icon: "gearshape.fill", color: SettingsPalette.profile, title: "Turn on in iOS Settings", accessory: .external)
                    }
                    .buttonStyle(MoreRowPressStyle())
                }
                SettingsToggleRow(
                    icon: "envelope.fill", color: SettingsPalette.templates, title: "Email",
                    subtitle: mixedNote(.email, "Bundled, and never for alerts you already read"),
                    isOn: channelBinding(.email)
                )
                SettingsToggleRow(
                    icon: "number", color: SettingsPalette.members, title: "Slack",
                    subtitle: mixedNote(.slack, IntegrationAccess.canRead(env.session)
                        ? "To the channel chosen in Warmbly for Slack, and to you once your Slack account is linked"
                        : "To you once your Slack account is linked"),
                    isOn: channelBinding(.slack)
                )
                if IntegrationAccess.canRead(env.session) {
                    NavigationLink { IntegrationSlackView() } label: {
                        SettingsRow(icon: "slider.horizontal.3", color: SettingsPalette.members, title: "Slack channel and routing")
                    }
                    .buttonStyle(MoreRowPressStyle())
                }
                // Restricted members are refused every Slack route, so nothing is offered that would fail.
                if env.session.restricted {
                    SettingsRow(icon: "link", color: SettingsPalette.members, title: "Your Slack account",
                                subtitle: "Not available with limited access in this workspace", accessory: .none)
                } else {
                    NavigationLink { IntegrationSlackPersonalView() } label: {
                        SettingsRow(icon: "link", color: SettingsPalette.members, title: "Your Slack account",
                                    subtitle: "Link, DMs and unlinking for this workspace")
                    }
                    .buttonStyle(MoreRowPressStyle())
                }
            }

            ForEach(MoreNotificationMeta.knownGroups, id: \.title) { group in
                let present = group.keys.filter { store.serverPrefs[$0] != nil }
                if !present.isEmpty {
                    SettingsSection(group.title) {
                        ForEach(present, id: \.self) { key in
                            preferenceRow(key)
                        }
                    }
                }
            }
            if !extraKeys.isEmpty {
                SettingsSection("Other") {
                    ForEach(extraKeys, id: \.self) { key in
                        preferenceRow(key)
                    }
                }
            }

            SettingsSection(
                "Email bundling",
                footer: "\(MoreNotificationMeta.windowCaption(store.emailWindow)) Sign-in alerts always send right away."
            ) {
                Menu {
                    Picker("Bundling window", selection: windowBinding) {
                        ForEach(windowChoices, id: \.self) { minutes in
                            Text(MoreNotificationMeta.windowLabel(minutes)).tag(minutes)
                        }
                    }
                } label: {
                    SettingsRow(
                        icon: "tray.full.fill", color: SettingsPalette.templates, title: "Send at most",
                        value: MoreNotificationMeta.windowLabel(store.emailWindow).replacingOccurrences(of: "Every ", with: "every "),
                        accessory: .menu
                    )
                }
                .buttonStyle(MoreRowPressStyle())
                .accessibilityLabel("Send at most \(MoreNotificationMeta.windowLabel(store.emailWindow).lowercased())")
            }
        }
    }

    private func preferenceRow(_ key: String) -> some View {
        SettingsToggleRow(
            icon: MoreNotificationMeta.icon(key),
            color: MoreNotificationMeta.tone(key).color,
            title: MoreNotificationMeta.label(key),
            subtitle: MoreNotificationMeta.caption(key),
            isOn: Binding(
                get: { store.enabled(key) },
                set: { store.setEnabled(key, $0, api: env.api) }
            )
        )
    }

    // Presets inside the server's bounds, plus the saved value when it matches none (a custom window from the web).
    private var windowChoices: [Int] {
        var choices = MoreNotificationMeta.windowOptions.map(\.minutes).filter { $0 >= store.windowMin && $0 <= store.windowMax }
        if !choices.contains(store.emailWindow) {
            choices.append(store.emailWindow)
            choices.sort()
        }
        return choices
    }

    private var windowBinding: Binding<Int> {
        Binding(
            get: { store.emailWindow },
            set: { store.setEmailWindow($0, api: env.api) }
        )
    }

    private func channelBinding(_ channel: NotificationChannel) -> Binding<Bool> {
        Binding(
            get: { store.channelState(channel) == .on },
            set: { store.setChannel(channel, $0, api: env.api) }
        )
    }
}
