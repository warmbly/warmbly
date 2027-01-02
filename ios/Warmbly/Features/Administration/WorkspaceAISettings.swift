import SwiftUI

/// The member, workspace, sign-in, server and role one `organization/current` answer belongs to.
struct WorkspaceSettingsScope: Equatable, Sendable {
    let request: UniboxActionScope
    let shell: String

    var orgID: String { request.owner.orgID }

    /// The scope on screen now; nil while no workspace is open or it moved during the read.
    @MainActor
    static func current(_ env: AppEnvironment) async -> WorkspaceSettingsScope? {
        let shell = env.session.shellIdentity
        guard let request = await UniboxActionScope.current(env), shell == env.session.shellIdentity else { return nil }
        return WorkspaceSettingsScope(request: request, shell: shell)
    }

    @MainActor
    func isCurrent(_ env: AppEnvironment) async -> Bool {
        guard shell == env.session.shellIdentity, await request.isCurrent(env) else { return false }
        return shell == env.session.shellIdentity
    }
}

/// `organization/current` for one screen: newest read wins, reads overlapping a write drop, writes never overlap, scope-bound.
@MainActor @Observable
final class WorkspaceSettingsModel {
    private(set) var org: WorkspaceDocument?
    private(set) var scope: WorkspaceSettingsScope?
    private(set) var issue: String?
    /// The field whose write is on the wire.
    private(set) var saving: String?
    /// A field whose last write had no clear answer, until a later read settles it.
    private(set) var unconfirmed: String?
    @ObservationIgnored private var readSerial = 0
    @ObservationIgnored private var writeEpoch = 0

    var loading: Bool { org == nil && issue == nil }

    /// A boolean the server sent for `key`; nil when it is missing (an older server) or not a boolean.
    func bool(_ key: String) -> Bool? {
        if case .bool(let value)? = org?[key] { return value }
        return nil
    }

    func load(_ env: AppEnvironment) async {
        _ = await read(env)
    }

    /// Reads again and returns the answer only when this read is the one now stored; nil keeps whatever was shown.
    func read(_ env: AppEnvironment) async -> WorkspaceDocument? {
        readSerial += 1
        let serial = readSerial
        let epoch = writeEpoch
        guard let here = await WorkspaceSettingsScope.current(env), serial == readSerial else { return nil }
        if scope != here {
            // The last answer is kept only for the scope it was read in.
            org = nil
            issue = nil
            unconfirmed = nil
            scope = here
        }
        do {
            let value: WorkspaceValue = try await here.request.run { try await env.api.get("organization/current") }
            guard serial == readSerial, epoch == writeEpoch, saving == nil, scope == here,
                  await here.isCurrent(env), serial == readSerial, scope == here else { return nil }
            let record = value.record
            guard Self.sameID(record, here.orgID) else {
                issue = "The server answered for another workspace, so nothing is shown. Try again."
                return nil
            }
            org = record
            issue = nil
            unconfirmed = nil
            return record
        } catch is CancellationError {
            return nil
        } catch {
            guard serial == readSerial, scope == here, await here.isCurrent(env), scope == here else { return nil }
            issue = error.localizedDescription
            return nil
        }
    }

    /// The answer names this workspace; an absent ID never matches.
    private static func sameID(_ record: WorkspaceDocument, _ orgID: String) -> Bool {
        let id = record.recordID
        return !id.isEmpty && id.lowercased() == orgID.lowercased()
    }

    /// Saves one field the member reviewed as `shown` in `reviewed`, then reads again; nothing is sent when either moved.
    func write(_ key: String, _ value: WorkspaceValue, shown: WorkspaceValue?, reviewed: WorkspaceSettingsScope,
               env: AppEnvironment) async throws {
        guard saving == nil else { throw WorkspaceIssue("Another setting is still saving, so nothing was sent. Try again when it finishes.") }
        guard env.session.canAct(.manageSettings), !env.session.restricted else {
            throw WorkspaceIssue("You can't change workspace settings here right now, so nothing was sent.")
        }
        guard scope == reviewed, org?[key] == shown, await reviewed.isCurrent(env), scope == reviewed,
              org?[key] == shown, saving == nil else {
            throw WorkspaceIssue("This setting changed before it was saved, so nothing was sent. Check it and try again.")
        }
        saving = key
        writeEpoch += 1
        var failure: Error?
        do {
            let answer = try await reviewed.request.run {
                try await env.api.change(.patch, "organization/current", [key: value])
            }
            if answer.record[key] == value, Self.sameID(answer.record, reviewed.orgID), scope == reviewed {
                org?[key] = value
            } else {
                unconfirmed = key
                failure = WorkspaceIssue("The server's answer didn't confirm the change. The setting shows what the server reports now.")
            }
        } catch {
            switch WorkspaceWriteFailure(error) {
            case .refused:
                failure = error
            case .unconfirmed:
                unconfirmed = key
                failure = error is CancellationError ? error : WorkspaceIssue("Warmbly couldn't confirm whether the change was saved. The setting shows what the server reports now; it was not sent again.")
            }
        }
        saving = nil
        writeEpoch += 1
        if scope == reviewed, !Task.isCancelled { await load(env) }
        if let failure { throw failure }
    }
}

/// Whether a failed write was refused before it could land, or may have landed and needs a read to settle.
enum WorkspaceWriteFailure: Equatable {
    case refused, unconfirmed

    init(_ error: Error) {
        switch error {
        // A timeout or a closed request may still have been applied.
        case let APIError.server(status, _) where status == 408 || status == 499: self = .unconfirmed
        case let APIError.server(status, _) where (400..<500).contains(status): self = .refused
        case APIError.unauthorized, APIError.rateLimited, APIError.notConfigured: self = .refused
        // Raised before anything is sent; a sign-in, server or workspace change can also end a request already sent.
        case RequestScopeError.workspaceSwitching, RequestScopeError.workspaceUnconfirmed,
             RequestScopeError.workspaceUnavailable, RequestScopeError.busy: self = .refused
        default: self = .unconfirmed
        }
    }
}

/// What turning AI on costs here, from `auth/config` `billing_enabled`; never asserts free or charged when unread.
enum WorkspaceAICost {
    /// The dashboard's estimate per reply the inbox agent handles (`AI_ESTIMATE_USD.inboxAgentThread`).
    static let inboxAgentReply = "$0.05"

    static func inboxAgent(_ metered: Bool?) -> String? {
        switch metered {
        case true?:
            "Paid feature. Each reply it drafts uses about \(inboxAgentReply) of the workspace's existing AI balance. Nothing is bought: when the balance runs out, it stops drafting. Skipped replies are not charged."
        case false?:
            nil
        case nil:
            "Warmbly couldn't check whether this server charges for AI. Where it does, each reply drafted uses about \(inboxAgentReply) of the workspace's existing AI balance and nothing is bought."
        }
    }

    /// Said where AI is known not to be metered; the configured model can still cost the server's operator.
    static let unmetered = "This server doesn't charge AI to a workspace balance, though the model it uses may cost its operator."

    /// A lowercase cost clause stated plainly when metered, qualified when unknown, and nil when known unmetered.
    static func charge(_ metered: Bool?, _ clause: String) -> String? {
        switch metered {
        case true?: clause.prefix(1).uppercased() + clause.dropFirst()
        case false?: nil
        case nil: "If this server charges for AI, " + clause
        }
    }

    /// `charge`, or `unmetered` where the meter is known off, for confirmations that must keep a cost line.
    static func confirm(_ metered: Bool?, _ clause: String) -> String {
        charge(metered, clause) ?? unmetered
    }

    /// The `charged_usd`/`balance_usd` an answer reported; nothing where AI is known unmetered.
    static func reported(_ metered: Bool?, charged: Double?, balance: Double?) -> [String] {
        guard metered != false, let charged else { return [] }
        var parts = [charged > 0 ? "Charged \(WFormat.usd(charged, precise: true))" : "Nothing charged"]
        if charged > 0, let balance { parts.append("\(WFormat.usd(balance)) AI balance left") }
        return parts
    }

    /// The heading over an AI writing menu; `rewritesNeedText` adds the HTML body limit.
    static func menuHeader(_ metered: Bool?, rewritesNeedText: Bool) -> String {
        let cost = switch metered {
        case true?: "Uses the workspace AI balance"
        case false?: "AI writing"
        case nil: "May use the workspace AI balance"
        }
        return rewritesNeedText ? cost + ". Rewrites need plain text" : cost
    }

    /// Joins a sentence and an optional cost sentence.
    static func join(_ text: String, _ cost: String?) -> String {
        guard let cost else { return text }
        return text + " " + cost
    }
}

/// The workspace's inbox agent switch, the same control on Workspace settings and Inbox tools.
struct InboxAgentSetting: View {
    @Environment(AppEnvironment.self) private var env
    let model: WorkspaceSettingsModel
    let action: WorkspaceAction
    @State private var asking: Ask?

    static let key = "inbox_agent_enabled"

    /// The value and scope the confirmation was opened over; only that is ever sent.
    private struct Ask: Identifiable {
        let id = UUID()
        let scope: WorkspaceSettingsScope
        let shown: WorkspaceValue?
    }

    private var session: SessionStore { env.session }
    private var editable: Bool { !session.restricted && session.canAct(.manageSettings) }
    private var value: Bool? { model.bool(Self.key) }
    private var saving: Bool { model.saving == Self.key }

    var body: some View {
        Group {
            if model.org == nil {
                if let issue = model.issue {
                    Label("Couldn't read the inbox agent setting. \(issue)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await model.load(env) } }
                } else {
                    LabeledContent {
                        ProgressView()
                    } label: {
                        Label("Draft replies automatically", systemImage: "sparkles")
                    }
                    .accessibilityLabel("Draft replies automatically, checking")
                }
            } else if let value {
                Toggle(isOn: Binding(get: { value }, set: { choose($0) })) {
                    Label("Draft replies automatically", systemImage: "sparkles")
                }
                .disabled(!editable || saving || model.saving != nil)
                .overlay(alignment: .trailing) {
                    if saving { ProgressView().padding(.trailing, 60).accessibilityLabel("Saving") }
                }
                if model.unconfirmed == Self.key {
                    Label("The last change wasn't confirmed. Check what the server reports before changing it again.",
                          systemImage: "questionmark.circle")
                        .font(.footnote)
                        .foregroundStyle(WTheme.warning)
                    Button("Check again") { Task { await model.load(env) } }
                }
            } else {
                Label("This server doesn't report the inbox agent setting, so it can't be read or changed here. Updating the server adds it.",
                      systemImage: "info.circle")
                    .font(.subheadline)
                    .foregroundStyle(WTheme.inkSecondary)
            }
            if let reason = readOnlyReason {
                Text(reason).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        .task { await env.session.refreshServerBilling() }
        .confirmationDialog("Draft replies automatically?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { ask in
            Button("Turn on") { save(true, ask) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(confirmation)
        }
    }

    /// What the agent does, who sees its drafts, and what it may cost here.
    static func summary(_ metered: Bool?) -> String {
        let scope = "When a person answers one of this workspace's campaign emails, the agent drafts a suggested reply and holds it under Agent drafts in the inbox. Automatic replies, short acknowledgements, opt-outs and replies that need a person's judgement are skipped. Members who can open the inbox see drafts for the mailboxes they have access to; those who can reply send, edit or discard them. It never sends on its own."
        guard let cost = WorkspaceAICost.inboxAgent(metered) else { return scope }
        return scope + " " + cost
    }

    private var confirmation: String {
        Self.summary(session.aiMetered) + " Your teammates see the change right away."
    }

    private var readOnlyReason: String? {
        guard model.org != nil, value != nil, !editable else { return nil }
        if !session.workspaceWritable {
            return "\(session.partnerManaged?.brand.capitalizingFirst ?? "Your reseller") paused this workspace, so its settings are read-only."
        }
        if session.restricted || !session.can(.manageSettings) {
            return "Only members who manage settings can change this."
        }
        return "This view can't change workspace settings."
    }

    private func choose(_ on: Bool) {
        guard editable, let scope = model.scope, model.saving == nil else { return }
        let shown = model.org?[Self.key]
        // Turning on can spend the existing balance, so it is confirmed first; turning off is sent as chosen.
        if on { asking = Ask(scope: scope, shown: shown) } else { save(false, Ask(scope: scope, shown: shown)) }
    }

    private func save(_ on: Bool, _ ask: Ask) {
        action.run({
            // Turning it on sends campaign replies to the same AI services.
            if on { try await env.aiConsent.require() }
            try await model.write(Self.key, .bool(on), shown: ask.shown, reviewed: ask.scope, env: env)
        }, in: ask.scope.orgID)
    }
}

private extension String {
    var capitalizingFirst: String { prefix(1).uppercased() + dropFirst() }
}
