import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Each entry needs its base read's role (routes.go): accounts manage_emails, search view_contacts, conversations access_unibox.
struct SocialWorkspaceView: View {
    @Environment(AppEnvironment.self) private var env
    var body: some View {
        List {
            if env.session.can(.manageEmails) {
                NavigationLink { SocialAccounts() } label: { WorkspaceRow("Accounts", "Connections, limits and working hours", symbol: "person.crop.circle") }
            }
            if env.session.can(.viewContacts) {
                NavigationLink { SocialFinder() } label: { WorkspaceRow("LinkedIn search", "People, companies and saved searches", symbol: "magnifyingglass") }
            }
            if env.session.can(.accessUnibox) {
                NavigationLink { SocialInbox() } label: { WorkspaceRow("Conversations", "Read messages and reply", symbol: "bubble.left.and.bubble.right") }
            }
            if !env.session.can(.manageEmails) && !env.session.can(.viewContacts) && !env.session.can(.accessUnibox) {
                ContentUnavailableView("No social access", systemImage: "lock", description: Text("Your role doesn't include social accounts, search or conversations."))
            }
        }
        .navigationTitle("Social")
    }
}

/// Network rules without `/social/channels` (needs manage_emails); mirrors `models.SocialChannelSpecs`, replaced by the channel list when readable.
enum SocialChannelRules {
    static let all = ["linkedin", "instagram", "telegram", "facebook", "whatsapp"]
    static let messageMax = ["linkedin": 8000, "instagram": 1000, "whatsapp": 4096, "telegram": 4096, "facebook": 2000]
    static let voiceScriptMax = ["linkedin": 840, "instagram": 840, "whatsapp": 4200, "telegram": 4200]
    static let voiceSecondsMax = ["linkedin": 60, "instagram": 60, "whatsapp": 300, "telegram": 300]
    /// Instagram takes voice notes only as campaign actions, never as a reply (`voiceReplies`).
    static func voiceReplies(_ channel: String) -> Bool { ["linkedin", "whatsapp", "telegram"].contains(channel) }
}

private struct SocialAccounts: View {
    @Environment(AppEnvironment.self) private var env
    var body: some View {
        WorkspaceScreen("Social accounts", .init("social/status")) { page, load in
            let status = page.root
            let canConnect = env.session.can(.manageEmails) && env.session.can(.manageBilling)
            Section("Workspace") {
                WorkspaceFacts(record: status, keys: ["mode", "accounts"])
                if status.flag("metered") && status.text("mode") != "linked" {
                    let price = status.object("price")
                    let monthly = price.int("monthly_micros")
                    let included = price.int("included_accounts")
                    if included > 0 { LabeledContent("Included with Business", value: "1 social account") }
                    if monthly > 0 { LabeledContent(included > 0 ? "Each extra account" : "Each account", value: SocialMoney.format(monthly) + " a month") }
                }
            }
            if status.flag("available") {
                Section {
                    NavigationLink { SocialAccountList(workspace: status) } label: {
                        WorkspaceRow("Connected accounts", "\(status.int("accounts")) in this workspace", symbol: "person.2")
                    }
                    if canConnect && (status.flag("can_buy") || status.text("mode") == "linked") {
                        NavigationLink { SocialConnectionView() } label: { WorkspaceRow("Connect an account", "LinkedIn, Instagram, WhatsApp, Telegram or Facebook", symbol: "plus.circle") }
                    } else if !canConnect {
                        Text("Connecting accounts needs the Manage emails and Manage billing permissions.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text(status.text("buy_blocked_reason") == "plan_required"
                             ? "Adding a social account needs a Warmbly plan, or a linked GraphKit workspace."
                             : "Your partner adds social accounts for this workspace.").font(.footnote).foregroundStyle(.secondary)
                    }
                    NavigationLink { SocialChannelsView() } label: { WorkspaceRow("Channels and capabilities", "Sign-in options, actions and limits per network", symbol: "square.grid.2x2") }
                }
                SocialLinkSection(status: status, reload: load.reload)
            } else {
                Text("Social accounts are not available on this instance.").foregroundStyle(.secondary)
            }
        }
    }
}

enum SocialMoney {
    static func format(_ micros: Int) -> String {
        (Double(micros) / 1_000_000).formatted(.currency(code: "USD"))
    }
}

/// `GET /social/channels`: each network's sign-in options, actions and limits, from GraphKit's catalog or the built-in one. Text only.
private struct SocialChannelsView: View {
    var body: some View {
        WorkspaceScreen("Channels", .init("social/channels", key: "channels")) { page, _ in
            WorkspaceRows(page.rows, empty: "No channels are available on this instance.") { channel in
                SocialChannelSection(channel: channel)
            }
        }
    }
}

private struct SocialChannelSection: View {
    let channel: WorkspaceDocument

    private static let methodNames = ["password": "Username and password", "cookie": "Browser session cookies", "qr": "QR code",
                                      "pairing_code": "Pairing code"]
    /// The catalog's numeric limits, in the order a member reads them; zero or absent means the catalog names none.
    private static let limits: [(key: String, label: String, unit: String)] = [
        ("message_max_chars", "Message", "characters"), ("comment_max_chars", "Comment", "characters"),
        ("invite_note_max_chars", "Invitation note", "characters"), ("inmail_subject_max_chars", "InMail subject", "characters"),
        ("inmail_body_max_chars", "InMail body", "characters"), ("voice_note_max_seconds", "Voice note", "seconds"),
        ("voice_script_max_chars", "Voice script", "characters"), ("max_post_age_days", "Post age for engagement", "days")
    ]

    var body: some View {
        let name = channel.text("label", channel.text("channel").workspaceLabel)
        Section {
            list("Sign in with", channel.strings("auth_methods").map { Self.methodNames[$0] ?? $0.workspaceLabel })
            let cookies = channel.object("cookie_names")
            if !cookies.strings("required").isEmpty {
                LabeledContent("Required cookies") { Text(cookies.strings("required").joined(separator: ", ")).monospaced() }
            }
            if !cookies.strings("optional").isEmpty {
                LabeledContent("Optional cookies") { Text(cookies.strings("optional").joined(separator: ", ")).monospaced() }
            }
            list("Actions", channel.strings("actions").map(\.workspaceLabel))
            list("Tracked signals", channel.strings("signals").map(\.workspaceLabel))
            ForEach(Self.limits.filter { channel.int($0.key) > 0 }, id: \.key) { limit in
                LabeledContent(limit.label, value: "Up to \(channel.int(limit.key).formatted()) \(limit.unit)")
            }
            list("Reactions", channel.strings("reactions").map(\.workspaceLabel))
            if channel.flag("consent_required") {
                list("Consent needed", channel.strings("consent_bases").map(\.workspaceLabel), empty: "Required before messaging")
            }
        } header: {
            Text(name)
        } footer: {
            if channel.flag("consent_required") {
                Text("Outreach on \(name) needs one of these consent bases recorded for each person.")
            }
        }
    }

    @ViewBuilder
    private func list(_ title: String, _ values: [String], empty: String? = nil) -> some View {
        if !values.isEmpty || empty != nil {
            LabeledContent(title) {
                Text(values.isEmpty ? (empty ?? "") : values.joined(separator: ", ")).multilineTextAlignment(.trailing)
            }
        }
    }
}

private struct SocialAccountList: View {
    /// The `/social/status` answer the list was opened from, for the billing rules each account is shown under.
    let workspace: WorkspaceDocument
    var body: some View {
        WorkspaceScreen("Connections", .init("social/accounts")) { accounts, _ in
            WorkspaceRows(accounts.rows, empty: "No connected social accounts.") { account in
                NavigationLink { SocialAccountDetail(id: account.recordID, workspace: workspace) } label: {
                    WorkspaceRow(account.displayTitle, SocialAccountFacts.channelName(account.text("channel")),
                                 symbol: SocialAccountFacts.statusSymbol(account.text("status")),
                                 value: SocialAccountFacts.invitesPaused(account) ? "Active · Invites paused"
                                     : SocialAccountFacts.statusLabel(account.text("status"), channel: account.text("channel")))
                }
            }
        }
    }
}

private struct SocialAccountDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    /// The `/social/status` answer this account was opened from.
    let workspace: WorkspaceDocument

    var body: some View {
        let path = "social/accounts/\(id)"
        WorkspaceScreen("Account", .init(path)) { page, load in
            let row = page.root
            let status = row.text("status")
            let channel = SocialAccountFacts.channelName(row.text("channel"))
            let removed = status == "removed"
            let canAct = env.session.canAct(.manageEmails)
            Section {
                WorkspaceRow(row.displayTitle, row.text("headline"), symbol: SocialAccountFacts.statusSymbol(status),
                             value: SocialAccountFacts.statusLabel(status, channel: row.text("channel")))
                if SocialAccountFacts.needsSignIn(status) || status == "restricted" {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status == "restricted" ? "\(channel) restricted this account" : "This account needs to sign in again")
                            Text(row.text("status_reason", status == "restricted"
                                          ? "Nothing runs on it until \(channel) lifts the restriction. Signing in again doesn't lift it."
                                          : "Nothing runs on it until it does. Signing in again picks up where it left off."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.warning)
                    }
                } else if !row.text("status_reason").isEmpty {
                    LabeledContent("Reason", value: row.text("status_reason"))
                }
                LabeledContent("Network", value: channel)
                WorkspaceFacts(record: row, keys: ["public_id", "profile_url", "licences", "connected_at"])
                if !removed { NavigationLink("Account settings") { SocialAccountEditor(account: row, saved: load.reload) } }
                if env.session.can(.accessUnibox) {
                    NavigationLink("Conversations") { SocialInbox(account: id) }
                }
            }
            if SocialAccountFacts.invitesPaused(row) {
                Section {
                    Text(row.text("invite_pause"))
                    Text("Messages and follow-ups to existing connections continue. Review your audience before resuming.")
                        .font(.footnote).foregroundStyle(.secondary)
                    WorkspaceButton("Resume invites", symbol: "play",
                                    confirmation: "Resume LinkedIn invites on \(row.displayTitle)? Only invites sent after you resume count toward the next check.") {
                        try await act("resume-invites", expecting: status, path: path, reload: load.reload)
                    }
                    .disabled(!canAct)
                }
            }
            SocialAccountActivity(account: row)
            if !removed {
                Section {
                    if SocialAccountFacts.canPause(status) {
                        WorkspaceButton("Pause", symbol: "pause",
                                        confirmation: "Pause outreach on \(row.displayTitle)? Campaign steps on this account wait until it resumes.") {
                            try await act("pause", expecting: status, path: path, reload: load.reload)
                        }
                        .disabled(!canAct)
                    }
                    if SocialAccountFacts.canResume(status) {
                        WorkspaceButton("Resume", symbol: "play",
                                        confirmation: "Resume outreach on \(row.displayTitle)? Its campaign steps start running again within its limits and working hours.") {
                            try await act("resume", expecting: status, path: path, reload: load.reload)
                        }
                        .disabled(!canAct)
                    }
                    WorkspaceButton("Resync from \(channel)", symbol: "arrow.clockwise",
                                    confirmation: "Read this account again from \(channel)? Its settings stay as they are.") {
                        try await act("resync", expecting: nil, path: path, reload: load.reload)
                    }
                    .disabled(!canAct)
                    // A reconnect is never charged (Quote answers free for an account id); the route still needs manage_billing.
                    if SocialAccountFacts.needsSignIn(status) {
                        if env.session.can(.manageBilling) {
                            NavigationLink("Sign in again") { SocialConnectionView(account: row) }
                        } else {
                            Text("Signing this account in again needs the Manage billing permission.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if !canAct {
                        Text(env.session.workspaceWritable
                             ? "Your role can view this account but not pause, resume or resync it."
                             : "This workspace is paused by its reseller, so accounts can't be paused, resumed or resynced right now.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Actions")
                }
            }
            Section {
                let billing = row.object("billing")
                LabeledContent("Billed by", value: Self.billedBy(billing))
                WorkspaceFacts(record: billing, keys: ["paid_through", "unpaid_since"])
                if billing.flag("included") {
                    LabeledContent("Monthly", value: "Included with Business")
                } else if billing.int("monthly_micros") > 0 {
                    LabeledContent("Monthly", value: SocialMoney.format(billing.int("monthly_micros")))
                }
                if removed {
                    EmptyView()
                } else {
                    switch Self.removal(account: row, workspace: workspace) {
                    case .free where env.session.can(.manageEmails) && env.session.can(.manageBilling):
                        WorkspaceButton("Disconnect account", destructive: true,
                                        confirmation: "Disconnect \(row.displayTitle) and stop its social activity? This instance charges nothing for social seats, so no seat, charge or refund is involved.") {
                            try await disconnect(path)
                        }
                    case .free:
                        Text("Disconnecting needs the Manage emails and Manage billing permissions.").font(.footnote).foregroundStyle(.secondary)
                    case .linked:
                        Text("This seat belongs to your GraphKit plan. Remove it there, or unlink the GraphKit workspace.").font(.footnote).foregroundStyle(.secondary)
                    case .paid:
                        Text("Billing is read-only on mobile. To remove this account, open Social accounts on the web.").font(.footnote).foregroundStyle(.secondary)
                    case .unknown:
                        Text("Warmbly couldn't confirm how this seat is billed, so it can't be disconnected here. Pause it instead, or check again later.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Billing") }
        }
    }

    /// Reads the account again first, so a pause or resume offered for a status that has since changed is never sent.
    private func act(_ action: String, expecting status: String?, path: String, reload: @escaping () -> Void) async throws {
        let refused = env.session.workspaceWritable
            ? "Your role can't change social accounts in this workspace, so nothing was changed."
            : "This workspace is paused by its reseller, so nothing was changed."
        guard env.session.canAct(.manageEmails) else { throw WorkspaceIssue(refused) }
        let fresh: WorkspaceDocument = try await env.api.get(path)
        guard fresh.recordID == id, fresh.text("status") != "removed" else {
            reload()
            throw WorkspaceIssue("This account was removed or couldn't be confirmed, so nothing was changed.")
        }
        if let status, fresh.text("status") != status {
            reload()
            let now = SocialAccountFacts.statusLabel(fresh.text("status"), channel: fresh.text("channel"))
            throw WorkspaceIssue("This account is now “\(now)”, so nothing was changed. Check it and try again.")
        }
        if action == "resume-invites", !SocialAccountFacts.invitesPaused(fresh) {
            reload()
            throw WorkspaceIssue("Invites are no longer paused on this account.")
        }
        guard env.session.canAct(.manageEmails) else { throw WorkspaceIssue(refused) }
        try await env.api.change(.post, "\(path)/\(action)")
        reload()
    }

    /// Rereads the workspace and account and disconnects only if both still prove nothing is billed; re-auth reruns all of it.
    private func disconnect(_ path: String) async throws {
        guard env.session.canAct(.manageEmails), env.session.canAct(.manageBilling) else {
            throw WorkspaceIssue("Disconnecting needs the Manage emails and Manage billing permissions.")
        }
        let status: WorkspaceDocument = try await env.api.get("social/status")
        let account: WorkspaceDocument = try await env.api.get(path)
        guard account.recordID == id, Self.removal(account: account, workspace: status) == .free else {
            throw WorkspaceIssue("This account's billing changed or couldn't be confirmed, so nothing was disconnected. Seat changes that involve billing are unavailable on mobile.")
        }
        guard env.session.canAct(.manageEmails), env.session.canAct(.manageBilling) else {
            throw WorkspaceIssue("Your permissions changed, so nothing was disconnected.")
        }
        try await env.api.change(.delete, path)
        dismiss()
    }

    enum Removal: Equatable { case free, linked, paid, unknown }

    /// Free only when unmetered, an explicit zero-price store seat, nothing prepaid and nothing owed; anything missing or unfamiliar is unknown, never free.
    static func removal(account: WorkspaceDocument, workspace: WorkspaceDocument) -> Removal {
        let billing = account.object("billing")
        switch billing["mode"] {
        case .string("linked")?: return .linked
        case .string("store")?: break
        default: return .unknown
        }
        guard case .number(let micros)? = billing["monthly_micros"] else { return .unknown }
        if micros > 0 { return .paid }
        guard micros == 0, workspace["available"] == .bool(true), workspace["metered"] == .bool(false),
              ["none", "managed"].contains(workspace.text("mode")) else {
            return workspace["metered"] == .bool(true) ? .paid : .unknown
        }
        guard billing["paid_through"] == .null, billing["unpaid_since"] == .null else { return .paid }
        return .free
    }

    private static func billedBy(_ billing: WorkspaceDocument) -> String {
        switch billing["mode"] {
        case .string("linked")?: "Your GraphKit plan"
        case .string("store")?: "Warmbly"
        default: "Not reported"
        }
    }
}

/// The workspace's social accounts for a filter or a search, read only by a member who may read them (manage_emails).
struct SocialAccountPicker: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    var channel: String?
    @Binding var selection: String
    @State private var accounts: [WorkspaceDocument] = []
    /// Names read for this member and workspace, so a later partial or failed read keeps the chosen account's label.
    @State private var names: [String: String] = [:]
    @State private var namesOwner: WorkspaceOwner?
    @State private var loaded: Loaded = .loading

    private enum Loaded { case loading, complete, partial, failed }

    var body: some View {
        Picker(title, selection: $selection) {
            Text(channel == nil ? "All accounts" : "Default account").tag("")
            ForEach(accounts, id: \.recordID) { row in
                Text(Self.label(row, showChannel: channel == nil)).tag(row.recordID)
            }
            // A choice the last read didn't include stays chosen, under the name it was last seen with.
            if !selection.isEmpty && !accounts.contains(where: { $0.recordID == selection }) {
                Text(names[selection] ?? "Selected account").tag(selection)
            }
        }
        .task(id: env.session.workspaceOwner) { await load() }
        switch loaded {
        case .partial:
            Text("Showing the first \(accounts.count) accounts. Others in this workspace aren't listed here.").font(.footnote).foregroundStyle(.secondary)
        case .failed:
            Text("Accounts couldn't be loaded, so only the current choice is shown.").font(.footnote).foregroundStyle(.secondary)
        case .loading, .complete:
            EmptyView()
        }
    }

    private static func label(_ row: WorkspaceDocument, showChannel: Bool) -> String {
        row.displayTitle + (showChannel ? " · " + row.text("channel").workspaceLabel : "")
    }

    private func load() async {
        guard let owner = env.session.workspaceOwner, env.session.can(.manageEmails) else {
            accounts = []; names = [:]; loaded = .complete
            return
        }
        if namesOwner != owner {
            // Another member or workspace: nothing read for the last one is shown or remembered.
            accounts = []; names = [:]; namesOwner = owner
        }
        if accounts.isEmpty { loaded = .loading }
        do {
            let read = try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceQuery("social/accounts", query: ["limit": "100"]).fetchEvery(env.api)
            }
            guard !Task.isCancelled, env.session.workspaceOwner == owner else { return }
            accounts = read.rows.filter { $0.text("status") != "removed" && (channel == nil || $0.text("channel") == channel) }
            var known = names
            for row in accounts { known[row.recordID] = Self.label(row, showChannel: channel == nil) }
            names = known
            loaded = read.complete ? .complete : .partial
        } catch {
            guard !Task.isCancelled, env.session.workspaceOwner == owner else { return }
            accounts = []
            loaded = .failed
        }
    }
}

/// Voice note fields shared with campaign steps; uploads need manage_campaigns and a measured `duration_seconds` (1 to 300, at most 16 MiB).
struct SocialVoiceFields: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument
    var channel = ""
    @State private var uploaded = ""
    @State private var choosing = false
    @State private var action = WorkspaceAction()
    /// Each mode's own fields while the other mode is chosen, so switching back restores them and none is sent inactive.
    @State private var aside: [String: WorkspaceDocument] = [:]

    init(data: Binding<WorkspaceDocument>, channel: String = "") {
        _data = data
        self.channel = channel
    }

    private var maxSeconds: Int { SocialChannelRules.voiceSecondsMax[channel] ?? 300 }
    private var maxScript: Int? { SocialChannelRules.voiceScriptMax[channel] }
    private static let modeKeys = ["recording": ["audio_id", "duration_seconds"], "written": ["script", "fallback_script"]]
    private static let types: [UTType] = [.mp3, .mpeg4Audio, .wav, UTType("org.xiph.ogg-audio"), UTType("org.webmproject.webm")].compactMap { $0 }

    var body: some View {
        Picker("Voice note", selection: Binding(get: { data.text("mode") }, set: { switchMode(to: $0) })) {
            if Self.modeKeys[data.text("mode")] == nil { Text(data.text("mode", "Choose")).tag(data.text("mode")) }
            Text("Written").tag("written")
            Text("Recording").tag("recording")
        }
        .onChange(of: env.session.workspaceOwner) { aside = [:] }
        .onChange(of: channel) { aside = [:] }
        if data.text("mode") == "written", !aside["recording", default: [:]].text("audio_id").isEmpty {
            Text(aside["recording", default: [:]].text("audio_id") == uploaded
                 ? "The recording you uploaded is set aside, not deleted. Switch back to Recording to use or delete it."
                 : "The recording is set aside. Switch back to Recording to use it again.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if data.text("mode") == "written" {
            WorkspaceFields(data: $data, fields: [.init("script", "Script", .long), .init("fallback_script", "Fallback", .long)])
            if let maxScript {
                let count = data.text("script").trimmedField.socialLength
                Text("\(count) / \(maxScript)").font(.caption.monospacedDigit()).foregroundStyle(count > maxScript ? WTheme.negative : .secondary)
            }
        } else if data.text("mode") == "recording" {
            if env.session.can(.manageCampaigns) {
                Button(data.text("audio_id").isEmpty ? "Choose recording" : "Replace recording", systemImage: "waveform") { choosing = true }
                    .fileImporter(isPresented: $choosing, allowedContentTypes: Self.types) { result in upload(result) }
                    .workspaceAction(action)
                    .disabled(!canUpload)
                if !data.text("audio_id").isEmpty {
                    LabeledContent("Recording", value: data.int("duration_seconds") > 0 ? "\(data.int("duration_seconds")) s" : String(localized: "Attached"))
                }
                if !uploaded.isEmpty && data.text("audio_id") == uploaded {
                    WorkspaceButton("Delete uploaded recording", destructive: true,
                                    confirmation: String(localized: "Delete this recording? It is removed from the server and this voice note needs another one.")) {
                        try await deleteUploaded()
                    }
                    .disabled(!canUpload)
                }
                if !env.session.workspaceWritable {
                    Text("This workspace is paused by its reseller, so recordings can't be uploaded or deleted right now.").font(.footnote).foregroundStyle(.secondary)
                } else if !canUpload {
                    Text("Your role can't upload recordings in this workspace.").font(.footnote).foregroundStyle(.secondary)
                }
                Text("MP3, M4A, OGG, WebM or WAV, up to \(maxSeconds) seconds and 16 MB.").font(.footnote).foregroundStyle(.secondary)
            } else if data.text("audio_id").isEmpty {
                Text("Uploading a recording needs the Manage campaigns permission. Write a script instead.").font(.footnote).foregroundStyle(.secondary)
            } else {
                LabeledContent("Recording", value: data.text("audio_id"))
            }
        }
    }

    /// Sets the leaving mode's fields aside and brings back the chosen mode's; keys neither mode owns stay as they are.
    private func switchMode(to mode: String) {
        guard mode != data.text("mode") else { return }
        var next = data
        for (other, keys) in Self.modeKeys where other != mode {
            let held = data.only(keys)
            if !held.isEmpty { aside[other] = held }
            for key in keys { next[key] = nil }
        }
        if let keys = Self.modeKeys[mode], data.only(keys).isEmpty, let held = aside[mode] {
            next.merge(held) { current, _ in current }
            aside[mode] = nil
        }
        next["mode"] = .string(mode)
        data = next
    }

    /// Uploads and deletes take Manage campaigns in a workspace its reseller has not paused.
    private var canUpload: Bool { env.session.canAct(.manageCampaigns) }

    private func upload(_ result: Result<URL, Error>) {
        let limit = maxSeconds
        // The voice note this file was chosen for; if it changed while uploading, the file is not attached to another one.
        let chosenFor = data
        let owner = env.session.workspaceOwner
        action.run({
            guard let owner, env.session.canAct(.manageCampaigns) else {
                throw WorkspaceIssue("Your access changed, so nothing was uploaded.")
            }
            let url = try result.get()
            let seconds = try await Self.duration(url)
            guard (1...limit).contains(seconds) else { throw WorkspaceIssue("Choose a recording between 1 and \(limit) seconds.") }
            let file = try await WorkspaceUpload.readFile(url: url, field: "file", maxBytes: 16 * 1024 * 1024)
            guard env.session.workspaceOwner == owner, env.session.canAct(.manageCampaigns) else {
                throw WorkspaceIssue("Your access or workspace changed, so nothing was uploaded.")
            }
            let response: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) {
                try await env.api.postMultipart("social/audio", fields: ["duration_seconds": String(seconds)], file: file)
            }
            guard env.session.workspaceOwner == owner else { return }
            let record = response.record
            guard !record.recordID.isEmpty else { throw WorkspaceIssue("The recording was not accepted.") }
            // A failed or stale upload leaves the recording already attached in place.
            guard data == chosenFor, data.text("mode") == "recording" else {
                throw WorkspaceIssue("The voice note changed while the recording uploaded, so it wasn't attached. Choose the recording again.")
            }
            uploaded = record.recordID
            data["audio_id"] = .string(uploaded)
            data["duration_seconds"] = record["duration_seconds"] ?? .integer(seconds)
        }, in: env.session.currentOrgID, announce: false)
    }

    /// Deletes the recording uploaded here; the fields clear only once the server confirms, for the same workspace and recording.
    private func deleteUploaded() async throws {
        let target = uploaded
        guard let owner = env.session.workspaceOwner, !target.isEmpty, env.session.canAct(.manageCampaigns) else {
            throw WorkspaceIssue("Your access changed, so nothing was deleted.")
        }
        do {
            _ = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.change(.delete, "social/audio/\(target)") }
        } catch {
            env.session.notePartnerRefusal((error as? APIError)?.code, in: owner.orgID)
            throw error
        }
        guard env.session.workspaceOwner == owner, uploaded == target, data.text("audio_id") == target else { return }
        data["audio_id"] = nil
        data["duration_seconds"] = nil
        uploaded = ""
    }

    nonisolated private static func duration(_ url: URL) async throws -> Int {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let time = try await AVURLAsset(url: url).load(.duration)
        let seconds = time.seconds
        guard seconds.isFinite, seconds > 0 else { throw WorkspaceIssue("The recording's length couldn't be read.") }
        return max(1, Int(seconds.rounded()))
    }
}
