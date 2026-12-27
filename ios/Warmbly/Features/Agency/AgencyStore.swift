import SwiftUI

/// The caller's role on an agency's staff; only owners and admins change clients and staff (`AgencyRole.CanManage`).
enum AgencyRole: String, CaseIterable {
    case owner, admin, member

    init(_ raw: String) { self = AgencyRole(rawValue: raw) ?? .member }

    var canManage: Bool { self != .member }

    var title: String {
        switch self {
        case .owner: "Owner"
        case .admin: "Admin"
        case .member: "Member"
        }
    }

    /// The seeded role staff hold in every client workspace.
    var workspaceRole: String { canManage ? "Admin" : "Manager" }

    /// Owners assign admin or member; admins assign member only (`checkAssignable`).
    func assignable() -> [AgencyRole] {
        switch self {
        case .owner: [.admin, .member]
        case .admin: [.member]
        case .member: []
        }
    }

    /// Whether this role may change or remove staff holding `target` (`canChange`).
    func canChange(_ target: AgencyRole) -> Bool {
        switch (self, target) {
        case (_, .owner): false
        case (.owner, _): true
        case (.admin, .member): true
        default: false
        }
    }
}

/// One agency's home for one member, sign-in, server and agency; a refusal clears it, a transient failure keeps it marked stale.
@MainActor @Observable
final class AgencyStore {
    let agencyID: String
    private(set) var agency: WorkspaceDocument = [:]
    private(set) var billingEnabled = false
    private(set) var clients: [WorkspaceDocument] = []
    private(set) var overview: WorkspaceDocument = [:]
    /// Whether `overview` is from the last read; without it client access is unknown and the server decides.
    private(set) var overviewLoaded = false
    private(set) var loaded = false
    private(set) var issue: String?
    /// The agency could not be read for this member at all: refused, gone, or the caller is no longer staff.
    private(set) var lost = false
    /// Who, through which sign-in and server, the agency on screen was read for.
    private(set) var context: MigrationContext?
    private var generation = 0

    init(agencyID: String) { self.agencyID = agencyID }

    var base: String { "agency/\(agencyID)" }
    var name: String { agency.text("name", "Agency") }
    var role: AgencyRole { AgencyRole(agency.text("role")) }
    /// Owners and admins only, and only for an agency read in this scope.
    var canManage: Bool { !agency.isEmpty && role.canManage }
    var canAddClients: Bool { canManage && agency.flag("can_add_clients") }
    var isStale: Bool { loaded && issue != nil && !agency.isEmpty }

    /// Changes whenever the member, agency or role behind what is shown changes; views key their reads on it.
    var scope: Scope { Scope(context: context, role: agency.isEmpty ? nil : role.rawValue) }

    struct Scope: Equatable {
        let context: MigrationContext?
        let role: String?
    }

    /// How far the caller reaches into a client: full, restricted or none (`AgencyClientAccess`); empty when unknown.
    func access(_ orgID: String) -> String {
        overview.rows("clients").first { $0.text("organization_id") == orgID }?.text("access") ?? ""
    }

    func overviewRow(_ orgID: String) -> WorkspaceDocument {
        overview.rows("clients").first { $0.text("organization_id") == orgID } ?? [:]
    }

    func client(_ orgID: String) -> WorkspaceDocument? { clients.first { $0.agencyOrgID == orgID } }

    /// Access by client for the migration screen, only when the overview was read.
    var clientAccess: [String: String] {
        guard overviewLoaded else { return [:] }
        var out: [String: String] = [:]
        for row in overview.rows("clients") { out[row.agencyOrgID] = row.text("access") }
        return out
    }

    /// Drops everything read for an earlier member, sign-in, server or agency.
    func clear() {
        generation += 1
        agency = [:]
        billingEnabled = false
        clients = []
        overview = [:]
        overviewLoaded = false
        loaded = false
        issue = nil
        lost = false
        context = nil
    }

    func load(_ api: APIClient, _ session: SessionStore) async {
        let here = await MigrationContext.current(session, MigrationScope(agencyID: agencyID))
        guard here.userID != nil, here.shown(session) else {
            clear()
            return
        }
        if let context, context != here { clear() }
        generation += 1
        let request = generation
        let base = self.base
        do {
            let (headValue, listValue, summary) = try await here.bound(session) { () -> (WorkspaceValue, WorkspaceValue, WorkspaceValue?) in
                async let head: WorkspaceValue = api.get(base)
                async let list: WorkspaceValue = api.get(base + "/clients")
                let (headValue, listValue) = try await (head, list)
                // The overview reads every client and is the heaviest call; a failure leaves the rest usable.
                let summary: WorkspaceValue? = try? await api.get(base + "/overview")
                return (headValue, listValue, summary)
            }
            try Task.checkCancellation()
            guard request == generation, here.shown(session) else { return }
            let head = headValue.record.object("agency")
            guard head.recordID == agencyID || head.recordID.isEmpty, !head.isEmpty else { throw Self.unreadable }
            agency = head
            billingEnabled = headValue.record.flag("billing_enabled")
            clients = listValue.record.rows("data").sorted {
                $0.text("name").localizedCaseInsensitiveCompare($1.text("name")) == .orderedAscending
            }
            if let summary {
                overview = summary.record
                overviewLoaded = true
            } else {
                // Unknown access is not "no access": rows from an earlier overview would be stale, so they go.
                overview = [:]
                overviewLoaded = false
            }
            context = here
            issue = nil
            lost = false
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            if MigrationStore.transient(error), !agency.isEmpty {
                issue = error.localizedDescription
            } else {
                clear()
                lost = !MigrationStore.transient(error)
                issue = error.localizedDescription
                loaded = true
            }
        }
    }

    static let unreadable = WorkspaceIssue("The agency couldn\u{2019}t be read. Try again.")
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// A client row's workspace id.
    var agencyOrgID: String { text("organization_id") }

    /// Whether `key` holds a value; an absent key and a JSON null both mean "no cap".
    func agencyHas(_ key: String) -> Bool {
        guard let value = self[key] else { return false }
        return value != WorkspaceValue.null
    }

    /// A JSON number as a Double, for dollar amounts the server sends as floats.
    func double(_ key: String) -> Double? {
        guard case .number(let n) = self[key] else { return nil }
        return NSDecimalNumber(decimal: n).doubleValue
    }

    /// A JSON number as an Int64, for send counts that may exceed 32 bits.
    func int64(_ key: String) -> Int64 {
        guard case .number(let n) = self[key] else { return 0 }
        return NSDecimalNumber(decimal: n).int64Value
    }
}

enum AgencyFormat {
    static func usd(_ value: Double) -> String { value.formatted(.currency(code: "USD")) }

    /// A dollar amount from a read, or "Not reported" when the server sent none, which is never shown as $0.
    static func usd(_ doc: WorkspaceDocument, _ key: String) -> String { doc.double(key).map { usd($0) } ?? "Not reported" }

    static func sends(_ value: Int64) -> String { value.formatted(.number) }

    static func cents(_ value: Int64) -> String { usd(Double(value) / 100) }

    static func date(_ raw: String) -> String {
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
        return parsed?.formatted(date: .abbreviated, time: .omitted) ?? ""
    }

    static func status(_ raw: String) -> (String, Color) {
        switch raw {
        case "active": ("Active", WTheme.positive)
        case "trialing": ("Trial", WTheme.accentDeep)
        case "past_due", "unpaid": ("Payment due", WTheme.negative)
        case "canceled": ("Cancelled", WTheme.inkSecondary)
        case "paused": ("Paused", WTheme.warning)
        case "incomplete", "": ("No plan yet", WTheme.inkSecondary)
        default: (raw.workspaceLabel, WTheme.inkSecondary)
        }
    }
}
