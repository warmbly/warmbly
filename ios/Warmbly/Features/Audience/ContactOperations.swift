import SwiftUI

/// POST /contacts/verification: a check or manual verdict for chosen contacts, every contact, or (verify only) a campaign's refused leads.
struct ContactVerificationView: View {
    @Environment(AppEnvironment.self) private var env
    var contactID: String?

    private enum Scope: String, Hashable { case selected, campaign, all }

    @State private var scope = Scope.selected
    @State private var action = "verify"
    @State private var contacts: [String] = []
    @State private var campaignID = ""
    @State private var response: ContactVerificationAnswer?
    /// The request frozen when the member asked to review it; Confirm sends exactly this.
    @State private var plan: Plan?
    @State private var asking = false
    @State private var runner = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    /// The screen's loader, so a confirmed request refreshes the verifier counts.
    @State private var loader: WorkspaceLoad?

    /// The reviewed request with what the confirmation said about it.
    private struct Plan {
        let payload: WorkspaceDocument
        let action: String
        let title: String
        let message: String
        let owner: WorkspaceOwner
        let access: String
    }

    /// Picking a campaign lists campaigns, which takes the campaigns read role.
    private var canPickCampaigns: Bool { env.session.can(.viewCampaigns) }
    /// Requests and verdicts are writes: Manage contacts, unrestricted, in a workspace that isn't paused.
    private var canWrite: Bool { ContactSelectionAccess(session: env.session).manage }

    private var payload: WorkspaceDocument {
        var request: WorkspaceDocument = ["action": .string(action)]
        if let contactID {
            request["contacts"] = .strings([contactID])
            return request
        }
        switch scope {
        case .selected: request["contacts"] = .strings(contacts)
        case .campaign: request["campaign_id"] = .string(campaignID)
        // A select-all carries the search it resolves; an empty one matches every contact.
        case .all: request["all"] = .bool(true); request["filters"] = .object([:])
        }
        return request
    }

    private var ready: Bool {
        guard contactID == nil else { return true }
        switch scope {
        case .selected: return !contacts.isEmpty && contacts.count <= ContactActionTarget.maxListed
        case .campaign: return !campaignID.isEmpty && action == "verify"
        case .all: return true
        }
    }

    private var subject: String {
        if contactID != nil { return "this contact" }
        switch scope {
        case .selected: return "\(contacts.count.formatted()) contact\(contacts.count == 1 ? "" : "s")"
        case .campaign: return "this campaign's leads that verification skipped"
        case .all: return "every contact in this workspace"
        }
    }

    private var confirmation: String {
        let limit = scope == .all && contactID == nil
            ? " A workspace with more than \(ContactActionTarget.maxAllMatching.formatted()) contacts is refused; verify a narrower selection instead."
            : ""
        switch action {
        case "mark_deliverable":
            return "Mark \(subject) as deliverable? Campaigns treat them as valid addresses until they are checked again.\(limit)"
        case "mark_undeliverable":
            return "Mark \(subject) as undeliverable? Campaigns skip them until they are checked again.\(limit)"
        default:
            return "Request verification for \(subject)? Your workspace's verifier checks each address in the background and may use its credits.\(limit)"
        }
    }

    var body: some View {
        WorkspaceScreen("Verification", .init("contacts/verification")) { page, load in
            Section("Verifier") {
                WorkspaceBreakdown(record: page.root, keys: ["provider", "credits", "provider_error", "builtin_ready", "counts"])
            }
            if env.session.can(.manageContacts) {
                Section {
                    if !canWrite {
                        Text("This workspace is paused or your access is limited, so verification can't be requested or changed right now.")
                            .font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    if contactID == nil {
                        Picker("Scope", selection: $scope) {
                            Text("Selected contacts").tag(Scope.selected)
                            if canPickCampaigns { Text("Skipped campaign leads").tag(Scope.campaign) }
                            Text("All contacts").tag(Scope.all)
                        }
                        .onChange(of: scope) { _, next in
                            if next == .campaign { action = "verify" }
                        }
                        switch scope {
                        case .selected:
                            WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: $contacts)
                        case .campaign:
                            WorkspaceSelection(title: "Campaign", source: .campaigns, selected: Binding(
                                get: { campaignID.isEmpty ? [] : [campaignID] },
                                set: { campaignID = $0.first ?? "" }
                            ))
                        case .all:
                            EmptyView()
                        }
                    }
                    // Only a check can be asked for a campaign's skipped leads.
                    if contactID != nil || scope != .campaign {
                        Picker("Action", selection: $action) {
                            Text("Request verification").tag("verify")
                            Text("Mark deliverable").tag("mark_deliverable")
                            Text("Mark undeliverable").tag("mark_undeliverable")
                        }
                    }
                    Button(action.workspaceLabel, systemImage: action == "verify" ? "checkmark.seal" : "hand.raised") {
                        review(page.root, load)
                    }
                    .frame(minHeight: 44)
                    // A new request waits while an earlier one may have applied.
                    .disabled(!ready || !canWrite || runner.busy || send.uncertain)
                    if let failure = send.failure {
                        Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                        ContactKeyedUncertainActions(send: send, busy: runner.busy || plan == nil, what: "these contacts", resend: confirm) {
                            send.forget()
                            voidPlan()
                        }
                    }
                } header: {
                    Text("Addresses")
                } footer: {
                    Text(footer)
                }
            }
            if let response {
                Section("Last request") { ContactVerificationResult(answer: response) }
            }
        }
        .workspaceAction(runner)
        .task { await send.capture(env.api) }
        .confirmationDialog(plan?.title ?? "", isPresented: $asking, titleVisibility: .visible, presenting: plan) { plan in
            Button(plan.action.workspaceLabel, role: plan.action == "verify" ? nil : .destructive) { confirm() }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.message)
        }
        // A change to what is chosen voids the reviewed request; an uncertain one is kept so it can be resent unchanged.
        .onChange(of: scope) { voidPlan() }
        .onChange(of: action) { voidPlan() }
        .onChange(of: contacts) { voidPlan() }
        .onChange(of: campaignID) { voidPlan() }
        .onChange(of: env.session.workspaceOwner) { voidPlan(); send.clearSettled() }
        .onChange(of: env.session.shellIdentity) { voidPlan(); send.clearSettled() }
    }

    private func voidPlan() {
        guard !runner.busy, !send.uncertain else { return }
        plan = nil
        asking = false
    }

    /// What the verifier reports, so the confirmation never promises credits it can't see.
    private func creditNote(_ root: WorkspaceDocument) -> String {
        let provider = root.text("provider")
        if provider.isEmpty || provider == "builtin" { return "The built-in check uses no credits." }
        if !root.text("provider_error").isEmpty { return "Your paid verifier can't be used right now, so the built-in check runs instead." }
        if let credits = root["credits"], credits != .null {
            return "Your verifier reports \(root.int("credits").formatted()) credits left and uses one per address it checks."
        }
        return "Your paid verifier uses its credits for each address it checks."
    }

    /// Freezes the request as chosen now, for the member, workspace and access on screen.
    private func review(_ root: WorkspaceDocument, _ load: WorkspaceLoad) {
        loader = load
        guard ready, canWrite, let owner = env.session.workspaceOwner else { return }
        var message = confirmation
        if action == "verify" { message += " " + creditNote(root) }
        if action == "mark_deliverable" {
            message += " This overrides a failed verification, so campaigns stop skipping them for it. Unsubscribed and suppressed addresses stay excluded."
        }
        plan = Plan(payload: payload, action: action, title: "\(action.workspaceLabel)?", message: message,
                    owner: owner, access: env.session.shellIdentity)
        asking = true
    }

    /// Sends the reviewed request with its key; a resend after an uncertain answer reuses it.
    private func confirm() {
        guard let plan, !runner.busy else { return }
        guard env.session.workspaceOwner == plan.owner, env.session.shellIdentity == plan.access, canWrite else {
            send.block(WorkspaceAsk<Void>.outdated)
            if !send.uncertain { self.plan = nil }
            return
        }
        guard let post = send.prepare("contacts/verification", plan.payload, owner: plan.owner, access: plan.access) else { return }
        let attempt = send.begin(post)
        let session = env.session
        let lost = "Warmbly didn't answer, so this may already have applied. Send the same request again to ask Warmbly for the first answer, or check these contacts."
        runner.run({
            guard ContactSelectionAccess(session: session).manage else {
                send.stopped("Your role or the workspace no longer allows changing contacts, so nothing was sent.", attempt: attempt)
                return
            }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { loader?.reload() }
                return
            }
            guard let parsed = ContactVerificationAnswer(answer.record, action: plan.action) else {
                send.unreadable(attempt)
                loader?.reload()
                return
            }
            guard send.succeeded(attempt) else { return }
            response = parsed
            self.plan = nil
            loader?.reload()
        }, in: post.owner.orgID)
    }

    private var footer: String {
        guard contactID == nil else { return "" }
        switch scope {
        case .selected:
            return contacts.count > ContactActionTarget.maxListed
                ? "Pick up to \(ContactActionTarget.maxListed.formatted()) contacts at a time."
                : "Pick the contacts to check or mark."
        case .campaign: return "Checks again every lead of the campaign that verification kept from being emailed."
        case .all: return "Covers every contact in the workspace, up to \(ContactActionTarget.maxAllMatching.formatted())."
        }
    }
}

/// What a verification request did, in words rather than raw keys.
private struct ContactVerificationResult: View {
    let answer: ContactVerificationAnswer

    var body: some View {
        let affected = answer.affected
        let verb = answer.action == "verify" ? "Checking" : answer.action == "mark_deliverable" ? "Marked deliverable:" : "Marked undeliverable:"
        WorkspaceRow(affected == 0 ? "Warmbly changed no contacts" : "\(verb) \(affected.formatted()) address\(affected == 1 ? "" : "es")",
                     answer.queued ? "Each contact updates when its result lands." : "",
                     symbol: "checkmark.seal")
        if !answer.verifierLabel.isEmpty {
            LabeledContent("Verifier", value: answer.verifierLabel)
        }
        if !answer.verifierError.isEmpty {
            Text(answer.verifierError).foregroundStyle(WTheme.warning)
        }
    }
}

struct ContactExportView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var scope = "selected"
    @State private var fileType = "csv"
    @State private var data: WorkspaceDocument = [:]
    @State private var fields = ["email", "first_name", "last_name", "company", "phone", "subscribed", "categories", "campaigns", "created_at"]
    @State private var custom: [String] = []
    @State private var social: [String] = []

    /// `models.MaxContactExportRows`: one file holds at most this many contacts.
    private static let maxRows = 50_000
    private static let leadFields = ["lead_status", "lead_opened", "lead_clicked", "lead_replied"]

    /// Lead columns are filled only for a filtered export of exactly one campaign.
    private var leadColumnsApply: Bool {
        scope == "filtered" && data.object("filters").strings("campaign_ids").count == 1
    }

    private var chosenFields: [String] {
        let kept = leadColumnsApply ? fields : fields.filter { !Self.leadFields.contains($0) }
        return kept + ContactExportColumns.fields(social: social, custom: custom)
    }

    /// Why the file can't be asked for as set, or nil.
    private var refusal: String? {
        if !ContactExportAccess.allowed(env.session) { return "Your role can't export contacts in this workspace." }
        switch scope {
        case "selected":
            let ids = data.strings("contact_ids")
            if ids.isEmpty { return "Choose at least one contact." }
            if data["contact_ids"]?.items.count != ids.count || !ContactExportWire.validIDs(ids) {
                return "The chosen contacts include one that can't be named exactly. Choose them again."
            }
            if ids.count > Self.maxRows { return "A file holds at most \(Self.maxRows.formatted()) contacts. Choose fewer." }
        case "filtered":
            if data.object("filters").isEmpty { return "Set at least one filter, or choose All contacts." }
        default:
            break
        }
        return chosenFields.isEmpty ? "Pick at least one column." : nil
    }

    private var request: WorkspaceDocument {
        var body: WorkspaceDocument = [
            "scope": .string(scope), "format": .string(fileType), "fields": .strings(chosenFields)
        ]
        if scope == "selected" { body["contact_ids"] = data["contact_ids"] }
        if scope == "filtered" { body["filters"] = data["filters"] }
        return body
    }

    var body: some View {
        WorkspaceScreen("Export contacts", .init("contacts/custom-fields")) { page, _ in
            Section {
                Picker("Scope", selection: $scope) {
                    Text("Selected").tag("selected")
                    Text("Filtered").tag("filtered")
                    Text("All contacts").tag("all")
                }
                if scope == "selected" {
                    WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: $data.strings("contact_ids"))
                } else if scope == "filtered" {
                    ContactFilterFields(data: $data.object("filters"))
                }
            } header: {
                Text("Contacts")
            } footer: {
                Text("A file holds at most \(Self.maxRows.formatted()) contacts; past that, only the first \(Self.maxRows.formatted()) are included. Narrow the filters to export the rest separately.")
            }
            Section {
                Picker("Format", selection: $fileType) {
                    ForEach(["csv", "xlsx", "json"], id: \.self) { Text($0.uppercased()).tag($0) }
                }
                let keys = ["id", "email", "first_name", "last_name", "company", "phone", "subscribed", "categories", "campaigns",
                            "created_at", "updated_at"] + (leadColumnsApply ? Self.leadFields : [])
                WorkspaceChecks(title: "Columns", options: keys.map { ($0, $0.workspaceLabel) }, selected: $fields)
            } header: {
                Text("File")
            } footer: {
                Text("Lead status and engagement columns need a filtered export of exactly one campaign, so they show only then.")
            }
            ContactExportExtraColumns(custom: $custom, social: $social, suggested: page.root.strings("data"), suggestionIssue: nil)
            Section {
                if let refusal { Text(refusal).font(.footnote).foregroundStyle(WTheme.warning) }
                WorkspaceExport(title: "Save contacts", path: "contacts/export", filename: "contacts.\(fileType)", bodyFields: request)
                    .disabled(refusal != nil)
            }
        }
    }
}

struct ContactFilterFields: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var data: WorkspaceDocument

    /// `mailhost.Host` values the search accepts; any other is refused.
    private static let mailHosts = ["google_workspace", "gmail", "microsoft365", "outlook", "zoho", "yahoo", "aol", "icloud", "fastmail",
                                    "godaddy", "namecheap", "ionos", "hostinger", "ovh", "migadu", "purelymail", "rackspace", "yandex",
                                    "gmx", "proton", "other"]

    var body: some View {
        WorkspaceFields(data: $data, fields: [.init("query", "Search")])
        // Listing campaigns takes the campaigns read role; without it the filter is not offered.
        if env.session.can(.viewCampaigns) {
            WorkspaceFields(data: $data, fields: [.init("campaign_ids", "In every one of these campaigns", .many(.campaigns))])
        }
        WorkspaceFields(data: $data, fields: [
            .init("category_ids", "Labels", .many(.labels)),
            .init("segment_ids", "Segments", .many(.segments)), .init("verification_status", "Verification", .choice(["valid", "risky", "invalid", "unknown"])),
            .init("min_campaigns", "Minimum campaigns", .number), .init("max_campaigns", "Maximum campaigns", .number),
            .init("mail_hosts", "Email providers", .multi(Self.mailHosts)),
            .init("created_after", "Created after", .timestamp), .init("created_before", "Created before", .timestamp),
            .init("updated_after", "Updated after", .timestamp), .init("updated_before", "Updated before", .timestamp)
        ])
        WorkspaceBooleanFilter(title: "Subscribed", value: $data["subscribed"])
    }
}

struct ContactOperations: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    var contactName: String?

    var body: some View {
        let path = "contacts/\(id)"
        List {
            NavigationLink("Verification") { ContactVerificationView(contactID: id) }
            NavigationLink("Segments") {
                WorkspaceScreen("Membership", .init("\(path)/segments")) { page, load in
                    WorkspaceRows(page.rows, empty: "No segments created.") { row in
                        ContactSegmentMembership(contactID: id, contactName: contactName ?? "this contact", segment: row) { load.reload() }
                    }
                }
            }
            NavigationLink("Research") { ContactResearchView(contactID: id, contactName: contactName ?? "this contact") }
            NavigationLink("Connected CRM") { CRMContactView(id: id) }
            NavigationLink("Salesforce") { ContactSalesforceView(contactID: id) }
            if env.session.can(.useIntegrations) {
                NavigationLink("CompanyEnrich") { ContactCompanyEnrichView(contactID: id) }
            }
            NavigationLink("Social activity") { ContactSocialActivity(contactID: id) }
            if env.session.can(.accessUnibox) {
                NavigationLink("Social messages") { SocialInbox(contact: id) }
            }
            NavigationLink("Campaign activity") { ContactCampaignActivity(contactID: id, contactName: contactName ?? "") }
            NavigationLink("CRM activity") { ContactCRMActivity(contactID: id) }
        }
        .navigationTitle("Contact tools")
    }
}

/// One contact's manual membership of one segment, reviewed then sent once with an Idempotency-Key bound to the context it was confirmed in.
private struct ContactSegmentMembership: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String
    let contactName: String
    let segment: WorkspaceDocument
    let reload: () -> Void

    private struct Plan: Identifiable {
        let id = UUID()
        let grant: ContactSelectionGrant
        let segmentID: String
        let segmentName: String
        let mode: String
    }

    private struct ModeExtra: Encodable { let mode: String }

    @State private var plan: Plan?
    @State private var asking = false
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    @State private var done: String?

    private var manage: Bool { ContactSelectionAccess(session: env.session).manage }

    private func label(_ mode: String) -> String {
        switch mode {
        case "include": "Always include"
        case "exclude": "Always exclude"
        default: "Follow rules"
        }
    }

    var body: some View {
        DisclosureGroup {
            if manage {
                ForEach(["include", "exclude", "auto"], id: \.self) { mode in
                    Button(label(mode)) { review(mode) }
                        .frame(minHeight: 44)
                        .disabled(action.busy || send.uncertain)
                }
            } else if env.session.can(.manageContacts) {
                Text("This workspace is paused or your access is limited, so membership can't be changed right now.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            if let failure = send.failure {
                Label(failure.message, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                ContactKeyedUncertainActions(send: send, busy: action.busy, what: "this contact's membership", resend: {
                    if let plan { run(plan) }
                }) {
                    send.forget()
                    plan = nil
                }
            }
            if let done {
                Label(done, systemImage: "checkmark.circle").font(.footnote).foregroundStyle(WTheme.positive)
            }
            WorkspaceFacts(record: segment, keys: ["mode", "member"])
        } label: {
            WorkspaceRow(segment.displayTitle, value: segment.flag("member") ? "Member" : "Outside")
        }
        .confirmationDialog(plan.map { "\(label($0.mode)) \(contactName) in \($0.segmentName)?" } ?? "",
                            isPresented: $asking, titleVisibility: .visible, presenting: plan) { plan in
            Button(label(plan.mode)) { run(plan) }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.mode == "auto"
                 ? "The segment's rules decide again. A linked campaign can enrol the contact if they match."
                 : "Stays that way whatever the rules say, until set back to follow the rules. A linked campaign picks up an include within a couple of minutes; an exclude stops new enrolment but keeps an existing lead.")
        }
        .workspaceAction(action)
        .task { await send.capture(env.api) }
    }

    /// Freezes the change for the member, contact, segment and mode on screen.
    private func review(_ mode: String) {
        // An uncertain change is never silently replaced; it is checked, resent or started over on purpose.
        guard manage, !action.busy, !send.uncertain,
              let grant = ContactSelectionGrant.single(id: contactID, name: contactName, session: env.session) else { return }
        send.clearSettled()
        done = nil
        plan = Plan(grant: grant, segmentID: segment.recordID, segmentName: segment.displayTitle, mode: mode)
        asking = true
    }

    private func problem(_ plan: Plan, _ session: SessionStore) -> String? {
        if let problem = plan.grant.problem(session) { return problem }
        guard ContactSelectionAccess(session: session).manage else {
            return "Your role or the workspace no longer allows changing segments, so nothing was sent."
        }
        guard plan.grant.target.selection.contacts == [contactID], plan.segmentID == segment.recordID else {
            return "This change no longer matches the contact and segment on screen, so nothing was sent."
        }
        return nil
    }

    private func run(_ plan: Plan) {
        guard !action.busy else { return }
        let session = env.session
        if let problem = problem(plan, session) { send.block(problem); return }
        let request = ContactSelectionRequest(selection: plan.grant.target.selection, extra: ModeExtra(mode: plan.mode))
        guard let post = send.prepare("segments/\(plan.segmentID)/members", request, grant: plan.grant) else { return }
        let attempt = send.begin(post)
        let lost = "Warmbly didn't answer, so this may already be set. Send the same change again to ask Warmbly for the first answer, or check the segment."
        action.run({
            if let problem = problem(plan, session) { send.stopped(problem, attempt: attempt); return }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                send.fail(CancellationError(), lostText: lost, attempt: attempt)
                throw CancellationError()
            } catch {
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { reload() }
                return
            }
            guard let text = ContactSegmentWriteOutcome.text(answer.record, mode: plan.mode, segment: plan.segmentName,
                                                             chosen: 1, explicit: true) else {
                send.unreadable(attempt)
                reload()
                return
            }
            guard send.succeeded(attempt) else { return }
            done = text
            reload()
        }, in: post.owner.orgID)
    }
}

// MARK: - Activity timelines

/// GET /contacts/:id/campaigns: lead status and next step per campaign, with pause or resume for roles that hold leads.
private struct ContactCampaignActivity: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String
    var contactName = ""

    /// A reply being recorded or read, with the screen to refresh after it.
    private struct Replying: Identifiable {
        let target: ExternalReplyTarget
        let load: WorkspaceLoad
        var id: UUID { target.id }
    }

    @State private var replying: Replying?

    /// The campaign a pause is being set up for, with the screen to refresh after it.
    private struct Pausing: Identifiable {
        let campaignID: String
        let load: WorkspaceLoad
        var id: String { campaignID }
    }

    @State private var pausing: Pausing?
    @State private var checking: String?
    @State private var notice: String?

    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    var body: some View {
        WorkspaceScreen("Campaigns", .init("contacts/\(contactID)/campaigns")) { page, load in
            WorkspaceRows(page.rows, empty: "Not in any campaign.") { row in
                DisclosureGroup {
                    let total = row.int("total_steps")
                    if total > 0 { LabeledContent("Steps sent", value: "\(row.int("completed_steps")) of \(total)") }
                    ContactFact("Campaign", row.text("campaign_status").workspaceLabel)
                    ContactFact("Sent from", row.text("sender_email"))
                    ContactFact("Last activity", [row.text("last_action").workspaceLabel, ContactWhen.text(row.text("last_action_at"))]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    ContactCampaignLine(row: row)
                    ContactCampaignSteps(row: row)
                    copied(row)
                    if !row.text("failure_reason").isEmpty {
                        Text(row.text("failure_reason")).foregroundStyle(WTheme.negative)
                    }
                    replyControl(row, load: load)
                    controls(row, load: load)
                    if access.view, !row.text("campaign_id").isEmpty {
                        NavigationLink {
                            FormLinkedRecord(kind: .campaign, id: row.text("campaign_id"))
                        } label: {
                            Label("Open campaign", systemImage: "paperplane")
                        }
                    }
                } label: {
                    WorkspaceRow(row.text("campaign_name", "Campaign"), ContactCampaignLine.text(row), symbol: "paperplane",
                                 value: ContactLeadStatus.label(row.text("lead_status").isEmpty ? nil : row.text("lead_status")))
                }
            }
        }
        .sheet(item: $pausing) { target in
            NavigationStack {
                CampaignLeadHoldEditor(campaignID: target.campaignID, contactIDs: [contactID]) { target.load.reload() }
            }.environment(\.editorInSheet, true)
        }
        .sheet(item: $replying) { item in
            ExternalReplySheet(target: item.target) { item.load.reload() }
        }
        .alert("Not paused", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    /// Who this lead's emails copy; a copied contact gets these threads, not a sequence of their own.
    @ViewBuilder
    private func copied(_ row: WorkspaceDocument) -> some View {
        let cc = row.rows("cc")
        if !cc.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Copied on these emails").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(cc.enumerated()), id: \.offset) { _, person in
                    let name = [person.text("first_name"), person.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
                    let state = person.text("status")
                    Text([name.isEmpty ? person.text("email") : "\(name) (\(person.text("email")))",
                          state == "active" || state.isEmpty ? "" : state.workspaceLabel + ", not copied"]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// Recorded by hand, also while the lead is held; a role that can't manage campaigns only reads a saved reply.
    @ViewBuilder
    private func replyControl(_ row: WorkspaceDocument, load: WorkspaceLoad) -> some View {
        let reply = ExternalReply(row.object("external_reply"))
        let campaignID = row.text("campaign_id")
        if !campaignID.isEmpty, reply != nil || access.markReplied {
            Button {
                replying = ExternalReplyTarget(
                    campaignID: campaignID, campaignName: row.text("campaign_name", "Campaign"), contactIDs: [contactID],
                    name: contactName.isEmpty ? "This contact" : contactName, reply: reply, session: env.session
                ).map { Replying(target: $0, load: load) }
            } label: {
                Label(reply?.label ?? "Mark as replied", systemImage: reply == nil ? "arrowshape.turn.up.left" : "checkmark")
            }
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            .accessibilityHint(reply == nil ? "" : access.markReplied ? "View or undo" : "View details")
        }
    }

    /// Resume while held, pause while a next step is scheduled; nothing for a role that cannot hold leads.
    @ViewBuilder
    private func controls(_ row: WorkspaceDocument, load: WorkspaceLoad) -> some View {
        let campaignID = row.text("campaign_id")
        let hold = row.object("hold")
        if access.holdLeads, !campaignID.isEmpty {
            if !hold.isEmpty {
                WorkspaceButton("Resume sending", symbol: "play.circle",
                                confirmation: hold.text("source") == "cc" ? Self.ccResume : "Release this hold and resume sending to this lead?") {
                    try await env.api.change(.post, "campaigns/\(campaignID)/leads/\(contactID)/resume")
                    load.reload()
                }
            } else if Self.canBePaused(row) {
                Button {
                    Task { await beginPause(campaignID, load: load) }
                } label: {
                    if checking == campaignID {
                        HStack(spacing: 8) { ProgressView(); Text("Checking…") }
                    } else {
                        Label("Pause this lead", systemImage: "pause.circle")
                    }
                }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .disabled(checking != nil)
            }
        }
    }

    /// Pausing replaces a hold, so one placed since the list loaded is read first and kept rather than overwritten.
    private func beginPause(_ campaignID: String, load: WorkspaceLoad) async {
        guard let owner = env.session.workspaceOwner else { return }
        checking = campaignID
        defer { if checking == campaignID { checking = nil } }
        do {
            let current: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) {
                try await env.api.get("campaigns/\(campaignID)/leads/\(contactID)/hold")
            }
            guard owner == env.session.workspaceOwner, access.holdLeads else { return }
            if current.record.object("hold").isEmpty {
                pausing = Pausing(campaignID: campaignID, load: load)
            } else {
                notice = "This lead was paused in the meantime, so the existing hold was kept."
                load.reload()
            }
        } catch {
            guard owner == env.session.workspaceOwner, !ContactAccess.isAbandoned(error) else { return }
            notice = error.localizedDescription
        }
    }

    /// Mirrors the dashboard: pausable only while the scheduler reports a next step.
    private static func canBePaused(_ row: WorkspaceDocument) -> Bool {
        row.object("hold").isEmpty && row.text("ended_reason").isEmpty && !row.object("next").isEmpty
            && row.text("campaign_status") != "completed"
    }

    /// Resuming a lead held because it is copied on another lead's thread starts a second sequence.
    private static let ccResume =
        "Start this contact's own sequence as well? They will get two threads from this campaign: their own, and the one they are copied on."
}

/// Each step with this contact's progress (`ContactCampaignStep`): sent, sending, failed or still to come.
private struct ContactCampaignSteps: View {
    let row: WorkspaceDocument

    var body: some View {
        let steps = row.rows("steps")
        let nextID = row.object("next").text("step_id")
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    let state = Self.state(step)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: state.symbol).foregroundStyle(state.tone.color).font(.footnote)
                        VStack(alignment: .leading, spacing: 1) {
                            Text([step.text("label", "Step"), step.text("subject")].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.subheadline).lineLimit(2)
                            let facts = Self.facts(step, state: state, isNext: !nextID.isEmpty && nextID == step.text("id"))
                            if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private enum StepState {
        case sent, sending, failed, pending
        var symbol: String {
            switch self {
            case .sent: "checkmark.circle.fill"
            case .sending: "clock.fill"
            case .failed: "xmark.octagon.fill"
            case .pending: "circle"
            }
        }
        var tone: Tone {
            switch self {
            case .sent: .sky
            case .sending: .amber
            case .failed: .rose
            case .pending: .slate
            }
        }
    }

    /// The dashboard's order: sent wins, then in flight, then a failure with nothing sent.
    private static func state(_ step: WorkspaceDocument) -> StepState {
        if !step.text("sent_at").isEmpty { return .sent }
        if step.flag("in_flight") { return .sending }
        if !step.text("failed_at").isEmpty { return .failed }
        return .pending
    }

    private static func facts(_ step: WorkspaceDocument, state: StepState, isNext: Bool) -> String {
        var out: [String] = []
        let sent = ContactWhen.text(step.text("sent_at"))
        if !sent.isEmpty {
            let from = step.text("sender_email")
            out.append("sent \(sent)\(from.isEmpty ? "" : " from \(from)")")
        }
        if !step.text("opened_at").isEmpty { out.append("opened") }
        if !step.text("clicked_at").isEmpty { out.append("clicked") }
        if !step.text("replied_at").isEmpty { out.append("replied") }
        if !step.text("bounced_at").isEmpty { out.append("bounced") }
        if state == .failed {
            let attempts = step.int("attempts")
            out.append("failed \(attempts > 0 ? "\(attempts)×" : "") \(ContactWhen.text(step.text("failed_at")))".trimmingCharacters(in: .whitespaces))
        }
        if state == .sending { out.append("sending") }
        if isNext, state != .failed { out.append("next") }
        return out.joined(separator: " · ")
    }
}

/// A campaign row's state line: the hold, else the next step and its timing, else why it ended.
private struct ContactCampaignLine: View {
    let row: WorkspaceDocument

    var body: some View {
        let hold = row.object("hold")
        Label(Self.text(row), systemImage: hold.isEmpty ? (row.object("next").isEmpty ? "flag.checkered" : "clock") : "pause.circle.fill")
            .font(.subheadline)
            .foregroundStyle(hold.isEmpty ? Color.secondary : WTheme.special)
            .fixedSize(horizontal: false, vertical: true)
        let constraint = row.object("next").text("constraint")
        if hold.isEmpty, !constraint.isEmpty {
            Text(constraint).font(.footnote).foregroundStyle(.secondary)
        }
    }

    static func text(_ row: WorkspaceDocument) -> String {
        let hold = row.object("hold")
        if !hold.isEmpty { return holdSummary(hold) }
        // A failed lead is finished: its failure is never shown as an upcoming send.
        if row.text("lead_status") == "failed" {
            let reason = row.text("failure_reason", row.text("ended_reason"))
            return reason.isEmpty ? "Sending failed" : "Sending failed · \(reason)"
        }
        let next = row.object("next")
        if !next.isEmpty {
            let stepID = next.text("step_id")
            if !stepID.isEmpty, let step = row.rows("steps").first(where: { $0.text("id") == stepID }),
               step.text("sent_at").isEmpty, !step.text("failed_at").isEmpty {
                let attempts = step.int("attempts")
                return "Retrying \(next.text("step_label", "the next step")) after \(attempts > 1 ? "\(attempts) failed attempts" : "a failed attempt")"
            }
            var when = ""
            switch next.text("state") {
            case "due": when = "due"
            case "paused", "blocked": when = next.text("constraint", next.text("state"))
            default:
                when = ContactWhen.text(next.text("not_before"))
                if when.isEmpty { when = next.text("constraint") }
            }
            let label = next.text("step_label", "Next step")
            return "Next: \(label)" + (when.isEmpty ? "" : " · \(when)")
        }
        return row.text("ended_reason", "Nothing scheduled")
    }

    /// The same sentence the dashboard gives a held lead: why it is parked and when it lifts.
    static func holdSummary(_ hold: WorkspaceDocument) -> String {
        let reason = hold.text("reason")
        switch hold.text("source") {
        case "review": return "Waiting for review · their first email goes out once someone approves it"
        case "cc":
            return reason.isEmpty
                ? "Copied on another lead's emails · none of their own are sent"
                : "Copied on the emails to \(reason) · none of their own are sent"
        default: break
        }
        let what: String
        switch hold.text("source") {
        case "out_of_office": what = "Out of office"
        case "crm": what = reason.isEmpty ? "Held by your CRM" : "Held"
        default: what = "Paused"
        }
        let why = reason.isEmpty ? "" : " · \(reason)"
        let until = ContactWhen.text(hold.text("until"))
        return until.isEmpty ? "\(what)\(why) · until someone resumes it" : "\(what)\(why) · until \(until)"
    }
}

/// GET /social/contacts/:id/activity: social steps and conversations, newest first.
private struct ContactSocialActivity: View {
    @Environment(AppEnvironment.self) private var env
    let contactID: String

    var body: some View {
        WorkspaceScreen("Social activity", .init("social/contacts/\(contactID)/activity", key: "actions")) { page, _ in
            let conversations = page.root.rows("conversations")
            if page.rows.isEmpty && conversations.isEmpty {
                Text("No social steps or conversations with this contact yet.").foregroundStyle(.secondary)
            }
            if !conversations.isEmpty {
                Section("Conversations") {
                    ForEach(Array(conversations.enumerated()), id: \.offset) { _, row in
                        let label = WorkspaceRow(row.text("channel").workspaceLabel,
                                                 row.text("last_message_preview"),
                                                 symbol: "bubble.left.and.bubble.right",
                                                 value: row.int("unread_count") > 0 ? "\(row.int("unread_count")) unread" : ContactWhen.text(row.text("last_message_at")))
                        // The conversation opens like it does from the social inbox, which takes Access Unibox.
                        if env.session.can(.accessUnibox), !row.recordID.isEmpty {
                            NavigationLink { SocialThread(thread: row) } label: { label }
                        } else {
                            label
                        }
                    }
                }
            }
            if !page.rows.isEmpty {
                Section("Steps") {
                    ForEach(Array(page.rows.enumerated()), id: \.offset) { _, row in
                        let status = row.text("status")
                        // A reason is shown only for a step that did not happen; queued and finished times stay distinct.
                        let reason = status == "failed" || status == "skipped"
                            ? [row.text("reason"), row.text("skip_reason").workspaceLabel, row.text("error_code").workspaceLabel].first { !$0.isEmpty } ?? ""
                            : ""
                        let completed = ContactWhen.text(row.text("completed_at"))
                        let queued = ContactWhen.text(row.text("queued_at", row.text("created_at")))
                        let when = completed.isEmpty ? (queued.isEmpty ? "" : "Queued \(queued)") : "Finished \(completed)"
                        let detail = [row.text("campaign_name"), when, reason].filter { !$0.isEmpty }.joined(separator: " · ")
                        let label = WorkspaceRow("\(ContactSocialChannel.named(row.text("channel")).label) \(row.text("type").workspaceLabel.lowercased())", detail,
                                                 symbol: "person.wave.2", value: Self.outcome(status))
                        ContactLinked(campaignID: row.text("campaign_id")) { label }
                    }
                }
            }
        }
    }
}

extension ContactSocialActivity {
    static func outcome(_ status: String) -> String {
        switch status {
        case "pending", "queued": "Queued"
        case "running": "In progress"
        case "succeeded": "Done"
        case "failed": "Failed"
        case "skipped": "Skipped"
        case "cancelled": "Cancelled"
        case "expired": "Expired"
        default: status.workspaceLabel
        }
    }
}

/// GET /contacts/:id/activities: the CRM timeline, with who did it and what it carried.
private struct ContactCRMActivity: View {
    let contactID: String

    var body: some View {
        WorkspaceScreen("Activity", .init("contacts/\(contactID)/activities")) { page, _ in
            WorkspaceRows(page.rows, empty: "No activity recorded yet.") { row in
                let metadata = row.object("metadata")
                let who = [row.object("user").text("first_name"), row.object("user").text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
                let title = row.text("activity_type").workspaceLabel
                if metadata.isEmpty {
                    WorkspaceRow(title, [who, ContactWhen.text(row.text("created_at"))].filter { !$0.isEmpty }.joined(separator: " · "), symbol: "clock")
                } else {
                    DisclosureGroup {
                        WorkspaceBreakdown(record: metadata)
                        ContactActivityLinks(metadata: metadata)
                    } label: {
                        WorkspaceRow(title, [metadata.text("campaign_name", metadata.text("subject", metadata.text("title"))), who,
                                             ContactWhen.text(row.text("created_at"))].filter { !$0.isEmpty }.joined(separator: " · "),
                                     symbol: "clock")
                    }
                }
            }
        }
    }
}

/// The deal, task or campaign a CRM activity names; each opens only for a role that can read it, and a deleted one shows as unavailable.
private struct ContactActivityLinks: View {
    @Environment(AppEnvironment.self) private var env
    let metadata: WorkspaceDocument

    var body: some View {
        // Deals and tasks are read with View contacts, which this screen already needs.
        if !metadata.text("deal_id").isEmpty {
            NavigationLink {
                CRMRecordDetails(kind: .deals, id: metadata.text("deal_id"))
            } label: {
                Label(metadata.text("deal_name", "Open deal"), systemImage: "briefcase")
            }
        }
        if !metadata.text("task_id").isEmpty {
            NavigationLink {
                CRMRecordDetails(kind: .tasks, id: metadata.text("task_id"))
            } label: {
                Label(metadata.text("task_title", metadata.text("title", "Open task")), systemImage: "checklist")
            }
        }
        if env.session.can(.viewCampaigns), !metadata.text("campaign_id").isEmpty {
            NavigationLink {
                FormLinkedRecord(kind: .campaign, id: metadata.text("campaign_id"))
            } label: {
                Label(metadata.text("campaign_name", "Open campaign"), systemImage: "paperplane")
            }
        }
    }
}

/// A row that opens its campaign when the server named one and the member can read campaigns.
private struct ContactLinked<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let campaignID: String
    @ViewBuilder let label: () -> Content

    var body: some View {
        if env.session.can(.viewCampaigns), !campaignID.isEmpty {
            NavigationLink { FormLinkedRecord(kind: .campaign, id: campaignID) } label: { label() }
        } else {
            label()
        }
    }
}

/// One labelled fact, left out when it has no value.
private struct ContactFact: View {
    let label: String
    let value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }

    var body: some View {
        if !value.isEmpty { LabeledContent(label, value: value) }
    }
}

/// A server timestamp in the member's locale; empty when it is missing or unreadable.
enum ContactWhen {
    static func text(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        guard let date = (try? withFraction.parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw)) else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
