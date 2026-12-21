import SwiftUI

struct ContactLabelsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceGroups(title: "Labels", noun: "label", key: "categories", editable: env.session.canAct(.manageContacts))
    }
}

/// The rules the server holds every label registry to (`grouph`, `pg_group.go`): one per workspace, read from `auth/me`.
enum GroupRegistry {
    static let maxEntries = 100
    static let maxTitleBytes = 50

    /// Presets matching the server's default palette, so a tap gives a color every client draws the same.
    struct Swatch: Hashable, Sendable {
        let name: String
        let hex: String
    }

    static let palette: [Swatch] = [
        .init(name: "Slate", hex: "#94a3b8"), .init(name: "Sky", hex: "#38bdf8"),
        .init(name: "Emerald", hex: "#10b981"), .init(name: "Amber", hex: "#f59e0b"),
        .init(name: "Red", hex: "#ef4444"), .init(name: "Purple", hex: "#a855f7"),
        .init(name: "Pink", hex: "#ec4899"), .init(name: "Teal", hex: "#14b8a6"),
    ]

    /// The action each registry's writes take on the server; a restricted member is refused all of them.
    static func permission(_ key: String) -> OrgPermissions? {
        switch key {
        case "tags": .manageEmails
        case "categories": .manageContacts
        case "folders": .manageCampaigns
        default: nil
        }
    }

    @MainActor static func canWrite(_ key: String, session: SessionStore) -> Bool {
        guard !session.restricted, let permission = permission(key) else { return false }
        return session.canAct(permission)
    }

    /// The open workspace's entries as the session holds them; nil while they are unknown.
    @MainActor static func entries(_ key: String, session: SessionStore) -> [UserGroup]? {
        guard session.workspaceGroupsLoaded, let user = session.user else { return nil }
        switch key {
        case "tags": return user.tags
        case "categories": return user.categories
        case "folders": return user.folders
        default: return nil
        }
    }

    static func validTitle(_ raw: String) -> Bool {
        let title = raw.trimmedField
        return !title.isEmpty && title.utf8.count <= maxTitleBytes
    }

    static func validColor(_ hex: String) -> Bool {
        guard hex.hasPrefix("#"), hex.count == 4 || hex.count == 7 else { return false }
        return hex.dropFirst().allSatisfy(\.isHexDigit)
    }

    static func symbol(_ key: String) -> String { key == "folders" ? "folder" : "tag" }

    /// What deleting one does across the workspace; never the records it was on.
    static func deletion(_ key: String, noun: String, title: String) -> String {
        switch key {
        case "tags":
            "Delete the tag “\(title)” for everyone in this workspace? It comes off every mailbox, and campaigns that pick their sending mailboxes by tag stop matching it, so check their sender settings. The mailboxes stay as they are."
        case "categories":
            "Delete the label “\(title)” for everyone in this workspace? It comes off every contact and conversation, and forms stop adding it. The contacts stay as they are."
        case "folders":
            "Delete the folder “\(title)” for everyone in this workspace? Campaigns in it stay and just leave the folder, and teammates whose access came through this folder lose it."
        default:
            "Delete the \(noun) “\(title)” for everyone in this workspace?"
        }
    }

    /// The entry is no longer on the server: a teammate removed it, or it was never this workspace's.
    static func isGone(_ error: Error) -> Bool {
        if case .server(let status, _) = error as? APIError { return status == 404 }
        return false
    }

    static func gone(_ noun: String) -> WorkspaceIssue {
        WorkspaceIssue("This \(noun) was removed by someone else, so nothing was changed. The list now shows what is left.")
    }
}

struct WorkspaceGroups: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let noun: String
    let key: String
    let editable: Bool
    /// Every reorder goes through one action, so a second tap waits for the first move to land and reload.
    @State private var mover = WorkspaceAction()

    var body: some View {
        let session = env.session
        // The caller's gate and the server's: a role change or a lost grant takes the controls away at once.
        let writable = editable && GroupRegistry.canWrite(key, session: session)
        WorkspaceScreen(title, .init("auth/me", key: key)) { page, load in
            let rows = page.rows.sorted { $0.int("position") < $1.int("position") }
            if writable {
                Section {
                    if rows.count < GroupRegistry.maxEntries {
                        NavigationLink { GroupEditor(noun: noun, key: key, saved: load.reload) } label: {
                            Label("New \(noun)", systemImage: "plus")
                        }
                        .frame(minHeight: 44)
                    } else {
                        Label("New \(noun)", systemImage: "plus").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(rows.count < GroupRegistry.maxEntries
                         ? "\(rows.count) of \(GroupRegistry.maxEntries). Shared with everyone in this workspace."
                         : "A workspace holds up to \(GroupRegistry.maxEntries) \(noun)s. Delete one to add another.")
                }
            }
            Section {
                WorkspaceRows(rows, empty: writable ? "No \(noun)s yet. Create one above." : "No \(noun)s yet.") { row in
                    groupRow(row, rows: rows, writable: writable, session: session)
                }
            }
            // A teammate's create, rename, move or delete lands here and in every picker reading the session.
            .onChange(of: env.realtime.pulse(for: .me)) {
                load.reload()
                Task { await session.refreshUser() }
            }
        }
        .workspaceAction(mover)
    }

    @ViewBuilder
    private func groupRow(_ row: WorkspaceDocument, rows: [WorkspaceDocument], writable: Bool, session: SessionStore) -> some View {
        let path = "\(key)/\(row.recordID)"
        DisclosureGroup {
            if key == "categories", session.can(.viewContacts) {
                NavigationLink("View contacts") {
                    ContactResults(title: row.displayTitle, filter: ["category_ids": .strings([row.recordID])])
                }
            }
            if writable {
                NavigationLink("Edit \(noun)") { GroupEditor(noun: noun, key: key, row: row, saved: {}) }
                if let i = rows.firstIndex(where: { $0.recordID == row.recordID }) {
                    if i > 0 { move("Move up", symbol: "arrow.up", path: path, to: i - 1, session: session) }
                    if i < rows.count - 1 { move("Move down", symbol: "arrow.down", path: path, to: i + 1, session: session) }
                }
                WorkspaceButton("Delete \(noun)", symbol: "trash", destructive: true,
                                confirmation: GroupRegistry.deletion(key, noun: noun, title: row.displayTitle)) {
                    guard GroupRegistry.canWrite(key, session: session) else {
                        throw WorkspaceIssue("You can no longer manage \(noun)s here, so nothing was deleted.")
                    }
                    do {
                        try await env.api.change(.delete, path)
                    } catch where GroupRegistry.isGone(error) {
                        // Already gone: the outcome the member asked for, so only the list catches up.
                    }
                    await session.refreshUser()
                }
            } else {
                WorkspaceFacts(record: row, keys: ["created_at", "updated_at"])
            }
        } label: {
            WorkspaceRow(row.displayTitle, symbol: GroupRegistry.symbol(key),
                         color: WorkspaceColorPicker.color(GroupRegistry.expandedHex(row.text("color")), fallback: WTheme.accentDeep))
        }
    }

    private func move(_ title: String, symbol: String, path: String, to position: Int, session: SessionStore) -> some View {
        Button {
            mover.run({
                guard GroupRegistry.canWrite(key, session: session) else {
                    throw WorkspaceIssue("You can no longer manage \(noun)s here, so nothing was moved.")
                }
                do {
                    try await env.api.change(.patch, "\(path)/move", ["position": .integer(position)])
                } catch where GroupRegistry.isGone(error) {
                    await session.refreshUser()
                    throw GroupRegistry.gone(noun)
                }
                await session.refreshUser()
            }, in: session.currentOrgID)
        } label: {
            Label(title, systemImage: symbol)
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .disabled(mover.busy)
    }
}

extension GroupRegistry {
    /// `#abc` as `#aabbcc`, since the shared color picker reads only the long form.
    static func expandedHex(_ hex: String) -> String {
        guard hex.count == 4, hex.hasPrefix("#") else { return hex }
        return "#" + hex.dropFirst().map { "\($0)\($0)" }.joined()
    }
}

private struct GroupEditor: View {
    @Environment(AppEnvironment.self) private var env
    let noun: String
    let key: String
    let row: WorkspaceDocument
    let saved: () -> Void
    @State private var data: WorkspaceDocument

    init(noun: String, key: String, row: WorkspaceDocument = [:], saved: @escaping () -> Void) {
        self.noun = noun
        self.key = key
        self.row = row
        self.saved = saved
        _data = State(initialValue: row.isEmpty ? ["color": .string(GroupRegistry.palette[1].hex)] : row.only(["title", "color"]))
    }

    private var isNew: Bool { row.isEmpty }

    /// Only what the member changed is sent, so an edit never puts back a teammate's newer name or color.
    private var changes: WorkspaceDocument {
        let title = data.text("title").trimmedField
        let color = data.text("color")
        if isNew { return ["title": .string(title), "color": .string(color)] }
        var fields: WorkspaceDocument = [:]
        if title != row.text("title") { fields["title"] = .string(title) }
        if color != row.text("color") { fields["color"] = .string(color) }
        return fields
    }

    var body: some View {
        let session = env.session
        let writable = GroupRegistry.canWrite(key, session: session)
        // Removed underneath an open editor: the screen says so and nothing can be saved against it.
        let removed = !isNew && GroupRegistry.entries(key, session: session).map { list in !list.contains { $0.id == row.recordID } } == true
        let title = data.text("title").trimmedField
        let validTitle = GroupRegistry.validTitle(title)
        let validColor = GroupRegistry.validColor(data.text("color"))
        let fields = changes
        WorkspaceEditor((isNew ? "New " : "Edit ") + noun,
                        valid: writable && !removed && validTitle && validColor && !fields.isEmpty) {
            guard GroupRegistry.canWrite(key, session: session) else {
                throw WorkspaceIssue("You can no longer manage \(noun)s here, so nothing was saved.")
            }
            do {
                try await env.api.change(isNew ? .post : .patch, isNew ? key : "\(key)/\(row.recordID)", fields)
            } catch where GroupRegistry.isGone(error) {
                await session.refreshUser()
                throw GroupRegistry.gone(noun)
            }
            await session.refreshUser()
            saved()
        } content: {
            if removed {
                Section {
                    Label("This \(noun) was removed by someone else.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                }
            } else if !writable {
                Section {
                    Label("You can no longer manage \(noun)s in this workspace.", systemImage: "lock")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                TextField("Name", text: $data.string("title"))
                    .submitLabel(.done)
            } footer: {
                let bytes = title.utf8.count
                Text(bytes > GroupRegistry.maxTitleBytes
                     ? "Too long: keep the name to \(GroupRegistry.maxTitleBytes) characters or fewer (emoji and accents count more)."
                     : "\(bytes) of \(GroupRegistry.maxTitleBytes). Everyone in this workspace sees this name.")
                    .foregroundStyle(bytes > GroupRegistry.maxTitleBytes ? WTheme.negative : .secondary)
            }
            Section("Color") {
                GroupSwatches(hex: $data.string("color"))
                WorkspaceColorPicker(title: "Custom color", hex: $data.string("color"))
            }
        }
    }
}

/// The preset colors as 44pt targets; the custom picker below covers any other.
private struct GroupSwatches: View {
    @Binding var hex: String

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
            ForEach(GroupRegistry.palette, id: \.hex) { swatch in
                let selected = GroupRegistry.expandedHex(hex).lowercased() == swatch.hex
                Button { hex = swatch.hex } label: {
                    Circle()
                        .fill(WorkspaceColorPicker.color(swatch.hex, fallback: WTheme.accent))
                        .frame(width: 28, height: 28)
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(swatch.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 2)
    }
}

/// Every suppressed address and domain; an entry the recipient made (unsubscribe, complaint, bounce) is removed only past a stronger warning.
struct SuppressionsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var input = ""
    @State private var query = ""
    @State private var result: WorkspaceDocument?
    @State private var adding = false

    var body: some View {
        if env.session.restricted {
            LeadRestrictedNotice().navigationTitle("Suppression list")
        } else {
            WorkspaceScreen("Suppression list", .init("suppressions", query: query.isEmpty ? ["limit": "100"] : ["q": query, "limit": "100"])) { page, load in
                Section {
                    if env.session.canAct(.manageContacts) {
                        Button { adding = true } label: { Label("Add addresses or domains", systemImage: "hand.raised") }
                    }
                } footer: {
                    Text("A bounce lands here only when it says the address cannot receive mail. A full mailbox, a block by the receiving provider, a temporary failure or a bounce with no reason keeps the address; those bounces show in the contact's activity with their cause.")
                }
                if let result {
                    Section("Last added") {
                        LabeledContent("Added", value: result.int("added").formatted())
                        let skipped = result.strings("skipped")
                        if !skipped.isEmpty {
                            DisclosureGroup("Skipped \(skipped.count), not an address or domain") {
                                ForEach(Array(skipped.prefix(100).enumerated()), id: \.offset) { _, value in
                                    Text(value).font(.footnote.monospaced())
                                }
                                if skipped.count > 100 { Text("And \(skipped.count - 100) more.").font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                        Button("Dismiss") { self.result = nil }
                    }
                }
                Section {
                    WorkspaceRows(page.rows, empty: query.isEmpty
                                  ? "Nothing suppressed yet. Recipients who unsubscribe, reply asking to stop, bounce or complain land here automatically."
                                  : "No entries match.") { row in
                        SuppressionRow(row: row, load: load)
                    }
                }
            }
            .searchable(text: $input, prompt: "Address or domain")
            .task(id: input) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                query = input.trimmedField
            }
            .sheet(isPresented: $adding) {
                NavigationStack { SuppressionEditor { result = $0 } }
            }
        }
    }
}

/// How an entry reads: where it came from and, for a bounce, what the receiving server said.
enum SuppressionText {
    static func source(_ source: String) -> String {
        switch source {
        case "bounce": "Bounced"
        case "complaint": "Spam complaint"
        case "unsubscribe": "Unsubscribed"
        case "manual": "Added by hand"
        case "import": "Imported"
        default: source.workspaceLabel
        }
    }

    static func cause(_ cause: String) -> String? {
        switch cause {
        case "recipient_invalid": "Invalid address"
        case "mailbox_full": "Mailbox full"
        case "reputation_block": "Blocked by provider"
        case "transient": "Temporary failure"
        default: nil
        }
    }

    /// The recipient, or the mail system on their behalf, put it there.
    static func recipientTriggered(_ row: WorkspaceDocument) -> Bool {
        ["unsubscribe", "complaint", "bounce"].contains(row.text("source"))
    }
}

private struct SuppressionRow: View {
    @Environment(AppEnvironment.self) private var env
    let row: WorkspaceDocument
    let load: WorkspaceLoad

    private var isDomain: Bool { row.text("kind") == "domain" }
    private var shown: String { isDomain ? "@" + row.text("email") : row.text("email") }

    var body: some View {
        let triggered = SuppressionText.recipientTriggered(row)
        let cause = SuppressionText.cause(row.text("bounce_cause"))
        DisclosureGroup {
            LabeledContent("Applies to", value: isDomain ? "Every address at \(row.text("email"))" : "This address only")
            LabeledContent("Why", value: SuppressionText.source(row.text("source")))
            if let cause { LabeledContent("Bounce cause", value: cause) }
            if !row.text("reason").isEmpty { LabeledContent("Reason", value: row.text("reason")) }
            LabeledContent("Recorded", value: LeadText.date(row.text("created_at")))
            if !row.text("expires_at").isEmpty { LabeledContent("Expires", value: LeadText.date(row.text("expires_at"))) }
            if env.session.canAct(.manageContacts) {
                WorkspaceButton("Remove from list", destructive: true, confirmation: triggered
                    ? "\(shown) \(SuppressionText.source(row.text("source")).lowercased()) on their own. Removing the entry lets campaigns email them again, and that is recorded in the audit log. Continue?"
                    : "Remove \(shown) from the suppression list? Campaigns can email \(isDomain ? "addresses at this domain" : "this address") again.") {
                    try await env.api.change(.delete, "suppressions/\(row.recordID)")
                    load.reload()
                }
            }
        } label: {
            WorkspaceRow(shown, [SuppressionText.source(row.text("source")), cause ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                         symbol: isDomain ? "globe" : "envelope", color: triggered ? WTheme.negative : WTheme.inkSecondary,
                         value: LeadText.date(row.text("created_at")).components(separatedBy: ",").first ?? "")
        }
    }
}

private struct SuppressionEditor: View {
    @Environment(AppEnvironment.self) private var env
    let saved: (WorkspaceDocument) -> Void
    @State private var values = ""
    @State private var reason = ""

    static let maxEntries = 5000

    enum Kind { case email, domain, invalid }

    /// Mirrors the server: a value without "@", or with a leading "@", is a domain.
    static func kind(_ raw: String) -> Kind {
        let value = raw.lowercased()
        let host: String
        if value.hasPrefix("@") { host = String(value.dropFirst()) }
        else if let at = value.lastIndex(of: "@") {
            let local = value[..<at], domain = value[value.index(after: at)...]
            guard !local.isEmpty, domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix("."), !value.contains(" ") else { return .invalid }
            return .email
        } else { host = value }
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(" "), !host.contains("@") else { return .invalid }
        return .domain
    }

    private var entries: [String] {
        var seen = Set<String>()
        return values.split { $0.isNewline || $0 == "," || $0 == ";" }
            .map { String($0).trimmedField }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    var body: some View {
        let list = entries
        let kinds = list.map(Self.kind)
        let emails = kinds.filter { $0 == .email }.count
        let domains = kinds.filter { $0 == .domain }.count
        let invalid = kinds.filter { $0 == .invalid }.count
        WorkspaceEditor("Suppress recipients", submit: "Add", valid: emails + domains > 0 && list.count <= Self.maxEntries && reason.count <= 200,
                        confirmation: confirmation(emails: emails, domains: domains, invalid: invalid)) {
            let response = try await env.api.change(.post, "suppressions", [
                "entries": .records(list.map { ["value": .string($0)] }), "reason": .string(reason.trimmedField)
            ])
            saved(response.record)
        } content: {
            Section {
                TextField("One address or domain per line", text: $values, axis: .vertical)
                    .lineLimit(6...24).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
            } footer: {
                Text("An address stops mail to that person. A domain, such as acme.com or @acme.com, stops mail to everyone at it.")
            }
            if !list.isEmpty {
                Section("Review") {
                    LabeledContent("Addresses", value: emails.formatted())
                    LabeledContent("Domains (everyone there)", value: domains.formatted())
                    if invalid > 0 {
                        LabeledContent("Will be skipped", value: invalid.formatted()).foregroundStyle(WTheme.warning)
                    }
                    if list.count > Self.maxEntries {
                        Label("Add at most 5,000 at a time.", systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    }
                }
            }
            Section {
                TextField("Reason (optional)", text: $reason)
            } footer: {
                Text(reason.count > 200 ? "Keep the reason under 200 characters." : "For example, existing customer or partner.")
            }
        }
    }

    private func confirmation(emails: Int, domains: Int, invalid: Int) -> String {
        var parts: [String] = []
        if emails > 0 { parts.append("\(emails.formatted()) address\(emails == 1 ? "" : "es")") }
        if domains > 0 { parts.append("\(domains.formatted()) domain\(domains == 1 ? "" : "s"), covering everyone at \(domains == 1 ? "it" : "them")") }
        var text = "Add " + parts.joined(separator: " and ") + " to the suppression list? No campaign will email them."
        if invalid > 0 { text += " \(invalid) that don't look like an address or domain will be skipped." }
        return text
    }
}
