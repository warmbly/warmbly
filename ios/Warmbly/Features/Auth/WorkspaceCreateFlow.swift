import SwiftUI
import UIKit

/// Two steps: name the workspace, then optionally invite teammates. The org is
/// created (and invites sent) at the very end, so the flow works both as the
/// zero-orgs gate (the session flips to ready underneath it) and as a sheet
/// from the workspace switcher.
struct WorkspaceCreateFlow: View {
    /// How the flow is presented: the `.selectOrg` gate offers Sign out and
    /// cannot be dismissed; a cover (switcher/picker) offers Cancel.
    enum Context {
        case gate
        case cover
    }

    private enum Page: Int, CaseIterable {
        case name, invite
    }

    @Environment(AppEnvironment.self) private var env

    var context: Context = .cover
    /// Cover presenters pass their `isPresented` reset here; the environment
    /// DismissAction can no-op when the cover is launched from inside a
    /// detented sheet, so dismissal goes through the binding directly.
    var onClose: () -> Void = {}

    @State private var page = Page.name
    @State private var direction = 1.0
    @State private var name = ""
    @State private var inviteEmails: [InviteEntry] = [InviteEntry()]
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorPulse = 0
    /// Set once the server has made the workspace, so a retry opens it instead of creating another.
    @State private var createdOrgID: String?

    @FocusState private var nameFocused: Bool
    @FocusState private var focusedInvite: UUID?

    private struct InviteEntry: Identifiable {
        let id = UUID()
        var email = ""
    }

    var body: some View {
        FlowScreen(picture: context == .gate ? .beside : .none) {
            topBar
        } form: {
            form
        }
        .flowSheet()
        .interactiveDismissDisabled(busy || createdOrgID != nil || !name.isEmpty)
        .sensoryFeedback(.impact(weight: .light), trigger: page)
        .sensoryFeedback(.error, trigger: errorPulse)
    }

    private var pageTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: direction > 0 ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: direction > 0 ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        FlowTopBar(
            title: context == .gate ? nil : "New workspace",
            onBack: page == .name || createdOrgID != nil ? nil : { goBack() },
            progress: (page.rawValue, Page.allCases.count)
        ) {
            if context == .gate {
                // Nothing to go back to without a workspace; the only exit
                // is signing out, like the web's select-org gate.
                FlowBarTextButton(title: "Sign out") {
                    Task { await env.session.logout() }
                }
                .disabled(busy)
            } else {
                // Presented as a cover: the app's standard circular close.
                FlowBarButton(symbol: "xmark", label: "Cancel") { onClose() }
                    .disabled(busy)
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            FlowScroll { pageContent }

            footer
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var pageContent: some View {
        Group {
            switch page {
            case .name: namePage
            case .invite: invitePage
            }
        }
        .padding(.top, 24)
        .padding(.bottom, 8)
        .transition(pageTransition)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.negative)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            Button {
                Task { await advance() }
            } label: {
                FlowPrimaryLabel(title: page == .invite ? "Create workspace" : "Continue", busy: busy, enabled: canAdvance)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy || !canAdvance)

            if page == .invite {
                Button("Skip for now") {
                    // Skipping sends nothing, whatever was typed.
                    errorMessage = nil
                    Task { await submit(invites: []) }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .disabled(busy)
                .transition(.opacity)
            }
        }
        .modifier(FlowFooterPadding())
        .animation(.easeOut(duration: 0.2), value: page)
        .animation(.easeOut(duration: 0.2), value: errorMessage != nil)
    }

    // MARK: - Pages

    private func pageTitle(_ title: String, _ subtitle: String) -> some View { FlowTitle(title, subtitle) }

    private var namePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle(
                "Name your workspace",
                "One home for your team's mailboxes, contacts and campaigns."
            )

            TextField("Acme outbound", text: $name)
                .focused($nameFocused)
                .submitLabel(.continue)
                .onSubmit { Task { await advance() } }
                .flowField(focused: nameFocused)

            Text("You'll be the owner. Rename it or invite more people anytime.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 12)
        }
        .onAppear {
            if name.isEmpty { nameFocused = true }
        }
    }

    private var invitePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle(
                "Invite your team",
                "Optional. They'll get an email invitation to join \(name.trimmingCharacters(in: .whitespaces))."
            )

            VStack(spacing: 12) {
                ForEach($inviteEmails) { $entry in
                    inviteField($entry)
                }
            }

            if inviteEmails.count < 5 {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        inviteEmails.append(InviteEntry())
                    }
                } label: {
                    Label("Add another teammate", systemImage: "plus.circle.fill")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(WTheme.accent)
                }
                .buttonStyle(PressableButtonStyle())
                .padding(.top, 14)
            }

            Text("Everyone joins as a Viewer, with read-only access. Change roles later in Team.")
                .font(.system(size: 13))
                .foregroundStyle(.tertiary)
                .padding(.top, 12)
        }
    }

    private func inviteField(_ entry: Binding<InviteEntry>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.tertiary)
            TextField("teammate@company.com", text: entry.email)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedInvite, equals: entry.wrappedValue.id)
                .font(.system(size: 16))
            if inviteEmails.count > 1 {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        inviteEmails.removeAll { $0.id == entry.wrappedValue.id }
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove teammate")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
        .overlay(
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(focusedInvite == entry.wrappedValue.id ? WTheme.accent : .clear, lineWidth: 1.8)
        )
        .animation(.easeOut(duration: 0.18), value: focusedInvite)
    }

    // MARK: - Flow

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// Loose shape check, mirroring the paste importer: enough to catch typos
    /// without rejecting unusual but valid addresses.
    private func looksLikeEmail(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespaces)
        return t.contains("@") && t.contains(".") && !t.hasSuffix("@")
    }

    /// Each address once, in the order typed, leaving out the member's own.
    private var validInvites: [String] {
        let own = env.session.user?.email.lowercased()
        var seen = Set<String>()
        return inviteEmails
            .map { $0.email.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { looksLikeEmail($0) && $0 != own && seen.insert($0).inserted }
    }

    private var canAdvance: Bool {
        switch page {
        case .name:
            return trimmedName.count >= 2
        case .invite:
            // Empty fields are fine (invites are optional), but a half-typed
            // address should be fixed or cleared, not silently dropped.
            return inviteEmails.allSatisfy {
                let t = $0.email.trimmingCharacters(in: .whitespaces)
                return t.isEmpty || looksLikeEmail(t)
            }
        }
    }

    private func goBack() {
        guard let previous = Page(rawValue: page.rawValue - 1) else { return }
        errorMessage = nil
        direction = -1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = previous
        }
    }

    private func advance() async {
        guard canAdvance, !busy else { return }
        errorMessage = nil
        if page == .invite {
            await submit(invites: validInvites)
            return
        }
        nameFocused = false
        direction = 1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            page = Page(rawValue: page.rawValue + 1) ?? .invite
        }
    }

    /// Creates the workspace once and sends invitations in it; failures are reported via the session notice for Team.
    private func submit(invites: [String]) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let session = env.session
        let api = env.api
        do {
            if let createdOrgID {
                // Created on an earlier attempt that failed while opening it.
                try await session.switchOrganization(createdOrgID)
            } else {
                try await session.createOrganization(name: trimmedName) { createdOrgID = $0 }
            }
        } catch {
            withAnimation(.easeOut(duration: 0.2)) {
                errorMessage = createdOrgID == nil
                    ? error.localizedDescription
                    : "\(trimmedName) was created but didn't open. \(error.localizedDescription)"
            }
            errorPulse += 1
            return
        }
        guard let orgID = createdOrgID, let owner = session.workspaceOwner, owner.orgID == orgID else {
            // Something else took the session over; invitations are never sent from another workspace.
            if !invites.isEmpty, session.user != nil {
                session.sessionNotice = Self.unsentNotice(invites, reason: "The workspace changed before they went out.")
            }
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if context == .cover { onClose() }
        // In the gate context RootView has already swapped this flow out.
        guard !invites.isEmpty else { return }
        let unsent = await WorkspaceContext.$owner.withValue(owner) {
            await Self.sendInvites(invites, api: api)
        }
        guard let unsent, session.workspaceOwner == owner else { return }
        session.sessionNotice = unsent
    }

    /// Invites each address once as a read-only Viewer; returns a message about failures, or nil when all went out.
    private static func sendInvites(_ emails: [String], api: APIClient) async -> String? {
        let viewer: String
        do {
            let roles: WorkspaceValue = try await api.get("organization/roles")
            guard let id = roles.record.rows("data").first(where: { $0.text("name") == "Viewer" })?.recordID,
                  !id.isEmpty else {
                return unsentNotice(emails, reason: "This workspace has no Viewer role to invite them with.")
            }
            viewer = id
        } catch {
            return failureNotice(error, emails)
        }
        var failed: [(String, String)] = []
        for (index, email) in emails.enumerated() {
            do {
                try await api.change(.post, "organization/members/invite",
                                     ["email": .string(email), "role_ids": .strings([viewer])])
            } catch let error as APIError where error.code == "reauth_required" {
                // Every later invitation would be refused the same way.
                return unsentNotice(Array(emails[index...]) + failed.map(\.0),
                                    reason: "Sending invitations needs a recent sign-in.")
            } catch let error as RequestScopeError {
                return error == .signedOut ? nil : failureNotice(error, Array(emails[index...]) + failed.map(\.0))
            } catch {
                failed.append((email, error.localizedDescription))
            }
        }
        guard !failed.isEmpty else { return nil }
        let reasons = Set(failed.map(\.1))
        return unsentNotice(failed.map(\.0), reason: reasons.count == 1 ? reasons.first : nil)
    }

    private static func failureNotice(_ error: Error, _ emails: [String]) -> String? {
        if case RequestScopeError.signedOut = error { return nil }
        return unsentNotice(emails, reason: error.localizedDescription)
    }

    private static func unsentNotice(_ emails: [String], reason: String?) -> String {
        let who = emails.count == 1
            ? "The invitation to \(emails[0]) wasn't sent."
            : "Invitations to \(emails.joined(separator: ", ")) weren't sent."
        let why = reason.map { " \($0)" } ?? ""
        return "Your workspace is ready. \(who)\(why) Send \(emails.count == 1 ? "it" : "them") again from Team."
    }
}
