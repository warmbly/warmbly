import Foundation
import Observation

/// A credit-using request and its Idempotency-Key per member, workspace and server, so a confirmed retry sends identical bytes.
@MainActor @Observable
final class ConnectorCharge {
    private static var records: [String: ConnectorCharge] = [:]

    /// The record for `path`, shared by every screen that sends to it.
    static func at(_ path: String) -> ConnectorCharge {
        if let known = records[path] { return known }
        let made = ConnectorCharge()
        records[path] = made
        return made
    }

    /// Sign-out: every kept request, key and notice is forgotten, including records a screen still holds.
    static func clearAll() {
        for charge in records.values {
            charge.attempts.retireAll()
            charge.revision += 1
        }
        records = [:]
    }

    @ObservationIgnored private let attempts = KeptAttempts()
    /// Bumped when the records are cleared, so views reading `notice` redraw.
    private(set) var revision = 0

    /// Deterministic bytes (sorted keys), so one request always encodes to itself.
    static func encode(_ value: some Encodable) throws -> Data { try SendAttempt.encode(value) }

    /// The kept attempt for `owner`, if one was ever made.
    func kept(for owner: WorkspaceOwner?) -> KeptAttempt? {
        _ = revision
        return attempts.peek(owner)
    }

    /// What a control drawn now for `owner` would send: a replay, a reviewed start-over or a fresh request.
    func dispatch(_ path: String, body: Data, owner: WorkspaceOwner?) -> KeptAttempt.Dispatch? {
        guard let owner else { return nil }
        return attempts.at(owner).dispatch(path, body: body)
    }

    /// What to show while the last attempt for `owner` may have run, or nil.
    func notice(for owner: WorkspaceOwner?) -> String? {
        guard let kept = kept(for: owner), kept.mayHaveRun else { return nil }
        if kept.unknown {
            return "An earlier request may have run and used credits, and Warmbly can't confirm it. Check the results before running it again."
        }
        if kept.lastOutcome == .processing { return "An earlier request is still running. Running it again unchanged shows how it ended." }
        return "An earlier request may have run. Running it again unchanged asks for that answer under its original key while the server still remembers it."
    }

    /// Sends exactly the tapped request. `accept` says whether a success carries the record the endpoint promises.
    func send(_ api: APIClient, _ dispatch: KeptAttempt.Dispatch, accept: (WorkspaceValue) -> Bool,
              preflight: @MainActor () async throws -> Void = {}) async throws -> WorkspaceValue {
        guard let owner = WorkspaceContext.owner else { throw RequestScopeError.workspaceUnconfirmed }
        if attempts.peek(owner) == nil { revision += 1 }
        do {
            return try await attempts.at(owner).send(api, dispatch, accept: accept, preflight: preflight)
        } catch let refusal as KeptAttempt.Refusal {
            throw refusal == .earlierMayHaveRun ? ConnectorChargeError.earlierMayHaveRun : refusal
        } catch let open as KeptAttempt.Uncertain {
            throw WorkspaceIssue(Self.message(open))
        }
    }

    private static func message(_ open: KeptAttempt.Uncertain) -> String {
        if open.refused {
            return open.underlying.localizedDescription + " An earlier request may still have run and used credits; check the results before running it again."
        }
        switch open.outcome {
        case .retrySafe:
            return "Warmbly didn't hear back, so this request may already have run and used credits. Running it again without changes asks for that answer under its original key while the server still remembers it. Changing it first asks before a new request."
        case .processing:
            return "The provider request is still running. Wait a moment, then run it again without changes to see how it ended."
        case .unknown, .notSent:
            let prefix = (open.underlying as? RequestScopeError).map { $0.localizedDescription + " " } ?? ""
            return prefix + "Warmbly can't tell whether this request ran or used credits. Check the results before running it again."
        }
    }
}

enum ConnectorChargeError: LocalizedError, Equatable {
    /// A changed request, or a new sign-in, while an earlier attempt may have run; the member has to choose it.
    case earlierMayHaveRun

    var errorDescription: String? {
        "An earlier request may already have run and used credits, so nothing was sent. Review the results, then confirm a new request if you still want one."
    }
}

/// One success check per credit-using operation, shared by every screen that sends it.
enum ConnectorAnswer {
    /// A real, nonzero UUID carried as a string; anything else is not an id.
    static func uuid(_ value: WorkspaceValue?) -> UUID? {
        guard case .string(let raw)? = value, let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)),
              id != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) else { return nil }
        return id
    }

    /// An optional id: absent or null passes for older servers, a present one must be a UUID equal to `expected`.
    private static func optionalID(_ value: WorkspaceValue?, equals expected: String?) -> Bool {
        switch value {
        case nil, .null?: return true
        default:
            guard let id = uuid(value), let expected else { return false }
            return UUID(uuidString: expected) == id
        }
    }

    /// `models.ApolloEnrichmentRun` for the reviewed connection, workspace and member.
    static func apolloRun(_ answer: WorkspaceValue, connectionID: String, owner: WorkspaceOwner?) -> ContactApolloRun? {
        guard let owner, case .object(let run) = answer, let id = uuid(run["id"]) else { return nil }
        guard optionalID(run["connection_id"], equals: connectionID),
              optionalID(run["organization_id"], equals: owner.orgID),
              optionalID(run["requested_by_user_id"], equals: owner.userID) else { return nil }
        var total: Int?
        switch run["total"] {
        case nil, .null?: total = nil
        case .number(let n)?: total = NSDecimalNumber(decimal: n).intValue
        default: return nil
        }
        switch run["status"] {
        case nil, .null?, .string?: break
        default: return nil
        }
        return ContactApolloRun(id: id.uuidString.lowercased(), status: run.text("status"), total: total)
    }

    /// `models.CompanyEnrichContactResult`: the reviewed contact back, and `updated_fields` as null or a list of strings.
    static func companyEnrichContact(_ answer: WorkspaceValue, contactID: String) -> Bool {
        guard case .object(let record) = answer, let asked = UUID(uuidString: contactID),
              case .object(let contact)? = record["contact"], uuid(contact["id"]) == asked else { return false }
        switch record["updated_fields"] {
        case .null?: return true
        case .array(let items)?: return items.allSatisfy { if case .string = $0 { true } else { false } }
        default: return false
        }
    }
}
