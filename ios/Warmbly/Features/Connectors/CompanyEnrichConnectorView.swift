import SwiftUI
import UIKit

/// CompanyEnrich: one research request at a time, and filling a saved contact's empty fields.
struct CompanyEnrichConnectorView: View {
    @Environment(AppEnvironment.self) private var env
    let connection: WorkspaceDocument

    private var id: String { connection.recordID }

    var body: some View {
        WorkspaceScreen(connection.text("label", "CompanyEnrich"), .init("integrations/connections/\(id)", key: "events")) { page, _ in
            let conn = page.root.object("connection").isEmpty ? connection : page.root.object("connection")
            let ready = ["connected", "degraded"].contains(conn.text("status"))
            let operate = IntegrationAccess.canOperate(env.session)
            Section {
                if !operate {
                    Label("You need permission to use integrations before making requests.", systemImage: "lock")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !ready {
                    Label("Disconnect this connection, then connect CompanyEnrich again from Integrations with a current API key.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                NavigationLink {
                    CompanyEnrichResearchView(connectionID: id, enabled: ready && operate)
                } label: {
                    WorkspaceRow("Research", "Companies, people, lookalikes and workforce", symbol: "magnifyingglass")
                }
                if env.session.can(.manageContacts) && env.session.can(.viewContacts) {
                    NavigationLink {
                        CompanyEnrichContactView(connectionID: id, enabled: ready && operate)
                    } label: {
                        WorkspaceRow("Enrich a contact", "Fill empty fields on a saved contact", symbol: "person.crop.circle.badge.plus")
                    }
                } else {
                    Text("Enriching saved contacts also needs permission to view and manage contacts.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Company and people research using your own CompanyEnrich account. Requests use your CompanyEnrich credits.")
            }
        }
    }
}

// MARK: - Research

enum CompanyEnrichOperation: String, CaseIterable, Identifiable {
    case enrichCompany = "enrich_company"
    case searchCompanies = "search_companies"
    case similarCompanies = "similar_companies"
    case searchPeople = "search_people"
    case lookupPerson = "lookup_person"
    case workforce
    case enrichCompanyProperties = "enrich_company_properties"
    case enrichCompaniesBatch = "enrich_companies_batch"
    case getCompany = "get_company"
    case getPerson = "get_person"
    case countCompanies = "count_companies"
    case countSimilar = "count_similar"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .enrichCompany: "Enrich a company"
        case .searchCompanies: "Search companies"
        case .similarCompanies: "Find similar companies"
        case .searchPeople: "Search people"
        case .lookupPerson: "Look up a person"
        case .workforce: "View company workforce"
        case .enrichCompanyProperties: "Match company details"
        case .enrichCompaniesBatch: "Enrich several companies"
        case .getCompany: "Get company by ID"
        case .getPerson: "Get person by ID"
        case .countCompanies: "Count matching companies"
        case .countSimilar: "Count similar companies"
        }
    }

    var hint: String {
        switch self {
        case .enrichCompany: "Find a company profile by domain."
        case .searchCompanies: "Find companies using names, descriptions and filters."
        case .similarCompanies: "Find lookalikes from up to ten company domains."
        case .searchPeople: "Research people by name, role and company."
        case .lookupPerson: "Match a person using an email address."
        case .workforce: "Explore workforce data for one company. Use either the domain or the company ID."
        case .enrichCompanyProperties: "Match a company name or social profile."
        case .enrichCompaniesBatch: "Enrich between one and fifty company domains."
        case .getCompany: "Retrieve a previously discovered company."
        case .getPerson: "Retrieve a previously discovered person."
        case .countCompanies: "Count companies before fetching a page."
        case .countSimilar: "Count lookalikes for up to ten domains."
        }
    }

    var paged: Bool { [.searchCompanies, .similarCompanies, .searchPeople].contains(self) }
    var people: Bool { [.searchPeople, .lookupPerson, .getPerson].contains(self) }
    var similar: Bool { [.similarCompanies, .countSimilar].contains(self) }
    var textSearch: Bool { [.searchCompanies, .countCompanies, .searchPeople].contains(self) }
    var expands: Bool { ![.workforce, .countCompanies, .countSimilar].contains(self) }
    var waits: Bool { [.enrichCompany, .similarCompanies, .countSimilar].contains(self) }
    /// Operations whose body takes documented filters or matching properties beyond the typed fields.
    var takesFilters: Bool { paged || [.countCompanies, .countSimilar, .enrichCompanyProperties].contains(self) }
}

struct CompanyEnrichForm {
    var operation = CompanyEnrichOperation.enrichCompany
    var domain = ""
    var domains = ""
    var id = ""
    var email = ""
    var query = ""
    var semanticQuery = ""
    var positionQuery = ""
    var countries = ""
    var name = ""
    var linkedinURL = ""
    /// Additional documented provider fields as a JSON object; fields above take precedence.
    var filters = ""
    var page = 1
    var pageSize = 10
    var expand = false
    var waitForEnrichment = false

    /// Mirrors the web builder's checks so a request that would be refused never spends a credit.
    func build() throws -> WorkspaceDocument {
        let op = operation
        var body: WorkspaceDocument = op.takesFilters ? try Self.parseFilters(filters) : [:]
        var query: WorkspaceDocument = [:]
        if op.paged {
            guard (1...100).contains(pageSize), page >= 1, page * pageSize <= 10_000 else {
                throw WorkspaceIssue("Choose a page of 1 to 100 results within the first 10,000 results.")
            }
            body["page"] = .integer(page)
            body["pageSize"] = .integer(pageSize)
        }
        if op.expands && expand { query["expand"] = .strings([op.people ? "education" : "workforce"]) }
        if op.waits && waitForEnrichment { query["waitForEnrichment"] = .bool(true) }
        if op.textSearch {
            let q = self.query.trimmedField
            if q.count > 250 { throw WorkspaceIssue("Search text must be 250 characters or fewer.") }
            if !q.isEmpty { body["query"] = .string(q) }
            let c = ConnectorText.splitList(countries)
            if !c.isEmpty { body["countries"] = .strings(c) }
        }
        if op == .searchCompanies || op == .countCompanies {
            let s = semanticQuery.trimmedField
            if s.count > 500 { throw WorkspaceIssue("Company description must be 500 characters or fewer.") }
            if !s.isEmpty { body["semanticQuery"] = .string(s) }
        }
        if op == .searchPeople {
            let p = ConnectorText.splitList(positionQuery)
            if !p.isEmpty { body["positionQuery"] = .strings(p) }
        }
        if op.similar || op == .enrichCompaniesBatch {
            let typed = ConnectorText.splitList(domains)
            let limit = op == .enrichCompaniesBatch ? 50 : 10
            // Typed domains win; otherwise a `domains` list from the additional fields is used as given.
            let list: [WorkspaceValue] = !typed.isEmpty ? typed.map(WorkspaceValue.string) : (body["domains"]?.items ?? [])
            guard (1...limit).contains(list.count), list.allSatisfy({
                if case .string(let s) = $0 { return !s.trimmedField.isEmpty }
                return false
            }) else { throw WorkspaceIssue("Enter between one and \(limit) company domains.") }
            body["domains"] = .array(list)
        }
        if op == .enrichCompany || op == .workforce {
            let d = domain.trimmedField, i = id.trimmedField
            if !d.isEmpty { query["domain"] = .string(d) }
            if op == .workforce && !i.isEmpty { query["id"] = .string(i) }
            if op == .enrichCompany && d.isEmpty { throw WorkspaceIssue("Enter a company domain.") }
            if op == .workforce && d.isEmpty == i.isEmpty { throw WorkspaceIssue("Enter either a domain or a company ID, not both.") }
        }
        if op == .getCompany || op == .getPerson { query["id"] = .string(id.trimmedField) }
        let companyID = query.text("id")
        if (op == .getCompany || op == .workforce) && !companyID.isEmpty && UUID(uuidString: companyID) == nil {
            throw WorkspaceIssue("Enter a valid company UUID.")
        }
        if op == .getCompany && companyID.isEmpty { throw WorkspaceIssue("Enter a company ID.") }
        if op == .getPerson {
            let digits = companyID
            let valid = !digits.isEmpty && digits.first != "0" && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
                && (digits.count < 19 || (digits.count == 19 && digits <= "9223372036854775807"))
            if !valid { throw WorkspaceIssue("Enter a positive person ID in digits.") }
        }
        if op == .lookupPerson {
            let e = email.trimmedField
            let parts = e.split(separator: "@")
            guard parts.count == 2, parts[1].contains("."), !e.contains(" ") else { throw WorkspaceIssue("Enter an email address.") }
            body["email"] = .string(e)
        }
        if op == .enrichCompanyProperties {
            if !name.trimmedField.isEmpty { body["name"] = .string(name.trimmedField) }
            if !linkedinURL.trimmedField.isEmpty { body["linkedinUrl"] = .string(linkedinURL.trimmedField) }
            let identifiers = ["name", "linkedinUrl", "linkedinId", "twitterUrl", "facebookUrl", "instagramUrl", "youTubeUrl"]
            let matched = identifiers.contains { key in
                if case .string(let s) = body[key] ?? .null { return !s.trimmedField.isEmpty }
                return false
            }
            if !matched { throw WorkspaceIssue("Enter a company name or social profile.") }
        }
        var out: WorkspaceDocument = ["operation": .string(op.rawValue)]
        if (try? JSONEncoder().encode(body).count) ?? 0 > 256 * 1024 { throw WorkspaceIssue("The request is too large. Shorten the additional fields.") }
        if !body.isEmpty { out["body"] = .object(body) }
        if !query.isEmpty { out["query"] = .object(query) }
        return out
    }

    /// The additional fields as an object, refusing numbers a JSON reader elsewhere could round.
    static func parseFilters(_ raw: String) throws -> WorkspaceDocument {
        let text = raw.trimmedField
        guard !text.isEmpty else { return [:] }
        guard let value = try? JSONDecoder().decode(WorkspaceValue.self, from: Data(text.utf8)) else {
            throw WorkspaceIssue("Additional filters must be valid JSON.")
        }
        guard case .object(let object) = value else { throw WorkspaceIssue("Additional filters must be a JSON object.") }
        try checkNumbers(value)
        return object
    }

    private static let safeInteger = Decimal(9_007_199_254_740_991)

    private static func checkNumbers(_ value: WorkspaceValue) throws {
        switch value {
        case .number(let n):
            var whole = Decimal()
            var copy = n
            NSDecimalRound(&whole, &copy, 0, .plain)
            if n.isNaN || (whole == n && (n > safeInteger || n < -safeInteger)) {
                throw WorkspaceIssue("JSON numbers must be finite and precise. Put large IDs in quotes.")
            }
        case .array(let items): try items.forEach(checkNumbers)
        case .object(let record): try record.values.forEach(checkNumbers)
        default: break
        }
    }
}

struct CompanyEnrichResearchView: View {
    @Environment(AppEnvironment.self) private var env
    let connectionID: String
    let enabled: Bool
    @State private var form = CompanyEnrichForm()
    @State private var result: WorkspaceDocument?
    @State private var resultLabel = ""
    @State private var confirming = false
    /// The exact request the open confirmation covers, and the tap it stands for.
    @State private var pending: Pending?
    @State private var problem: String?
    @State private var showAdvanced = false
    /// The exact request the shown results answered.
    @State private var resultRequest: Data?
    @State private var action = WorkspaceAction()

    struct Pending {
        let request: WorkspaceDocument
        let bytes: Data
        let page: Int
        let operation: CompanyEnrichOperation
        let tap: KeptAttempt.Dispatch
    }

    private var path: String { "integrations/companyenrich/\(connectionID)/query" }
    private var charge: ConnectorCharge { ConnectorCharge.at(path) }
    private var allowed: Bool { enabled && env.session.canAct(.useIntegrations) }

    var body: some View {
        Form {
            if let notice = charge.notice(for: env.session.workspaceOwner) {
                Section { Label(notice, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning) }
            }
            Section {
                Picker("Research action", selection: Binding(get: { form.operation }, set: { op in
                    form = CompanyEnrichForm(operation: op)
                    result = nil
                    problem = nil
                })) {
                    ForEach(CompanyEnrichOperation.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text(form.operation.hint)
            }
            fields
            Section {
                ConnectorCostNote(text: "Running a request uses your CompanyEnrich credits. One request only; results stay here and nothing is imported or enrolled.")
                Button("Run one request", systemImage: "magnifyingglass") { prepare(form) }
                .disabled(!allowed || action.busy)
                if let problem { Text(problem).font(.footnote).foregroundStyle(WTheme.negative) }
            }
            if let result {
                if resultRequest != nil, resultRequest != (try? ConnectorCharge.encode(form.build())) {
                    Section { Text("The request changed since these results. Run it to get new results.").font(.footnote).foregroundStyle(.secondary) }
                }
                CompanyEnrichResults(title: resultLabel, result: result)
                if form.operation.paged, form.page < 10_000 / max(1, form.pageSize) {
                    Section {
                        Button("Request page \(form.page + 1)", systemImage: "arrow.right.circle") {
                            var next = form
                            next.page += 1
                            prepare(next)
                        }
                        .disabled(!allowed || action.busy)
                    } footer: {
                        Text("Every new page is another request and uses credits.")
                    }
                }
            }
        }
        .navigationTitle("Research")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog(pending.map(Self.question) ?? "", isPresented: $confirming, titleVisibility: .visible) {
            Button(pending?.tap.replays == true ? "Ask for that answer" : "Run request") { run() }
            Button("Cancel", role: .cancel) { pending = nil }
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { result = nil; resultRequest = nil; pending = nil }
        .onChange(of: env.session.user?.id) { result = nil; resultRequest = nil; pending = nil }
    }

    @ViewBuilder private var fields: some View {
        let op = form.operation
        Section("Request") {
            if op == .enrichCompany || op == .workforce {
                text("Company domain", $form.domain, "example.com", keyboard: .URL)
            }
            if op == .getCompany || op == .getPerson || op == .workforce {
                text(op == .getPerson ? "Person ID" : "Company ID", $form.id, op == .getPerson ? "Digits" : "Company UUID",
                     keyboard: op == .getPerson ? .numberPad : .asciiCapable)
            }
            if op.similar || op == .enrichCompaniesBatch {
                text("Company domains", $form.domains, "example.com, another.com", keyboard: .URL, multiline: true)
            }
            if op == .lookupPerson { text("Email address", $form.email, "person@example.com", keyboard: .emailAddress) }
            if op.textSearch {
                text(op == .searchPeople ? "Person name" : "Company name or domain", $form.query, "")
            }
            if op == .searchCompanies || op == .countCompanies {
                text("Company description", $form.semanticQuery, "Cloud security software companies", multiline: true)
            }
            if op == .searchPeople { text("Job titles", $form.positionQuery, "Founder, Head of Sales") }
            if op.textSearch { text("Country codes", $form.countries, "US, GB") }
            if op == .enrichCompanyProperties {
                text("Company name", $form.name, "Example company")
                text("LinkedIn company URL", $form.linkedinURL, "https://www.linkedin.com/company/...", keyboard: .URL)
            }
            if op.paged {
                // The provider serves only the first 10,000 results; neither field moves the other.
                PreciseIntegerField(title: "Page", state: .whole(form.page), range: 1...max(1, 10_000 / max(1, form.pageSize)),
                                    steps: [1, 10], note: "Pages past result 10,000 are not available.") {
                    if let n = $0 { form.page = n }
                }
                PreciseIntegerField(title: "Results per page", state: .whole(form.pageSize), range: 1...100, steps: [1, 10],
                                    check: { n in form.page * n > 10_000 ? "Page \(form.page.formatted()) at \(n) per page passes result 10,000. Lower the page first." : nil }) {
                    if let n = $0 { form.pageSize = n }
                }
            }
            if op.expands {
                Toggle("Include \(op.people ? "education" : "workforce") details", isOn: $form.expand)
                Text("Extra details may cost more credits.").font(.footnote).foregroundStyle(.secondary)
            }
            if op.waits { Toggle("Wait for enrichment in this request", isOn: $form.waitForEnrichment) }
        }
        if op.takesFilters { advanced }
    }

    /// Optional, as on the web: the typed fields cover the standard path, this adds documented provider fields.
    private var advanced: some View {
        Section {
            DisclosureGroup("Additional filters and properties", isExpanded: $showAdvanced) {
                TextEditor(text: $form.filters)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 120)
                    .accessibilityLabel("Additional filters JSON")
                    .overlay(alignment: .topLeading) {
                        if form.filters.isEmpty {
                            Text(#"{"countries":["US"]}"#).font(.footnote.monospaced()).foregroundStyle(.tertiary)
                                .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                if !form.filters.trimmedField.isEmpty {
                    let check = Result { try CompanyEnrichForm.parseFilters(form.filters) }
                    switch check {
                    case .success(let object):
                        Label(ConnectorText.plural(object.count, "field") + " read", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(WTheme.positive)
                    case .failure(let error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(WTheme.negative)
                    }
                }
                if let reference = URL(string: "https://docs.companyenrich.com/reference") {
                    Link("CompanyEnrich filter reference", destination: reference).font(.footnote)
                }
            }
        } footer: {
            Text("Documented JSON fields. Filled-in fields above take precedence; page controls always set the requested page.")
        }
    }

    private func text(_ title: String, _ value: Binding<String>, _ prompt: String,
                      keyboard: UIKeyboardType = .default, multiline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            TextField(prompt.isEmpty ? title : prompt, text: value, axis: multiline ? .vertical : .horizontal)
                .keyboardType(keyboard)
                .textInputAutocapitalization(keyboard == .default ? .sentences : .never)
                .autocorrectionDisabled(keyboard != .default)
                .lineLimit(multiline ? 2...6 : 1...1)
        }
        .padding(.vertical, 2)
    }

    private static func question(_ ask: Pending) -> String {
        if ask.tap.replays {
            return "Ask for the answer to the earlier request? It is the same request under its original key, so while the server still remembers it, it answers with that result."
        }
        return (ask.tap.startsOver ? "An earlier request may already have run and used credits. Check its results first: this sends a new one. " : "")
            + (ask.request.object("query")["expand"] == nil
               ? "Run this request? It uses your CompanyEnrich credits."
               : "Run this request? It uses your CompanyEnrich credits, and the extra details may cost more.")
    }

    /// Validates locally so a request the server would refuse never asks for credits. The request and its tap are fixed here.
    private func prepare(_ candidate: CompanyEnrichForm) {
        do {
            let request = try candidate.build()
            let bytes = try ConnectorCharge.encode(request)
            guard let tap = charge.dispatch(path, body: bytes, owner: env.session.workspaceOwner) else {
                throw RequestScopeError.workspaceUnconfirmed
            }
            pending = Pending(request: request, bytes: bytes, page: candidate.page, operation: candidate.operation, tap: tap)
            problem = nil
            confirming = true
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Sends exactly what was confirmed; an unchanged retry sends the same bytes under the same key.
    private func run() {
        guard let ask = pending, !action.busy, allowed else { return }
        pending = nil
        let op = ask.operation, page = ask.page, bytes = ask.bytes
        let label = op.label
        let charge = charge, session = env.session, enabled = enabled
        action.run({
            // The query answers with its `data`, which may be null; a success without it proves nothing.
            let answer = try await charge.send(env.api, ask.tap, accept: { $0.record["data"] != nil }) {
                guard enabled, session.canAct(.useIntegrations) else { throw WorkspaceIssue("Your access changed, so nothing was sent.") }
            }
            // A switch of action while the request ran drops its answer.
            guard form.operation == op else { return }
            if op.paged { form.page = page }
            result = answer.record
            resultRequest = bytes
            resultLabel = op.paged ? "\(label), page \(page)" : label
        }, in: env.session.currentOrgID, announce: false)
    }
}

/// Provider rows as cards with their main facts, the rest under a disclosure.
struct CompanyEnrichResults: View {
    let title: String
    let result: WorkspaceDocument

    private var data: WorkspaceValue { result["data"] ?? .null }

    private var rows: [WorkspaceValue] {
        switch data {
        case .array(let items): return items
        case .object(let page):
            if case .array(let items) = page["items"] ?? .null { return items }
            let pair = [page["person"], page["company"]].compactMap { $0 }.filter { $0 != .null }
            return pair.isEmpty ? [data] : pair
        case .null: return []
        default: return [data]
        }
    }

    /// A count operation answers with a bare number.
    private var count: String? {
        if case .number(let n) = data { return NSDecimalNumber(decimal: n).intValue.formatted() }
        return nil
    }

    private static let preferred = ["domain", "email", "headline", "position", "company", "industry", "employees", "revenue", "location", "country", "id", "score"]
    private static let pageKeys = ["page", "pageSize", "totalItems", "totalPages", "total", "hasMore"]

    var body: some View {
        Section {
            if let credits = result["credits_consumed"], credits != .null {
                LabeledContent("Credits used", value: credits.text)
            }
            let page = data.record
            ForEach(Self.pageKeys.filter { page[$0] != nil }, id: \.self) { key in
                LabeledContent(ConnectorValueTree.label(key), value: ConnectorValueTree.scalar(page[key] ?? .null))
            }
            if let count {
                LabeledContent("Matching companies", value: count)
            } else if rows.isEmpty {
                Text("No results returned for this request.").foregroundStyle(.secondary)
            }
        } header: {
            Text("\(title) results")
        }
        if count == nil {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                card(row, index: index)
            }
        }
    }

    @ViewBuilder private func card(_ row: WorkspaceValue, index: Int) -> some View {
        let item = row.record
        Section {
            if item.isEmpty {
                Text(ConnectorValueTree.scalar(row)).textSelection(.enabled)
            } else {
                Text(heading(item, index)).font(.headline)
                if !item.text("description").isEmpty {
                    Text(item.text("description")).font(.footnote).foregroundStyle(.secondary).lineLimit(4)
                }
                ForEach(Self.preferred.filter { item[$0] != nil }, id: \.self) { key in
                    let value = ConnectorValueTree.scalar(item[key] ?? .null)
                    if !value.isEmpty {
                        LabeledContent(ConnectorValueTree.label(key)) { Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }
                    }
                }
                if let score = score(for: item) {
                    LabeledContent("Similarity score", value: score)
                }
                DisclosureGroup("All fields") { ConnectorValueTree(value: row, depth: 1) }
            }
        }
    }

    private func heading(_ item: WorkspaceDocument, _ index: Int) -> String {
        let person = [item.firstText(["first_name", "firstName"]), item.firstText(["last_name", "lastName"])]
            .filter { !$0.isEmpty }.joined(separator: " ")
        return item.firstText(["name", "fullName", "full_name"], fallback: person.isEmpty ? item.text("domain", "Result \(index + 1)") : person)
    }

    private func score(for item: WorkspaceDocument) -> String? {
        let page = data.record
        let scores = page.object("metadata").object("scores").isEmpty ? page.object("scores") : page.object("metadata").object("scores")
        let key = item.text("id")
        guard !key.isEmpty, let value = scores[key] else { return nil }
        return value.text
    }
}

// MARK: - Contact enrichment

struct CompanyEnrichContactView: View {
    @Environment(AppEnvironment.self) private var env
    let connectionID: String
    let enabled: Bool
    @State private var contact: [String] = []
    @State private var kind = "person"
    @State private var confirming = false
    @State private var result: WorkspaceDocument?
    /// The contact and match the confirmation was asked for, and the tap it stands for.
    @State private var asked: (contactID: String, kind: String, tap: KeptAttempt.Dispatch)?
    @State private var action = WorkspaceAction()

    private var path: String { "integrations/companyenrich/\(connectionID)/enrich-contact" }
    private var charge: ConnectorCharge { ConnectorCharge.at(path) }
    private var allowed: Bool {
        enabled && env.session.canAct(.useIntegrations) && env.session.canAct(.manageContacts)
    }

    /// The exact body sent for one contact and match; overwrite stays off on this screen.
    static func request(contactID: String, kind: String, overwrite: Bool = false) -> WorkspaceDocument {
        ["contact_id": .string(contactID), "kind": .string(kind), "overwrite": .bool(overwrite)]
    }

    var body: some View {
        Form {
            if let notice = charge.notice(for: env.session.workspaceOwner) {
                Section { Label(notice, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning) }
            }
            Section {
                WorkspaceSelection(title: "Contact", source: .contacts, selected: Binding(
                    get: { contact }, set: { contact = $0; result = nil }
                ))
                Picker("Match", selection: Binding(get: { kind }, set: { kind = $0; result = nil })) {
                    Text("Person details").tag("person")
                    Text("Company details").tag("company")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(kind == "person" ? "Matches the contact's saved email." : "Matches the contact's saved company website or work email domain.")
            }
            Section {
                ConnectorCostNote(text: "One request using your CompanyEnrich credits. Only empty fields are filled; the email address and subscriptions stay unchanged.")
                Button("Enrich contact", systemImage: "sparkles") { ask() }
                    .disabled(!allowed || contact.isEmpty || action.busy)
            }
            if let result {
                Section {
                    let fields = result.strings("updated_fields")
                    let name = result.object("contact").displayTitle
                    Label(fields.isEmpty ? "No empty fields could be filled for \(name)."
                          : "Updated \(name): \(fields.map(\.workspaceLabel).joined(separator: ", ")).",
                          systemImage: fields.isEmpty ? "info.circle" : "checkmark.circle")
                        .foregroundStyle(fields.isEmpty ? WTheme.inkSecondary : WTheme.positive)
                }
                CompanyEnrichResults(title: kind == "person" ? "Person" : "Company", result: result)
            }
        }
        .navigationTitle("Enrich a contact")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asked?.tap.replays == true
                            ? "Ask for the answer to the earlier request for this contact? It is the same request under its original key, so while the server still remembers it, it answers with that result."
                            : (asked?.tap.startsOver == true ? "An earlier request may already have run and used credits. Check the contact first: this sends a new one. " : "")
                                + "Enrich this contact? It uses your CompanyEnrich credits.",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(asked?.tap.replays == true ? "Ask for that answer" : "Enrich contact") { run() }
            Button("Cancel", role: .cancel) { asked = nil }
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { contact = []; result = nil; asked = nil }
        .onChange(of: env.session.user?.id) { contact = []; result = nil; asked = nil }
    }

    /// Fixes what the confirmation covers, so a later change of contact or match is never sent under it.
    private func ask() {
        guard let contactID = contact.first, ConnectorAnswer.uuid(.string(contactID)) != nil,
              let bytes = try? ConnectorCharge.encode(Self.request(contactID: contactID, kind: kind)) else { return }
        guard let tap = charge.dispatch(path, body: bytes, owner: env.session.workspaceOwner) else { return }
        asked = (contactID, kind, tap)
        confirming = true
    }

    /// Sends exactly what was confirmed; an unchanged retry sends the same bytes under the same key.
    private func run() {
        guard let asked, allowed, !action.busy, contact.first == asked.contactID, kind == asked.kind else {
            self.asked = nil
            return
        }
        self.asked = nil
        let charge = charge, session = env.session, enabled = enabled, owner = session.workspaceOwner
        action.run({
            // The same check as the contact page: the reviewed contact back with its `updated_fields`.
            let answer = try await charge.send(env.api, asked.tap, accept: { ConnectorAnswer.companyEnrichContact($0, contactID: asked.contactID) }) {
                guard enabled, session.canAct(.useIntegrations), session.canAct(.manageContacts) else {
                    throw WorkspaceIssue("Your access changed, so nothing was sent.")
                }
            }
            // The member picked another contact or match meanwhile: that answer is not shown as this one's.
            guard session.workspaceOwner == owner, contact.first == asked.contactID, kind == asked.kind else { return }
            result = answer.record
        }, in: env.session.currentOrgID)
    }
}
