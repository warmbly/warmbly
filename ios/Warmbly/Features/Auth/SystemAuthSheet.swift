import AuthenticationServices
import UIKit

/// One system web sign-in sheet at a time, settled exactly once; late callbacks from earlier sheets are ignored.
@MainActor
final class SystemAuthSheet: NSObject {
    enum Ending: Equatable {
        /// The page ended on the callback address.
        case returned(URL)
        /// The member closed the sheet.
        case closed
        /// The deadline passed, so the sheet was closed.
        case expired
        /// The system answered with neither an address nor an error.
        case empty
    }

    enum Failure: LocalizedError, Equatable {
        /// No foreground window to show it over, or the system refused to start it.
        case unavailable
        /// This flow already has a sheet open.
        case alreadyOpen

        var errorDescription: String? {
            switch self {
            case .unavailable: "The sign-in sheet couldn't open. Bring Warmbly to the front and try again."
            case .alreadyOpen: "A sign-in sheet is already open. Finish or close it first."
            }
        }
    }

    /// Every web sign-in in the app goes through this one, so sheets never stack and a second tap is refused.
    static let shared = SystemAuthSheet()

    private struct Run {
        let id: UUID
        let session: ASWebAuthenticationSession
        /// Held here because the session keeps its provider weakly.
        let anchor: SystemAuthAnchor
        let continuation: CheckedContinuation<Ending, Error>
        var timer: Task<Void, Never>?
    }

    private var run: Run?

    var isOpen: Bool { run != nil }

    /// Shows `url` until `callback`, close or `expiry`; throws `CancellationError` after closing if the caller is cancelled.
    func present(_ url: URL, callback: ASWebAuthenticationSession.Callback, until expiry: Date? = nil) async throws -> Ending {
        guard run == nil else { throw Failure.alreadyOpen }
        try Task.checkCancellation()
        if let expiry, expiry <= .now { return .expired }
        guard let window = Self.foregroundWindow() else { throw Failure.unavailable }
        let anchor = SystemAuthAnchor(window: window)
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Ending, Error>) in
                let session = ASWebAuthenticationSession(url: url, callback: callback) { @Sendable answer, error in
                    Task { @MainActor in self.complete(id, answer: answer, error: error) }
                }
                session.presentationContextProvider = anchor
                run = Run(id: id, session: session, anchor: anchor, continuation: continuation)
                // The cancellation handler may have run before this run existed.
                if Task.isCancelled {
                    settle(id, .failure(CancellationError()))
                    return
                }
                guard session.start() else {
                    settle(id, .failure(Failure.unavailable))
                    return
                }
                if let expiry {
                    run?.timer = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 1)))
                        guard !Task.isCancelled else { return }
                        self?.settle(id, .success(.expired))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.settle(id, .failure(CancellationError())) }
        }
    }

    private func complete(_ id: UUID, answer: URL?, error: Error?) {
        if let error {
            let closed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            settle(id, closed ? .success(.closed) : .failure(error))
        } else {
            settle(id, .success(answer.map(Ending.returned) ?? .empty))
        }
    }

    /// Resumes the caller once; `cancel()` on the system session does not call its completion, so it is settled here first.
    private func settle(_ id: UUID, _ result: Result<Ending, Error>) {
        guard let current = run, current.id == id else { return }
        run = nil
        current.timer?.cancel()
        if case .success(.returned) = result {} else { current.session.cancel() }
        current.continuation.resume(with: result)
    }

    /// The key window of a foreground scene, an active one first; never a background scene's.
    static func foregroundWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for state in [UIScene.ActivationState.foregroundActive, .foregroundInactive] {
            let candidates = scenes.filter { $0.activationState == state }
            if let window = candidates.lazy.compactMap(\.keyWindow).first
                ?? candidates.flatMap(\.windows).first(where: { !$0.isHidden }) {
                return window
            }
        }
        return nil
    }
}

/// One `ASAuthorizationController` request at a time, settled once; answers from stale controllers are ignored.
@MainActor
final class SystemAuthorization: NSObject, ASAuthorizationControllerDelegate {
    private struct Run {
        let id: UUID
        let controller: ASAuthorizationController
        /// Held here because the controller keeps its provider weakly.
        let anchor: SystemAuthAnchor
        let continuation: CheckedContinuation<ASAuthorization, Error>
    }

    private var run: Run?

    var isOpen: Bool { run != nil }

    /// Throws `SystemAuthSheet.Failure` if it cannot open, `CancellationError` on cancellation, else the system's error.
    func perform(_ requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
        guard run == nil else { throw SystemAuthSheet.Failure.alreadyOpen }
        try Task.checkCancellation()
        guard let window = SystemAuthSheet.foregroundWindow() else { throw SystemAuthSheet.Failure.unavailable }
        let anchor = SystemAuthAnchor(window: window)
        let id = UUID()
        let controller = ASAuthorizationController(authorizationRequests: requests)
        controller.delegate = self
        controller.presentationContextProvider = anchor
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ASAuthorization, Error>) in
                run = Run(id: id, controller: controller, anchor: anchor, continuation: continuation)
                if Task.isCancelled {
                    settle(id, .failure(CancellationError()))
                    return
                }
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor in self.settle(id, .failure(CancellationError())) }
        }
    }

    private func settle(_ id: UUID, _ result: Result<ASAuthorization, Error>) {
        guard let current = run, current.id == id else { return }
        run = nil
        if case .failure(let error) = result, error is CancellationError { current.controller.cancel() }
        current.continuation.resume(with: result)
    }

    private func settle(_ controller: ASAuthorizationController, _ result: Result<ASAuthorization, Error>) {
        guard let current = run, current.controller === controller else { return }
        settle(current.id, result)
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        settle(controller, .success(authorization))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        settle(controller, .failure(error))
    }
}

/// The foreground window one sign-in run started over, answered for that run only; no other window is ever made or looked up.
@MainActor
private final class SystemAuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding, ASAuthorizationControllerPresentationContextProviding {
    let window: UIWindow

    init(window: UIWindow) {
        self.window = window
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window }
}
