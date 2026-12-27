import Foundation

/// The server's feature gates (`GET subscription/features`) for any member; optional fields read as unknown, never locked.
struct WorkspacePlanFeatures: Decodable, Sendable, Equatable {
    struct Subscription: Decodable, Sendable, Equatable {
        var hasSubscription: Bool?
        var inFreeTrial: Bool?
        var trialExpired: Bool?
        /// `HasProductPlan`: the plan includes sending. The Warmup plan answers false.
        var productPlan: Bool?

        enum CodingKeys: String, CodingKey {
            case hasSubscription = "has_subscription"
            case inFreeTrial = "is_in_free_trial"
            case trialExpired = "is_free_trial_expired"
            case productPlan = "is_paid_subscriber"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hasSubscription = try? c.decodeIfPresent(Bool.self, forKey: .hasSubscription)
            inFreeTrial = try? c.decodeIfPresent(Bool.self, forKey: .inFreeTrial)
            trialExpired = try? c.decodeIfPresent(Bool.self, forKey: .trialExpired)
            productPlan = try? c.decodeIfPresent(Bool.self, forKey: .productPlan)
        }
    }

    var subscription: Subscription?
    var canSendCampaigns: Bool?
    var canUseWarmup: Bool?
    var canUseUnibox: Bool?

    enum CodingKeys: String, CodingKey {
        case subscription
        case canSendCampaigns = "can_send_campaigns"
        case canUseWarmup = "can_use_warmup"
        case canUseUnibox = "can_use_unibox"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subscription = try? c.decodeIfPresent(Subscription.self, forKey: .subscription)
        canSendCampaigns = try? c.decodeIfPresent(Bool.self, forKey: .canSendCampaigns)
        canUseWarmup = try? c.decodeIfPresent(Bool.self, forKey: .canUseWarmup)
        canUseUnibox = try? c.decodeIfPresent(Bool.self, forKey: .canUseUnibox)
    }
}

/// What the open workspace's plan lets it do, said only when the server proved it.
enum WorkspacePlanStanding: Equatable {
    case sends
    /// Sending runs on the free trial's allowance.
    case trial
    /// Warming only (the Warmup or Partnership plan, or a kept free allowance): no sending.
    case warmupOnly
    /// The free trial is over and no plan that sends replaced it.
    case trialEnded
    /// No plan that sends; warmup state as the server reported it, if it did.
    case noSending

    /// Nil when untrustworthy here: billing off, a reseller or agency plan, or no `can_send_campaigns`.
    @MainActor
    static func of(_ features: WorkspacePlanFeatures?, _ session: SessionStore) -> WorkspacePlanStanding? {
        guard let features, session.billingEnabled != false,
              session.partnerManaged == nil, session.currentAgency == nil,
              let sends = features.canSendCampaigns else { return nil }
        let sub = features.subscription
        if sends {
            return sub?.inFreeTrial == true && sub?.productPlan == false ? .trial : .sends
        }
        if features.canUseWarmup == true { return .warmupOnly }
        if sub?.trialExpired == true { return .trialEnded }
        return .noSending
    }

    /// Only the mailbox allowance can be raised without a sending plan (`SubmitLimitIncreaseRequest`); unknown offers all.
    @MainActor
    static func mailboxOnly(_ features: WorkspacePlanFeatures?, _ session: SessionStore) -> Bool {
        guard of(features, session) != nil else { return false }
        return features?.subscription?.productPlan == false
    }

    /// The member-facing explanation, with only what this member's role reaches. Nothing here sells or links to pay.
    @MainActor
    func note(_ features: WorkspacePlanFeatures, _ session: SessionStore) -> (title: String, detail: String)? {
        var parts: [String] = []
        let title: String
        switch self {
        case .sends, .trial:
            return nil
        case .warmupOnly:
            title = "This workspace's plan covers warmup, not sending."
            parts.append("Campaigns don't send from this workspace on its current plan; warmup is included.")
        case .trialEnded:
            title = "This workspace's free trial has ended."
            parts.append(features.canUseWarmup == false
                ? "Campaigns don't send and warmup is paused until the workspace has a plan."
                : "Campaigns don't send until the workspace has a plan that includes sending.")
        case .noSending:
            title = "This workspace has no plan that sends."
            parts.append(features.canUseWarmup == false
                ? "Campaigns don't send and warmup doesn't run on its current plan."
                : "Campaigns don't send from this workspace on its current plan.")
        }
        if session.can(.accessUnibox) {
            // Purchased mailboxes keep the inbox open whatever the plan.
            if features.canUseUnibox == true { parts.append("The inbox stays open.") }
            if features.canUseUnibox == false { parts.append("The unified inbox isn't included either.") }
        }
        parts.append("Nothing already in the workspace is removed.")
        parts.append("Ask whoever manages billing for this workspace if this looks wrong.")
        return (title, parts.joined(separator: " "))
    }
}
