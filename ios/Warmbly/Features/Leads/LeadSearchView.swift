import Combine
import SwiftUI
import MapKit

/// One map-area provider search (POST /leads/search), sent only after price and balance are reviewed.
struct LeadSearchView: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    /// Called with the search's first page so the caller can show its results.
    var found: ((WorkspaceDocument) -> Void)?
    @State private var provider: String
    @State private var query = ""
    @State private var category = ""
    @State private var save = false
    @State private var name = ""
    @State private var result: WorkspaceDocument?
    @State private var place = ""
    @State private var placeLabel = ""
    @State private var matches: [WorkspaceDocument] = []
    @State private var searched = false
    @State private var region: MKCoordinateRegion?
    @State private var position: MapCameraPosition = .automatic
    @State private var shape = "bbox"
    @State private var radius = 1500.0
    @State private var points: [CLLocationCoordinate2D] = []
    @State private var attempt = LeadAttempt()
    @State private var action = WorkspaceAction()
    @State private var asked: LeadAsk?
    @State private var showResults = false
    @State private var showHistory = false

    init(config: WorkspaceDocument, found: ((WorkspaceDocument) -> Void)? = nil) {
        self.config = config
        self.found = found
        // A Warmbly-metered or unpriced source is only ever picked by the member.
        _provider = State(initialValue: LeadConfig(config).safeDefaultProvider)
    }

    private var finder: LeadConfig { LeadConfig(config) }
    private var source: WorkspaceDocument { finder.provider(provider) ?? [:] }

    private var requestedArea: WorkspaceDocument? {
        guard let region else { return nil }
        var area: WorkspaceDocument = ["kind": .string(shape)]
        switch shape {
        case "polygon":
            guard points.count >= 3 else { return nil }
            area["polygon"] = .records(points.map(\.leadPoint))
        case "circle":
            area["center"] = .object(region.center.leadPoint)
            area["radius_m"] = .number(Decimal(radius))
        default:
            area["bounds"] = .object(region.searchBounds)
        }
        return area
    }

    /// The area's bounding box, for the provider's size limit.
    private var requestedBounds: WorkspaceDocument? {
        guard let region else { return nil }
        switch shape {
        case "polygon":
            guard let fit = MKCoordinateRegion(fitting: points) else { return nil }
            return MKCoordinateRegion(center: fit.center, span: .init(latitudeDelta: fit.span.latitudeDelta / 1.3, longitudeDelta: fit.span.longitudeDelta / 1.3)).searchBounds
        case "circle":
            let dLat = radius / LeadGeo.earthRadiusM * 180 / .pi
            let dLng = dLat / max(cos(region.center.latitude * .pi / 180), 0.01)
            return MKCoordinateRegion(center: region.center, span: .init(latitudeDelta: dLat * 2, longitudeDelta: dLng * 2)).searchBounds
        default:
            return region.searchBounds
        }
    }

    private var describedArea: String? {
        guard var area = requestedArea, let b = requestedBounds else { return nil }
        area["bounds"] = .object(b)
        return LeadGeo.describe(area)
    }

    /// Why the search can't run yet, in the dashboard's words.
    private var blockedReason: String? {
        if query.trimmedField.isEmpty && category.isEmpty { return "Pick a category or type what to look for." }
        if !source.flag("available") { return "Connect \(source.displayTitle) under Integrations to search with it." }
        if price == .unknown { return "The price of a page from \(source.displayTitle) couldn't be read, so it can't search. Pull to refresh the lead finder or pick another source." }
        if shape == "polygon" && points.count < 3 { return "Add at least three points around the area." }
        guard requestedArea != nil else { return "Move the map to where you want to search." }
        if provider == "osm", let b = requestedBounds, LeadGeo.areaKm2(b) > LeadGeo.osmMaxKm2 {
            return "Zoom in or draw a smaller area. OpenStreetMap searches up to 2,500 km² at a time."
        }
        return nil
    }

    private var body_: WorkspaceDocument? {
        guard let area = requestedArea else { return nil }
        var body: WorkspaceDocument = [
            "provider": .string(provider), "query": .string(query.trimmedField), "category": .string(category),
            "location_label": .string(placeLabel), "area": .object(area), "save": .bool(save),
            "language": .string(Locale.current.language.languageCode?.identifier ?? "en")
        ]
        if save { body["name"] = .string(name.trimmedField) }
        return body
    }

    private var price: LeadPrice { finder.searchPrice(source) }

    /// Everything the confirmation stands for: the exact request and its price.
    private var signature: String? {
        guard let body = body_, let bytes = try? LeadAttempt.encode(body) else { return nil }
        return String(decoding: bytes, as: UTF8.self) + "|" + price.token
    }

    var body: some View {
        Group {
            if env.session.restricted {
                LeadRestrictedNotice()
            } else {
                form
            }
        }
        .navigationTitle("Find businesses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var form: some View {
        Form {
            sourceSection
            whatSection
            placeSearch
            areaControls
            reviewSection
            LeadAttemptNotice(attempt: $attempt, charged: price.charge != nil, inspectTitle: "Check recent searches") { showHistory = true }
            if let result { resultSection(result) }
        }
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog(asked?.message ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button(price.charge.map { "Search for \(LeadMoney.text($0))" } ?? "Search") { submit(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .workspaceAction(action)
        .navigationDestination(isPresented: $showResults) {
            if let search = result?.object("search"), !search.isEmpty { LeadList(config: config, search: search) }
        }
        .navigationDestination(isPresented: $showHistory) { LeadHistory(config: config) }
    }

    private var confirmText: String {
        let what = [query.trimmedField, finder.categoryLabel(category)].filter { !$0.isEmpty }.joined(separator: ", ")
        var text = "Fetch one page of \(what) from \(source.displayTitle)?"
        switch price {
        case .each(let cost): text += " This charges \(LeadMoney.text(cost)) to the workspace balance, refunded if the search fails."
        case .ownKey: text += " Your own \(source.displayTitle) key is billed by \(source.displayTitle); Warmbly charges nothing."
        default: text += " There is no Warmbly charge."
        }
        text += " Matching businesses are saved in the workspace."
        return text
    }

    private var sourceSection: some View {
        Section {
            Picker("Source", selection: $provider) {
                ForEach(finder.providers, id: \.recordID) { p in
                    Text(p.flag("available") ? p.displayTitle : "\(p.displayTitle) (not connected)").tag(p.recordID)
                }
            }
            if !source.isEmpty {
                Text(source.text("description")).font(.footnote).foregroundStyle(.secondary)
                LabeledContent("Price", value: finder.pagePriceText(source))
                LabeledContent("Results", value: "Up to \(source.int("page_size")) a page, \(source.int("max_pages")) page\(source.int("max_pages") == 1 ? "" : "s") at most")
                if !source.strings("fields").isEmpty {
                    LabeledContent("Details", value: source.strings("fields").map(\.workspaceLabel).joined(separator: ", "))
                }
                if !source.flag("available") {
                    Label("Add a \(source.displayTitle) key under Integrations to use this source.", systemImage: "key")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }
        } header: { Text("Source") }
    }

    private var whatSection: some View {
        Section("Businesses") {
            TextField("What are you looking for?", text: $query)
            Picker("Category", selection: $category) {
                Text("Any").tag("")
                ForEach(finder.categoryGroups, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.items, id: \.recordID) { Text($0.text("label")).tag($0.recordID) }
                    }
                }
            }
        }
    }

    private var placeSearch: some View {
        Section("Location") {
            TextField("City, region or street", text: $place)
                .submitLabel(.search)
                .onSubmit(findPlace)
            Button("Find place", systemImage: "location.magnifyingglass", action: findPlace)
                .disabled(place.trimmedField.isEmpty)
            if searched {
                WorkspaceRows(matches, empty: "No places found. Try a nearby city.") { place in
                    Button { locate(place) } label: { WorkspaceRow(place.displayTitle, place.text("detail")) }
                }
            }
        }
    }

    private func findPlace() {
        let term = place.trimmedField
        guard !term.isEmpty else { return }
        var q = ["q": term, "lang": Locale.current.language.languageCode?.identifier ?? "en"]
        if let center = region?.center {
            q["lat"] = String(center.latitude)
            q["lng"] = String(center.longitude)
        }
        action.run({
            matches = try await WorkspaceQuery("leads/geocode", query: q).fetch(env.api).rows
            searched = true
        }, in: env.session.currentOrgID, announce: false)
    }

    private func locate(_ item: WorkspaceDocument) {
        guard let center = item.object("center").coordinate("lat", "lng") else { return }
        let next = MKCoordinateRegion(leadBounds: item.object("bounds"))
            ?? MKCoordinateRegion(center: center, latitudinalMeters: 5000, longitudinalMeters: 5000)
        position = .region(next)
        region = next
        place = item.displayTitle
        placeLabel = item.displayTitle
        points = []
        matches = []
        searched = false
    }

    private var areaControls: some View {
        Section {
            Picker("Search area", selection: $shape) {
                Text("Visible area").tag("bbox")
                Text("Radius").tag("circle")
                Text("Draw").tag("polygon")
            }
            .pickerStyle(.segmented)
            MapReader { proxy in
                Map(position: $position, interactionModes: [.pan, .zoom]) {
                    if shape == "circle", let region {
                        MapCircle(center: region.center, radius: radius)
                            .foregroundStyle(WTheme.accentDeep.opacity(0.2)).stroke(WTheme.accentDeep, lineWidth: 2)
                    } else if shape == "polygon" {
                        if points.count > 2 {
                            MapPolygon(coordinates: points).foregroundStyle(WTheme.accentDeep.opacity(0.2)).stroke(WTheme.accentDeep, lineWidth: 2)
                        } else if points.count == 2 {
                            MapPolyline(coordinates: points).stroke(WTheme.accentDeep, lineWidth: 2)
                        }
                        ForEach(Array(points.enumerated()), id: \.offset) { i, point in
                            Annotation("Point \(i + 1)", coordinate: point) {
                                Circle().fill(WTheme.accentDeep).frame(width: 10, height: 10)
                            }
                        }
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { context in region = context.region }
                .onTapGesture { location in
                    guard shape == "polygon", points.count < 200, let point = proxy.convert(location, from: .local) else { return }
                    points.append(point)
                }
            }
            .frame(height: 340)
            .overlay {
                if shape == "circle" {
                    Image(systemName: "plus").font(.title2.bold()).foregroundStyle(.primary).allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityLabel("Search area map")
            if shape == "circle" {
                LabeledContent("Radius", value: radius >= 1000 ? "\((radius / 1000).formatted(.number.precision(.fractionLength(1)))) km" : "\(Int(radius)) m")
                Slider(value: $radius, in: 50...50000, step: 50) { Text("Radius") }
            } else if shape == "polygon" {
                Button("Add point at map center (\(points.count) of 200)") {
                    if let region { points.append(region.center) }
                }
                .disabled(region == nil || points.count >= 200)
                if !points.isEmpty {
                    Button("Undo last point") { _ = points.popLast() }
                    Button("Start over", role: .destructive) { points = [] }
                }
            }
            if let described = describedArea {
                LabeledContent("Area", value: described)
            }
        } header: {
            Text("Area")
        } footer: {
            Text(shape == "polygon" ? "Tap the map at each corner, or pan and add the center, with at least three points around the area."
                 : shape == "circle" ? "The circle is centred on the map. Pan to move it." : "Pan and pinch the map to the area to search.")
        }
    }

    private var reviewSection: some View {
        Section {
            Toggle("Save this search", isOn: $save)
            if save { TextField("Search name", text: $name) }
            LabeledContent("This search", value: price.label("a page"))
            if price.charge != nil { LeadBalanceRow() }
            Button {
                ask()
            } label: {
                Label("Search this area", systemImage: "magnifyingglass").frame(maxWidth: .infinity)
            }
            .disabled(blockedReason != nil)
            if let blockedReason {
                Text(blockedReason).font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Saved searches stay in the list of searches. Every search keeps the businesses it found.")
        }
    }

    private func resultSection(_ result: WorkspaceDocument) -> some View {
        let search = result.object("search")
        return Section("Last search") {
            if result.int("found") == 0 {
                Text(result.int("outside_area") > 0
                     ? "Nothing found in this area; \(result.int("outside_area")) results fell just outside it."
                     : "Nothing found in this area. Try a wider area or another category.")
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Found", value: result.int("found").formatted())
            }
            if result.int("outside_area") > 0, result.int("found") > 0 {
                LabeledContent("Just outside the area", value: result.int("outside_area").formatted())
            }
            LabeledContent("Charged", value: LeadMoney.charged(result))
            if search.flag("has_more") { Text("More results are available from the results list.").font(.footnote).foregroundStyle(.secondary) }
            Button("View results") { showResults = true }
        }
    }

    private func ask() {
        guard env.session.canAct(.manageContacts) else {
            action.error = "Your role no longer lets you search for businesses."
            return
        }
        guard blockedReason == nil, let body = body_, let signature else { return }
        if attempt.needsConsent("leads/search", body, owner: env.session.workspaceOwner) {
            action.error = LeadAttempt.consentMessage
            return
        }
        asked = LeadAsk(owner: env.session.workspaceOwner, signature: signature, message: confirmText)
    }

    private func submit(_ ask: LeadAsk) {
        // A changed area, filter, source, price, role or member never inherits the confirmation.
        guard ask.owner == env.session.workspaceOwner, ask.signature == signature, env.session.canAct(.manageContacts),
              blockedReason == nil, let body = body_ else {
            action.error = LeadAsk.changed
            return
        }
        let reviewed = price
        let providerID = provider
        action.run({
            let fresh = try await LeadRecheck.config(env.api)
            try LeadRecheck.same(reviewed, fresh.searchPrice(fresh.provider(providerID) ?? [:]), what: "a page from this source")
            let prepared = try attempt.prepare("leads/search", body, owner: env.session.workspaceOwner)
            let value: WorkspaceValue
            do {
                value = try await env.api.leadSend(prepared)
            } catch {
                throw attempt.failed(error, charged: reviewed.charge != nil)
            }
            attempt.succeeded()
            result = value.record
            found?(value.record)
            if value.record.int("found") > 0 { showResults = true }
        }, in: env.session.currentOrgID)
    }
}

extension LeadConfig {
    struct CategoryGroup {
        let name: String
        let items: [WorkspaceDocument]
    }

    var categoryGroups: [CategoryGroup] {
        var order: [String] = []
        var groups: [String: [WorkspaceDocument]] = [:]
        for c in raw.rows("categories") {
            let g = c.text("group", "Other")
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(c)
        }
        return order.map { CategoryGroup(name: $0, items: groups[$0] ?? []) }
    }

    func categoryLabel(_ id: String) -> String {
        raw.rows("categories").first { $0.recordID == id }?.text("label") ?? ""
    }
}

/// Pins for every lead matching the list's filter, tied to the list's selection.
struct LeadResultsMap: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    let filter: WorkspaceDocument
    /// The search whose area is drawn, when the list belongs to one.
    var area: WorkspaceDocument = [:]
    @Binding var region: MKCoordinateRegion?
    @Binding var pick: LeadPick
    var selecting: Bool
    var openLead: (String) -> Void
    @State private var load = WorkspaceLoad()
    @State private var pinned: String?
    @State private var position: MapCameraPosition = .automatic
    @State private var fitted = false
    @State private var status = WorkspaceAction()
    @State private var reading: Task<Void, Never>?

    private var query: WorkspaceQuery { .init("leads/points", search: ["filter": .object(filter)]) }
    private var owner: WorkspaceOwner? { env.session.workspaceOwner }
    /// The points on screen, only when they were read for this member and workspace.
    private var shown: WorkspacePage? { owner != nil && load.shows(owner) ? load.page : nil }

    var body: some View {
        Section {
            if let message = load.issueLine {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(load.isStale ? WTheme.warning : WTheme.negative)
                Button("Try again") { reread() }.disabled(load.loading)
            }
            map
                .frame(height: 420)
                .listRowInsets(EdgeInsets())
            if let page = shown {
                if page.rows.isEmpty {
                    Text("No businesses match these filters.").foregroundStyle(.secondary)
                } else if page.rows.allSatisfy({ $0.coordinate() == nil }) {
                    Text("None of these businesses has a place on the map. Use the list instead.").foregroundStyle(.secondary)
                }
                if page.root.flag("truncated") {
                    Label("The map shows the first \(page.rows.count.formatted()) businesses. Narrow the filters or use the list to see the rest.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                if let lead = page.rows.first(where: { $0.recordID == pinned }) {
                    pinCard(lead)
                } else if !page.rows.isEmpty {
                    Text("Tap a pin to see the business.").foregroundStyle(.secondary)
                }
            }
        } header: {
            if let page = shown { Text("\(page.rows.count.formatted()) on the map") }
        } footer: {
            legend
        }
        .task(id: Key(query: query, revision: load.revision, owner: owner)) {
            reading?.cancel()
            guard let owner else { return load.reset() }
            await load.fetch(env.api, query, owner: owner)
            // Only the load that is still current moves the camera; a superseded one leaves it alone.
            if !Task.isCancelled, load.shows(owner), load.issue == nil { fit() }
        }
        // Another filter or owner never keeps the last one's pinned business on screen.
        .onChange(of: Key(query: query, revision: 0, owner: owner)) { pinned = nil }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in reread() }
        .onDisappear { reading?.cancel() }
        .workspaceAction(status)
    }

    private struct Key: Equatable {
        let query: WorkspaceQuery
        let revision: Int
        let owner: WorkspaceOwner?
    }

    private var rows: [WorkspaceDocument] { shown?.rows ?? [] }

    /// One follow-up read at a time, bound to the member and workspace open now.
    private func reread() {
        reading?.cancel()
        guard let owner else { return }
        reading = Task { await load.retry(env.api, query, owner: owner) }
    }

    private var map: some View {
        Map(position: $position, selection: $pinned) {
            areaOverlay
            ForEach(rows, id: \.recordID) { lead in
                if let point = lead.coordinate() {
                    let chosen = pick.all || pick.ids.contains(lead.recordID)
                    Marker(lead.displayTitle, systemImage: chosen && selecting ? "checkmark" : LeadStatus.of(lead).symbol, coordinate: point)
                        .tint(lead.flag("in_contacts") ? WTheme.positive : LeadStatus.of(lead).color)
                        .tag(lead.recordID)
                }
            }
        }
        .mapControls {
            MapCompass()
            MapScaleView()
        }
        .onMapCameraChange(frequency: .onEnd) { context in region = context.region }
        .overlay(alignment: .topTrailing) {
            Button {
                fitted = false
                fit()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").padding(10)
            }
            .glassEffect(in: Circle())
            .padding(10)
            .accessibilityLabel("Fit every business")
            .disabled(rows.isEmpty && area.isEmpty)
        }
    }

    private var areaShape: [CLLocationCoordinate2D] {
        switch area.text("kind") {
        case "polygon":
            return area.rows("polygon").compactMap { $0.coordinate("lat", "lng") }
        case "bbox":
            let b = area.object("bounds")
            guard let ne = b.coordinate("north", "east"), let sw = b.coordinate("south", "west") else { return [] }
            return [ne, .init(latitude: ne.latitude, longitude: sw.longitude), sw, .init(latitude: sw.latitude, longitude: ne.longitude)]
        default:
            return []
        }
    }

    @MapContentBuilder private var areaOverlay: some MapContent {
        if area.text("kind") == "circle", let c = area.object("center").coordinate("lat", "lng"), let r = Double(area.text("radius_m")) {
            MapCircle(center: c, radius: r).foregroundStyle(WTheme.accentDeep.opacity(0.08)).stroke(WTheme.accentDeep, lineWidth: 1.5)
        } else if areaShape.count > 2 {
            MapPolygon(coordinates: areaShape).foregroundStyle(WTheme.accentDeep.opacity(0.08)).stroke(WTheme.accentDeep, lineWidth: 1.5)
        }
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach(LeadStatus.allCases) { s in
                Label(s.label, systemImage: "circle.fill").foregroundStyle(s.color)
            }
            Label("In contacts", systemImage: "circle.fill").foregroundStyle(WTheme.positive)
        }
        .font(.caption2)
        .labelStyle(.titleAndIcon)
    }

    private func fit() {
        guard !fitted else { return }
        let pts = rows.compactMap { $0.coordinate() }
        if let r = MKCoordinateRegion(fitting: pts) {
            position = .region(r)
            fitted = true
        } else if let r = MKCoordinateRegion(leadBounds: area.object("bounds")) {
            position = .region(r)
            fitted = true
        }
    }

    private func pinCard(_ lead: WorkspaceDocument) -> some View {
        let id = lead.recordID
        let chosen = pick.all || pick.ids.contains(id)
        return Group {
            Button { openLead(id) } label: {
                HStack {
                    WorkspaceRow(lead.displayTitle, [lead.text("category"), LeadStatus.of(lead).label].filter { !$0.isEmpty }.joined(separator: " · "),
                                 symbol: lead.flag("in_contacts") ? "person.crop.circle.badge.checkmark" : "building.2",
                                 color: LeadStatus.of(lead).color, value: "Score \(lead.int("score"))")
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            HStack(spacing: 14) {
                reach("envelope", lead.flag("has_email"), "Email")
                reach("globe", lead.flag("has_website"), "Website")
                reach("phone", lead.flag("has_phone"), "Phone")
                if let rating = Double(lead.text("rating")) {
                    Label("\(rating.formatted(.number.precision(.fractionLength(1)))) (\(lead.int("review_count")))", systemImage: "star.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if selecting {
                Button(chosen ? "Leave out of the selection" : "Add to the selection", systemImage: chosen ? "minus.circle" : "plus.circle") {
                    pick.toggle(id, loaded: rows.map(\.recordID), total: rows.count)
                }
                .disabled(pick.all)
            } else if env.session.canAct(.manageContacts), load.issue == nil {
                Menu {
                    ForEach(LeadStatus.allCases) { s in
                        Button(s.label, systemImage: s.symbol) { setStatus(id, s) }.disabled(LeadStatus.of(lead) == s)
                    }
                } label: {
                    Label("Status: \(LeadStatus.of(lead).label)", systemImage: "tag")
                }
            }
        }
    }

    private func reach(_ symbol: String, _ has: Bool, _ label: String) -> some View {
        Image(systemName: has ? symbol + ".fill" : symbol)
            .foregroundStyle(has ? WTheme.accentDeep : WTheme.inkTertiary)
            .accessibilityLabel(has ? "Has \(label.lowercased())" : "No \(label.lowercased())")
    }

    private func setStatus(_ id: String, _ s: LeadStatus) {
        status.run({
            try await env.api.change(.patch, "leads/\(id)", ["status": .string(s.rawValue)])
        }, in: env.session.currentOrgID)
    }
}
