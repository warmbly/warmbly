import SwiftUI

// MARK: - Origin words (web/src/lib/engagementOrigin.ts)

/// The fields an open's or click's origin and a reading summary share.
protocol ContactOriginFields {
    var client: String? { get }
    var clientType: String? { get }
    var deviceHidden: Bool? { get }
    var deviceType: String? { get }
    var os: String? { get }
    var browser: String? { get }
}

extension ContactEngagementOrigin: ContactOriginFields {}
extension ContactReadingOrigin: ContactOriginFields {}

/// How an open or click says it was read, in the dashboard's words. A hidden device is never guessed at.
enum ContactOriginWords {
    static func device(_ o: some ContactOriginFields) -> String {
        if o.deviceHidden == true { return "Device hidden" }
        let os = (o.os ?? "").lowercased()
        switch o.deviceType {
        case "mobile": return os == "ios" ? "iPhone" : os == "android" ? "Android phone" : "Mobile"
        case "tablet": return os == "ios" || os == "ipados" ? "iPad" : os == "android" ? "Android tablet" : "Tablet"
        case "desktop":
            switch os {
            case "macos": return "Mac"
            case "windows": return "Windows PC"
            case "chromeos": return "Chromebook"
            case "linux": return "Linux"
            default: return "Desktop"
            }
        default: return ""
        }
    }

    static func reader(_ o: some ContactOriginFields, click: Bool = false) -> String {
        let client = (o.client ?? "").trimmingCharacters(in: .whitespaces)
        let browser = (o.browser ?? "").trimmingCharacters(in: .whitespaces)
        if click { return client.isEmpty ? browser : client }
        if !client.isEmpty {
            let lower = client.lowercased()
            if o.clientType == "app" { return lower.hasSuffix("app") ? client : "\(client) app" }
            if o.clientType == "webmail" { return lower.hasSuffix("web") || lower.hasSuffix("webmail") ? client : "\(client) on the web" }
            return client
        }
        if o.clientType == "webmail" { return browser.isEmpty ? "Webmail" : "Webmail in \(browser)" }
        if o.clientType == "app" { return "Mail app" }
        return browser
    }

    /// "iPhone · Apple Mail app", "Gmail app · device hidden"; empty when nothing was logged.
    static func summary(_ o: some ContactOriginFields, click: Bool = false) -> String {
        let reader = reader(o, click: click)
        if o.deviceHidden == true { return reader.isEmpty ? "Device hidden" : "\(reader) · device hidden" }
        return [device(o), reader].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func hiddenReason(_ o: some ContactOriginFields) -> String {
        switch o.client ?? "" {
        case "Gmail": "Gmail loads images through Google's servers, on the web and in the Gmail apps alike, so the reader's device and location are not visible."
        case "Apple Mail": "Apple Mail Privacy Protection loads images through Apple's relay, so the device is hidden and the location is only the rough region."
        case "": "A mail provider's image proxy loaded this, so the reader's device and location are not visible."
        case let client: "\(client) loads images through its own servers, so the reader's device and location are not visible."
        }
    }
}

// MARK: - Event words

enum ContactTimelineWords {
    static func icon(_ entry: ContactTimelineEntry) -> (name: String, tone: Tone) {
        switch entry.type {
        case "email_sent": ("paperplane", .slate)
        case "email_opened": ("envelope.open", entry.machine == true ? .slate : .sky)
        case "email_clicked": ("cursorarrow.rays", entry.machine == true ? .slate : .sky)
        case "email_replied", "reply_received": ("arrowshape.turn.up.left", .emerald)
        case "external_reply": ("arrowshape.turn.up.left", .emerald)
        case "external_reply_undone": ("arrow.uturn.backward", .slate)
        case "email_bounced": ("exclamationmark.triangle", .rose)
        case "deliverability": ("shield", .amber)
        case "suppressed": ("nosign", .rose)
        case "note": ("note.text", .indigo)
        case "meeting_booked": ("calendar.badge.plus", .emerald)
        case "meeting_rescheduled": ("calendar.badge.clock", .amber)
        case "meeting_canceled": ("calendar.badge.minus", .rose)
        case "contact_created": ("person.badge.plus", .sky)
        case "campaign_added", "campaign_removed": ("megaphone", .indigo)
        case "category_added", "category_removed": ("tag", .slate)
        case "form_submitted": ("list.clipboard", .emerald)
        case "page_hit": ("globe", .sky)
        default: ("circle", .slate)
        }
    }

    static func title(_ entry: ContactTimelineEntry) -> String {
        switch entry.type {
        case "email_sent": "Email sent"
        case "email_opened": "Opened"
        case "email_clicked": entry.link != nil ? "Clicked" : "Clicked link"
        case "email_replied": "Replied"
        case "reply_received": "Reply received"
        case "external_reply": "Replied · \(ExternalReplyChannel.label(entry.source))"
        case "external_reply_undone": "Reply undone · \(ExternalReplyChannel.label(entry.source))"
        case "email_bounced": "Bounced"
        case "deliverability": "Deliverability event"
        case "suppressed": "Suppressed"
        case "note": "Note added"
        case "meeting_booked": "Meeting booked"
        case "meeting_rescheduled": "Meeting rescheduled"
        case "meeting_canceled": "Meeting canceled"
        case "contact_created": created(entry.source)
        case "campaign_added": "Added to campaign"
        case "campaign_removed": "Removed from campaign"
        case "category_added": "Label added"
        case "category_removed": "Label removed"
        case "form_submitted": "Submitted a form"
        case "page_hit": entry.pageHit?.landing == true ? "Landed on" : "Page view"
        default: entry.type?.workspaceLabel ?? "Activity"
        }
    }

    /// The one line under the title: what the event was about.
    static func summary(_ entry: ContactTimelineEntry) -> String? {
        switch entry.type {
        case "page_hit":
            return entry.pageHit.flatMap { nonEmpty($0.title) ?? nonEmpty($0.path) ?? nonEmpty($0.url) }
        case "email_clicked":
            if let link = entry.link { return nonEmpty(link.label) ?? nonEmpty(link.url.flatMap { URL(string: $0)?.host() }) }
        case "category_added", "category_removed":
            return nonEmpty(entry.categoryTitle)
        case "form_submitted":
            return nonEmpty(entry.formName)
        case "contact_created":
            return nonEmpty(entry.sourceDetail)
        case "note":
            return nonEmpty(entry.content)
        case "external_reply", "external_reply_undone":
            return nonEmpty([entry.sourceDetail, entry.campaignName].compactMap(nonEmpty).joined(separator: " · "))
        default:
            break
        }
        return nonEmpty(entry.subject) ?? nonEmpty(entry.campaignName) ?? nonEmpty(entry.reason) ?? nonEmpty(entry.emailAccountEmail)
    }

    static func machine(_ reason: String?) -> String {
        switch reason {
        case "instant": "Automated: fetched within seconds of sending, before anyone could have read it"
        case "burst": "Automated: several links followed within seconds, the way a security scanner walks an email"
        case "prefetch": "Automated: fetched by a mail proxy or a client with no browser"
        case "scanner": "Automated: came from a mail security network, not the recipient's own device"
        default: "Automated: a mail privacy proxy or scanner, not a person"
        }
    }

    static func created(_ source: String?) -> String {
        switch source {
        case "import": "Imported"
        case "sheet_sync": "Synced from sheet"
        case "crm_sync": "CRM sync"
        case "api": "Created via API"
        case "campaign": "Added from campaign"
        case "ai_assistant": "Created by Remie"
        case "form": "Submitted a form"
        case "automation": "Created by automation"
        case "apollo": "Imported from Apollo"
        case "clay": "Sent from Clay"
        case "lead_finder": "Added from the lead finder"
        case "manual": "Created manually"
        default: "Contact created"
        }
    }

    static func source(_ source: String?) -> String {
        switch source {
        case "manual": "Added manually"
        case "campaign": "Added from a campaign"
        case "import": "Imported from a file"
        case "sheet_sync": "Synced from Google Sheets"
        case "crm_sync": "CRM sync"
        case "api": "Created via the API"
        case "ai_assistant": "Created by Remie"
        case "form": "Submitted a form"
        case "automation": "Created by an automation"
        case "apollo": "Imported from Apollo"
        case "clay": "Sent from Clay"
        case "lead_finder": "Found with the lead finder"
        case nil, "", "unknown": "Unknown"
        case let other?: other.workspaceLabel
        }
    }

    static func bounceCause(_ cause: String?) -> String? {
        switch cause {
        case "recipient_invalid": "Invalid address"
        case "mailbox_full": "Mailbox full. Not about the address, so it was not suppressed"
        case "reputation_block": "Blocked by provider. Not about the address, so it was not suppressed"
        case "transient": "Temporary failure. Not about the address, so it was not suppressed"
        default: nil
        }
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

// MARK: - Grouping

/// One line on the rail: an event, or a website visit (consecutive page views of one session).
enum ContactTimelineItem: Identifiable {
    case event(ContactTimelineEntry, key: String)
    case visit(session: String, hits: [ContactTimelineEntry], key: String)

    var id: String {
        switch self {
        case let .event(_, key), let .visit(_, _, key): key
        }
    }

    /// Groups page views that sit next to each other in the feed and share a session; order is kept.
    static func build(_ rows: [ContactTimelineEntry]) -> [ContactTimelineItem] {
        var items: [ContactTimelineItem] = []
        var seen = Set<String>()
        for row in rows {
            let key = row.dedupeKey
            guard seen.insert(key).inserted else { continue }
            if row.type == "page_hit", let session = ContactTimelineWords.nonEmpty(row.pageHit?.sessionKey),
               case let .visit(last, hits, first)? = items.last, last == session {
                items[items.count - 1] = .visit(session: session, hits: hits + [row], key: first)
            } else if row.type == "page_hit", let session = ContactTimelineWords.nonEmpty(row.pageHit?.sessionKey) {
                items.append(.visit(session: session, hits: [row], key: key))
            } else {
                items.append(.event(row, key: key))
            }
        }
        return items
    }
}

// MARK: - Details

/// Label/value pairs the server sent for one event; nothing is inferred or unmasked.
struct ContactTimelineDetails: View {
    @Environment(AppEnvironment.self) private var env
    let entry: ContactTimelineEntry
    /// Opens the read-only sent copy; nil when this member may not read it.
    var openSentCopy: ((ContactEmailActivity) -> Void)? = nil
    /// Why the copy can't open, shown in place of the button.
    var sentCopyRefusal: String? = nil

    /// In-app destinations for ids the event actually carries, shown only when the member may open them.
    private var destinations: [(route: AppRoute, title: String, symbol: String)] {
        var out: [(route: AppRoute, title: String, symbol: String)] = []
        if let id = entry.campaignID.flatMap(AppLinkParser.uuid) {
            out.append((.campaign(id: id), "Open campaign", "paperplane"))
        }
        if let id = entry.formID.flatMap(AppLinkParser.uuid) {
            out.append((.form(id: id, tab: .submissions), "Open form", "list.bullet.rectangle"))
        }
        if let id = entry.emailAccountID.flatMap(AppLinkParser.uuid) {
            out.append((.mailbox(id: id), "Open mailbox", "envelope"))
        }
        return out.filter { $0.route.allowed(env) }
    }

    private struct Fact: Identifiable {
        let label: String
        let value: String
        var link: URL?
        var id: String { label + value }
    }

    private var facts: [Fact] {
        var out: [Fact] = []
        func add(_ label: String, _ value: String?, link: URL? = nil) {
            if let value = ContactTimelineWords.nonEmpty(value) { out.append(Fact(label: label, value: value, link: link)) }
        }
        let type = entry.type ?? ""
        add("When", entry.at?.formatted(date: .abbreviated, time: .shortened))
        if type == "contact_created" {
            add("Source", ContactTimelineWords.source(entry.source))
            add("Detail", entry.sourceDetail)
        }
        if type == "external_reply" || type == "external_reply_undone" { add("By", entry.sourceDetail) }
        add("Campaign", entry.campaignName)
        add("Step", entry.stepName)
        if type != "email_sent", type != "note" { add("Subject", entry.subject) }
        if let email = ContactTimelineWords.nonEmpty(entry.emailAccountEmail) {
            add("Mailbox", ContactTimelineWords.nonEmpty(entry.emailAccountName).map { "\($0) <\(email)>" } ?? email)
        }
        add("Label", entry.categoryTitle)
        add("Form", entry.formName)
        add("Intent", entry.intent?.workspaceLabel)
        if type == "deliverability" || type == "suppressed" {
            add("Type", entry.source?.workspaceLabel)
            add("Cause", ContactTimelineWords.bounceCause(entry.bounceCause))
            if entry.provider != "manual" { add("Provider", entry.provider) }
        }
        if type.hasPrefix("meeting_") {
            add("Scheduled for", entry.scheduledFor?.formatted(date: .abbreviated, time: .shortened))
            add("Calendar", entry.source == "cal_com" ? "Cal.com" : entry.source == "calendly" ? "Calendly" : entry.source)
            add("State", entry.meetingState?.workspaceLabel)
            if type != "meeting_canceled", let join = ContactSafeURL.web(entry.joinURL) {
                add("Join", join.host() ?? join.absoluteString, link: join)
            }
        }
        if type == "page_hit", let hit = entry.pageHit {
            add("Page", hit.url, link: ContactSafeURL.web(hit.url))
            add("Page title", hit.title)
            add("Referrer", hit.referrer, link: ContactSafeURL.web(hit.referrer))
            add("Device", hit.deviceType?.capitalized)
            add("Operating system", hit.os)
            add("Browser", [hit.browser, hit.browserVersion].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
            add("Device brand", hit.deviceBrand)
            add("Language", hit.language)
            add("Timezone", hit.timezone)
            if let w = hit.screenWidth, let h = hit.screenHeight, w > 0, h > 0 { add("Screen", "\(w) × \(h)") }
            add("Location", [hit.city, hit.region, hit.countryCode].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
            add("UTM source", hit.utmSource)
            add("UTM medium", hit.utmMedium)
            add("UTM campaign", hit.utmCampaign)
            add("UTM term", hit.utmTerm)
            add("UTM content", hit.utmContent)
        }
        if let link = entry.link {
            add("Link text", link.label)
            add("Link", link.url, link: ContactSafeURL.web(link.url))
            add("UTM source", link.utmSource)
            add("UTM medium", link.utmMedium)
            add("UTM campaign", link.utmCampaign)
            add("UTM term", link.utmTerm)
            add("UTM content", link.utmContent)
        }
        if let origin = entry.origin {
            let click = type == "email_clicked"
            if !click { add("Read in", ContactOriginWords.reader(origin)) }
            add("Device", origin.deviceHidden == true ? ContactOriginWords.hiddenReason(origin) : ContactOriginWords.device(origin))
            add("Operating system", origin.os)
            if click {
                add("Opened in", ContactTimelineWords.nonEmpty(origin.client)
                    ?? [origin.browser, origin.browserVersion].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
            } else if origin.clientType != "app" {
                add("Browser", [origin.browser, origin.browserVersion].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
            }
            add("Location", [origin.city, origin.region, origin.countryCode].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        }
        if type == "email_opened" || type == "email_clicked" {
            add("Classified as", entry.machine == true ? ContactTimelineWords.machine(entry.machineReason) : "A person")
        }
        add("Reason", entry.reason)
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(facts) { fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.label).font(.caption2.weight(.medium)).foregroundStyle(WTheme.inkTertiary)
                    if let url = fact.link {
                        Link(destination: url) {
                            Text(fact.value).font(.footnote).lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .accessibilityHint("Opens in your browser")
                    } else {
                        Text(fact.value).font(.footnote).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                    }
                }
            }
            if entry.type == "note" || entry.type == "external_reply", let content = ContactTimelineWords.nonEmpty(entry.content) {
                ContactExpandableText(text: content, limit: 6)
            }
            if entry.type == "email_sent" {
                sentCopyControl
            }
            let links = destinations
            if !links.isEmpty {
                HStack(spacing: 14) {
                    ForEach(links, id: \.title) { link in
                        AppLinkButton(link.route) {
                            Label(link.title, systemImage: link.symbol).font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    /// The send's own copy loads only after this tap, in the Emails tab's read-only sheet.
    @ViewBuilder
    private var sentCopyControl: some View {
        if let activity = entry.sentCopyActivity {
            if let openSentCopy {
                Button {
                    openSentCopy(activity)
                } label: {
                    Label("View sent email", systemImage: "envelope.open")
                        .font(.footnote.weight(.medium))
                        .frame(minHeight: 32)
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Shows the email as it was sent")
                .padding(.top, 2)
            } else {
                Text(sentCopyRefusal ?? "Viewing the sent email takes the Access Unibox permission.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkTertiary)
            }
        } else {
            Text("There's no saved message linked to this send.")
                .font(.footnote)
                .foregroundStyle(WTheme.inkTertiary)
        }
    }
}

/// "Automated" chip for an open or click a machine made; it never counts as engagement.
struct ContactMachineBadge: View {
    let reason: String?

    var body: some View {
        Text("Automated")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(WTheme.inkSecondary)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(WTheme.fill, in: Capsule())
            .accessibilityLabel(ContactTimelineWords.machine(reason))
    }
}

// MARK: - Reading summary (engagement.reads_on)

/// How the contact reads mail: each client and device a person's opens came from.
struct ContactReadsOnList: View {
    let reads: [ContactReadingOrigin]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("How they read")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.inkSecondary)
            ForEach(Array(reads.prefix(5).enumerated()), id: \.offset) { _, read in
                HStack(alignment: .firstTextBaseline) {
                    Text(ContactOriginWords.summary(read).isEmpty ? "Unknown client" : ContactOriginWords.summary(read))
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    let opens = read.opens ?? 0
                    Text("\(opens == 1 ? "1 open" : "\(opens.formatted()) opens")\(read.lastOpenedAt.map { " · \(WFormat.relative($0))" } ?? "")")
                        .font(WFont.meta(11))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityHint(read.deviceHidden == true ? ContactOriginWords.hiddenReason(read) : "")
            }
        }
    }
}
