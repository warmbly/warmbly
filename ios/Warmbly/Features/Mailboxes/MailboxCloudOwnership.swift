import Foundation

/// Whether Warmbly Cloud handles a mailbox on this server, as last read. Nothing unknown is treated as local.
enum MailboxCloudOwnership: Equatable {
    /// Hosted, or a server without the Cloud link service: warmup is this server's.
    case notApplicable
    /// The member's role can't read the link, so it isn't known here.
    case hidden
    case checking
    /// The link couldn't be read.
    case unknown(String)
    /// Self-hosted, and this mailbox isn't enrolled (linked or not). The row is its link entry when linked.
    case local(WorkspaceDocument?)
    /// Enrolled in this server's Warmbly Cloud link; the row is the link's report for it.
    case cloud(WorkspaceDocument)

    /// Known for certain, so an action can say what it does.
    var isKnown: Bool {
        switch self {
        case .notApplicable, .local, .cloud: true
        case .hidden, .checking, .unknown: false
        }
    }

    var row: WorkspaceDocument? {
        switch self {
        case .local(let row): row
        case .cloud(let row): row
        default: nil
        }
    }

    var isEnrolled: Bool {
        if case .cloud = self { return true }
        return false
    }

    /// Warmbly Cloud keeps the warmup settings, matching the server's routing of warmup edits.
    var ownsWarmupSettings: Bool {
        guard case .cloud(let row) = self else { return false }
        return MailboxCloudLink.ownsSettings(row)
    }

    /// What a disconnect decides, compared before posting so the member gets the effect they approved.
    var disconnectKind: MailboxCloudDisconnect? {
        switch self {
        case .notApplicable, .local: .local
        case .cloud(let row): row.flag("managed") ? MailboxCloudDisconnect.cloudSignIn : MailboxCloudDisconnect.cloudEnrolled
        case .hidden, .checking, .unknown: nil
        }
    }
}

/// The Cloud side of removing a mailbox from this server.
enum MailboxCloudDisconnect: Equatable {
    case local
    /// Enrolled; its Cloud enrollment and any Cloud-held credential are released first.
    case cloudEnrolled
    /// Signed in through Warmbly Cloud; the mailbox and sign-in stay in the Cloud workspace.
    case cloudSignIn

    var touchesCloud: Bool { self != .local }
}

/// One read of this server's Warmbly Cloud link: `GET /cloud-link` then `GET /cloud-link/mailboxes`.
struct MailboxCloudLink: Equatable {
    enum Read: Equatable {
        case notApplicable
        case hidden
        case failed(String)
        case unlinked
        case linked(MailboxCloudLink)
    }

    var reachable: Bool
    var error: String
    var rows: [String: WorkspaceDocument]
    var readAt: Date

    /// Reads the Cloud link; only 501/404 on the status route means no Cloud, any other unreadable or failed answer stays failed.
    static func read(_ api: APIClient) async -> Read {
        let unreadable = "Warmbly Cloud's link answered in a form the app can't read, so it isn't treated as local."
        let org = WorkspaceContext.owner?.orgID.lowercased()
        let status: WorkspaceValue
        do {
            status = try await api.get("cloud-link")
        } catch {
            return failure(error, serviceRoute: true)
        }
        guard case .object(let root) = status, case .bool(let connected)? = root["connected"] else { return .failed(unreadable) }
        var legacy = false
        switch root["legacy_connected"] {
        case nil: break
        case .bool(let value)?: legacy = value
        default: return .failed(unreadable)
        }
        // A legacy instance-wide link omits organization_id; a supplied one must be this workspace's.
        switch root["link"] {
        case nil, .null?: break
        case .object(let link)?:
            switch link["organization_id"] {
            case nil, .null?: break
            case .string(let linked)?:
                guard UUID(uuidString: linked) != nil, org.map({ linked.lowercased() == $0 }) ?? true else { return .failed(unreadable) }
            default: return .failed(unreadable)
            }
        default: return .failed(unreadable)
        }
        if let value = root["reachable"] { guard case .bool = value else { return .failed(unreadable) } }
        guard connected || legacy else { return .unlinked }
        let page: WorkspaceValue
        do {
            page = try await api.get("cloud-link/mailboxes")
        } catch {
            return failure(error, serviceRoute: false)
        }
        guard case .object(let envelope) = page, case .array(let items)? = envelope["data"] else { return .failed(unreadable) }
        var rows: [String: WorkspaceDocument] = [:]
        for item in items {
            guard case .object(let row) = item, readable(row, org: org) else { return .failed(unreadable) }
            let key = row.recordID.lowercased()
            guard rows[key] == nil else { return .failed(unreadable) }
            rows[key] = row
        }
        return .linked(MailboxCloudLink(reachable: root.flag("reachable"), error: root.text("error"), rows: rows, readAt: .now))
    }

    /// A row the ownership rules can rely on, shared with the Cloud page. A malformed nested report only leaves its activity unreported.
    static func readable(_ row: WorkspaceDocument, org: String?) -> Bool {
        guard case .string(let id)? = row["id"], UUID(uuidString: id) != nil, case .bool? = row["enrolled"] else { return false }
        if let value = row["organization_id"] {
            guard case .string(let owner) = value, org.map({ owner.lowercased() == $0 }) ?? true else { return false }
        }
        for key in ["enrollment_state", "executor", "settings_observed_at", "email", "provider"] {
            if let value = row[key] { guard case .string = value else { return false } }
        }
        for key in ["managed", "legacy", "independent_smtp"] {
            if let value = row[key] { guard case .bool = value else { return false } }
        }
        if let value = row["cloud"] {
            switch value {
            case .null, .object: break
            default: return false
            }
        }
        return true
    }

    private static func failure(_ error: Error, serviceRoute: Bool) -> Read {
        guard let failure = error as? APIError else { return .failed(error.localizedDescription) }
        switch failure.httpStatusForMailbox {
        // Only the status route shows a missing service; after a connected status a failed list stays a failure.
        case 501 where serviceRoute, 404 where serviceRoute: return .notApplicable
        case 403: return .hidden
        default: return .failed(failure.localizedDescription)
        }
    }

    static func ownership(_ read: Read, id: String) -> MailboxCloudOwnership {
        switch read {
        case .notApplicable: return .notApplicable
        case .hidden: return .hidden
        case .failed(let message): return .unknown(message)
        case .unlinked: return .local(nil)
        case .linked(let link):
            guard let row = link.rows[id.lowercased()], WorkspaceRecord.same(row, id) else {
                return .unknown("Warmbly Cloud's list doesn't include this mailbox yet. Refresh to check again.")
            }
            return row.flag("enrolled") ? .cloud(row) : .local(row)
        }
    }

    /// Mirrors the server: a first enrollment still in flight, or one being removed, leaves settings here.
    static func ownsSettings(_ row: WorkspaceDocument) -> Bool {
        switch row.text("enrollment_state") {
        case "pending_remove": return false
        case "pending_enroll": return !row.text("settings_observed_at").isEmpty
        default: return row.flag("enrolled")
        }
    }

    static func date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return precise.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }

    /// Settings mirrored longer ago than this read as old.
    static let staleAfter: TimeInterval = 6 * 3600

    /// The confirmation sentence for one or more mailboxes, by what each disconnect does.
    static func disconnectText(_ kind: MailboxCloudDisconnect, email: String) -> String {
        switch kind {
        case .local:
            return "Disconnect \(email)? This deletes its imported mail, warmup history, credentials and any scheduled send here, and cannot be undone."
        case .cloudEnrolled:
            return "Disconnect \(email)? Warmbly Cloud warms it, so its Cloud enrollment is released first and Cloud's copy of its credential is deleted. Then its imported mail, warmup history, credentials and scheduled sends here are deleted. If Cloud can't be reached, nothing is removed."
        case .cloudSignIn:
            return "Disconnect \(email) from this server and stop its Cloud warmup? It signed in through Warmbly Cloud: its mailbox, sign-in and history stay in your Warmbly Cloud workspace. Its imported mail, warmup history and scheduled sends here are deleted. If Cloud can't be reached, nothing is removed."
        }
    }
}

/// Warmup numbers from whoever warms the mailbox, like web `resolveMailboxWarmup`; unreported counts stay nil, never zero.
struct MailboxWarmupFacts: Equatable {
    enum Source: Equatable { case local, cloud, unknown }

    var source: Source
    var sentToday: Int?
    var target: Int?
    var ceiling: Int?
    var daysActive: Int?
    /// Cloud's own notes; local ones are read from the analytics where they are shown.
    var partnerReachable: Int?
    var partnerRampTarget: Int?
    var sendFailure: String?

    static let unknown = MailboxWarmupFacts(source: .unknown)

    private init(source: Source) { self.source = source }

    /// Cloud's report for an enrolled row. Nothing is taken while enrollment or removal settles or its report can't be read.
    init(cloud row: WorkspaceDocument) {
        source = .cloud
        guard ![.removing, .connecting, .needsCredential, .unreported].contains(CloudWarmupActivity(row)),
              let report = CloudWarmupReport(row) else { return }
        sentToday = report.sentToday
        target = report.warmup?.target
        ceiling = report.warmup?.ceiling
        daysActive = report.warmup?.daysActive
        partnerReachable = report.warmup?.partnerReachable
        partnerRampTarget = report.warmup?.partnerRampTarget
        sendFailure = report.warmup?.sendFailure
    }

    /// This server's analytics; the stored ceiling fills in only beside a reported warmup status.
    init(local status: WarmupStatus?, usage: MailboxDailyUsage?, ceiling setting: Int?) {
        source = .local
        // A usage row from an earlier UTC day is not today's count.
        sentToday = status?.currentVolume ?? (usage?.isToday == true ? usage?.warmupSent : nil)
        target = status?.targetVolume
        if let status { ceiling = status.maxVolume ?? setting }
        daysActive = status?.daysActive
    }

    var reported: Bool { sentToday != nil || target != nil || ceiling != nil || daysActive != nil }

    /// "sent/target", the sent count alone, or nil.
    var today: String? {
        guard let sentToday else { return nil }
        return target.map { "\(sentToday)/\($0)" } ?? "\(sentToday)"
    }
}
