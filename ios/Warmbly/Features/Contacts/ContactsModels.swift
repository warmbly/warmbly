import SwiftUI

// Contacts wire models, mirroring the Go json tags in
// internal/models/contact.go, crm.go, and group.go exactly.
// All keys are snake_case on the wire; every model declares CodingKeys.

// MARK: - Wire date helpers

/// Go marshals `time.Time` as RFC3339Nano. Keyset params (`before_at`,
/// `before`) must be echoed back verbatim, so cursor-bearing timestamps are
/// kept as raw strings and parsed lazily for display.
enum ContactsWire {
    // ISO8601FormatStyle is Sendable, unlike ISO8601DateFormatter.
    static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let isoPlain = Date.ISO8601FormatStyle()

    static func date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return (try? isoFractional.parse(raw)) ?? (try? isoPlain.parse(raw))
    }
}

// MARK: - Contact

struct ContactMiniCampaign: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String?

    enum CodingKeys: String, CodingKey {
        case id, name
    }
}

struct ContactMiniCategory: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String?
    var color: String?

    enum CodingKeys: String, CodingKey {
        case id, title, color
    }
}

/// Per-campaign lead progress; present only when the search filtered by
/// exactly one campaign.
struct ContactCampaignLead: Codable, Hashable, Sendable {
    var status: String?
    var sent: Int?
    var opened: Int?
    var clicked: Int?
    var replied: Int?
    var bounced: Int?
    var lastActivityAt: Date?
    var currentStep: String?

    enum CodingKeys: String, CodingKey {
        case status, sent, opened, clicked, replied, bounced
        case lastActivityAt = "last_activity_at"
        case currentStep = "current_step"
    }
}

/// What a contact has done with your outreach, from the search row's `outreach`.
struct ContactOutreach: Codable, Hashable, Sendable {
    var sent: Int?
    var opened: Int?
    var clicked: Int?
    var replied: Int?
    var bounced: Int?
    var lastSentAt: Date?
    var lastOpenedAt: Date?
    var lastClickedAt: Date?
    var lastRepliedAt: Date?
    var lastBouncedAt: Date?

    enum CodingKeys: String, CodingKey {
        case sent, opened, clicked, replied, bounced
        case lastSentAt = "last_sent_at"
        case lastOpenedAt = "last_opened_at"
        case lastClickedAt = "last_clicked_at"
        case lastRepliedAt = "last_replied_at"
        case lastBouncedAt = "last_bounced_at"
    }

    enum Kind: Equatable {
        case replied, clicked, opened, bounced, sent

        var label: String {
            switch self {
            case .replied: "Replied"
            case .clicked: "Clicked"
            case .opened: "Opened"
            case .bounced: "Bounced"
            case .sent: "Emailed"
            }
        }

        var symbol: String {
            switch self {
            case .replied: "arrowshape.turn.up.left.fill"
            case .clicked: "cursorarrow.click.2"
            case .opened: "envelope.open.fill"
            case .bounced: "exclamationmark.triangle.fill"
            case .sent: "paperplane"
            }
        }

        var color: Color {
            switch self {
            case .replied: WTheme.positive
            case .clicked: Tone.orange.color
            case .opened: WTheme.special
            case .bounced: WTheme.negative
            case .sent: WTheme.inkTertiary
            }
        }

        /// Something the contact did, as opposed to something we did.
        var isEngagement: Bool { self == .replied || self == .clicked || self == .opened }
    }

    /// The contact's newest response (on a tie the stronger signal wins), or
    /// our last send when they have never responded.
    var latest: (kind: Kind, at: Date)? {
        let responses: [(Kind, Date?)] = [
            (.replied, lastRepliedAt), (.clicked, lastClickedAt), (.bounced, lastBouncedAt), (.opened, lastOpenedAt),
        ]
        var best: (kind: Kind, at: Date)?
        for (kind, date) in responses {
            guard let date else { continue }
            if best == nil || date > best!.at { best = (kind, date) }
        }
        return best ?? lastSentAt.map { (.sent, $0) }
    }
}

struct ContactEngagement: Codable, Hashable, Sendable {
    var totalSent: Int?
    var totalOpened: Int?
    var totalClicked: Int?
    var totalReplied: Int?
    var totalBounced: Int?
    var totalComplained: Int?
    var lastSentAt: Date?
    var lastOpenedAt: Date?
    var lastClickedAt: Date?
    var lastRepliedAt: Date?
    var lastBouncedAt: Date?
    /// Each mail client and device a person opened mail on, most recent first (GET /contacts/:id only).
    var readsOn: [ContactReadingOrigin]?

    enum CodingKeys: String, CodingKey {
        case readsOn = "reads_on"
        case totalSent = "total_sent"
        case totalOpened = "total_opened"
        case totalClicked = "total_clicked"
        case totalReplied = "total_replied"
        case totalBounced = "total_bounced"
        case totalComplained = "total_complained"
        case lastSentAt = "last_sent_at"
        case lastOpenedAt = "last_opened_at"
        case lastClickedAt = "last_clicked_at"
        case lastRepliedAt = "last_replied_at"
        case lastBouncedAt = "last_bounced_at"
    }
}

/// `models.ContactReadingOrigin`: one client and device a contact opened mail on.
struct ContactReadingOrigin: Codable, Hashable, Sendable {
    var client: String?
    var clientType: String?
    /// A provider image proxy fetched it, so the reader's device is not known.
    var deviceHidden: Bool?
    var deviceType: String?
    var os: String?
    var browser: String?
    var opens: Int?
    var lastOpenedAt: Date?

    enum CodingKeys: String, CodingKey {
        case client, os, browser, opens
        case clientType = "client_type"
        case deviceHidden = "device_hidden"
        case deviceType = "device_type"
        case lastOpenedAt = "last_opened_at"
    }
}

/// `models.ContactVerificationDetail` on GET /contacts/:id: the verdict, why, and what real mail showed.
struct ContactVerificationDetail: Codable, Hashable, Sendable {
    struct Evidence: Codable, Hashable, Sendable {
        var kind: String?
        var detail: String?
        var observedAt: Date?

        enum CodingKeys: String, CodingKey {
            case kind, detail
            case observedAt = "observed_at"
        }
    }

    var status: String?
    var confidence: Int?
    var reasons: [String]?
    /// Real mail, not a check, decided the status.
    var decisive: Bool?
    var evidence: [Evidence]?
    var source: String?
    var provider: String?
    var providerLabel: String?
    /// What the last check said before real mail was weighed against it.
    var checkStatus: String?
    var checkedAt: Date?
    var requestedAt: Date?

    enum CodingKeys: String, CodingKey {
        case status, confidence, reasons, decisive, evidence, source, provider
        case providerLabel = "provider_label"
        case checkStatus = "check_status"
        case checkedAt = "checked_at"
        case requestedAt = "requested_at"
    }
}

struct ContactSuppression: Codable, Hashable, Sendable {
    var reason: String?
    var source: String?
    /// "email" for the contact's own address, "domain" when its whole domain is listed.
    var kind: String?
    var value: String?
    var expiresAt: Date?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case reason, source, kind, value
        case expiresAt = "expires_at"
        case createdAt = "created_at"
    }
}

/// `models.Contact` (search rows) and, with `engagement`/`suppression`
/// hydrated, `models.ContactDetail` (GET /contacts/:id).
struct Contact: Codable, Identifiable, Sendable {
    var id: String
    var firstName: String?
    var lastName: String?
    var email: String?
    var company: String?
    var phone: String?
    var customFields: [String: String]?
    /// Handles by channel; a channel this build does not know is kept as read.
    var social: [String: ContactSocialIdentity]?
    var subscribed: Bool?
    var campaigns: [ContactMiniCampaign]?
    var categories: [ContactMiniCategory]?
    var campaignLead: ContactCampaignLead?
    var updatedAt: Date?
    var createdAt: Date?
    /// The inbox host detected for the address ("google", "microsoft", ...), when known.
    var mailHost: String?

    // Present only on GET /contacts/:id.
    var engagement: ContactEngagement?
    var suppression: ContactSuppression?
    /// Engagement across every campaign, carried on every search row.
    var outreach: ContactOutreach?

    /// Pre-send verification: valid | risky | invalid | unknown; nil or "" reads as unknown, never invalid.
    var verificationStatus: String?
    var verificationReason: String?
    /// catch_all, disposable, role, ...
    var verificationSubStatus: String?
    /// probe | provider | imported | manual, or "" when nothing produced a verdict.
    var verificationSource: String?
    var verificationProvider: String?
    var verificationCheckedAt: Date?
    /// 0 to 100; the server sends 0 when it has not scored the address.
    var verificationConfidence: Int?
    /// Set while a member-requested re-check waits; the verdict stands until it lands.
    var verificationRequestedAt: Date?
    var isCatchAll: Bool?
    /// The mail host's family for ESP matching: "" | gmail | outlook | other.
    var espProvider: String?
    /// GET /contacts/:id only: the scored verdict with its reasons and evidence.
    var verificationDetail: ContactVerificationDetail?
    /// GET /contacts/:id only: first-touch attribution. Read-only; never sent back.
    var source: String?
    var sourceDetail: String?
    /// Kept raw so a zero or unfamiliar timestamp never fails the whole contact.
    var firstSeenAtRaw: String?

    enum CodingKeys: String, CodingKey {
        case id, email, company, phone, subscribed, campaigns, categories, social
        case firstName = "first_name"
        case lastName = "last_name"
        case customFields = "custom_fields"
        case campaignLead = "campaign_lead"
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case engagement, suppression, outreach
        case mailHost = "mail_host"
        case verificationStatus = "verification_status"
        case verificationReason = "verification_reason"
        case verificationSubStatus = "verification_sub_status"
        case verificationSource = "verification_source"
        case verificationProvider = "verification_provider"
        case verificationCheckedAt = "verification_checked_at"
        case verificationConfidence = "verification_confidence"
        case verificationRequestedAt = "verification_requested_at"
        case isCatchAll = "is_catch_all"
        case espProvider = "esp_provider"
        case verificationDetail = "verification"
        case source
        case sourceDetail = "source_detail"
        case firstSeenAtRaw = "first_seen_at"
    }

    /// The verdict and whether a check is still owed, as the dashboard's badge reads it.
    var verification: ContactVerificationState {
        ContactVerificationState(
            status: ContactVerification(wire: verificationStatus),
            checkedAt: verificationCheckedAt,
            requestedAt: verificationRequestedAt,
            confidence: verificationConfidence,
            subStatus: verificationSubStatus,
            source: verificationSource,
            provider: verificationProvider
        )
    }

    var displayName: String {
        let name = [firstName, lastName]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !name.isEmpty { return name }
        if let email, !email.isEmpty { return email }
        return "Contact"
    }

    /// True when the row has a name, so the email belongs on the second line.
    var hasName: Bool {
        let first = firstName?.trimmingCharacters(in: .whitespaces) ?? ""
        let last = lastName?.trimmingCharacters(in: .whitespaces) ?? ""
        return !(first.isEmpty && last.isEmpty)
    }
}

extension Contact: Hashable {
    static func == (lhs: Contact, rhs: Contact) -> Bool {
        // Hydrated fields count too, or an Observable store skips the update.
        lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt
            && lhs.engagement == rhs.engagement && lhs.outreach == rhs.outreach
            && lhs.suppression == rhs.suppression
            // Verdicts and host detection land without moving updated_at.
            && lhs.verificationStatus == rhs.verificationStatus
            && lhs.verificationRequestedAt == rhs.verificationRequestedAt
            && lhs.verificationCheckedAt == rhs.verificationCheckedAt
            && lhs.mailHost == rhs.mailHost
            && lhs.verificationDetail == rhs.verificationDetail
            && lhs.subscribed == rhs.subscribed
            && lhs.social == rhs.social
            && lhs.source == rhs.source && lhs.sourceDetail == rhs.sourceDetail
            && lhs.firstSeenAtRaw == rhs.firstSeenAtRaw
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(updatedAt)
    }
}

// MARK: - Sent emails (GET /contacts/:id/emails)

struct ContactEmailActivity: Codable, Identifiable, Sendable {
    var taskID: String
    var status: String?
    var messageID: String?
    var subject: String?
    /// Kept raw: paged back verbatim as `before_at` (RFC3339Nano keyset).
    var sentAtRaw: String?
    var emailAccountID: String?
    var emailAccountEmail: String?
    var emailAccountName: String?
    var campaignID: String?
    var campaignName: String?
    var stepID: String?
    var stepName: String?
    var openedAt: Date?
    var clickedAt: Date?
    var repliedAt: Date?
    var bouncedAt: Date?

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case status, subject
        case messageID = "message_id"
        case sentAtRaw = "sent_at"
        case emailAccountID = "email_account_id"
        case emailAccountEmail = "email_account_email"
        case emailAccountName = "email_account_name"
        case campaignID = "campaign_id"
        case campaignName = "campaign_name"
        case stepID = "step_id"
        case stepName = "step_name"
        case openedAt = "opened_at"
        case clickedAt = "clicked_at"
        case repliedAt = "replied_at"
        case bouncedAt = "bounced_at"
    }

    var id: String { taskID }
    var sentAt: Date? { ContactsWire.date(sentAtRaw) }
}

// MARK: - Timeline (GET /contacts/:id/timeline)

struct ContactTimelineEntry: Codable, Sendable {
    var type: String?
    /// Kept raw: the oldest entry's `at` is echoed back as `before`.
    var atRaw: String?
    var emailAccountID: String?
    var emailAccountEmail: String?
    var emailAccountName: String?
    var campaignID: String?
    var campaignName: String?
    var stepID: String?
    var stepName: String?
    var taskID: String?
    var subject: String?
    var reason: String?
    var source: String?
    var provider: String?
    var intent: String?
    var content: String?
    var scheduledFor: Date?
    var joinURL: String?
    var meetingState: String?
    var userID: String?
    /// What a bounce was about (`dsn.Cause`); absent when unclassified.
    var bounceCause: String?
    /// An automated fetcher (privacy proxy, security gateway) opened or clicked, not a person.
    var machine: Bool?
    var machineReason: String?
    var link: ContactLinkClick?
    var origin: ContactEngagementOrigin?
    var categoryID: String?
    var categoryTitle: String?
    var formID: String?
    var formName: String?
    var sourceDetail: String?
    var pageHit: ContactPageHit?

    enum CodingKeys: String, CodingKey {
        case type, subject, reason, source, provider, intent, content, machine, link, origin
        case bounceCause = "bounce_cause"
        case machineReason = "machine_reason"
        case categoryID = "category_id"
        case categoryTitle = "category_title"
        case formID = "form_id"
        case formName = "form_name"
        case sourceDetail = "source_detail"
        case pageHit = "page_hit"
        case atRaw = "at"
        case emailAccountID = "email_account_id"
        case emailAccountEmail = "email_account_email"
        case emailAccountName = "email_account_name"
        case campaignID = "campaign_id"
        case campaignName = "campaign_name"
        case stepID = "step_id"
        case stepName = "step_name"
        case taskID = "task_id"
        case scheduledFor = "scheduled_for"
        case joinURL = "join_url"
        case meetingState = "meeting_state"
        case userID = "user_id"
    }

    var at: Date? { ContactsWire.date(atRaw) }

    /// The feed has no row ids, so an event repeated across pages is recognised by what it says.
    var dedupeKey: String {
        [type, atRaw, taskID, link?.id, pageHit?.id, categoryID, formID, campaignID, stepID, content, intent, reason]
            .map { $0 ?? "" }
            .joined(separator: "|")
    }
}

/// `models.ContactLinkClick`: the link behind an email_clicked event.
struct ContactLinkClick: Codable, Hashable, Sendable {
    var id: String?
    var url: String?
    var label: String?
    var utmSource: String?
    var utmMedium: String?
    var utmCampaign: String?
    var utmTerm: String?
    var utmContent: String?
    var userAgent: String?

    enum CodingKeys: String, CodingKey {
        case id, url, label
        case utmSource = "utm_source"
        case utmMedium = "utm_medium"
        case utmCampaign = "utm_campaign"
        case utmTerm = "utm_term"
        case utmContent = "utm_content"
        case userAgent = "user_agent"
    }
}

/// `models.EngagementOrigin`: where an open or click came from, as logged. Empty strings are unknown.
struct ContactEngagementOrigin: Codable, Hashable, Sendable {
    var client: String?
    var clientType: String?
    var deviceHidden: Bool?
    var deviceType: String?
    var os: String?
    var browser: String?
    var browserVersion: String?
    var countryCode: String?
    var region: String?
    var city: String?

    enum CodingKeys: String, CodingKey {
        case client, os, browser, region, city
        case clientType = "client_type"
        case deviceHidden = "device_hidden"
        case deviceType = "device_type"
        case browserVersion = "browser_version"
        case countryCode = "country_code"
    }
}

/// `models.WebsitePageHit`: one page view from the website snippet.
struct ContactPageHit: Codable, Hashable, Sendable {
    var id: String?
    var visitorID: String?
    var sessionKey: String?
    var occurredAt: Date?
    var url: String?
    var path: String?
    var title: String?
    var referrer: String?
    var referrerDomain: String?
    var landing: Bool?
    var utmSource: String?
    var utmMedium: String?
    var utmCampaign: String?
    var utmTerm: String?
    var utmContent: String?
    var deviceType: String?
    var os: String?
    var browser: String?
    var browserVersion: String?
    var deviceBrand: String?
    var language: String?
    var timezone: String?
    var screenWidth: Int?
    var screenHeight: Int?
    var countryCode: String?
    var region: String?
    var city: String?

    enum CodingKeys: String, CodingKey {
        case id, url, path, title, referrer, landing, os, browser, language, timezone, region, city
        case visitorID = "visitor_id"
        case sessionKey = "session_key"
        case occurredAt = "occurred_at"
        case referrerDomain = "referrer_domain"
        case utmSource = "utm_source"
        case utmMedium = "utm_medium"
        case utmCampaign = "utm_campaign"
        case utmTerm = "utm_term"
        case utmContent = "utm_content"
        case deviceType = "device_type"
        case browserVersion = "browser_version"
        case deviceBrand = "device_brand"
        case screenWidth = "screen_width"
        case screenHeight = "screen_height"
        case countryCode = "country_code"
    }
}

/// Timeline envelope with `data` and `pagination`; the root `has_more` is the deprecated twin of `pagination.has_more`.
struct ContactTimelineResult: Codable, Sendable {
    var data: [ContactTimelineEntry]?
    var hasMore: Bool?
    var pagination: Pagination?

    enum CodingKeys: String, CodingKey {
        case data, pagination
        case hasMore = "has_more"
    }
}

// MARK: - Sent copy (GET /contacts/:id/emails/:task_id)

/// The mailbox's own copy of one send (`models.EmailMessage`), read without changing read state.
struct ContactSentCopy: Decodable, Sendable, Equatable {
    var id: String?
    /// The mailbox holding the copy (`email_id`).
    var emailID: String?
    var subject: String?
    var from: [String]
    var to: [String]
    var cc: [String]
    var bcc: [String]
    /// Raw, so the zero time Go writes for a missing date is shown as no date.
    var dateRaw: String?
    var bodyPlain: String?
    var bodyHTML: String?
    var bodyTruncated: Bool

    enum CodingKeys: String, CodingKey {
        case id, subject, from, to, cc, bcc
        case emailID = "email_id"
        case dateRaw = "date"
        case bodyPlain = "body_plain"
        case bodyHTML = "body_html"
        case bodyTruncated = "body_truncated"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        emailID = try c.decodeIfPresent(String.self, forKey: .emailID)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        from = try c.decodeIfPresent([String].self, forKey: .from) ?? []
        to = try c.decodeIfPresent([String].self, forKey: .to) ?? []
        cc = try c.decodeIfPresent([String].self, forKey: .cc) ?? []
        bcc = try c.decodeIfPresent([String].self, forKey: .bcc) ?? []
        dateRaw = try c.decodeIfPresent(String.self, forKey: .dateRaw)
        bodyPlain = try c.decodeIfPresent(String.self, forKey: .bodyPlain)
        bodyHTML = try c.decodeIfPresent(String.self, forKey: .bodyHTML)
        bodyTruncated = try c.decodeIfPresent(Bool.self, forKey: .bodyTruncated) ?? false
    }

    var date: Date? {
        guard let date = ContactsWire.date(dateRaw), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    var hasBody: Bool {
        !(bodyHTML ?? "").isEmpty || !(bodyPlain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether this reply is a real stored message from `mailbox` (when known); its id is a message id, never the task id.
    func belongs(to mailbox: String?) -> Bool {
        let none = "00000000-0000-0000-0000-000000000000"
        guard let message = id.flatMap(AppLinkParser.uuid), message != none else { return false }
        guard let raw = emailID, !raw.isEmpty else { return true }
        guard let held = AppLinkParser.uuid(raw) else { return false }
        guard held != none, let expected = mailbox.flatMap(AppLinkParser.uuid) else { return true }
        return held == expected
    }
}

// MARK: - Notes (CRM, under contacts)

struct ContactNote: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var contactID: String?
    var organizationID: String?
    var userID: String?
    var content: String?
    var createdAt: Date?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, content
        case contactID = "contact_id"
        case organizationID = "organization_id"
        case userID = "user_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

// MARK: - Deals (GET /contacts/:id/deals, read-only)

struct ContactDeal: Codable, Identifiable, Sendable {
    var id: String
    var pipelineID: String?
    var stageID: String?
    var contactID: String?
    var name: String?
    var value: Double?
    var currency: String?
    var status: String?
    var expectedCloseDate: Date?
    var wonAt: Date?
    var lostAt: Date?
    var lostReason: String?
    var createdAt: Date?
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, value, currency, status
        case pipelineID = "pipeline_id"
        case stageID = "stage_id"
        case contactID = "contact_id"
        case expectedCloseDate = "expected_close_date"
        case wonAt = "won_at"
        case lostAt = "lost_at"
        case lostReason = "lost_reason"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

/// Read-only pipeline slice, used only to resolve deal stage names/colors.
struct ContactDealStage: Codable, Identifiable, Sendable {
    var id: String
    var name: String?
    var color: String?
    var position: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, color, position
    }
}

struct ContactDealPipeline: Codable, Identifiable, Sendable {
    var id: String
    var name: String?
    var stages: [ContactDealStage]?

    enum CodingKeys: String, CodingKey {
        case id, name, stages
    }
}

// MARK: - Categories (contact tags, from GET /auth/me)

/// Go `models.Group` uses `title` on the wire; the shared `UserGroup` decodes
/// `name`, so categories are re-fetched here with the correct key.
struct ContactCategory: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var title: String?
    var color: String?
    var position: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, color, position
    }
}

struct ContactsMePayload: Codable, Sendable {
    var categories: [ContactCategory]?

    enum CodingKeys: String, CodingKey {
        case categories
    }
}

// MARK: - Request bodies

struct ContactSearchBody: Encodable {
    var query: String? = nil
    var categoryIDs: [String]? = nil
    var subscribed: Bool? = nil
    var minCampaigns: Int? = nil
    var maxCampaigns: Int? = nil
    var campaignIDs: [String]? = nil
    /// Single-campaign Leads view: filter to one derived lead status. Ignored by
    /// the server unless exactly one campaign_id is set.
    var leadStatus: String? = nil
    var customFieldFilters: [ContactFieldFilterPayload]? = nil
    var createdAfter: String? = nil
    var createdBefore: String? = nil
    var updatedAfter: String? = nil
    var updatedBefore: String? = nil
    var sortBy: String? = nil
    var reverse: Bool? = nil
    /// Contacts in ALL of these segments.
    var segmentIDs: [String]? = nil
    /// valid | risky | invalid | unknown.
    var verificationStatus: String? = nil
    /// Inbox hosts, any of; "" matches contacts whose host is not detected yet.
    var mailHosts: [String]? = nil
    /// One engagement bucket, ANDed with lead_status; needs exactly one campaign_id.
    var engagement: String? = nil

    enum CodingKeys: String, CodingKey {
        case query, subscribed, reverse, engagement
        case segmentIDs = "segment_ids"
        case verificationStatus = "verification_status"
        case mailHosts = "mail_hosts"
        case categoryIDs = "category_ids"
        case minCampaigns = "min_campaigns"
        case maxCampaigns = "max_campaigns"
        case campaignIDs = "campaign_ids"
        case leadStatus = "lead_status"
        case customFieldFilters = "custom_field_filters"
        case createdAfter = "created_after"
        case createdBefore = "created_before"
        case updatedAfter = "updated_after"
        case updatedBefore = "updated_before"
        case sortBy = "sort_by"
    }
}

/// One custom-field criterion on the wire (`{name,value,type}`), matching
/// `models.SearchContactsFilter`. `type` is contains|equal|starts_with|ends_with.
struct ContactFieldFilterPayload: Encodable {
    var name: String
    var value: String
    var type: String
}

// MARK: - Browse facet counts (POST /contacts/search?counts=true)

/// One category's org-wide contact count, from the search `counts` block.
struct ContactCategoryCount: Codable, Sendable, Hashable {
    var categoryID: String
    var count: Int

    enum CodingKeys: String, CodingKey {
        case categoryID = "category_id"
        case count
    }
}

/// Org-wide facet totals for the browse sidebar, returned once (first page)
/// when the search asks for `counts=true`. Independent of the request filters,
/// mirroring the campaigns-overview drawer counts.
struct ContactsCounts: Codable, Sendable {
    var total: Int
    var subscribed: Int
    var unsubscribed: Int
    var inCampaign: Int
    var notContacted: Int
    var categories: [ContactCategoryCount]
    /// Workspace contacts by verdict; nil from a server that does not send it.
    var verification: ContactVerificationCounts?

    enum CodingKeys: String, CodingKey {
        case total, subscribed, unsubscribed, categories, verification
        case inCampaign = "in_campaign"
        case notContacted = "not_contacted"
    }
}

/// Contacts search page: `data` + `pagination`, plus the optional org-wide
/// `counts` block. (The shared `ListResponse` has no counts field.)
struct ContactSearchPage: Codable, Sendable {
    var data: [Contact]
    var pagination: Pagination?
    var counts: ContactsCounts?
}

/// `models.AddContact`; the endpoint takes an ARRAY of these.
struct ContactCreateBody: Encodable, Sendable {
    var firstName: String = ""
    var lastName: String = ""
    var email: String
    var company: String = ""
    var phone: String = ""
    var categories: [String]? = nil
    var campaigns: [String]? = nil
    var customFields: [String: String]? = nil
    /// One optional handle per channel, as the dashboard's new-contact form sends it.
    var social: [String: ContactSocialWrite]? = nil
    /// Segments the contact joins as an always-included member; only the segment the member is adding from.
    var segments: [String]? = nil
    /// First-touch source for a new contact; the server accepts only "manual" or "campaign" from a session.
    var source: String? = nil

    enum CodingKeys: String, CodingKey {
        case email, company, phone, categories, campaigns, social, segments, source
        case firstName = "first_name"
        case lastName = "last_name"
        case customFields = "custom_fields"
    }
}

/// `models.UpdateContact`; nil fields are omitted, which means "leave as-is".
/// `categories`/`campaigns`/`custom_fields` REPLACE the full set when present.
/// A changed email clears the old address's verification and delivery evidence server-side.
struct ContactUpdateBody: Encodable {
    var firstName: String? = nil
    var lastName: String? = nil
    var email: String? = nil
    var company: String? = nil
    var phone: String? = nil
    var subscribed: Bool? = nil
    var categories: [String]? = nil
    var campaigns: [String]? = nil
    /// Category differences, ignored by the server when `categories` is sent.
    var addCategories: [String]? = nil
    var removeCategories: [String]? = nil
    var customFields: [String: String]? = nil
    /// Per channel: a value sets it, an explicit nil clears it, an absent channel is left alone.
    var social: [String: ContactSocialWrite?]? = nil

    enum CodingKeys: String, CodingKey {
        case email, company, phone, subscribed, categories, campaigns, social
        case firstName = "first_name"
        case lastName = "last_name"
        case addCategories = "add_categories"
        case removeCategories = "remove_categories"
        case customFields = "custom_fields"
    }
}

// MARK: - Advanced search criteria (the filter sheet)

/// A custom-field criterion in the filter sheet (local UI model with a stable
/// id; encoded to `ContactFieldFilterPayload` when the search runs).
struct ContactFieldFilter: Identifiable, Hashable, Sendable {
    var id = UUID()
    var name = ""
    var value = ""
    var type: ContactFilterType = .contains

    var isComplete: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !value.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

enum ContactFilterType: String, CaseIterable, Hashable, Sendable {
    case contains
    case equal
    case startsWith = "starts_with"
    case endsWith = "ends_with"

    var label: String {
        switch self {
        case .contains: "Contains"
        case .equal: "Equals"
        case .startsWith: "Starts with"
        case .endsWith: "Ends with"
        }
    }
}

enum ContactSort: String, CaseIterable, Hashable, Sendable {
    case createdAt = "created_at"
    case updatedAt = "updated_at"
    case firstName = "first_name"
    case lastName = "last_name"
    case email
    case company
    case phone
    case mailHost = "mail_host"
    case campaignCount = "campaign_count"

    /// The sort_by form that orders on a custom field.
    static let customPrefix = "custom:"

    /// The custom-field key a sort_by names, whitespace-normalized like the server.
    static func customKey(_ sortBy: String) -> String? {
        guard sortBy.hasPrefix(customPrefix) else { return nil }
        let key = sortBy.dropFirst(customPrefix.count).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return key.isEmpty ? nil : key
    }

    /// Text sorts read A to Z first; the API's default direction is descending.
    var isAlphabetical: Bool { [.firstName, .lastName, .email, .company, .phone, .mailHost].contains(self) }

    /// The two directions in this sort's own words, default first.
    var orderLabels: (natural: String, reversed: String) {
        switch self {
        case .firstName, .lastName, .email, .company, .phone, .mailHost: ("A to Z", "Z to A")
        case .campaignCount: ("Most first", "Fewest first")
        case .createdAt, .updatedAt: ("Newest first", "Oldest first")
        }
    }

    var label: String {
        switch self {
        case .createdAt: "Date added"
        case .updatedAt: "Last updated"
        case .firstName: "First name"
        case .lastName: "Last name"
        case .email: "Email"
        case .company: "Company"
        case .phone: "Phone"
        case .mailHost: "Email provider"
        case .campaignCount: "Campaign count"
        }
    }
}

/// The advanced criteria the filter sheet edits, layered on top of the drawer
/// scope + search text. Empty by default; `isActive` drives the pill badge.
struct ContactAdvancedFilters: Equatable, Sendable {
    var customFields: [ContactFieldFilter] = []
    var categoryIDs: Set<String> = []
    var subscribed: Bool? = nil
    var minCampaigns: Int? = nil
    var maxCampaigns: Int? = nil
    var createdAfter: Date? = nil
    var createdBefore: Date? = nil
    var updatedAfter: Date? = nil
    var updatedBefore: Date? = nil
    var sortBy: ContactSort = .createdAt
    /// A custom field the list is sorted on instead of `sortBy` ("custom:<key>" on the wire).
    var customSort: String? = nil
    /// Picks the sort's second order label; text sorts read A to Z by default, which the API calls reverse.
    var reverse: Bool = false
    /// Segments a contact must be in, every one of them.
    var segmentIDs: Set<String> = []
    /// Campaigns a contact must be in, every one of them (the contacts list only; a lead list fixes its own).
    var campaignIDs: Set<String> = []
    var verification: ContactVerification? = nil
    /// Inbox hosts, any of; "" is "not detected yet".
    var mailHosts: Set<String> = []
    /// A derived lead status; meaningful only with exactly one campaign.
    var leadStatus: String? = nil
    /// An engagement bucket; meaningful only with exactly one campaign.
    var engagement: String? = nil

    /// The single campaign lead criteria apply to, from a fixed lead list or a one-campaign filter.
    func leadCampaign(fixed: String?) -> String? {
        if let fixed { return fixed }
        return campaignIDs.count == 1 ? campaignIDs.first : nil
    }

    /// Drops lead criteria without exactly one campaign and campaigns a lead list owns; an impossible date range is left for the sheet to refuse.
    func normalized(fixedCampaign: String?) -> ContactAdvancedFilters {
        var next = self
        if fixedCampaign != nil { next.campaignIDs = [] }
        if next.leadCampaign(fixed: fixedCampaign) == nil {
            next.leadStatus = nil
            next.engagement = nil
        }
        return next
    }

    /// Every criterion cleared; the sort stays, since it is the member's saved view.
    func clearingCriteria() -> ContactAdvancedFilters {
        var next = ContactAdvancedFilters()
        next.sortBy = sortBy
        next.customSort = customSort
        next.reverse = reverse
        return next
    }

    /// A created or updated range whose start is not before its end.
    var rangeProblem: String? {
        if let a = createdAfter, let b = createdBefore, ContactDateBound.start(a) >= ContactDateBound.start(b) {
            return "The added-from date must be before the added-before date."
        }
        if let a = updatedAfter, let b = updatedBefore, ContactDateBound.start(a) >= ContactDateBound.start(b) {
            return "The updated-from date must be before the updated-before date."
        }
        if let mn = minCampaigns, let mx = maxCampaigns, mn > mx {
            return "The minimum campaign count is above the maximum."
        }
        return nil
    }

    /// Writes these criteria into a search body. The caller sets query, the fixed campaign and the scope.
    func apply(to body: inout ContactSearchBody, fixedCampaign: String?) {
        let f = normalized(fixedCampaign: fixedCampaign)
        let completeFields = f.customFields.filter(\.isComplete)
        if !completeFields.isEmpty {
            body.customFieldFilters = completeFields.map {
                ContactFieldFilterPayload(
                    name: $0.name.trimmingCharacters(in: .whitespaces),
                    value: $0.value.trimmingCharacters(in: .whitespaces),
                    type: $0.type.rawValue
                )
            }
        }
        // Sorted, so the same search always encodes the same way.
        let categories = Set(body.categoryIDs ?? []).union(f.categoryIDs)
        body.categoryIDs = categories.isEmpty ? nil : categories.sorted()
        body.segmentIDs = f.segmentIDs.isEmpty ? nil : f.segmentIDs.sorted()
        if let fixedCampaign {
            body.campaignIDs = [fixedCampaign]
        } else {
            body.campaignIDs = f.campaignIDs.isEmpty ? nil : f.campaignIDs.sorted()
        }
        if let s = f.subscribed { body.subscribed = s }
        if let mn = f.minCampaigns { body.minCampaigns = mn }
        if let mx = f.maxCampaigns { body.maxCampaigns = mx }
        body.verificationStatus = f.verification?.rawValue
        body.mailHosts = f.mailHosts.isEmpty ? nil : f.mailHosts.sorted()
        if let status = f.leadStatus { body.leadStatus = status }
        body.engagement = f.engagement
        body.createdAfter = f.createdAfter.map(ContactDateBound.wire)
        body.createdBefore = f.createdBefore.map(ContactDateBound.wire)
        body.updatedAfter = f.updatedAfter.map(ContactDateBound.wire)
        body.updatedBefore = f.updatedBefore.map(ContactDateBound.wire)
        let sort = f.wireSort
        body.sortBy = sort.by
        body.reverse = sort.reverse
    }

    /// The sort in the search's and the saved view's terms.
    var wireSort: ContactViewSort {
        if let key = customSort { return ContactViewSort(by: ContactSort.customPrefix + key, reverse: !reverse) }
        return ContactViewSort(by: sortBy.rawValue, reverse: sortBy.isAlphabetical ? !reverse : reverse)
    }

    /// Adopts a sort in wire terms; false when this build cannot read it.
    @discardableResult
    mutating func applyWire(_ sort: ContactViewSort) -> Bool {
        if let key = ContactSort.customKey(sort.by) {
            sortBy = .createdAt
            customSort = key
            reverse = !sort.reverse
            return true
        }
        guard let by = ContactSort(rawValue: sort.by) else { return false }
        sortBy = by
        customSort = nil
        reverse = by.isAlphabetical ? !sort.reverse : sort.reverse
        return true
    }

    var sortLabel: String { customSort ?? sortBy.label }
    var orderLabels: (natural: String, reversed: String) { customSort == nil ? sortBy.orderLabels : ("A to Z", "Z to A") }
    /// The built-in sort that groups rows under headings; a custom field groups nothing.
    var sectionSort: ContactSort? { customSort == nil ? sortBy : nil }

    /// Number of active criteria (not counting sort), for the pill badge.
    var activeCount: Int {
        var n = customFields.filter(\.isComplete).count
        if !categoryIDs.isEmpty { n += 1 }
        if subscribed != nil { n += 1 }
        if minCampaigns != nil { n += 1 }
        if maxCampaigns != nil { n += 1 }
        if createdAfter != nil { n += 1 }
        if createdBefore != nil { n += 1 }
        if updatedAfter != nil { n += 1 }
        if updatedBefore != nil { n += 1 }
        if !segmentIDs.isEmpty { n += 1 }
        if !campaignIDs.isEmpty { n += 1 }
        if verification != nil { n += 1 }
        if !mailHosts.isEmpty { n += 1 }
        if leadStatus != nil { n += 1 }
        if engagement != nil { n += 1 }
        return n
    }

    var isActive: Bool { activeCount > 0 || sortBy != .createdAt || customSort != nil || reverse }
}

// MARK: - Bulk edit (PATCH /contacts, models.BulkEditContactsData)

/// One custom-field op (`ADD`|`EDIT`|`DELETE`|`RENAME`) in list order; ADD and EDIT overwrite, RENAME's `value` is the new name.
struct ContactBulkFieldPayload: Encodable, Equatable, Sendable {
    var type: String
    var key: String
    var value: String
}

/// `models.BulkEditContactsData`: apply category/campaign membership,
/// subscription, and custom-field changes to many contacts in one PATCH.
struct ContactBulkEditBody: Encodable {
    var contacts: [String]
    /// Select-all: act on everything `filters` matches minus `exclude`, instead of `contacts`.
    var all: Bool? = nil
    var filters: ContactSearchBody? = nil
    var exclude: [String]? = nil
    var addCampaigns: [String]? = nil
    var removeCampaigns: [String]? = nil
    var addCategories: [String]? = nil
    var removeCategories: [String]? = nil
    var fields: [ContactBulkFieldPayload]? = nil
    var subscribe: Bool? = nil
    /// Leaves out of `add_campaigns` anyone pending, active or paused in another live campaign; sent only as true.
    var skipActiveInOtherCampaigns: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case contacts, fields, subscribe, all, filters, exclude
        case addCampaigns = "add_campaigns"
        case removeCampaigns = "remove_campaigns"
        case addCategories = "add_categories"
        case removeCategories = "remove_categories"
        case skipActiveInOtherCampaigns = "skip_active_in_other_campaigns"
    }
}

struct ContactNoteBody: Encodable {
    var content: String

    enum CodingKeys: String, CodingKey {
        case content
    }
}

// MARK: - Selection (models.ContactSelection)

/// Listed ids, or every search match minus rows unticked after "select all".
struct ContactSelection: Encodable, Sendable {
    var contacts: [String] = []
    var all: Bool? = nil
    var filters: ContactSearchBody? = nil
    var exclude: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case contacts, all, filters, exclude
    }

    /// The same selection carried by a bulk edit.
    func edit(_ change: (inout ContactBulkEditBody) -> Void) -> ContactBulkEditBody {
        var body = ContactBulkEditBody(contacts: contacts, all: all, filters: filters, exclude: exclude)
        change(&body)
        return body
    }
}

/// A selection frozen when a member confirms an action, with who chose it and in which workspace.
struct ContactActionTarget: Identifiable, Sendable {
    /// `models.MaxContactBulkSelection`: a select-all resolving to more is refused.
    static let maxAllMatching = 250_000
    /// `models.MaxContactBatchIDs`: the longest explicit id list one request may carry.
    static let maxListed = 10_000
    /// Apollo enriches at most this many contacts in one run.
    static let apolloRunCap = 5_000

    let id = UUID()
    let owner: WorkspaceOwner
    let selection: ContactSelection
    /// What the list showed when it was confirmed; a select-all is resolved again when it runs.
    let count: Int

    var allMatching: Bool { selection.all == true }

    /// "12 contacts", or "about 12 contacts" for a select-all the server resolves at run time.
    var phrase: String {
        "\(allMatching ? "about " : "")\(count.formatted()) contact\(count == 1 ? "" : "s")"
    }

    /// Why the server would refuse this selection before it acts, or nil.
    var limitProblem: String? {
        if !allMatching, selection.contacts.count > Self.maxListed {
            return "Pick up to \(Self.maxListed.formatted()) contacts at a time, or select every match of a search instead."
        }
        if allMatching, count > Self.maxAllMatching {
            return "That search matches more than \(Self.maxAllMatching.formatted()) contacts. Narrow it with a filter and try again."
        }
        return nil
    }
}

/// POST /integrations/apollo/:id/enrichments: a selection plus the overwrite choice.
struct ContactApolloEnrichBody: Encodable, Sendable {
    var selection: ContactSelection
    var overwrite: Bool

    enum CodingKeys: String, CodingKey { case overwrite }

    func encode(to encoder: Encoder) throws {
        try selection.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(overwrite, forKey: .overwrite)
    }
}

/// `models.ApolloEnrichmentRun`, as the start call answers it.
struct ContactApolloRun: Decodable, Sendable {
    var id: String
    var status: String?
    var total: Int?

    enum CodingKeys: String, CodingKey { case id, status, total }
}

/// A connected integration a contact action can use (GET /integrations/connections).
struct ContactIntegrationConnection: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var provider: String
    var label: String?
    var status: String?

    enum CodingKeys: String, CodingKey { case id, provider, label, status }

    var usable: Bool { status == "connected" || status == "degraded" }
    var title: String { (label?.isEmpty == false ? label : nil) ?? provider.capitalized }
}

struct ContactIntegrationConnections: Decodable, Sendable {
    var connections: [ContactIntegrationConnection]?
}

// MARK: - Saved list view (GET/PUT/DELETE /me/views/contacts)

/// The member's contacts list layout in this workspace: row detail columns and a sort in the search's own terms.
struct ContactViewSort: Codable, Equatable, Sendable {
    var by: String
    var reverse: Bool
}

struct ContactViewPreferences: Decodable, Sendable {
    var columns: [String]?
    var sort: ContactViewSort?
}

struct ContactViewEnvelope: Decodable, Sendable {
    var preferences: ContactViewPreferences?
}

/// A partial write: nil keeps the saved value, so sort and column changes never clear each other.
struct ContactViewUpdate: Encodable, Sendable {
    var columns: [String]? = nil
    var sort: ContactViewSort? = nil

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(columns, forKey: .columns)
        try container.encodeIfPresent(sort, forKey: .sort)
    }

    enum CodingKeys: String, CodingKey { case columns, sort }
}

/// A row detail addressed by the dashboard table's column ids ("custom:Industry" for a custom field).
enum ContactRowDetail: Hashable, Identifiable, Sendable {
    case company, phone, mailHost, status, campaigns, createdAt, updatedAt
    case custom(String)

    static let builtins: [ContactRowDetail] = [.company, .phone, .mailHost, .status, .campaigns, .createdAt, .updatedAt]
    /// The dashboard's default layout, minus the name column.
    static let defaults: [ContactRowDetail] = [.company, .phone, .status, .campaigns, .createdAt]

    init?(columnID: String) {
        switch columnID {
        case "company": self = .company
        case "phone": self = .phone
        case "mail_host": self = .mailHost
        case "status": self = .status
        case "campaigns": self = .campaigns
        case "created_at": self = .createdAt
        case "updated_at": self = .updatedAt
        default:
            guard columnID.hasPrefix("custom:"), columnID.count > 7 else { return nil }
            self = .custom(String(columnID.dropFirst(7)))
        }
    }

    var columnID: String {
        switch self {
        case .company: "company"
        case .phone: "phone"
        case .mailHost: "mail_host"
        case .status: "status"
        case .campaigns: "campaigns"
        case .createdAt: "created_at"
        case .updatedAt: "updated_at"
        case let .custom(key): "custom:\(key)"
        }
    }

    var id: String { columnID }

    var label: String {
        switch self {
        case .company: "Company"
        case .phone: "Phone"
        case .mailHost: "Email provider"
        case .status: "Subscription"
        case .campaigns: "Campaigns"
        case .createdAt: "Date added"
        case .updatedAt: "Last updated"
        case let .custom(key): key
        }
    }

    var symbol: String {
        switch self {
        case .company: "building.2"
        case .phone: "phone"
        case .mailHost: "server.rack"
        case .status: "bell"
        case .campaigns: "paperplane"
        case .createdAt: "calendar"
        case .updatedAt: "clock.arrow.circlepath"
        case .custom: "text.alignleft"
        }
    }

    /// The value this detail shows for one contact, or nil when it has none.
    func value(_ contact: Contact) -> String? {
        func clean(_ raw: String?) -> String? {
            let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        switch self {
        case .company: return clean(contact.company)
        case .phone: return clean(contact.phone)
        case .mailHost: return clean(contact.mailHost).map(ContactMailHost.label)
        case .status: return contact.subscribed == false ? "Unsubscribed" : "Subscribed"
        case .campaigns:
            let count = contact.campaigns?.count ?? 0
            return count == 0 ? nil : "\(count) campaign\(count == 1 ? "" : "s")"
        case .createdAt: return contact.createdAt.map { "Added \($0.formatted(date: .abbreviated, time: .omitted))" }
        case .updatedAt: return contact.updatedAt.map { "Updated \($0.formatted(date: .abbreviated, time: .omitted))" }
        case let .custom(key): return clean(contact.customFields?[key]).map { "\(key): \($0)" }
        }
    }
}

/// Custom-field sort choices: the workspace's keys as the server ranks them, plus a saved one it no longer lists.
enum ContactSortFieldKeys {
    static func merge(_ keys: [String], current: String?) -> [String] {
        var out = keys
        if let current, !out.contains(current) { out.insert(current, at: 0) }
        return out
    }
}
