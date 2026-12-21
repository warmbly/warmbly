import CryptoKit
import Foundation
import Observation

/// A test recipient's address, checked as the dashboard does (`^[^\s@]+@[^\s@]+\.[^\s@]+$`) within the 320-byte bound.
enum CampaignTestAddress {
    static func valid(_ raw: String) -> Bool {
        let value = raw.trimmedField
        guard !value.isEmpty, value.utf8.count <= 320, !value.contains(where: \.isWhitespace) else { return false }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].count >= 3 else { return false }
        return parts[1].dropFirst().dropLast().contains(".")
    }
}

/// One saved email step as `GET /campaigns/:id/steps` returned it.
struct CampaignTestStep: Equatable, Identifiable {
    let id: String
    /// `updated_at` exactly as the server sent it.
    let stamp: String
    let position: Int
    let title: String
    /// The subject the test carries before the server adds `[TEST] `: a thread reply takes the conversation's.
    let subject: String
    let threadReply: Bool
    /// Whether the subject comes from an earlier step because this one replies in the thread.
    let inheritsSubject: Bool

    /// Email steps only, in the server's order, with subjects resolved like `models.StepSubject`.
    static func emails(_ rows: [WorkspaceDocument]) -> [CampaignTestStep] {
        let isEmail: (WorkspaceDocument) -> Bool = { ["", "email"].contains($0.text("kind")) }
        var out: [CampaignTestStep] = []
        for (index, row) in rows.enumerated() where isEmail(row) && !row.recordID.isEmpty {
            let own = row.text("subject")
            var subject = own
            if row.flag("thread_reply") {
                var conversation = ""
                for earlier in rows[..<index].reversed() where isEmail(earlier) {
                    conversation = earlier.text("subject")
                    if !earlier.flag("thread_reply") { break }
                }
                if !conversation.isEmpty { subject = conversation }
            }
            let position = row.int("position", index + 1)
            out.append(CampaignTestStep(
                id: row.recordID, stamp: row.text("updated_at"), position: position,
                title: row.text("name", "Step \(position)"), subject: subject,
                threadReply: row.flag("thread_reply"), inheritsSubject: subject != own
            ))
        }
        return out
    }

    /// Whether this row is still the version a screen opened at `saved`, to the millisecond.
    func matches(savedAt saved: Date?) -> Bool {
        guard let saved else { return true }
        let parsed = (try? Date(stamp, strategy: .iso8601))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
        guard let parsed else { return false }
        return abs(parsed.timeIntervalSince(saved)) < 0.002
    }
}

/// A mailbox a test can go out from, as `GET /emails` or `GET /emails/:id` returned it.
struct CampaignTestSender: Equatable, Identifiable {
    let id: String
    let email: String
    let name: String
    let status: String
    /// nil when the read did not carry the signature fields.
    let signature: Bool?
    /// A digest of the appended signature's text, so an edit shows without keeping the text.
    private let signatureDigest: String?

    init?(_ row: WorkspaceDocument) {
        guard !row.recordID.isEmpty, !row.text("email").isEmpty else { return nil }
        id = row.recordID
        email = row.text("email")
        name = row.text("name")
        status = row.text("status")
        if row["signature_sync"] == nil {
            signature = nil
            signatureDigest = nil
        } else {
            // finishBody appends the signature only while it syncs and has text.
            let html = row.text("signature_html"), plain = row.text("signature_plain")
            let appended = row.flag("signature_sync") && !(html.trimmedField.isEmpty && plain.trimmedField.isEmpty)
            signature = appended
            signatureDigest = appended
                ? SHA256.hash(data: Data((html + "\u{0}" + plain).utf8)).map { String(format: "%02x", $0) }.joined()
                : nil
        }
    }

    var active: Bool { status.isEmpty || status == "active" }

    /// Whether the same signature, or none, would be appended.
    func sameSignature(as other: CampaignTestSender) -> Bool {
        signature == other.signature && signatureDigest == other.signatureDigest
    }
}

/// The contact a test renders for, read again when the test was reviewed.
struct CampaignTestContact: Equatable {
    let id: String
    let label: String
    let email: String
    /// `updated_at` as read, so an edit to any field after the review is caught.
    let stamp: String

    init?(_ row: WorkspaceDocument) {
        let record = row["contact"]?.record.isEmpty == false ? row.object("contact") : row
        guard !record.recordID.isEmpty else { return nil }
        id = record.recordID
        email = record.text("email")
        stamp = record.text("updated_at")
        let person = record.displayTitle
        label = person.isEmpty || person == id ? (email.isEmpty ? "Contact" : email) : person
    }
}

/// One file `GET /campaigns/:id/attachments` lists for the tested step, without its short-lived link.
struct CampaignTestFile: Equatable, Identifiable {
    let id: String
    /// nil for a file every step carries.
    let stepID: String?
    let name: String
    let size: Int64

    /// The files a test of `stepID` carries, ordered by id; nil when the answer can't be read as that list.
    static func forStep(_ value: WorkspaceValue, campaignID: String, stepID: String) -> [CampaignTestFile]? {
        guard case .object(let root) = value, case .array(let items)? = root["data"], !campaignID.isEmpty else { return nil }
        var out: [CampaignTestFile] = []
        var seen = Set<String>()
        for item in items {
            guard case .object(let row) = item, let id = uuid(row.recordID), seen.insert(id).inserted,
                  row.text("campaign_id").lowercased() == campaignID.lowercased(),
                  case .number(let bytes)? = row["size"], let size = exactSize(bytes), !row.text("filename").isEmpty else { return nil }
            let step: String?
            switch row["step_id"] {
            case nil, .null?: step = nil
            case .string(let raw)?:
                guard let parsed = uuid(raw) else { return nil }
                step = parsed
            default: return nil
            }
            guard step == nil || step == stepID.lowercased() else { continue }
            out.append(CampaignTestFile(id: id, stepID: step, name: row.text("filename"), size: size))
        }
        return out.sorted { $0.id < $1.id }
    }

    /// A canonical lowercase UUID, or nil for anything else.
    private static func uuid(_ raw: String) -> String? {
        UUID(uuidString: raw).map { $0.uuidString.lowercased() }
    }

    /// A nonnegative whole byte count an Int64 holds exactly, as Go's `int64` size is.
    private static func exactSize(_ bytes: Decimal) -> Int64? {
        guard bytes >= 0, let size = Int64(bytes.description), Decimal(size) == bytes else { return nil }
        return size
    }
}

/// Exactly what one test sends.
struct CampaignTestInputs: Equatable {
    let campaignID: String
    let accountID: String
    let recipient: String
    let stepID: String
    let contactID: String?
    /// The reviewed file ids, sorted, sent as `expected_attachment_ids` so the server refuses a changed list.
    var attachmentIDs: [String]? = nil

    var path: String { "campaigns/\(campaignID)/test-email" }

    var body: WorkspaceDocument {
        var fields: WorkspaceDocument = [
            "account_id": .string(accountID), "recipient": .string(recipient), "step_id": .string(stepID)
        ]
        if let contactID { fields["contact_id"] = .string(contactID) }
        if let attachmentIDs { fields["expected_attachment_ids"] = .array(attachmentIDs.map(WorkspaceValue.string)) }
        return fields
    }

    /// Encoded once with sorted keys, so an unchanged resend is the same bytes under the same key.
    func encoded() throws -> Data { try SendAttempt.encode(body) }
}

/// Everything the member approved: read fresh when the review opened, for one member, workspace, server and access.
struct CampaignTestReview: Identifiable, Equatable {
    let id = UUID()
    let campaignName: String
    let step: CampaignTestStep
    let sender: CampaignTestSender
    let contact: CampaignTestContact?
    let textOnly: Bool
    let unsubscribeHeader: Bool
    /// The files the server attaches for this step as reviewed; nil until they are read, and nothing is sent until then.
    var attachments: [CampaignTestFile]?
    let owner: WorkspaceOwner
    let origin: String
    let access: String
    let inputs: CampaignTestInputs

    var recipient: String { inputs.recipient }

    /// The request as sent: the chosen inputs plus the reviewed file ids.
    var request: CampaignTestInputs {
        var out = inputs
        out.attachmentIDs = attachments?.map(\.id)
        return out
    }

    /// Everything reviewed except the sheet's own id, so a re-read review of the same test matches.
    func sameReview(as other: CampaignTestReview) -> Bool {
        campaignName == other.campaignName && step == other.step && sender == other.sender && contact == other.contact
            && textOnly == other.textOnly && unsubscribeHeader == other.unsubscribeHeader && attachments == other.attachments
            && owner == other.owner && origin == other.origin && access == other.access && inputs == other.inputs
    }

    /// The recipient is not the chosen contact, so that contact's fields go to someone else.
    var fieldsLeaveContact: Bool {
        guard let contact else { return false }
        return contact.email.lowercased() != recipient.lowercased()
    }

    @MainActor func current(_ session: SessionStore) -> Bool {
        session.workspaceOwner == owner && !session.isSwitchingOrganization
            && session.shellIdentity == access && APIClient.originKey() == origin
    }
}

/// A campaign's test send and key in memory per member, workspace and server, so an unchanged resend replays instead of mailing twice.
@MainActor @Observable
final class CampaignTestSends {
    /// Whose tests these are: one campaign, for one member and workspace on one server.
    struct Key: Hashable {
        let campaignID: String
        let userID: String
        let orgID: String
        let origin: String
    }

    /// What the server accepted, checked against the reviewed test.
    struct Answer: Equatable {
        let review: CampaignTestReview
        let subject: String
        let at: Date

        var accountID: String { review.inputs.accountID }
        var recipient: String { review.recipient }
        var senderEmail: String { review.sender.email }
    }

    /// What the member tapped, fixed then; a later state of the record never widens it.
    enum Choice: Equatable {
        /// A new test, chosen while the record stood at this revision.
        case fresh(revision: Int)
        /// The kept uncertain test with this key, unchanged.
        case replay(key: String)
    }

    /// One tapped send; a fresh-sign-in rerun of it continues only the key it first went out under.
    @MainActor
    final class Dispatch {
        let choice: Choice
        fileprivate(set) var key: String?
        init(_ choice: Choice) { self.choice = choice }

        fileprivate var required: String? {
            if let key { return key }
            if case let .replay(kept) = choice { return kept }
            return nil
        }
    }

    /// The request that went out: its review, exact bytes, key, sign-in and first send time.
    private struct Kept {
        let review: CampaignTestReview
        let key: String
        let body: Data
        let identity: Int
        let started: Date
    }

    @MainActor @Observable
    fileprivate final class Book {
        var records: [Key: CampaignTestSends] = [:]
    }

    private static let book = Book()

    static func key(_ campaignID: String, _ owner: WorkspaceOwner?) -> Key? {
        guard let owner else { return nil }
        return Key(campaignID: campaignID, userID: owner.userID, orgID: owner.orgID, origin: APIClient.originKey())
    }

    /// The kept record for this member, workspace and server; reading never creates one.
    static func peek(_ campaignID: String, _ owner: WorkspaceOwner?) -> CampaignTestSends? {
        guard let key = key(campaignID, owner) else { return nil }
        return book.records[key]
    }

    /// The record a send goes through, registered so every screen of this scope shares one.
    static func at(_ key: Key) -> CampaignTestSends {
        // Idle records go, so the registry holds only attempts and recent answers.
        let idle = book.records.filter { $0.key != key && !$0.value.holds }.map(\.key)
        for gone in idle { book.records[gone] = nil }
        if let known = book.records[key] { return known }
        let made = CampaignTestSends(key)
        book.records[key] = made
        return made
    }

    /// Sign-out: every kept test, key and receipt goes, including records a sheet or call still holds.
    static func clearAll() {
        for record in book.records.values { record.retire() }
        book.records = [:]
    }

    let key: Key
    @ObservationIgnored private var attempt = SendAttempt()
    @ObservationIgnored private var kept: Kept?
    @ObservationIgnored private var retired = false
    /// Bumped on every change, so views redraw and a choice made earlier can tell it was overtaken.
    private(set) var revision = 0
    /// One send at a time for this scope, across every screen that offers it.
    private(set) var sending = false
    /// The kept test went out under an earlier sign-in, so its key can't be asked about now.
    private(set) var identityLost = false
    private(set) var answer: Answer?

    private init(_ key: Key) { self.key = key }

    private static let answerLifetime: TimeInterval = 3600

    fileprivate var holds: Bool {
        sending || kept != nil || answer.map { Date().timeIntervalSince($0.at) < Self.answerLifetime } == true
    }

    private func retire() {
        retired = true
        attempt.startOver()
        kept = nil
        answer = nil
        identityLost = false
        revision += 1
    }

    /// The review of an attempt that may have gone out.
    var pending: CampaignTestReview? {
        _ = revision
        return attempt.mayHaveSent ? kept?.review : nil
    }

    /// Where the test on its way goes.
    var sendingTo: String? {
        _ = revision
        return sending ? kept?.review.recipient : nil
    }

    /// The key of that attempt, which a replay or a start-over names.
    var pendingKey: String? {
        _ = revision
        return attempt.mayHaveSent ? kept?.key : nil
    }

    /// Nothing more can be learned by resending: the server can't say, the key lapsed or the sign-in changed.
    var unknown: Bool {
        _ = revision
        guard attempt.mayHaveSent, let kept else { return false }
        return identityLost || attempt.outcomeUnknown || !SendAttempt.keyIsLive(since: kept.started)
    }

    /// Sending `review` now asks for the kept attempt's answer under its key: same review, same bytes.
    func replays(_ review: CampaignTestReview) -> Bool {
        _ = revision
        guard !unknown, attempt.mayHaveSent, let kept, let body = try? review.request.encoded() else { return false }
        return kept.review.request.path == review.request.path && kept.body == body && kept.review.sameReview(as: review)
    }

    /// The member checked the attempt with `key` themselves; false when it was settled or replaced meanwhile.
    @discardableResult
    func reconcile(_ key: String) -> Bool {
        guard !retired, !sending, attempt.mayHaveSent, kept?.key == key else { return false }
        attempt.startOver()
        kept = nil
        identityLost = false
        revision += 1
        return true
    }

    func clearAnswer() {
        answer = nil
        revision += 1
    }

    /// Takes the one-send flag first, runs `preflight` under it, then sends exactly the reviewed test.
    func send(_ api: APIClient, _ review: CampaignTestReview, dispatch: Dispatch,
              preflight: @MainActor () async throws -> Void) async throws -> Answer {
        guard !retired else { throw RequestScopeError.signedOut }
        guard let owner = WorkspaceContext.owner, owner == review.owner, owner.userID == key.userID,
              owner.orgID == key.orgID, APIClient.originKey() == key.origin,
              review.inputs.campaignID == key.campaignID else { throw RequestScopeError.workspaceUnconfirmed }
        guard !sending else { throw WorkspaceIssue("A test of this campaign is already on its way. Wait for it to finish.") }
        // A record dropped from the registry meanwhile is never a second, unshared path.
        if let registered = Self.book.records[key], registered !== self { throw CampaignTestError.stale }
        Self.book.records[key] = self
        let body = try review.request.encoded()
        if dispatch.key == nil {
            switch dispatch.choice {
            case let .fresh(seen):
                guard seen == revision, !attempt.mayHaveSent else { throw CampaignTestError.stale }
            case let .replay(wanted):
                guard let kept, kept.key == wanted, kept.body == body, kept.review.sameReview(as: review), attempt.mayHaveSent, !unknown else { throw CampaignTestError.stale }
            }
        } else {
            // A fresh-sign-in rerun: only the bytes already sent under that key.
            guard let kept, kept.key == dispatch.key, kept.body == body, kept.review.sameReview(as: review),
                  SendAttempt.keyIsLive(since: kept.started) else {
                throw CampaignTestError.stale
            }
        }
        sending = true
        revision += 1
        defer {
            sending = false
            revision += 1
        }
        let identity: Int
        if let bound = WorkspaceContext.identity { identity = bound } else { identity = await api.identity }
        guard !retired else { throw RequestScopeError.signedOut }
        if let kept, kept.identity != identity {
            if attempt.mayHaveSent {
                identityLost = true
                throw CampaignTestError.earlierMayHaveSent
            }
            if dispatch.key != nil { throw CampaignTestError.stale }
            attempt.startOver()
            self.kept = nil
        }
        // A new review never reuses a key kept for another one, even one that can't have gone out.
        if dispatch.key == nil, !attempt.mayHaveSent, let kept, !kept.review.sameReview(as: review) {
            attempt.startOver()
            self.kept = nil
        }
        try await preflight()
        guard !retired else { throw RequestScopeError.signedOut }
        let prepared: SendAttempt.Prepared
        do {
            prepared = try attempt.prepare(review.request.path, body: body)
        } catch {
            throw CampaignTestError.earlierMayHaveSent
        }
        if let required = dispatch.required, prepared.key != required { throw CampaignTestError.stale }
        if kept?.key != prepared.key {
            kept = Kept(review: review, key: prepared.key, body: prepared.body, identity: identity, started: Date())
        }
        dispatch.key = prepared.key
        // A replay's answer is about the attempt first sent, never a later review.
        let attempted = kept?.review ?? review
        answer = nil
        revision += 1
        let value: WorkspaceValue
        do {
            value = try await api.request(.post, prepared.path, bodyData: prepared.body, idempotencyKey: prepared.key)
        } catch {
            // Signed out meanwhile: the cleared record takes nothing from this outcome.
            if retired { throw RequestScopeError.signedOut }
            let (outcome, _) = attempt.failed(Self.uncertain(error))
            let reauth = (error as? APIError)?.code == "reauth_required"
            // Only a fresh-sign-in rerun still needs the bytes of a test that can't have gone out.
            if !attempt.mayHaveSent, !reauth { kept = nil }
            if reauth { throw error }
            let to = attempted.recipient
            switch outcome {
            case .notSent:
                throw error
            case .retrySafe:
                throw WorkspaceIssue("Warmbly didn't hear back, so this test may already be on its way to \(to). Send the same test again without changes to ask about that attempt under its original key. Changing anything first asks before a new test.")
            case .processing:
                throw WorkspaceIssue("The server is still sending this test. Wait a moment, then send the same test again to see how it ended.")
            case .unknown:
                let prefix = (error as? RequestScopeError).map { $0.localizedDescription + " " } ?? ""
                throw WorkspaceIssue(prefix + "Warmbly can't tell whether this test went out to \(to). Check that inbox before starting over.")
            }
        }
        if retired { throw RequestScopeError.signedOut }
        guard let subject = Self.confirmed(value.record, attempted.inputs) else {
            // An answer this build can't match to the reviewed test proves nothing about where it went.
            _ = attempt.failed(APIError.decoding(WorkspaceIssue("The answer didn't match the reviewed test.")))
            throw WorkspaceIssue("The server's answer didn't match the reviewed test, so Warmbly can't tell whether it went out to \(attempted.recipient). Check that inbox before starting over.")
        }
        attempt.succeeded()
        kept = nil
        identityLost = false
        let finished = Answer(review: attempted, subject: subject, at: Date())
        answer = finished
        return finished
    }

    /// The subject when the answer names exactly the reviewed mailbox, recipient, step and contact.
    private static func confirmed(_ record: WorkspaceDocument, _ inputs: CampaignTestInputs) -> String? {
        let same: (String, String) -> Bool = { $0.lowercased() == $1.lowercased() }
        let contact = record.text("contact_id")
        guard record.text("recipient") == inputs.recipient, same(record.text("account_id"), inputs.accountID),
              same(record.text("step_id"), inputs.stepID),
              contact.isEmpty ? inputs.contactID == nil : inputs.contactID.map({ same(contact, $0) }) == true else { return nil }
        return record.text("subject")
    }

    /// A 408 means the request may have reached the server, so it keeps its key like a timeout.
    private static func uncertain(_ error: Error) -> Error {
        if case let APIError.server(status, _) = error, status == 408 { return APIError.network(URLError(.timedOut)) }
        return error
    }
}

enum CampaignTestError: LocalizedError, Equatable {
    /// A changed test, or a new sign-in, while an earlier attempt may have gone out.
    case earlierMayHaveSent
    /// The step, mailbox, contact or files are no longer what was reviewed.
    case changed(String)
    /// Another screen sent, settled or replaced this campaign's test since this choice was made.
    case stale

    var errorDescription: String? {
        switch self {
        case .earlierMayHaveSent:
            "An earlier test may already have gone out, so nothing was sent. Check that inbox, then start over if you still want a new test."
        case let .changed(what):
            "\(what) Nothing was sent. Review the test again."
        case .stale:
            "This campaign's test changed on another screen since you chose this, so nothing was sent. Review the test again."
        }
    }
}
