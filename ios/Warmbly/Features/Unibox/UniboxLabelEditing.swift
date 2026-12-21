import Foundation
import SwiftUI

// `PUT /unibox/thread/labels` replaces the whole set, so every write re-reads the thread and changes only what was picked.

private struct UniboxLabelsEnvelope: Codable, Sendable {
    var data: [UniboxLabel]?
}

/// Refused locally: the member, workspace, sign-in or inbox access changed before the write left.
struct UniboxLabelAccessLost: LocalizedError {
    var errorDescription: String? {
        "Your access or workspace changed, so no more label changes were sent. Open the conversation again to check its labels."
    }
}

enum UniboxLabelSync {
    /// What one merged write left on the thread.
    struct Outcome: Sendable {
        let labels: [UniboxLabel]
        /// Picked labels the workspace no longer has, so the server did not attach them.
        let missing: Set<String>
        /// False when the thread already matched, so nothing was written.
        let changed: Bool
    }

    /// How an error reads to the member, and what it means for the changes after it.
    struct Failure {
        let message: String
        /// Access, workspace, sign-in or a reseller pause: nothing more is sent.
        let stops: Bool
        /// The write may or may not have landed, so the thread has to be read again.
        let unknown: Bool
    }

    /// The thread's stored labels; a null `data` is an empty set.
    @MainActor
    static func read(_ api: APIClient, scope: UniboxActionScope, threadKey: String) async throws -> [UniboxLabel] {
        let envelope: UniboxLabelsEnvelope = try await scope.run {
            try await api.get("unibox/thread/labels", query: ["thread_id": threadKey])
        }
        return envelope.data ?? []
    }

    /// Reads the thread, then writes its labels with `add` attached and `remove` detached, keeping the rest.
    @MainActor
    static func apply(
        _ env: AppEnvironment,
        scope: UniboxActionScope,
        threadKey: String,
        add: Set<String>,
        remove: Set<String>
    ) async throws -> Outcome {
        try await ensureAllowed(env, scope: scope)
        let current = try await read(env.api, scope: scope, threadKey: threadKey)
        let ids = current.map(\.id)
        var next = ids.filter { !remove.contains($0) }
        for id in add.sorted() where !next.contains(id) { next.append(id) }
        if Set(next) == Set(ids) {
            return Outcome(labels: current, missing: [], changed: false)
        }
        // Checked again after the read, so a role or workspace change during it sends nothing.
        try await ensureAllowed(env, scope: scope)
        let body = UniboxSetLabelsRequest(threadID: threadKey, categoryIDs: next)
        let envelope: UniboxLabelsEnvelope = try await scope.run {
            try await env.api.put("unibox/thread/labels", body: body)
        }
        let saved = envelope.data ?? []
        return Outcome(labels: saved, missing: add.subtracting(saved.map(\.id)), changed: true)
    }

    @MainActor
    static func ensureAllowed(_ env: AppEnvironment, scope: UniboxActionScope) async throws {
        guard env.session.canAct(.accessUnibox), await scope.isCurrent(env), env.session.canAct(.accessUnibox) else {
            throw UniboxLabelAccessLost()
        }
    }

    /// Sorts an error into stop, unknown or refused, and records a reseller pause on the session.
    @MainActor
    static func failure(_ error: Error, env: AppEnvironment, scope: UniboxActionScope?) -> Failure {
        if let lost = error as? UniboxLabelAccessLost {
            return Failure(message: lost.localizedDescription, stops: true, unknown: false)
        }
        if let scopeError = error as? RequestScopeError {
            return Failure(message: scopeError.localizedDescription, stops: true, unknown: false)
        }
        if error is CancellationError {
            return Failure(message: "Stopped before Warmbly could confirm the change.", stops: true, unknown: true)
        }
        if error is URLError {
            return Failure(message: "Couldn't reach the server. Check your connection.", stops: false, unknown: true)
        }
        guard let apiError = error as? APIError else {
            return Failure(message: error.localizedDescription, stops: false, unknown: true)
        }
        if let code = apiError.code, code == "organization_suspended" || code == "organization_cancelled" {
            env.session.notePartnerRefusal(code, in: scope?.owner.orgID)
            return Failure(message: "This workspace is paused by its reseller, so labels can't change right now.", stops: true, unknown: false)
        }
        switch apiError {
        case .unauthorized:
            return Failure(message: apiError.localizedDescription, stops: true, unknown: false)
        case let .server(status, _) where status == 403:
            return Failure(message: "You can no longer change labels on this conversation. \(apiError.localizedDescription)", stops: true, unknown: false)
        case let .server(status, _) where status == 404:
            return Failure(message: "This conversation isn't in a mailbox you can reach any more, or it no longer exists.", stops: true, unknown: false)
        case let .server(status, _) where status >= 500:
            return Failure(message: apiError.localizedDescription, stops: false, unknown: true)
        case .network, .decoding:
            return Failure(message: apiError.localizedDescription, stops: false, unknown: true)
        default:
            return Failure(message: apiError.localizedDescription, stops: false, unknown: false)
        }
    }
}

// MARK: - One conversation

/// One conversation's label edits, one change on the wire at a time, showing only what the server answered.
@MainActor
@Observable
final class UniboxLabelEditor {
    enum Phase: Equatable {
        case loading
        case ready
        /// The read failed; Retry reads again.
        case failed(String)
        /// Access, workspace or sign-in changed, or the conversation is out of reach: nothing more is sent.
        case stopped(String)
    }

    let threadKey: String
    let scope: UniboxActionScope?
    private(set) var phase: Phase = .loading
    /// The last labels the server reported for this thread (a placeholder until the first read lands).
    private(set) var labels: [UniboxLabel]
    /// Label id to the state the member asked for, while that change waits or is on the wire.
    private(set) var pending: [String: Bool] = [:]
    /// Why the last change did not go through; kept until the member acts again or clears it.
    var notice: String?
    /// Told every authoritative answer, so the row or thread behind the picker matches it.
    var onConfirmed: (([UniboxLabel]) -> Void)?

    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var readGeneration = 0

    init(threadKey: String, scope: UniboxActionScope?, placeholder: [UniboxLabel]) {
        self.threadKey = threadKey
        self.scope = scope
        self.labels = placeholder
    }

    var busy: Bool { !pending.isEmpty }
    var isReady: Bool { phase == .ready }

    /// What the row shows: the member's pending choice, else the server's answer.
    func isOn(_ id: String) -> Bool {
        pending[id] ?? labels.contains { $0.id == id }
    }

    func load(_ env: AppEnvironment) async {
        guard let scope else {
            phase = .stopped(RequestScopeError.workspaceChanged.localizedDescription)
            return
        }
        guard !busy else { return }
        readGeneration += 1
        let generation = readGeneration
        phase = .loading
        do {
            let fresh = try await UniboxLabelSync.read(env.api, scope: scope, threadKey: threadKey)
            guard generation == readGeneration, !isStopped else { return }
            labels = fresh
            phase = .ready
            onConfirmed?(fresh)
        } catch {
            guard generation == readGeneration, !isStopped else { return }
            let failure = UniboxLabelSync.failure(error, env: env, scope: scope)
            phase = failure.stops ? .stopped(failure.message) : .failed("Couldn't read this conversation's labels. \(failure.message)")
        }
    }

    /// Queues one label on or off; the same label waits for its own answer before it can change again.
    func toggle(_ id: String, env: AppEnvironment) {
        set(id, on: !isOn(id), env: env)
    }

    func set(_ id: String, on: Bool, env: AppEnvironment) {
        guard phase == .ready, pending[id] == nil, isOn(id) != on else { return }
        guard env.session.canAct(.accessUnibox) else {
            stop(UniboxLabelAccessLost().localizedDescription)
            return
        }
        notice = nil
        withAnimation(.snappy) { pending[id] = on }
        queue.append(id)
        if worker == nil {
            worker = Task { [weak self] in await self?.drain(env) }
        }
    }

    /// Ends every queued change; what shows falls back to the server's last answer.
    func stop(_ message: String) {
        readGeneration += 1
        queue = []
        withAnimation(.snappy) { pending = [:] }
        phase = .stopped(message)
        notice = message
    }

    private var isStopped: Bool {
        if case .stopped = phase { return true }
        return false
    }

    private func drain(_ env: AppEnvironment) async {
        while let id = queue.first, let on = pending[id] {
            let carryOn = await write(id, on: on, env: env)
            if queue.first == id { queue.removeFirst() }
            withAnimation(.snappy) { _ = pending.removeValue(forKey: id) }
            if !carryOn { break }
        }
        worker = nil
    }

    private func write(_ id: String, on: Bool, env: AppEnvironment) async -> Bool {
        guard let scope, !isStopped else { return false }
        let name = Self.name(of: id, env: env, known: labels)
        do {
            let outcome = try await UniboxLabelSync.apply(
                env, scope: scope, threadKey: threadKey,
                add: on ? [id] : [], remove: on ? [] : [id]
            )
            guard !isStopped else { return false }
            withAnimation(.snappy) { labels = outcome.labels }
            onConfirmed?(outcome.labels)
            if !outcome.missing.isEmpty {
                notice = "\"\(name)\" was deleted from the workspace, so it couldn't be added."
            }
            return true
        } catch {
            guard !isStopped else { return false }
            let failure = UniboxLabelSync.failure(error, env: env, scope: scope)
            if failure.stops {
                stop("\"\(name)\" wasn't \(on ? "added" : "removed"). \(failure.message)")
                return false
            }
            notice = "Couldn't \(on ? "add" : "remove") \"\(name)\". \(failure.message)"
            guard failure.unknown else { return true }
            // The answer was lost, so the thread is read again before anything else is shown or sent.
            do {
                let fresh = try await UniboxLabelSync.read(env.api, scope: scope, threadKey: threadKey)
                guard !isStopped else { return false }
                withAnimation(.snappy) { labels = fresh }
                onConfirmed?(fresh)
                let landed = fresh.contains { $0.id == id } == on
                notice = landed
                    ? "\"\(name)\" was \(on ? "added" : "removed"), though the first answer was lost."
                    : "Couldn't \(on ? "add" : "remove") \"\(name)\". \(failure.message)"
                return true
            } catch {
                guard !isStopped else { return false }
                readGeneration += 1
                queue = []
                withAnimation(.snappy) { pending = [:] }
                phase = .failed("Couldn't confirm this conversation's labels after \"\(name)\". Retry to read them again.")
                return false
            }
        }
    }

    static func name(of id: String, env: AppEnvironment, known: [UniboxLabel]) -> String {
        if let title = env.session.user?.categories?.first(where: { $0.id == id })?.name, !title.isEmpty { return title }
        if let title = known.first(where: { $0.id == id })?.title, !title.isEmpty { return title }
        return "Label"
    }
}

// MARK: - Bulk

/// The conversations a bulk label change was opened for, fixed at that moment.
struct UniboxBulkLabelTarget: Identifiable {
    let id = UUID()
    let keys: [String]
    let scope: UniboxActionScope
}

/// A bulk label change, one conversation at a time, each read before it is written.
@MainActor
@Observable
final class UniboxBulkLabelRun {
    enum Phase: Equatable {
        case idle
        case running(done: Int, total: Int)
        case finished
    }

    let target: UniboxBulkLabelTarget
    private(set) var phase: Phase = .idle
    /// Conversations the run changed.
    private(set) var changed: [String] = []
    /// Conversations that already matched, so nothing was written.
    private(set) var alreadyTrue: [String] = []
    /// Conversations not changed or not confirmed; a retry reads each before writing.
    private(set) var unresolved: [String] = []
    /// Picked labels the workspace no longer has.
    private(set) var missing: Set<String> = []
    private(set) var lastError: String?
    /// Set when access, workspace or sign-in changed and the run stopped.
    private(set) var stopReason: String?
    var onConfirmed: ((String, [UniboxLabel]) -> Void)?

    init(target: UniboxBulkLabelTarget) {
        self.target = target
    }

    var running: Bool {
        if case .running = phase { return true }
        return false
    }

    var settled: [String] { changed + alreadyTrue }

    /// Applies `add`/`remove` to `keys` (the target's, or only its unresolved ones on a retry).
    func run(_ env: AppEnvironment, keys: [String], add: Set<String>, remove: Set<String>) async {
        guard !running, !keys.isEmpty else { return }
        let allowed = Set(target.keys)
        let keys = keys.filter(allowed.contains)
        unresolved.removeAll { keys.contains($0) }
        lastError = nil
        stopReason = nil
        phase = .running(done: 0, total: keys.count)
        for (index, key) in keys.enumerated() {
            if Task.isCancelled {
                stopReason = "Stopped before every conversation was labeled."
                unresolved += keys[index...]
                break
            }
            do {
                let outcome = try await UniboxLabelSync.apply(env, scope: target.scope, threadKey: key, add: add, remove: remove)
                if outcome.changed { changed.append(key) } else { alreadyTrue.append(key) }
                missing.formUnion(outcome.missing)
                onConfirmed?(key, outcome.labels)
            } catch {
                let failure = UniboxLabelSync.failure(error, env: env, scope: target.scope)
                lastError = failure.message
                if failure.stops {
                    stopReason = failure.message
                    unresolved += keys[index...]
                    break
                }
                unresolved.append(key)
                // A lost answer usually means the connection is down; the rest wait for a retry.
                if failure.unknown {
                    unresolved += keys[(index + 1)...]
                    break
                }
            }
            phase = .running(done: index + 1, total: keys.count)
        }
        phase = .finished
    }
}

// MARK: - New workspace labels

/// The server's rules for `POST /categories`: a trimmed title of 1 to 50 bytes, at most 100 per workspace.
enum UniboxLabelTitle {
    static let maxBytes = 50
    static let maxCount = 100

    static func clean(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func problem(_ title: String, existingCount: Int) -> String? {
        if title.isEmpty { return "Type a name for the new label." }
        if title.utf8.count > maxBytes {
            return "Label names can be up to 50 characters. Accented letters and emoji count as more than one."
        }
        if existingCount >= maxCount {
            return "This workspace already has 100 labels, the most it can hold. Remove one from Contacts first."
        }
        return nil
    }
}
