import Foundation

/// The finder's pure rules: who the server can import, Warmbly's view filters, grouping and smart selections (`view.ts`, `state.ts`).
enum SocialFinderRules {
    /// `maxImport` in internal/app/social/import.go.
    static let maxSelection = 500
    /// `MAX_VALUES` on the web: values one filter holds.
    static let maxFilterValues = 25

    // MARK: Eligibility

    private static let profilePattern = try? NSRegularExpression(pattern: #"(?:^|[/.])linkedin\.com/in/([^/?#\s"'<>\\]+)"#, options: [.caseInsensitive])
    private static let slugPattern = try? NSRegularExpression(pattern: #"^[\p{L}\p{N}_%.-]{1,200}$"#)

    /// `models.LinkedInPublicID`: the profile slug of a URL or a bare slug, lowercased; empty when neither.
    static func linkedInPublicID(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..., in: text)
        if let match = profilePattern?.firstMatch(in: text, range: range), let slug = Range(match.range(at: 1), in: text) {
            return text[slug].lowercased()
        }
        if !text.contains("/"), slugPattern?.firstMatch(in: text, range: range) != nil { return text.lowercased() }
        return ""
    }

    /// `hitPublicID` in internal/app/social/search.go: the person's public id, else the one in their profile URL.
    static func publicID(_ hit: WorkspaceDocument) -> String {
        let person = hit.object("person")
        guard !person.isEmpty else { return "" }
        let id = person.text("public_id").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return id.isEmpty ? linkedInPublicID(person.text("profile_url")) : id
    }

    /// What `importPeople` keeps: a person with a public id, and a key to name them by.
    static func importable(_ hit: WorkspaceDocument) -> Bool {
        !hit.text("key").isEmpty && !publicID(hit).isEmpty
    }

    /// Why a loaded row can't be imported, or nil when it can.
    static func importBlock(_ hit: WorkspaceDocument) -> String? {
        if hit.object("person").isEmpty { return "A company, not a person, so it can't be added to Contacts." }
        if hit.text("key").isEmpty { return "LinkedIn didn't identify this row, so it can't be selected." }
        if publicID(hit).isEmpty { return "LinkedIn didn't share a profile address for this person, so the import would skip them." }
        return nil
    }

    /// A company row that "Find people at these companies" can search by: LinkedIn's company id.
    static func companyID(_ hit: WorkspaceDocument) -> String {
        let company = hit.object("company")
        guard hit.object("person").isEmpty, !company.isEmpty else { return "" }
        return company.text("provider_id").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func companyName(_ hit: WorkspaceDocument) -> String {
        let company = hit.object("company")
        return company.text("name", company.displayTitle)
    }

    /// The `current_company` value a company row becomes.
    static func companyValue(id: String, name: String) -> WorkspaceDocument {
        ["id": .string(id), "text": .string(name.isEmpty ? id : name)]
    }

    /// A fresh Sales Navigator leads draft for people at these companies.
    static func peopleAt(_ values: [WorkspaceDocument]) -> WorkspaceDocument {
        ["source": .string("sales_navigator_leads"), "filters": .object(["current_company": .records(values)])]
    }

    /// "Find people here" from a person: the company id when LinkedIn gave one, else the quoted name as keywords.
    static func peopleHere(_ hit: WorkspaceDocument) -> WorkspaceDocument? {
        let insights = hit.object("insights")
        let name = insights.text("current_company").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let id = insights.text("current_company_id").trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return peopleAt([companyValue(id: id, name: name)]) }
        let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "") + "\""
        return ["source": .string("sales_navigator_leads"), "keywords": .string(quoted)]
    }

    // MARK: Outreach and companies

    static let outreachLabels = ["none": "Not contacted", "invite_pending": "Invite pending", "connected": "Connected", "messaged": "Messaged", "replied": "Replied"]

    static func outreach(_ hit: WorkspaceDocument) -> String {
        let status = hit.object("warmbly").text("outreach")
        return outreachLabels[status] == nil ? "none" : status
    }

    /// Sent an invite or a message from any of the workspace's LinkedIn accounts.
    static func contacted(_ hit: WorkspaceDocument) -> Bool {
        ["invite_pending", "messaged", "replied"].contains(outreach(hit))
    }

    static func inCampaign(_ hit: WorkspaceDocument) -> Bool { !hit.object("warmbly").rows("campaigns").isEmpty }
    static func isContact(_ hit: WorkspaceDocument) -> Bool { !hit.object("warmbly").text("contact_id").isEmpty }
    static func companyContacts(_ hit: WorkspaceDocument) -> Int { hit.object("warmbly").int("company_contacts") }
    static func reach(_ hit: WorkspaceDocument) -> Int { hit.object("reach")["score"] == nil ? -1 : hit.object("reach").int("score") }

    /// The person's current company: LinkedIn's id, else the name.
    static func companyKey(_ hit: WorkspaceDocument) -> (key: String, name: String)? {
        let insights = hit.object("insights")
        let id = insights.text("current_company_id").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = insights.text("current_company").trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return ("id:" + id, name) }
        if !name.isEmpty { return ("name:" + name.lowercased(), name) }
        return nil
    }

    static func coverage(_ count: Int) -> String {
        count <= 0 ? "Nobody at this company is a contact yet" : "\(count.formatted()) contact\(count == 1 ? "" : "s") in Warmbly"
    }

    // MARK: View filters

    /// Filters on what Warmbly knows. They hide loaded rows and limit selections; LinkedIn's count is unchanged.
    struct ViewFilters: Equatable, Codable {
        var hideContacts = false
        var hideContacted = false
        var hideInCampaign = false
        var newCompanies = false
        /// 0 is no limit, at most 100.
        var maxPerCompany = 0

        var active: Bool { self != ViewFilters() }

        init() {}

        /// `readViewFilters`: anything missing or out of range reads as off.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hideContacts = (try? c.decodeIfPresent(Bool.self, forKey: .hideContacts)) ?? false
            hideContacted = (try? c.decodeIfPresent(Bool.self, forKey: .hideContacted)) ?? false
            hideInCampaign = (try? c.decodeIfPresent(Bool.self, forKey: .hideInCampaign)) ?? false
            newCompanies = (try? c.decodeIfPresent(Bool.self, forKey: .newCompanies)) ?? false
            maxPerCompany = min(max((try? c.decodeIfPresent(Int.self, forKey: .maxPerCompany)) ?? 0, 0), 100)
        }
    }

    /// `viewFilterChips`: the active view filters in words.
    static func viewFilterLabels(_ v: ViewFilters) -> [String] {
        var out: [String] = []
        if v.hideContacts { out.append("Hide contacts already in Warmbly") }
        if v.hideContacted { out.append("Hide contacted") }
        if v.hideInCampaign { out.append("Hide people in a campaign") }
        if v.newCompanies { out.append("Only companies with no contacts") }
        if v.maxPerCompany > 0 { out.append("At most \(v.maxPerCompany) per company") }
        return out
    }

    /// Loaded people the per-company cap alone hides, after the other view filters.
    static func trimmedByCap(_ hits: [WorkspaceDocument], _ filters: ViewFilters) -> Int {
        guard filters.maxPerCompany > 0 else { return 0 }
        var uncapped = filters
        uncapped.maxPerCompany = 0
        return apply(hits, uncapped).count - apply(hits, filters).count
    }

    /// Loaded rows the view filters keep, in LinkedIn's order. Company rows are never hidden.
    static func apply(_ hits: [WorkspaceDocument], _ filters: ViewFilters) -> [WorkspaceDocument] {
        var perCompany: [String: Int] = [:]
        return hits.filter { hit in
            if hit.object("person").isEmpty && !hit.object("company").isEmpty { return true }
            if filters.hideContacts && isContact(hit) { return false }
            if filters.hideContacted && contacted(hit) { return false }
            if filters.hideInCampaign && inCampaign(hit) { return false }
            if filters.newCompanies && companyContacts(hit) > 0 { return false }
            if filters.maxPerCompany > 0, let company = companyKey(hit) {
                let seen = perCompany[company.key, default: 0]
                if seen >= filters.maxPerCompany { return false }
                perCompany[company.key] = seen + 1
            }
            return true
        }
    }

    struct CompanyGroup: Identifiable {
        let id: String
        let name: String
        var hits: [WorkspaceDocument]
        var contacts: Int
        var none: Bool { id == noCompany }
    }

    static let noCompany = "__none__"

    /// Rows under their current company, in order of first appearance; people without one last.
    static func groups(_ hits: [WorkspaceDocument]) -> [CompanyGroup] {
        var order: [String] = []
        var byKey: [String: CompanyGroup] = [:]
        var none = CompanyGroup(id: noCompany, name: "No current company", hits: [], contacts: 0)
        for hit in hits {
            guard let company = companyKey(hit) else { none.hits.append(hit); continue }
            if byKey[company.key] == nil {
                order.append(company.key)
                byKey[company.key] = CompanyGroup(id: company.key, name: company.name.isEmpty ? "Unnamed company" : company.name, hits: [], contacts: 0)
            }
            byKey[company.key]?.hits.append(hit)
            let seen = byKey[company.key]?.contacts ?? 0
            byKey[company.key]?.contacts = max(seen, companyContacts(hit))
        }
        return order.compactMap { byKey[$0] } + (none.hits.isEmpty ? [] : [none])
    }

    // MARK: Smart selections

    /// Importable people nobody has contacted and no campaign has, in list order.
    static func notContacted(_ hits: [WorkspaceDocument]) -> [String] {
        hits.filter { importable($0) && !contacted($0) && !inCampaign($0) }.map { $0.text("key") }
    }

    /// The best n importable people at each company by reach, ties in LinkedIn's order; people without a company all count.
    static func bestPerCompany(_ hits: [WorkspaceDocument], _ n: Int) -> [String] {
        guard n >= 1 else { return [] }
        return groups(hits.filter(importable)).flatMap { group -> [String] in
            if group.none { return group.hits.map { $0.text("key") } }
            let ranked = group.hits.enumerated().sorted { a, b in
                let (ra, rb) = (reach(a.element), reach(b.element))
                return ra != rb ? ra > rb : a.offset < b.offset
            }
            return ranked.prefix(n).map { $0.element.text("key") }
        }
    }

    /// The first n importable people, in list order.
    static func firstKeys(_ hits: [WorkspaceDocument], _ n: Int) -> [String] {
        Array(hits.filter(importable).prefix(max(n, 0)).map { $0.text("key") })
    }

    // MARK: Pages

    /// LinkedIn people pages hold 10 rows and cost 10; other products cost at least one search a page.
    static func minPageCost(_ source: String) -> Int { source == "classic_people" ? 10 : 1 }

    static func pageSize(_ source: String, product: WorkspaceDocument) -> Int {
        let size = product.int("page_size")
        return size > 0 ? size : (source == "classic_people" ? 10 : 25)
    }

    /// `selectFirstMax`: the most rows the list can reach from the cap, the count and today's allowance.
    static func reachable(loaded: Int, cap: Int, total: Int?, remaining: Int, hasNext: Bool, source: String) -> Int {
        guard hasNext else { return loaded }
        let budget = source == "classic_people" ? (remaining / 10) * 10 : remaining
        return max(loaded, min(cap, total ?? cap, loaded + max(budget, 0)))
    }

    // MARK: Accounts

    /// A linked LinkedIn account as `GET /social/accounts` describes it, reduced to what choosing a search account needs.
    struct FinderAccount: Identifiable, Equatable {
        let id: String
        let name: String
        let status: String
        let statusReason: String
        let licences: [String]
        /// `capabilities.search` when the account reports one; nil when it says nothing.
        let searchSupported: Bool?
        let searchReason: String
        /// Searches made today, only from a reported usage row.
        let used: Int?
        /// The daily search limit: the usage row's, else the configured limit; nil when neither is given.
        let limit: Int?

        init(_ row: WorkspaceDocument) {
            id = row.recordID
            name = row.text("display_name", row.displayTitle)
            status = row.text("status")
            statusReason = row.text("status_reason").trimmingCharacters(in: .whitespacesAndNewlines)
            licences = row.strings("licences").map { $0.lowercased() }
            let capability = row.object("capabilities").object("search")
            searchSupported = capability["supported"] == nil ? nil : capability.flag("supported")
            searchReason = capability.text("reason")
            let usage = row.rows("usage").first { $0.text("action") == "search" }
            used = usage.map { $0.int("today") }
            let configured = row.object("limits")["search"] == nil ? nil : row.object("limits").int("search")
            let daily = usage.flatMap { $0["daily_limit"] == nil ? nil : $0.int("daily_limit") }
            limit = (daily ?? configured).flatMap { $0 > 0 ? $0 : nil }
        }

        /// Searches left today, only when usage and a limit are both reported.
        var left: Int? {
            guard let used, let limit else { return nil }
            return max(limit - used, 0)
        }
    }

    /// The licence a source needs: the catalog's, else Sales Navigator or Recruiter by source. LinkedIn people needs none.
    static func requiredLicence(source: String, product: WorkspaceDocument) -> String {
        let named = product.text("licence").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !named.isEmpty { return named }
        if source.hasPrefix("sales_navigator") { return "sales_navigator" }
        if source == "recruiter_people" { return "recruiter" }
        return ""
    }

    static func licenceName(_ licence: String) -> String {
        switch licence {
        case "sales_navigator": "Sales Navigator"
        case "recruiter": "Recruiter"
        case "recruiter_lite": "Recruiter Lite"
        case "premium": "LinkedIn Premium"
        default: licence.workspaceLabel
        }
    }

    /// `accountSources`: Recruiter Lite runs Recruiter searches as the web treats it.
    static func holds(_ licences: [String], _ needed: String) -> Bool {
        needed.isEmpty || licences.contains(needed) || (needed == "recruiter" && licences.contains("recruiter_lite"))
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "active": "Active"
        case "reconnect_required": "Needs reconnecting"
        case "restricted": "Restricted by LinkedIn"
        case "paused": "Paused"
        case "disconnected": "Disconnected"
        case "connecting": "Still connecting"
        case "": "Unknown"
        default: status.workspaceLabel
        }
    }

    /// Why an account can't run this source as the app last read it, or nil when it can. Today's allowance is a warning, not a reason.
    static func unavailable(_ account: FinderAccount, source: String, product: WorkspaceDocument) -> String? {
        let detail = account.statusReason.isEmpty ? "" : " LinkedIn says: \(account.statusReason)."
        switch account.status {
        case "active": break
        case "reconnect_required": return "LinkedIn signed this account out. Reconnect it under LinkedIn accounts to search with it." + detail
        case "restricted": return "LinkedIn has restricted this account, so it can't search." + detail
        case "paused": return "This account is paused." + detail
        case "disconnected": return "This account is disconnected." + detail
        case "connecting": return "This account is still connecting."
        default: return "This account isn't active (\(statusLabel(account.status)))." + detail
        }
        if account.searchSupported == false {
            return account.searchReason.isEmpty ? "LinkedIn doesn't allow searches from this account." : account.searchReason
        }
        let needed = requiredLicence(source: source, product: product)
        if !holds(account.licences, needed) { return "This search needs \(licenceName(needed)), which this account doesn't hold." }
        return nil
    }

    /// Whether today's reported allowance can't cover one more page.
    static func spent(_ account: FinderAccount, source: String) -> Bool {
        account.left.map { $0 < minPageCost(source) } ?? false
    }

    /// `poolSummary`: accounts that can run the source, and the allowance of those that report it.
    struct Pool: Equatable {
        var eligible = 0
        var reporting = 0
        var left = 0
        var limit = 0
    }

    static func pool(_ accounts: [FinderAccount], source: String, product: WorkspaceDocument) -> Pool {
        var out = Pool()
        for account in accounts where unavailable(account, source: source, product: product) == nil {
            out.eligible += 1
            if let left = account.left, let limit = account.limit {
                out.reporting += 1
                out.left += left
                out.limit += limit
            }
        }
        return out
    }

    /// `degreeLabel`: how far a person is from the searching account.
    static func degreeLabel(_ distance: String) -> String {
        switch distance {
        case "1st", "2nd": distance
        case "3rd": "3rd+"
        case "out_of_network": "Out of network"
        default: distance.workspaceLabel
        }
    }

    // MARK: Row details

    /// What a wide row shows, as the web's table columns.
    enum RowDetail: String, CaseIterable, Identifiable {
        case title, company, location, tenure, signals, reach, outreach, industry

        var id: String { rawValue }

        var label: String {
            switch self {
            case .title: "Title"
            case .company: "Company"
            case .location: "Location"
            case .tenure: "In role"
            case .signals: "Signals"
            case .reach: "Reach"
            case .outreach: "Outreach"
            case .industry: "Industry"
            }
        }
    }

    static let defaultRowDetails: [RowDetail] = [.title, .company, .location, .signals, .reach, .outreach]

    /// `normalizeColumns`: known details in catalogue order, the defaults when none are left.
    static func rowDetails(_ raw: [String]?) -> [RowDetail] {
        guard let raw else { return defaultRowDetails }
        let chosen = Set(raw)
        let out = RowDetail.allCases.filter { chosen.contains($0.rawValue) }
        return out.isEmpty ? defaultRowDetails : out
    }

    // MARK: Preferences

    /// Device-kept display choice and last account per server, member and workspace; never search terms, filters, results or profiles.
    struct Preferences: Equatable, Codable {
        var byCompany = false
        var viewFilters = ViewFilters()
        /// A LinkedIn account id, or empty for any eligible account.
        var accountID = ""
        var rowDetails: [String]?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            byCompany = (try? c.decodeIfPresent(Bool.self, forKey: .byCompany)) ?? false
            viewFilters = (try? c.decodeIfPresent(ViewFilters.self, forKey: .viewFilters)) ?? ViewFilters()
            accountID = (try? c.decodeIfPresent(String.self, forKey: .accountID)) ?? ""
            rowDetails = try? c.decodeIfPresent([String].self, forKey: .rowDetails)
        }
    }

    // MARK: Keywords

    /// `checkKeywords`: LinkedIn's Boolean rules. A message with ok true is advice, with ok false a refusal.
    static func checkKeywords(_ text: String, salesNavigator: Bool) -> (ok: Bool, message: String?) {
        var depth = 0
        var quoted = false
        for ch in text {
            if ch == "\"" { quoted.toggle() } else if !quoted && ch == "(" { depth += 1 } else if !quoted && ch == ")" {
                depth -= 1
                if depth < 0 { return (false, "A closing parenthesis has no opening one.") }
            }
        }
        let parts = text.components(separatedBy: "\"")
        let outside = parts.enumerated().filter { $0.offset % 2 == 0 }.map(\.element).joined(separator: " ")
        let terms = parts.enumerated().map { $0.offset % 2 == 1 ? " \u{0}phrase " : $0.element }.joined(separator: " ")
        let words = terms.replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        let operators = words.filter { ["AND", "OR", "NOT"].contains($0) }.count
        if quoted { return (false, "A quote is not closed.") }
        if depth != 0 { return (false, "A parenthesis is not closed.") }
        if outside.contains(where: { "{}[]<>*".contains($0) }) { return (false, "LinkedIn does not support { } [ ] < > or * in keyword searches.") }
        if let first = words.first, let last = words.last, ["AND", "OR"].contains(first) || ["AND", "OR"].contains(last) {
            return (false, "Keywords cannot start or end with AND or OR.")
        }
        if salesNavigator && operators > 15 { return (false, "Sales Navigator allows at most 15 Boolean operators.") }
        if let lower = words.first(where: { ["and", "or", "not"].contains($0) }) {
            return (true, "“\(lower)” is read as a word. Type \(lower.uppercased()) in capitals to use it as an operator.")
        }
        return (true, nil)
    }

    /// Nothing to search: no URL, keywords or filter values.
    static func isEmptyQuery(_ draft: WorkspaceDocument) -> Bool {
        draft.text("url").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.text("keywords").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.object("filters").values.allSatisfy { $0.items.isEmpty }
    }
}
