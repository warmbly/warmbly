import SwiftUI
import UIKit

/// The member, workspace, access and server a read was made for; a result read under another is dropped.
enum IntegrationScope {
    @MainActor static func current(_ session: SessionStore) -> String {
        APIClient.originKey() + "|" + session.shellIdentity
    }
}

/// One entry in the Integrations directory: a built-in integration or a listed community app, as `store/model.ts` has it.
enum IntegrationStoreItem: Identifiable {
    case builtin(WorkspaceDocument)
    case community(WorkspaceDocument)

    var id: String {
        switch self {
        case let .builtin(entry): "b:" + entry.text("provider")
        case let .community(app): "c:" + app.text("slug")
        }
    }

    var document: WorkspaceDocument {
        switch self {
        case let .builtin(entry): entry
        case let .community(app): app
        }
    }

    var isBuiltin: Bool {
        switch self {
        case .builtin: true
        case .community: false
        }
    }
    var name: String { document.text("name") }
    var tagline: String { document.text("tagline") }
    var category: String { document.text("category", "other") }
    var developer: String { isBuiltin ? "Warmbly" : document.text("developer", "Community developer") }
    var featured: Bool { !isBuiltin && document.text("status") == "featured" }
    /// A community app installs through the OAuth consent screen.
    var method: IntegrationStoreFilters.Method {
        isBuiltin ? IntegrationStoreFilters.Method(rawValue: document.text("auth_method")) ?? .apiKey : .oauth
    }
    /// An OAuth provider whose credentials this server lacks reads as coming soon.
    var comingSoon: Bool { isBuiltin && document.text("auth_method") == "oauth" && !document.flag("configured") }
    var installs: Int { isBuiltin ? 0 : document.int("installs") }
    var publishedAt: Date? { isBuiltin ? nil : IntegrationSlackMyLinkSection.date(document.text("published_at")) }

    /// Official integrations rank by instance usage, then community apps by their installs.
    var popularity: Int {
        isBuiltin ? 1_000_000 - document.int("rank", 999) : document.int("installs")
    }

    fileprivate var haystack: (name: String, tagline: String, category: String, body: String, maker: String) {
        let body = isBuiltin
            ? document.strings("highlights").joined(separator: " ") + " " + document.text("provider")
            : document.text("description") + " " + document.text("slug")
        return (name.lowercased(), tagline.lowercased(),
                (category + " " + IntegrationProviders.categoryName(category)).lowercased(),
                body.lowercased(), developer.lowercased())
    }
}

/// What the directory is narrowed and ordered by; the default reads as a plain catalog.
struct IntegrationStoreFilters: Equatable {
    enum Sort: String, CaseIterable, Identifiable {
        case relevance, popular, installs, newest, name, nameDescending
        var id: String { rawValue }
        var title: String {
            switch self {
            case .relevance: "Best match"
            case .popular: "Most popular"
            case .installs: "Most installed"
            case .newest: "Newest"
            case .name: "Name, A to Z"
            case .nameDescending: "Name, Z to A"
            }
        }
    }

    enum Kind: String, CaseIterable, Identifiable {
        case all, official, community
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "Both"
            case .official: "Official"
            case .community: "Community"
            }
        }
    }

    enum Status: String, CaseIterable, Identifiable {
        case all, connected, available
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "Any"
            case .connected: "Connected"
            case .available: "Available"
            }
        }
    }

    enum Method: String, CaseIterable, Identifiable {
        case oauth
        case apiKey = "api_key"
        case webhook
        var id: String { rawValue }
        var title: String {
            switch self {
            case .oauth: "One-click sign in"
            case .apiKey: "API key"
            case .webhook: "Webhook URL"
            }
        }
    }

    /// Nil follows the search: best match while searching, most popular otherwise.
    var sort: Sort?
    var categories: Set<String> = []
    var kind: Kind = .all
    var status: Status = .all
    var methods: Set<Method> = []
    var featured = false
    var hideComingSoon = false

    func effectiveSort(searching: Bool) -> Sort {
        if let sort { return sort == .relevance && !searching ? .popular : sort }
        return searching ? .relevance : .popular
    }

    /// Filters other than the sort; a scope fixed by the screen is not counted.
    func activeCount(fixedKind: Kind?) -> Int {
        var n = categories.count + methods.count
        if fixedKind == nil, kind != .all { n += 1 }
        if status != .all { n += 1 }
        if featured { n += 1 }
        if hideComingSoon { n += 1 }
        return n
    }

    /// Clears every filter but keeps a scope the screen fixed.
    func reset(keeping fixedKind: Kind?) -> Self {
        var fresh = Self()
        if let fixedKind { fresh.kind = fixedKind }
        return fresh
    }

    /// Groups by category only while browsing in the default order.
    func grouped(searching: Bool) -> Bool {
        !searching && sort == nil && categories.count != 1
    }
}

/// Search, filter and sort over the directory, matching `applyFilters` on the dashboard.
enum IntegrationStoreSearch {
    /// Everyday words that mean a category, so "chat" finds Slack and "calendar" finds meetings.
    static let synonyms: [String: String] = [
        "crm": "crm", "pipeline": "crm", "deals": "crm", "sales": "crm",
        "chat": "notifications", "alert": "notifications", "alerts": "notifications", "notify": "notifications", "message": "notifications",
        "zap": "automation", "workflow": "automation", "workflows": "automation", "nocode": "automation",
        "calendar": "meetings", "booking": "meetings", "schedule": "meetings", "call": "meetings", "calls": "meetings",
        "verify": "verification", "validate": "verification", "bounce": "verification", "bounces": "verification",
        "enrich": "data", "enrichment": "data", "export": "data", "sheets": "data",
        "gpt": "ai", "llm": "ai", "assistant": "ai"
    ]

    static func words(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Relevance of an item; 0 means no match. Every word has to land somewhere, and a word in the name counts most.
    static func score(_ item: IntegrationStoreItem, _ query: String) -> Int {
        let terms = words(query)
        guard !terms.isEmpty else { return 1 }
        let h = item.haystack
        let nameParts = h.name.split { !($0.isLetter || $0.isNumber) }
        var total = 0
        for word in terms {
            var best = 0
            if h.name.hasPrefix(word) { best = 10 }
            else if nameParts.contains(where: { $0.hasPrefix(word) }) { best = 8 }
            else if h.name.contains(word) { best = 6 }
            else if h.category.contains(word) || synonyms[word] == item.category { best = 5 }
            else if h.tagline.contains(word) { best = 4 }
            else if h.body.contains(word) || h.maker.contains(word) { best = 2 }
            if best == 0 { return 0 }
            total += best
        }
        if h.name == query.trimmedField.lowercased() { total += 20 }
        return total
    }

    static func apply(_ items: [IntegrationStoreItem], query: String, filters f: IntegrationStoreFilters,
                      connected: (IntegrationStoreItem) -> Bool) -> [IntegrationStoreItem] {
        let searching = !query.trimmedField.isEmpty
        var scored: [(IntegrationStoreItem, Int)] = items.map { ($0, score($0, query)) }.filter { $0.1 > 0 }
        scored = scored.filter { pair in
            let item = pair.0
            if !f.categories.isEmpty, !f.categories.contains(item.category) { return false }
            if f.kind == .official, !item.isBuiltin { return false }
            if f.kind == .community, item.isBuiltin { return false }
            if f.status == .connected, !connected(item) { return false }
            if f.status == .available, connected(item) { return false }
            if !f.methods.isEmpty, !f.methods.contains(item.method) { return false }
            if f.featured, !item.featured { return false }
            if f.hideComingSoon, item.comingSoon { return false }
            return true
        }
        let byName: (IntegrationStoreItem, IntegrationStoreItem) -> Bool = {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let byPopularity: (IntegrationStoreItem, IntegrationStoreItem) -> Bool = {
            $0.popularity != $1.popularity ? $0.popularity > $1.popularity : byName($0, $1)
        }
        switch f.effectiveSort(searching: searching) {
        case .relevance:
            return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : byPopularity($0.0, $1.0) }.map(\.0)
        case .popular:
            return scored.map(\.0).sorted(by: byPopularity)
        case .installs:
            return scored.map(\.0).sorted {
                let a = $0.isBuiltin ? -1 : $0.installs, b = $1.isBuiltin ? -1 : $1.installs
                return a != b ? a > b : byPopularity($0, $1)
            }
        case .newest:
            return scored.map(\.0).sorted {
                let a = $0.publishedAt ?? .distantPast, b = $1.publishedAt ?? .distantPast
                return a != b ? a > b : byPopularity($0, $1)
            }
        case .name:
            return scored.map(\.0).sorted(by: byName)
        case .nameDescending:
            return scored.map(\.0).sorted { byName($1, $0) }
        }
    }
}

/// Listed community apps, read at the server's 200-row page maximum; a server without the directory reads as unsupported.
@MainActor @Observable
final class IntegrationCommunityFeed {
    enum Availability { case unknown, available, unsupported }

    private(set) var apps: [WorkspaceDocument] = []
    private(set) var availability: Availability = .unknown
    private(set) var loading = false
    private(set) var issue: String?
    /// More apps exist than were read; matching and sorting cover only what is shown.
    private(set) var partial = false
    private var scope: String?
    private var generation = 0

    static let pageSize = 200
    /// Keeps one read bounded on an unusually large directory.
    static let maxPages = 10

    var loaded: Bool { availability != .unknown }

    func load(_ api: APIClient, scope: String) async {
        if scope != self.scope {
            apps = []; availability = .unknown; partial = false; self.scope = scope
        }
        generation += 1
        let mine = generation
        loading = true
        issue = nil
        defer { if mine == generation { loading = false } }
        var rows: [WorkspaceDocument] = []
        var cursor: String?
        var more = false
        do {
            for _ in 0..<Self.maxPages {
                let page = try await WorkspaceQuery("integrations/community", query: ["limit": "\(Self.pageSize)"]).fetch(api, cursor: cursor)
                try Task.checkCancellation()
                guard mine == generation, scope == self.scope else { return }
                rows += page.rows
                if page.incomplete { more = true; break }
                guard !page.next.isEmpty else { more = false; break }
                cursor = page.next
                more = true
            }
            var seen = Set<String>()
            apps = rows.filter { IntegrationListingLink.validSlug($0.text("slug")) && seen.insert($0.text("slug")).inserted }
            partial = more
            availability = .available
        } catch is CancellationError {
            return
        } catch let error as APIError {
            guard mine == generation, scope == self.scope else { return }
            if case let .server(status, _) = error, status == 404 || status == 405 {
                apps = []; partial = false; availability = .unsupported
            } else {
                issue = error.localizedDescription
            }
        } catch {
            guard mine == generation, scope == self.scope else { return }
            issue = error.localizedDescription
        }
    }
}

/// A community listing's address on this server's dashboard, built only from the address the server publishes.
enum IntegrationListingLink {
    /// The server's listing link shape, checked exactly as the native route checks it (no "--").
    nonisolated static func validSlug(_ raw: String) -> Bool {
        AppLinkParser.listingSlug(raw) != nil
    }

    /// `<app_url>/app/integrations/apps/<slug>`; nil when the server publishes no dashboard or the server changed since.
    @MainActor static func shareURL(_ api: APIClient, slug: String) async -> URL? {
        guard validSlug(slug), let base = try? await PastedToken.linkBase(api), base.current, let root = base.url,
              var parts = URLComponents(url: root, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.host?.isEmpty == false
        else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        parts.path = path + "/app/integrations/apps/" + slug
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// An https address with a host and no user info, the only kind handed to the system.
    nonisolated static func https(_ raw: String) -> URL? {
        guard let parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, let url = parts.url
        else { return nil }
        return url
    }
}

/// Copies or shares a listing's dashboard link, once the server has said where its dashboard lives.
struct IntegrationListingShare: View {
    @Environment(AppEnvironment.self) private var env
    let slug: String
    let name: String
    @State private var link: (key: String, url: URL?)?
    @State private var attempt = 0
    @State private var copied = false

    private var key: String { IntegrationScope.current(env.session) + "|" + slug }

    var body: some View {
        // One stable row carries the loader, so it runs once per scope, slug and retry.
        VStack(alignment: .leading, spacing: 8) {
            if let link, link.key == key {
                if let url = link.url {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { actions(url) }
                        VStack(alignment: .leading, spacing: 12) { actions(url) }
                    }
                } else {
                    Text("This server doesn't publish its dashboard address, or it couldn't be read, so there's no link to share from here.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Check again", systemImage: "arrow.clockwise") { attempt += 1 }
                        .buttonStyle(.borderless)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking the listing link…").font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: key + "|\(attempt)") {
            let scope = key
            link = nil; copied = false
            let found = await IntegrationListingLink.shareURL(env.api, slug: slug)
            guard !Task.isCancelled, scope == key else { return }
            link = (scope, found)
        }
    }

    @ViewBuilder private func actions(_ url: URL) -> some View {
        ShareLink(item: url, subject: Text(name), message: Text("\(name) on Warmbly")) {
            Label("Share link", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.borderless)
        Button(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc") {
            // Copies only the link read for the scope and slug on screen.
            guard link?.key == key, link?.url == url else { return }
            UIPasteboard.general.url = url
            copied = true
        }
        .buttonStyle(.borderless)
    }
}

/// A community app's mark: a tinted initial. Uploaded logos are third-party addresses and are not fetched.
struct IntegrationCommunityGlyph: View {
    let name: String
    var size: CGFloat = 34

    private static let tints: [Color] = [WTheme.accentDeep, WTheme.special, WTheme.positive, WTheme.warning, WTheme.negative, WTheme.inkSecondary]

    var body: some View {
        let letter = name.trimmedField.first.map { String($0).uppercased() } ?? "?"
        let tint = Self.tints[Int(letter.unicodeScalars.first?.value ?? 0) % Self.tints.count]
        Text(letter)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}
