import SwiftUI

/// One answer of `GET /store/domains/search`, at retail. `price_micros` covers the TLD's minimum term.
struct StoreDomainOffer: Decodable, Identifiable, Sendable, Hashable {
    var domain: String
    var displayName: String?
    var tld: String?
    var available: Bool
    var exact: Bool
    var years: Int?
    var priceMicros: Int?
    var renewMicros: Int?
    /// Why it can't be registered: "registered", "premium", "reserved" or "tld_unsupported".
    var reason: String?

    var id: String { domain }

    enum CodingKeys: String, CodingKey {
        case domain, tld, available, exact, years, reason
        case displayName = "display_name"
        case priceMicros = "price_micros"
        case renewMicros = "renew_micros"
    }
}

/// Domain availability and prices, read only: nothing here orders, quotes, holds or links to a purchase.
struct StoreDomainSearchView: View {
    var currency = "USD"
    /// The operator paused new purchases; prices still show.
    var salesPaused = false

    @Environment(AppEnvironment.self) private var env
    @State private var query = ""
    @State private var suffixes = ""
    @State private var suggestions = true
    @State private var results: [StoreDomainOffer]?
    @State private var searched = ""
    @State private var issue: String?
    @State private var searching = false
    @State private var request: Task<Void, Never>?
    @FocusState private var focused: Bool

    private struct Answer: Decodable { var data: [StoreDomainOffer] }

    var body: some View {
        List {
            if !StoreAccess(env.session).read {
                Section {
                    StoreNotice(text: "Searching domains needs the Manage mailboxes permission in this workspace.", symbol: "lock")
                }
            } else {
                if salesPaused {
                    Section { StoreNotice(text: "New purchases are paused on this server for now. Prices still show.", symbol: "pause.circle", color: WTheme.warning) }
                }
                searchForm
                resultSections
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Search domains")
        .navigationBarTitleDisplayMode(.inline)
        .storeWorkspaceBound()
        .onDisappear { request?.cancel() }
    }

    @ViewBuilder private var searchForm: some View {
        Section {
            TextField("A word or a domain, like acme.com", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.search)
                .focused($focused)
                .onSubmit(search)
            TextField("Only these endings, like com, io (optional)", text: $suffixes)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(search)
            Toggle("Include suggestions", isOn: $suggestions)
            if let problem = inputProblem, !query.trimmedField.isEmpty {
                Text(problem).font(.footnote).foregroundStyle(WTheme.negative)
            }
            Button {
                search()
            } label: {
                HStack {
                    Text(searching ? "Searching…" : "Search")
                    Spacer()
                    if searching { ProgressView() }
                }
            }
            .frame(minHeight: 44)
            .disabled(searching || inputProblem != nil)
        } footer: {
            Text("Shows whether a name is free, its price for the first term and what it renews at. Nothing is bought or held, and the app doesn't buy domains.")
        }
    }

    @ViewBuilder private var resultSections: some View {
        if let issue {
            Section {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again", action: search).frame(minHeight: 44)
            }
        }
        if let results {
            let exact = results.filter(\.exact)
            let others = results.filter { !$0.exact }
            if results.isEmpty {
                Section { StoreNotice(text: "Nothing came back for \"\(searched)\". Try another word or ending.") }
            }
            if !exact.isEmpty {
                Section("Exact match") { ForEach(exact) { OfferRow(offer: $0, currency: currency) } }
            }
            if !others.isEmpty {
                Section("Suggestions") { ForEach(others) { OfferRow(offer: $0, currency: currency) } }
            }
        }
    }

    // MARK: - Input

    /// The server's own rule: letters, digits, spaces, dots and hyphens, up to 63, one level under its ending.
    private var inputProblem: String? {
        var q = query.trimmedField.lowercased()
        if q.isEmpty { return "Enter a word or a domain name to search for." }
        if q.hasPrefix("www.") { q.removeFirst(4) }
        let allowed = q.count <= 63 && q.unicodeScalars.allSatisfy {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) || " .-".unicodeScalars.contains($0)
        }
        if !allowed { return "Use letters, numbers, spaces, dots and hyphens, up to 63 characters." }
        if q.filter({ $0 == "." }).count > 1 { return "Search for the domain itself, like example.com." }
        if !suffixList.rejected.isEmpty { return "Endings are 2 to 24 letters, like com or io: \(suffixList.rejected.joined(separator: ", "))." }
        if suffixList.kept.count > 10 { return "Pick up to 10 endings." }
        return nil
    }

    private var suffixList: (kept: [String], rejected: [String]) {
        var kept: [String] = []
        var rejected: [String] = []
        for part in suffixes.split(whereSeparator: { $0 == "," || $0 == " " }) {
            let tld = String(part).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !tld.isEmpty else { continue }
            let valid = (2 ... 24).contains(tld.count) && tld.unicodeScalars.allSatisfy { ("a" ... "z").contains($0) }
            if valid { if !kept.contains(tld) { kept.append(tld) } } else { rejected.append(String(part)) }
        }
        return (kept, rejected)
    }

    private func search() {
        guard inputProblem == nil, StoreAccess(env.session).read else { return }
        focused = false
        request?.cancel()
        let q = query.trimmedField
        let tlds = suffixList.kept
        let exactOnly = !suggestions
        let org = env.session.currentOrgID
        searching = true
        request = Task {
            defer { if !Task.isCancelled { searching = false } }
            var params: [String: String?] = ["q": q]
            if !tlds.isEmpty { params["tlds"] = tlds.joined(separator: ",") }
            if exactOnly { params["suggestions"] = "false" }
            do {
                let answer: Answer = try await env.api.get("store/domains/search", query: params)
                guard !Task.isCancelled, env.session.currentOrgID == org else { return }
                results = answer.data
                searched = q
                issue = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, env.session.currentOrgID == org else { return }
                issue = error.localizedDescription
            }
        }
    }
}

private struct OfferRow: View {
    let offer: StoreDomainOffer
    let currency: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(offer.displayName?.isEmpty == false ? offer.displayName! : offer.domain)
                    .font(.body.weight(.medium))
                    .foregroundStyle(offer.available ? WTheme.ink : WTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                StoreBadge(badge, color: offer.available ? WTheme.positive : WTheme.inkSecondary)
            }
            if offer.available {
                let years = max(offer.years ?? 1, 1)
                if let price = offer.priceMicros, price > 0 {
                    Text("\(StoreText.money(price, currency: currency)) for the first \(years == 1 ? "year" : "\(years) years")")
                        .font(.subheadline)
                        .foregroundStyle(WTheme.ink)
                }
                if let renew = offer.renewMicros, renew > 0 {
                    Text("Renews at \(StoreText.money(renew, currency: currency)) a year")
                        .font(.footnote)
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var badge: String {
        if offer.available { return "Available" }
        switch offer.reason {
        case "premium": return "Premium"
        case "reserved": return "Reserved"
        case "tld_unsupported": return "Ending not offered"
        default: return "Taken"
        }
    }
}
