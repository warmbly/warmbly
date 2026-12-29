import SwiftUI

/// One Slack setting a member can change. A change touches exactly this field of the latest settings.
enum IntegrationSlackField: Equatable, Sendable {
    case assistantDisabled
    case assistantDMOnly
    case inboxChannel
    case inboxScope
    case channel
    case route(String)

    /// The stored value, normalized so an absent key reads like its default.
    func read(_ settings: WorkspaceDocument) -> String {
        switch self {
        case .assistantDisabled: settings.flag("assistant_disabled") ? "true" : "false"
        case .assistantDMOnly: settings.flag("assistant_dm_only") ? "true" : "false"
        case .inboxChannel: settings.text("inbox_channel").trimmedField
        case .inboxScope: settings.text("inbox_scope") == "all" ? "all" : "replies"
        case .channel: settings.text("channel").trimmedField
        case .route(let key): settings.object("routes").text(key).trimmedField
        }
    }

    /// `settings` with only this field set to `value`; every other key, known or not, is kept.
    func write(_ value: String, into settings: WorkspaceDocument) -> WorkspaceDocument {
        var next = settings
        switch self {
        case .assistantDisabled: next["assistant_disabled"] = .bool(value == "true")
        case .assistantDMOnly: next["assistant_dm_only"] = .bool(value == "true")
        case .inboxChannel: next["inbox_channel"] = .string(value)
        case .inboxScope: next["inbox_scope"] = .string(value)
        case .channel: next["channel"] = .string(value)
        case .route(let key):
            var routes = settings.object("routes")
            routes[key] = value.isEmpty ? nil : .string(value)
            next["routes"] = .object(routes)
        }
        return next
    }

    var name: String {
        switch self {
        case .assistantDisabled: "Assistant"
        case .assistantDMOnly: "Only in DMs"
        case .inboxChannel: "Inbox channel"
        case .inboxScope: "Inbox posts"
        case .channel: "Default channel"
        case .route(let key): IntegrationSlackCategories.label(key)
        }
    }

    var isChannel: Bool {
        switch self {
        case .inboxChannel, .channel, .route: true
        default: false
        }
    }
}

/// A change as the member reviewed it: the value they saw, and the one they chose.
struct IntegrationSlackChange: Equatable, Sendable {
    let field: IntegrationSlackField
    let reviewed: String
    let value: String
}

/// Notification categories, mirroring NOTIFICATION_CATEGORY_GROUPS on the web.
enum IntegrationSlackCategories {
    static let groups: [(String, [(String, String)])] = [
        ("Inbound activity", [("inbound_positive_reply", "Positive reply"), ("inbound_reply", "Reply received"),
                              ("inbound_out_of_office", "Out-of-office detected")]),
        ("Health", [("health_bounce", "Bounce detected"), ("health_complaint", "Spam complaint"),
                    ("health_worker_downtime", "Worker downtime"), ("inbox_action_required", "Mail that needs action"),
                    ("health_domain_auth", "Domain authentication failing"), ("campaign_paused", "Campaign auto-paused"),
                    ("placement_alert", "Placement monitor alert"), ("placement_finished", "Placement test finished")]),
        ("Security", [("security_new_signin", "New sign-in")]),
        ("Billing", [("billing_alert", "Trial and billing alerts")]),
        ("Team", [("team_activity", "Teammate joined your workspace")])
    ]

    static let known: Set<String> = Set(groups.flatMap { $0.1.map(\.0) })

    static func label(_ key: String) -> String {
        for (_, categories) in groups { if let hit = categories.first(where: { $0.0 == key }) { return hit.1 } }
        return key.workspaceLabel
    }
}

/// A channel the picker showed, for naming a saved channel id.
struct IntegrationSlackChannel: Equatable, Sendable {
    let id: String
    let name: String
    let isPrivate: Bool
    let isMember: Bool

    init(_ row: WorkspaceDocument) {
        id = row.recordID
        name = row.text("name")
        isPrivate = row.flag("is_private")
        isMember = row.flag("is_member")
    }
}

/// Who, where and against which Slack connection the settings on screen were read.
struct IntegrationSlackBinding: Equatable, Sendable {
    let userID: String
    let orgID: String
    let identity: Int
    let server: String
    let connectionID: String
    let teamID: String
}

/// Slack settings, changed one field at a time against a fresh read; refused if that field moved since review.
@MainActor @Observable
final class IntegrationSlackSettingsStore {
    private(set) var binding: IntegrationSlackBinding?
    private(set) var settings: WorkspaceDocument = [:]
    private(set) var saving = false
    /// Channels seen by pickers for this binding only.
    private(set) var channels: [String: IntegrationSlackChannel] = [:]

    /// Takes the status a screen read, dropping everything from another connection, member or sign-in.
    func adopt(_ status: WorkspaceDocument, session: SessionStore, identity: Int) {
        let connection = status.object("connection")
        guard session.phase == .ready, let userID = session.user?.id, let orgID = session.currentOrgID, !connection.isEmpty else {
            clear()
            return
        }
        let next = IntegrationSlackBinding(userID: userID, orgID: orgID, identity: identity, server: APIClient.originKey(),
                                           connectionID: connection.recordID, teamID: connection.text("external_account_id"))
        if next != binding {
            channels = [:]
            binding = next
        }
        // A save in flight owns the next answer; a read that raced it does not roll it back.
        if !saving { settings = status.object("settings") }
    }

    func clear() {
        binding = nil
        settings = [:]
        channels = [:]
    }

    func remember(_ channel: IntegrationSlackChannel) {
        guard !channel.id.isEmpty else { return }
        channels[channel.id] = channel
    }

    /// How a saved channel reads: its name when a picker showed it, else the stored reference.
    func display(_ value: String, empty: String) -> String {
        guard !value.isEmpty else { return empty }
        if value.hasPrefix("#") { return value }
        return channels[value].map { "#" + $0.name } ?? value
    }

    /// Whether `session` is still the member, workspace, server and sign-in the settings were read for.
    func current(_ session: SessionStore, identity: Int) -> Bool {
        guard let binding else { return false }
        return session.phase == .ready && !session.isSwitchingOrganization
            && session.user?.id == binding.userID && session.currentOrgID == binding.orgID
            && identity == binding.identity && APIClient.originKey() == binding.server
    }

    private static let reread = WorkspaceIssue("You signed in again or the workspace changed since these settings loaded, so nothing was saved. Pull to refresh, then choose again.")

    /// Applies one reviewed change. Run it inside a `WorkspaceAction` so every request is bound to its owner.
    func commit(_ change: IntegrationSlackChange, api: APIClient, session: SessionStore) async throws {
        guard !saving else { throw WorkspaceIssue("Another Slack change is still saving. Try again once it finishes.") }
        guard let bound = binding else { throw WorkspaceIssue("The Slack settings aren't loaded yet. Pull to refresh, then try again.") }
        saving = true
        defer { saving = false }
        guard current(session, identity: await api.identity) else { throw Self.reread }
        guard IntegrationAccess.canWrite(session) else {
            throw WorkspaceIssue("Your role or this workspace's status no longer allows changing Slack settings, so nothing was saved.")
        }
        let fresh: WorkspaceValue = try await api.get("integrations/slack/status")
        try Task.checkCancellation()
        let status = fresh.record
        let connection = status.object("connection")
        guard binding == bound, current(session, identity: await api.identity), IntegrationAccess.canWrite(session) else {
            throw Self.reread
        }
        guard !connection.isEmpty, connection.recordID == bound.connectionID,
              connection.text("external_account_id") == bound.teamID else {
            throw WorkspaceIssue("Slack was reconnected or disconnected since this screen loaded, so nothing was saved. Review the settings again.")
        }
        let latest = status.object("settings")
        settings = latest
        let now = change.field.read(latest)
        guard now == change.reviewed else {
            let shown = change.field.isChannel ? display(now, empty: "off") : now
            throw WorkspaceIssue("\(change.field.name) was changed to \(shown) since you opened it, so nothing was saved. The screen now shows the current setting; choose again if you still want to change it.")
        }
        guard now != change.value else { return }
        let answer = try await api.change(.put, "integrations/slack/settings", change.field.write(change.value, into: latest))
        guard binding == bound else { return }
        let updated = answer.record
        settings = updated.isEmpty ? change.field.write(change.value, into: latest) : updated
    }
}

/// What a change does to future mail and notifications, and whether it needs the member's yes first.
enum IntegrationSlackImpact {
    /// The confirmation to show, or nil when the change only narrows what reaches Slack.
    @MainActor static func confirmation(_ change: IntegrationSlackChange, settings: WorkspaceDocument,
                                        store: IntegrationSlackSettingsStore) -> String? {
        let to = store.display(change.value, empty: "")
        var text: String
        switch change.field {
        case .assistantDisabled:
            guard change.value == "false" else { return nil }
            text = "Turn the assistant on? Linked members can ask it in Slack, and it acts with each member's Warmbly permissions."
        case .assistantDMOnly:
            guard change.value == "false" else { return nil }
            text = "Let the assistant answer in channels? Anyone in a channel it is in can read its answers there, not only in DMs."
        case .inboxScope:
            guard change.value == "all" else { return nil }
            text = "Post every inbound message to \(store.display(IntegrationSlackField.inboxChannel.read(settings), empty: "the inbox channel"))? Auto-replies, out-of-office and bounces post as well as human replies."
        case .inboxChannel:
            if change.value.isEmpty {
                text = "Turn off the inbox in Slack? New replies stop posting. Threads already posted stay in Slack."
            } else {
                let scope = IntegrationSlackField.inboxScope.read(settings) == "all" ? "Every inbound message" : "Human replies"
                text = (change.reviewed.isEmpty ? "Turn on the inbox in Slack? " : "Move the inbox to \(to)? ")
                    + "\(scope) from prospects will post to \(to), where anyone in the channel can read them and act on the thread."
            }
        case .channel:
            text = change.value.isEmpty
                ? "Clear the default channel? Categories without their own channel stop posting to Slack."
                : "Post workspace notifications to \(to)? Every category without its own channel posts there."
        case .route(let key):
            let name = IntegrationSlackCategories.label(key)
            if change.value.isEmpty {
                let fallback = IntegrationSlackField.channel.read(settings)
                text = fallback.isEmpty
                    ? "Send \(name) to the default channel? No default channel is set, so it stops posting to Slack."
                    : "Send \(name) to the default channel, \(store.display(fallback, empty: ""))?"
            } else {
                text = "Post \(name) notifications to \(to)?"
            }
        }
        if change.field.isChannel, let picked = store.channels[change.value], picked.isPrivate, !picked.isMember {
            text += " Warmbly isn't in this private channel yet. Invite @Warmbly to it, or nothing posts there."
        }
        return text
    }
}

/// Asks before a change that widens what reaches Slack, then runs it bound to where it was asked.
struct IntegrationSlackChanger {
    let store: IntegrationSlackSettingsStore
    let action: WorkspaceAction
    let session: SessionStore
    let api: APIClient
    let asked: Binding<WorkspaceAsk<IntegrationSlackChange>?>

    @MainActor func request(_ field: IntegrationSlackField, to value: String) {
        let change = IntegrationSlackChange(field: field, reviewed: field.read(store.settings), value: value)
        guard change.value != change.reviewed, !store.saving, !action.busy else { return }
        if let message = IntegrationSlackImpact.confirmation(change, settings: store.settings, store: store) {
            asked.wrappedValue = WorkspaceAsk(change, message: message, session: session)
        } else {
            run(change, in: session.currentOrgID)
        }
    }

    /// A late answer runs only for the same member, workspace and access, and only if it still says the same.
    @MainActor func confirm(_ ask: WorkspaceAsk<IntegrationSlackChange>) {
        asked.wrappedValue = nil
        guard ask.current(session) else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        guard ask.value.field.read(store.settings) == ask.value.reviewed,
              IntegrationSlackImpact.confirmation(ask.value, settings: store.settings, store: store) == ask.message else {
            action.error = "The Slack settings changed while you were asked, so nothing was saved. Review them and choose again."
            return
        }
        run(ask.value, in: ask.org)
    }

    @MainActor private func run(_ change: IntegrationSlackChange, in org: String?) {
        let store = store, api = api, session = session
        action.run({ try await store.commit(change, api: api, session: session) }, in: org)
    }
}

extension View {
    /// The confirmation an `IntegrationSlackChanger` opened, dropped when the member or their access changes.
    func slackChangeConfirmation(_ changer: IntegrationSlackChanger) -> some View {
        confirmationDialog(changer.asked.wrappedValue?.message ?? "", isPresented: Binding(
            get: { changer.asked.wrappedValue != nil },
            set: { if !$0 { changer.asked.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: changer.asked.wrappedValue) { ask in
            Button("Confirm") { changer.confirm(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: changer.session.shellIdentity) { changer.asked.wrappedValue = nil }
    }
}
