import SwiftUI

/// Cloud link operator access: the manage-settings admin bit on an MFA-verified session, like web `useInstanceAdmin` (`is_admin` is too broad).
enum CloudOperatorAccess: Equatable {
    case allowed
    case needsSecondFactor
    case notOperator
    /// An older server didn't report it, so nothing is offered on a guess.
    case unreported

    /// `models.AdminPermManageSettings`, bit 14.
    static let manageSettingsBit: UInt64 = 1 << 14

    init(_ user: User?) {
        guard let user, let permissions = user.adminPermissions else {
            self = .unreported
            return
        }
        guard permissions & Self.manageSettingsBit != 0 else {
            self = .notOperator
            return
        }
        switch user.sessionMFAVerified {
        case true?: self = .allowed
        case false?: self = .needsSecondFactor
        case nil: self = .unreported
        }
    }

    var allowed: Bool { self == .allowed }

    var explanation: String {
        switch self {
        case .allowed:
            return ""
        case .needsSecondFactor:
            return "You administer this server, but this session didn't verify a second factor. Turn on two-factor authentication or add a passkey under Settings > Security, then sign out and in again."
        case .notOperator:
            return "Only an administrator of this server who can manage its settings does this. Ask them if it needs doing."
        case .unreported:
            return "This server doesn't say whether you administer it, so the app doesn't offer this. An administrator of this server can do it, or update the server first."
        }
    }

    /// An operator-route refusal that means this session can't act there, explained the same way.
    static func refusal(_ error: Error) -> String? {
        guard let failure = error as? APIError else { return nil }
        if failure.code == "admin_mfa_required" { return CloudOperatorAccess.needsSecondFactor.explanation }
        if case .server(403, let payload) = failure,
           ["admin access required", "insufficient admin permissions"].contains(payload?.message ?? "") {
            return CloudOperatorAccess.notOperator.explanation
        }
        return nil
    }
}

extension SessionStore {
    /// Instance-operator access for the signed-in account, read fresh at each use.
    var cloudOperator: CloudOperatorAccess { CloudOperatorAccess(user) }
}

/// What Cloud warmup is doing for one row of `GET /cloud-link/mailboxes`, resolved as the web's `resolveMailboxWarmup` does.
enum CloudWarmupActivity: Equatable {
    case notEnrolled, removing, needsCredential, connecting
    /// Enrolled, but Cloud's report for it didn't arrive.
    case unreported
    case inactive, off, paused, receiveOnly, active

    init(_ row: WorkspaceDocument) {
        guard row.flag("enrolled") else {
            self = row.text("enrollment_state") == "pending_enroll" ? .connecting : .notEnrolled
            return
        }
        if row.text("enrollment_state") == "pending_remove" { self = .removing; return }
        if row.text("executor") == "instance" { self = .needsCredential; return }
        if row.text("enrollment_state") == "pending_enroll" { self = .connecting; return }
        guard let report = CloudWarmupReport(row) else { self = .unreported; return }
        if !report.status.isEmpty, report.status != "active" { self = .inactive; return }
        guard let warmup = report.warmup, warmup.enabled, report.participation?.mode != "off" else { self = .off; return }
        if warmup.paused { self = .paused; return }
        if let participation = report.participation, !participation.send {
            self = participation.receive ? .receiveOnly : .off
            return
        }
        self = .active
    }

    var title: String {
        switch self {
        case .notEnrolled: "Not enrolled"
        case .removing: "Removal pending"
        case .needsCredential: "Waiting for its credential"
        case .connecting: "Enrollment pending"
        case .unreported: "Status unavailable"
        case .inactive: "Cloud mailbox off"
        case .off: "Warmup off"
        case .paused: "Paused"
        case .receiveOnly: "Receiving only"
        case .active: "Warming"
        }
    }

    var tone: Color {
        switch self {
        case .notEnrolled, .off, .inactive: WTheme.inkSecondary
        case .paused, .receiveOnly: WTheme.paused
        case .removing, .connecting, .needsCredential, .unreported: WTheme.warning
        case .active: WTheme.positive
        }
    }

    /// Cloud's report is here and the mailbox is on there, so pause or resume can apply.
    var pausable: Bool { [.active, .paused, .receiveOnly, .off].contains(self) }
    var resumes: Bool { [.paused, .receiveOnly, .off].contains(self) }
    /// Enrollment or removal is still finishing, so another change waits.
    var settling: Bool { self == .removing || self == .connecting }
}

/// Cloud's `PoolLinkMailboxState` read strictly (nil if malformed); an omitted `warmup` or `participation` is valid, as in Go and web.
struct CloudWarmupReport: Equatable {
    struct Warmup: Equatable {
        var enabled: Bool
        var paused: Bool
        var target: Int?
        var ceiling: Int?
        var daysActive: Int?
        var partnerReachable: Int?
        var partnerRampTarget: Int?
        var sendFailure: String?
    }

    struct Participation: Equatable {
        var mode: String
        var send: Bool
        var receive: Bool
    }

    var status: String
    var sentToday: Int?
    var warmup: Warmup?
    var participation: Participation?

    init?(_ row: WorkspaceDocument) {
        guard case .object(let cloud)? = row["cloud"] else { return nil }
        switch cloud["status"] {
        case nil: status = ""
        case .string(let value)?: status = value
        default: return nil
        }
        guard let sent = Self.count(cloud, "sent_today") else { return nil }
        sentToday = sent
        switch cloud["warmup"] {
        case nil, .null?: warmup = nil
        case .object(let block)?:
            guard case .bool(let enabled)? = block["enabled"], case .bool(let paused)? = block["paused"],
                  let target = Self.count(block, "target_volume"), let ceiling = Self.count(block, "max_volume"),
                  let days = Self.count(block, "days_active") else { return nil }
            var read = Warmup(enabled: enabled, paused: paused, target: target, ceiling: ceiling, daysActive: days)
            if case .object(let limit)? = block["partner_limit"], let reachable = Self.count(limit, "reachable").flatMap({ $0 }),
               let ramp = Self.count(limit, "ramp_target").flatMap({ $0 }) {
                read.partnerReachable = reachable
                read.partnerRampTarget = ramp
            }
            if case .object(let failure)? = block["send_failure"], case .string(let message)? = failure["message"], !message.isEmpty {
                read.sendFailure = message
            }
            warmup = read
        default: return nil
        }
        switch cloud["participation"] {
        case nil, .null?: participation = nil
        case .object(let block)?:
            guard case .string(let mode)? = block["mode"], case .bool(let send)? = block["send"],
                  case .bool(let receive)? = block["receive"] else { return nil }
            participation = Participation(mode: mode, send: send, receive: receive)
        default: return nil
        }
    }

    /// An omitted count reads as unreported (`.some(nil)`); a wrong type or a negative or fractional one fails (`nil`).
    private static func count(_ document: WorkspaceDocument, _ key: String) -> Int?? {
        switch document[key] {
        case nil, .null?: return .some(nil)
        case .number?:
            guard let value = Int(document.text(key)), value >= 0 else { return nil }
            return .some(value)
        default: return nil
        }
    }
}

/// The linked Cloud workspace's plan as `GET /cloud-link` reports it; read only.
struct CloudPlanFacts: Equatable {
    var reported: Bool
    var subscriptionRequired: Bool
    var limit: Int?
    var enrolled: Int?

    init(status: WorkspaceDocument) {
        let plan = status.object("info").object("plan")
        reported = !plan.isEmpty
        subscriptionRequired = plan.flag("subscription_required")
        if case .number? = plan["mailbox_limit"] { limit = plan.int("mailbox_limit") } else { limit = nil }
        if case .number? = plan["enrolled"] { enrolled = plan.int("enrolled") } else { enrolled = nil }
    }

    var full: Bool {
        guard let limit, let enrolled else { return false }
        return enrolled >= limit
    }

    /// One line for a confirmation that adds a mailbox to Cloud.
    var addingLine: String {
        guard reported else { return "Cloud's plan wasn't reported, so Cloud may refuse it." }
        if subscriptionRequired { return "The Cloud workspace takes no new mailboxes until it has a paid plan." }
        if let limit, let enrolled {
            return full ? "The Cloud workspace's plan is full (\(enrolled) of \(limit)), so Cloud may refuse it." : "The Cloud workspace's plan has \(enrolled) of \(limit) mailboxes in use."
        }
        return "The Cloud workspace's plan has no mailbox limit."
    }

    /// Why nothing new can be added, or nil when Cloud didn't say so.
    var refusal: String? {
        subscriptionRequired ? "The Cloud workspace takes no new mailboxes until it has a paid plan. Mailboxes already there keep warming. Plans are chosen on Warmbly Cloud, not in this app." : nil
    }
}
