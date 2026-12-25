import SwiftUI

// MARK: - Rules in words

/// Names the server needs ids for, so a rule reads as a sentence.
struct SegmentNames {
    var segments: [String: String] = [:]
    var labels: [String: String] = [:]
    var campaigns: [String: String] = [:]

    @MainActor
    static func load(_ env: AppEnvironment) async -> SegmentNames {
        var out = SegmentNames()
        if let page = try? await WorkspaceQuery("segments").fetch(env.api) {
            for s in page.rows { out.segments[s.recordID] = s.displayTitle }
        }
        if let page = try? await WorkspaceQuery("auth/me", key: "categories").fetch(env.api) {
            for c in page.rows { out.labels[c.recordID] = c.displayTitle }
        }
        if env.session.can(.viewCampaigns), let page = try? await WorkspaceQuery("campaigns", query: ["limit": "100"]).fetch(env.api) {
            for c in page.rows { out.campaigns[c.recordID] = c.displayTitle }
        }
        return out
    }
}

enum SegmentVocabulary {
    /// Operators each field kind accepts (models.SegmentFieldKind).
    static func operators(_ kind: String) -> [String] {
        switch kind {
        case "bool": ["is_true", "is_false"]
        case "enum", "segment": ["in", "not_in"]
        case "campaign", "category": ["in", "not_in", "is_empty", "is_not_empty"]
        case "date": ["before", "after", "within_days", "not_within_days", "is_empty", "is_not_empty"]
        case "number": ["equals", "not_equals", "gt", "gte", "lt", "lte"]
        default: ["equals", "not_equals", "contains", "not_contains", "starts_with", "ends_with", "is_empty", "is_not_empty"]
        }
    }

    static func operatorLabel(_ op: String, kind: String) -> String {
        switch op {
        case "equals": kind == "number" ? "is" : "is exactly"
        case "not_equals": "is not"
        case "contains": "contains"
        case "not_contains": "does not contain"
        case "starts_with": "starts with"
        case "ends_with": "ends with"
        case "is_empty": kind == "campaign" ? "is in no campaign" : kind == "category" ? "has no label" : "is empty"
        case "is_not_empty": kind == "campaign" ? "is in any campaign" : kind == "category" ? "has any label" : "is not empty"
        case "in": "is any of"
        case "not_in": "is none of"
        case "is_true": "is yes"
        case "is_false": "is no"
        case "before": "is before"
        case "after": "is after"
        case "within_days": "is within the last"
        case "not_within_days": "is not within the last"
        case "gt": "is more than"
        case "gte": "is at least"
        case "lt": "is less than"
        case "lte": "is at most"
        default: op.workspaceLabel
        }
    }

    static func describe(_ rule: WorkspaceDocument, catalog: [WorkspaceDocument], names: SegmentNames) -> String {
        let field = catalog.first { $0.text("field") == rule.text("field") } ?? [:]
        let kind = field.text("kind", rule.text("field").hasPrefix("custom.") ? "text" : "")
        let label = field.text("label", rule.text("field").replacingOccurrences(of: "custom.", with: "").workspaceLabel)
        let op = rule.text("operator")
        var text = label + " " + operatorLabel(op, kind: kind)
        switch op {
        case "in", "not_in":
            let values = rule.strings("values")
            let named: [String] = values.map { v in
                switch kind {
                case "segment": names.segments[v] ?? "a deleted segment"
                case "category": names.labels[v] ?? "a deleted label"
                case "campaign": names.campaigns[v] ?? "a campaign"
                default: field.object("option_labels").text(v, v.workspaceLabel)
                }
            }
            text += " " + (named.count > 3 ? named.prefix(3).joined(separator: ", ") + " and \(named.count - 3) more" : named.joined(separator: ", "))
        case "within_days", "not_within_days":
            text += " \(rule.int("value")) day\(rule.int("value") == 1 ? "" : "s")"
        case "is_empty", "is_not_empty", "is_true", "is_false":
            break
        case "before", "after":
            text += " " + LeadText.date(rule.text("value")).replacingOccurrences(of: ", 12:00 AM", with: "")
        default:
            text += " “\(rule.text("value"))”"
        }
        return text
    }

    /// Whether a rule is complete enough for the server to accept.
    static func valid(_ rule: WorkspaceDocument, catalog: [WorkspaceDocument] = []) -> Bool {
        guard !rule.text("field").isEmpty else { return false }
        let kind = catalog.first { $0.text("field") == rule.text("field") }?.text("kind") ?? ""
        let op = rule.text("operator")
        if !catalog.isEmpty, !kind.isEmpty, !operators(kind).contains(op) { return false }
        let value = rule.text("value").trimmedField
        // models.ValidateSegmentConditions: the raw value is at most 500 bytes.
        guard rule.text("value").utf8.count <= 500 else { return false }
        switch op {
        case "is_empty", "is_not_empty", "is_true", "is_false":
            return true
        case "in", "not_in":
            return (1...200).contains(rule.strings("values").count)
        case "within_days", "not_within_days":
            return wholeNumber(value).map { (1...3650).contains($0) } ?? false
        case "gt", "gte", "lt", "lte":
            // Only number fields take these, and the server reads a whole number of zero or more.
            return wholeNumber(value) != nil
        case "equals", "not_equals":
            return kind == "number" ? wholeNumber(value) != nil : !value.isEmpty
        case "before", "after":
            return segmentDate(value)
        default:
            return !value.isEmpty
        }
    }

    /// A non-negative whole number as Go's `strconv.Atoi` reads it, sign allowed.
    private static func wholeNumber(_ raw: String) -> Int? {
        guard let n = Int(raw), n >= 0 else { return nil }
        return n
    }

    /// `parseSegmentDate`: RFC 3339 or YYYY-MM-DD.
    private static func segmentDate(_ raw: String) -> Bool {
        if (try? Date.ISO8601FormatStyle().year().month().day().parse(raw)) != nil, raw.count == 10 { return true }
        return (try? Date.ISO8601FormatStyle().parse(raw)) != nil
            || (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) != nil
    }
}

/// A searchable multi-pick over a long list of values (countries, timezones, segments).
struct SegmentOptionPicker: View {
    let title: String
    let options: [(String, String)]
    @Binding var selected: [String]
    @State private var search = ""

    private var shown: [(String, String)] {
        let term = search.trimmedField
        guard !term.isEmpty else { return options }
        return options.filter { $0.1.localizedCaseInsensitiveContains(term) || $0.0.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        NavigationLink {
            List {
                if !selected.isEmpty {
                    Section {
                        Button("Clear \(selected.count) selected", role: .destructive) { selected = [] }
                    }
                }
                Section {
                    ForEach(shown, id: \.0) { id, label in
                        Button {
                            if let i = selected.firstIndex(of: id) { selected.remove(at: i) } else if selected.count < 200 { selected.append(id) }
                        } label: {
                            HStack {
                                Text(label).foregroundStyle(WTheme.ink)
                                Spacer()
                                if selected.contains(id) { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selected.contains(id) ? .isSelected : [])
                    }
                } footer: {
                    if selected.count >= 200 { Text("A rule takes at most 200 values.") }
                }
            }
            .searchable(text: $search)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            let names = options.filter { selected.contains($0.0) }.map(\.1)
            LabeledContent(title, value: selected.isEmpty ? "Choose" : names.count <= 2 && names.count == selected.count ? names.joined(separator: ", ") : "\(selected.count) selected")
        }
    }
}

// MARK: - Split by region

/// A live segment per world region (web SplitByRegionDialog); regions already split are never resent, so a partial failure can be retried.
struct SegmentSplitView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let segment: WorkspaceDocument

    struct Part: Identifiable {
        let id: String
        let label: String
        let color: String
    }

    // world_region values are the backend's (geo.WorldRegions plus "none", no known country).
    static let parts = [
        Part(id: "north_america", label: "North America", color: "#0284c7"),
        Part(id: "latin_america", label: "Latin America", color: "#16a34a"),
        Part(id: "emea", label: "Europe, Middle East and Africa", color: "#7c3aed"),
        Part(id: "apac", label: "Asia-Pacific", color: "#ea580c"),
        Part(id: "none", label: "No known region", color: "#64748b"),
    ]

    @State private var counts: [String: Int] = [:]
    @State private var existing: Set<String>?
    @State private var picked: Set<String>?
    @State private var created: Set<String> = []
    @State private var issue: String?
    @State private var action = WorkspaceAction()
    @State private var confirming = false

    /// SegmentMaxNameLen counts UTF-8 bytes; whole characters are cut, never half of one.
    static func partName(_ base: String, _ label: String) -> String {
        let suffix = " · \(label)"
        if (base + suffix).utf8.count <= 120 { return base + suffix }
        var chars = Array(base)
        while !chars.isEmpty, (String(chars).trimmingCharacters(in: .whitespaces) + "…" + suffix).utf8.count > 120 { chars.removeLast() }
        return String(chars).trimmingCharacters(in: .whitespaces) + "…" + suffix
    }

    private func conditions(_ p: Part) -> WorkspaceValue {
        .records([
            ["field": .string("segment"), "operator": .string("in"), "values": .strings([segment.recordID])],
            ["field": .string("world_region"), "operator": .string("in"), "values": .strings([p.id])]
        ])
    }

    private func exists(_ p: Part) -> Bool {
        created.contains(p.id) || existing?.contains(Self.partName(segment.displayTitle, p.label).lowercased()) == true
    }

    private var chosen: [Part] { Self.parts.filter { picked?.contains($0.id) == true && !exists($0) } }

    var body: some View {
        List {
            Section {
                Text("Each region becomes its own live segment, so it can get its own campaign, sending hours and mailboxes. Location comes from the contacts' timezone, country, state, city or location fields, then their phone number and email domain.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let issue {
                Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
            Section {
                ForEach(Self.parts) { p in
                    let done = exists(p)
                    Button {
                        guard !done, picked != nil else { return }
                        if picked?.contains(p.id) == true { picked?.remove(p.id) } else { picked?.insert(p.id) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: done || picked?.contains(p.id) == true ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(done ? WTheme.positive : WTheme.accentDeep)
                            Circle().fill(WorkspaceColorPicker.color(p.color, fallback: WTheme.accentDeep)).frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.label).foregroundStyle(WTheme.ink)
                                if done { Text("Already created").font(.caption).foregroundStyle(WTheme.positive) }
                            }
                            Spacer()
                            if let n = counts[p.id] { Text(n.formatted()).monospacedDigit().foregroundStyle(.secondary) } else { ProgressView() }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(done || picked == nil)
                    .accessibilityAddTraits(done || picked?.contains(p.id) == true ? .isSelected : [])
                }
            } header: { Text("Regions") } footer: {
                Text("\(segment.displayTitle) itself is kept as it is. Counts are members of it in each region right now.")
            }
            Section {
                Button {
                    confirming = true
                } label: {
                    Label(chosen.isEmpty ? "Pick a region" : "Create \(chosen.count) segment\(chosen.count == 1 ? "" : "s")", systemImage: "globe")
                        .frame(maxWidth: .infinity)
                }
                .disabled(chosen.isEmpty || action.busy)
            }
        }
        .navigationTitle("Split by region")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) { await load() }
        .confirmationDialog("Create \(chosen.count) live segment\(chosen.count == 1 ? "" : "s") from \(segment.displayTitle)?",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("Create") { submit() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(chosen.map { Self.partName(segment.displayTitle, $0.label) }.joined(separator: "\n")) }
        .workspaceAction(action)
    }

    private func load() async {
        issue = nil
        do {
            let list = try await WorkspaceQuery("segments").fetch(env.api).rows
            existing = Set(list.map { $0.displayTitle.lowercased() })
            try await withThrowingTaskGroup(of: (String, Int).self) { group in
                for p in Self.parts {
                    let body: WorkspaceDocument = ["match": .string("all"), "conditions": conditions(p)]
                    group.addTask { [api = env.api] in
                        let value: WorkspaceValue = try await api.request(.post, "segments/preview", bodyData: try APIClient.encoder.encode(body))
                        return (p.id, value.record.int("contact_count"))
                    }
                }
                for try await (id, n) in group { counts[id] = n }
            }
            if picked == nil {
                picked = Set(Self.parts.filter { (counts[$0.id] ?? 0) > 0 && !exists($0) }.map(\.id))
            }
        } catch is CancellationError {
        } catch {
            issue = error.localizedDescription
            if picked == nil { picked = [] }
        }
    }

    private func submit() {
        let todo = chosen
        let base = segment.displayTitle
        action.run({
            var made = 0
            for p in todo {
                let body: WorkspaceDocument = [
                    "name": .string(Self.partName(base, p.label)),
                    "description": .string(p.id == "none" ? "Contacts in \(base) with no known country." : "Contacts in \(base) located in \(p.label)."),
                    "color": .string(p.color), "match": .string("all"), "conditions": conditions(p)
                ]
                do {
                    try await env.api.change(.post, "segments", body)
                } catch let api as APIError {
                    // The name is taken: an earlier attempt created it after all.
                    guard case .server(409, _) = api else {
                        throw WorkspaceIssue(made > 0 ? "Created \(made), then: \(api.localizedDescription) Try again to create the rest." : api.localizedDescription)
                    }
                }
                made += 1
                // A retry after a later failure must not create this one again.
                created.insert(p.id)
                picked?.remove(p.id)
            }
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Campaign enrollment

/// Puts a segment's members into a campaign, linked (new members keep enrolling) or once.
struct SegmentCampaignView: View {
    enum Mode: String { case link, once }

    @Environment(AppEnvironment.self) private var env
    let segment: WorkspaceDocument
    @State private var mode = Mode.link
    @State private var campaignIDs: [String] = []
    @State private var campaign: WorkspaceDocument = [:]
    @State private var links: [WorkspaceDocument]?
    @State private var skipActive = true
    @State private var action = WorkspaceAction()
    @State private var confirming = false
    @State private var confirmUnlink = false
    @State private var outcome: String?

    private var campaignID: String? { campaignIDs.first }
    private var linkedIDs: [String] { links?.map { $0.text("segment_id") } ?? [] }
    private var isLinked: Bool { linkedIDs.contains(segment.recordID) }
    private var sends: Bool { ["active", "completed"].contains(campaign.text("status")) }
    private var name: String { campaign.displayTitle.isEmpty ? "the campaign" : campaign.displayTitle }

    var body: some View {
        Form {
            Section {
                Picker("How", selection: $mode) {
                    Text("Keep enrolling").tag(Mode.link)
                    Text("Add once").tag(Mode.once)
                }
                .pickerStyle(.segmented)
                Text(mode == .link
                     ? "Linked: everyone in \(segment.displayTitle) becomes a lead now, and new members join automatically within a couple of minutes."
                     : "Once: only today's \(segment.int("contact_count").formatted()) members are enrolled. People who join later are not.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Campaign") {
                WorkspaceSelection(title: "Campaign", source: .campaigns, selected: $campaignIDs)
                if !campaign.isEmpty {
                    LabeledContent("Status", value: campaign.text("status").workspaceLabel)
                }
                if mode == .link, let links {
                    if isLinked {
                        Label("Already linked to \(name).", systemImage: "link").foregroundStyle(WTheme.positive)
                    } else if links.count >= 20 {
                        Label("\(name) already links 20 segments, the most a campaign can.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    } else if !links.isEmpty {
                        Text("Also linked: " + links.map { $0.displayTitle }.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if mode == .once {
                Section {
                    Toggle("Skip people another campaign is emailing", isOn: $skipActive)
                }
            }
            if campaignID != nil {
                Section {
                    Text(consequence).font(.footnote)
                    if mode == .link && isLinked {
                        Button("Unlink from \(name)", role: .destructive) { confirmUnlink = true }
                    } else {
                        Button { confirming = true } label: {
                            Label(mode == .link ? "Link segment" : "Add members", systemImage: mode == .link ? "link" : "person.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(mode == .link && (links == nil || (links?.count ?? 0) >= 20))
                    }
                }
            }
            if let outcome {
                Section { Label(outcome, systemImage: "checkmark.circle").foregroundStyle(WTheme.positive) }
            }
        }
        .navigationTitle("Add to campaign")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: campaignID) { await loadCampaign() }
        .onChange(of: mode) { outcome = nil }
        .confirmationDialog(mode == .link ? "Link \(segment.displayTitle) to \(name)?" : "Add \(segment.displayTitle)'s members to \(name)?",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(mode == .link ? "Link" : "Add") { submit() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(consequence) }
        .confirmationDialog("Unlink \(segment.displayTitle) from \(name)?", isPresented: $confirmUnlink, titleVisibility: .visible) {
            Button("Unlink", role: .destructive) { unlink() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leads this segment brought in are withdrawn, except people the campaign already emailed and people added by hand. New members stop joining.")
        }
        .workspaceAction(action)
    }

    private var consequence: String {
        let start = sends ? "\(name) is running, so it starts emailing new leads on its schedule."
            : "\(name) is \(campaign.text("status", "not running").workspaceLabel.lowercased()), so nobody is emailed until it starts."
        return mode == .link ? "Members are enrolled now and as they join. " + start : "Current members are enrolled once. " + start
    }

    private func loadCampaign() async {
        campaign = [:]
        links = nil
        outcome = nil
        guard let campaignID else { return }
        campaign = (try? await env.api.get("campaigns/\(campaignID)")) ?? [:]
        links = (try? await WorkspaceQuery("campaigns/\(campaignID)/segments").fetch(env.api).rows) ?? []
    }

    private func submit() {
        guard let campaignID else { return }
        let id = segment.recordID
        action.run({
            if mode == .link {
                // PUT replaces the set; re-read it so a link a teammate just made is kept.
                let current = try await WorkspaceQuery("campaigns/\(campaignID)/segments").fetch(env.api).rows.map { $0.text("segment_id") }
                guard !current.contains(id) else { outcome = "Already linked."; await loadCampaign(); return }
                let value = try await env.api.change(.put, "campaigns/\(campaignID)/segments", ["segment_ids": .strings(current + [id])])
                let added = value.record.int("added")
                outcome = added > 0 ? "Linked. \(added.formatted()) lead\(added == 1 ? "" : "s") added." : "Linked. New members join as they match."
                links = value.record.rows("data")
            } else {
                let value = try await env.api.change(.post, "segments/\(id)/add-to-campaign", [
                    "campaign_id": .string(campaignID), "skip_active_in_other_campaigns": .bool(skipActive)
                ])
                let added = value.record.int("added"), members = value.record.int("members")
                outcome = added > 0 ? "Added \(added.formatted()) lead\(added == 1 ? "" : "s") to \(name)."
                    : members == 0 ? "\(segment.displayTitle) has no members to add."
                    : skipActive ? "No new leads: every member is already a lead or running elsewhere."
                    : "Every member is already a lead in \(name)."
            }
        }, in: env.session.currentOrgID)
    }

    private func unlink() {
        guard let campaignID else { return }
        let id = segment.recordID
        action.run({
            let current = try await WorkspaceQuery("campaigns/\(campaignID)/segments").fetch(env.api).rows.map { $0.text("segment_id") }
            let value = try await env.api.change(.put, "campaigns/\(campaignID)/segments", ["segment_ids": .strings(current.filter { $0 != id })])
            links = value.record.rows("data")
            let withdrawn = value.record.int("withdrawn"), contacted = value.record.int("contacted")
            outcome = "Unlinked. \(withdrawn.formatted()) lead\(withdrawn == 1 ? "" : "s") withdrawn" + (contacted > 0 ? ", \(contacted.formatted()) already emailed kept." : ".")
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Membership

/// Pins contacts into or out of a segment, or back to its rules, after looking up where each stands; sent once with an Idempotency-Key.
struct SegmentMembershipView: View {
    @Environment(AppEnvironment.self) private var env
    let segment: WorkspaceDocument
    @State private var contacts: [String] = []
    @State private var modes: [String: String] = [:]
    @State private var lookupRevision = 0
    @State private var mode = "include"
    @State private var action = WorkspaceAction()
    @State private var send = ContactKeyedSendState()
    /// The exact pick, mode and scope the member confirmed; a resend sends only this.
    @State private var plan: Plan?
    @State private var confirming = false
    @State private var outcome: String?

    private struct Plan {
        let grant: ContactSelectionGrant
        let segmentID: String
        let segmentName: String
        let mode: String
    }

    private struct ModeExtra: Encodable { let mode: String }

    private static let maxPick = 100
    private var segmentName: String { segment.displayTitle.isEmpty ? "this segment" : segment.displayTitle }
    private var manage: Bool { ContactSelectionAccess(session: env.session).manage }
    private var locked: Bool { action.busy || send.uncertain }

    var body: some View {
        Form {
            Section {
                WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: $contacts)
                    .disabled(locked)
            } footer: { Text("Up to \(Self.maxPick) at a time from here. Select many from the contacts list instead.") }
            if !contacts.isEmpty {
                Section("Now") {
                    let counts = Dictionary(grouping: contacts) { modes[$0] ?? "auto" }.mapValues(\.count)
                    LabeledContent("Always included", value: (counts["include"] ?? 0).formatted())
                    LabeledContent("Always excluded", value: (counts["exclude"] ?? 0).formatted())
                    LabeledContent("Follow the rules", value: (counts["auto"] ?? 0).formatted())
                }
            }
            Section {
                Picker("Membership", selection: $mode) {
                    Text("Always include").tag("include")
                    Text("Always exclude").tag("exclude")
                    Text("Follow the rules").tag("auto")
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(locked)
            } header: { Text("Set to") } footer: {
                Text("Included and excluded contacts stay that way whatever the rules say, until set back to follow the rules. A campaign linked to this segment picks up an include within a couple of minutes and can start emailing them; an exclude stops new enrolment but keeps leads it already has.")
            }
            Section {
                if !manage {
                    Text("Your role or the workspace no longer allows changing segments.").font(.footnote).foregroundStyle(WTheme.warning)
                }
                Button("Review \(contacts.count) contact\(contacts.count == 1 ? "" : "s")") { review() }
                    .frame(minHeight: 44)
                    .disabled(contacts.isEmpty || contacts.count > Self.maxPick || !manage || locked)
            }
            if let failure = send.failure {
                Section {
                    Label(failure.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    ContactKeyedUncertainActions(send: send, busy: action.busy || plan == nil, what: "where these contacts stand in \(segmentName)", resend: {
                        if let plan { run(plan) }
                    }) {
                        send.forget()
                        plan = nil
                    }
                    if send.uncertain {
                        Button("Check where they stand", systemImage: "magnifyingglass") { lookupRevision += 1 }
                            .frame(minHeight: 44)
                            .disabled(action.busy)
                    }
                }
            }
            if let outcome { Section { Label(outcome, systemImage: "checkmark.circle").foregroundStyle(WTheme.positive) } }
        }
        .navigationTitle("Change membership")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: [contacts.joined(separator: ","), String(lookupRevision)]) { await lookup() }
        .task { await send.capture(env.api) }
        .confirmationDialog(plan.map { "Set \($0.grant.phrase) to \(label($0.mode).lowercased()) in \($0.segmentName)?" } ?? "",
                            isPresented: $confirming, titleVisibility: .visible, presenting: plan) { plan in
            Button(label(plan.mode), role: plan.mode == "exclude" ? .destructive : nil) { run(plan) }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.mode == "auto"
                 ? "Their manual include or exclude is cleared, so the rules decide again. A linked campaign can enrol anyone who matches."
                 : plan.mode == "include"
                    ? "They stay in the segment whatever its rules say. A linked campaign can start emailing them."
                    : "They stay out of the segment whatever its rules say. A linked campaign keeps leads it already has.")
        }
        .workspaceAction(action)
        // Nothing frozen in one workspace or access is shown as ready in another; an uncertain change is kept.
        .onChange(of: env.session.workspaceOwner) { action.abandon(); confirming = false; clearPlan(); modes = [:] }
        .onChange(of: env.session.shellIdentity) { confirming = false; clearPlan() }
    }

    private func label(_ mode: String) -> String {
        switch mode {
        case "include": "Always include"
        case "exclude": "Always exclude"
        default: "Follow the rules"
        }
    }

    private func clearPlan() {
        guard !action.busy, !send.uncertain else { return }
        plan = nil
        send.clearSettled()
    }

    private func lookup() async {
        guard !contacts.isEmpty, let owner = env.session.workspaceOwner else { modes = [:]; return }
        let path = "segments/\(segment.recordID)/members/lookup"
        let body = try? APIClient.encoder.encode(["contacts": WorkspaceValue.strings(contacts)])
        let value: WorkspaceValue? = try? await WorkspaceContext.$owner.withValue(owner) {
            try await env.api.request(.post, path, bodyData: body) as WorkspaceValue
        }
        guard env.session.workspaceOwner == owner, let value else { return }
        modes = value.record.object("data").mapValues(\.text)
    }

    /// Freezes the pick, mode, segment and scope on screen for the confirmation.
    private func review() {
        guard manage, !locked, !contacts.isEmpty, contacts.count <= Self.maxPick,
              let owner = env.session.workspaceOwner, !env.session.isSwitchingOrganization else { return }
        var seen = Set<String>()
        let picked = contacts.filter { seen.insert($0).inserted }
        let target = ContactActionTarget(owner: owner, selection: ContactSelection(contacts: picked), count: picked.count)
        send.clearSettled()
        outcome = nil
        plan = Plan(grant: ContactSelectionGrant(contacts: target, session: env.session), segmentID: segment.recordID,
                    segmentName: segmentName, mode: mode)
        confirming = true
    }

    private func problem(_ plan: Plan, _ session: SessionStore) -> String? {
        if let problem = plan.grant.problem(session) { return problem }
        guard ContactSelectionAccess(session: session).manage else {
            return "Your role or the workspace no longer allows changing segments, so nothing was sent."
        }
        guard plan.segmentID == segment.recordID else { return "This change no longer matches the segment on screen, so nothing was sent." }
        return nil
    }

    private func run(_ plan: Plan) {
        guard !action.busy else { return }
        let session = env.session
        if let problem = problem(plan, session) { send.block(problem); return }
        let request = ContactSelectionRequest(selection: plan.grant.target.selection, extra: ModeExtra(mode: plan.mode))
        guard let post = send.prepare("segments/\(plan.segmentID)/members", request, grant: plan.grant) else { return }
        let attempt = send.begin(post)
        let lost = "Warmbly didn't answer, so this may already be set. Send the same change again to ask Warmbly for the first answer, or check where they stand."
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
                if send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt) { lookupRevision += 1 }
                return
            }
            guard let text = ContactSegmentWriteOutcome.text(answer.record, mode: plan.mode, segment: plan.segmentName,
                                                             chosen: plan.grant.count, explicit: true) else {
                send.unreadable(attempt)
                lookupRevision += 1
                return
            }
            guard send.succeeded(attempt) else { return }
            outcome = text
            self.plan = nil
            lookupRevision += 1
        }, in: post.owner.orgID)
    }
}
