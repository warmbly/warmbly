import Foundation
import SwiftUI

// Export of ticked rows, the current search or the whole fixed list, through the protected `WorkspaceExport` download.

// MARK: - Context

/// The list an export starts from, and the fixed search "every" means there.
struct ContactExportContext: Sendable {
    enum Kind: Sendable { case workspace, campaign, segment }

    let kind: Kind
    let id: String
    let name: String

    static let workspace = Self(kind: .workspace, id: "", name: "")
    static func campaign(_ id: String, name: String) -> Self { Self(kind: .campaign, id: id, name: name) }
    static func segment(_ id: String, name: String) -> Self { Self(kind: .segment, id: id, name: name) }

    /// The search that names the whole list; empty for the workspace.
    var base: ContactSearchBody {
        switch kind {
        case .workspace: ContactSearchBody()
        case .campaign: ContactSearchBody(campaignIDs: [id])
        case .segment: ContactSearchBody(segmentIDs: [id])
        }
    }

    var noun: String {
        switch kind {
        case .workspace: "contact"
        case .campaign: "lead"
        case .segment: "member"
        }
    }

    /// Whether a frozen search still stays inside this list.
    func contains(_ body: ContactSearchBody) -> Bool {
        switch kind {
        case .workspace: true
        case .campaign: body.campaignIDs == [id]
        case .segment: body.segmentIDs?.contains(id) == true
        }
    }

    /// Whether `body` matches fewer rows than the whole list; sort order alone narrows nothing.
    func narrows(_ body: ContactSearchBody) -> Bool {
        var plain = body
        plain.sortBy = nil
        plain.reverse = nil
        return ContactExportWire.key(plain) != ContactExportWire.key(base)
    }
}

// MARK: - Frozen grant

/// What the ticked rows can be exported as. The export endpoint takes ids or a search, never a search minus rows.
enum ContactExportPick {
    case none
    case ids([String])
    /// Every match of a frozen search, nothing unticked: the same rows as that search.
    case everyMatch(ContactSearchBody, count: Int)
    /// Every match minus unticked rows that are not all loaded, so they can't be listed exactly.
    case refused(unticked: Int)

    /// Reads a list selection. Exclusions become explicit ids only when every match is loaded for the same search.
    static func from(_ selection: ContactSelection, count: Int, current: ContactSearchBody?, loaded: [String], complete: Bool) -> Self {
        guard selection.all == true else {
            return selection.contacts.isEmpty ? .none : .ids(selection.contacts)
        }
        guard let frozen = selection.filters else { return .none }
        let unticked = selection.exclude ?? []
        if unticked.isEmpty { return .everyMatch(frozen, count: count) }
        if complete, let current, ContactExportWire.key(current) == ContactExportWire.key(frozen) {
            let skip = Set(unticked)
            let ids = loaded.filter { !skip.contains($0) }
            return ids.isEmpty ? .none : .ids(ids)
        }
        return .refused(unticked: unticked.count)
    }
}

/// An export frozen at the tap: who asked, where, under which sign-in and access, and the list as it stood.
struct ContactExportGrant: Identifiable {
    let id = UUID()
    let owner: WorkspaceOwner
    let origin: String
    let signIn: Int
    let access: String
    let context: ContactExportContext
    let pick: ContactExportPick
    /// Names of ticked rows, for the summary.
    let names: [String: String]
    /// The list's search as shown; nil when the rows on screen answered an earlier one.
    let filters: ContactSearchBody?
    /// Matches of `filters`, when the list confirmed it.
    let filteredCount: Int?
    /// Rows in the whole list, when known.
    let wholeCount: Int?
    /// The search in words.
    let criteria: [String]

    @MainActor init?(session: SessionStore, context: ContactExportContext, pick: ContactExportPick, names: [String: String] = [:],
                     filters: ContactSearchBody?, filteredCount: Int?, wholeCount: Int?, criteria: [String]) {
        guard let owner = session.workspaceOwner, ContactExportAccess.allowed(session) else { return nil }
        self.owner = owner
        origin = APIClient.originKey()
        signIn = session.clientPreviewSignIn
        access = session.shellIdentity
        self.context = context
        self.pick = pick
        self.names = names
        // A search that left its list is never carried; the whole list stays available instead.
        self.filters = filters.flatMap { context.contains($0) ? $0 : nil }
        self.filteredCount = filteredCount
        self.wholeCount = wholeCount
        self.criteria = criteria
    }

    /// Why this export can no longer run as frozen, or nil.
    @MainActor func problem(_ session: SessionStore) -> String? {
        guard APIClient.originKey() == origin, session.clientPreviewSignIn == signIn,
              session.workspaceOwner == owner, session.shellIdentity == access,
              !session.isSwitchingOrganization else {
            return "Your sign-in, workspace or role changed since this export was set up. Close it and start again from the list."
        }
        guard ContactExportAccess.allowed(session) else { return "Your role can no longer export contacts." }
        return nil
    }
}

/// Who may export: the route takes View contacts, and a restricted member reaches no contacts route.
enum ContactExportAccess {
    @MainActor static func allowed(_ session: SessionStore) -> Bool { !session.restricted && session.can(.viewContacts) }
}

/// Wire helpers shared by the export sheet.
enum ContactExportWire {
    /// `models.MaxContactExportRows`: one file holds at most this many contacts.
    static let maxRows = 50_000

    /// Ids the export can send as named: present, unique, each a contact id (a UUID).
    static func validIDs(_ ids: [String]) -> Bool {
        !ids.isEmpty && Set(ids).count == ids.count && ids.allSatisfy { UUID(uuidString: $0) != nil }
    }

    static func key(_ body: ContactSearchBody) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(body)
    }

    /// The search as a document for `WorkspaceExport`; nil when it would not encode back byte for byte.
    static func document(_ body: ContactSearchBody) -> WorkspaceValue? {
        guard let bytes = key(body), let doc = try? JSONDecoder().decode(WorkspaceDocument.self, from: bytes) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let again = try? encoder.encode(doc), again == bytes else { return nil }
        return .object(doc)
    }

    static func slug(_ name: String) -> String {
        let lowered = name.lowercased().unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let joined = String(lowered).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return String(joined.prefix(60))
    }
}

// MARK: - Sheet

/// Reviews one export over a frozen grant: which rows, which columns, which file, then saves it to Files.
struct ContactExportSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let grant: ContactExportGrant

    enum Scope: Hashable { case selected, filtered, whole }
    enum Preset: String, CaseIterable, Identifiable {
        case basic, full, campaignReady, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .basic: "Basic"
            case .full: "Full"
            case .campaignReady: "Campaign-ready"
            case .custom: "Custom"
            }
        }
    }

    private static let standard: [(String, String)] = [
        ("email", "Email"), ("first_name", "First name"), ("last_name", "Last name"), ("company", "Company"),
        ("phone", "Phone"), ("subscribed", "Subscribed"), ("categories", "Labels"), ("campaigns", "Campaigns"),
        ("created_at", "Created at"), ("updated_at", "Updated at"), ("id", "Contact ID")
    ]
    private static let leadColumns: [(String, String)] = [
        ("lead_status", "Lead status"), ("lead_opened", "Opened"), ("lead_clicked", "Clicked"), ("lead_replied", "Replied")
    ]

    @State private var scope: Scope?
    @State private var format = "csv"
    @State private var preset = Preset.basic
    @State private var fields: [String] = []
    @State private var custom: [String] = []
    @State private var social: [String] = []
    @State private var customKeys: [String] = []
    @State private var customIssue: String?
    @State private var filename = ""

    init(grant: ContactExportGrant) {
        self.grant = grant
        let start: Scope?
        switch grant.pick {
        case .ids, .everyMatch: start = .selected
        // Never falls back to a broader export after a selection it could not keep.
        case .refused: start = nil
        case .none: start = grant.filters.map { grant.context.narrows($0) } == true ? .filtered : .whole
        }
        _scope = State(initialValue: start)
        let campaign = grant.context.kind == .campaign
        _preset = State(initialValue: campaign ? .campaignReady : .basic)
        _fields = State(initialValue: Self.fields(campaign ? .campaignReady : .basic, lead: campaign))
        let slug = ContactExportWire.slug(grant.context.name)
        switch grant.context.kind {
        case .workspace: _filename = State(initialValue: "contacts")
        case .campaign: _filename = State(initialValue: "\(slug.isEmpty ? "campaign" : slug)-leads")
        case .segment: _filename = State(initialValue: "\(slug.isEmpty ? "segment" : slug)-contacts")
        }
    }

    private static func fields(_ preset: Preset, lead: Bool) -> [String] {
        switch preset {
        case .basic: ["email", "first_name", "last_name", "company", "phone", "subscribed"]
        case .full: standard.map(\.0)
        case .campaignReady: ["email", "first_name", "last_name", "company"] + (lead ? leadColumns.map(\.0) : [])
        case .custom: []
        }
    }

    // MARK: Plan

    private struct Plan {
        let body: WorkspaceDocument
        /// Lead columns fill only when the search names exactly one campaign.
        let leadColumns: Bool
        let count: Int?
        let approximate: Bool
        let phrase: String
    }

    private var selectedAvailable: Bool {
        switch grant.pick {
        case .ids, .everyMatch: true
        default: false
        }
    }

    private var filteredAvailable: Bool { grant.filters.map { grant.context.narrows($0) } ?? false }

    /// The request for a scope, built only from what was frozen; nil when it can't be expressed exactly.
    private func plan(_ scope: Scope) -> (scope: String, ids: [String]?, filters: ContactSearchBody?, count: Int?, approximate: Bool)? {
        let context = grant.context
        switch scope {
        case .selected:
            switch grant.pick {
            case .ids(let ids):
                guard ContactExportWire.validIDs(ids) else { return nil }
                // In a campaign the campaign search rides along, so its lead columns fill.
                return ("selected", ids, context.kind == .campaign ? context.base : nil, ids.count, false)
            case let .everyMatch(search, count):
                guard context.contains(search) else { return nil }
                return ("filtered", nil, search, count, true)
            default: return nil
            }
        case .filtered:
            guard let search = grant.filters, context.narrows(search) else { return nil }
            return ("filtered", nil, search, grant.filteredCount, false)
        case .whole:
            if context.kind == .workspace { return ("all", nil, nil, grant.wholeCount, false) }
            return ("filtered", nil, context.base, grant.wholeCount, false)
        }
    }

    private var current: Plan? {
        guard let scope, let p = plan(scope) else { return nil }
        let lead = p.filters?.campaignIDs?.count == 1
        let columns = Self.standard.map(\.0).filter(fields.contains)
            + (lead ? Self.leadColumns.map(\.0).filter(fields.contains) : [])
            + ContactExportColumns.fields(social: social, custom: custom)
        var body: WorkspaceDocument = ["format": .string(format), "scope": .string(p.scope), "fields": .strings(columns)]
        if let ids = p.ids { body["contact_ids"] = .strings(ids) }
        if let search = p.filters {
            guard let doc = ContactExportWire.document(search) else { return nil }
            body["filters"] = doc
        }
        let name = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { body["filename"] = .string(name) }
        let noun = grant.context.noun
        let phrase: String
        if let count = p.count {
            phrase = "\(p.approximate ? "about " : "")\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
        } else {
            phrase = "every matching \(noun)"
        }
        return Plan(body: body, leadColumns: lead, count: p.count, approximate: p.approximate, phrase: phrase)
    }

    private var columnCount: Int {
        guard let plan = current else { return 0 }
        return plan.body["fields"]?.items.count ?? 0
    }

    /// Why the file can't be asked for now, or nil.
    private var refusal: String? {
        if let problem = grant.problem(env.session) { return problem }
        guard scope != nil else { return "Choose which \(grant.context.noun)s to export." }
        guard let plan = current else { return "This choice can't be exported exactly as frozen. Pick another or close and start again." }
        if let count = plan.count, count > ContactExportWire.maxRows {
            return "That is \(count.formatted()) \(grant.context.noun)s. A file holds at most \(ContactExportWire.maxRows.formatted()), so narrow the search and export the rest separately."
        }
        if columnCount == 0 { return "Pick at least one column." }
        return nil
    }

    // MARK: Body

    var body: some View {
        NavigationStack {
            Form {
                if let problem = grant.problem(env.session) {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning) }
                }
                scopeSection
                Section {
                    Picker("Format", selection: $format) {
                        Text("CSV").tag("csv")
                        Text("XLSX").tag("xlsx")
                        Text("JSON").tag("json")
                    }
                    .pickerStyle(.segmented)
                    TextField("File name", text: $filename)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("File")
                } footer: {
                    Text("CSV opens anywhere, XLSX in Excel, JSON round-trips through import. Leave the name empty for contacts-<date>.")
                }
                columnsSection
                ContactExportExtraColumns(custom: $custom, social: $social, suggested: customKeys, suggestionIssue: customIssue)
                Section {
                    if let refusal {
                        Text(refusal).font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    let plan = current
                    WorkspaceExport(title: plan.map { "Export \($0.phrase)" } ?? "Export",
                                    path: "contacts/export",
                                    filename: "\(filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "contacts" : filename).\(format)",
                                    bodyFields: plan?.body)
                        .frame(minHeight: 44)
                        .disabled(refusal != nil)
                } footer: {
                    Text("A file holds at most \(ContactExportWire.maxRows.formatted()) contacts. Exporting needs View contacts; it changes nothing in the workspace.")
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .task { await loadCustomKeys() }
        // Toggling a column by hand leaves the preset.
        .onChange(of: fields) { _, next in
            if preset != .custom, next != Self.fields(preset, lead: current?.leadColumns ?? false) { preset = .custom }
        }
        // An export set up in another workspace or by another member is never offered to this one.
        .onChange(of: env.session.workspaceOwner) { _, owner in if owner != grant.owner { dismiss() } }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var scopeSection: some View {
        let noun = grant.context.noun
        Section {
            Picker("Rows", selection: $scope) {
                if selectedAvailable { Text(selectedTitle).tag(Optional(Scope.selected)) }
                if filteredAvailable { Text("Current filter").tag(Optional(Scope.filtered)) }
                Text(wholeTitle).tag(Optional(Scope.whole))
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if case let .refused(unticked) = grant.pick {
                Label("Export selected isn't available: you unticked \(unticked.formatted()) row\(unticked == 1 ? "" : "s") after selecting every match, and not every match is loaded, so the exact \(noun)s can't be listed. An export takes listed \(noun)s or a search, never a search minus some rows. Tick the rows you want, or choose Current filter, which includes the unticked rows.",
                      systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if case .ids(let ids) = grant.pick, scope == .selected {
                let names = ids.compactMap { grant.names[$0] }
                if !names.isEmpty {
                    Text(names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " and \((names.count - 6).formatted()) more" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if scope == .filtered || (scope == .selected && isEveryMatch) {
                ForEach(grant.criteria, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
            }
        } header: {
            Text(headerTitle)
        } footer: {
            Text(scopeFooter)
        }
    }

    private var isEveryMatch: Bool {
        if case .everyMatch = grant.pick { return true }
        return false
    }

    private var headerTitle: String {
        switch grant.context.kind {
        case .workspace: "Contacts"
        case .campaign: "Leads of \(grant.context.name)"
        case .segment: "Members of \(grant.context.name)"
        }
    }

    private var selectedTitle: String {
        switch grant.pick {
        case .ids(let ids): "Selected (\(ids.count.formatted()))"
        case let .everyMatch(_, count): "Selected: every match (about \(count.formatted()))"
        default: "Selected"
        }
    }

    private var wholeTitle: String {
        let count = grant.wholeCount.map { " (\($0.formatted()))" } ?? ""
        switch grant.context.kind {
        case .workspace: return "Every contact in the workspace\(count)"
        case .campaign: return "Every lead of this campaign\(count)"
        case .segment: return "Every member of this segment\(count)"
        }
    }

    private var scopeFooter: String {
        switch scope {
        case .selected?:
            return isEveryMatch
                ? "Every row the frozen search matches when the file is built, so the number can move a little."
                : "Exactly the rows you ticked."
        case .filtered?:
            let count = grant.filteredCount.map { "\($0.formatted()) match now. " } ?? ""
            return "\(count)Every row matching the search and filters you had, including any you unticked."
        case .whole?:
            switch grant.context.kind {
            case .workspace: return "Every contact in this workspace, whatever the list shows."
            case .campaign: return "Every lead of \(grant.context.name), never other contacts."
            case .segment: return "Every current member of \(grant.context.name), never other contacts."
            }
        case nil:
            return "Choose the rows to export."
        }
    }

    @ViewBuilder
    private var columnsSection: some View {
        let lead = current?.leadColumns ?? false
        Section {
            Picker("Columns", selection: Binding(get: { preset }, set: { next in
                preset = next
                if next != .custom { fields = Self.fields(next, lead: lead) }
            })) {
                ForEach(Preset.allCases) { Text($0.title).tag($0) }
            }
            WorkspaceChecks(title: "Standard columns", options: Self.standard + (lead ? Self.leadColumns : []), selected: $fields)
            LabeledContent("Columns in the file", value: columnCount.formatted())
        } header: {
            Text("Columns")
        } footer: {
            Text(lead
                 ? "Lead status, opened, clicked and replied fill because this export names exactly one campaign."
                 : "Lead status and engagement columns fill only for an export of exactly one campaign's leads, so they aren't offered here.")
        }
    }

    private func loadCustomKeys() async {
        let owner = grant.owner
        do {
            let value: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("contacts/custom-fields") }
            guard env.session.workspaceOwner == owner else { return }
            // Keys the member chose or typed stay chosen whatever a later list says.
            customKeys = value.record.strings("data")
            customIssue = nil
        } catch is CancellationError {
        } catch {
            customIssue = "Couldn't list suggested custom fields. You can still type a field name. \(error.localizedDescription)"
        }
    }
}

// MARK: - Extra columns

/// Custom-field and social columns an export may add, with the server's identifiers (`custom:<key>`, `social.<channel>[.consent]`).
enum ContactExportColumns {
    /// Social columns the export endpoint accepts (`models.SocialImportTarget`), consent only where the channel records one.
    static var social: [(String, String)] {
        ContactSocialChannel.known.flatMap { channel -> [(String, String)] in
            var out = [("social.\(channel.id)", "\(channel.label) handle")]
            if channel.consentRequired { out.append(("social.\(channel.id).consent", "\(channel.label) consent basis")) }
            return out
        }
    }

    /// Why `raw` can't be added as a custom-field column, or nil; `chosen` are keys already in the file.
    static func problem(_ raw: String, chosen: [String]) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return "Type a custom field name." }
        // Keys are matched exactly, so one the import rules would rewrite names nothing.
        guard ContactImportMappingRules.validKey(key), ContactImportMappingRules.normalize(key) == key else {
            return "“\(key)” isn't a valid custom field name. \(ContactImportMappingRules.customKeyRules)"
        }
        if chosen.contains(key) { return "“\(key)” is already in the file." }
        return nil
    }

    /// The file's extra columns in a stable order: social as listed, then custom fields as added.
    static func fields(social: [String], custom: [String]) -> [String] {
        Self.social.map(\.0).filter(social.contains) + custom.map { "custom:" + $0 }
    }
}

/// Picks custom-field columns (suggested or typed by hand) and optional social columns; shared by both export screens.
struct ContactExportExtraColumns: View {
    @Binding var custom: [String]
    @Binding var social: [String]
    /// The workspace's most common keys; a hint only, since the server lists at most 200.
    let suggested: [String]
    let suggestionIssue: String?

    @State private var draft = ""
    @State private var draftIssue: String?

    var body: some View {
        Section {
            if let suggestionIssue {
                Text(suggestionIssue).font(.footnote).foregroundStyle(WTheme.warning)
            }
            if !suggested.isEmpty {
                WorkspaceChecks(title: "Suggested fields", options: suggested.map { ($0, $0) }, selected: $custom)
            }
            ForEach(custom.filter { !suggested.contains($0) }, id: \.self) { key in
                HStack {
                    Text(key).font(.body.monospaced())
                    Spacer()
                    Button("Remove \(key)", systemImage: "minus.circle.fill") { custom.removeAll { $0 == key } }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(WTheme.negative)
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            HStack {
                TextField("Custom field name", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(add)
                    .onChange(of: draft) { draftIssue = nil }
                Button("Add", action: add)
                    .buttonStyle(.borderless)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .frame(minHeight: 44)
            }
            if let draftIssue {
                Text(draftIssue).font(.footnote).foregroundStyle(WTheme.warning)
            }
        } header: {
            Text("Custom fields")
        } footer: {
            Text("Type the exact name of any custom field your contacts have, even one not suggested. A name no contact has gives an empty column.")
        }
        Section {
            WorkspaceChecks(title: "Social columns", options: ContactExportColumns.social, selected: $social)
        } header: {
            Text("Social")
        } footer: {
            Text("Optional, off by default. A handle column holds the profile saved on each contact. A consent column holds the basis recorded for that channel, such as opt-in, and stays empty when none was recorded; exporting never records or implies consent.")
        }
    }

    private func add() {
        if let problem = ContactExportColumns.problem(draft, chosen: custom) {
            draftIssue = problem
            return
        }
        custom.append(draft.trimmingCharacters(in: .whitespacesAndNewlines))
        draft = ""
        draftIssue = nil
    }
}
