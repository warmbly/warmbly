import SwiftUI

// MARK: - Choices

/// How long a reply pauses the recipient's campaign follow-ups: the web composer's five choices.
enum UniboxFollowUpPauseChoice: String, CaseIterable, Identifiable, Sendable {
    case days3, week1, weeks2, days30, untilResumed

    var id: String { rawValue }

    var days: Int? {
        switch self {
        case .days3: 3
        case .week1: 7
        case .weeks2: 14
        case .days30: 30
        case .untilResumed: nil
        }
    }

    var label: String {
        switch self {
        case .days3: "For 3 days"
        case .week1: "For 1 week"
        case .weeks2: "For 2 weeks"
        case .days30: "For 30 days"
        case .untilResumed: "Until I resume them"
        }
    }

    var short: String {
        switch self {
        case .days3: "3 days"
        case .week1: "1 week"
        case .weeks2: "2 weeks"
        case .days30: "30 days"
        case .untilResumed: "until resumed"
        }
    }

    /// The end of the member's local day `days` after `from` (when the reply goes out); nil has no end.
    func until(from: Date, calendar: Calendar = .current) -> Date? {
        guard let days, let day = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: from)) else { return nil }
        return calendar.date(bySettingHour: 23, minute: 59, second: 59, of: day)
    }

    /// Says exactly when the pause lifts, for a reply going out at `from`.
    func timing(from: Date) -> String {
        guard let end = until(from: from) else { return "Until you resume them from the contact's campaign activity." }
        return "Through the end of \(end.formatted(date: .complete, time: .omitted)), your time."
    }
}

// MARK: - Targets

/// Recipient campaigns with follow-ups left; offered only with contact read, campaign manage and no restricted scope.
@MainActor
@Observable
final class UniboxFollowUpTargets {
    struct Campaign: Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var next: String
    }

    /// The bare, lowercased recipient these were read for.
    private(set) var recipient: String?
    private(set) var contactID: String?
    private(set) var contactLabel: String?
    private(set) var campaigns: [Campaign] = []
    private(set) var isLoading = false
    private(set) var scope: UniboxActionScope?
    private var generation = 0

    @MainActor
    static func allowed(_ session: SessionStore) -> Bool {
        // Pausing is a campaign write: off for a role that cannot act and while a reseller pauses the workspace.
        !session.restricted && session.workspaceWritable && session.can(.viewContacts) && session.canAct(.manageCampaigns)
    }

    /// Reads `recipient` via `GET /contacts/lookup` (with thread and mailbox when they wrote the answered message) and their campaigns.
    func load(_ api: APIClient, scope: UniboxActionScope?, recipient: String?, threadID: String?, accountID: String?) async {
        generation += 1
        let mine = generation
        let bare = recipient.map { UniboxAddress.bare($0).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
        guard let scope, let bare else {
            clear(recipient: nil, scope: scope)
            return
        }
        if bare != self.recipient || scope != self.scope { clear(recipient: bare, scope: scope) }
        isLoading = true
        defer { if mine == generation { isLoading = false } }
        do {
            var query: [String: String?] = ["email": bare]
            if let threadID, !threadID.isEmpty { query["thread_id"] = threadID }
            if let accountID, !accountID.isEmpty { query["account_id"] = accountID }
            let lookup: WorkspaceValue = try await scope.run { try await api.get("contacts/lookup", query: query) }
            guard mine == generation else { return }
            let contact = lookup.record.object("contact")
            guard !contact.recordID.isEmpty else {
                clear(recipient: bare, scope: scope)
                return
            }
            let id = contact.recordID
            let states: WorkspaceValue = try await scope.run { try await api.get("contacts/\(id)/campaigns") }
            guard mine == generation else { return }
            contactID = id
            let name = [contact.text("first_name"), contact.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
            let email = contact.text("email", bare)
            contactLabel = name.isEmpty ? email : "\(name) (\(email))"
            campaigns = states.record.rows("data").filter(Self.canBePaused).map {
                Campaign(id: $0.text("campaign_id"), name: $0.text("campaign_name", "Campaign"), next: Self.nextLine($0.object("next")))
            }
        } catch {
            guard mine == generation else { return }
            // Without a fresh answer nothing is offered: a pause never rests on an older read.
            clear(recipient: bare, scope: scope)
        }
    }

    private func clear(recipient: String?, scope: UniboxActionScope?) {
        self.recipient = recipient
        self.scope = scope
        contactID = nil
        contactLabel = nil
        campaigns = []
    }

    /// The dashboard's rule: a lead with a next step, not held, not ended and in a campaign still running.
    nonisolated static func canBePaused(_ row: WorkspaceDocument) -> Bool {
        row.object("hold").isEmpty && row.text("ended_reason").isEmpty && !row.object("next").isEmpty
            && row.text("campaign_status") != "completed" && !row.text("campaign_id").isEmpty
    }

    private static func nextLine(_ next: WorkspaceDocument) -> String {
        let label = next.text("step_label", "Next step")
        if let date = CampaignDates.instant(next.text("not_before")) {
            return "\(label) · \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        let constraint = next.text("constraint")
        return constraint.isEmpty ? label : "\(label) · \(constraint)"
    }
}

// MARK: - Plan and apply

/// What the member approved when they sent: one contact, these exact campaigns, this timing, in this scope.
struct UniboxFollowUpPausePlan: Sendable {
    var scope: UniboxActionScope
    var contactID: String
    var contactLabel: String
    var campaigns: [UniboxFollowUpTargets.Campaign]
    var choice: UniboxFollowUpPauseChoice
    var until: Date?

    /// What happened to each campaign once the reply was accepted.
    struct Outcome: Sendable {
        var paused: [String] = []
        var alreadyHeld: [String] = []
        var nothingToPause: [String] = []
        var failed: [String] = []
        /// Left untried because the workspace, sign-in or role changed partway through.
        var stopped: [String] = []
        /// Nothing was tried: the scope or permission changed, or the campaigns couldn't be read again.
        var notTried: String?

        var message: String {
            if let notTried { return notTried }
            var lines: [String] = []
            if !paused.isEmpty {
                lines.append("Follow-ups paused in \(paused.joined(separator: ", ")).")
            }
            if !alreadyHeld.isEmpty {
                lines.append("Already paused, left as it was: \(alreadyHeld.joined(separator: ", ")).")
            }
            if !nothingToPause.isEmpty {
                lines.append("Nothing left to pause in \(nothingToPause.joined(separator: ", ")).")
            }
            if !failed.isEmpty {
                lines.append("Couldn't pause \(failed.joined(separator: ", ")). Your reply was accepted; pause these from the contact's campaign activity.")
            }
            if !stopped.isEmpty {
                lines.append("Not paused because your workspace was paused, or it or your role changed: \(stopped.joined(separator: ", ")). Your reply was accepted.")
            }
            return lines.joined(separator: " ")
        }

        var hasProblem: Bool { notTried != nil || !failed.isEmpty || !stopped.isEmpty }
    }

    /// After the reply is accepted, re-reads each campaign and skips held, ended or gone ones; an `only_if_unheld` refusal counts as held.
    @MainActor
    func apply(_ env: AppEnvironment) async -> Outcome {
        var outcome = Outcome()
        guard await scope.isCurrent(env), UniboxFollowUpTargets.allowed(env.session) else {
            outcome.notTried = "Your reply was accepted. Its follow-ups weren't paused because your workspace or role changed. Pause them from the contact's campaign activity if you still want to."
            return outcome
        }
        let states: WorkspaceValue
        do {
            states = try await scope.run { try await env.api.get("contacts/\(contactID)/campaigns") }
        } catch {
            outcome.notTried = "Your reply was accepted, but its follow-ups weren't paused: their campaigns couldn't be checked first. Pause them from the contact's campaign activity."
            return outcome
        }
        let rows = states.record.rows("data")
        var body: WorkspaceDocument = [:]
        if let until { body["until"] = .string(until.formatted(.iso8601)) }
        body["only_if_unheld"] = .bool(true)
        var refused = false
        for campaign in campaigns {
            // A pause the server confirmed stops every later write; those campaigns read as not paused.
            if refused {
                outcome.stopped.append(campaign.name)
                continue
            }
            guard let row = rows.first(where: { $0.text("campaign_id").lowercased() == campaign.id.lowercased() }) else {
                outcome.nothingToPause.append(campaign.name)
                continue
            }
            if !row.object("hold").isEmpty {
                outcome.alreadyHeld.append(campaign.name)
                continue
            }
            guard UniboxFollowUpTargets.canBePaused(row) else {
                outcome.nothingToPause.append(campaign.name)
                continue
            }
            // Scope and role are rechecked before each write, so a switch midway stops the rest.
            guard await scope.isCurrent(env), UniboxFollowUpTargets.allowed(env.session) else {
                outcome.stopped.append(campaign.name)
                continue
            }
            do {
                _ = try await scope.run { try await env.api.change(.post, "campaigns/\(campaign.id)/leads/\(contactID)/pause", body) }
                outcome.paused.append(campaign.name)
            } catch let error as APIError where CampaignLeadHoldEditor.alreadyHeld(error) {
                outcome.alreadyHeld.append(campaign.name)
            } catch let error as APIError where error.code == "organization_suspended" || error.code == "organization_cancelled" {
                refused = true
                env.session.notePartnerRefusal(error.code, in: scope.owner.orgID)
                outcome.stopped.append(campaign.name)
            } catch {
                outcome.failed.append(campaign.name)
            }
        }
        return outcome
    }
}

// MARK: - Sheet

/// Arms a follow-up pause for the reply's recipient: off by default, exact campaigns, explicit timing.
struct UniboxFollowUpPauseSheet: View {
    @Environment(\.dismiss) private var dismiss

    let targets: UniboxFollowUpTargets
    /// When the reply goes out, which the timing counts from.
    let sendsAt: Date
    let scheduled: Bool
    @Binding var choice: UniboxFollowUpPauseChoice?
    @Binding var selected: Set<String>

    var body: some View {
        NavigationStack {
            Form {
                if let label = targets.contactLabel {
                    Section("Contact") {
                        Text(label).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section {
                    choiceRow(nil, title: "Don't pause")
                    ForEach(UniboxFollowUpPauseChoice.allCases) { option in
                        choiceRow(option, title: option.label)
                    }
                } header: {
                    Text("Pause their follow-ups")
                } footer: {
                    if let choice {
                        Text(choice.timing(from: sendsAt) + (scheduled && choice.days != nil ? " Counted from the scheduled send time." : ""))
                    } else {
                        Text("Nothing is paused unless you choose a length.")
                    }
                }
                if choice != nil {
                    Section {
                        ForEach(targets.campaigns) { campaign in
                            Toggle(isOn: Binding(
                                get: { selected.contains(campaign.id) },
                                set: { on in
                                    if on { selected.insert(campaign.id) } else { selected.remove(campaign.id) }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(campaign.name)
                                    Text("Next: \(campaign.next)").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    } header: {
                        Text("In")
                    } footer: {
                        Text(selected.isEmpty
                             ? "Choose at least one campaign, or choose Don't pause."
                             : "Applied only after the reply is accepted. Each campaign is checked again first, and one already paused, finished or ended is left alone.")
                    }
                }
            }
            .navigationTitle("Follow-ups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(choice != nil && selected.isEmpty)
                }
            }
            .interactiveDismissDisabled(choice != nil && selected.isEmpty)
        }
        .presentationDetents([.medium, .large])
    }

    private func choiceRow(_ option: UniboxFollowUpPauseChoice?, title: String) -> some View {
        Button {
            choice = option
            if option != nil, selected.isEmpty {
                // Arming starts on every campaign listed now; nothing added later joins on its own.
                selected = Set(targets.campaigns.map(\.id))
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 8)
                if choice == option {
                    Image(systemName: "checkmark").foregroundStyle(WTheme.accent).accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(choice == option ? .isSelected : [])
    }
}
