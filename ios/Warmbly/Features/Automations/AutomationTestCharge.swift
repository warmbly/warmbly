import Foundation
import Observation

/// The saved automation a test runs, read when the test opened, with who read it, where and under which sign-in.
struct AutomationTestSubject: Equatable {
    let id: String
    /// `updated_at` exactly as the server sent it; sent back as `expected_updated_at`.
    let version: String
    let name: String
    let trigger: String
    let graph: AutomationGraph
    let owner: WorkspaceOwner
    let origin: String
    let identity: Int

    init?(_ flow: WorkspaceDocument, id: String, owner: WorkspaceOwner, identity: Int) {
        guard flow.recordID == id, !flow.text("updated_at").isEmpty else { return nil }
        self.id = id
        version = flow.text("updated_at")
        name = flow.text("name")
        trigger = flow.text("trigger_event", "contact.created")
        graph = AutomationGraph(flow.object("graph"))
        self.owner = owner
        origin = APIClient.originKey()
        self.identity = identity
    }

    /// Action steps the trigger can reach, the only ones a test can turn off.
    var actionSteps: [WorkspaceDocument] {
        graph.order.compactMap { graph.node($0) }.filter { $0.text("type") == "action" && graph.reachable.contains($0.recordID) }
    }

    /// Reachable steps that call the model when a test reaches them.
    func chargedSteps(skipping skipped: Set<String>) -> [String] { graph.aiSteps(skipping: skipped) }
}

extension AutomationGraph {
    /// Reachable steps that send data to the model: AI conditions, and AI actions left on.
    func aiSteps(skipping skipped: Set<String> = []) -> [String] {
        order.filter { id in
            guard reachable.contains(id), let node = node(id) else { return false }
            switch node.text("type") {
            case "condition": return node.object("condition").text("field") == "ai"
            case "action":
                // A switch on a value compares text on the server, without the model.
                if node.text("action") == "warmbly.ai_switch", node.object("config").text("switch_on", "ai") == "value" { return false }
                return AutomationVocabulary.isAI(node.text("action")) && !skipped.contains(id)
            default: return false
            }
        }
    }
}

/// Exactly what one test sends: the saved version it expects, the sample and the steps turned off.
struct AutomationTestInputs: Equatable {
    let id: String
    let version: String
    let sample: WorkspaceDocument
    let skipped: [String]

    var path: String { "automations/\(id)/test" }

    var body: WorkspaceDocument {
        ["data": .object(sample), "skip_node_ids": .strings(skipped), "expected_updated_at": .string(version)]
    }

    /// The exact bytes, encoded once with sorted keys so an unchanged retry matches its key.
    func encoded() throws -> Data { try SendAttempt.encode(body) }
}

/// Test requests and Idempotency-Keys kept in memory per member, workspace and server, so an unchanged retry gets the first answer.
@MainActor @Observable
final class AutomationTestCharge {
    /// A finished test and the exact inputs and saved version it ran on.
    struct Answer {
        let subject: AutomationTestSubject
        let inputs: AutomationTestInputs
        let trace: [WorkspaceDocument]
    }

    private static var records: [String: AutomationTestCharge] = [:]

    /// The record for one automation, shared by every screen that tests it.
    static func at(_ id: String) -> AutomationTestCharge {
        if let known = records[id] { return known }
        let made = AutomationTestCharge()
        records[id] = made
        return made
    }

    /// Sign-out: pending samples, keys and answers are forgotten, including records a screen still holds.
    static func clearAll() {
        for charge in records.values {
            charge.attempts.retireAll()
            charge.reviewed = [:]
            charge.answers = [:]
            charge.revision += 1
        }
        records = [:]
    }

    @ObservationIgnored private let attempts = KeptAttempts()
    /// The inputs each kept attempt went out with, by its key.
    @ObservationIgnored private var reviewed: [String: AutomationTestInputs] = [:]
    /// The last answer per member, workspace and server.
    @ObservationIgnored private var answers: [String: Answer] = [:]
    /// Bumped on every recorded outcome so views redraw.
    private(set) var revision = 0

    private static func scope(_ owner: WorkspaceOwner) -> String { "\(APIClient.originKey())|\(owner.userID)|\(owner.orgID)" }

    private func kept(_ owner: WorkspaceOwner?) -> KeptAttempt? {
        _ = revision
        return attempts.peek(owner)
    }

    /// The last answer, only for the member, workspace and server it was read for.
    func answer(for owner: WorkspaceOwner?) -> Answer? {
        _ = revision
        return owner.flatMap { answers[Self.scope($0)] }
    }

    /// The key of an attempt that may have run for `owner`, which a replay or start-fresh names.
    func pendingKey(for owner: WorkspaceOwner?) -> String? { kept(owner)?.pendingKey }

    /// The inputs of an attempt that may have run for `owner`, or nil.
    func pending(for owner: WorkspaceOwner?) -> AutomationTestInputs? { pendingKey(for: owner).flatMap { reviewed[$0] } }

    /// Nothing more can be learned by retrying: the server can't say, the key lapsed or the sign-in changed.
    func unknown(for owner: WorkspaceOwner?) -> Bool { kept(owner)?.unknown ?? false }

    /// The tap a control drawn now stands for: these exact inputs, for `owner`, against the kept attempt as it is.
    func dispatch(_ inputs: AutomationTestInputs, body: Data, owner: WorkspaceOwner?) -> KeptAttempt.Dispatch? {
        guard let owner else { return nil }
        return attempts.at(owner).dispatch(inputs.path, body: body)
    }

    /// The member checked the attempt with `key`; false when it was settled or replaced meanwhile.
    func reconcile(_ key: String, owner: WorkspaceOwner?) -> Bool {
        guard let kept = kept(owner), kept.reconcile(key) else { return false }
        reviewed[key] = nil
        revision += 1
        return true
    }

    /// Sends exactly the tapped test; `preflight` rechecks the saved version and access under the one-send flag, then the tap is checked again.
    func send(_ api: APIClient, _ subject: AutomationTestSubject, _ inputs: AutomationTestInputs, tap: KeptAttempt.Dispatch,
              preflight: @MainActor () async throws -> Void) async throws -> Answer {
        guard let owner = WorkspaceContext.owner, owner == subject.owner else { throw RequestScopeError.workspaceChanged }
        guard inputs.id == subject.id, inputs.version == subject.version, inputs.path == tap.path,
              (try? inputs.encoded()) == tap.body else { throw AutomationTestError.stale }
        if attempts.peek(owner) == nil { revision += 1 }
        let record = attempts.at(owner)
        defer {
            // Only the kept attempt's inputs stay; a settled or replaced one's go.
            if let key = tap.key, record.pendingKey == key { reviewed[key] = inputs }
            reviewed = reviewed.filter { $0.key == record.pendingKey }
            revision += 1
        }
        do {
            let value = try await record.send(api, tap, accept: { if case .array = $0.record["trace"] ?? .null { true } else { false } },
                                              preflight: preflight)
            let finished = Answer(subject: subject, inputs: inputs, trace: value.record.rows("trace"))
            answers[Self.scope(owner)] = finished
            return finished
        } catch let refusal as KeptAttempt.Refusal {
            switch refusal {
            case .busy: throw WorkspaceIssue("A test of this automation is already running. Wait for it to finish.")
            case .stale: throw AutomationTestError.stale
            case .earlierMayHaveRun: throw AutomationTestError.earlierMayHaveRun
            }
        } catch let failure as APIError where failure.code == "automation_changed" {
            throw AutomationTestError.changed
        } catch let open as KeptAttempt.Uncertain {
            if open.refused {
                throw WorkspaceIssue(open.underlying.localizedDescription + " An earlier test may still have run; check its result before running a new one.")
            }
            switch open.outcome {
            case .retrySafe:
                throw WorkspaceIssue("Warmbly didn't hear back, so this test may have run, including any AI steps it reached. Running it again without changes asks for that answer under its original key while the server still remembers it. Changing it first asks before a new test.")
            case .processing:
                throw WorkspaceIssue("The server is still running this test. Wait a moment, then run it again without changes to see how it ended.")
            case .unknown, .notSent:
                let prefix = (open.underlying as? RequestScopeError).map { $0.localizedDescription + " " } ?? ""
                throw WorkspaceIssue(prefix + "Warmbly can't tell whether this test ran. Where this server charges for AI, check AI usage in Billing before running it again.")
            }
        }
    }
}

enum AutomationTestError: LocalizedError, Equatable {
    /// A changed test, or a new sign-in, while an earlier attempt may have run.
    case earlierMayHaveRun
    /// The saved automation is no longer the version the test was reviewed against.
    case changed
    /// Another screen ran, settled or replaced this test since this choice was made.
    case stale

    var errorDescription: String? {
        switch self {
        case .earlierMayHaveRun:
            "An earlier test may already have run its AI steps, so nothing was sent. Review it, then confirm a new test if you still want one."
        case .changed:
            "This automation was saved again since the test opened, so nothing was run. Load the saved version and review the test again."
        case .stale:
            "This test changed on another screen since you chose it, so nothing was run. Review it again."
        }
    }
}
