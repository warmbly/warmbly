import SwiftUI

struct CampaignToolsView: View {
    @Environment(AppEnvironment.self) private var env
    let detail: CampaignDetailStore
    @State private var preflight: WorkspaceDocument?
    @State private var verification: WorkspaceDocument?
    private var path: String { "campaigns/\(detail.campaign.id)" }
    private var access: CampaignAccess { CampaignAccess(session: env.session) }

    var body: some View {
        List {
            if access.preflight || access.estimate {
                Section("Before sending") {
                    if access.estimate {
                        NavigationLink { CampaignEstimateView(campaign: detail.campaign) } label: {
                            Label("Sending estimate", systemImage: "calendar.badge.clock")
                        }
                    }
                    if access.preflight {
                        WorkspaceButton("Run preflight", symbol: "checkmark.shield") {
                            preflight = try await env.api.change(.post, "\(path)/preflight").record
                        }
                        if let preflight {
                            LabeledContent(preflight.flag("passed") ? "Passed" : "Needs attention", value: preflight.text("score"))
                            ForEach(Array(preflight.rows("checks").enumerated()), id: \.offset) { _, check in
                                WorkspaceRow(check.text("message", check.text("key").workspaceLabel), check.text("remediation"),
                                             symbol: check.flag("passed") ? "checkmark.circle" : "exclamationmark.triangle",
                                             color: check.flag("passed") ? WTheme.positive : WTheme.warning)
                            }
                        }
                    }
                    if access.testSend {
                        NavigationLink { CampaignTestSendView(campaignID: detail.campaign.id) } label: {
                            Label("Send a test email", systemImage: "paperplane")
                        }
                    }
                }
            }
            if access.readExtras {
                Section("Audience and copy") {
                    NavigationLink("Linked segments") { CampaignLinks(path: path, social: false, live: detail.campaign.status == "active") }
                    NavigationLink("Social accounts") { CampaignLinks(path: path, social: true, live: detail.campaign.status == "active") }
                    NavigationLink("Attachments") { CampaignFiles(path: path, campaignID: detail.campaign.id) }
                    NavigationLink("A/B variants") { CampaignVariants(path: path, campaignID: detail.campaign.id) }
                    NavigationLink("Forms") { CampaignFormsView(campaignID: detail.campaign.id) }
                    if access.duplicate {
                        NavigationLink("Duplicate campaign") {
                            WorkspaceForm("Duplicate campaign", method: .post, path: "\(path)/duplicate",
                                          fields: [.init("name", "New draft name")], submit: "Duplicate")
                        }
                    }
                    if env.session.memberships.count > 1 {
                        NavigationLink("Copy to workspaces") {
                            CopyToWorkspaces(subject: .campaign(id: detail.campaign.id, name: detail.campaign.name))
                        }
                    }
                }
                Section("Delivery") {
                    if access.editPreferences {
                        NavigationLink("Sending preferences") { CampaignPreferences(detail: detail) }
                        WorkspaceButton("Verify tracking domain", symbol: "globe") {
                            verification = try await env.api.change(.post, "\(path)/tracking-domain/verify").record
                            await detail.refresh(env.api)
                        }
                        if let verification {
                            WorkspaceFacts(record: verification, keys: ["tracking_domain", "status", "message", "cname_target", "txt_name", "txt_value", "observed"])
                        }
                    }
                    NavigationLink("Advanced settings") {
                        OutreachSettingsView(path: "\(path)/advanced", campaign: true)
                    }
                    NavigationLink("Placement monitor") { CampaignPlacementMonitorView(campaignID: detail.campaign.id) }
                }
            } else {
                Section("A/B variants") {
                    NavigationLink("A/B variants") { CampaignVariants(path: path, campaignID: detail.campaign.id) }
                }
            }
            Section("Activity") {
                let id = detail.campaign.id
                if access.readExtras {
                    NavigationLink { CampaignSendPlanView(campaignID: id) } label: {
                        Label("Sending plan", systemImage: "gauge.with.dots.needle.50percent")
                    }
                    NavigationLink { CampaignLeadTimezonesView(campaignID: id) } label: {
                        Label("Lead timezones", systemImage: "globe")
                    }
                }
                if access.readLogs {
                    NavigationLink { CampaignLogsView(campaignID: id) } label: {
                        Label("Campaign logs", systemImage: "list.bullet.rectangle")
                    }
                }
                if access.readExtras {
                    NavigationLink { CampaignWarmupPlacementView(campaignID: id) } label: {
                        Label("Warmup placement", systemImage: "tray.and.arrow.down")
                    }
                }
                if access.readABAnalysis {
                    NavigationLink { CampaignABAnalysisView(campaignID: id) } label: {
                        Label("A/B analysis", systemImage: "chart.bar.xaxis")
                    }
                }
            }
        }
        .navigationTitle("Campaign tools")
    }
}

struct CampaignPreferences: View {
    @Environment(AppEnvironment.self) private var env
    let detail: CampaignDetailStore
    @State private var data: WorkspaceDocument = [:]
    @State private var original: WorkspaceDocument?
    @State private var error: String?
    private var path: String { "campaigns/\(detail.campaign.id)" }

    var body: some View {
        WorkspaceEditor("Sending preferences", valid: original != nil, save: {
            let changes = data.filter { original?[$0.key] != $0.value }
            if !changes.isEmpty {
                try await env.api.change(.patch, path, changes)
                await detail.refresh(env.api)
            }
        }) {
            if let error {
                Text(error).foregroundStyle(WTheme.negative)
                Button("Retry") { Task { await load() } }
            } else if original == nil {
                ProgressView()
            } else {
                Section("Organization") {
                    WorkspaceFields(data: $data, fields: [
                        .init("folders", "Folders", .many(.folders)), .init("cc", "CC", .strings),
                        .init("bcc", "BCC", .strings), .init("follow_up_sender", "Follow-up sender", .choice(["same", "same_domain", "rotate"])),
                        .init("unsubscribe_mode", "Opt-out", .choice(["inherit", "text", "link", "off"]))
                    ])
                }
                Section("Schedule") {
                    WorkspaceFields(data: $data, fields: [
                        .init("start_date", "Start date", .timestamp), .init("end_date", "End date", .timestamp),
                        .init("timezone_mode", "Use timezone of", .choice(["campaign", "recipient"])),
                        .init("timezone", "Campaign timezone", .options([("", "Workspace default")] + TimeZone.knownTimeZoneIdentifiers.map { ($0, $0) })),
                        .init("entry_delay_minutes", "First email delay in minutes", .number),
                        .init("continuous", "Keep running as new leads arrive", .toggle)
                    ])
                }
                Section("Lead order and stopping") {
                    WorkspaceFields(data: $data, fields: [
                        .init("contact_order_by", "Sort by", .choice(["created_at", "email", "name", "custom_field"])),
                        .init("contact_order_dir", "Order", .options([("asc", "Ascending"), ("desc", "Descending")])),
                        .init("stop_on_meeting", "Stop on meeting", .toggle),
                        .init("stop_on_company_reply", "Stop on company reply", .toggle)
                    ])
                    if data.text("contact_order_by") == "custom_field" {
                        WorkspaceFields(data: $data, fields: [.init("contact_order_field", "Custom field")])
                    }
                }
                Section("Tracking") {
                    WorkspaceFields(data: $data, fields: [
                        .init("tracking_domain", "Tracking domain"), .init("utm_tracking", "UTM tracking", .toggle),
                        .init("utm_source", "Source"), .init("utm_medium", "Medium"), .init("utm_campaign", "Campaign")
                    ])
                }
                Section("Automatic pause") {
                    WorkspaceFields(data: $data, fields: [
                        .init("guardrail_enabled", "Pause on thresholds", .toggle),
                        .init("guardrail_bounce_rate_max", "Maximum bounce rate", .decimal),
                        .init("guardrail_complaint_rate_max", "Maximum complaint rate", .decimal),
                        .init("guardrail_reply_rate_min", "Minimum reply rate", .decimal),
                        .init("guardrail_min_sample", "Minimum sample", .number),
                        .init("guardrail_window_days", "Days to consider", .number)
                    ])
                }
            }
        }
        .task { if original == nil { await load() } }
    }

    private func load() async {
        error = nil
        do {
            data = try await env.api.get(path)
            original = data
        } catch { self.error = error.localizedDescription }
    }
}

/// Linked segments or social accounts, named from what the member can read; a choice survives reloads and flags concurrent changes.
private struct CampaignLinks: View {
    @Environment(AppEnvironment.self) private var env
    let path: String
    let social: Bool
    var live = false
    /// The member's unsaved choice, and the links it started from.
    @State private var selection: [String]?
    @State private var base: [String]?
    @State private var outcome: String?
    @State private var socialNames: [String: String] = [:]
    /// Every account this member may read was named, so a missing name really is gone.
    @State private var namesComplete = false
    @State private var namesLoading = false
    @State private var namesIssue: String?
    @State private var namesRevision = 0
    /// Who the names were read for; they never carry into another member or workspace.
    @State private var namesOwner: WorkspaceOwner?

    private struct NamesKey: Equatable {
        let owner: WorkspaceOwner?
        let readable: Bool
        let revision: Int
    }

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var title: String { social ? "Social accounts" : "Linked segments" }
    private var endpoint: String { path + (social ? "/social-accounts" : "/segments") }
    private var canPick: Bool { social ? access.pickSocial : access.pickSegments }

    var body: some View {
        WorkspaceScreen(title, .init(endpoint)) { page, load in
            let current = social ? page.root.strings("account_ids") : page.rows.map { $0.text("segment_id") }
            let chosen = selection ?? current
            if let outcome {
                Section { Label(outcome, systemImage: "checkmark.circle").foregroundStyle(WTheme.positive) }
            }
            if let base, Set(base) != Set(current) {
                Section {
                    Label("Someone changed these links since you started. Saving replaces them with your choice.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.warning)
                    Button("Discard my changes") { selection = nil; self.base = nil }
                }
            }
            if access.editAudience, canPick {
                Section {
                    WorkspaceSelection(title: social ? "Accounts" : "Segments", source: social ? .social : .segments, multiple: true,
                                       selected: Binding(get: { chosen }, set: { value in
                                           if selection == nil { base = current }
                                           selection = value
                                       }))
                    save(current: current, chosen: chosen, load: load)
                } footer: {
                    Text(social ? "Social steps run from these accounts." : liveNote)
                }
            } else if access.editAudience, !social, !current.isEmpty {
                Section {
                    save(current: current, chosen: chosen, load: load)
                } footer: {
                    Text("Choosing more segments needs access to contacts. You can unlink the ones listed below. \(liveNote)")
                }
            }
            if social {
                socialList(current, chosen: chosen)
            } else {
                Section("Linked") {
                    WorkspaceRows(page.rows, empty: "No linked segments.") { row in
                        let id = row.text("segment_id")
                        let leaving = !chosen.contains(id)
                        HStack {
                            WorkspaceRow(row.text("name", "Unnamed segment"),
                                         "\(row.int("contact_count").formatted()) members · \(row.int("lead_count").formatted()) leads · \(row.int("held_out_count").formatted()) held out",
                                         symbol: "person.2", color: leaving ? WTheme.inkTertiary : WTheme.accentDeep)
                            if access.editAudience {
                                Button(leaving ? "Keep" : "Unlink") {
                                    if selection == nil { base = current }
                                    selection = leaving ? chosen + [id] : chosen.filter { $0 != id }
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("\(leaving ? "Keep" : "Unlink") \(row.text("name", "segment"))")
                            }
                        }
                    }
                }
            }
        }
        .task(id: NamesKey(owner: env.session.workspaceOwner, readable: access.readSocialAccounts, revision: namesRevision)) {
            await loadNames()
        }
        .onChange(of: env.session.currentOrgID) { selection = nil; base = nil; outcome = nil }
    }

    /// Names for linked accounts. A failed or partial read says so instead of calling the links removed.
    private func loadNames() async {
        let owner = env.session.workspaceOwner
        if owner != namesOwner || !access.readSocialAccounts {
            socialNames = [:]
            namesComplete = false
            namesOwner = owner
        }
        namesIssue = nil
        guard social, access.readSocialAccounts else { return }
        namesLoading = true
        defer { namesLoading = false }
        do {
            let read = try await WorkspaceSource.social.query.fetchEvery(env.api)
            guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
            socialNames = Dictionary(read.rows.map { ($0.recordID, WorkspaceSource.social.name($0)) }) { first, _ in first }
            namesComplete = read.complete
            if !read.complete { namesIssue = "There are more accounts than could be read at once, so some names are missing." }
        } catch is CancellationError {
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            namesIssue = "Couldn't read account names. \(error.localizedDescription)"
        }
    }

    private func socialName(_ id: String) -> String {
        if let name = socialNames[id] { return name }
        if namesComplete { return WorkspaceSource.removed }
        return namesLoading ? "Loading name…" : "Name unavailable"
    }

    private var liveNote: String {
        live ? "This campaign is running: members of a linked segment become leads right away and stay in sync. Leads a detached segment brought are withdrawn unless the campaign already wrote to them or someone added them by hand."
            : "Members of a linked segment become leads and stay in sync. Leads a detached segment brought are withdrawn unless the campaign already wrote to them or someone added them by hand."
    }

    @ViewBuilder
    private func socialList(_ current: [String], chosen: [String]) -> some View {
        Section {
            if current.isEmpty {
                Text("No social accounts are linked.").foregroundStyle(WTheme.inkSecondary)
            } else if access.readSocialAccounts {
                ForEach(current, id: \.self) { id in
                    WorkspaceRow(socialName(id), chosen.contains(id) ? "" : "Unlinked when you save",
                                 symbol: "person.crop.circle")
                }
                if let namesIssue {
                    Label(namesIssue, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                    Button("Try again") { namesRevision += 1 }.disabled(namesLoading)
                }
            } else {
                LabeledContent("Linked accounts", value: "\(current.count)")
            }
        } header: {
            Text("Linked")
        } footer: {
            if !access.readSocialAccounts {
                Text("Account names are shown to members who manage mailboxes.")
            }
        }
    }

    private func save(current: [String], chosen: [String], load: WorkspaceLoad) -> some View {
        let added = Set(chosen).subtracting(current).count
        let removed = Set(current).subtracting(chosen).count
        let message = social
            ? "Link \(chosen.count) social accounts? \(added) added, \(removed) removed.\(namesComplete || !access.readSocialAccounts ? "" : " Accounts shown without a name stay linked unless you removed them.")"
            : "Link \(chosen.count) segments? \(added) added, \(removed) unlinked. \(live ? "This campaign is running, so new members become leads right away." : "")"
        return WorkspaceButton("Save links", symbol: "link", confirmation: message) {
            let response = try await env.api.change(.put, endpoint, [social ? "account_ids" : "segment_ids": .strings(chosen)]).record
            outcome = social
                ? "\(response.strings("account_ids").count) accounts linked."
                : "\(response.rows("data").count) segments linked. \(response.int("added").formatted()) leads added, \(response.int("withdrawn").formatted()) withdrawn\(response.int("contacted") > 0 ? ", \(response.int("contacted").formatted()) already contacted stay" : "")."
            selection = nil
            base = nil
            load.reload()
        }
        .disabled(selection == nil || Set(chosen) == Set(current))
    }
}

/// Files that ride the campaign's emails, each on every email or on one step.
private struct CampaignFiles: View {
    @Environment(AppEnvironment.self) private var env
    let path: String
    let campaignID: String
    @State private var steps: [String] = []
    @State private var names = CampaignStepNames()

    var body: some View {
        let endpoint = "\(path)/attachments"
        let manage = CampaignAccess(session: env.session).editAudience
        WorkspaceScreen("Attachments", .init(endpoint)) { page, load in
            if manage {
                Section {
                    WorkspaceSelection(title: "Only on step", source: .init(query: .init("\(path)/steps")), selected: $steps)
                    WorkspaceUpload(title: "Attach a file", path: endpoint, fields: steps.first.map { ["step_id": $0] } ?? [:],
                                    maxBytes: 15 * 1024 * 1024) { _ in
                        steps = []
                        load.reload()
                    }
                } footer: {
                    Text("With no step chosen, the file goes on every email. Files count toward the workspace's storage.")
                }
            }
            Section("Attached") {
                WorkspaceRows(page.rows, empty: "No attachments.") { file in
                    DisclosureGroup {
                        if let url = URL(string: file.text("url")), url.scheme == "https" { Link("Open file", destination: url) }
                        if manage {
                            WorkspaceButton("Remove file", destructive: true, confirmation: "Remove \(file.text("filename"))? Emails not yet sent go without it.") {
                                try await env.api.change(.delete, "\(endpoint)/\(file.recordID)")
                                load.reload()
                            }
                        }
                    } label: {
                        WorkspaceRow(file.text("filename", "File"), subtitle(file), symbol: "paperclip")
                    }
                }
            }
        }
        .task(id: env.session.workspaceOwner) {
            names = await CampaignStepNames.load(env.api, campaignID: campaignID, variants: false)
        }
    }

    private func subtitle(_ file: WorkspaceDocument) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(file.int("size")), countStyle: .file)
        let scope = file.text("step_id").isEmpty ? "Every email" : names.step(file.text("step_id"))
        return [size, file.text("mime_type"), scope].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// A step's arms by name: the Original (its share row, when one was set) and every variant.
private struct CampaignVariants: View {
    @Environment(AppEnvironment.self) private var env
    let path: String
    let campaignID: String
    @State private var names = CampaignStepNames()

    var body: some View {
        let endpoint = "\(path)/ab-variants"
        let manage = CampaignAccess(session: env.session).editAdvanced
        WorkspaceScreen("A/B variants", .init(endpoint)) { page, load in
            if manage {
                Section {
                    NavigationLink("New variant") {
                        CampaignVariantEditor(campaignPath: path, variantID: nil, mode: .variant,
                                              initial: ["weight": .integer(50), "is_active": .bool(true), "is_control": .bool(false)])
                    }
                } footer: {
                    Text("Contacts are split across a step's active arms by weight when they reach the step.")
                }
            }
            if page.rows.isEmpty {
                Text("No variants yet.").foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(groups(page.rows), id: \.key) { group in
                Section(group.key.isEmpty ? "Every step" : names.step(group.key)) {
                    if !group.key.isEmpty {
                        originalRow(step: group.key, control: group.rows.first { $0.flag("is_control") }, manage: manage, load: load)
                    }
                    ForEach(WorkspaceKeyedRow.key(group.rows.filter { !$0.flag("is_control") || group.key.isEmpty })) { item in
                        variantRow(item.row, manage: manage, endpoint: endpoint, load: load)
                    }
                }
            }
        }
        .task(id: env.session.workspaceOwner) {
            names = await CampaignStepNames.load(env.api, campaignID: campaignID, variants: false)
        }
    }

    private struct Group {
        var key: String
        var rows: [WorkspaceDocument]
    }

    private func groups(_ rows: [WorkspaceDocument]) -> [Group] {
        Dictionary(grouping: rows) { $0.text("step_id") }
            .map { Group(key: $0.key, rows: $0.value) }
            .sorted { $0.key.isEmpty ? false : $1.key.isEmpty ? true : names.stepPosition($0.key) < names.stepPosition($1.key) }
    }

    @ViewBuilder
    private func originalRow(step: String, control: WorkspaceDocument?, manage: Bool, load: WorkspaceLoad) -> some View {
        let active = control?.flag("is_active", true) ?? true
        let weight = control.map { "Weight \($0.int("weight"))" } ?? "Default weight"
        if manage {
            NavigationLink {
                CampaignVariantEditor(campaignPath: path, variantID: control?.recordID, mode: .original(step: step),
                                      initial: control ?? ["weight": .integer(100), "is_active": .bool(true)])
            } label: {
                WorkspaceRow("Original", "The step's own email · \(weight)\(active ? "" : " · Paused")", symbol: "envelope")
            }
            if let control, control.recordID.insightNonEmpty != nil {
                WorkspaceButton("Reset the Original's share", confirmation: "Put the Original back at its default weight and into the split?") {
                    try await env.api.change(.delete, "\(path)/ab-variants/\(control.recordID)")
                    load.reload()
                }
            }
        } else {
            WorkspaceRow("Original", "The step's own email · \(weight)\(active ? "" : " · Paused")", symbol: "envelope")
        }
    }

    private func variantRow(_ row: WorkspaceDocument, manage: Bool, endpoint: String, load: WorkspaceLoad) -> some View {
        DisclosureGroup {
            if !row.text("subject").isEmpty { LabeledContent("Subject", value: row.text("subject")) }
            if !row.text("body_plain").isEmpty { Text(row.text("body_plain")).font(.footnote).lineLimit(6) }
            if manage {
                NavigationLink("Edit variant") {
                    CampaignVariantEditor(campaignPath: path, variantID: row.recordID, mode: .variant, initial: row)
                }
                WorkspaceButton("Delete variant", destructive: true, confirmation: "Delete \(row.text("name", "this variant"))? Contacts get the step's other arms.") {
                    try await env.api.change(.delete, "\(endpoint)/\(row.recordID)")
                    load.reload()
                }
            }
        } label: {
            WorkspaceRow(row.text("name", "Unnamed variant"),
                         "Weight \(row.int("weight"))\(row.flag("is_active", true) ? "" : " · Paused")\(row.text("promoted_at").isEmpty ? "" : " · Promoted")",
                         symbol: "square.split.2x1")
        }
    }
}

/// Copies a campaign or templates into other workspaces after an exact review; one in-memory submission at a time, with per-workspace results.
struct CopyToWorkspaces: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let subject: WorkspaceCopySubject
    /// Shows its own Done button, so closing waits for a running copy and asks before dropping an unconfirmed one.
    var presentedInSheet = false

    /// Normalized ids of the chosen destination workspaces.
    @State private var selectedOrgs: Set<String> = []
    @State private var orgSearch = ""
    @State private var withTemplates = false
    @State private var selectedTemplates: Set<String>
    @State private var templateNames: [String: String]
    @State private var templateRows: [WorkspaceCopyNamed]?
    @State private var templatesComplete = true
    @State private var templatesLoading = false
    @State private var templatesIssue: String?
    @State private var templatesRevision = 0
    @State private var templateSearch = ""
    /// The choice being reviewed, frozen when Review was tapped.
    @State private var reviewing: WorkspaceCopyDraft?
    @State private var attempt: WorkspaceCopyAttempt?
    @State private var results: [WorkspaceCopyResult] = []
    @State private var resultsDraft: WorkspaceCopyDraft?
    @State private var unexpectedRows = 0
    @State private var notice: String?
    @State private var confirmStartOver = false
    @State private var confirmClose = false
    @State private var action = WorkspaceAction()

    init(subject: WorkspaceCopySubject, presentedInSheet: Bool = false) {
        self.subject = subject
        self.presentedInSheet = presentedInSheet
        var initial: [WorkspaceCopyNamed] = []
        if case let .templates(chosen) = subject { initial = chosen }
        _selectedTemplates = State(initialValue: Set(initial.map(\.id)))
        _templateNames = State(initialValue: Dictionary(initial.map { ($0.id, $0.name) }) { first, _ in first })
    }

    private struct TemplatesKey: Equatable {
        let owner: WorkspaceOwner?
        let access: String
        let wanted: Bool
        let revision: Int
    }

    private struct DestinationGroup: Identifiable {
        let id: String
        let label: String?
        let items: [WorkspaceCopyDestination]
    }

    private var destinations: [WorkspaceCopyDestination] { WorkspaceCopyAccess.destinations(env.session) }
    private var sourceIssue: String? { WorkspaceCopyAccess.sourceIssue(env.session) }
    private var sendsTemplates: Bool { !subject.isCampaign || withTemplates }
    private var locked: Bool { action.busy }
    private var unconfirmedOpen: Bool {
        if case .uncertain = attempt?.state { return true }
        return false
    }

    var body: some View {
        Form {
            if let sourceIssue, attempt == nil {
                Section { Label(sourceIssue, systemImage: "lock").foregroundStyle(WTheme.inkSecondary) }
            } else if let attempt {
                attemptSections(attempt)
            } else if let reviewing {
                reviewSections(reviewing)
            } else {
                chooseSections
            }
            if let notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    Button("Dismiss") { self.notice = nil }
                }
            }
            if !results.isEmpty, let resultsDraft {
                resultSections(resultsDraft)
            }
        }
        .navigationTitle("Copy to workspaces")
        .navigationBarBackButtonHidden(locked || attempt != nil)
        .interactiveDismissDisabled(locked || attempt != nil)
        .toolbar {
            if presentedInSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { if unconfirmedOpen { confirmClose = true } else { dismiss() } }
                        .disabled(locked)
                }
            }
        }
        .confirmationDialog("Start over?", isPresented: $confirmStartOver, titleVisibility: .visible) {
            Button("I checked, start over", role: .destructive) { startOver() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check \(attempt?.names ?? "the destination workspaces") for the copy first. Starting over sends a new request, which makes a second copy anywhere the first one landed.")
        }
        .confirmationDialog("Close without confirming the copy?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Close", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Warmbly couldn't confirm the copy into \(attempt?.names ?? "those workspaces"). Check them before copying again.")
        }
        .workspaceAction(action)
        .task(id: TemplatesKey(owner: env.session.workspaceOwner, access: env.session.shellIdentity,
                               wanted: sourceIssue == nil && sendsTemplates, revision: templatesRevision)) {
            await loadTemplates()
        }
        .onChange(of: env.session.workspaceOwner) { forget() }
        .onChange(of: env.session.shellIdentity) { invalidate() }
        .onChange(of: WorkspaceCopyAccess.signature(env.session)) { invalidate() }
    }

    // MARK: Choose

    @ViewBuilder
    private var chooseSections: some View {
        Section {
            Text(subject.isCampaign
                 ? "Each workspace gets a draft with the same steps, branches, settings and schedule. Leads, results, mailboxes and tracking domains stay here."
                 : "Each workspace gets its own copy of the templates, images included.")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
        destinationSections
        templateSections
        Section {
            Button {
                reviewing = currentDraft()
            } label: {
                Label("Review copy", systemImage: "list.bullet.clipboard")
            }
            .disabled(currentDraft() == nil)
        } footer: {
            if let blocked { Text(blocked) }
        }
    }

    @ViewBuilder
    private var destinationSections: some View {
        let all = destinations
        let term = orgSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(term) }
        let hidden = selectedOrgs.subtracting(visible.map(\.key)).count
        Section {
            if all.isEmpty {
                Text("You belong to no other workspace yet.").foregroundStyle(WTheme.inkSecondary)
            } else {
                TextField("Search workspaces", text: $orgSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if visible.isEmpty {
                    Text("No workspace matches “\(term)”.").foregroundStyle(WTheme.inkSecondary)
                }
            }
        } header: {
            Text("Destinations")
        } footer: {
            if !all.isEmpty {
                Text(countLine(selectedOrgs.count, of: WorkspaceCopyLimits.destinations, hidden: hidden, noun: "workspace"))
            }
        }
        ForEach(groups(visible)) { group in
            Section {
                ForEach(group.items) { destination in destinationRow(destination) }
            } header: {
                if let label = group.label { Text(label) }
            }
        }
        if all.contains(where: { $0.refusal != nil }) {
            Section {
            } footer: {
                Text("Copying into a workspace needs permission to manage campaigns there, with access to the whole workspace.")
            }
        }
    }

    private func destinationRow(_ destination: WorkspaceCopyDestination) -> some View {
        let chosen = selectedOrgs.contains(destination.key)
        let full = !chosen && selectedOrgs.count >= WorkspaceCopyLimits.destinations
        let reason = destination.refusal ?? (full ? "Up to \(WorkspaceCopyLimits.destinations) at a time" : nil)
        return Button {
            if chosen { selectedOrgs.remove(destination.key) } else { selectedOrgs.insert(destination.key) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? WTheme.accentDeep : WTheme.inkTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.name).foregroundStyle(destination.refusal == nil ? WTheme.ink : WTheme.inkTertiary)
                    if let reason { Text(reason).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .disabled(destination.refusal != nil || full)
        .accessibilityLabel(destination.name)
        .accessibilityValue(reason ?? "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func groups(_ visible: [WorkspaceCopyDestination]) -> [DestinationGroup] {
        var order: [String] = []
        var byAgency: [String: [WorkspaceCopyDestination]] = [:]
        var rest: [WorkspaceCopyDestination] = []
        for destination in visible {
            if let agency = destination.group?.trimmingCharacters(in: .whitespacesAndNewlines), !agency.isEmpty {
                if byAgency[agency] == nil { order.append(agency) }
                byAgency[agency, default: []].append(destination)
            } else {
                rest.append(destination)
            }
        }
        var out = order.map { DestinationGroup(id: "agency:" + $0, label: "Clients of \($0)", items: byAgency[$0] ?? []) }
        if !rest.isEmpty { out.append(DestinationGroup(id: "other", label: out.isEmpty ? nil : "Other workspaces", items: rest)) }
        return out
    }

    @ViewBuilder
    private var templateSections: some View {
        if subject.isCampaign {
            Section {
                Toggle("Also copy templates", isOn: $withTemplates)
            }
        }
        if sendsTemplates {
            let rows = templateRows ?? []
            let term = templateSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = term.isEmpty ? rows : rows.filter { $0.name.localizedCaseInsensitiveContains(term) }
            let listed = Set(rows.map(\.id))
            let unlisted = selectedTemplates.filter { !listed.contains($0) }.sorted()
            let hidden = selectedTemplates.subtracting(visible.map(\.id)).count
            Section {
                if templateRows == nil, templatesLoading {
                    ProgressView()
                } else if let templatesIssue {
                    Label(templatesIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    Button("Try again") { templatesRevision += 1 }.disabled(templatesLoading)
                }
                if templateRows != nil {
                    if rows.isEmpty {
                        Text("This workspace has no templates.").foregroundStyle(WTheme.inkSecondary)
                    } else {
                        TextField("Search templates", text: $templateSearch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ForEach(visible) { template in templateRow(template) }
                        if visible.isEmpty {
                            Text("No template matches “\(term)”.").foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                ForEach(unlisted, id: \.self) { id in
                    templateRow(WorkspaceCopyNamed(id: id, name: templateNames[id] ?? "Unnamed template"),
                                note: templateRows == nil ? nil : "Not in the library anymore")
                }
            } header: {
                Text("Templates")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(countLine(selectedTemplates.count, of: WorkspaceCopyLimits.templates, hidden: hidden, noun: "template"))
                    if !templatesComplete { Text("There are more templates than could be read at once, so some aren't listed.") }
                }
            }
        }
    }

    private func templateRow(_ template: WorkspaceCopyNamed, note: String? = nil) -> some View {
        let chosen = selectedTemplates.contains(template.id)
        let full = !chosen && selectedTemplates.count >= WorkspaceCopyLimits.templates
        let reason = note ?? (full ? "Up to \(WorkspaceCopyLimits.templates) at a time" : nil)
        return Button {
            if chosen { selectedTemplates.remove(template.id) } else { selectedTemplates.insert(template.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? WTheme.accentDeep : WTheme.inkTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(template.name).foregroundStyle(WTheme.ink)
                    if let reason { Text(reason).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .disabled(full)
        .accessibilityLabel(template.name)
        .accessibilityValue(reason ?? "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func countLine(_ count: Int, of limit: Int, hidden: Int, noun: String) -> String {
        var line = "\(count) of \(limit) selected."
        if hidden > 0 { line += " \(hidden) selected \(hidden == 1 ? noun : noun + "s") hidden by the search." }
        if count >= limit { line += " That's the most one copy can take." }
        return line
    }

    private var blocked: String? {
        if selectedOrgs.isEmpty { return "Pick at least one workspace." }
        if selectedOrgs.count > WorkspaceCopyLimits.destinations {
            return "Pick at most \(WorkspaceCopyLimits.destinations) workspaces at a time."
        }
        let allowed = Set(destinations.filter { $0.refusal == nil }.map(\.key))
        if !selectedOrgs.isSubset(of: allowed) { return "A selected workspace can't take copies anymore. Unselect it to continue." }
        if sendsTemplates, selectedTemplates.isEmpty {
            return subject.isCampaign ? "Pick the templates to include, or turn templates off." : "Pick at least one template."
        }
        if sendsTemplates, selectedTemplates.count > WorkspaceCopyLimits.templates {
            return "Pick at most \(WorkspaceCopyLimits.templates) templates at a time."
        }
        return nil
    }

    private func currentDraft() -> WorkspaceCopyDraft? {
        guard sourceIssue == nil, blocked == nil else { return nil }
        let orgs = destinations.filter { $0.refusal == nil && selectedOrgs.contains($0.key) }
            .map { WorkspaceCopyNamed(id: $0.id, name: $0.name) }
        let templates = selectedTemplates.map { WorkspaceCopyNamed(id: $0, name: templateNames[$0] ?? "Unnamed template") }
        return WorkspaceCopyDraft.make(subject: subject, destinations: orgs, templates: templates, withTemplates: withTemplates)
    }

    // MARK: Review

    @ViewBuilder
    private func reviewSections(_ draft: WorkspaceCopyDraft) -> some View {
        let recent = Set(results.filter { $0.status != .failed }.map { WorkspaceCopyAccess.normalized($0.id) })
        Section("Copying") {
            if let campaign = draft.campaign {
                LabeledContent("Campaign", value: campaign.name.isEmpty ? "Unnamed campaign" : campaign.name)
            }
            if !draft.templates.isEmpty {
                DisclosureGroup("\(draft.templates.count) \(draft.templates.count == 1 ? "template" : "templates")") {
                    ForEach(draft.templates) { Text($0.name) }
                }
            }
        }
        Section {
            ForEach(draft.destinations) { destination in
                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.name)
                    if recent.contains(WorkspaceCopyAccess.normalized(destination.id)) {
                        Text("Got a copy, or may have, a moment ago. Copying again makes another.")
                            .font(.footnote).foregroundStyle(WTheme.warning)
                    }
                }
            }
        } header: {
            Text("Into \(draft.destinations.count) \(draft.destinations.count == 1 ? "workspace" : "workspaces")")
        }
        Section {
            Text(draft.campaign != nil
                 ? "Copied: the steps, branches, A/B variants, settings, schedule and attachments, as a draft\(draft.templates.isEmpty ? "" : ", and the templates listed above"). Step settings that point at a tag, segment, pipeline, automation, teammate or form here are cleared for you to pick again."
                 : "Copied: each template's name, subject and body, with its images.")
            Text(draft.campaign != nil
                 ? "Stays here: leads, results, mailboxes and tracking domains. Each draft needs leads and mailboxes in its workspace before it can start."
                 : "Stays here: the templates themselves, unchanged.")
                .foregroundStyle(WTheme.inkSecondary)
        } header: {
            Text("What moves")
        }
        .font(.footnote)
        Section {
            Button {
                confirm(draft)
            } label: {
                Label("Copy into \(draft.destinations.count) \(draft.destinations.count == 1 ? "workspace" : "workspaces")",
                      systemImage: "doc.on.doc")
            }
            Button("Back to edit") { reviewing = nil }
        }
    }

    private func confirm(_ draft: WorkspaceCopyDraft) {
        guard sourceIssue == nil, currentDraft() == draft, let next = WorkspaceCopyAttempt(draft, session: env.session) else {
            reviewing = nil
            notice = "Your choice or access changed after the review, so nothing was copied. Review it again."
            return
        }
        send(next)
    }

    // MARK: Attempt

    @ViewBuilder
    private func attemptSections(_ attempt: WorkspaceCopyAttempt) -> some View {
        switch attempt.state {
        case .sending:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Copying into \(attempt.names)…")
                }
                .accessibilityElement(children: .combine)
            } footer: {
                Text("Keep this screen open until Warmbly answers.")
            }
        case let .uncertain(replayable, message):
            let canAsk = replayable && !attempt.expired && attempt.current(env.session)
            Section {
                Label(message, systemImage: "questionmark.circle").foregroundStyle(WTheme.warning)
                LabeledContent("Workspaces", value: attempt.names)
                if let campaign = attempt.draft.campaign {
                    LabeledContent("Campaign", value: campaign.name.isEmpty ? "Unnamed campaign" : campaign.name)
                }
                if !attempt.draft.templates.isEmpty {
                    LabeledContent("Templates", value: ListFormatter.localizedString(byJoining: attempt.draft.templates.map(\.name)))
                }
            } header: {
                Text("Copy not confirmed")
            }
            Section {
                if canAsk {
                    Button { send(attempt) } label: { Label("Ask again", systemImage: "arrow.clockwise") }
                }
                Button("Check destinations and start over", role: .destructive) { confirmStartOver = true }
            } footer: {
                if canAsk {
                    Text("Asking again sends this same copy with the same key. The server answers with how the first attempt ended for a limited time and only for this exact request.")
                } else if replayable, attempt.expired {
                    Text("This attempt is too old to check by asking again. Look in each workspace for the copy before starting over.")
                } else {
                    Text("Asking again can't tell how this ended. Look in each workspace for the copy before starting over.")
                }
            }
        }
    }

    private func send(_ frozen: WorkspaceCopyAttempt) {
        guard !action.busy else { return }
        action.run({ try await perform(frozen) }, in: frozen.sourceOrgID, announce: false)
    }

    /// Sends the frozen bytes with the attempt's key, only for the member, workspace, server, sign-in and access it was made under.
    private func perform(_ frozen: WorkspaceCopyAttempt) async throws {
        let replaying: Bool = if case .uncertain = frozen.state { true } else { false }
        guard frozen.current(env.session), !(replaying && frozen.expired) else {
            dropAttempt(because: "changed")
            return
        }
        let identity = await env.api.identity
        if let bound = frozen.identity, bound != identity {
            dropAttempt(because: "signed in again")
            return
        }
        var current = frozen
        current.identity = identity
        current.state = .sending
        attempt = current
        let sending = current
        do {
            let answer = try await WorkspaceContext.$origin.withValue(sending.origin) {
                try await WorkspaceContext.$identity.withValue(identity) {
                    try await env.api.request(.post, sending.draft.path, bodyData: sending.draft.body,
                                              idempotencyKey: sending.key, timeout: 120) as WorkspaceValue
                }
            }
            guard attempt?.id == current.id else { return }
            finish(current, answer: answer)
        } catch {
            guard attempt?.id == current.id else { return }
            switch WorkspaceCopyFailure.classify(error) {
            case .definite where replaying && WorkspaceCopyFailure.refusedBeforeKey(error):
                // Refused before the key was looked at: says nothing about the first attempt, which stays unconfirmed.
                current.state = frozen.state
                attempt = current
                if (error as? APIError)?.code == "reauth_required" { throw error }
                notice = error.localizedDescription
            case .definite:
                attempt = nil
                reviewing = nil
                throw error
            case let .replayable(message):
                current.state = .uncertain(replayable: true, message: message)
                attempt = current
            case let .unknown(message):
                current.state = .uncertain(replayable: false, message: message)
                attempt = current
            }
        }
    }

    private func finish(_ sent: WorkspaceCopyAttempt, answer: WorkspaceValue) {
        let parsed = WorkspaceCopyResult.parse(answer, draft: sent.draft)
        results = parsed.results
        resultsDraft = sent.draft
        unexpectedRows = parsed.unexpected
        attempt = nil
        reviewing = nil
        // Failed workspaces stay selected for a deliberate new copy; the rest leave the choice.
        let settled = parsed.results.filter { $0.status != .failed }.map { WorkspaceCopyAccess.normalized($0.id) }
        selectedOrgs.subtract(settled)
        AccessibilityNotification.Announcement(summary(parsed.results)).post()
    }

    private func dropAttempt(because reason: String) {
        let names = attempt?.names
        attempt = nil
        reviewing = nil
        if let names {
            notice = reason == "signed in again"
                ? "You signed in again since the copy into \(names) was sent, so it can't be checked from here. Check those workspaces before copying again."
                : "Your account, workspace or access changed before Warmbly could confirm the copy into \(names). Check those workspaces before copying again."
        }
    }

    private func startOver() {
        attempt = nil
        reviewing = nil
    }

    // MARK: Results

    @ViewBuilder
    private func resultSections(_ draft: WorkspaceCopyDraft) -> some View {
        Section {
            Text(summary(results))
            if draft.campaign != nil, results.contains(where: { $0.status == .copied || $0.status == .partial }) {
                Text("Each copy is a draft: add leads and mailboxes there before starting it.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if results.contains(where: { $0.status == .failed }) {
                Text("Workspaces that failed stay selected, so you can review and copy into them again.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if unexpectedRows > 0 {
                Text("The answer also listed \(unexpectedRows) \(unexpectedRows == 1 ? "entry" : "entries") for workspaces that weren't asked for; they were ignored.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            Button("Clear results") { results = []; resultsDraft = nil; unexpectedRows = 0 }
        } header: {
            Text("Last copy")
        }
        ForEach(results) { result in
            CopyOutcome(result: result, draft: draft)
        }
    }

    private func summary(_ results: [WorkspaceCopyResult]) -> String {
        let landed = results.filter { $0.status == .copied || $0.status == .partial }.count
        let unconfirmed = results.filter { $0.status == .unconfirmed }.count
        var line = landed == results.count
            ? "Copied into \(landed) \(landed == 1 ? "workspace" : "workspaces")."
            : "Copied into \(landed) of \(results.count) workspaces."
        if unconfirmed > 0 { line += " \(unconfirmed) couldn't be confirmed." }
        return line
    }

    // MARK: Loading and resets

    private func loadTemplates() async {
        guard sourceIssue == nil, sendsTemplates, let owner = env.session.workspaceOwner else { return }
        templatesLoading = true
        templatesIssue = nil
        defer { if owner == env.session.workspaceOwner { templatesLoading = false } }
        do {
            let identity = await env.api.identity
            let read = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) {
                    try await WorkspaceSource.templates.query.fetchEvery(env.api)
                }
            }
            guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
            let rows = read.rows.compactMap { row -> WorkspaceCopyNamed? in
                let id = row.recordID
                guard !id.isEmpty else { return nil }
                let name = row.text("name").trimmingCharacters(in: .whitespacesAndNewlines)
                return WorkspaceCopyNamed(id: id, name: name.isEmpty ? "Unnamed template" : name)
            }
            templateRows = rows
            templatesComplete = read.complete
            for row in rows { templateNames[row.id] = row.name }
        } catch is CancellationError {
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            templatesIssue = "Couldn't load templates. \(error.localizedDescription)"
        }
    }

    /// Access changed: anything reviewed, sent or answered under the old access is dropped, and only allowed choices stay.
    private func invalidate() {
        if action.busy || attempt != nil {
            action.abandon()
            dropAttempt(because: "changed")
        }
        reviewing = nil
        results = []
        resultsDraft = nil
        unexpectedRows = 0
        selectedOrgs.formIntersection(destinations.filter { $0.refusal == nil }.map(\.key))
    }

    /// The member or workspace changed: nothing chosen in the last one carries over.
    private func forget() {
        invalidate()
        selectedOrgs = []
        selectedTemplates = []
        templateNames = [:]
        templateRows = nil
        templatesIssue = nil
        templatesLoading = false
        withTemplates = false
    }
}

/// What one workspace received, with a way into the copy there that switches workspace only when the member confirms.
private struct CopyOutcome: View {
    let result: WorkspaceCopyResult
    let draft: WorkspaceCopyDraft

    var body: some View {
        Section {
            Label(title, systemImage: symbol).foregroundStyle(color)
            if let message = result.message {
                Text(message).foregroundStyle(result.status == .failed ? WTheme.negative : WTheme.warning)
            }
            if result.status == .unconfirmed {
                Text("Check this workspace for the copy before copying into it again.").font(.footnote)
            }
            if let campaign = result.campaign {
                LabeledContent("Draft campaign", value: campaign.name.isEmpty ? "Unnamed campaign" : campaign.name)
            }
            if !result.templates.isEmpty {
                DisclosureGroup("\(result.templates.count) of \(draft.templates.count) \(draft.templates.count == 1 ? "template" : "templates") copied") {
                    ForEach(result.templates) { Text($0.name.isEmpty ? "Unnamed template" : $0.name) }
                }
            }
            ForEach(Array(result.review.enumerated()), id: \.offset) { _, review in
                VStack(alignment: .leading, spacing: 2) {
                    Text(review.step.isEmpty ? "A step without a name" : "Step “\(review.step)”").font(.subheadline.weight(.medium))
                    Text("Pick again: \(Self.labels(review.fields))").font(.footnote)
                }
                .accessibilityElement(children: .combine)
            }
            if !result.review.isEmpty {
                Text("These pointed at things only this workspace has. The copy cleared them, except form links, which point at nothing until replaced.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                Text(warning).font(.footnote).foregroundStyle(WTheme.warning)
            }
            if result.status == .copied || result.status == .partial {
                if let campaign = result.campaign {
                    AppLinkButton(.campaign(id: campaign.id), in: result.id, workspaceName: result.name) {
                        Label("Open the draft", systemImage: "arrow.up.forward.square")
                    }
                } else if !result.templates.isEmpty {
                    AppLinkButton(.settings(.templates), in: result.id, workspaceName: result.name) {
                        Label("Open templates there", systemImage: "arrow.up.forward.square")
                    }
                }
            }
        } header: {
            Text(result.name)
        }
    }

    private var title: String {
        switch result.status {
        case .copied: "Copied"
        case .partial: "Copied with gaps"
        case .failed: "Not copied"
        case .unconfirmed: "Couldn't confirm"
        }
    }

    private var symbol: String {
        switch result.status {
        case .copied: "checkmark.circle"
        case .partial: "exclamationmark.triangle"
        case .failed: "xmark.circle"
        case .unconfirmed: "questionmark.circle"
        }
    }

    private var color: Color {
        switch result.status {
        case .copied: WTheme.positive
        case .partial, .unconfirmed: WTheme.warning
        case .failed: WTheme.negative
        }
    }

    private static func labels(_ fields: [String]) -> String {
        var seen: Set<String> = []
        let names = fields.map(WorkspaceCopyResult.fieldLabel).filter { seen.insert($0).inserted }
        return names.isEmpty ? "settings that pointed at this workspace" : ListFormatter.localizedString(byJoining: names)
    }
}

/// One A/B arm; the Original's row carries only weight and inclusion (its copy is the step's), and edits send only changes.
private struct CampaignVariantEditor: View {
    @Environment(AppEnvironment.self) private var env
    enum Mode: Equatable {
        case variant
        case original(step: String)
    }

    let campaignPath: String
    let variantID: String?
    let mode: Mode
    let initial: WorkspaceDocument
    @State private var data: WorkspaceDocument

    init(campaignPath: String, variantID: String?, mode: Mode, initial: WorkspaceDocument) {
        self.campaignPath = campaignPath
        self.variantID = variantID
        self.mode = mode
        self.initial = initial
        _data = State(initialValue: initial)
    }

    private var isOriginal: Bool { mode != .variant }
    private var keys: [String] {
        isOriginal ? ["weight", "is_active"] : ["name", "step_id", "weight", "is_active", "subject", "body_plain", "body_html"]
    }

    private var valid: Bool {
        (isOriginal || !data.text("name").trimmedField.isEmpty) && (1...100).contains(data.int("weight", 50))
            && (variantID == nil || data != initial)
    }

    var body: some View {
        WorkspaceEditor(isOriginal ? "Original's share" : variantID == nil ? "New variant" : "Edit variant", valid: valid, save: save) {
            Section {
                if !isOriginal {
                    WorkspaceFields(data: $data, fields: [.init("name", "Variant name", required: true)])
                    if variantID == nil {
                        WorkspaceSelection(title: "Step", source: .init(query: .init("\(campaignPath)/steps")), selected: $data.singleID("step_id"))
                    }
                }
                Stepper("Weight \(data.int("weight", 50))", value: Binding(
                    get: { data.int("weight", 50) }, set: { data["weight"] = .integer($0) }
                ), in: 1...100)
                Toggle("In the split", isOn: $data.flag("is_active", default: true))
            } footer: {
                Text(isOriginal
                     ? "The Original sends the step's own email. Pausing it leaves only the variants in the split."
                     : variantID == nil && data.text("step_id").isEmpty
                        ? "With no step chosen, the variant applies to every step that runs no split of its own."
                        : "Contacts are split across a step's active arms by weight.")
            }
            if !isOriginal {
                CampaignCopyFields(data: $data, campaignID: nil, stepID: nil, supportsCode: false)
            }
        }
    }

    private func save() async throws {
        let body = data.only(keys)
        if let variantID {
            let changes = body.filter { initial[$0.key] != $0.value && $0.key != "step_id" }
            if !changes.isEmpty { try await env.api.change(.patch, "\(campaignPath)/ab-variants/\(variantID)", changes) }
        } else if case .original(let step) = mode {
            var create = body
            create["name"] = .string("Original")
            create["step_id"] = .string(step)
            create["is_control"] = .bool(true)
            try await env.api.change(.post, "\(campaignPath)/ab-variants", create)
        } else {
            var create = body.filter { !($0.key == "step_id" && $0.value.text.isEmpty) }
            create["is_control"] = .bool(false)
            try await env.api.change(.post, "\(campaignPath)/ab-variants", create)
        }
    }
}
