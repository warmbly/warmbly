import Foundation

/// One email of a campaign that does not exist yet, edited in the shared copy editor.
struct CampaignDraftEmail: Identifiable, Equatable {
    let id = UUID()
    /// `subject`, `body_plain`, `body_html` and `body_code`, as the step editor holds them.
    var copy: WorkspaceDocument = [:]
    /// Days after the previous email; the first email ignores it.
    var wait: Int

    init(wait: Int) {
        self.wait = wait
    }

    var subject: String { copy.text("subject").trimmedField }

    /// What the send path reads: the plain text, or the HTML reduced to text.
    var plain: String {
        let plain = copy.text("body_plain")
        return plain.trimmedField.isEmpty ? EmailPlainText.outreach(html: copy.text("body_html")) : plain
    }

    var hasBody: Bool { !plain.trimmedField.isEmpty }
    var hasContent: Bool { !subject.isEmpty || hasBody }
}

/// How the daily volume grows: with replies after warmup, on a fixed schedule, or at full volume.
enum CampaignRampMode: String, CaseIterable, Identifiable {
    case replies, schedule, full
    var id: String { rawValue }

    var label: String {
        switch self {
        case .replies: "As replies come in"
        case .schedule: "On a schedule"
        case .full: "Full volume from day one"
        }
    }
}

/// The new-campaign answers, with the server's limits (`internal/utils/validate/campaign.go`, `pg_campaign.go`).
struct CampaignCreateDraft: Equatable {
    static let nameBytes = 3...50
    static let descriptionBytes = 300
    static let subjectBytes = 100
    static let bodyBytes = 30_000
    static let waitDays = 0...60
    static let emailsMax = 1 + CampaignEstimateRequest.followUpsMax
    static let segmentsMax = CampaignEstimateRequest.segmentsMax
    static let weekdays = 0b0011111
    static let everyDay = 0b1111111
    static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    var name = ""
    var description = ""
    var segmentIDs: [String] = []
    var emails = [CampaignDraftEmail(wait: 0)]
    /// Empty follows the workspace's time zone.
    var timezone = ""
    var recipientTime = false
    /// Bit 0 is Monday.
    var days = weekdays
    var startMinutes = 8 * 60
    var endMinutes = 18 * 60
    var startLater = false
    var startAt = Calendar.current.date(byAdding: .day, value: 1, to: .now) ?? .now
    var tagIDs: [String] = []
    var dailyLimit = 50
    var ramp = CampaignRampMode.replies
    var rampStart = 10
    var rampIncrement = 5
    var rampCeiling = 50
    var allocation = SenderAllocation()
    var stopOnReply = true
    var stopOnMeeting = true
    var openTracking = true
    var linkTracking = true
    var utmTracking = true
    var unsubscribeHeader = true
    var folderID: String?
    /// Sender tags were cleared by a workspace change; saving waits until senders are chosen again.
    var sendersCleared = false

    var trimmedName: String { name.trimmedField }
    var trimmedDescription: String { description.trimmedField }

    /// The emails that are written; a blank follow-up is left out, as on the web.
    var written: [CampaignDraftEmail] { emails.filter(\.hasContent) }

    /// The name used when none is typed, shown before saving.
    static func generatedName(now: Date = .now) -> String {
        "Campaign, \(now.formatted(.dateTime.month(.abbreviated).day()))"
    }

    func effectiveName(now: Date = .now) -> String {
        trimmedName.isEmpty ? Self.generatedName(now: now) : trimmedName
    }

    // MARK: Validation

    /// How limits are told: the server counts bytes, so accented letters take 2 and most emoji 4.
    static let byteNote = "Accented letters count as 2 and most emoji as 4."

    func nameIssue(required: Bool) -> String? {
        let bytes = trimmedName.utf8.count
        if bytes == 0, required { return "Give the campaign a name." }
        if bytes > 0, bytes < Self.nameBytes.lowerBound { return "The name is too short: at least 3. \(Self.byteNote)" }
        if bytes > Self.nameBytes.upperBound { return "The name is too long: 50 at most. \(Self.byteNote)" }
        if trimmedDescription.utf8.count > Self.descriptionBytes {
            return "The description is too long: 300 at most. \(Self.byteNote)"
        }
        return nil
    }

    func emailIssue(_ email: CampaignDraftEmail, index: Int) -> String? {
        let label = index == 0 ? "The first email" : "Follow-up \(index)"
        if email.subject.utf8.count > Self.subjectBytes {
            return "\(label)'s subject is too long: 100 at most. \(Self.byteNote)"
        }
        if email.copy.text("body_html").utf8.count > Self.bodyBytes || email.plain.utf8.count > Self.bodyBytes {
            return "\(label) is longer than a campaign email can be: 30,000 at most, formatting included. \(Self.byteNote)"
        }
        if index == 0, email.hasBody, email.subject.isEmpty { return "\(label) needs a subject line." }
        if email.subject.isEmpty == false, !email.hasBody { return "\(label) needs a body." }
        if index > 0, email.hasContent, !Self.waitDays.contains(email.wait) { return "\(label) waits 0 to 60 days." }
        return nil
    }

    var emailsIssue: String? {
        for (index, email) in emails.enumerated() {
            if let issue = emailIssue(email, index: index) { return issue }
        }
        if let first = emails.first, !first.hasContent, emails.dropFirst().contains(where: \.hasContent) {
            return "Write the first email before its follow-ups."
        }
        if written.count > Self.emailsMax { return "A new campaign takes at most \(Self.emailsMax) emails." }
        return nil
    }

    var leadsIssue: String? {
        segmentIDs.count > Self.segmentsMax ? "A campaign can link at most \(Self.segmentsMax) lists." : nil
    }

    var rampIssue: String? {
        guard ramp == .schedule else { return nil }
        if !(1...5000).contains(rampStart) || !(1...5000).contains(rampCeiling) { return "Ramp start and ceiling are 1 to 5,000 a day." }
        if !(0...100).contains(rampIncrement) { return "The ramp grows by 0 to 100 a day." }
        if rampStart > rampCeiling { return "The ramp can't start above its ceiling." }
        return nil
    }

    func scheduleIssue(now: Date = .now) -> String? {
        if days & Self.everyDay == 0 { return "Pick at least one sending day." }
        if startMinutes >= endMinutes { return "The sending window has to end after it starts." }
        if !timezone.isEmpty, TimeZone(identifier: timezone) == nil { return "That time zone isn't recognized." }
        if startLater, startAt <= now { return "The start time has already passed." }
        if !CampaignEstimateRequest.dailyLimits.contains(dailyLimit) { return "The daily limit is 3 to 5,000." }
        return rampIssue
    }

    /// The first thing the guided setup still needs, and where.
    var sendersIssue: String? {
        sendersCleared ? "The workspace changed, so the sender tags were cleared. Choose tags again, or confirm every active mailbox." : nil
    }

    func firstIssue(now: Date = .now) -> (page: CampaignGuidedPage, issue: String)? {
        if let issue = leadsIssue { return (.leads, issue) }
        if let issue = emailsIssue { return (.emails, issue) }
        if let issue = scheduleIssue(now: now) { return (.schedule, issue) }
        if let issue = sendersIssue ?? allocation.issue { return (.senders, issue) }
        if let issue = nameIssue(required: false) { return (.review, issue) }
        return nil
    }

    /// Whether anything was entered that closing would lose, in either mode, since a member can switch between them.
    var dirty: Bool {
        let base = CampaignCreateDraft()
        let text = !trimmedName.isEmpty || !trimmedDescription.isEmpty || folderID != nil
        let audience = !segmentIDs.isEmpty || !tagIDs.isEmpty || emails.count > 1 || emails.contains(where: \.hasContent)
        let schedule = days != base.days || startMinutes != base.startMinutes || endMinutes != base.endMinutes
            || startLater || !timezone.isEmpty || recipientTime
        let pace = dailyLimit != base.dailyLimit || ramp != base.ramp || rampStart != base.rampStart
            || rampIncrement != base.rampIncrement || rampCeiling != base.rampCeiling || allocation != base.allocation
        let rules = stopOnReply != base.stopOnReply || stopOnMeeting != base.stopOnMeeting || openTracking != base.openTracking
            || linkTracking != base.linkTracking || utmTracking != base.utmTracking || unsubscribeHeader != base.unsubscribeHeader
        return text || audience || schedule || pace || rules
    }

    // MARK: Wire

    static func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    private var rampFields: WorkspaceDocument {
        var out: WorkspaceDocument = ["warmup_graduation": .bool(ramp == .replies), "ramp_enabled": .bool(ramp == .schedule)]
        if ramp == .schedule {
            out["ramp_start"] = .integer(rampStart)
            out["ramp_increment"] = .integer(rampIncrement)
            out["ramp_ceiling"] = .integer(rampCeiling)
        }
        return out
    }

    /// Left out at the server's defaults, so an older server is never asked for what it can't keep.
    private var allocationFields: WorkspaceDocument {
        allocation == SenderAllocation() || allocation.issue != nil ? [:] : allocation.fields
    }

    /// Today's quick create, unchanged: fields left out keep the server's defaults.
    func quickBody() -> WorkspaceDocument {
        var body: WorkspaceDocument = [
            "name": .string(trimmedName),
            "daily_limit": .integer(dailyLimit),
            "stop_on_reply": .bool(stopOnReply),
            "open_tracking": .bool(openTracking),
            "link_tracking": .bool(linkTracking),
        ]
        if !trimmedDescription.isEmpty { body["description"] = .string(trimmedDescription) }
        if let folderID { body["folder_ids"] = .strings([folderID]) }
        return body
    }

    /// `POST /campaigns` for the guided setup, the web wizard's shape; the server derives thread replies from the subjects.
    func guidedBody(now: Date = .now) -> WorkspaceDocument {
        var body: WorkspaceDocument = [
            "name": .string(effectiveName(now: now)),
            "stop_on_reply": .bool(stopOnReply),
            "stop_on_meeting": .bool(stopOnMeeting),
            "timezone_mode": .string(recipientTime ? "recipient" : "campaign"),
            "days": .integer(days),
            "start_time": .string(Self.clock(startMinutes)),
            "end_time": .string(Self.clock(endMinutes)),
            "daily_limit": .integer(dailyLimit),
            "open_tracking": .bool(openTracking),
            "link_tracking": .bool(linkTracking),
            "utm_tracking": .bool(utmTracking),
            "unsubscribe_header": .bool(unsubscribeHeader),
        ]
        body.merge(rampFields) { _, new in new }
        body.merge(allocationFields) { _, new in new }
        if !trimmedDescription.isEmpty { body["description"] = .string(trimmedDescription) }
        if !timezone.isEmpty { body["timezone"] = .string(timezone) }
        if !tagIDs.isEmpty { body["email_tag_ids"] = .strings(tagIDs) }
        if let folderID { body["folder_ids"] = .strings([folderID]) }
        if startLater { body["start_date"] = .string(startAt.formatted(.iso8601)) }
        let steps: [WorkspaceDocument] = written.enumerated().map { index, email in
            [
                "name": .string("Step \(index + 1)"),
                "subject": .string(email.subject),
                "body_html": .string(email.copy.text("body_html")),
                "body_plain": .string(email.plain),
                "body_code": .bool(email.copy.flag("body_code")),
                "wait_after": .integer(index == 0 ? 0 : max(0, email.wait)),
            ]
        }
        if !steps.isEmpty { body["steps"] = .records(steps) }
        return body
    }

    /// The projection's own keys (`CampaignEstimateRequest.draft`), with no campaign id.
    func estimateDocument(now: Date = .now) -> WorkspaceDocument {
        var doc: WorkspaceDocument = [
            "segment_ids": .strings(segmentIDs),
            "email_tag_ids": .strings(tagIDs),
            "days": .integer(days),
            "timezone": .string(timezone),
            "start_time": .string(Self.clock(startMinutes)),
            "end_time": .string(Self.clock(endMinutes)),
            "step_waits": .array(written.dropFirst().map { .integer(max(0, $0.wait)) }),
        ]
        if CampaignEstimateRequest.dailyLimits.contains(dailyLimit) { doc["daily_limit"] = .integer(dailyLimit) }
        if startLater, startAt > now { doc["start_date"] = .string(startAt.formatted(.iso8601)) }
        if rampIssue == nil { doc.merge(rampFields) { _, new in new } }
        doc.merge(allocationFields) { _, new in new }
        return doc
    }

    // MARK: Summaries

    var daysLabel: String {
        if days == Self.everyDay { return "Every day" }
        if days == Self.weekdays { return "Weekdays" }
        let on = Self.dayNames.enumerated().filter { days & (1 << $0.offset) != 0 }.map { String($0.element.prefix(3)) }
        return on.isEmpty ? "No days" : on.joined(separator: ", ")
    }

    var rampLabel: String {
        switch ramp {
        case .schedule: "\(rampStart)/day, +\(rampIncrement) a day up to \(rampCeiling)"
        case .replies, .full: ramp.label
        }
    }

    var rulesLabel: String {
        let on = [stopOnReply ? "stop on reply" : nil, stopOnMeeting ? "stop on meeting" : nil,
                  openTracking ? "opens" : nil, linkTracking ? "clicks" : nil, utmTracking ? "UTM" : nil,
                  unsubscribeHeader ? "unsubscribe header" : nil].compactMap { $0 }
        guard let first = on.first else { return "All off" }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + on.dropFirst()).joined(separator: ", ")
    }
}

/// The guided setup's pages, in order.
enum CampaignGuidedPage: Int, CaseIterable, Identifiable {
    case leads, emails, schedule, senders, review
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .leads: "Leads"
        case .emails: "Emails"
        case .schedule: "Schedule"
        case .senders: "Senders"
        case .review: "Review"
        }
    }

    var symbol: String {
        switch self {
        case .leads: "person.2"
        case .emails: "envelope"
        case .schedule: "calendar"
        case .senders: "tray.full"
        case .review: "checkmark.seal"
        }
    }
}
