import Foundation
import SwiftUI

struct SocialFinder: View {
    @Environment(AppEnvironment.self) private var env
    var body: some View {
        WorkspaceScreen("LinkedIn search", .init("social/search/catalog")) { page, _ in
            let catalog = page.rows.isEmpty ? page.root.rows("sources") : page.rows
            Section {
                WorkspaceRows(catalog, empty: "No search products are available for this account.") { product in
                    NavigationLink { SocialQueryEditor(catalog: catalog, product: product) } label: {
                        WorkspaceRow(product.text("label"), product.text("note", product.text("licence").isEmpty ? "" : "Needs " + SocialFinderRules.licenceName(product.text("licence"))),
                                     symbol: "magnifyingglass")
                    }
                }
            } header: {
                Text("New search")
            } footer: {
                Text("These are the searches LinkedIn offers this workspace. Each one runs on an active account holding the licence it needs; you can see which accounts qualify before searching.")
            }
            NavigationLink("Saved searches") {
                WorkspaceScreen("Saved searches", .init("social/saved-searches")) { page, load in
                    WorkspaceRows(page.rows, empty: "Save a search to reuse its filters.") { row in
                        let product = catalog.first { $0.text("source") == row.object("query").text("source") } ?? [:]
                        Section {
                            NavigationLink { SocialQueryEditor(catalog: catalog, product: product, saved: row) } label: {
                                WorkspaceRow(row.displayTitle, product.text("label"))
                            }
                            WorkspaceButton("Delete search", destructive: true, confirmation: "Delete “\(row.displayTitle)”?") {
                                try await env.api.change(.delete, "social/saved-searches/\(row.recordID)")
                                load.reload()
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct SocialQueryEditor: View {
    @Environment(AppEnvironment.self) private var env
    let catalog: [WorkspaceDocument]
    @State private var draft: WorkspaceDocument
    @State private var saved: WorkspaceDocument
    @State private var account = ""
    @State private var link = ""
    @State private var prompt = ""
    @State private var name: String
    @State private var hints: WorkspaceDocument?
    @State private var submitted: WorkspaceDocument?
    @State private var page: WorkspaceDocument = [:]
    @State private var hits: [WorkspaceDocument] = []
    @State private var selected = Set<String>()
    @State private var savedNotice = false
    /// One search or page at a time, from either button; a newer request or an edit makes an older answer stale.
    @State private var running = false
    @State private var generation = 0
    /// The last AI answer and the filters it was asked about; applied only when the member chooses it.
    @State private var suggestion: WorkspaceDocument?
    @State private var suggestionBase: WorkspaceDocument = [:]
    /// Set when this search was prepared from another one; says nothing has been searched yet.
    @State private var preparedNote: String?
    /// Who, where and what the listed results belong to; later pages, selections and imports must still match it.
    @State private var binding: SocialSearchBinding?
    /// Cursors already sent for the listed results, so a repeated one ends the list instead of looping.
    @State private var usedCursors = Set<String>()
    @State private var cursorEnded = false
    @State private var viewFilters = SocialFinderRules.ViewFilters()
    @State private var byCompany = false
    @State private var pickedCompanies = Set<String>()
    @State private var selectionNote: String?
    @State private var firstTarget = 25
    @State private var firstRunning = false
    @State private var firstStop = false
    @State private var firstProgress = 0
    @State private var firstReport: String?
    @State private var accountOrigin: SocialFinderAccountOrigin = .any
    @State private var accountCheck: SocialFinderAccountCheck = .unconfirmed(nil)
    @State private var accountRefresh = 0
    /// A prepared search keeps the account it was prepared with instead of the remembered one.
    @State private var accountSettled = false
    /// The preferences entry read for this view; nothing is written for another member, workspace or server.
    @State private var prefsKey: String?
    @State private var rowDetails = SocialFinderRules.defaultRowDetails
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var aiRetry: SocialRetry {
        .shared("search-ai", noun: "AI suggestion", place: "the AI usage in Billing", owner: env.session.workspaceOwner)
    }

    /// `maxPrompt` in internal/app/social/search.go, in runes.
    static let promptMax = 2000

    init(catalog: [WorkspaceDocument], product: WorkspaceDocument, saved: WorkspaceDocument = [:]) {
        self.catalog = catalog
        _saved = State(initialValue: saved)
        _name = State(initialValue: saved.text("name"))
        _draft = State(initialValue: saved.isEmpty ? ["source": .string(product.text("source"))] : saved.object("query"))
    }

    /// An unsaved search from another's results that runs only on tap; `account` is the source search's choice, empty for any eligible account.
    init(catalog: [WorkspaceDocument], prepared: WorkspaceDocument, note: String, account: String = "") {
        self.catalog = catalog
        _saved = State(initialValue: [:])
        _name = State(initialValue: "")
        _draft = State(initialValue: prepared)
        _preparedNote = State(initialValue: note)
        _account = State(initialValue: account)
        _accountOrigin = State(initialValue: account.isEmpty ? .any : .chosen)
        _accountSettled = State(initialValue: true)
    }

    private var keywordCheck: (ok: Bool, message: String?) {
        SocialFinderRules.checkKeywords(draft.text("keywords"), salesNavigator: draft.text("source").hasPrefix("sales_navigator") || product.text("product") == "sales_navigator")
    }

    /// Why Search can't run now, or nil when it can.
    private var searchBlock: String? {
        if draft.text("source").isEmpty || product.isEmpty { return "This search product isn't available to this workspace." }
        if SocialFinderRules.isEmptyQuery(draft) { return "Add keywords or a filter to search." }
        if !keywordCheck.ok { return keywordCheck.message }
        if let why = accountCheck.block { return why }
        return nil
    }

    private var product: WorkspaceDocument {
        catalog.first { $0.text("source") == draft.text("source") } ?? [:]
    }

    private var request: WorkspaceDocument {
        var fields: WorkspaceDocument = ["query": .object(draft)]
        if !account.isEmpty { fields["account_id"] = .string(account) }
        return fields
    }

    var body: some View {
        Form {
            if let preparedNote {
                Section {
                    Label(preparedNote, systemImage: "info.circle").font(.footnote)
                }
            }
            Section {
                SocialFinderAccountControl(source: draft.text("source"), product: product, selection: $account, origin: $accountOrigin,
                                           check: $accountCheck, refresh: accountRefresh) { id in
                    guard let key = prefsKey, key == SocialFinderPrefsStore.scope(env) else { return }
                    SocialFinderPrefsStore.update(key) { $0.accountID = id }
                }
                TextField("Keywords", text: $draft.string("keywords"), axis: .vertical)
                // Boolean syntax only where this product runs it; elsewhere the words are matched as typed.
                if product.flag("boolean_keywords") {
                    Text(product.text("keywords_hint", "Supports AND, OR, NOT, quotes and parentheses."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let message = keywordCheck.message {
                    Text(message).font(.footnote).foregroundStyle(keywordCheck.ok ? Color.secondary : WTheme.negative)
                }
                if !product.text("licence").isEmpty {
                    LabeledContent("Needs", value: SocialFinderRules.licenceName(product.text("licence")))
                }
                if !draft.text("url").isEmpty {
                    Text("The original search URL includes its filters. Use editable filters to make changes.").font(.footnote)
                    Button("Use editable filters") { draft["url"] = nil }
                }
                DisclosureGroup("Use a search URL") {
                    TextField("LinkedIn search URL", text: $link, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled()
                    WorkspaceButton("Read search URL") {
                        let before = draft
                        let value = try await env.api.change(.post, "social/search/parse-url", ["url": .string(link.trimmedField)])
                        // Edits made while it was read win over its answer.
                        guard draft == before else { return }
                        draft = value.record.object("query")
                        hints = value.record.only(["skipped"])
                    }.disabled(link.trimmedField.isEmpty)
                }
                if env.session.canAct(.useAI) {
                    DisclosureGroup("Describe your audience") {
                        TextField("Who are you looking for?", text: $prompt, axis: .vertical)
                        let length = prompt.trimmedField.socialLength
                        if length > Self.promptMax {
                            Text("\(length) / \(Self.promptMax) characters").font(.caption.monospacedDigit()).foregroundStyle(WTheme.negative)
                        }
                        aiButton
                    }
                }
                if let suggestion { aiSuggestion(suggestion) }
                if let skipped = hints?.strings("skipped"), !skipped.isEmpty {
                    Text("Not shown as editable filters: \(skipped.map(\.workspaceLabel).joined(separator: ", ")). Searching the URL as it is keeps them.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if draft.text("url").isEmpty {
                Section("Filters") {
                    ForEach(Array(product.rows("groups").enumerated()), id: \.offset) { _, group in
                        DisclosureGroup(group.text("label")) {
                            WorkspaceRows(group.rows("filters"), empty: "No available filters.") { field in
                                SocialFilter(field: field, source: draft.text("source"), account: account.isEmpty ? nil : account,
                                             values: $draft.object("filters").rows(field.text("key")))
                            }
                        }
                    }
                    Button("Clear filters") { draft["filters"] = nil }
                }
            }
            Section {
                DisclosureGroup("Save for later") {
                    TextField("Search name", text: $name)
                    WorkspaceButton(saved.isEmpty ? "Save search" : "Update saved search") {
                        let path = "social/saved-searches" + (saved.isEmpty ? "" : "/\(saved.recordID)")
                        saved = try await env.api.change(saved.isEmpty ? .post : .patch, path, ["query": .object(draft), "name": .string(name)]).record
                        savedNotice = true
                    }.disabled(name.trimmedField.isEmpty || !env.session.canAct(.viewContacts) || SocialFinderRules.isEmptyQuery(draft))
                    if savedNotice { Label("Saved", systemImage: "checkmark") }
                }
                WorkspaceButton("Search LinkedIn", symbol: "magnifyingglass") { _ = try await search() }
                    .disabled(searchBlock != nil || running || firstRunning)
                if let searchBlock, !SocialFinderRules.isEmptyQuery(draft) || preparedNote != nil {
                    Text(searchBlock).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text(product.text("licence").isEmpty
                     ? "Each search or additional page counts toward your provider’s allowance."
                     : "Runs on an account with \(SocialFinderRules.licenceName(product.text("licence"))). Each search or additional page counts toward that account’s allowance.")
            }
            if submitted == request { results }
        }
        .navigationTitle(product.text("label", "LinkedIn"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: request) {
            selected = []; pickedCompanies = []; submitted = nil; savedNotice = false; generation += 1
            firstStop = true; firstReport = nil; selectionNote = nil
        }
        .onChange(of: eligibleKeys) { selected.formIntersection(eligibleKeys) }
        .onChange(of: env.session.shellIdentity) { selected = []; pickedCompanies = []; firstStop = true }
        .onChange(of: name) { savedNotice = false }
        .task(id: SocialFinderPrefsStore.scope(env)) { applyPrefs() }
        .onChange(of: byCompany) { savePrefs() }
        .onChange(of: viewFilters) { savePrefs() }
        .onChange(of: rowDetails) { savePrefs() }
    }

    // MARK: Preferences

    /// Reads this member's remembered view for the open workspace and server; a new workspace replaces what the last one set.
    private func applyPrefs() {
        guard let key = SocialFinderPrefsStore.scope(env), key != prefsKey else { return }
        let first = prefsKey == nil
        let prefs = SocialFinderPrefsStore.read(key)
        prefsKey = key
        byCompany = prefs.byCompany
        viewFilters = prefs.viewFilters
        rowDetails = SocialFinderRules.rowDetails(prefs.rowDetails)
        if !env.session.can(.manageEmails) {
            account = ""
            accountOrigin = .any
        } else if !(first && accountSettled) {
            // Checked against the live account list before it is used; one that can't run this source gives way, saying so.
            account = prefs.accountID
            accountOrigin = prefs.accountID.isEmpty ? .any : .restored
        }
    }

    private func savePrefs() {
        guard let key = prefsKey, key == SocialFinderPrefsStore.scope(env) else { return }
        let details = rowDetails == SocialFinderRules.defaultRowDetails ? nil : rowDetails.map(\.rawValue)
        SocialFinderPrefsStore.update(key) { prefs in
            prefs.byCompany = byCompany
            prefs.viewFilters = viewFilters
            prefs.rowDetails = details
        }
    }

    /// Forgets what this device remembers for the workspace; the account chosen for this search stays until changed.
    private func resetPrefs() {
        if let key = prefsKey, key == SocialFinderPrefsStore.scope(env) { SocialFinderPrefsStore.clear(key) }
        byCompany = false
        viewFilters = .init()
        rowDetails = SocialFinderRules.defaultRowDetails
    }

    private var remembersAnything: Bool {
        byCompany || viewFilters.active || rowDetails != SocialFinderRules.defaultRowDetails
            || (prefsKey.map { !SocialFinderPrefsStore.read($0).accountID.isEmpty } ?? false)
    }

    private var companies: Bool {
        product.text("category") == "companies" || draft.text("source") == "sales_navigator_accounts"
    }

    /// Loaded rows Warmbly's view filters keep; company results are never hidden.
    private var visible: [WorkspaceDocument] {
        companies ? hits : SocialFinderRules.apply(hits, viewFilters)
    }

    /// Keys that may stay selected: shown, importable people of the listed search.
    private var eligibleKeys: Set<String> {
        companies ? [] : Set(visible.filter(SocialFinderRules.importable).map { $0.text("key") })
    }

    private var canSelect: Bool {
        !companies && env.session.canAct(.manageContacts) && submitted == request && !firstRunning
    }

    /// The Sales Navigator leads product that "Find people" searches with, when this workspace has it.
    private var leadsProduct: WorkspaceDocument? {
        catalog.first { $0.text("source") == "sales_navigator_leads" }
    }

    /// The account choice the listed results were searched with; a search prepared from them starts with the same choice.
    private var listedAccount: String { (binding?.request ?? submitted ?? request).text("account_id") }

    private var nextCursor: String { cursorEnded ? "" : page.text("next_cursor") }

    private var minPageCost: Int { SocialFinderRules.minPageCost(draft.text("source")) }

    /// Searches left today on the answering account, or nil when the page didn't say.
    private var remaining: Int? { page.object("usage")["remaining"] == nil ? nil : page.object("usage").int("remaining") }

    private var outOfAllowance: Bool { (remaining ?? Int.max) < minPageCost }

    @ViewBuilder private var results: some View {
        let shown = visible
        let people = shown.filter(SocialFinderRules.importable)
        Section {
            SocialPageSummary(page: page, loaded: hits.count, companies: companies)
            if companies {
                companyActions
            } else {
                let active = SocialFinderRules.viewFilterLabels(viewFilters)
                if !active.isEmpty {
                    Text("Showing with: " + active.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                }
                if hits.count != shown.count {
                    LabeledContent("Hidden by view filters", value: (hits.count - shown.count).formatted())
                }
                let trimmed = SocialFinderRules.trimmedByCap(hits, viewFilters)
                if trimmed > 0 {
                    Text("“At most \(viewFilters.maxPerCompany) per company” hides \(trimmed.formatted()) loaded \(trimmed == 1 ? "person" : "people"). They can't be selected or imported while it's on.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                LabeledContent("Can be imported", value: "\(people.count.formatted()) of \(shown.count.formatted()) shown")
                if !selected.isEmpty { LabeledContent("Selected", value: "\(selected.count) of \(SocialFinderRules.maxSelection) at most") }
                if let selectionNote { Text(selectionNote).font(.footnote).foregroundStyle(.secondary) }
                if canSelect && !people.isEmpty { smartSelect(shown) }
                importEntry(people: people)
            }
        } header: { Text("Results") }
        if !companies && (!hits.isEmpty || remembersAnything) { viewOptions }
        if canSelect || firstRunning || firstReport != nil, !companies, !hits.isEmpty { firstNSection(shown) }
        if byCompany && !companies {
            if shown.isEmpty { Section { emptyRows } }
            ForEach(SocialFinderRules.groups(shown)) { group in
                Section {
                    ForEach(Self.keyed(group.hits)) { row($0.hit) }
                } header: {
                    groupHeader(group)
                }
            }
            Section { moreRows } footer: { moreFooter }
        } else {
            Section {
                if shown.isEmpty { emptyRows }
                ForEach(Self.keyed(shown)) { row($0.hit) }
                moreRows
            } footer: { moreFooter }
        }
    }

    @ViewBuilder private var emptyRows: some View {
        if hits.isEmpty {
            Text("No matches. Try fewer filters.").foregroundStyle(.secondary)
        } else {
            Text("Your view filters hide all \(hits.count.formatted()) loaded rows.").foregroundStyle(.secondary)
            Button("Show everyone") { viewFilters = .init() }.buttonStyle(.borderless).frame(minHeight: 44)
        }
    }

    @ViewBuilder private var moreRows: some View {
        if !nextCursor.isEmpty {
            WorkspaceButton("Load the next page", symbol: "arrow.down.circle") {
                guard try await search(nextCursor) != nil else {
                    throw WorkspaceIssue("The search, account or access changed, so that page wasn’t added. Search again to continue.")
                }
            }
                .disabled(running || firstRunning || outOfAllowance || submitted != request)
        }
    }

    @ViewBuilder private var moreFooter: some View {
        if cursorEnded {
            Text("LinkedIn returned a page it had already sent, so the list ends here. Search again to start over.")
        } else if !nextCursor.isEmpty {
            Text(outOfAllowance
                 ? "The account's search allowance for today is used up, so no more pages load."
                 : "Each further page counts toward the account's search allowance (at least \(minPageCost) a page).")
        }
    }

    /// One result: a selection control beside a link to the detail, both large enough to tap and labelled for VoiceOver.
    @ViewBuilder private func row(_ hit: WorkspaceDocument) -> some View {
        let key = hit.text("key")
        HStack(spacing: 4) {
            if companies {
                companyPickButton(hit)
            } else if canSelect && SocialFinderRules.importable(hit) {
                let on = selected.contains(key)
                Button {
                    toggle(key)
                } label: {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                        .foregroundStyle(on ? WTheme.accentDeep : Color.secondary).frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(on ? "Deselect \(Self.title(hit))" : "Select \(Self.title(hit))")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            NavigationLink {
                SocialHitDetail(hit: hit, account: page.object("account").recordID, searchAccount: listedAccount, catalog: catalog, selected: Binding(
                    get: { selected.contains(key) },
                    set: { on in if on != selected.contains(key) { toggle(key) } }
                ), canSelect: canSelect && SocialFinderRules.importable(hit))
            } label: {
                // The leading control already shows and announces the choice when there is one.
                SocialHitRow(hit: hit, selected: !companies && !canSelect && selected.contains(key),
                             details: horizontalSizeClass == .regular ? rowDetails : nil)
            }
        }
    }

    private static func title(_ hit: WorkspaceDocument) -> String {
        let person = hit.object("person")
        return person.isEmpty ? SocialFinderRules.companyName(hit) : person.text("full_name", person.displayTitle)
    }

    private func toggle(_ key: String) {
        guard canSelect, eligibleKeys.contains(key) else { return }
        if selected.contains(key) {
            selected.remove(key)
        } else if selected.count < SocialFinderRules.maxSelection {
            selected.insert(key)
            selectionNote = nil
        } else {
            selectionNote = "At most \(SocialFinderRules.maxSelection) people can be imported at once."
        }
    }

    /// Replaces the selection with `keys`, held to the import limit, and says what it did.
    private func replaceSelection(_ keys: [String], _ what: String) {
        let kept = Array(keys.filter(eligibleKeys.contains).prefix(SocialFinderRules.maxSelection))
        selected = Set(kept)
        selectionNote = kept.count < keys.count
            ? "Selected the first \(kept.count) of \(keys.count) \(what): at most \(SocialFinderRules.maxSelection) import at once."
            : "Selected \(kept.count) \(what)."
    }

    @ViewBuilder private func smartSelect(_ shown: [WorkspaceDocument]) -> some View {
        let loaded = SocialFinderRules.firstKeys(shown, Int.max)
        let fresh = SocialFinderRules.notContacted(shown)
        Menu {
            Button("All loaded people (\(loaded.count))") { replaceSelection(loaded, "loaded people") }
            Button("Not contacted yet (\(fresh.count))") { replaceSelection(fresh, "people nobody has contacted") }
                .disabled(fresh.isEmpty)
            ForEach([1, 2, 3, 5], id: \.self) { n in
                Button("Best \(n) at each company by reach") {
                    replaceSelection(SocialFinderRules.bestPerCompany(shown, n), "people, the best \(n) at each company")
                }
            }
            if !selected.isEmpty {
                Button("Clear selection", role: .destructive) { selected = []; selectionNote = nil }
            }
        } label: {
            Label("Select", systemImage: "checklist")
        }
        .frame(minHeight: 44)
    }

    /// Import of the selection by exact keys, or of the first people of the search when nothing narrows it.
    @ViewBuilder private func importEntry(people: [WorkspaceDocument]) -> some View {
        if env.session.can(.manageContacts) && !people.isEmpty {
            let names = hits.filter { selected.contains($0.text("key")) }.map(Self.title)
            if !selected.isEmpty {
                NavigationLink("Import \(selected.count) selected") {
                    SocialImport(request: importRequest, keys: selected.sorted(), names: names, loaded: people.count, bound: binding)
                }
                .frame(minHeight: 44)
                .disabled(!canSelect)
            } else if viewFilters.active {
                Text("With view filters on, select the people to import so the hidden rows are never included.").font(.footnote).foregroundStyle(.secondary)
            } else {
                NavigationLink("Import people from this search") {
                    SocialImport(request: importRequest, keys: [], names: [], loaded: people.count, bound: binding)
                }
                .frame(minHeight: 44)
                .disabled(!env.session.canAct(.manageContacts) || submitted != request || firstRunning)
            }
            if !env.session.canAct(.manageContacts) {
                Text(env.session.workspaceWritable ? "Your role can't add contacts in this workspace." : "This workspace is paused, so nothing can be imported.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var viewOptions: some View {
        Section {
            Picker("List", selection: $byCompany) {
                Text("People").tag(false)
                Text("By company").tag(true)
            }
            .pickerStyle(.segmented)
            Toggle("Hide contacts already in Warmbly", isOn: $viewFilters.hideContacts)
            Toggle("Hide contacted", isOn: $viewFilters.hideContacted)
            Toggle("Hide people in a campaign", isOn: $viewFilters.hideInCampaign)
            Toggle("Only companies with no contacts", isOn: $viewFilters.newCompanies)
            Stepper(value: $viewFilters.maxPerCompany, in: 0...100) {
                LabeledContent("At most per company", value: viewFilters.maxPerCompany == 0 ? "No limit" : "\(viewFilters.maxPerCompany)")
            }
            if viewFilters.active {
                Button("Show everyone") { viewFilters = .init() }.buttonStyle(.borderless).frame(minHeight: 44)
            }
            if horizontalSizeClass == .regular { rowDetailsMenu }
            if remembersAnything {
                Button("Reset remembered choices", systemImage: "arrow.counterclockwise") { resetPrefs() }
                    .buttonStyle(.borderless).frame(minHeight: 44)
            }
        } header: {
            Text("Show")
        } footer: {
            Text("These use what Warmbly knows. They hide loaded rows and drop them from the selection; LinkedIn's count is unchanged. This device remembers them, and the account you last chose, for you in this workspace; search terms and results are never kept.")
        }
    }

    /// Which details wide rows show, as the web's column picker; every detail stays in the person's page either way.
    private var rowDetailsMenu: some View {
        Menu {
            ForEach(SocialFinderRules.RowDetail.allCases) { detail in
                let on = rowDetails.contains(detail)
                Button {
                    rowDetails = on ? rowDetails.filter { $0 != detail } : SocialFinderRules.RowDetail.allCases.filter { rowDetails.contains($0) || $0 == detail }
                } label: {
                    if on { Label(detail.label, systemImage: "checkmark") } else { Text(detail.label) }
                }
                .disabled(on && rowDetails.count == 1)
            }
            Button("Default details") { rowDetails = SocialFinderRules.defaultRowDetails }
        } label: {
            LabeledContent("Row details", value: rowDetails.map(\.label).joined(separator: ", "))
        }
        .frame(minHeight: 44)
        .accessibilityHint("Chooses what each result row shows on this wide screen.")
    }

    @ViewBuilder private func groupHeader(_ group: SocialFinderRules.CompanyGroup) -> some View {
        let keys = group.hits.filter(SocialFinderRules.importable).map { $0.text("key") }
        let chosen = keys.filter(selected.contains).count
        VStack(alignment: .leading, spacing: 2) {
            Text("\(group.name) · \(group.hits.count)")
            if !group.none { Text(SocialFinderRules.coverage(group.contacts)).font(.caption).textCase(nil) }
            if canSelect && !keys.isEmpty {
                Menu(chosen > 0 ? "\(chosen) of \(keys.count) selected" : "Select here") {
                    Button(chosen == keys.count ? "Deselect everyone here" : "Select everyone here") {
                        if chosen == keys.count { selected.subtract(keys) } else { replaceGroup(keys, with: keys) }
                    }
                    if !group.none {
                        ForEach([1, 2, 3], id: \.self) { n in
                            Button("Best \(n) here by reach") { replaceGroup(keys, with: SocialFinderRules.bestPerCompany(group.hits, n)) }
                        }
                    }
                }
                .font(.caption).textCase(nil).frame(minHeight: 44)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func replaceGroup(_ keys: [String], with chosen: [String]) {
        var next = selected.subtracting(keys)
        let wanted = chosen.filter(eligibleKeys.contains)
        for key in wanted where next.count < SocialFinderRules.maxSelection { next.insert(key) }
        selectionNote = wanted.allSatisfy(next.contains) ? nil : "At most \(SocialFinderRules.maxSelection) people can be imported at once."
        selected = next
    }

    // MARK: Companies

    @ViewBuilder private func companyPickButton(_ hit: WorkspaceDocument) -> some View {
        let key = hit.text("key")
        let id = SocialFinderRules.companyID(hit)
        if !id.isEmpty && !key.isEmpty && leadsProduct != nil && submitted == request {
            let on = pickedCompanies.contains(key)
            Button {
                if on { pickedCompanies.remove(key) } else { pickedCompanies.insert(key) }
            } label: {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(on ? WTheme.accentDeep : Color.secondary).frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(on ? "Deselect \(Self.title(hit))" : "Select \(Self.title(hit)) to find its people")
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }

    @ViewBuilder private var companyActions: some View {
        let rows = hits.filter { pickedCompanies.contains($0.text("key")) }
        let missing = hits.filter { SocialFinderRules.companyID($0).isEmpty && !$0.object("company").isEmpty }.count
        if leadsProduct == nil {
            Text("Finding people at these companies needs Sales Navigator leads search, which no account here offers.").font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("Select companies to find people who work there. Companies aren't added to Contacts.").font(.footnote).foregroundStyle(.secondary)
            if missing > 0 {
                Text("\(missing) loaded \(missing == 1 ? "company has" : "companies have") no LinkedIn company ID, so \(missing == 1 ? "it" : "they") can't be searched by company.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !rows.isEmpty {
                NavigationLink("Find people at \(rows.count) \(rows.count == 1 ? "company" : "companies")") {
                    SocialCompanyReview(catalog: catalog, companies: rows, account: listedAccount)
                }
                .frame(minHeight: 44)
                Button("Clear selection", role: .destructive) { pickedCompanies = [] }.buttonStyle(.borderless).frame(minHeight: 44)
            }
        }
    }

    // MARK: Select the first N

    /// The most people "Select the first" can promise: the import limit, LinkedIn's cap, the count and today's allowance.
    private var firstMax: Int {
        let reach = SocialFinderRules.reachable(loaded: hits.count, cap: page.int("cap", product.int("cap")),
                                                total: page["total"] == nil ? nil : page.int("total"), remaining: remaining ?? Int.max / 2,
                                                hasNext: !nextCursor.isEmpty, source: draft.text("source"))
        return min(SocialFinderRules.maxSelection, reach)
    }

    @ViewBuilder private func firstNSection(_ shown: [WorkspaceDocument]) -> some View {
        let upper = firstMax
        let have = shown.filter(SocialFinderRules.importable).count
        let target = min(max(firstTarget, 1), max(upper, 1))
        let size = SocialFinderRules.pageSize(draft.text("source"), product: product)
        let wanted = max(target - have, 0)
        let budgetPages = remaining.map { $0 / max(minPageCost, 1) } ?? Int.max
        let pages = nextCursor.isEmpty ? 0 : min((wanted + size - 1) / size, budgetPages)
        Section {
            if firstRunning {
                ProgressView(value: Double(min(firstProgress, target)), total: Double(max(target, 1))) {
                    Text("Loading pages: \(firstProgress) of \(target) people found")
                }
                Button("Stop", systemImage: "stop.circle", role: .destructive) { firstStop = true }
                    .buttonStyle(.borderless).frame(minHeight: 44)
            } else if upper >= 1 && canSelect {
                Stepper(value: $firstTarget, in: 1...max(upper, 1), step: firstTarget < 25 ? 1 : 25) {
                    LabeledContent("First", value: "\(target) people")
                }
                TextField("Number of people", value: $firstTarget, format: .number)
                    .keyboardType(.numberPad)
                    .accessibilityLabel("Number of people to select, 1 to \(upper)")
                WorkspaceButton(pages == 0 ? "Select the first \(target)" : "Load and select the first \(target)", symbol: "checklist",
                                confirmation: pages == 0 ? nil : firstConfirmation(target: target, pages: pages)) {
                    await selectFirst(target, pages: pages)
                }
                .disabled(target < 1 || running)
            }
            if let firstReport { Text(firstReport).font(.footnote) }
        } header: {
            Text("Select the first people")
        } footer: {
            Text("Up to \(upper) here: the import limit, LinkedIn's cap, the result count and what today's allowance can still load. Replaces the selection; nothing is imported.")
        }
    }

    private func firstConfirmation(target: Int, pages: Int) -> String {
        var parts = ["Load up to \(pages) more \(pages == 1 ? "page" : "pages") to select the first \(target) people?",
                     "Each page counts toward \(page.object("account").text("display_name", "the account"))’s search allowance, at least \(minPageCost) per page."]
        if let remaining { parts.append("\(remaining) left today.") }
        if viewFilters.active { parts.append("Rows your view filters hide don't count, so it may stop short.") }
        parts.append("It stops when you tap Stop, and nothing is imported.")
        return parts.joined(separator: " ")
    }

    /// Reads at most `pages` more pages, one at a time, while the same search, account and access hold, then selects exact keys.
    private func selectFirst(_ target: Int, pages allowed: Int) async {
        guard !firstRunning, let bound = binding, submitted == request, bound.request == request else { return }
        firstRunning = true
        firstStop = false
        firstReport = nil
        defer { firstRunning = false }
        var spent = 0
        var why: String?
        while true {
            let found = SocialFinderRules.firstKeys(visible, target).count
            firstProgress = found
            if found >= target { break }
            if firstStop { why = "you stopped it"; break }
            if nextCursor.isEmpty { why = cursorEnded ? "LinkedIn repeated a page" : (page.text("end_reason") == "cap" ? "LinkedIn shows no more results for one search" : "the search has no more results"); break }
            if spent >= allowed { why = "it loaded the \(allowed) \(allowed == 1 ? "page" : "pages") you approved"; break }
            if outOfAllowance { why = "the account's search allowance ran out"; break }
            guard await bound.holds(env), submitted == bound.request, request == bound.request else { why = "the search, account or access changed"; break }
            do {
                guard let added = try await search(nextCursor) else { why = "the search changed while a page loaded"; break }
                spent += 1
                if added == 0 { why = "LinkedIn returned no new people"; break }
            } catch {
                spent += 1
                why = Self.pageFailure(error)
                break
            }
        }
        guard await bound.holds(env), submitted == bound.request, request == bound.request else {
            firstReport = "Stopped: the search, account or access changed, so nothing was selected."
            return
        }
        let keys = SocialFinderRules.firstKeys(visible, target)
        selected = Set(keys)
        selectionNote = nil
        let loaded = spent == 0 ? "No pages were loaded." : "Loaded \(spent) more \(spent == 1 ? "page" : "pages")."
        firstReport = keys.count >= target
            ? "\(loaded) Selected the first \(keys.count) people."
            : "\(loaded) Selected \(keys.count) of \(target): \(why ?? "no more people were found")."
    }

    private static func pageFailure(_ error: Error) -> String {
        switch (error as? APIError)?.code ?? "" {
        case "search_limit_reached": "the account's search allowance ran out"
        case "stale_cursor": "the search expired on LinkedIn; search again to start over"
        case "search_busy": "LinkedIn search was busy; try again shortly"
        default: "the next page didn't load (\(error.localizedDescription))"
        }
    }

    /// The AI request as it would be sent now: the prompt, the product and the filters on screen.
    private var aiRequest: Data? {
        let text = prompt.trimmedField
        guard !text.isEmpty, text.socialLength <= Self.promptMax, !draft.text("source").isEmpty else { return nil }
        let fields: WorkspaceDocument = ["prompt": .string(text), "source": .string(draft.text("source")), "current_query": .object(draft)]
        return try? SendAttempt.encode(fields)
    }

    /// One suggestion per confirmation: an unchanged retry reuses bytes and key, a changed prompt needs its own confirmation.
    @ViewBuilder private var aiButton: some View {
        let path = "social/search/ai"
        let base = draft
        let metered = env.session.aiMetered
        // The tap the button stands for: this prompt and these filters, against the kept suggestion as it is now.
        let tap = aiRequest.flatMap { aiRetry.dispatch(path, body: $0) }
        let replays = tap?.replays == true, startsOver = tap?.startsOver == true
        if let banner = aiRetry.banner {
            Text(banner).font(.footnote).foregroundStyle(WTheme.negative)
        }
        let cost = WorkspaceAICost.confirm(metered, "it's charged to this workspace's AI balance at the provider's cost.")
        let message = replays
            ? "Ask the server for the earlier suggestion? It is the same request under its original key, so while the server still remembers it, it answers with that suggestion."
            : startsOver
            ? (metered == false ? "The last suggestion may already have run. " : "The last suggestion may already have been charged\(metered == nil ? " where this server charges for AI" : ""). ")
                + "This asks for a new one. " + cost
            : "Suggest filters with AI? " + cost + " Nothing is searched or changed until you choose."
        let retry = aiRetry, api = env.api
        WorkspaceButton(replays ? "Get the earlier suggestion" : startsOver ? "Ask for a new suggestion" : "Suggest filters", symbol: "sparkles",
                        destructive: startsOver, confirmation: message) {
            guard let tap else { return }
            // A suggestion answers with its query; an empty or unreadable success proves nothing.
            let value = try await retry.post(api, tap, summary: "Your AI suggestion", accept: { $0.record["query"] != nil })
            suggestion = value.record
            suggestionBase = base
        }
        .disabled(tap == nil || aiRetry.running)
    }

    @ViewBuilder private func aiSuggestion(_ answer: WorkspaceDocument) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("AI suggestion", systemImage: "sparkles").font(.subheadline.weight(.semibold))
            if !answer.text("summary").isEmpty { Text(answer.text("summary")) }
            ForEach(Array(answer.rows("changes").enumerated()), id: \.offset) { _, change in
                let values = change.rows("values").map { $0.firstText(["text", "id"]) }.filter { !$0.isEmpty }
                Text("\(change.text("label", change.text("filter").workspaceLabel)): \(change.text("action").workspaceLabel)"
                     + (values.isEmpty ? "" : " " + values.joined(separator: ", ")))
                    .font(.footnote)
            }
            ForEach(Array(answer.strings("assumptions").enumerated()), id: \.offset) { _, line in
                Text("Assumed: " + line).font(.footnote).foregroundStyle(.secondary)
            }
            let unresolved = answer.rows("unresolved").map { $0.firstText(["label", "text"]) } + answer.strings("unresolved")
            if !unresolved.isEmpty {
                Text("Couldn't match: " + unresolved.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(answer.strings("suggestions").enumerated()), id: \.offset) { _, line in
                Text("Tip: " + line).font(.footnote).foregroundStyle(.secondary)
            }
            if answer.int("cost_micros") > 0, env.session.aiMetered != false {
                Text("Charged \(SocialMoney.format(answer.int("cost_micros"))) to the AI balance.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        if !answer.object("query").isEmpty {
            if draft != suggestionBase {
                Text("Your filters changed after you asked. Using the suggestion replaces them.").font(.footnote).foregroundStyle(.secondary)
            }
            Button("Use these filters", systemImage: "checkmark") {
                draft = answer.object("query")
                suggestion = nil
            }
            .buttonStyle(.borderless).frame(minHeight: 44)
        }
        Button("Dismiss suggestion") { suggestion = nil }.buttonStyle(.borderless).frame(minHeight: 44)
    }


    /// Imports the listed search on the account that answered it, as the web does, so a later default-account change can't import other people.
    private var importRequest: WorkspaceDocument {
        var fields = binding?.request ?? submitted ?? request
        let answered = binding?.account ?? page.object("account").recordID
        if fields["account_id"] == nil, !answered.isEmpty { fields["account_id"] = .string(answered) }
        return fields
    }

    /// Rows with a stable identity: the result key, else its place, so a key repeated on screen never collides.
    private static func keyed(_ rows: [WorkspaceDocument]) -> [KeyedHit] {
        var seen = Set<String>()
        return rows.enumerated().map { index, hit in
            let key = hit.text("key")
            let id = key.isEmpty || seen.contains(key) ? "#\(index)" : key
            seen.insert(key)
            return KeyedHit(id: id, hit: hit)
        }
    }

    /// Loads a first or next page; returns the rows added, or nil when the request, search, account or access changed meanwhile.
    @discardableResult
    private func search(_ cursor: String? = nil) async throws -> Int? {
        guard !running else { return nil }
        var sent = request
        if let cursor {
            guard let shown = submitted, shown == request, nextCursor == cursor, !usedCursors.contains(cursor) else { return nil }
            sent = shown
        }
        let before: SocialSearchBinding
        if cursor == nil {
            before = await SocialSearchBinding.capture(env, request: sent)
        } else {
            guard let bound = binding, bound.request == sent, await bound.holds(env) else { return nil }
            before = bound
        }
        guard !running, sent == request else { return nil }
        running = true
        defer { running = false }
        generation += 1
        let mine = generation
        var body = sent
        if let cursor {
            body["cursor"] = .string(cursor)
            // Further pages run on the account that answered the first, even if the default changed meanwhile.
            if !before.account.isEmpty { body["account_id"] = .string(before.account) }
        }
        let response = try await env.api.change(.post, "social/search", body).record
        guard mine == generation, sent == request, await before.holds(env) else { return nil }
        let answered = response.object("account").recordID
        var bound = before
        if let cursor {
            guard submitted == sent, binding == before, nextCursor == cursor else { return nil }
            // A page from another account would name other people under these keys.
            guard before.account.isEmpty || answered.isEmpty || answered == before.account else {
                throw WorkspaceIssue("Another LinkedIn account answered this page, so it wasn't added. Search again to start over.")
            }
            usedCursors.insert(cursor)
        } else {
            hits = []
            selected = []
            pickedCompanies = []
            usedCursors = []
            cursorEnded = false
            selectionNote = nil
            firstReport = nil
            bound.account = answered.isEmpty ? sent.text("account_id") : answered
        }
        var existing = Set(hits.map { $0.text("key") })
        var added = 0
        for hit in response.rows("data") {
            let key = hit.text("key")
            if !key.isEmpty && existing.contains(key) { continue }
            existing.insert(key)
            hits.append(hit)
            added += 1
        }
        let next = response.text("next_cursor")
        cursorEnded = !next.isEmpty && (usedCursors.contains(next) || next == cursor)
        page = response
        submitted = sent
        binding = bound
        accountRefresh += 1
        return added
    }
}

/// A result with an identity unique on screen.
private struct KeyedHit: Identifiable {
    let id: String
    let hit: WorkspaceDocument
}

/// The member, sign-in, access, server, search and answering account that listed results belong to.
struct SocialSearchBinding: Equatable {
    let owner: WorkspaceOwner?
    let identity: Int
    let access: String
    let server: String
    let request: WorkspaceDocument
    /// The account that answered the first page; every later page and import is pinned to it.
    var account = ""

    @MainActor static func capture(_ env: AppEnvironment, request: WorkspaceDocument) async -> SocialSearchBinding {
        let owner = env.session.workspaceOwner
        let access = env.session.shellIdentity
        let server = AppConfig.serverOrigin
        return SocialSearchBinding(owner: owner, identity: await env.api.identity, access: access, server: server, request: request)
    }

    /// Whether the same member, sign-in, access and server are still in place.
    @MainActor func holds(_ env: AppEnvironment) async -> Bool {
        let identity = await env.api.identity
        return owner != nil && owner == env.session.workspaceOwner && identity == self.identity
            && access == env.session.shellIdentity && server == AppConfig.serverOrigin
    }
}

/// The companies chosen from an accounts search, reviewed before a new people search is prepared from them.
private struct SocialCompanyReview: View {
    let catalog: [WorkspaceDocument]
    let companies: [WorkspaceDocument]
    /// The account choice of the search the companies came from.
    var account = ""

    private var values: [WorkspaceDocument] {
        companies.compactMap { hit in
            let id = SocialFinderRules.companyID(hit)
            return id.isEmpty ? nil : SocialFinderRules.companyValue(id: id, name: SocialFinderRules.companyName(hit))
        }
    }

    var body: some View {
        let ready = values
        let leads = catalog.first { $0.text("source") == "sales_navigator_leads" }
        let over = ready.count > SocialFinderRules.maxFilterValues
        Form {
            Section {
                ForEach(Array(companies.enumerated()), id: \.offset) { _, hit in
                    let id = SocialFinderRules.companyID(hit)
                    WorkspaceRow(SocialFinderRules.companyName(hit), id.isEmpty ? "No LinkedIn company ID, so it's left out" : hit.object("company").text("industry"),
                                 symbol: id.isEmpty ? "exclamationmark.circle" : "building.2")
                }
            } header: {
                Text("\(ready.count) of \(companies.count) can be searched")
            }
            Section {
                if over {
                    Text("A company filter holds at most \(SocialFinderRules.maxFilterValues) companies. Deselect \(ready.count - SocialFinderRules.maxFilterValues) to continue.")
                        .foregroundStyle(WTheme.negative)
                }
                if let leads, !ready.isEmpty, !over {
                    NavigationLink("Prepare a people search") {
                        SocialQueryEditor(catalog: catalog, prepared: SocialFinderRules.peopleAt(ready), note: Self.note(ready.count, leads), account: account)
                    }
                    .frame(minHeight: 44)
                } else if leads == nil {
                    Text("Sales Navigator leads search isn't available to this workspace's accounts.").foregroundStyle(.secondary)
                }
            } footer: {
                Text("Opens a new, unsaved \(leads?.text("label", "Sales Navigator leads") ?? "Sales Navigator leads") search with these companies as the current-company filter. Nothing is searched until you tap Search, and your list and saved search stay as they are.")
            }
        }
        .navigationTitle("Find people")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func note(_ count: Int, _ leads: WorkspaceDocument) -> String {
        let licence = leads.text("licence").isEmpty ? "Sales Navigator" : leads.text("licence").workspaceLabel
        return "Prepared from \(count) \(count == 1 ? "company" : "companies"). Nothing has been searched yet. Searching needs an active account with \(licence) and counts toward its search allowance; the account is checked for this search before you tap Search."
    }
}

private struct SocialFilter: View {
    @Environment(AppEnvironment.self) private var env
    let field: WorkspaceDocument
    let source: String
    let account: String?
    @Binding var values: [WorkspaceDocument]
    @State private var text = ""
    @State private var upper = ""
    @State private var exclude = false
    @State private var matches: [WorkspaceDocument] = []

    var body: some View {
        let title = field.text("label")
        if !field.flag("supported", true) {
            WorkspaceRow(title, field.text("reason", "Unavailable"), symbol: "lock")
        } else if field.text("kind") == "toggle" {
            Toggle(title, isOn: Binding(get: { !values.isEmpty }, set: { values = $0 ? [["id": .string("true"), "text": .string(title)]] : [] }))
        } else {
            NavigationLink {
                Form {
                    if !field.text("hint").isEmpty { Text(field.text("hint")) }
                    Section("Selected") {
                        ForEach(Array(values.enumerated()), id: \.offset) { index, row in
                            Button(role: .destructive) {
                                if values.indices.contains(index) { values.remove(at: index) }
                            } label: {
                                Label((row.flag("exclude") ? "Exclude " : "") + row.text("text", row.recordID), systemImage: "minus.circle")
                            }
                        }
                        if values.count >= SocialFinderRules.maxFilterValues && !field.flag("single") {
                            Text("A filter holds at most \(SocialFinderRules.maxFilterValues) values. Remove one to add another.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        if field.flag("exclude") { Toggle("Exclude new values", isOn: $exclude) }
                        switch field.text("kind") {
                        case "range":
                            TextField("From", text: $text).keyboardType(.numbersAndPunctuation)
                            TextField("To", text: $upper).keyboardType(.numbersAndPunctuation)
                            Button("Apply range") {
                                let id = text + (field.int("min") < 0 ? ".." : "-") + upper
                                values = [["id": .string(id), "text": .string(id)]]
                            }.disabled(!validRange)
                        case "options":
                            options(field.rows("options"))
                        default:
                            TextField(field.text("placeholder", "Search"), text: $text)
                            if field.text("kind") == "typeahead" || field.flag("suggest") {
                                WorkspaceButton("Find suggestions") {
                                    var params = ["q": text, "source": source, "filter": field.text("key")]
                                    if let account { params["account_id"] = account }
                                    matches = try await WorkspaceQuery("social/search/typeahead", query: params).fetch(env.api).rows
                                }.disabled(text.trimmedField.isEmpty)
                                options(matches)
                            }
                            if field.flag("free_text") || field.text("kind") == "text" {
                                Button("Add value") { add(["text": .string(text.trimmedField)]); text = "" }.disabled(text.trimmedField.isEmpty)
                            }
                        }
                    }
                }
                .navigationTitle(title)
            } label: { LabeledContent(title, value: "\(values.count)") }
        }
    }

    private var validRange: Bool {
        let lowerBound = field.int("min")
        let upperBound = field.int("max", 30)
        let low = Int(text) ?? (text.isEmpty && lowerBound < 0 ? lowerBound : upperBound + 1)
        let high = Int(upper) ?? (upper.isEmpty && lowerBound < 0 ? upperBound : lowerBound - 1)
        return (!text.isEmpty || !upper.isEmpty) && low >= lowerBound && high <= upperBound && low <= high
    }

    private func options(_ rows: [WorkspaceDocument]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            let label = row.text("label", row.displayTitle)
            Button(label) { add(["id": .string(row.recordID), "text": .string(label)]) }
        }
    }

    private func add(_ value: WorkspaceDocument) {
        var item = value
        if exclude { item["exclude"] = .bool(true) }
        if field.flag("single") { values = [item]; return }
        let identity = item.firstText(["id", "text"]).lowercased()
        if let index = values.firstIndex(where: { $0.firstText(["id", "text"]).lowercased() == identity }) {
            values[index] = item
            return
        }
        guard values.count < SocialFinderRules.maxFilterValues else { return }
        values.append(item)
    }
}

/// `POST /social/search/import` (manage_contacts), frozen at confirmation and sent once; a retry gets the first answer instead of importing again.
private struct SocialImport: View {
    @Environment(AppEnvironment.self) private var env
    let request: WorkspaceDocument
    let keys: [String]
    /// The selected people's names, for the review.
    let names: [String]
    /// People on screen the server can import, for the wording.
    let loaded: Int
    /// The search the selection came from; the import is refused once its member, sign-in, access or server changed.
    let bound: SocialSearchBinding?
    @State private var data: WorkspaceDocument = ["max": .integer(25), "skip_existing": .bool(true)]
    @State private var result: WorkspaceDocument?
    private var retry: SocialRetry {
        .shared("search-import", noun: "import", place: "Contacts", owner: env.session.workspaceOwner)
    }

    private static let path = "social/search/import"

    /// The import as it would be sent now, or nil while it isn't one the server accepts.
    private var requestBody: Data? {
        guard keys.count <= 500, !keys.isEmpty || (1...500).contains(data.int("max")) else { return nil }
        var fields = request
        fields["skip_existing"] = .bool(data.flag("skip_existing"))
        fields["find_emails"] = .bool(data.flag("find_emails"))
        fields["segment_ids"] = .strings(data.strings("segment_ids"))
        fields["category_ids"] = .strings(data.strings("category_ids"))
        fields["campaign_ids"] = .strings(env.session.can(.manageCampaigns) ? data.strings("campaign_ids") : [])
        if keys.isEmpty { fields["max"] = .integer(data.int("max")) } else { fields["keys"] = .strings(keys) }
        return try? SendAttempt.encode(fields)
    }

    /// Says what the import can spend or start, from what is actually chosen.
    private var confirmation: String {
        var parts = [keys.isEmpty
            ? "Import up to \(data.int("max")) people from this search? LinkedIn is searched again to collect them, which counts toward the account's search allowance."
            : "Import the \(keys.count) people you selected? Anyone no longer held from the results is found by searching again, which counts toward the account's search allowance."]
        if data.flag("skip_existing") { parts.append("People already in Contacts are skipped.") }
        if data.flag("find_emails") { parts.append("Finding missing emails runs in the background and can use credits.") }
        if !data.strings("campaign_ids").isEmpty { parts.append("The selected campaigns can start sending to them.") }
        return parts.joined(separator: " ")
    }

    var body: some View {
        Form {
            if let result {
                Section("Imported") {
                    if !result.text("import_id").isEmpty {
                        Text("The import is running in the background while missing emails are found.")
                        NavigationLink("View progress") { SocialImportProgress(id: result.text("import_id")) }
                    } else {
                        LabeledContent("Added", value: result.int("created").formatted())
                        LabeledContent("Updated", value: result.int("updated").formatted())
                        LabeledContent("Skipped", value: result.int("skipped").formatted())
                        if result.int("no_email") > 0 {
                            LabeledContent("Left out without an email", value: result.int("no_email").formatted())
                        }
                    }
                }
            } else {
                Section {
                    if keys.isEmpty {
                        WorkspaceFields(data: $data, fields: [.init("max", "People to import (1 to 500)", .number)])
                        Text("\(loaded) importable people are loaded; more are collected from LinkedIn as needed.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        LabeledContent("People", value: "\(keys.count) selected")
                        if !names.isEmpty {
                            DisclosureGroup("Review who is selected") {
                                ForEach(Array(names.enumerated()), id: \.offset) { _, name in Text(name) }
                            }
                        }
                    }
                }
                Section("Options") {
                    WorkspaceFields(data: $data, fields: [
                        .init("skip_existing", "Skip existing contacts", .toggle), .init("find_emails", "Find missing emails", .toggle),
                        .init("segment_ids", "Segments", .many(.segments)), .init("category_ids", "Labels", .many(.labels))
                    ])
                    if env.session.can(.manageCampaigns) {
                        WorkspaceSelection(title: "Campaigns", source: .campaigns, multiple: true, selected: $data.strings("campaign_ids"))
                    }
                }
                Section { importButton }
            }
        }
        .navigationTitle("Import people")
    }

    @ViewBuilder private var importButton: some View {
        // The tap the button stands for: this import, against the kept one as it is now.
        let tap = requestBody.flatMap { retry.dispatch(Self.path, body: $0) }
        let replays = tap?.replays == true, startsOver = tap?.startsOver == true
        if let banner = retry.banner {
            Text(banner).font(.footnote).foregroundStyle(WTheme.negative)
        }
        let retry = retry, api = env.api, session = env.session, bound = bound, env = env
        WorkspaceButton(replays ? "Ask how the import ended" : startsOver ? "Start a new import" : "Import contacts",
                        symbol: "person.crop.circle.badge.plus", destructive: startsOver,
                        confirmation: replays
                            ? "Ask the server for the earlier import's result? It is the same request under its original key, so while the server still remembers it, it answers with that import."
                            : startsOver
                            ? "The last import may already have run. Check Contacts first. A new one searches LinkedIn again and counts toward the allowance. " + confirmation
                            : confirmation) {
            guard let tap else { return }
            guard session.canAct(.manageContacts) else { throw WorkspaceIssue("Your access changed, so nothing was imported.") }
            // A direct import answers with its counts and a background one with its id; an empty success proves nothing.
            result = try await retry.post(api, tap, summary: "The import",
                                          accept: { $0.record["import_id"] != nil || $0.record["created"] != nil }) {
                if !tap.replays, let bound, !(await bound.holds(env)) {
                    throw WorkspaceIssue("Your sign-in, workspace, access or server changed since this search, so nothing was imported. Search again first.")
                }
                guard session.canAct(.manageContacts) else { throw WorkspaceIssue("Your access changed, so nothing was imported.") }
            }.record
        }
        .disabled(tap == nil || retry.running)
    }
}

/// A background import (`find_emails`), read again every few seconds until it is done or failed.
private struct SocialImportProgress: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    @State private var job: WorkspaceDocument = [:]
    @State private var error: String?

    private var finished: Bool { ["done", "failed"].contains(job.text("status")) }

    var body: some View {
        Form {
            if job.isEmpty && error == nil {
                ProgressView()
            } else {
                Section {
                    LabeledContent("Status", value: job.text("status").workspaceLabel)
                    if job.int("total") > 0 {
                        ProgressView(value: Double(min(job.int("processed"), job.int("total"))), total: Double(job.int("total")))
                    }
                    WorkspaceFacts(record: job, keys: ["processed", "total", "created", "updated", "skipped", "no_email", "emails_found", "error"])
                }
            }
            if let error { Text(error).foregroundStyle(WTheme.negative) }
        }
        .navigationTitle("Import")
        .task(id: env.session.workspaceOwner) {
            job = [:]
            while !Task.isCancelled {
                do {
                    job = try await env.api.get("social/imports/\(id)")
                    error = nil
                } catch is CancellationError {
                    return
                } catch {
                    self.error = error.localizedDescription
                }
                if finished { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// A result and, on request, its full profile (`GET /social/profiles`); text only, no picture is fetched and only named fields show.
private struct SocialProfileView: View {
    @Environment(AppEnvironment.self) private var env
    /// The `person` of the search hit, already on screen.
    let hit: WorkspaceDocument
    let recipient: String
    /// The account that answered the search; empty lets the server pick an eligible one.
    let account: String
    @State private var profile: WorkspaceDocument?
    @State private var action = WorkspaceAction()

    var body: some View {
        let looked = profile?.object("person") ?? [:]
        let person = looked.isEmpty ? hit : looked
        Form {
            Section {
                WorkspaceRow(person.text("full_name", person.displayTitle), person.text("headline"))
                fact("Location", person.text("location"))
                fact("Connection", SocialFinderRules.degreeLabel(person.text("network_distance")))
                fact("LinkedIn ID", person.text("public_id"))
                if let link = Self.linkedInURL(person.text("profile_url")) {
                    Link(destination: link) { Label("Open on LinkedIn", systemImage: "arrow.up.forward.square") }
                }
                if person.flag("premium") { Label("LinkedIn Premium member", systemImage: "star") }
                if person.flag("open_profile") { Label("Open profile: accepts messages from anyone", systemImage: "envelope.open") }
                if person.flag("can_inmail") { Label("Can receive InMail", systemImage: "paperplane") }
            }
            if let profile {
                Section("Current role") {
                    fact("Title", profile.text("current_title"))
                    fact("Company", profile.text("current_company"))
                    fact("Industry", profile.text("industry"))
                    if profile.int("follower_count") > 0 { fact("Followers", profile.int("follower_count").formatted()) }
                }
                let relation = profile.object("relation")
                Section("Your relationship") {
                    fact("Connection", SocialFinderRules.degreeLabel(relation.text("network_distance")))
                    LabeledContent("Invitation pending", value: relation.flag("invitation_pending") ? "Yes" : "No")
                    LabeledContent("Following", value: relation.flag("is_following") ? "Yes" : "No")
                }
                if !profile.text("summary").isEmpty {
                    Section("About") { Text(profile.text("summary")).textSelection(.enabled) }
                }
                let roles = profile.rows("experience")
                if !roles.isEmpty {
                    Section("Experience") {
                        ForEach(Array(roles.enumerated()), id: \.offset) { _, role in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(role.text("title", "Role"))
                                Text(role.text("company")).font(.subheadline).foregroundStyle(.secondary)
                                let span = Self.span(role)
                                if !span.isEmpty { Text(span).font(.caption).foregroundStyle(.secondary) }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            } else {
                Section {
                    Button("Load full profile", systemImage: "person.text.rectangle") { load() }
                } footer: {
                    Text("Looks the profile up on LinkedIn through the account that ran this search. Profile pictures aren't loaded.")
                }
            }
        }
        .workspaceAction(action)
        .navigationTitle(person.text("full_name", "Profile"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: env.session.workspaceOwner) { profile = nil }
    }

    @ViewBuilder private func fact(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            LabeledContent(label) { Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }
        }
    }

    private func load() {
        guard profile == nil else { return }
        let query: [String: String?] = ["recipient": recipient, "account_id": account.isEmpty ? nil : account]
        action.run({
            let answer: WorkspaceDocument = try await env.api.get("social/profiles", query: query)
            profile = answer
        }, in: env.session.currentOrgID, announce: false)
    }

    /// Only an https LinkedIn address opens; anything else stays text.
    private static func linkedInURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host()?.lowercased(), host == "linkedin.com" || host.hasSuffix(".linkedin.com") else { return nil }
        return url
    }

    private static func span(_ role: WorkspaceDocument) -> String {
        let start = role.text("started_on")
        guard !start.isEmpty else { return "" }
        return start + " – " + role.text("ended_on", "Present")
    }
}

/// What a page of results says about itself: LinkedIn's count, the product's cap, why it ended and the allowance left.
private struct SocialPageSummary: View {
    let page: WorkspaceDocument
    let loaded: Int
    let companies: Bool

    var body: some View {
        let noun = companies ? "companies" : "people"
        let total = page.int("total", -1)
        let cap = page.int("cap")
        LabeledContent("Loaded", value: "\(loaded.formatted()) \(noun)")
        if total >= 0 { LabeledContent("LinkedIn reports", value: "\(total.formatted()) \(noun)") }
        switch page.text("end_reason") {
        case "cap" where cap > 0:
            Text("LinkedIn shows at most \(cap.formatted()) results for one search. Narrow the filters to reach the rest.").font(.footnote).foregroundStyle(.secondary)
        case "end":
            Text("That's every result for this search.").font(.footnote).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
        let account = page.object("account")
        if !account.text("display_name").isEmpty { LabeledContent("Searched with", value: account.text("display_name")) }
        let usage = page.object("usage")
        if usage["remaining"] != nil {
            LabeledContent("Searches left today", value: usage.int("limit") > 0 ? "\(usage.int("remaining")) of \(usage.int("limit"))" : usage.text("remaining"))
            if !usage.text("resets_at").isEmpty {
                LabeledContent("Allowance resets", value: SocialTime.short(usage.text("resets_at")))
            }
        }
    }
}

/// The signals LinkedIn reports for a person, in words (`signalsOf` on the web).
private enum SocialSignals {
    static let all: [(key: String, label: String, symbol: String)] = [
        ("recently_hired", "Changed jobs", "arrow.triangle.2.circlepath"), ("recently_promoted", "Promoted", "sparkles"),
        ("posted_recently", "Posted recently", "megaphone"), ("open_to_work", "Open to work", "circle.dotted"),
        ("viewed_your_profile", "Viewed your profile", "person.crop.circle.badge.checkmark"),
        ("follows_company", "Follows your company", "building.2"), ("past_colleague", "Past colleague", "person.2")
    ]
    static let outreach = ["invite_pending": "Invite pending", "connected": "Connected", "messaged": "Messaged", "replied": "Replied"]
    static let reach = ["high": "Easy to reach", "medium": "Reachable", "low": "Hard to reach"]

    static func of(_ hit: WorkspaceDocument) -> [(key: String, label: String, symbol: String)] {
        let insights = hit.object("insights")
        return all.filter { insights.flag($0.key) }
    }
}

private struct SocialHitRow: View {
    let hit: WorkspaceDocument
    let selected: Bool
    /// On a wide screen, the details the member chose to see; nil keeps the compact row.
    var details: [SocialFinderRules.RowDetail]?

    var body: some View {
        let person = hit.object("person")
        let company = hit.object("company")
        let insights = hit.object("insights")
        let marks = hit.object("warmbly")
        let title = person.isEmpty ? company.text("name", company.displayTitle) : person.text("full_name", person.displayTitle)
        let role = [insights.text("current_title"), insights.text("current_company")].filter { !$0.isEmpty }.joined(separator: " at ")
        let line = person.isEmpty ? [company.text("industry"), company.text("location")].filter { !$0.isEmpty }.joined(separator: " · ")
            : (role.isEmpty ? person.text("headline") : role)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : (person.isEmpty ? "building.2" : "person"))
                .foregroundStyle(WTheme.accentDeep).frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                if let details, !person.isEmpty {
                    let parts = details.compactMap { Self.detail($0, hit) }
                    if !marks.text("contact_id").isEmpty || !parts.isEmpty {
                        Text(((marks.text("contact_id").isEmpty ? [] : ["Contact"]) + parts).joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    }
                } else {
                    if !line.isEmpty { Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                    let tags = (marks.text("contact_id").isEmpty ? [] : ["Contact"])
                        + (SocialSignals.outreach[marks.text("outreach")].map { [$0] } ?? [])
                        + SocialSignals.of(hit).prefix(2).map(\.label)
                    if !tags.isEmpty { Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 0)
            if hit.object("reach")["score"] != nil && (details == nil || person.isEmpty) {
                Text("\(hit.object("reach").int("score"))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Reach \(hit.object("reach").int("score")) of 100")
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// One chosen detail in words, or nil when LinkedIn didn't give it.
    private static func detail(_ detail: SocialFinderRules.RowDetail, _ hit: WorkspaceDocument) -> String? {
        let insights = hit.object("insights")
        let value: String
        switch detail {
        case .title: value = insights.text("current_title", hit.object("person").text("headline"))
        case .company: value = insights.text("current_company")
        case .location: value = hit.object("person").text("location")
        case .tenure:
            let since = insights.text("position_started_on")
            value = since.isEmpty ? "" : "In role since " + since
        case .signals: value = SocialSignals.of(hit).map(\.label).joined(separator: ", ")
        case .reach: value = hit.object("reach")["score"] == nil ? "" : "Reach \(hit.object("reach").int("score")) of 100"
        case .outreach: value = SocialSignals.outreach[hit.object("warmbly").text("outreach")] ?? "Not contacted"
        case .industry: value = insights.text("industry", hit.object("company").text("industry"))
        }
        return value.isEmpty ? nil : value
    }
}

/// One result in full: role, company, reach signals and what Warmbly already holds. Text only; no picture or logo is fetched.
private struct SocialHitDetail: View {
    @Environment(AppEnvironment.self) private var env
    let hit: WorkspaceDocument
    let account: String
    /// The account choice the results were searched with, for a search prepared from this person.
    let searchAccount: String
    let catalog: [WorkspaceDocument]
    @Binding var selected: Bool
    let canSelect: Bool

    var body: some View {
        let person = hit.object("person")
        let company = hit.object("company")
        let insights = hit.object("insights")
        let reach = hit.object("reach")
        let marks = hit.object("warmbly")
        Form {
            if !person.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(person.text("full_name", person.displayTitle)).font(.headline)
                        if !person.text("headline").isEmpty { Text(person.text("headline")).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                    fact("Location", person.text("location"))
                    fact("Connection", SocialFinderRules.degreeLabel(person.text("network_distance")))
                    if person.flag("open_profile") { Label("Open profile: accepts messages from anyone", systemImage: "envelope.open") }
                    if person.flag("can_inmail") { Label("Can receive InMail", systemImage: "paperplane") }
                    if person.flag("premium") { Label("LinkedIn Premium member", systemImage: "star") }
                    if let link = SocialProfileURL.safe(person.text("profile_url"), channel: "linkedin") {
                        Link(destination: link) { Label("Open on LinkedIn", systemImage: "arrow.up.forward.square") }.frame(minHeight: 44)
                    }
                    let recipient = person.firstText(["provider_id", "public_id", "profile_url"])
                    if !recipient.isEmpty {
                        NavigationLink("Full profile") { SocialProfileView(hit: person, recipient: recipient, account: account) }
                    }
                }
                if canSelect {
                    Section {
                        Toggle("Selected for import", isOn: $selected)
                    } footer: {
                        Text("Selections stay with this search. Up to 500 people at once.")
                    }
                } else if let block = SocialFinderRules.importBlock(hit) {
                    Section { Text(block).font(.footnote).foregroundStyle(.secondary) }
                }
                if !insights.isEmpty {
                    Section("Current role") {
                        fact("Title", insights.text("current_title"))
                        fact("Company", insights.text("current_company"))
                        fact("In role since", insights.text("position_started_on"))
                        fact("At company since", insights.text("company_started_on"))
                        fact("Industry", insights.text("industry"))
                        if insights.int("shared_connections") > 0 { fact("Shared connections", insights.int("shared_connections").formatted()) }
                        if !insights.text("current_company").isEmpty {
                            Text(SocialFinderRules.coverage(SocialFinderRules.companyContacts(hit))).font(.footnote).foregroundStyle(.secondary)
                        }
                        findPeopleHere
                    }
                }
                let signals = SocialSignals.of(hit)
                if !signals.isEmpty {
                    Section("Signals") {
                        ForEach(signals, id: \.key) { Label($0.label, systemImage: $0.symbol) }
                    }
                }
            }
            if !company.isEmpty {
                Section(person.isEmpty ? "Company" : "Company details") {
                    fact("Name", company.text("name"))
                    fact("Industry", company.text("industry"))
                    fact("Headcount", company.text("headcount"))
                    fact("Location", company.text("location"))
                    fact("Website", company.text("website"))
                    if let link = SocialProfileURL.safe(company.text("linkedin_url"), channel: "linkedin") {
                        Link(destination: link) { Label("Open company on LinkedIn", systemImage: "arrow.up.forward.square") }.frame(minHeight: 44)
                    }
                    if person.isEmpty && SocialFinderRules.companyID(hit).isEmpty {
                        Text("LinkedIn gave no company ID, so this company can't be used to find people.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if reach["score"] != nil {
                Section {
                    LabeledContent("Reach", value: "\(reach.int("score")) of 100 · \(SocialSignals.reach[reach.text("level")] ?? reach.text("level").workspaceLabel)")
                    ForEach(Array(reach.rows("reasons").enumerated()), id: \.offset) { _, reason in
                        let weight = reason.int("weight")
                        LabeledContent(reason.text("label", reason.text("code").workspaceLabel), value: weight > 0 ? "+\(weight)" : "\(weight)")
                    }
                } header: { Text("Reach") } footer: { Text("How likely an invitation or message lands, from LinkedIn's signals.") }
            }
            if !marks.isEmpty {
                Section("In Warmbly") {
                    LabeledContent("Outreach", value: SocialSignals.outreach[marks.text("outreach")] ?? "Not contacted")
                    if !marks.text("contact_id").isEmpty && env.session.can(.viewContacts) {
                        NavigationLink("Open contact") { WorkspaceContact(id: marks.text("contact_id")) }
                    }
                    let campaigns = marks.rows("campaigns").map { $0.text("name", "Campaign") }
                    if !campaigns.isEmpty { fact("Campaigns", campaigns.joined(separator: ", ")) }
                    if marks.int("company_contacts") > 0 { fact("Contacts at this company", marks.int("company_contacts").formatted()) }
                }
            }
        }
        .navigationTitle(person.isEmpty ? company.text("name", "Company") : person.text("full_name", "Person"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// A new, unsaved Sales Navigator leads search at this person's company; it runs only when the member taps Search.
    @ViewBuilder private var findPeopleHere: some View {
        let name = hit.object("insights").text("current_company")
        if let prepared = SocialFinderRules.peopleHere(hit) {
            if let leads = catalog.first(where: { $0.text("source") == "sales_navigator_leads" }) {
                let byID = !hit.object("insights").text("current_company_id").trimmingCharacters(in: .whitespaces).isEmpty
                NavigationLink {
                    SocialQueryEditor(catalog: catalog, prepared: prepared, note: SocialCompanyReview.note(1, leads)
                                      + (byID ? "" : " LinkedIn gave no company ID, so this searches the company name as quoted keywords."),
                                      account: searchAccount)
                } label: {
                    Label("Find people at \(name)", systemImage: "person.2.badge.plus")
                }
                .frame(minHeight: 44)
            } else {
                Text("Finding people at \(name) needs Sales Navigator leads search, which no account here offers.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func fact(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            LabeledContent(label) { Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }
        }
    }
}
