import SwiftUI
import UIKit
import UserNotifications
import os

/// A tapped push's destination; fields are optional for older servers. Never logged: the link can name a conversation.
struct PushTap: Sendable, Equatable {
    var userID: String?
    var organizationID: String?
    var link: String?
    /// How many items it covers; a digest names only its last item.
    var count: Int
    /// The server the app was set to when it was tapped.
    var origin: String
    var receivedAt: Date
}

/// APNs registration + device-token sync with the backend.
///
/// The OS permission prompt fires once after login; the resulting token is
/// POSTed to `auth/me/device-tokens` (an upsert, safe to repeat every launch)
/// for the sign-in that asked, and DELETEd at a deliberate sign-out while that
/// sign-in still holds, so a shared device stops receiving the previous
/// account's pushes. Batching lives server-side (first event pushes
/// immediately, the rest digest at the window edge), so the client stays
/// simple: register, unregister, mirror the unread badge.
@MainActor
@Observable
final class PushManager: NSObject {
    static let shared = PushManager()

    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    private var api: APIClient?
    private let log = Logger(subsystem: "com.warmbly.app", category: "push")

    /// The sign-in (`APIClient.identity`) a token from APNs is registered for; nil while none is live.
    @ObservationIgnored private var boundIdentity: Int?
    /// Bumped at every session start and end, so a start still resolving never binds a later sign-in.
    @ObservationIgnored private var generation = 0
    /// Receives tapped pushes once the app is ready to route them.
    @ObservationIgnored private var tapHandler: ((PushTap) -> Void)?
    /// A tap that arrived before anything could route it, as on a cold start; one at most.
    @ObservationIgnored private var heldTap: PushTap?
    /// The signed-in account's id, or nil while none is; a push or count for another account never reaches the badge.
    @ObservationIgnored private var currentAccount: (@MainActor () -> String?)?

    private var storedToken: String {
        get { UserDefaults.standard.string(forKey: "push.deviceToken") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "push.deviceToken") }
    }

    /// Debug builds carry the sandbox aps-environment; the backend routes the
    /// token to the matching APNs host.
    private var apnsEnvironment: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }

    func configure(api: APIClient) {
        self.api = api
    }

    /// Call once a session is live: asks for permission (first time only) and
    /// (re)registers with APNs. Server-side registration is an upsert.
    func sessionReady() {
        generation += 1
        let started = generation
        Task {
            guard let api else { return }
            let identity = await api.identity
            // Ended, or another session started, while the identity was read.
            guard started == generation, await api.hasToken, started == generation else { return }
            boundIdentity = identity
            await requestAndRegister()
        }
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func requestAndRegister() async {
        #if DEBUG
        // Scripted simulator runs have no one to answer the permission prompt.
        if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_TOKEN"] != nil { return }
        #endif
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined {
            let granted = (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) ?? false
            status = granted ? .authorized : .denied
        }
        authorization = status
        // A sign-out while the prompt was open: nothing is registered for the session that ended.
        guard boundIdentity != nil else { return }
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// Before a deliberate sign-out, asks the server to forget this device for `identity`; bounded, never blocks the sign-out.
    func unregister(identity: Int) async {
        generation += 1
        boundIdentity = nil
        let token = storedToken
        guard !token.isEmpty, let api else { return }
        let removal = Task {
            try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(nil) {
                    let _: MoreOkResponse = try await api.delete("auth/me/device-tokens/\(token)")
                }
            }
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(4))
            removal.cancel()
        }
        if case let .failure(error) = await removal.result, !(error is CancellationError) {
            // The request names the token, so nothing about it is logged.
            log.info("Device token not removed at sign-out")
        }
        deadline.cancel()
    }

    /// Any sign-out: stops registering for that sign-in and clears its notifications and badge, without asking an ended session.
    func sessionEnded() {
        generation += 1
        boundIdentity = nil
        heldTap = nil
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0, withCompletionHandler: nil)
    }

    /// Mirror the server-tracked unread feed count onto the app icon, only while an account is signed in.
    func setBadge(_ count: Int) {
        guard currentAccount?() != nil else { return }
        UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
    }

    /// The same, for a count read for `userID`; one read for an account that is no longer signed in is ignored.
    func setBadge(_ count: Int, for userID: String) {
        guard let account = currentAccount?(), account == userID else { return }
        UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
    }

    /// Supplies the signed-in account; set once by the router.
    func bindAccount(_ provider: @escaping @MainActor () -> String?) {
        currentAccount = provider
    }

    /// Whether a foreground push may set the badge: only one for the signed-in account, or one naming nobody.
    fileprivate func mayBadge(forUser userID: String?) -> Bool {
        guard let account = currentAccount?() else { return false }
        return userID == nil || userID == account
    }

    // MARK: Taps

    /// Where tapped pushes go; one that arrived before this is handed over now.
    func onTap(_ handler: @escaping (PushTap) -> Void) {
        tapHandler = handler
        if let held = heldTap {
            heldTap = nil
            handler(held)
        }
    }

    fileprivate func didTap(_ tap: PushTap) {
        if let tapHandler { tapHandler(tap) } else { heldTap = tap }
    }

    // MARK: AppDelegate entry points

    func didRegister(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        storedToken = token
        // A callback that lands after a sign-out, or for a session not yet bound, registers nobody.
        guard let api, let identity = boundIdentity else { return }
        let environment = apnsEnvironment
        Task {
            struct Body: Encodable {
                let token: String
                let platform: String
                let environment: String
            }
            // Sent only under the sign-in it was asked for, and never inside some action's workspace.
            try? await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(nil) {
                    let _: MoreOkResponse = try await api.post(
                        "auth/me/device-tokens",
                        body: Body(token: token, platform: "ios", environment: environment)
                    )
                }
            }
        }
    }

    func didFailToRegister(_ error: Error) {
        log.warning("APNs registration failed: \(error.localizedDescription, privacy: .private)")
    }
}

extension PushManager: UNUserNotificationCenterDelegate {
    /// Foreground pushes stay quiet — realtime already updates the feed and
    /// badge counts in-app; only the icon badge is applied.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let raw = notification.request.content.userInfo["user_id"] as? String
        let userID = raw.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let handler = UncheckedCompletion(completionHandler)
        Task { @MainActor in
            handler.call(PushManager.shared.mayBadge(forUser: userID) ? [.badge] : [])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Only opening the notification routes; a dismissal or another action does nothing.
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        let info = response.notification.request.content.userInfo
        func text(_ key: String) -> String? {
            guard let value = info[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let userID = text("user_id")
        let organizationID = text("organization_id")
        let link = text("link")
        let count = (info["count"] as? Int) ?? (info["count"] as? NSNumber)?.intValue ?? 1
        // The wait for a session counts from the tap, not from delivery.
        Task { @MainActor in
            PushManager.shared.didTap(PushTap(userID: userID, organizationID: organizationID, link: link, count: count,
                                              origin: APIClient.originKey(), receivedAt: .now))
        }
        completionHandler()
    }
}

/// Carries the system's presentation callback onto the main actor; it is called exactly once.
private struct UncheckedCompletion: @unchecked Sendable {
    let body: (UNNotificationPresentationOptions) -> Void
    init(_ body: @escaping (UNNotificationPresentationOptions) -> Void) { self.body = body }
    func call(_ options: UNNotificationPresentationOptions) { body(options) }
}

/// Bridges the UIKit launch + APNs callbacks into PushManager.
final class PushAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = PushManager.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushManager.shared.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.didFailToRegister(error) }
    }
}
