import Observation
import SwiftUI
import UIKit

/// `GET /v1/ai/services`: the outside services this server's AI features send content to.
struct AIServices: Decodable, Equatable, Sendable {
    /// Services whose models read the content.
    var models: [String]
    /// Services that search the web and read pages.
    var web: [String]

    var all: Set<String> { Set(models).union(web) }

    enum CodingKeys: String, CodingKey { case models, web }

    init(models: [String] = [], web: [String] = []) {
        self.models = models
        self.web = web
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
        web = try c.decodeIfPresent([String].self, forKey: .web) ?? []
    }
}

/// The member's permission to send content to this server's AI services, asked
/// before the first AI request of every account, on every server.
@MainActor
@Observable
final class AIConsent {
    /// Calls whose content reaches an AI service. `*` is one path segment.
    nonisolated private static let routes: [[String]] = [
        ["ai", "sessions"],
        ["ai", "sessions", "*", "messages"],
        ["ai", "sessions", "*", "approve"],
        ["generation", "write"],
        ["generation", "edit"],
        ["generation", "ai-variable"],
        ["unibox", "compose", "draft"],
        ["unibox", "reply", "draft"],
        ["contacts", "*", "research"],
        ["contacts", "research", "batch"],
        ["campaigns", "*", "review", "write"],
        ["campaigns", "*", "leads", "*", "emails", "*", "write"],
        ["social", "search", "ai"],
        ["advisor", "recommendations", "*", "agent-fix"],
        ["templates", "analyze"],
    ]
    /// Calls that work without AI and only fill gaps with it; the server skips that part unless AI is allowed.
    nonisolated private static let optionalRoutes: [[String]] = [
        ["contacts", "imports"],
        ["emails", "imports"],
        ["emails", "imports", "preview"],
        ["lead-sync", "google", "preview"],
        ["advisor", "refresh"],
    ]

    nonisolated static func covers(_ path: String) -> Bool { matches(path, routes) }
    nonisolated static func isOptional(_ path: String) -> Bool { matches(path, optionalRoutes) }

    nonisolated private static func matches(_ path: String, _ routes: [[String]]) -> Bool {
        let segments = path.split(separator: "/").map(String.init)
        return routes.contains { route in
            route.count == segments.count && zip(route, segments).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }

    private static let storageKey = "ai_consent"

    /// Allowed services by account and server; an account with no entry has not allowed AI.
    private var grants: [String: [String]]
    @ObservationIgnored private let api: APIClient
    @ObservationIgnored private weak var session: SessionStore?
    @ObservationIgnored private var read: (origin: String, services: AIServices, at: Date)?
    /// The open question, so two requests at once ask only once.
    @ObservationIgnored private var asking: (key: String, shown: AIServices?, answer: Task<Bool, Never>)?

    init(api: APIClient, session: SessionStore) {
        self.api = api
        self.session = session
        grants = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: [String]] ?? [:]
    }

    private var key: String? {
        session?.user.map { "\(APIClient.originKey())|\($0.id)" }
    }

    var allowed: Bool { key.map { grants[$0] != nil } ?? false }

    func withdraw() {
        guard let key else { return }
        grants[key] = nil
        save()
    }

    /// A service added since they allowed AI is one they have not agreed to.
    private func covered(_ key: String, _ services: AIServices?) -> Bool {
        guard let granted = grants[key] else { return false }
        return services?.all.isSubset(of: granted) ?? true
    }

    /// Whether AI may be used now, without asking.
    func permits() async -> Bool {
        guard let key, grants[key] != nil else { return false }
        guard let services = try? await services() else { return self.key == key && allowed }
        return self.key == key && covered(key, services)
    }

    /// For work AI only adds to: whether to include it. A server too old to leave it out needs a yes first.
    func permitsOptional() async throws -> Bool {
        if await permits() { return true }
        guard key != nil, try await services() == nil else { return false }
        try await require()
        return true
    }

    /// Returns once AI is allowed; otherwise throws an answer that says nothing was sent.
    func require() async throws {
        guard let key else { return }
        let services = try await services()
        while !covered(key, services) {
            let question: (key: String, shown: AIServices?, answer: Task<Bool, Never>)
            if let asking, asking.key == key {
                question = asking
            } else {
                let answer = Task { await AIConsentPrompt.ask(services ?? AIServices(), privacyURL: self.session?.legalLinks.privacy) }
                question = (key, services, answer)
                asking = question
            }
            let yes = await question.answer.value
            if asking?.answer == question.answer { asking = nil }
            guard self.key == key else { throw RequestScopeError.signedOut }
            guard yes else { throw Self.refused }
            // Only what the question named; a request that needs more asks again.
            grants[key] = (question.shown?.all ?? []).sorted()
            save()
        }
    }

    /// A refusal shaped like the server's, so every feature treats the request as never run. Only the app answers 428:
    /// the keyed retries read it as never having reached the key.
    private static let refused = APIError.server(status: 428, payload: APIErrorPayload(
        message: "Nothing was sent. To use AI, allow it when asked or in Settings > Privacy and AI.",
        code: "ai_consent_required"
    ))

    /// The server's services; nil from one too old to name them.
    func services() async throws -> AIServices? {
        let origin = APIClient.originKey()
        if let read, read.origin == origin, Date().timeIntervalSince(read.at) < 600 { return read.services }
        do {
            let fresh: AIServices = try await api.get("ai/services")
            read = (origin, fresh, Date())
            return fresh
        } catch APIError.server(404, _) {
            return nil
        } catch where allowed {
            // The request itself reports what is wrong with the connection.
            return nil
        }
    }

    private func save() {
        UserDefaults.standard.set(grants, forKey: Self.storageKey)
    }
}

// MARK: - Prompt

/// Asks in a window above everything, so it appears over whichever sheet started the request.
@MainActor
private enum AIConsentPrompt {
    static func ask(_ services: AIServices, privacyURL: URL?) async -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return false }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.overrideUserInterfaceStyle = scene.windows.first?.traitCollection.userInterfaceStyle ?? .unspecified
        let answer = await withCheckedContinuation { continuation in
            let host = UIHostingController(rootView: AIConsentHost(services: services, privacyURL: privacyURL) {
                continuation.resume(returning: $0)
            })
            host.view.backgroundColor = .clear
            window.rootViewController = host
            window.makeKeyAndVisible()
        }
        window.isHidden = true
        window.rootViewController = nil
        scene.windows.first { $0 !== window && !$0.isHidden }?.makeKey()
        return answer
    }
}

private struct AIConsentHost: View {
    let services: AIServices
    let privacyURL: URL?
    let done: (Bool) -> Void
    @State private var shown = false
    @State private var allowed = false

    var body: some View {
        Color.clear
            .onAppear { shown = true }
            .sheet(isPresented: $shown, onDismiss: { done(allowed) }) {
                AIConsentSheet(services: services, privacyURL: privacyURL) { answer in
                    allowed = answer
                    shown = false
                }
                .tint(WTheme.ink)
            }
    }
}

private struct AIConsentSheet: View {
    let services: AIServices
    let privacyURL: URL?
    let answer: (Bool) -> Void
    @State private var height: CGFloat = 560
    @ScaledMetric(relativeTo: .callout) private var symbolWidth = 24

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(WTheme.ink)
                        .accessibilityHidden(true)
                    Text("Allow AI to use your data?")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(WTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(AIDisclosure.summary(services))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(AIDisclosure.points(services)) { point in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Image(systemName: point.symbol)
                                .foregroundStyle(WTheme.ink)
                                .frame(width: symbolWidth)
                                .accessibilityHidden(true)
                            Text(point.text).foregroundStyle(WTheme.ink)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("You can change this at any time in Settings > Privacy and AI.")
                        .foregroundStyle(WTheme.inkSecondary)
                    if let privacyURL {
                        Link("Read the privacy policy", destination: privacyURL)
                            .underline()
                            .foregroundStyle(WTheme.ink)
                    }
                }
                .font(.footnote)
                VStack(spacing: 4) {
                    Button { answer(true) } label: {
                        FlowPrimaryLabel(title: "Allow", busy: false, enabled: true)
                    }
                    .buttonStyle(PressableButtonStyle())
                    Button("Not now") { answer(false) }
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(WTheme.surface)
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
    }
}

/// What AI sends and to whom, said the same way in the question and in Settings.
enum AIDisclosure {
    struct Point: Identifiable {
        let symbol: String
        let text: String
        var id: String { symbol }
    }

    static func summary(_ services: AIServices) -> String {
        let who = services.models.isEmpty
            ? "the AI service set up by whoever runs this server"
            : services.models.formatted(.list(type: .and))
        return "Remie, writing help, drafts and research run on \(who). When you use one, Warmbly shares what it needs to answer you."
    }

    static func points(_ services: AIServices) -> [Point] {
        var points = [
            Point(symbol: "text.bubble", text: "What you type or ask for"),
            Point(symbol: "envelope", text: "The emails, contacts and campaigns it works on, including names, addresses and message text"),
        ]
        if !services.web.isEmpty {
            points.append(Point(
                symbol: "globe",
                text: "When it looks something up, the search words or page address, sent to \(services.web.formatted(.list(type: .or)))"
            ))
        }
        return points
    }
}
