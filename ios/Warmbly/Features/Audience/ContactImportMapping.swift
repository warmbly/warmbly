import SwiftUI

/// Where an import column can go; mirrors `models.ContactImportColumnTarget` and `models.SocialImportTarget`.
enum ContactImportTargets {
    static let socialChannels: [(id: String, name: String)] = [
        ("linkedin", "LinkedIn"), ("instagram", "Instagram"), ("whatsapp", "WhatsApp"),
        ("telegram", "Telegram"), ("facebook", "Facebook"),
    ]

    static let standard: [(id: String, label: String)] = [
        ("ignore", "Ignore"), ("email", "Email"), ("first_name", "First name"), ("last_name", "Last name"),
        ("company", "Company"), ("phone", "Phone"), ("subscribed", "Subscribed"), ("categories", "Labels"),
        ("verification_status", "Verification status"), ("custom", "Custom field"),
    ]

    static var all: [(id: String, label: String)] {
        standard + socialChannels.flatMap { channel -> [(id: String, label: String)] in
            [(id: "social.\(channel.id)", label: channel.name), (id: "social.\(channel.id).consent", label: "\(channel.name) consent")]
        }
    }

    /// Mirrors `emailverify.KnownVocabulary`'s providers.
    static let verificationProviders: [(id: String, label: String)] = [
        ("zerobounce", "ZeroBounce"), ("millionverifier", "MillionVerifier"), ("cleanmylist", "CleanMyList"),
        ("mailveri", "MailVeri"), ("neverbounce", "NeverBounce"), ("bouncer", "Bouncer"), ("kickbox", "Kickbox"),
        ("emailable", "Emailable"), ("debounce", "DeBounce"), ("clearout", "Clearout"),
        ("emaillistverify", "EmailListVerify"), ("builtin", "Warmbly"),
    ]

    /// Mirrors `emailverify.KnownVocabulary`, aliases included.
    static func vocabulary(_ name: String) -> String? {
        let key = name.lowercased().filter { !" _-.".contains($0) }.trimmingCharacters(in: .whitespaces)
        let aliases = ["mv": "millionverifier", "zb": "zerobounce", "nb": "neverbounce", "usebouncer": "bouncer",
                       "elv": "emaillistverify", "warmbly": "builtin"]
        if let alias = aliases[key] { return alias }
        return verificationProviders.contains { $0.id == key } ? key : nil
    }

    static func label(_ target: String) -> String {
        if target.isEmpty { return "Ignore" }
        if target.hasPrefix("custom:") { return "Custom field" }
        return all.first { $0.id == target }?.label ?? target.workspaceLabel
    }

    static func hint(_ target: String) -> String? {
        switch target {
        case "email": "Required. One contact per address; rows without a readable address are skipped."
        case "subscribed": "Yes/No style values set whether a contact may be emailed. Without it, the default below applies."
        case "categories": "Label names, separated by commas or semicolons. Missing labels are created."
        case "verification_status":
            "Reads verdicts from Warmbly or another verifier. A value nobody recognises leaves the contact unverified."
        case let t where t.hasPrefix("social.") && t.hasSuffix(".consent"):
            "The consent basis for outreach there: opt_in, existing_conversation, imported_with_consent or friend. Anything else is ignored."
        case let t where t.hasPrefix("social."): "A handle or profile link on that channel."
        case "ignore", "": "This column isn't imported."
        default: nil
        }
    }
}

/// One column's mapping read through the server's rules (`resolveMapping`).
struct ContactImportMappingRules {
    static let customKeyRules = "Use letters, numbers, underscores, spaces or dashes."

    static func normalize(_ key: String) -> String {
        key.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Mirrors `utils.IsValidJSONKey` after `NormalizeJSONKey`.
    static func validKey(_ key: String) -> Bool {
        let k = normalize(key)
        guard !k.isEmpty, k.utf8.count <= 255 else { return false }
        return k.range(of: #"^[A-Za-z0-9_]+(?:[ -]+[A-Za-z0-9_]+)*$"#, options: .regularExpression) != nil
    }

    /// A heading turned into a name the server accepts, or "" when nothing usable survives.
    static func suggestKey(_ heading: String) -> String {
        let cleaned = heading.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" ? String($0) : " " }
            .joined()
        let trimmed = normalize(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "- "))
        return validKey(trimmed) ? trimmed : ""
    }

    static func isCustom(_ target: String) -> Bool { target == "custom" || target.hasPrefix("custom:") }

    static func customKey(_ item: WorkspaceDocument) -> String {
        let target = item.text("target")
        guard isCustom(target) else { return "" }
        let explicit = normalize(item.text("custom_key"))
        return explicit.isEmpty ? normalize(String(target.dropFirst("custom:".count))) : explicit
    }

    /// Where a mapping writes, so two columns writing one place can be spotted; nil for targets taking many columns.
    static func identity(_ item: WorkspaceDocument) -> String? {
        let target = item.text("target")
        if target.isEmpty || target == "ignore" || target == "categories" { return nil }
        if isCustom(target) {
            let key = customKey(item)
            return key.isEmpty ? nil : "custom:" + key.lowercased()
        }
        return target
    }

    /// Why the server would refuse this column, or nil.
    static func problem(_ item: WorkspaceDocument) -> String? {
        let target = item.text("target")
        let column = item.int("index") + 1
        if item.int("index", -1) < 0 { return "Column \(column) is out of range." }
        if isCustom(target) {
            let key = customKey(item)
            if key.isEmpty { return "Column \(column) needs a custom field name." }
            if !validKey(key) { return "“\(key)” isn't a valid field name. \(customKeyRules)" }
        }
        if target == "verification_status" {
            let provider = item.text("verification_provider").trimmingCharacters(in: .whitespaces)
            if !provider.isEmpty, ContactImportTargets.vocabulary(provider) == nil {
                return "Column \(column) names an unknown verification provider “\(provider)”."
            }
        }
        let known = ContactImportTargets.all.contains { $0.id == target } || target.hasPrefix("custom:") || target.isEmpty
        if !known { return "Column \(column) goes to “\(target)”, which this version doesn't recognise. Pick another destination." }
        return nil
    }

    /// Every reason the mapping can't be started; saving a draft is still allowed.
    static func blocking(_ mapping: [WorkspaceDocument]) -> [String] {
        var out = mapping.compactMap(problem)
        if !mapping.contains(where: { $0.text("target") == "email" }) { out.append("Map one column to Email.") }
        return out
    }

    /// Columns sharing one destination; the server keeps one value per contact, so these are worth a look.
    static func collisions(_ mapping: [WorkspaceDocument]) -> [String: [Int]] {
        var by: [String: [Int]] = [:]
        for item in mapping { if let id = identity(item) { by[id, default: []].append(item.int("index")) } }
        return by.filter { $0.value.count > 1 }
    }

    static func collisionNotes(_ mapping: [WorkspaceDocument]) -> [String] {
        collisions(mapping).sorted { $0.key < $1.key }.map { id, columns in
            let name = id.hasPrefix("custom:") ? "the custom field “\(id.dropFirst(7))”" : ContactImportTargets.label(id)
            let list = columns.sorted().map { "\($0 + 1)" }.joined(separator: ", ")
            return "Columns \(list) all go to \(name). Only one value is kept per contact, so ignore the ones you don't need."
        }
    }

    /// The fields that travel for one mapping entry, as the server reads it.
    static func clean(_ item: WorkspaceDocument) -> WorkspaceDocument {
        var out = item.only(["index", "target"])
        let target = item.text("target")
        if isCustom(target) { out["target"] = .string("custom"); out["custom_key"] = .string(customKey(item)) }
        if target == "verification_status", !item.text("verification_provider").isEmpty {
            out["verification_provider"] = item["verification_provider"]
        }
        return out
    }
}

/// A preview read under the header choice on screen; mirrors the dashboard's `derivePreview`.
struct ContactImportColumns {
    let headings: [String]
    let blank: Set<Int>
    let samples: [[String]]
    let total: Int
    let stats: [WorkspaceDocument]
    /// Stats were measured under the other header choice, so they are approximate.
    let approximate: Bool
    let inferred: Set<Int>
    let savedMapping: Bool

    init(preview: WorkspaceDocument, fallback: [String], hasHeader: Bool) {
        let detected = preview.flag("has_header", hasHeader)
        var heads = preview["columns"]?.items.map(\.text) ?? []
        if heads.isEmpty { heads = fallback }
        var rows = preview["sample_rows"]?.items.map { $0.items.map(\.text) } ?? []
        var total = preview.int("total_rows")
        let synth: (Int) -> String = { "Column \($0 + 1)" }
        if hasHeader != detected {
            if hasHeader {
                let first = rows.first ?? []
                rows = Array(rows.dropFirst())
                heads = heads.indices.map { i in
                    let value = first.indices.contains(i) ? first[i].trimmingCharacters(in: .whitespaces) : ""
                    return value.isEmpty ? synth(i) : value
                }
                total = max(0, total - 1)
            } else {
                rows.insert(heads.enumerated().map { $1 == synth($0) ? "" : $1 }, at: 0)
                heads = heads.indices.map(synth)
                total += 1
            }
        }
        headings = heads
        blank = Set(heads.indices.filter { heads[$0].trimmingCharacters(in: .whitespaces).isEmpty || heads[$0] == synth($0) })
        samples = rows
        self.total = total
        stats = preview["column_stats"]?.records ?? []
        approximate = hasHeader != detected
        inferred = Set((preview["inferred_columns"]?.items ?? []).compactMap { Int($0.text) })
        savedMapping = preview.text("mapping_source") == "saved"
    }

    func title(_ i: Int) -> String {
        let h = headings.indices.contains(i) ? headings[i].trimmingCharacters(in: .whitespaces) : ""
        return blank.contains(i) || h.isEmpty ? "Column \(i + 1)" : h
    }

    /// A few distinct values, from whole-file stats when sent, else from the sample rows.
    func examples(_ i: Int, limit: Int = 3) -> [String] {
        if stats.indices.contains(i), !approximate {
            let values = stats[i].strings("samples")
            if !values.isEmpty { return Array(values.prefix(limit)).map(Self.safe) }
        }
        var out: [String] = []
        for row in samples where row.indices.contains(i) {
            let v = row[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty, !out.contains(v) { out.append(v) }
            if out.count >= limit { break }
        }
        return out.map(Self.safe)
    }

    /// "92% filled · 40 distinct", or nil without whole-file stats.
    func fill(_ i: Int) -> String? {
        guard stats.indices.contains(i), total > 0 else { return nil }
        let s = stats[i]
        let pct = Int((min(1, Double(s.int("filled")) / Double(total)) * 100).rounded())
        let distinct = s.int("distinct")
        let d = distinct >= 1000 ? "1,000+ distinct" : "\(distinct) distinct"
        return (approximate ? "About " : "") + "\(pct)% filled · \(d)"
    }

    func empty(_ i: Int) -> Bool {
        guard stats.indices.contains(i), !approximate else { return false }
        return stats[i].int("filled") == 0
    }

    /// One line, no control characters, bounded, so a cell never reflows the screen.
    static func safe(_ value: String) -> String {
        let flat = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == " " }
            .map(Character.init))
        return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
    }
}

struct ContactColumnMapping: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var data: WorkspaceDocument
    let preview: WorkspaceDocument
    var columns: [String] = []
    var key = "mapping"
    @State private var filter = Filter.all
    @State private var search = ""
    @State private var fields = ContactImportFieldKeys()
    @State private var identity: Int?
    @State private var claim: ContactImportClaimPlan?
    @State private var claimStale = false

    enum Filter: String, CaseIterable { case all = "All", unmapped = "Unmapped", mapped = "Mapped", attention = "Check" }

    private var view: ContactImportColumns {
        ContactImportColumns(preview: preview, fallback: columns, hasHeader: hasHeader)
    }

    private var hasHeader: Bool { data.flag("has_header", preview.flag("has_header")) }

    private var scope: ContactImportFieldKeys.Scope? {
        guard let owner = env.session.workspaceOwner, let identity else { return nil }
        return .init(owner: owner, identity: identity, server: APIClient.originKey())
    }

    private var names: [String] { fields.names(for: scope) }

    private func entry(_ index: Int) -> WorkspaceDocument {
        data.rows(key).first { $0.int("index") == index } ?? ["index": .integer(index), "target": .string("ignore")]
    }

    private func binding(_ index: Int, heading: String) -> Binding<WorkspaceDocument> {
        Binding(get: { entry(index) }, set: { updated in
            var mapping = data.rows(key).filter { $0.int("index") != index }
            var item = updated.only(["index", "target"])
            item["index"] = .integer(index)
            let target = item.text("target")
            if ContactImportMappingRules.isCustom(target) {
                let typed = updated["custom_key"]?.text ?? ""
                // A fresh custom pick starts from the workspace's spelling of the heading, else the heading itself.
                item["custom_key"] = .string(updated["custom_key"] == nil
                    ? (ContactImportFieldMatch.existing(heading, in: names) ?? ContactImportMappingRules.suggestKey(heading)) : typed)
            }
            if target == "verification_status", let provider = updated["verification_provider"], !provider.text.isEmpty {
                item["verification_provider"] = provider
            }
            mapping.append(item)
            data[key] = .records(mapping.sorted { $0.int("index") < $1.int("index") })
        })
    }

    /// A guessed column keeps its marker only while it still holds the guess.
    private func inferred(_ i: Int, _ cols: ContactImportColumns) -> Bool {
        guard cols.inferred.contains(i) else { return false }
        let suggested = preview["suggested_mapping"]?.records ?? []
        guard let guess = suggested.first(where: { $0.int("index") == i }) else { return suggested.isEmpty }
        let item = entry(i)
        return guess.text("target") == item.text("target")
            && ContactImportMappingRules.customKey(guess) == ContactImportMappingRules.customKey(item)
    }

    private func attention(_ i: Int, _ cols: ContactImportColumns, collisions: Set<Int>) -> Bool {
        let item = entry(i)
        return ContactImportMappingRules.problem(item) != nil || collisions.contains(i) || inferred(i, cols)
            || (cols.empty(i) && item.text("target") != "ignore")
    }

    private func unmapped(_ i: Int) -> Bool {
        let target = entry(i).text("target")
        return target.isEmpty || target == "ignore"
    }

    private func matches(_ i: Int, _ cols: ContactImportColumns, term: String) -> Bool {
        guard !term.isEmpty else { return true }
        let item = entry(i)
        return cols.title(i).localizedCaseInsensitiveContains(term)
            || ContactImportTargets.label(item.text("target")).localizedCaseInsensitiveContains(term)
            || ContactImportMappingRules.customKey(item).localizedCaseInsensitiveContains(term)
            || cols.examples(i).contains { $0.localizedCaseInsensitiveContains(term) }
    }

    /// The first column whose values look like addresses, offered only while no column in the file goes to Email.
    private func emailCandidate(_ cols: ContactImportColumns) -> Int? {
        let mapping = data.rows(key)
        guard !mapping.contains(where: { $0.text("target") == "email" && $0.int("index") < cols.headings.count }) else { return nil }
        return cols.headings.indices.first { i in cols.examples(i).contains(where: ContactImportFieldMatch.looksLikeEmail) }
    }

    /// Maps the suggested column to Email only if nothing moved since the button was drawn.
    private func useAsEmail(_ index: Int, shown target: String) {
        let cols = view
        guard emailCandidate(cols) == index, entry(index).text("target") == target else { return }
        binding(index, heading: cols.title(index)).wrappedValue = ["index": .integer(index), "target": .string("email")]
    }

    /// Applies the reviewed columns only when the same plan still holds for this draft.
    private func applyClaim(_ reviewed: ContactImportClaimPlan) {
        let current = ContactImportClaimPlan.make(columns: view, mapping: data.rows(key), hasHeader: hasHeader, names: names)
        guard current == reviewed else { claimStale = true; return }
        data[key] = .records(reviewed.apply(to: data.rows(key)))
    }

    /// Listed names that another column already writes, with that column's number, for column `index`.
    private func taken(except index: Int) -> [String: Int] {
        var out: [String: Int] = [:]
        for item in data.rows(key) where item.int("index") != index {
            let k = ContactImportMappingRules.customKey(item)
            if !k.isEmpty, out[k] == nil { out[k] = item.int("index") + 1 }
        }
        return out
    }

    var body: some View {
        let cols = view
        let mapping = data.rows(key)
        let collided = Set(ContactImportMappingRules.collisions(mapping).values.flatMap { $0 })
        let term = search.trimmingCharacters(in: .whitespaces)
        let indexes = cols.headings.indices.filter { i in
            switch filter {
            case .all: break
            case .unmapped: if !unmapped(i) { return false }
            case .mapped: if unmapped(i) { return false }
            case .attention: if !attention(i, cols, collisions: collided) { return false }
            }
            return matches(i, cols, term: term)
        }
        let guessed = cols.headings.indices.filter { inferred($0, cols) }.count
        let orphans = mapping.filter { $0.int("index") >= cols.headings.count && $0.text("target") != "ignore" }
        let plan = ContactImportClaimPlan.make(columns: cols, mapping: mapping, hasHeader: hasHeader, names: names)
        let candidate = emailCandidate(cols)
        Section {
            Toggle("First row has column names", isOn: $data.flag("has_header", default: preview.flag("has_header")))
            if cols.savedMapping {
                Label("Mapped like your last import with these headings.", systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if guessed > 0 {
                Label("Warmbly guessed \(guessed == 1 ? "one column" : "\(guessed) columns") from their contents. Check them before importing.",
                      systemImage: "sparkle.magnifyingglass")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            if cols.approximate {
                Text("Fill rates were measured with the other heading choice, so they're approximate.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let candidate {
                let target = entry(candidate).text("target")
                VStack(alignment: .leading, spacing: 6) {
                    Label("Every contact needs an email address. Pick the column that holds them.", systemImage: "envelope")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                    Button {
                        useAsEmail(candidate, shown: target)
                    } label: {
                        Text(unmapped(candidate) ? "Use “\(cols.title(candidate))” as Email"
                             : "Use “\(cols.title(candidate))” as Email instead of \(ContactImportTargets.label(target))")
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.borderless).frame(minHeight: 44)
                }
            }
            ForEach(ContactImportMappingRules.collisionNotes(mapping), id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
            }
            NavigationLink {
                ContactImportContactPreview(columns: cols, mapping: mapping)
            } label: {
                Label("Preview contacts", systemImage: "eye")
            }
            if !plan.items.isEmpty {
                Button {
                    claimStale = false
                    claim = plan
                } label: {
                    Label("Keep \(plan.items.count) ignored column\(plan.items.count == 1 ? "" : "s") as custom fields…", systemImage: "curlybraces")
                }
                .frame(minHeight: 44)
            }
            if claimStale {
                Text("The columns changed before you confirmed, so nothing was changed. Review them again.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            if cols.headings.count > 1 {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .filterPickerStyle(menu: typeSize.isAccessibilitySize)
            }
            if cols.headings.count > 6 {
                TextField("Find a column, field or value", text: $search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 44)
            }
            if indexes.isEmpty {
                Text(filter == .unmapped && term.isEmpty ? "Every column is mapped." : "No columns match.").foregroundStyle(.secondary)
            }
            if !indexes.isEmpty, filter != .all || !term.isEmpty {
                Text("Showing \(indexes.count) of \(cols.headings.count) columns").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(indexes, id: \.self) { i in
                let field = binding(i, heading: cols.title(i))
                NavigationLink {
                    ContactImportColumnPage(field: field, index: i, columns: cols, inferred: inferred(i, cols), fields: fields,
                                            names: names, listed: fields.loaded(for: scope), taken: taken(except: i))
                } label: {
                    columnRow(i, cols, item: field.wrappedValue, collided: collided.contains(i), guessed: inferred(i, cols))
                }
            }
            ForEach(orphans.indices, id: \.self) { n in
                let item = orphans[n]
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Column \(item.int("index") + 1) · not in this file")
                        Text("Saved as \(ContactImportTargets.label(item.text("target"))). It reads nothing from this file.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        data[key] = .records(data.rows(key).filter { $0.int("index") != item.int("index") })
                    }
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Columns (\(cols.headings.count))")
        } footer: {
            Text("Columns keep their position, so a blank heading still maps the right values. Unmapped columns are ignored.")
        }
        .task(id: env.session.user?.id) { identity = await env.api.identity }
        .task(id: scope) {
            guard scope != nil, !fields.loaded(for: scope) else { return }
            await fields.load(env)
        }
        .onChange(of: env.session.workspaceOwner) { claim = nil; claimStale = false }
        .sheet(item: $claim) { reviewed in
            ContactImportClaimSheet(plan: reviewed, fields: fields, listed: fields.loaded(for: scope)) { applyClaim(reviewed) }
        }
    }

    private func columnRow(_ i: Int, _ cols: ContactImportColumns, item: WorkspaceDocument, collided: Bool, guessed: Bool) -> some View {
        let target = item.text("target")
        let problem = ContactImportMappingRules.problem(item)
        let custom = ContactImportMappingRules.customKey(item)
        let destination = ContactImportMappingRules.isCustom(target) ? "Custom: \(custom.isEmpty ? "unnamed" : custom)" : ContactImportTargets.label(target)
        return VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: cols.title(i)).font(.body.weight(.medium)).foregroundStyle(cols.blank.contains(i) ? .secondary : WTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(destination).font(.subheadline)
                        .foregroundStyle(target == "ignore" || target.isEmpty ? .secondary : WTheme.accentDeep).lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: cols.title(i)).font(.body.weight(.medium)).foregroundStyle(cols.blank.contains(i) ? .secondary : WTheme.ink)
                        .lineLimit(2)
                    Text(destination).font(.subheadline)
                        .foregroundStyle(target == "ignore" || target.isEmpty ? .secondary : WTheme.accentDeep).lineLimit(2)
                }
            }
            let examples = cols.examples(i)
            Text(verbatim: examples.isEmpty ? "No values in the preview" : examples.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let fill = cols.fill(i) {
                Text(fill).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(WTheme.negative)
            } else if collided {
                Text("Another column writes the same field.").font(.caption).foregroundStyle(WTheme.warning)
            } else if guessed {
                Text("Guessed from its contents.").font(.caption).foregroundStyle(WTheme.warning)
            } else if cols.empty(i), target != "ignore", !target.isEmpty {
                Text("Empty in every row.").font(.caption).foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Segmented at regular sizes, a menu at accessibility sizes where four segments no longer fit.
private extension View {
    @ViewBuilder func filterPickerStyle(menu: Bool) -> some View {
        if menu { pickerStyle(.menu) } else { pickerStyle(.segmented) }
    }
}

/// One column: its destination, what that means, and its values.
private struct ContactImportColumnPage: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var field: WorkspaceDocument
    let index: Int
    let columns: ContactImportColumns
    let inferred: Bool
    let fields: ContactImportFieldKeys
    let names: [String]
    let listed: Bool
    let taken: [String: Int]

    private var target: Binding<String> {
        Binding(get: {
            let t = field.text("target")
            return t.hasPrefix("custom:") ? "custom" : (t.isEmpty ? "ignore" : t)
        }, set: { value in
            var next = field
            next["target"] = .string(value)
            if value != "custom" { next["custom_key"] = nil }
            if value == "custom", ContactImportMappingRules.customKey(field).isEmpty { next["custom_key"] = nil }
            if value != "verification_status" { next["verification_provider"] = nil }
            field = next
        })
    }

    private func setKey(_ key: String) {
        var next = field
        next["target"] = .string("custom")
        next["custom_key"] = .string(key)
        field = next
    }

    var body: some View {
        let current = target.wrappedValue
        let known = ContactImportTargets.all.contains { $0.id == current }
        Form {
            Section {
                Picker("Destination", selection: target) {
                    if !known { Text("Unrecognised (\(current))").tag(current) }
                    ForEach(ContactImportTargets.standard, id: \.id) { Text($0.label).tag($0.id) }
                    Section("Social") {
                        ForEach(ContactImportTargets.all.filter { $0.id.hasPrefix("social.") }, id: \.id) { Text($0.label).tag($0.id) }
                    }
                }
                .pickerStyle(.navigationLink)
                if current == "custom" {
                    TextField("Field name", text: Binding(
                        get: { field.text("custom_key", ContactImportMappingRules.customKey(field)) },
                        set: { field["custom_key"] = .string($0) }
                    ))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 44)
                    NavigationLink {
                        ContactImportFieldPicker(names: names, fields: fields, listed: listed,
                                                 current: ContactImportMappingRules.customKey(field), taken: taken, pick: setKey)
                    } label: {
                        Label("Choose one of your fields", systemImage: "curlybraces")
                    }
                    keyStatus
                }
                if current == "verification_status" {
                    let provider = field.text("verification_provider")
                    Picker("Verifier", selection: Binding(
                        get: { provider }, set: { field["verification_provider"] = $0.isEmpty ? nil : .string($0) }
                    )) {
                        Text("Recognise each value").tag("")
                        if !provider.isEmpty, !ContactImportTargets.verificationProviders.contains(where: { $0.id == provider }) {
                            Text(ContactImportTargets.vocabulary(provider) == nil ? "Unknown (\(provider))" : "Saved as \(provider)").tag(provider)
                        }
                        ForEach(ContactImportTargets.verificationProviders, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    .pickerStyle(.navigationLink)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let problem = ContactImportMappingRules.problem(field) {
                        Text(problem).foregroundStyle(WTheme.negative)
                    } else if current == "custom" {
                        Text("Stored on each contact and usable in email copy. \(ContactImportMappingRules.customKeyRules)")
                    }
                    if let hint = ContactImportTargets.hint(current) { Text(hint) }
                }
            }
            Section("About this column") {
                if columns.blank.contains(index) {
                    Text("This column has no heading in the file.").foregroundStyle(.secondary)
                }
                if inferred {
                    Text("Its destination was guessed from the values below.").foregroundStyle(WTheme.warning)
                }
                if let fill = columns.fill(index) { LabeledContent("Across the file", value: fill) }
                LabeledContent("Rows", value: columns.total.formatted())
            }
            Section {
                let values = columns.examples(index, limit: 12)
                if values.isEmpty {
                    Text("No values in the preview.").foregroundStyle(.secondary)
                }
                ForEach(values.indices, id: \.self) { n in
                    Text(verbatim: values[n]).lineLimit(2).textSelection(.enabled)
                }
            } header: {
                Text("Example values")
            } footer: {
                Text(columns.stats.indices.contains(index) && !columns.approximate
                     ? "Distinct values from the whole file." : "From the first rows of the file.")
            }
        }
        .navigationTitle(columns.title(index))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// What this name does to the workspace's fields, said only from the list Warmbly returned.
    @ViewBuilder private var keyStatus: some View {
        let key = ContactImportMappingRules.customKey(field)
        if !key.isEmpty, ContactImportMappingRules.validKey(key) {
            if listed {
                switch ContactImportFieldMatch.status(key, in: names) {
                case .existing:
                    Label("Fills your existing field", systemImage: "checkmark").font(.footnote).foregroundStyle(WTheme.positive)
                case let .similar(existing):
                    VStack(alignment: .leading, spacing: 4) {
                        Label("You already have “\(existing)”.", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(WTheme.warning)
                        Button("Use “\(existing)”") { setKey(existing) }.buttonStyle(.borderless).frame(minHeight: 44)
                    }
                case .unlisted:
                    Label(names.count >= ContactImportFieldKeys.listLimit
                          ? "Not among your most used fields. It's created if it doesn't exist yet."
                          : "Not in your field list, so it's created as a new field.",
                          systemImage: "plus").font(.footnote).foregroundStyle(WTheme.accentDeep)
                }
            } else if fields.loading {
                ProgressView()
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(fields.issue ?? "Your field names aren't loaded, so Warmbly can't say yet whether this field exists.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if fields.issue != nil {
                        Button("Try again") { Task { await fields.load(env) } }.buttonStyle(.borderless).frame(minHeight: 44)
                    }
                }
            }
        }
    }
}
