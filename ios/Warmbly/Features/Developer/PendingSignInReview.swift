import Foundation
import Observation

/// A sign-in review held across a workspace switch and shown again from the start once the rebuilt shell calls `take(for:)`.
@MainActor
@Observable
final class PendingSignInReview {
    static let shared = PendingSignInReview()

    enum Request: Equatable, Sendable {
        case oauth(params: [String: String])
        case cli(code: String)
    }

    struct Entry: Equatable, Sendable {
        let request: Request
        let userID: String
        let origin: String
        let orgID: String
        let heldAt: Date
    }

    /// Long enough for a switch, short enough that a forgotten one never resurfaces later.
    static let lifetime: TimeInterval = 120

    private(set) var entry: Entry?

    private init() {}

    /// Kept until the switch to `orgID` lands; replaces any earlier one.
    func hold(_ request: Request, userID: String, origin: String, orgID: String) {
        entry = Entry(request: request, userID: userID, origin: origin, orgID: orgID, heldAt: .now)
    }

    /// The request to present again, once, when the open shell is the member, server and workspace it was held for.
    func take(for session: SessionStore) -> Request? {
        guard let entry else { return nil }
        guard Date.now.timeIntervalSince(entry.heldAt) < Self.lifetime,
              session.phase == .ready,
              entry.userID == session.user?.id,
              entry.origin == APIClient.originKey()
        else {
            self.entry = nil
            return nil
        }
        // Still switching, or the switch went elsewhere: leave it for the next check, which expires it.
        guard entry.orgID == session.currentOrgID, !session.isSwitchingOrganization else { return nil }
        self.entry = nil
        return entry.request
    }

    /// The screen that held it survived the switch and is showing the review itself.
    func consume(_ request: Request) {
        if entry?.request == request { entry = nil }
    }

    func clear() {
        entry = nil
    }
}
