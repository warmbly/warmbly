import SwiftUI

// MARK: - Frozen target

/// A Leads selection frozen at tap with its campaign, access and the list description shown, for later actions.
struct CampaignLeadTarget: Identifiable {
    let id = UUID()
    let campaignID: String
    let campaignName: String
    let contacts: ContactActionTarget
    /// The member's roles and scope when frozen; any change voids it.
    let access: String
    /// Names of the ticked rows, for an explicit selection.
    let names: [String: String]
    /// The search, scope and filters behind an all-matching selection, as the list showed them.
    let criteria: [String]

    /// One lead, frozen for the member and access on screen; nil when no workspace is confirmed.
    @MainActor static func single(_ lead: CampaignLead, campaignID: String, campaignName: String, session: SessionStore) -> Self? {
        guard let owner = session.workspaceOwner, session.canAct(.manageContacts) else { return nil }
        return Self(campaignID: campaignID, campaignName: campaignName,
                    contacts: ContactActionTarget(owner: owner, selection: ContactSelection(contacts: [lead.id]), count: 1),
                    access: session.shellIdentity, names: [lead.id: lead.displayName], criteria: [])
    }

    var allMatching: Bool { contacts.allMatching }
    var excludedCount: Int { contacts.selection.exclude?.count ?? 0 }

    /// "12 leads", or "about 1,234 leads" for every match, which the server resolves when it runs.
    var phrase: String {
        "\(allMatching ? "about " : "")\(contacts.count.formatted()) lead\(contacts.count == 1 ? "" : "s")"
    }

    /// Why this target can no longer run as frozen, or nil.
    @MainActor func problem(_ session: SessionStore) -> String? {
        guard session.workspaceOwner == contacts.owner, session.shellIdentity == access,
              !session.isSwitchingOrganization else { return WorkspaceAsk<Void>.outdated }
        if allMatching {
            // The frozen search must still name exactly this campaign, never a broader one.
            guard contacts.selection.filters?.campaignIDs == [campaignID] else {
                return "This selection no longer names \(campaignName), so nothing was sent."
            }
        } else if contacts.selection.contacts.isEmpty {
            return "No leads are ticked."
        }
        return contacts.limitProblem
    }
}

// MARK: - Remove from campaign

/// One reviewed, keyed PATCH /contacts `remove_campaigns`; contacts stay, only this campaign membership ends.
struct CampaignLeadRemoveSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let target: CampaignLeadTarget
    /// After an accepted or uncertain answer, with whether it was accepted, so the list and counts refresh.
    let onFinished: @MainActor (_ accepted: Bool) async -> Void

    @State private var confirm = false
    @State private var action = WorkspaceAction()
    /// The reviewed request; while its outcome is uncertain only it may be sent again, with its key.
    @State private var send = ContactBulkSendState()
    @State private var done: String?

    var body: some View {
        NavigationStack {
            List { content }
                .listStyle(.insetGrouped)
                .navigationTitle("Remove from campaign")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(done == nil ? "Cancel" : "Done") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom) { footer }
        }
        .interactiveDismissDisabled(action.busy || send.busy)
        .workspaceAction(action)
        .task { await send.capture(env.session) }
        .onChange(of: env.session.shellIdentity) { rescope() }
        .onChange(of: env.session.workspaceOwner) { rescope() }
        .confirmationDialog("Remove \(target.phrase) from \(target.campaignName)?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Remove from campaign", role: .destructive) { submit() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sending to them in this campaign stops. They stay in your contacts with their history.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let done {
            Section {
                Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
            }
        }
        Section {
            LabeledContent("Campaign", value: target.campaignName)
            LabeledContent(target.allMatching ? "Matching leads" : "Ticked leads", value: target.phrase)
            if target.excludedCount > 0 {
                LabeledContent("Unticked", value: target.excludedCount.formatted())
            }
        } footer: {
            if target.allMatching {
                Text("Every lead of this campaign that matches the search below when it runs, minus the ones you unticked. Leads that join or leave meanwhile change the number; nothing outside this campaign is touched.")
            }
        }
        if target.allMatching {
            Section("Search") {
                ForEach(target.criteria, id: \.self) { line in
                    Text(line).font(.subheadline)
                }
            }
        } else {
            let names = target.contacts.selection.contacts.map { target.names[$0] ?? "Lead" }
            Section("Leads (\(names.count))") {
                ForEach(Array(names.prefix(100).enumerated()), id: \.offset) { _, name in
                    Text(name).font(.subheadline)
                }
                if names.count > 100 {
                    Text("and \((names.count - 100).formatted()) more").foregroundStyle(WTheme.inkTertiary)
                }
            }
        }
        Section("What changes") {
            Label("No further emails from this campaign reach them, including follow-ups already scheduled.", systemImage: "envelope.badge.shield.half.filled")
            Label("They stay in your contacts with their history, tags and other campaigns.", systemImage: "person.crop.circle")
            Label("Saved segments that filter on this campaign stop matching them.", systemImage: "line.3.horizontal.decrease.circle")
        }
        .font(.subheadline)
        if let failure = send.failure {
            Section {
                Label(failure.message, systemImage: send.uncertain ? "questionmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                ContactBulkUncertainActions(send: send, what: "the campaign's leads",
                                            check: { Task { await onFinished(false) } },
                                            resend: { if let intent = send.again() { run(intent) } })
            } footer: {
                if send.uncertain {
                    Text("The list behind this sheet was refreshed so you can check who is still a lead before doing anything else.")
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if done == nil {
            let problem = target.problem(env.session)
            VStack(spacing: 6) {
                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(role: .destructive) {
                    confirm = true
                } label: {
                    Text("Remove \(target.phrase)")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(WTheme.negative)
                // While an earlier removal may have applied, only its explicit resend or a confirmed new request goes on.
                .disabled(problem != nil || action.busy || send.busy || send.uncertain || !env.session.canAct(.manageContacts))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func rescope() {
        guard !send.busy else { return }
        send.rescope()
        Task { await send.capture(env.session) }
    }

    private func submit() {
        guard done == nil, !action.busy, !send.busy else { return }
        if let problem = target.problem(env.session) {
            send.block(problem)
            return
        }
        guard env.session.canAct(.manageContacts) else {
            send.block("Your role no longer allows changing leads, so nothing was sent.")
            return
        }
        let campaignID = target.campaignID
        let edit = target.contacts.selection.edit { $0.removeCampaigns = [campaignID] }
        guard let intent = send.prepare(edit, owner: target.contacts.owner, access: target.access) else { return }
        run(intent)
    }

    /// Sends `intent` with its key; a fresh-sign-in retry runs this same closure again.
    private func run(_ intent: ContactBulkIntent) {
        guard done == nil, !action.busy, !send.busy else { return }
        let session = env.session, state = send
        let lostText = "Warmbly didn't confirm the removal from \(target.campaignName), so some or all of these leads may already be removed. Check the list, then send the same request again to ask Warmbly how it ended."
        action.run({
            guard let attempt = state.begin(intent) else { return }
            // Checked again on every run, including one after a fresh sign-in.
            if let problem = target.problem(session) {
                state.fail(ContactKeyedStop(WorkspaceIssue(problem)), lostText: lostText, attempt: attempt)
                return
            }
            guard session.canAct(.manageContacts) else {
                state.fail(ContactKeyedStop(WorkspaceIssue("Your role no longer allows changing leads, so nothing was sent.")),
                           lostText: lostText, attempt: attempt)
                return
            }
            do {
                _ = try await intent.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                state.paused(attempt)
                throw error
            } catch {
                guard state.fail(error, lostText: lostText, attempt: attempt) else { return }
                // It may have applied: the list behind refreshes so the member can check, and the selection stays.
                if !Task.isCancelled { await onFinished(false) }
                return
            }
            guard state.succeeded(attempt), !Task.isCancelled else { return }
            // The server answers hydrated rows or nothing, never how many it removed.
            done = "Warmbly accepted removing \(target.phrase) from \(target.campaignName). The list now shows who remains."
            await onFinished(true)
        }, in: intent.owner.orgID)
    }
}
