import Foundation
import os

struct PhoenixMessage {
    let topic: String
    let event: String
    let payload: [String: Any]
    let ref: String?
    /// The socket connection the frame arrived on (`PhoenixSocket.connection`).
    let connection: Int
}

/// Phoenix Channels client over URLSessionWebSocketTask.
///
/// Speaks the **V1 serializer** (`vsn=1.0.0`, JSON *object* frames
/// `{topic, event, payload, ref}`) — the only wire format the Warmbly
/// realtime service is known-good with; V2 array frames crashed it for the
/// web client. Heartbeat every 25s with an 8s reply watchdog; reconnect
/// backoff [120, 350, 800, 1500, 3000, 5000, 10000] ms with ±25% jitter.
final class PhoenixSocket: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    enum State: Sendable {
        case disconnected
        case connecting
        case connected
    }

    /// Fetches a fresh socket URL before every (re)connect. The token inside
    /// is single-session and expires in 10 minutes, so it can't be reused.
    // Non-optional on purpose: an optional async closure property crashes
    // the Xcode 26.6 type checker at the use site (fixed in 27). The nil
    // default reads as "not configured yet".
    var urlProvider: () async -> URL? = { nil }
    /// Join payload per topic, asked on every join/rejoin (carries resume state).
    var joinPayloadProvider: ((String) -> [String: Any])?
    var onEvent: ((PhoenixMessage) -> Void)?
    /// Fires only for the reply to a topic's current join, never for one a leave or rejoin superseded.
    var onJoin: ((_ topic: String, _ ok: Bool, _ response: [String: Any], _ connection: Int) -> Void)?
    var onState: ((State) -> Void)?
    /// Heartbeat roundtrip in milliseconds, measured like the web client; nil when the socket closes.
    var onLatency: ((Int?) -> Void)?

    private let log = Logger(subsystem: "com.warmbly.app", category: "realtime")
    private let lock = NSLock()

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var shouldRun = false
    /// Bumped by every connect and disconnect, so an open that awaited across one is abandoned.
    private var runEpoch = 0
    /// The run epoch an open is in flight for, so a nudge and a backoff do not both fetch a URL.
    private var openingEpoch: Int?
    /// Bumped for every adopted socket and every disconnect; frames carry the value they arrived under.
    private var connectionEpoch = 0
    private var reconnectPending = false
    private var refCounter = 0
    private var reconnectAttempt = 0
    private var topics: Set<String> = []
    private var joinRefs: [String: String] = [:]
    private var pendingReplies: [String: (Bool, [String: Any]) -> Void] = [:]
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatAwaitingRef: String?
    private var heartbeatSentAt: [String: Date] = [:]
    /// Per-topic channel rejoin backoff while the socket stays up, as the web client does.
    private var rejoinAttempts: [String: (count: Int, last: Date)] = [:]

    private static let backoffMs: [Double] = [120, 350, 800, 1500, 3000, 5000, 10000]
    private static let rejoinMs: [Double] = [1000, 2000, 5000, 10000, 20000, 30000]
    private static let rejoinMaxAttempts = 8
    private static let rejoinResetSeconds: TimeInterval = 30

    private(set) var state: State = .disconnected {
        didSet { if state != oldValue { onState?(state) } }
    }

    /// The current connection epoch; anything stamped with an older one came from a socket since replaced or closed.
    var connection: Int { locked { connectionEpoch } }

    /// Synchronous critical section. Never awaits while held, so it is safe
    /// to call from async contexts (unlike raw lock()/unlock(), which the
    /// compiler flags there).
    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Lifecycle

    func connect() {
        let alreadyRunning = locked {
            let was = shouldRun
            shouldRun = true
            if !was { runEpoch += 1 }
            return was
        }
        guard !alreadyRunning else { return }
        Task { await openSocket() }
    }

    func disconnect() {
        locked {
            shouldRun = false
            runEpoch += 1
            connectionEpoch += 1
            openingEpoch = nil
            reconnectPending = false
            reconnectAttempt = 0
            topics.removeAll()
            joinRefs.removeAll()
            pendingReplies.removeAll()
            rejoinAttempts.removeAll()
        }
        teardown()
        state = .disconnected
    }

    private func openSocket() async {
        // Explicit self: the local `task` below otherwise wins the capture
        // and Xcode 26.6 rejects it as used before declaration.
        let epoch: Int? = locked {
            guard shouldRun, self.task == nil, openingEpoch != runEpoch else { return nil }
            openingEpoch = runEpoch
            reconnectPending = false
            return runEpoch
        }
        guard let epoch else { return }

        state = .connecting
        // Three plain statements on purpose: touching this closure property
        // inside a guard condition (binding it or awaiting it) crashes the
        // Xcode 26.6 type checker under StrictConcurrency (fixed in 27).
        let provider = urlProvider
        let resolved = await provider()
        guard let url = resolved else {
            let current = locked { () -> Bool in
                guard openingEpoch == epoch else { return false }
                openingEpoch = nil
                return runEpoch == epoch
            }
            if current { scheduleReconnect(after: nil) }
            return
        }

        let config = URLSessionConfiguration.default
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 1 << 22

        // A URL minted before a disconnect, sign-in or server change is never used for the run after it.
        let adopted = locked {
            if openingEpoch == epoch { openingEpoch = nil }
            guard shouldRun, runEpoch == epoch, self.task == nil else { return false }
            self.session = session
            self.task = task
            connectionEpoch += 1
            joinRefs.removeAll()
            pendingReplies.removeAll()
            return true
        }
        guard adopted else {
            session.invalidateAndCancel()
            return
        }

        task.resume()
        receiveLoop(on: task)
    }

    private func teardown() {
        let (task, session, heartbeat) = locked { () -> (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?) in
            let triple = (self.task, self.session, heartbeatTask)
            self.task = nil
            self.session = nil
            heartbeatTask = nil
            heartbeatAwaitingRef = nil
            heartbeatSentAt.removeAll()
            return triple
        }
        heartbeat?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        onLatency?(nil)
    }

    /// Recycles the socket after `failed` broke; reports about an already replaced socket or a repeat failure are ignored.
    private func scheduleReconnect(after failed: URLSessionWebSocketTask?) {
        let plan: (attempt: Int, epoch: Int)? = locked {
            guard shouldRun, !reconnectPending else { return nil }
            if let failed, failed !== task { return nil }
            reconnectPending = true
            let current = reconnectAttempt
            reconnectAttempt += 1
            return (current, runEpoch)
        }
        guard let plan else { return }

        teardown()
        state = .disconnected

        let base = Self.backoffMs[min(plan.attempt, Self.backoffMs.count - 1)]
        let jitter = base * 0.25 * (Double.random(in: -1 ... 1))
        let delay = (base + jitter) / 1000
        log.info("realtime reconnect in \(delay, format: .fixed(precision: 2))s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            let current = self.locked { self.runEpoch == plan.epoch && self.reconnectPending }
            if current { await self.openSocket() }
        }
    }

    private func forceReconnect(_ stale: URLSessionWebSocketTask?) {
        log.warning("realtime heartbeat watchdog fired; recycling socket")
        scheduleReconnect(after: stale)
    }

    /// Fast-path recovery after app foregrounding: sockets die during
    /// suspension, and the watchdog/backoff can take ~30s to notice on their
    /// own. Verifies a live socket with an immediate heartbeat, or reconnects
    /// right away instead of waiting out the scheduled backoff.
    func nudge() {
        let (running, live) = locked { () -> (Bool, URLSessionWebSocketTask?) in
            (shouldRun, state == .connected ? task : nil)
        }
        guard running else { return }
        if let live {
            sendHeartbeat(on: live)
        } else {
            locked {
                reconnectAttempt = 0
                reconnectPending = false
            }
            Task { await openSocket() }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        let joined: Set<String>? = locked {
            guard webSocketTask === task else { return nil }
            reconnectAttempt = 0
            return topics
        }
        guard let joined else { return }
        state = .connected
        for topic in joined { sendJoin(topic) }
        startHeartbeat(on: webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        scheduleReconnect(after: webSocketTask)
    }

    // MARK: - Channels

    /// Joins once; asking again for a topic already held sends nothing, since Phoenix treats a second join as a restart.
    func join(_ topic: String) {
        let send = locked { () -> Bool in
            guard topics.insert(topic).inserted else { return false }
            return state == .connected && task != nil
        }
        if send { sendJoin(topic) }
    }

    func leave(_ topic: String) {
        let (joinRef, connected) = locked { () -> (String?, Bool) in
            topics.remove(topic)
            rejoinAttempts.removeValue(forKey: topic)
            return (joinRefs.removeValue(forKey: topic), task != nil)
        }
        guard connected else { return }
        sendFrame(topic: topic, event: "phx_leave", payload: [:], ref: nextRef(), joinRef: joinRef)
    }

    /// Whether `topic` is joined, or will be on the next connect.
    func holds(_ topic: String) -> Bool { locked { topics.contains(topic) } }

    func push(
        topic: String,
        event: String,
        payload: [String: Any],
        completion: ((Bool, [String: Any]) -> Void)? = nil
    ) {
        let ref = nextRef()
        let joinRef = locked { () -> String? in
            if let completion { pendingReplies[ref] = completion }
            return joinRefs[topic]
        }
        sendFrame(topic: topic, event: event, payload: payload, ref: ref, joinRef: joinRef)
    }

    private func sendJoin(_ topic: String) {
        let ref = nextRef()
        let payload = joinPayloadProvider?(topic) ?? [:]
        let registered = locked { () -> Bool in
            guard topics.contains(topic), task != nil else { return false }
            joinRefs[topic] = ref
            pendingReplies[ref] = { [weak self] ok, response in
                self?.handleJoinReply(topic: topic, ref: ref, ok: ok, response: response)
            }
            return true
        }
        guard registered else { return }
        sendFrame(topic: topic, event: "phx_join", payload: payload, ref: ref, joinRef: ref)
    }

    private func handleJoinReply(topic: String, ref: String, ok: Bool, response: [String: Any]) {
        let connection = locked { () -> Int? in
            guard topics.contains(topic), joinRefs[topic] == ref else { return nil }
            return connectionEpoch
        }
        guard let connection else { return }
        if !ok {
            // A throttled join comes back when the server says; any other refusal is final, like the web client.
            if (response["reason"] as? String) == "rate_limited" {
                let hint = (response["retry_after_ms"] as? NSNumber)?.doubleValue ?? 1000
                scheduleRejoin(topic, delayMs: min(max(hint, 1000), 60000))
            }
        }
        onJoin?(topic, ok, response, connection)
    }

    /// Rejoins one crashed or throttled topic on a bounded backoff while the socket stays open.
    private func scheduleRejoin(_ topic: String, delayMs: Double? = nil) {
        let plan: (delay: Double, connection: Int)? = locked {
            guard topics.contains(topic) else { return nil }
            let now = Date()
            var entry = rejoinAttempts[topic] ?? (0, now)
            if now.timeIntervalSince(entry.last) > Self.rejoinResetSeconds { entry.count = 0 }
            guard entry.count < Self.rejoinMaxAttempts else { return nil }
            let delay = delayMs ?? Self.rejoinMs[min(entry.count, Self.rejoinMs.count - 1)]
            rejoinAttempts[topic] = (entry.count + 1, now)
            return (delay, connectionEpoch)
        }
        guard let plan else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(plan.delay * 1_000_000))
            guard let self else { return }
            let still = self.locked {
                self.topics.contains(topic) && self.state == .connected && self.connectionEpoch == plan.connection
            }
            if still { self.sendJoin(topic) }
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat(on socket: URLSessionWebSocketTask) {
        let next = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.sendHeartbeat(on: socket)
            }
        }
        let (accepted, previous) = locked { () -> (Bool, Task<Void, Never>?) in
            guard socket === task else { return (false, nil) }
            let old = heartbeatTask
            heartbeatTask = next
            return (true, old)
        }
        previous?.cancel()
        if !accepted { next.cancel() }
    }

    /// One heartbeat with an 8s watchdog that recycles only the socket it was sent on.
    private func sendHeartbeat(on socket: URLSessionWebSocketTask) {
        let ref = nextRef()
        let current = locked { () -> Bool in
            guard socket === task else { return false }
            heartbeatAwaitingRef = ref
            heartbeatSentAt[ref] = Date()
            return true
        }
        guard current else { return }
        sendFrame(topic: "phoenix", event: "heartbeat", payload: [:], ref: ref, joinRef: nil)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            let stillWaiting = self.locked { self.heartbeatAwaitingRef == ref && self.task === socket }
            if stillWaiting { self.forceReconnect(socket) }
        }
    }

    // MARK: - Wire

    private func nextRef() -> String {
        locked {
            refCounter += 1
            return String(refCounter)
        }
    }

    private func sendFrame(topic: String, event: String, payload: [String: Any], ref: String?, joinRef: String?) {
        var frame: [String: Any] = ["topic": topic, "event": event, "payload": payload]
        if let ref { frame["ref"] = ref }
        if let joinRef { frame["join_ref"] = joinRef }
        guard JSONSerialization.isValidJSONObject(frame),
              let data = try? JSONSerialization.data(withJSONObject: frame)
        else {
            log.error("realtime: failed to encode \(topic)/\(event)")
            return
        }
        guard let task = locked({ self.task }) else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            if error != nil { self?.scheduleReconnect(after: task) }
        }
    }

    private func receiveLoop(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            let connection: Int? = self.locked { self.task === task ? self.connectionEpoch : nil }
            guard let connection else { return }

            switch result {
            case .failure:
                self.scheduleReconnect(after: task)
            case let .success(message):
                switch message {
                case let .string(text):
                    self.handleFrame(Data(text.utf8), connection: connection)
                case let .data(data):
                    self.handleFrame(data, connection: connection)
                @unknown default:
                    break
                }
                self.receiveLoop(on: task)
            }
        }
    }

    private func handleFrame(_ data: Data, connection: Int) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let message = PhoenixMessage(
            topic: object["topic"] as? String ?? "",
            event: object["event"] as? String ?? "",
            payload: object["payload"] as? [String: Any] ?? [:],
            ref: object["ref"] as? String,
            connection: connection
        )

        switch message.event {
        case "phx_reply":
            guard let ref = message.ref else { return }
            let ok = (message.payload["status"] as? String) == "ok"
            let response = message.payload["response"] as? [String: Any] ?? [:]
            let (completion, latency) = locked { () -> (((Bool, [String: Any]) -> Void)?, Int?) in
                guard connectionEpoch == connection else { return (nil, nil) }
                var latency: Int?
                if message.topic == "phoenix", let sentAt = heartbeatSentAt.removeValue(forKey: ref) {
                    latency = max(0, Int((Date().timeIntervalSince(sentAt) * 1000).rounded()))
                }
                if heartbeatAwaitingRef == ref { heartbeatAwaitingRef = nil }
                return (pendingReplies.removeValue(forKey: ref), latency)
            }
            if let latency { onLatency?(latency) }
            completion?(ok, response)
        case "phx_error":
            // Channel crashed server-side; rejoin on a backoff only if it is still wanted and had joined.
            let rejoin = locked { connectionEpoch == connection && topics.contains(message.topic) }
            if rejoin { scheduleRejoin(message.topic) }
        case "phx_close":
            break
        default:
            // Frames for a topic this client left, or from a socket since replaced, never reach a listener.
            let wanted = locked { connectionEpoch == connection && topics.contains(message.topic) }
            if wanted { onEvent?(message) }
        }
    }
}
