import Foundation
import SwiftUI

/// One bought mailbox's photo: crop, review, upload (`POST /store/photos`) and set (`PUT /store/mailboxes/:id/photo`) only after confirmation.
struct StoreMailboxPhotoSheet: View {
    let mailbox: WorkspaceDocument
    /// The mailbox as the server answered after the set, delivered only while the sheet's scope still holds.
    let applied: @MainActor (WorkspaceDocument) -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var picker = StorePhotoPicker()
    @State private var opened: String?
    @State private var identity: Int?
    @State private var origin = APIClient.originKey()
    @State private var confirming = false
    @State private var working: String?
    @State private var task: Task<Void, Never>?
    @State private var needsReauth = false
    /// The upload made for one exact choice; a different choice uploads again, so sources never mix.
    @State private var uploaded: Uploaded?
    @State private var result: MailboxStepResult?
    @State private var finalState: String?

    private struct Uploaded: Equatable {
        let choiceID: UUID
        let photoID: String
        /// Kept while the set's outcome is unknown, so sending again replays it instead of repeating it.
        var setKey = UUID().uuidString
        /// When `setKey` first went out unanswered; nil until then and after the server settles it.
        var firstSent: Date?
    }

    private var provider: String { StoreText.provider(mailbox.text("provider")) }
    private var email: String { mailbox.text("email") }
    private var current: Bool { opened != nil && opened == StorePhotoScope.key(env.session) }
    private var eligible: Bool { MailboxPhotoRun.photoable.contains(mailbox.text("status")) }

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle("Profile photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .storePhotoPicking(picker)
        }
        .interactiveDismissDisabled(working != nil || (picker.choice != nil && result != .ok))
        .task {
            guard opened == nil else { return }
            opened = StorePhotoScope.key(env.session)
            identity = await env.api.identity
        }
        .onChange(of: StorePhotoScope.key(env.session)) { _, now in
            guard let opened, now != opened else { return }
            task?.cancel()
            picker.drop()
            dismiss()
        }
        .onChange(of: picker.choice) { _, _ in
            // A new choice is never sent with an earlier one's outcome.
            if working == nil, result != .ok { result = nil }
        }
        .onDisappear { task?.cancel() }
        .confirmationDialog("Set this photo on \(email)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Set photo") { apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmText)
        }
        .sheet(isPresented: $needsReauth) {
            ReauthSheet(reason: "Setting a photo needs a recent sign-in.", actionTitle: "Confirm and continue") { apply() }
        }
    }

    private var confirmText: String {
        let source = picker.choice?.isProfile == true
            ? "Warmbly copies your own profile photo from your account."
            : "The cropped square is uploaded from this device."
        return "\(source) It replaces this mailbox's current photo at \(provider), and recipients see it next to the sender name. It can take a while to show."
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if result == .ok {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { task?.cancel(); dismiss() }.disabled(working != nil)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(result?.isUnknown == true ? "Send again" : "Set photo") { confirming = true }
                    .disabled(!ready)
            }
        }
    }

    private var ready: Bool {
        picker.choice != nil && working == nil && !picker.reading && current && identity != nil && eligible
            && result != .ok && result.map { if case .unsettled = $0 { false } else { true } } ?? true
    }

    @ViewBuilder
    private var content: some View {
        if result == .ok {
            Section {
                StorePhotoChoicePreview(choice: picker.choice)
                LabeledContent("Mailbox", value: email)
                LabeledContent("Photo", value: finalState == "set" ? "Set" : "Sent, not shown yet")
            } footer: {
                Text("A sent photo can take a while to show at \(provider).")
            }
        } else {
            if !current {
                Section {
                    Text("Your access or workspace changed, so this photo can't be set here.").foregroundStyle(WTheme.negative)
                }
            } else if !eligible {
                Section {
                    Text("This bought mailbox has ended or never finished, so its photo can't change.").foregroundStyle(WTheme.negative)
                }
            }
            Section {
                StorePhotoPickRows(picker: picker)
            } header: {
                Text("Photo")
            } footer: {
                Text("Cropped to a 512 px square on this device. Nothing is uploaded until you set it.")
            }
            Section {
                LabeledContent("Mailbox") { Text(email).textSelection(.enabled) }
                let name = [mailbox.text("first_name"), mailbox.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
                if !name.isEmpty { LabeledContent("Sender name", value: name) }
                LabeledContent("Shown at", value: provider)
                LabeledContent("Current photo", value: StoreMailboxPhotoSheet.stateLabel(mailbox.text("photo")))
            } header: {
                Text("Who sees it")
            } footer: {
                Text("People who get mail from this address see the photo next to the sender name in \(provider) and in mail apps that show it. It replaces the current one.")
            }
            if let working {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(working).foregroundStyle(WTheme.inkSecondary)
                    }
                    .frame(minHeight: 44)
                }
            }
            if let result {
                Section {
                    Text(outcomeText(result)).foregroundStyle(result.isUnknown ? WTheme.warning : WTheme.negative)
                }
            }
        }
    }

    static func stateLabel(_ state: String) -> String {
        switch state {
        case "set": "Set"
        case "pending": "Sent, not shown yet"
        default: "None"
        }
    }

    private func outcomeText(_ result: MailboxStepResult) -> String {
        switch result {
        case .ok: ""
        case let .refused(text): "The photo wasn't set, so the mailbox kept its current one. \(text)"
        case let .unknown(text): "Warmbly couldn't confirm the photo was set. \(text) Sending again repeats the same request, so it isn't applied twice."
        case let .unsettled(text): text
        }
    }

    // MARK: Apply

    private func apply() {
        guard task == nil, let choice = picker.choice, let opened, current, let identity, eligible,
              let owner = env.session.workspaceOwner else { return }
        let storeID = mailbox.recordID
        guard !storeID.isEmpty else { return }
        let api = env.api
        let binding = MailboxRunBinding(owner: owner, identity: identity)
        let origin = self.origin
        picker.lock(true)
        result = nil
        // Still the same member, workspace, server, role, permission and choice as when it was confirmed.
        let holds: @MainActor () -> Bool = { [self] in
            !Task.isCancelled && self.opened == opened && StorePhotoScope.key(env.session) == opened
                && picker.choice?.id == choice.id && APIClient.originKey() == origin
        }
        task = Task {
            defer {
                task = nil
                working = nil
                picker.lock(false)
            }
            // Whether this set asks again for an earlier unanswered one, which may already have applied.
            var replay = false
            do {
                var upload = uploaded?.choiceID == choice.id ? uploaded : nil
                if upload == nil {
                    working = "Uploading the photo…"
                    let photo = try await Self.upload(choice, api: api, binding: binding, origin: origin)
                    guard holds() else { return }
                    let id = photo.record.recordID
                    guard !id.isEmpty else { throw StorePhotoProblem("The photo didn't upload, so the mailbox kept its current one.") }
                    upload = Uploaded(choiceID: choice.id, photoID: id)
                    uploaded = upload
                }
                guard let upload, holds() else { return }
                if let first = upload.firstSent {
                    guard SendAttempt.keyIsLive(since: first) else {
                        result = .unsettled("No answer came back, and too much time has passed to ask again safely. Check the mailbox's photo, then choose the photo again to set it as a new request.")
                        return
                    }
                    replay = true
                } else {
                    uploaded?.firstSent = Date()
                }
                working = "Setting the photo at \(provider)…"
                let body = try APIClient.encoder.encode(["photo_id": upload.photoID])
                let key = upload.setKey
                let updated: WorkspaceValue = try await binding.run {
                    try await WorkspaceContext.$origin.withValue(origin) {
                        try await api.request(.put, "store/mailboxes/\(storeID)/photo", bodyData: body, idempotencyKey: key, timeout: 60)
                    }
                }
                guard self.opened == opened, StorePhotoScope.key(env.session) == opened else { return }
                finalState = updated.record.text("photo")
                result = .ok
                if !updated.record.isEmpty, updated.record.recordID == storeID { applied(updated.record) }
            } catch {
                guard self.opened == opened, StorePhotoScope.key(env.session) == opened else { return }
                if (error as? APIError)?.code == "reauth_required" {
                    // Refused before the key was read: a first try starts its clock again, a replay stays one.
                    if !replay { uploaded?.firstSent = nil }
                    needsReauth = true
                    return
                }
                if let problem = error as? StorePhotoProblem {
                    result = .refused(problem.message)
                    return
                }
                let outcome = MailboxStepResult.from(error) ?? .refused("Try again.")
                if working?.hasPrefix("Uploading") == true {
                    // An upload that failed changed no mailbox; the next try uploads again.
                    result = .refused(outcome.message)
                } else if replay, case let .refused(why) = outcome {
                    // A refused replay says nothing about the earlier attempt, so its key is kept.
                    result = .unknown("Asking again was refused, and the earlier attempt may have applied. \(why)")
                } else {
                    result = outcome
                    // A refusal ended that request; the next one gets its own key.
                    if case .refused = outcome {
                        uploaded?.setKey = UUID().uuidString
                        uploaded?.firstSent = nil
                    }
                }
            }
        }
    }

    private nonisolated static func upload(_ choice: StorePhotoChoice, api: APIClient, binding: MailboxRunBinding,
                                           origin: String) async throws -> WorkspaceValue {
        switch choice {
        case let .cropped(photo):
            let jpeg = photo.jpeg
            return try await binding.run {
                try await WorkspaceContext.$origin.withValue(origin) {
                    try await api.postMultipart("store/photos", fields: [:],
                                                file: .init(field: "file", filename: "photo.jpg", mimeType: "image/jpeg", data: jpeg))
                }
            }
        case .profile:
            let body = try APIClient.encoder.encode(["from": "profile"])
            return try await binding.run {
                try await WorkspaceContext.$origin.withValue(origin) {
                    try await api.request(.post, "store/photos", bodyData: body, idempotencyKey: UUID().uuidString)
                }
            }
        }
    }
}
