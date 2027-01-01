import Foundation

/// The sign-in, server, workspace, role and grants a read started under; nothing loaded under one is shown under another.
struct AnalyticsAccess: Equatable, Sendable {
    /// `SessionStore.shellIdentity` plus the server origin; changes with the account, workspace, owner, role, grants or server.
    var context: String
    var canView: Bool
    var restricted: Bool
    /// `GET emails` (brand and avatar) and `GET campaigns` (the filter sheet) need View campaigns.
    var canViewCampaigns: Bool
    var canViewContacts: Bool

    @MainActor
    init(session: SessionStore) {
        context = session.shellIdentity + "|" + APIClient.originKey()
        canView = session.workspaceOwner != nil && session.can(.viewAnalytics)
        restricted = session.restricted
        canViewCampaigns = session.can(.viewCampaigns)
        canViewContacts = !session.restricted && session.can(.viewContacts)
    }

    /// Workspace-wide reads (deliverability, warmup, placement) are outside a restricted member's grants.
    var readsWorkspace: Bool { canView && !restricted }
}

/// Why a read failed, typed so the screen can tell missing access from a passing outage.
enum AnalyticsFailure: Equatable, Sendable {
    /// 403: the role or the member's limited scope does not cover it. Retrying will not help.
    case noAccess(String)
    /// 404: the record or a filtered campaign is gone or outside this workspace.
    case notFound(String)
    /// 400: the server refused the question as asked.
    case rejected(String)
    /// Network, rate limit or a server error: the same read may work in a moment.
    case transient(String)
    /// The answer arrived but could not be read.
    case unreadable(String)

    /// Nil for a read that was cancelled or overtaken by a sign-in, server or workspace change; nothing is shown for those.
    init?(_ error: Error) {
        if error is CancellationError || error is RequestScopeError { return nil }
        if let url = error as? URLError, url.code == .cancelled { return nil }
        guard let api = error as? APIError else {
            self = .transient(error.localizedDescription)
            return
        }
        let message = api.localizedDescription
        switch api {
        case .server(403, _), .unauthorized:
            self = .noAccess(api.code == "member_access_restricted"
                ? "Your access is limited to selected campaigns and mailboxes, and this is outside it."
                : message)
        case .server(404, _): self = .notFound(message)
        case .server(400, _), .server(409, _), .server(422, _): self = .rejected(message)
        case .decoding: self = .unreadable(message)
        case .network, .rateLimited, .server, .notConfigured: self = .transient(message)
        }
    }

    var message: String {
        switch self {
        case let .noAccess(text), let .notFound(text), let .rejected(text), let .transient(text), let .unreadable(text): text
        }
    }

    var isTransient: Bool { if case .transient = self { true } else { false } }
    var isNoAccess: Bool { if case .noAccess = self { true } else { false } }
    var isNotFound: Bool { if case .notFound = self { true } else { false } }
    /// A retry can change the outcome; a missing permission cannot.
    var retriable: Bool {
        switch self {
        case .noAccess, .rejected: false
        case .notFound, .transient, .unreadable: true
        }
    }

    var title: String {
        switch self {
        case .noAccess: "Not available to you"
        case .notFound: "No longer available"
        case .rejected: "Couldn't ask for this"
        case .transient: "Couldn't load"
        case .unreadable: "Couldn't read the answer"
        }
    }

    var symbol: String {
        switch self {
        case .noAccess: "lock.fill"
        case .notFound: "questionmark.folder"
        default: "exclamationmark.triangle.fill"
        }
    }
}

/// One section's answer, shown only for its own `key`; a transient failure of that same key keeps it, marked stale.
struct AnalyticsSlot<Value> {
    private(set) var value: Value?
    private(set) var key: String?
    private(set) var failure: AnalyticsFailure?
    private(set) var loading = false
    private(set) var loadedAt: Date?

    /// The value is from an earlier answer to this question and the latest attempt failed.
    var isStale: Bool { value != nil && failure != nil }

    /// Starts a read of `key`; another question's answer is dropped before it is asked.
    mutating func begin(_ key: String) {
        if self.key != key {
            value = nil
            self.key = nil
            loadedAt = nil
        }
        failure = nil
        loading = true
    }

    mutating func succeed(_ key: String, _ value: Value) {
        self.value = value
        self.key = key
        failure = nil
        loading = false
        loadedAt = .now
    }

    /// Keeps the previous answer only when it answers the same question and the failure is passing.
    mutating func fail(_ key: String, _ failure: AnalyticsFailure) {
        if !(failure.isTransient && self.key == key) {
            value = nil
            self.key = nil
            loadedAt = nil
        }
        self.failure = failure
        loading = false
    }

    mutating func cancel() { loading = false }

    mutating func clear() { self = AnalyticsSlot() }
}

/// How much of a paged list was read.
enum AnalyticsListExtent: Equatable, Sendable {
    case complete
    /// More rows are available from `cursor`.
    case more(cursor: String)
    /// The server said there is more but gave no usable way to it (missing, repeated or empty-page cursor).
    case broken(String)

    var isComplete: Bool { self == .complete }
}

enum AnalyticsWindow {
    /// The UTC days a period covers ending today, as the dashboard counts them.
    static func utcDays(_ days: Int, now: Date = .now) -> (from: String, to: String) {
        let today = TrendDay.utc.startOfDay(for: now)
        let start = TrendDay.utc.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        return (AnalyticsDay.string(from: start), AnalyticsDay.string(from: today))
    }
}
