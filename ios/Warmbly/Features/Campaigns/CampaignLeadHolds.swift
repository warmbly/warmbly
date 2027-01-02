import Combine
import SwiftUI

/// Holds one lead without unsubscribing or removing it (POST .../leads/:contactId/pause); bulk goes through `CampaignLeadBulkHoldSheet`.
struct CampaignLeadHoldEditor: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let contactIDs: [String]
    var onDone: () -> Void = {}
    @State private var reason = ""
    @State private var dated = false
    @State private var until = Calendar.current.date(byAdding: .day, value: 7, to: .now) ?? .now
    /// The member, role and workspace this editor opened for; a save under any other is refused.
    @State private var openedFor: String?

    private var scope: String { "\(env.session.shellIdentity)|\(campaignID)|\(contactIDs.joined(separator: ","))" }

    var body: some View {
        WorkspaceEditor("Pause lead", submit: "Pause",
                        valid: contactIDs.count == 1 && (!dated || until > .now),
                        confirmation: nil, save: save) {
            Section {
                TextField("Reason (optional)", text: $reason)
                Toggle("Resume automatically", isOn: $dated)
                if dated {
                    DatePicker("Resume on", selection: $until, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                }
            } footer: {
                Text("Paused leads stay in the campaign and in your contacts. Nothing is sent to them here until the hold ends.")
            }
        }
        .onAppear { if openedFor == nil { openedFor = scope } }
    }

    private func save() async throws {
        // A single pause is only ever written for the member and workspace it was opened in.
        guard openedFor == scope else { throw WorkspaceIssue(CampaignLeadHoldSection.outdated) }
        try await commit()
    }

    private func commit() async throws {
        var body: WorkspaceDocument = [:]
        if !reason.trimmedField.isEmpty { body["reason"] = .string(reason.trimmedField) }
        if dated { body["until"] = .string(until.formatted(.iso8601)) }
        if contactIDs.count == 1, let id = contactIDs.first {
            // The server refuses to replace a live hold (only_if_unheld); the read first is for older servers.
            let checkedFor = scope
            try await Self.recheckBeforePause(env, campaignID: campaignID, contactID: id, onDone: onDone)
            guard checkedFor == scope, openedFor == scope else { throw WorkspaceIssue(CampaignLeadHoldSection.outdated) }
            body["only_if_unheld"] = .bool(true)
            do {
                try await env.api.change(.post, "campaigns/\(campaignID)/leads/\(id)/pause", body)
            } catch let error as APIError where Self.alreadyHeld(error) {
                onDone()
                throw WorkspaceIssue(Self.keptHold)
            }
        }
        onDone()
    }

    static let keptHold = "This lead is already paused, waiting for review or waiting for a send to be confirmed, so nothing was changed. Review it before changing it."

    /// The server's answer to `only_if_unheld` when a live hold (a CC hold too) is already in place.
    static func alreadyHeld(_ error: APIError) -> Bool {
        if case let .server(status, _) = error { return status == 409 && error.code == "lead_already_held" }
        return false
    }

    /// Refuses pausing an already-held lead or (with contact access) one with nothing left to send; older servers leave a one-request race.
    @MainActor
    static func recheckBeforePause(_ env: AppEnvironment, campaignID: String, contactID: String,
                                   onDone: () -> Void = {}) async throws {
        let current: WorkspaceValue = try await env.api.get("campaigns/\(campaignID)/leads/\(contactID)/hold",
                                                            query: ["effective": "true"])
        let held = current.record.object("hold")
        if !held.isEmpty {
            onDone()
            throw WorkspaceIssue(CampaignLeadHoldSection.Kind(held).keptMessage)
        }
        guard env.session.can(.viewContacts) else { return }
        let states: WorkspaceValue = try await env.api.get("contacts/\(contactID)/campaigns")
        guard let row = states.record.rows("data").first(where: { $0.text("campaign_id").lowercased() == campaignID.lowercased() }) else {
            onDone()
            throw WorkspaceIssue("This contact is no longer a lead of this campaign, so nothing was paused.")
        }
        if !row.object("hold").isEmpty {
            onDone()
            throw WorkspaceIssue("This lead was paused in the meantime, so nothing was changed and the existing hold was kept.")
        }
        if !row.text("ended_reason").isEmpty || row.object("next").isEmpty || row.text("campaign_status") == "completed" {
            onDone()
            throw WorkspaceIssue("This lead has nothing left to send in this campaign, so there is nothing to pause.")
        }
    }
}

/// Per-row results of a bulk call (`succeeded`, `failed`, `results[]`).
struct CampaignBulkOutcome: View {
    let result: WorkspaceDocument
    var names: [String: String] = [:]

    var body: some View {
        let failures = result.rows("results").filter { !$0.flag("ok") }
        Section("Result") {
            LabeledContent("Done", value: "\(result.int("succeeded"))")
            LabeledContent("Not done", value: "\(result.int("failed"))")
            ForEach(Array(failures.prefix(50).enumerated()), id: \.offset) { _, row in
                WorkspaceRow(names[row.recordID] ?? row.recordID, row.text("message", row.text("code").workspaceLabel),
                             symbol: "exclamationmark.triangle", color: WTheme.warning)
            }
        }
    }
}

/// The lead's enforced hold (GET .../hold?effective=true, with review and send recovery), plus pause and resume where allowed.
struct CampaignLeadHoldSection: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let contactID: String
    /// Off where this section already sits inside the lead's own review screen.
    var linksToReview = true
    /// The latest effective hold for `readFor`: nil while unread, empty when the lead has none.
    @State private var hold: WorkspaceDocument?
    /// The member, role, workspace, campaign and contact the state on screen was read for.
    @State private var readFor: String?
    @State private var loadError: String?
    @State private var generation = 0
    @State private var pausing = false
    @State private var reviewing = false

    private var path: String { "campaigns/\(campaignID)/leads/\(contactID)" }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var scope: String { "\(env.session.shellIdentity)|\(campaignID)|\(contactID)" }

    static let ccResume =
        "Start this contact's own sequence as well? They will get two threads from this campaign: their own, and the one they are copied on."
    static let outdated =
        "Your workspace, role or the lead on screen changed since this was opened, so nothing was changed. Check the lead again."
    static let changed =
        "This lead's hold changed since you opened it, so it was left in place. Review the current hold before resuming."
    static let notResumable =
        "This lead is waiting for review or for a send to be confirmed, so it was left as it is."

    /// What the effective hold means for this screen; an unknown source is shown as an ordinary hold, named.
    enum Kind: Equatable {
        case review, recovery, copied, paused

        init(_ hold: WorkspaceDocument) {
            switch hold.text("source") {
            case "review": self = .review
            case "send_recovery": self = .recovery
            case "cc": self = .copied
            default: self = .paused
            }
        }

        var resumable: Bool { self == .copied || self == .paused }

        var keptMessage: String {
            switch self {
            case .review:
                "This lead is waiting for review, so nothing was paused. Nothing is sent to them until someone approves them."
            case .recovery:
                "Warmbly is confirming whether this lead's last email was sent, so nothing was paused. They continue on their own once that is settled."
            case .copied, .paused:
                "This lead is already paused, so nothing was changed and the existing hold was kept. Review it before changing it."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            EyebrowLabel("Sending")
            if readFor == scope, let loadError {
                // Without a fresh read nothing is shown as held or unheld, and nothing can be changed.
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(WTheme.warning)
                Button("Try again", systemImage: "arrow.clockwise") { Task { await load() } }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            } else if readFor != scope || hold == nil {
                ProgressView()
            } else if let hold, !hold.isEmpty {
                held(hold)
            } else {
                Text("Not paused in this campaign.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                if access.holdLeads {
                    Button("Pause this lead", systemImage: "pause.circle") { pausing = true }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .task(id: scope) { await load() }
        .onChange(of: scope) {
            pausing = false
            reviewing = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in Task { await load() } }
        .sheet(isPresented: $pausing) {
            NavigationStack {
                CampaignLeadHoldEditor(campaignID: campaignID, contactIDs: [contactID]) {
                    Task { await load() }
                }
            }.environment(\.editorInSheet, true)
        }
        .sheet(isPresented: $reviewing, onDismiss: { Task { await load() } }) {
            NavigationStack {
                CampaignLeadReview(campaignID: campaignID, contactID: contactID, review: true)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { reviewing = false } }
                    }
            }
        }
    }

    @ViewBuilder
    private func held(_ hold: WorkspaceDocument) -> some View {
        let kind = Kind(hold)
        let reviewedFor = scope
        Label(Self.headline(hold), systemImage: kind == .paused || kind == .copied ? "pause.circle.fill" : "hourglass")
            .font(.subheadline)
            .foregroundStyle(WTheme.warning)
        ForEach(Self.details(hold), id: \.self) { line in
            Text(line).font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
        switch kind {
        case .review:
            if linksToReview, CampaignReviewAccess(session: env.session).readLeads {
                Button("Review this lead", systemImage: "checklist") { reviewing = true }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
        case .recovery:
            EmptyView()
        case .copied, .paused:
            if access.holdLeads {
                WorkspaceButton("Resume sending", symbol: "play.circle", confirmation: Self.resumeQuestion(hold)) {
                    try await resume(reviewed: hold, for: reviewedFor)
                }
            }
        }
    }

    /// Only the newest read for the current scope lands; a failed or refused one replaces the state rather than leaving an older answer up.
    private func load() async {
        generation += 1
        let mine = generation
        let target = scope
        if readFor != target {
            hold = nil
            loadError = nil
            readFor = target
        }
        do {
            let fresh: WorkspaceValue = try await env.api.get("\(path)/hold", query: ["effective": "true"])
            guard mine == generation, target == scope else { return }
            hold = fresh.record.object("hold")
            loadError = nil
        } catch {
            guard mine == generation, target == scope, !(error is CancellationError) else { return }
            hold = nil
            loadError = Self.loadMessage(error)
        }
    }

    /// Lifts only the reviewed hold: current servers check `expected_hold` atomically, the prior read limits older ones to a one-request race.
    private func resume(reviewed: WorkspaceDocument, for reviewedFor: String) async throws {
        guard reviewedFor == scope else {
            await load()
            throw WorkspaceIssue(Self.outdated)
        }
        let current: WorkspaceValue = try await env.api.get("\(path)/hold", query: ["effective": "true"])
        guard reviewedFor == scope else {
            await load()
            throw WorkspaceIssue(Self.outdated)
        }
        let now = current.record.object("hold")
        guard !now.isEmpty else {
            await load()
            throw WorkspaceIssue("This lead is no longer paused, so nothing was changed.")
        }
        guard Self.same(now, reviewed) else {
            await load()
            throw WorkspaceIssue(Self.changed)
        }
        do {
            try await env.api.change(.post, "\(path)/resume", ["expected_hold": .object(Self.expected(reviewed))])
        } catch let error as APIError where Self.conflict(error, "lead_hold_changed") {
            await load()
            throw WorkspaceIssue(Self.changed)
        } catch let error as APIError where Self.conflict(error, "lead_hold_not_resumable") {
            await load()
            throw WorkspaceIssue(Self.notResumable)
        }
        await load()
    }

    /// The reviewed hold exactly as GET reported it; an absent until means no end.
    static func expected(_ hold: WorkspaceDocument) -> WorkspaceDocument {
        var expected: WorkspaceDocument = [
            "since": .string(hold.text("since")),
            "reason": .string(hold.text("reason")),
            "source": .string(hold.text("source")),
        ]
        if !hold.text("until").isEmpty { expected["until"] = .string(hold.text("until")) }
        return expected
    }

    static func same(_ lhs: WorkspaceDocument, _ rhs: WorkspaceDocument) -> Bool {
        ["since", "until", "reason", "source"].allSatisfy { lhs.text($0) == rhs.text($0) }
    }

    private static func conflict(_ error: APIError, _ code: String) -> Bool {
        if case let .server(status, _) = error { return status == 409 && error.code == code }
        return false
    }

    private static func loadMessage(_ error: Error) -> String {
        if let error = error as? APIError, case let .server(status, _) = error {
            if status == 404 { return "This contact is no longer a lead of this campaign, or the campaign is gone." }
            if status == 403 { return "You no longer have access to this lead's sending state." }
        }
        return "Couldn't check whether this lead is paused. \(error.localizedDescription)"
    }

    static func headline(_ hold: WorkspaceDocument) -> String {
        let reason = hold.text("reason").trimmedField
        switch hold.text("source") {
        case "review": return "Waiting for review"
        case "send_recovery": return "Waiting for send confirmation"
        case "cc": return reason.isEmpty ? "Paused while copied on another lead's emails" : "Paused while copied on the emails to \(reason)"
        case "manual": return "Paused manually"
        case "out_of_office": return "Paused after an out-of-office reply"
        case "inbox_tagging": return "Paused by a tag on their reply"
        case "crm": return "Paused by a CRM rule"
        case "": return "Paused"
        case let other: return "Paused (\(other.workspaceLabel))"
        }
    }

    static func details(_ hold: WorkspaceDocument) -> [String] {
        let source = hold.text("source")
        let reason = hold.text("reason").trimmedField
        var lines: [String] = []
        switch source {
        case "review":
            lines.append("Nothing is sent to this lead until someone approves them. Resuming does not approve a lead, so it is not offered here.")
        case "send_recovery":
            lines.append(reason.isEmpty
                         ? "Warmbly is confirming whether this lead's last email was sent. They continue on their own once the outcome is confirmed."
                         : reason)
            lines.append("This can't be paused or resumed by hand while it is being confirmed.")
        default:
            if source != "cc", !reason.isEmpty { lines.append("Reason: \(reason)") }
            if let until = CampaignDates.instant(hold.text("until")) {
                lines.append("Resumes on its own on \(until.formatted(date: .abbreviated, time: .shortened)).")
            } else if source != "cc" {
                lines.append("No end date. It stays paused until someone resumes it.")
            }
        }
        if let since = CampaignDates.instant(hold.text("since")) {
            lines.append("Since \(since.formatted(date: .abbreviated, time: .shortened)).")
        }
        return lines
    }

    static func resumeQuestion(_ hold: WorkspaceDocument) -> String {
        switch hold.text("source") {
        case "cc": ccResume
        case "out_of_office": "Resume sending to this lead? They sent an out-of-office reply, and their next email can go out before they are back."
        case "inbox_tagging": "Resume sending to this lead? A tag on their reply paused them, and resuming does not change that tag."
        case "crm": "Resume sending to this lead? A CRM rule paused them, and resuming here does not change the record in your CRM."
        default: "Release this hold and resume sending to this lead?"
        }
    }
}

/// Who a lead's emails copy, with the server's suggestions of likely colleagues.
struct CampaignLeadCopiesView: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    let contactID: String
    @State private var selection: [String]?
    @State private var suggestions: [WorkspaceDocument] = []

    static let max = 2
    private var path: String { "campaigns/\(campaignID)/leads/\(contactID)" }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    var body: some View {
        WorkspaceScreen("CC contacts", .init("\(path)/cc", key: "cc")) { page, load in
            let current = page.rows.map { $0.text("contact_id") }
            let chosen = selection ?? current
            Section {
                WorkspaceRows(page.rows, empty: "Nobody is copied.") { row in
                    WorkspaceRow(row.displayTitle, [row.text("email"), Self.status(row.text("status"))].filter { !$0.isEmpty }.joined(separator: " · "),
                                 symbol: "person.crop.circle", color: row.text("status") == "active" ? WTheme.accentDeep : WTheme.warning)
                }
            } footer: {
                Text("Copy up to \(Self.max) contacts. If a copied contact is also a lead in this campaign, their own sequence pauses.")
            }
            if access.editLeadCopies {
                let open = suggestions.filter { !chosen.contains($0.text("contact_id")) }
                if !open.isEmpty {
                    Section("Suggested") {
                        ForEach(Array(open.enumerated()), id: \.offset) { _, suggestion in
                            Button {
                                selection = Array((chosen + [suggestion.text("contact_id")]).prefix(Self.max))
                            } label: {
                                WorkspaceRow(suggestion.displayTitle, [suggestion.text("email"), suggestion.text("reason")].filter { !$0.isEmpty }.joined(separator: " · "),
                                             symbol: "plus.circle")
                            }
                            .disabled(chosen.count >= Self.max)
                        }
                    }
                }
                Section {
                    WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: Binding(
                        get: { chosen }, set: { selection = $0 }
                    ))
                    if chosen.count > Self.max {
                        Text("Choose at most \(Self.max).").foregroundStyle(WTheme.negative)
                    }
                    WorkspaceButton("Save CC", confirmation: "Copy these contacts on this lead's next emails?") {
                        try await env.api.change(.put, "\(path)/cc", ["contact_ids": .strings(chosen)])
                        selection = nil
                        load.reload()
                    }
                    .disabled(selection == nil || chosen.count > Self.max)
                }
            }
        }
        .task(id: env.session.currentOrgID) {
            guard access.editLeadCopies, let fresh: WorkspaceValue = try? await env.api.get("\(path)/cc/suggestions") else { return }
            suggestions = fresh.record.rows("data")
        }
    }

    private static func status(_ raw: String) -> String {
        switch raw {
        case "active", "": ""
        case "bounced": "Bounced, not copied"
        default: raw.workspaceLabel + ", not copied"
        }
    }
}
