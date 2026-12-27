import Foundation
import SwiftUI

/// Opens a pasted invitation link while signed out and carries it into the next sign-in or signup.
struct InvitationLinkSheet: View {
    /// A link the app was opened with; it is checked and looked up like a pasted one, never accepted.
    var initialLink: String = ""
    /// Called with the invitation chosen; the sign-in screen fills in its address.
    let onContinue: (SessionStore.PendingInvitation, InvitationPreview) -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var preview: InvitationPreview?
    @State private var token: String?
    /// The server the invitation was looked up on; it is used only there.
    @State private var lookedUpOn: String?
    @State private var busy = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let preview, let token {
                        previewCard(preview, token: token)
                    } else {
                        entry
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .animation(.snappy, value: preview)
            }
            .background(WTheme.canvas)
            .navigationTitle("Join a workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sensoryFeedback(.error, trigger: errorMessage)
        .task {
            guard !initialLink.isEmpty, link.isEmpty, preview == nil else { return }
            link = initialLink
            await lookUp()
        }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste the invitation link from your email. You'll sign in or create an account next, and join the workspace as soon as you're in.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Invitation link", text: $link, axis: .vertical)
                .lineLimit(1 ... 3)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .submitLabel(.go)
                .onSubmit { Task { await lookUp() } }
                .padding(14)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong))
            HStack {
                PasteButton(payloadType: String.self) { values in
                    guard let value = values.first else { return }
                    link = value
                    Task { await lookUp() }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                Spacer()
            }
            Button {
                Task { await lookUp() }
            } label: {
                if busy { ProgressView().tint(WTheme.inkInverse) } else { Text("Look up invitation") }
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            .disabled(!PastedToken.plausible(link))
            .allowsHitTesting(!busy)
        }
        .onAppear { focused = true }
    }

    private func previewCard(_ preview: InvitationPreview, token: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: preview.expired ? "envelope.badge.shield.half.filled" : "envelope.open.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(preview.expired ? WTheme.warning : WTheme.accent)
                    .frame(width: 48, height: 48)
                    .background((preview.expired ? WTheme.warning : WTheme.accent).opacity(0.13), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.organizationName)
                        .displayFont(22, weight: .semibold)
                        .foregroundStyle(WTheme.ink)
                    Text(preview.inviterName.map { "\($0) invited \(preview.email)" } ?? "Invitation for \(preview.email)")
                        .font(.system(size: 14))
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            let roles = preview.roles.compactMap(\.name).filter { !$0.isEmpty }
            if !roles.isEmpty {
                Text("Role: " + roles.joined(separator: ", "))
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
            }
            if preview.expired {
                Text("This invitation has expired. Ask whoever invited you to send a new one.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use another link") {
                    self.preview = nil
                    self.token = nil
                    link = ""
                }
                .buttonStyle(.bordered)
            } else {
                Text("Sign in or create an account with \(preview.email). Invitations only work for the address they were sent to.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Continue as \(preview.email)") {
                    // Tagged with the server it was looked up on, so a server change since leaves it unused.
                    onContinue(.init(token: token, organizationName: preview.organizationName, email: preview.email,
                                     origin: lookedUpOn ?? APIClient.originKey()), preview)
                    dismiss()
                }
                .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            }
        }
    }

    private func lookUp() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            // The link's address and the lookup are read from one server, the one configured when Continue was tapped.
            let tag = await env.session.flowStart()
            let (candidate, found): (String, InvitationPreview) = try await env.session.onServer(tag) {
                let candidate = try await PastedToken.checked(link, for: .invitation, api: env.api)
                let found: InvitationPreview = try await env.api.get("invitations/lookup", query: ["token": candidate], authorized: false)
                return (candidate, found)
            }
            token = candidate
            lookedUpOn = tag.origin
            preview = found
            link = ""
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}

/// Completes a password reset from a pasted link; nothing typed is kept after the sheet closes.
struct PasswordResetLinkSheet: View {
    var email: String
    /// A link the app was opened with; it fills the field, and opening it still waits for Continue.
    var initialLink: String = ""
    /// Called once the password is set, so the sign-in screen can ask for it.
    let onReset: () -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var session: String?
    @State private var password = ""
    @State private var confirm = ""
    @State private var busy = false
    @State private var errorMessage: String?
    @FocusState private var field: Field?

    private enum Field { case link, password, confirm }

    private var ready: Bool { password.count >= 8 && password == confirm }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if session == nil { linkEntry } else { passwordEntry }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .animation(.snappy, value: session)
            }
            .background(WTheme.canvas)
            .navigationTitle("Reset password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .sensoryFeedback(.error, trigger: errorMessage)
        .onAppear {
            if !initialLink.isEmpty, link.isEmpty, session == nil { link = initialLink }
        }
    }

    private var linkEntry: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste the reset link from the email we sent. It works once, for an hour.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Reset link", text: $link, axis: .vertical)
                .lineLimit(1 ... 3)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($field, equals: .link)
                .padding(14)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong))
            HStack {
                PasteButton(payloadType: String.self) { values in
                    guard let value = values.first else { return }
                    link = value
                    Task { await openLink() }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                Spacer()
            }
            Button {
                Task { await openLink() }
            } label: {
                if busy { ProgressView().tint(WTheme.inkInverse) } else { Text("Continue") }
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            .disabled(!PastedToken.plausible(link))
            .allowsHitTesting(!busy)
        }
        .onAppear { field = .link }
    }

    private var passwordEntry: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a new password of at least 8 characters. Every device signed in to this account is signed out.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            // AutoFill saves the new password against this address.
            TextField("", text: .constant(email))
                .textContentType(.username)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityHidden(true)
            SecureField("New password", text: $password)
                .textContentType(.newPassword)
                .focused($field, equals: .password)
                .submitLabel(.next)
                .onSubmit { field = .confirm }
                .padding(14)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            if !password.isEmpty { PasswordStrengthBar(password: password) }
            SecureField("Confirm password", text: $confirm)
                .textContentType(.newPassword)
                .focused($field, equals: .confirm)
                .submitLabel(.go)
                .onSubmit { Task { await save() } }
                .padding(14)
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            if !confirm.isEmpty, confirm != password {
                Text("The passwords don't match.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.inkSecondary)
            }
            Button {
                Task { await save() }
            } label: {
                if busy { ProgressView().tint(WTheme.inkInverse) } else { Text("Set password") }
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            .disabled(!ready)
            .allowsHitTesting(!busy)
        }
        .onAppear { field = .password }
    }

    private func openLink() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            let tag = await env.session.flowStart()
            session = try await env.session.onServer(tag) {
                let token = try await PastedToken.checked(link, for: .passwordReset, api: env.api)
                return try await env.session.openPasswordReset(linkToken: token)
            }
            link = ""
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func save() async {
        guard let session, ready, !busy else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            try await env.session.confirmPasswordReset(session: session, password: password)
            password = ""
            confirm = ""
            onReset()
            dismiss()
        } catch {
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}
