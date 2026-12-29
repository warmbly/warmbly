import SwiftUI

// MARK: - Detail

struct LeadDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let id: String
    let config: WorkspaceDocument
    @State private var action = WorkspaceAction()
    @State private var finding: FindAsk?
    @State private var removing: WorkspaceDocument?
    @State private var findAttempt = LeadAttempt()

    /// One find-address confirmation: who, and exactly what it was reviewed as.
    private struct FindAsk {
        let ask: LeadAsk
        let person: WorkspaceDocument
        let price: LeadPrice
    }

    private var finder: LeadConfig { LeadConfig(config) }
    private var canAct: Bool { env.session.canAct(.manageContacts) }
    private var findPrice: LeadPrice { finder.personEmailPrice }

    /// Only working an address out is metered; a typed or found address is checked again for nothing.
    private static func findMetered(_ person: WorkspaceDocument) -> Bool {
        person.text("email").isEmpty || person.text("email_source") == "pattern"
    }

    private func findPriceFor(_ person: WorkspaceDocument) -> LeadPrice { Self.findMetered(person) ? findPrice : .free }

    var body: some View {
        let path = "leads/\(id)"
        // Only a read of this exact business is shown and shared for presence.
        WorkspaceScreen("Business", .init(path), record: .root("business", id: id, presence: id.isEmpty ? nil : "lead:\(id)")) { page, load in
            let lead = page.root
            let provider = finder.providerName(lead.text("provider"))
            LeadAttemptNotice(attempt: $findAttempt, charged: findPrice.charge != nil, inspectTitle: "Reload this business") { load.reload() }
            overview(lead)
            reachSection(lead)
            emailsSection(lead, provider: provider)
            detailsSection(lead)
            siteSection(lead)
            peopleSection(lead, path: path, load: load)
            Section {
                NavigationLink {
                    LeadActions(config: config, selection: ["lead_ids": .strings([id])], count: 1, changed: load.reload) {
                        // The business is gone; leave rather than reload a page that no longer exists.
                        dismiss()
                    }
                } label: { Label("More actions", systemImage: "ellipsis.circle") }
                if canAct {
                    NavigationLink("Edit tags and notes") {
                        WorkspaceForm("Edit business", method: .patch, path: path, initial: lead.only(["tags", "notes"]), fields: [
                            .init("tags", "Tags", .strings), .init("notes", "Notes", .long)
                        ]) { _ in load.reload() }
                    }
                }
            } footer: {
                Text("From \(provider)\(lead.text("first_seen_at").isEmpty ? "" : " · first found \(LeadText.date(lead.text("first_seen_at")))").")
            }
        }
        .confirmationDialog(finding?.ask.message ?? "", isPresented: Binding(get: { finding != nil }, set: { if !$0 { finding = nil } }),
                            titleVisibility: .visible, presenting: finding) { ask in
            Button(ask.price.charge.map { "Find for up to \(LeadMoney.text($0))" } ?? "Find address") { find(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove \(removing?.text("name") ?? "this person") from this business?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                guard let person = removing else { return }
                action.run({ try await env.api.change(.delete, "leads/\(id)/people/\(person.recordID)") }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("A contact already made from them stays.") }
        .workspaceAction(action)
    }

    // MARK: Find an address

    private func findSignature(_ person: WorkspaceDocument) -> String {
        [id, person.recordID, person.text("email"), person.text("email_source"), person.text("email_status"), findPriceFor(person).token].joined(separator: "|")
    }

    private func askFind(_ person: WorkspaceDocument) {
        let price = findPriceFor(person)
        guard canAct, price.reviewable, !action.busy else { return }
        let path = "leads/\(id)/people/\(person.recordID)/find-email"
        if findAttempt.needsConsent(path, [:], owner: env.session.workspaceOwner) {
            action.error = LeadAttempt.consentMessage
            return
        }
        let who = person.text("name", "this person")
        let message: String
        switch (Self.findMetered(person), price) {
        case (false, _):
            message = "Check \(who)'s address with their mail server again, and look for a better one at this business's domain? There is no Warmbly charge."
        case (true, .each(let cost)):
            message = "Work out an address for \(who)? This charges \(LeadMoney.text(cost)) to the workspace balance, refunded when no address is confirmed."
        default:
            message = "Work out an address for \(who) at this business's domain? There is no Warmbly charge."
        }
        finding = FindAsk(ask: LeadAsk(owner: env.session.workspaceOwner, signature: findSignature(person), message: message),
                          person: person, price: price)
    }

    private func find(_ asked: FindAsk) {
        let person = asked.person
        guard asked.ask.owner == env.session.workspaceOwner, asked.ask.signature == findSignature(person), canAct else {
            action.error = LeadAsk.changed
            return
        }
        let path = "leads/\(id)/people/\(person.recordID)/find-email"
        let leadPath = "leads/\(id)"
        action.run({
            if Self.findMetered(person) {
                let fresh = try await LeadRecheck.config(env.api)
                try LeadRecheck.same(asked.price, fresh.personEmailPrice, what: "finding an address")
            }
            // The person must still be there as reviewed: same address, same verdict.
            let lead: WorkspaceDocument = try await env.api.get(leadPath)
            guard let now = lead.rows("people").first(where: { $0.recordID == person.recordID }),
                  now.text("email") == person.text("email"), now.text("email_source") == person.text("email_source"),
                  now.text("email_status") == person.text("email_status") else {
                throw WorkspaceIssue("This person changed since you reviewed it, so nothing ran. Look again before finding an address.")
            }
            guard !lead.text("domain").isEmpty else {
                throw WorkspaceIssue("This business has no website any more, so there is no domain to work out an address at.")
            }
            let prepared = try findAttempt.prepare(path, [:], owner: env.session.workspaceOwner)
            let value: WorkspaceValue
            do {
                value = try await env.api.leadSend(prepared)
            } catch {
                throw findAttempt.failed(error, charged: asked.price.charge != nil)
            }
            findAttempt.succeeded()
            let found = value.record
            let refund = asked.price.charge != nil ? " A search that confirms nothing is refunded." : ""
            if found.text("email").isEmpty {
                action.notice = "No address could be worked out for \(found.text("name", "them")).\(refund)"
            } else {
                action.notice = "\(LeadVerdict.person(found).label): \(found.text("email"))." + (found.text("email_status") == "valid" ? "" : refund)
            }
        }, in: env.session.currentOrgID)
    }

    // MARK: Sections

    private func overview(_ lead: WorkspaceDocument) -> some View {
        let status = LeadStatus.of(lead)
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(lead.displayTitle).font(.title3.weight(.semibold))
                if !lead.text("category").isEmpty { Text(lead.text("category")).foregroundStyle(.secondary) }
                if !lead.text("address").isEmpty { Text(lead.text("address")).font(.subheadline).foregroundStyle(.secondary) }
                if !lead.text("description").isEmpty { Text(lead.text("description")).font(.footnote).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 4)
            if canAct {
                Picker(selection: Binding(get: { status }, set: { setStatus($0) })) {
                    ForEach(LeadStatus.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                } label: { Label("Status", systemImage: status.symbol).foregroundStyle(status.color) }
            } else {
                LabeledContent("Status", value: status.label)
            }
            HStack(spacing: 10) {
                if let site = LeadLink.web(lead.text("website")) {
                    quick("Website", "safari") { openURL(site) }
                }
                if let phone = LeadLink.phone(lead.text("phone")) {
                    quick("Call", "phone") { openURL(phone) }
                }
                if let maps = LeadLink.web(lead.text("maps_url")) {
                    quick("Maps", "map") { openURL(maps) }
                }
                if canAct, lead.text("enrichment_status") != "queued" {
                    NavigationLink {
                        LeadEnrichSheet(config: config, selection: ["lead_ids": .strings([id])], count: 1)
                    } label: {
                        quickLabel(lead.text("enrichment_status") == "none" ? "Enrich" : "Re-enrich", "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.plain)
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }
    }

    private func quick(_ title: String, _ symbol: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) { quickLabel(title, symbol) }.buttonStyle(.plain)
    }

    private func quickLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.body.weight(.medium))
            Text(title).font(.caption)
        }
        .foregroundStyle(WTheme.accentDeep)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(WTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12))
    }

    private func reachSection(_ lead: WorkspaceDocument) -> some View {
        let enrichment = LeadEnrichment(rawValue: lead.text("enrichment_status")) ?? .none
        return Section {
            LabeledContent("Score", value: "\(lead.int("score")) of 100")
            LabeledContent("Enrichment") {
                Text(enrichment.label + (lead.text("enriched_at").isEmpty ? "" : " · " + LeadText.date(lead.text("enriched_at"))))
                    .foregroundStyle(enrichment.color)
            }
            if !lead.text("contact_id").isEmpty {
                Label("Already in your contacts", systemImage: "person.crop.circle.badge.checkmark").foregroundStyle(WTheme.positive)
            }
            if !lead.text("phone").isEmpty {
                if let tel = LeadLink.phone(lead.text("phone")) {
                    LabeledContent("Phone") { Link(lead.text("phone"), destination: tel) }
                } else {
                    LabeledContent("Phone") { Text(lead.text("phone")).textSelection(.enabled) }
                }
            }
            if !lead.text("website").isEmpty {
                let shown = lead.text("domain", lead.text("website"))
                if let site = LeadLink.web(lead.text("website")) {
                    LabeledContent("Website") { Link(shown, destination: site) }
                } else {
                    LabeledContent("Website") { Text(shown).textSelection(.enabled) }
                }
                if lead.object("site").flag("found_website") {
                    Text("Found from the name and confirmed on the site.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !lead.strings("tags").isEmpty { LabeledContent("Tags", value: lead.strings("tags").joined(separator: ", ")) }
            if !lead.text("notes").isEmpty { LabeledContent("Notes", value: lead.text("notes")) }
        } header: { Text("Reach") } footer: {
            Text("The score weighs how reachable and active the business looks: a verified address, people, a working website and reviews.")
        }
    }

    @ViewBuilder private func emailsSection(_ lead: WorkspaceDocument, provider: String) -> some View {
        let emails = lead.rows("emails")
        Section("Addresses") {
            if emails.isEmpty {
                if !lead.text("email").isEmpty {
                    LabeledContent("Email") { Text(lead.text("email")).textSelection(.enabled) }
                } else {
                    Text(Self.noEmailText(lead)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(emails, id: \.leadEmailKey) { e in
                let verdict = LeadVerdict.email(e.text("status"))
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(e.text("email")).textSelection(.enabled)
                            .fontWeight(e.text("email") == lead.text("email") ? .medium : .regular)
                        if e.text("email") == lead.text("email") && emails.count > 1 {
                            Text("Primary").font(.caption2).foregroundStyle(WTheme.accentDeep)
                        }
                        Spacer()
                        Label(verdict.label, systemImage: verdict.symbol).labelStyle(.titleAndIcon).font(.caption).foregroundStyle(verdict.color)
                    }
                    Text([LeadText.emailSource(e.text("source"), provider: provider), e.flag("domain_match") ? "On their domain" : "",
                          e.text("sub_status").workspaceLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if e.text("source") == "search", let page = LeadLink.web(e.text("url")) {
                        Link(destination: page) { Label("Page it was found on", systemImage: "arrow.up.right.square") }.font(.caption)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static func noEmailText(_ lead: WorkspaceDocument) -> String {
        switch lead.text("enrichment_status") {
        case "no_website": "The listing has no website, and none could be confirmed from the business's name."
        case "done": "The website lists no email address."
        case "failed": "No address found. \(lead.object("site").leadUnreadDetail)"
        default: "Not looked for yet. Enriching reads the business's own site."
        }
    }

    @ViewBuilder private func detailsSection(_ lead: WorkspaceDocument) -> some View {
        let place = [lead.text("street"), lead.text("city"), lead.text("region"), lead.text("postcode"), lead.text("country")].filter { !$0.isEmpty }
        let socials = Self.socials(lead)
        Section("Listing") {
            if !place.isEmpty, lead.text("address").isEmpty || place.count > 1 {
                LabeledContent("Address") { Text(place.joined(separator: ", ")).multilineTextAlignment(.trailing).textSelection(.enabled) }
            }
            if Self.has(lead, "rating") || Self.has(lead, "review_count") {
                LabeledContent("Rating", value: Self.rating(lead))
            }
            let business = lead.text("business_status")
            if !business.isEmpty, business != "operational" {
                LabeledContent("Business status") {
                    Text(business == "closed" ? "Permanently closed" : business.contains("temp") ? "Temporarily closed" : business.workspaceLabel)
                        .foregroundStyle(WTheme.negative)
                }
            }
            if !lead.text("chain").isEmpty { LabeledContent("Part of", value: lead.text("chain")) }
            if !lead.strings("categories").isEmpty {
                LabeledContent("Categories") { Text(lead.strings("categories").joined(separator: ", ")).multilineTextAlignment(.trailing) }
            }
            if !lead.strings("hours").isEmpty {
                DisclosureGroup("Hours") {
                    ForEach(lead.strings("hours"), id: \.self) { Text($0).font(.footnote) }
                }
            }
            ForEach(socials, id: \.kind) { social in
                if let url = LeadLink.web(social.url) {
                    Link(destination: url) { Label(Self.socialLabel(social.kind), systemImage: "link") }
                } else {
                    LabeledContent(Self.socialLabel(social.kind)) { Text(social.url).textSelection(.enabled) }
                }
            }
            if !lead.text("last_seen_at").isEmpty { LabeledContent("Last seen in a search", value: LeadText.date(lead.text("last_seen_at"))) }
        }
    }

    private static func has(_ lead: WorkspaceDocument, _ key: String) -> Bool {
        if case .number = lead[key] { return true }
        return false
    }

    private static func rating(_ lead: WorkspaceDocument) -> String {
        var parts: [String] = []
        if let r = Double(lead.text("rating")) { parts.append("\(r.formatted(.number.precision(.fractionLength(1)))) stars") } else { parts.append("No rating") }
        if case .number = lead["review_count"] { parts.append("from \(lead.int("review_count").formatted()) reviews") }
        if case .number = lead["price_level"], lead.int("price_level") > 0 { parts.append(String(repeating: "$", count: min(lead.int("price_level"), 4))) }
        return parts.joined(separator: " ")
    }

    private static func socials(_ lead: WorkspaceDocument) -> [(kind: String, url: String)] {
        var out: [(kind: String, url: String)] = []
        for (kind, value) in lead.object("socials") where !value.text.isEmpty { out.append((kind: kind, url: value.text)) }
        return out.sorted { $0.kind < $1.kind }
    }

    private static func socialLabel(_ kind: String) -> String {
        switch kind {
        case "facebook": "Facebook"
        case "instagram": "Instagram"
        case "linkedin": "LinkedIn"
        case "twitter": "X (Twitter)"
        case "tiktok": "TikTok"
        case "youtube": "YouTube"
        default: kind.workspaceLabel
        }
    }

    @ViewBuilder private func siteSection(_ lead: WorkspaceDocument) -> some View {
        let site = lead.object("site")
        let status = lead.text("enrichment_status")
        if status == "done" || status == "failed" || status == "no_website" || !site.text("checked_at").isEmpty {
            Section("Website") {
                if status == "no_website" {
                    Text("This business lists no website, and none could be worked out from its name.").foregroundStyle(.secondary)
                } else if !site.flag("reachable") {
                    Label(site.leadUnreadDetail, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                } else {
                    if !site.text("title").isEmpty { LabeledContent("Title", value: site.text("title")) }
                    if !site.text("platform").isEmpty { LabeledContent("Built with", value: site.text("platform").workspaceLabel) }
                    LabeledContent("Secure (HTTPS)", value: site.flag("https") ? "Yes" : "No")
                    if site.int("pages") > 0 { LabeledContent("Pages read", value: site.int("pages").formatted()) }
                    if !site.strings("signals").isEmpty { LabeledContent("Signals", value: site.strings("signals").map(\.workspaceLabel).joined(separator: ", ")) }
                    if !site.text("email_pattern").isEmpty { LabeledContent("Address shape", value: site.text("email_pattern")) }
                    if site.flag("accepts_all") {
                        Label("Its mail server accepts any address, so worked-out addresses can't be confirmed.", systemImage: "info.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if site.flag("found_website") {
                        Label("The listing had no website; this one was worked out from the business's name.", systemImage: "sparkles")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !site.text("read_via").isEmpty {
                        Text("The site turned a direct visit away, so it was read through \(site.text("read_via").workspaceLabel).")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !site.text("checked_at").isEmpty { LabeledContent("Checked", value: LeadText.date(site.text("checked_at"))) }
            }
        }
    }

    private func peopleSection(_ lead: WorkspaceDocument, path: String, load: WorkspaceLoad) -> some View {
        Section {
            WorkspaceRows(lead.rows("people"), empty: lead.text("enrichment_status") == "none"
                          ? "No people yet. Enrich the business to look for the people its website names."
                          : "No people identified yet.") { person in
                personRow(person, lead: lead, path: "\(path)/people/\(person.recordID)", load: load)
            }
            if canAct {
                NavigationLink {
                    LeadPersonEditor(config: config, path: "\(path)/people", person: nil, hasDomain: !lead.text("domain").isEmpty) { load.reload() }
                } label: { Label("Add person", systemImage: "person.badge.plus") }
                if findPrice.charge != nil { LeadBalanceRow() }
            }
        } header: { Text("People") } footer: {
            if canAct, !lead.text("domain").isEmpty {
                Text("Finding an address: \(findPrice.label()).\(findPrice.reviewable ? "" : " It can't run until the price can be read; pull to refresh the lead finder.")")
            }
        }
    }

    private func personRow(_ person: WorkspaceDocument, lead: WorkspaceDocument, path: String, load: WorkspaceLoad) -> some View {
        let verdict = LeadVerdict.person(person)
        let seniority = LeadText.seniority(person.text("seniority"))
        return DisclosureGroup {
            if !person.text("email").isEmpty {
                LabeledContent("Email") { Text(person.text("email")).textSelection(.enabled) }
                Label(verdict.hint, systemImage: verdict.symbol).font(.footnote).foregroundStyle(verdict.color)
            }
            if !person.text("phone").isEmpty {
                if let tel = LeadLink.phone(person.text("phone")) {
                    LabeledContent("Phone") { Link(person.text("phone"), destination: tel) }
                } else {
                    LabeledContent("Phone") { Text(person.text("phone")).textSelection(.enabled) }
                }
            }
            if !seniority.isEmpty { LabeledContent("Seniority", value: seniority) }
            LabeledContent("Found on", value: LeadText.personSource(person.text("source")))
            if let page = LeadLink.web(person.text("source_url")) {
                Link(destination: page) { Label("Page they were found on", systemImage: "arrow.up.right.square") }
            }
            if let url = LeadLink.web(person.text("linkedin_url")) {
                Link(destination: url) { Label("LinkedIn profile", systemImage: "link") }
            }
            if !person.text("contact_id").isEmpty {
                Label("Already in your contacts", systemImage: "person.crop.circle.badge.checkmark").foregroundStyle(WTheme.positive)
            }
            if canAct {
                NavigationLink("Edit person") {
                    LeadPersonEditor(config: config, path: path, person: person, hasDomain: !lead.text("domain").isEmpty) { load.reload() }
                }
                if !lead.text("domain").isEmpty, person.text("email_status") != "valid" {
                    Button(person.text("email").isEmpty ? "Find address" : "Look for a better address", systemImage: "envelope.badge") { askFind(person) }
                        .disabled(!findPriceFor(person).reviewable || action.busy)
                }
                Button("Remove person", systemImage: "trash", role: .destructive) { removing = person }
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(person.text("name", person.displayTitle)).font(.body.weight(.medium))
                    if !seniority.isEmpty, person.text("seniority") != "staff" {
                        Text(seniority).font(.caption2.weight(.medium)).foregroundStyle(WTheme.accentDeep)
                    }
                }
                let line = [person.text("title"), person.text("email")].filter { !$0.isEmpty }.joined(separator: " · ")
                if !line.isEmpty { Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                if !person.text("email").isEmpty {
                    Label(verdict.label, systemImage: verdict.symbol).font(.caption).foregroundStyle(verdict.color)
                }
            }
        }
    }

    private func setStatus(_ status: LeadStatus) {
        action.run({
            try await env.api.change(.patch, "leads/\(id)", ["status": .string(status.rawValue)])
        }, in: env.session.currentOrgID)
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var leadEmailKey: String { text("email") }
}

extension LeadText {
    static func emailSource(_ source: String, provider: String = "") -> String {
        switch source {
        case "website": "From the website"
        case "search": "From a web search"
        case "": provider.isEmpty ? "" : "From \(provider)"
        default: provider.isEmpty ? "From \(source.workspaceLabel)" : "From \(provider)"
        }
    }

    static func personSource(_ source: String) -> String {
        switch source {
        case "schema": "Its website's structured data"
        case "page": "A team or about page"
        case "imprint": "Its legal notice"
        case "email": "A personal address on its site"
        case "linkedin": "A LinkedIn profile its site links to"
        case "manual": "Added by a teammate"
        default: source.workspaceLabel
        }
    }

    static func seniority(_ raw: String) -> String {
        switch raw {
        case "owner": "Owner"
        case "executive": "Executive"
        case "manager": "Manager"
        case "staff": "Staff"
        default: raw.workspaceLabel
        }
    }
}

/// Adds or edits one person; a new person with no address is a metered search, confirmed and sent under one key.
private struct LeadPersonEditor: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    let path: String
    let person: WorkspaceDocument?
    let hasDomain: Bool
    let saved: () -> Void
    @State private var data: WorkspaceDocument
    @State private var attempt = LeadAttempt()

    init(config: WorkspaceDocument, path: String, person: WorkspaceDocument?, hasDomain: Bool, saved: @escaping () -> Void) {
        self.config = config
        self.path = path
        self.person = person
        self.hasDomain = hasDomain
        self.saved = saved
        _data = State(initialValue: person?.only(Self.keys) ?? [:])
    }

    static let keys = ["name", "first_name", "last_name", "title", "email", "linkedin_url", "phone"]

    private var price: LeadPrice { LeadConfig(config).personEmailPrice }
    private var searches: Bool { person == nil && data.text("email").trimmedField.isEmpty }
    private var metered: Bool { searches && hasDomain }
    private var named: Bool { !data.text("name").trimmedField.isEmpty || !data.text("first_name").trimmedField.isEmpty }

    private var confirmation: String? {
        guard metered else { return nil }
        switch price {
        case .each(let cost): return "Add this person and work out their address? This charges \(LeadMoney.text(cost)) to the workspace balance, refunded when no address is confirmed."
        default: return "Add this person and work out their address at the business's domain? There is no Warmbly charge."
        }
    }

    private var payload: WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for key in Self.keys { out[key] = .string(data.text(key).trimmedField) }
        return out
    }

    var body: some View {
        WorkspaceEditor(person == nil ? "Add person" : "Edit person", valid: named && (!metered || price.reviewable),
                        confirmation: confirmation) {
            if let person {
                var patch: WorkspaceDocument = [:]
                for key in Self.keys where data.text(key) != person.text(key) { patch[key] = .string(data.text(key).trimmedField) }
                guard !patch.isEmpty else { return }
                _ = try await LeadFinderError.translate { try await env.api.change(.patch, path, patch) }
            } else {
                let reviewed = price
                let charged = metered && reviewed.charge != nil
                if metered {
                    let fresh = try await LeadRecheck.config(env.api)
                    try LeadRecheck.same(reviewed, fresh.personEmailPrice, what: "finding an address")
                }
                // One key per exact request, so a retry replays instead of searching and charging twice.
                let prepared = try attempt.prepare(path, payload, owner: env.session.workspaceOwner)
                do {
                    _ = try await env.api.leadSend(prepared)
                } catch {
                    throw attempt.failed(error, charged: charged)
                }
                attempt.succeeded()
            }
            saved()
        } content: {
            LeadAttemptNotice(attempt: $attempt, charged: metered && price.charge != nil)
            Section {
                WorkspaceFields(data: $data, fields: [
                    .init("name", "Full name"), .init("first_name", "First name"), .init("last_name", "Last name"),
                    .init("title", "Job title"), .init("email", "Email", .email), .init("phone", "Phone"), .init("linkedin_url", "LinkedIn", .url)
                ])
            } footer: {
                if searches {
                    if !hasDomain {
                        Text("This business has no website, so type the address; there is no domain to work one out at.")
                    } else {
                        switch price {
                        case .each(let cost): Text("With no email, Warmbly works out an address at the business's domain for \(LeadMoney.text(cost)), refunded when none is confirmed.")
                        case .unknown, .unavailable: Text("With no email, Warmbly would work out an address, but its price can't be read right now. Type the address, or refresh the lead finder and try again.")
                        default: Text("With no email, Warmbly works out an address at the business's domain.")
                        }
                    }
                }
            }
            if metered, price.charge != nil { Section { LeadBalanceRow() } }
        }
    }
}
