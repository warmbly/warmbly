import Foundation
import Observation

/// A unibox composer body (plain, or HTML plus plain alternative), mirroring the web's `composerBody.ts` so drafts round-trip.
struct ComposerBody: Equatable, Sendable {
    /// The text/plain part. In HTML mode with `sync` on it follows the HTML.
    var plain: String
    /// The text/html part; nil while the body is plain text only.
    var html: String?
    /// The plain part is generated from the HTML and follows every edit.
    var sync: Bool

    /// The plain composer's cap, in UTF-16 units as the dashboard's textarea counts them.
    static let plainLimit = 4000
    /// The drafts endpoint's cap on each part, in UTF-8 bytes.
    static let partByteLimit = 100_000
    /// The drafts endpoint's cap on the subject, in UTF-8 bytes.
    static let subjectByteLimit = 1000

    init(plain: String = "", html: String? = nil, sync: Bool = false) {
        self.plain = plain
        self.html = html
        self.sync = sync
    }

    /// A stored body: HTML mode when it has HTML, synced when the text matches it.
    @MainActor
    static func restore(plain: String?, html: String?) -> ComposerBody {
        let plain = plain ?? ""
        guard let html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ComposerBody(plain: plain)
        }
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        return ComposerBody(plain: plain, html: html, sync: trimmed.isEmpty || trimmed == EmailPlainText.outreach(html: html))
    }

    var isHTML: Bool { html != nil }

    /// Whether the reader would see anything: in HTML mode the HTML alone decides.
    @MainActor
    var hasContent: Bool {
        guard let html else { return !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return Self.htmlHasContent(html)
    }

    /// Characters in the plain composer, counted as the dashboard counts them.
    var plainLength: Int { plain.utf16.count }

    /// A plain body over the composer's cap. It is kept whole and still autosaves; only sending waits.
    var overPlainLimit: Bool { html == nil && plainLength > Self.plainLimit }

    /// Over what the drafts endpoint stores, in either mode.
    var tooLong: Bool {
        html.map { $0.utf8.count > Self.partByteLimit } == true || plain.utf8.count > Self.partByteLimit
    }

    /// Anything that stops a send: the plain cap or the stored-part cap.
    var blocksSend: Bool { overPlainLimit || tooLong }

    /// What to do about an over-long body, or nil when it fits.
    var limitProblem: String? {
        if tooLong {
            return "This message is over 100 KB, the most a draft or send can carry. Shorten it to send or save it."
        }
        if overPlainLimit {
            let over = plainLength - Self.plainLimit
            return "Plain text is limited to \(Self.plainLimit.formatted()) characters. Shorten it by \(over.formatted()), or turn on formatting, which allows up to 100 KB."
        }
        return nil
    }

    /// "1,204 / 4,000" in plain mode, a size in HTML mode.
    var sizeLabel: String {
        guard let html else { return "\(plainLength.formatted()) / \(Self.plainLimit.formatted())" }
        return "\(Self.kilobytes(html.utf8.count)) / \(Self.partByteLimit / 1000) KB"
    }

    /// The size label read aloud.
    var sizeAccessibilityLabel: String {
        guard let html else {
            return overPlainLimit
                ? "\(plainLength - Self.plainLimit) characters over the \(Self.plainLimit) character limit"
                : "\(plainLength) of \(Self.plainLimit) characters"
        }
        return "\(Self.kilobytes(html.utf8.count)) of \(Self.partByteLimit / 1000) kilobytes"
    }

    /// Bytes as kilobytes with one decimal, the unit the drafts endpoint is capped in.
    static func kilobytes(_ bytes: Int) -> String {
        (Double(bytes) / 1000).formatted(.number.precision(.fractionLength(1)))
    }

    @MainActor
    static func htmlHasContent(_ html: String) -> Bool {
        html.range(of: "<img\\b", options: [.regularExpression, .caseInsensitive]) != nil
            || !EmailPlainText.outreach(html: html).isEmpty
    }

    // MARK: Mode

    /// Switches a plain body to HTML, keeping what was typed.
    func toHTML() -> ComposerBody {
        guard html == nil else { return self }
        return ComposerBody(plain: plain, html: Self.html(fromPlain: plain), sync: true)
    }

    /// Drops the HTML; the plain-text alternative becomes the body, whole, even past the plain cap.
    @MainActor
    func toPlain() -> ComposerBody {
        guard let html else { return self }
        return ComposerBody(plain: sync ? EmailPlainText.outreach(html: html) : plain)
    }

    // MARK: Edits

    /// Appends text (a booking link, a plain template, an AI draft) in whichever mode is on. Nothing is cut.
    @MainActor
    func appending(_ text: String) -> ComposerBody {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        guard let html else {
            return ComposerBody(plain: Self.joinPlain(plain, text))
        }
        let next = Self.joinHTML(html, Self.html(fromPlain: text))
        return ComposerBody(plain: sync ? EmailPlainText.outreach(html: next) : Self.joinPlain(plain, text), html: next, sync: sync)
    }

    /// Applies a saved template, carrying its HTML verbatim and its own plain text as the alternative.
    @MainActor
    func applying(templateHTML: String?, templatePlain: String?) -> ComposerBody {
        let tHTML = templateHTML ?? ""
        let tPlain = templatePlain ?? ""
        guard Self.htmlHasContent(tHTML) else { return appending(tPlain) }
        if !hasContent {
            return tPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ComposerBody(plain: EmailPlainText.outreach(html: tHTML), html: tHTML, sync: true)
                : ComposerBody(plain: tPlain, html: tHTML, sync: false)
        }
        let next = Self.joinHTML(html ?? Self.html(fromPlain: plain), tHTML)
        let synced = tPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (html == nil || sync)
        let alt = tPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? EmailPlainText.outreach(html: tHTML) : tPlain
        return ComposerBody(plain: synced ? EmailPlainText.outreach(html: next) : Self.joinPlain(plain, alt), html: next, sync: synced)
    }

    /// The two parts a send carries. A synced text part is left to the server's renderer.
    var outgoing: (plain: String, html: String) {
        guard let html else {
            let text = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text, Self.html(fromPlain: text))
        }
        return (sync ? "" : plain.trimmingCharacters(in: .whitespacesAndNewlines), html)
    }

    // MARK: Conversion

    /// Plain text as email HTML: escaped, runs of spaces kept, links made live, newlines as breaks.
    static func html(fromPlain text: String) -> String {
        guard !text.isEmpty else { return "" }
        var escaped = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "  ", with: "&nbsp; ")
        escaped = linkify(escaped)
        return escaped.replacingOccurrences(of: "\n", with: "<br />")
    }

    private static func linkify(_ escaped: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "https?://[^\\s<]+[^\\s<.,;:!?)\\]'\"]", options: [.caseInsensitive]) else {
            return escaped
        }
        let range = NSRange(escaped.startIndex..., in: escaped)
        return regex.stringByReplacingMatches(in: escaped, range: range, withTemplate: "<a href=\"$0\">$0</a>")
    }

    private static func joinPlain(_ a: String, _ b: String) -> String {
        a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? b : a.trimmingTrailingWhitespace + "\n\n" + b
    }

    @MainActor
    private static func joinHTML(_ a: String, _ b: String) -> String {
        htmlHasContent(a) ? a.trimmingTrailingWhitespace + "<br /><br />" + b : b
    }
}

private extension String {
    var trimmingTrailingWhitespace: String {
        var copy = self
        while let last = copy.last, last.isWhitespace { copy.removeLast() }
        return copy
    }
}


// MARK: - Email address

enum ComposeEmailAddress {
    /// A single bare address: one `@`, a dotted domain, nothing a recipient field or a query would split or wrap.
    static func isValid(_ value: String) -> Bool {
        guard value.utf8.count <= 254,
              value.range(of: "^[^\\s@<>,;\"()]+@[^\\s@<>,;\"()]+\\.[^\\s@<>,;\"().]{2,}$", options: .regularExpression) != nil
        else { return false }
        return !value.hasPrefix(".") && !value.contains("..")
    }
}

// MARK: - Booking link

/// One connected Calendly or Cal.com scheduling page, as the web's `bookingURL` reads it from a connection.
struct BookingTarget: Identifiable, Equatable, Sendable {
    /// The connection id.
    var id: String
    /// `calendly` or `cal_com`.
    var provider: String
    /// The connection's own label, when it says more than the provider name.
    var label: String?
    /// The configured page: HTTPS, with a host and no login data.
    var url: URL

    var providerName: String { provider == "cal_com" ? "Cal.com" : "Calendly" }

    /// "Calendly · Sales" when the connection carries a distinct label.
    var title: String { label.map { "\(providerName) · \($0)" } ?? providerName }

    var host: String { url.host() ?? "" }

    /// A connected or degraded scheduling connection with a well-formed stored link; nil for anything else.
    static func parse(_ conn: WorkspaceDocument) -> BookingTarget? {
        let provider = conn.text("provider")
        guard provider == "calendly" || provider == "cal_com" else { return nil }
        let status = conn.text("status")
        guard status == "connected" || status == "degraded" else { return nil }
        let fromConfig = conn.object("config_capabilities").text("scheduling_url")
        let fromDisplay = conn.object("display_fields").text("scheduling_url")
        let raw = (fromConfig.isEmpty ? fromDisplay : fromConfig).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = validated(raw), !conn.recordID.isEmpty else { return nil }
        let label = conn.text("label").trimmingCharacters(in: .whitespacesAndNewlines)
        let distinct = !label.isEmpty && label.lowercased() != provider && label.lowercased() != (provider == "cal_com" ? "cal.com" : "calendly")
        return BookingTarget(id: conn.recordID, provider: provider, label: distinct ? label : nil, url: url)
    }

    /// Only an absolute HTTPS link with a host and no user or password is offered or opened.
    static func validated(_ raw: String) -> URL? {
        guard !raw.isEmpty, let parts = URLComponents(string: raw),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              let url = parts.url
        else { return nil }
        return url
    }

    /// Every target in the connections envelope (`{"connections": [...]}`), in the server's order.
    static func targets(_ doc: WorkspaceDocument) -> [BookingTarget] {
        doc.rows("connections").compactMap(parse)
    }

    /// Prefills `email`, `name` and `utm_content` as Calendly and Cal.com read them, replacing those keys and keeping everything else.
    func prefilled(email: String?, name: String? = nil, contactID: String? = nil) -> URL {
        var set: [(String, String)] = []
        if let email = email.map(UniboxAddress.bare), ComposeEmailAddress.isValid(email) { set.append(("email", email)) }
        if let name = name.flatMap(Self.cleanName) { set.append(("name", name)) }
        if let contactID = contactID?.trimmingCharacters(in: .whitespaces), !contactID.isEmpty { set.append(("utm_content", contactID)) }
        guard !set.isEmpty, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let keys = Set(set.map(\.0))
        var items = (parts.percentEncodedQueryItems ?? []).filter { !keys.contains($0.name) }
        // `+` reads as a space in a query, so plus-addresses are encoded explicitly.
        items += set.map { URLQueryItem(name: $0.0, value: Self.encode($0.1)) }
        parts.percentEncodedQueryItems = items
        return parts.url ?? url
    }

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "+&=#?/")
        return set
    }()

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
    }

    /// A display name fit for a prefill: trimmed, without control characters, at most 200 characters.
    static func cleanName(_ raw: String) -> String? {
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(200))
    }
}

/// Reads scheduling connections for one member and workspace.
enum BookingConnections {
    /// Connections are read by settings managers and integration users; a restricted member reads neither.
    @MainActor
    static func allowed(_ session: SessionStore) -> Bool {
        !session.restricted && (session.can(.manageSettings) || session.can(.useIntegrations))
    }

    /// `GET /integrations/connections` for `owner`; the request is refused if the open workspace is no longer it.
    static func fetch(_ api: APIClient, owner: WorkspaceOwner) async throws -> [BookingTarget] {
        let doc: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) {
            try await api.get("integrations/connections")
        }
        return BookingTarget.targets(doc)
    }
}

/// The workspace's Calendly or Cal.com link from `GET /integrations/connections`, first eligible like the web's `InsertBookingLink`.
@MainActor
@Observable
final class ComposeBookingLink {
    /// The targets as read, with the member and workspace they were read for.
    private var loaded: (owner: WorkspaceOwner, targets: [BookingTarget])?
    private var generation = 0

    /// Connections are read by settings managers and integration users; a restricted member reads neither.
    static func allowed(_ session: SessionStore) -> Bool { BookingConnections.allowed(session) }

    /// The open workspace's first link prefilled with `email`; nil if read for another workspace or access was lost.
    func link(for email: String?, session: SessionStore) -> String? {
        targets(session).first?.prefilled(email: email).absoluteString
    }

    /// Every eligible target read for the open workspace, while the member may still read them.
    func targets(_ session: SessionStore) -> [BookingTarget] {
        guard Self.allowed(session), let loaded, loaded.owner == session.workspaceOwner else { return [] }
        return loaded.targets
    }

    /// Reads links once per workspace; key the calling task on `session.shellIdentity` so a role change re-checks.
    func load(_ api: APIClient, session: SessionStore) async {
        generation += 1
        let gen = generation
        guard Self.allowed(session), let owner = session.workspaceOwner else {
            loaded = nil
            return
        }
        guard loaded?.owner != owner else { return }
        loaded = nil
        guard let targets = try? await BookingConnections.fetch(api, owner: owner),
              gen == generation, owner == session.workspaceOwner else { return }
        loaded = (owner, targets)
    }
}
