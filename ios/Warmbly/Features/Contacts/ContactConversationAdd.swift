import SwiftUI

/// Adds a conversation's outside party as a contact after review; the address is fixed and nothing else (campaigns, labels, subscription) is sent.
struct ContactConversationAddSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    /// The bare, validated address the lookup found no contact for.
    let email: String
    /// The workspace, sign-in and server the lookup ran in; the add is refused once any of them changed.
    let scope: UniboxActionScope
    let onAdded: @MainActor (Contact) async -> Void

    @State private var firstName: String
    @State private var lastName: String
    @State private var company = ""
    @State private var busy = false
    @State private var error: String?
    /// A new add while an earlier one of this address may have gone through, frozen as the reviewed start-over it would be.
    @State private var blocked: ContactCreateRequest?
    /// The exact tap a fresh sign-in reruns, under the key it first went out with.
    @State private var reauthRequest: ContactCreateRequest?

    private let suggestedFirst: String
    private let suggestedLast: String

    init(email: String, senderHeader: String?, scope: UniboxActionScope, onAdded: @escaping @MainActor (Contact) async -> Void) {
        self.email = email
        self.scope = scope
        self.onAdded = onAdded
        let name = Self.suggestedName(senderHeader)
        suggestedFirst = name.first
        suggestedLast = name.last
        _firstName = State(initialValue: name.first)
        _lastName = State(initialValue: name.last)
    }

    /// Whether this address may be offered at all: one valid bare address.
    static func canOffer(_ email: String) -> Bool {
        let bare = UniboxAddress.bare(email)
        return !bare.isEmpty && bare == email.trimmingCharacters(in: .whitespacesAndNewlines) && ComposeEmailAddress.isValid(bare)
    }

    /// The display name from a `"Name <addr>"` header, split as the dashboard splits it; never an address.
    static func suggestedName(_ header: String?) -> (first: String, last: String) {
        guard let header, header.contains("<") else { return ("", "") }
        let display = UniboxAddress.display(header)
        guard !display.contains("@"), display != UniboxAddress.bare(header) else { return ("", "") }
        let parts = display.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first else { return ("", "") }
        return (first, parts.dropFirst().joined(separator: " "))
    }

    /// An earlier add of this address in this workspace whose answer never arrived.
    private var retry: SocialRetry {
        ContactCreateSender.retry("contacts-create:conversation:\(email.lowercased())", owner: scope.owner)
    }

    private var dirty: Bool {
        firstName != suggestedFirst || lastName != suggestedLast || !company.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Email", value: email)
                        .textSelection(.enabled)
                } footer: {
                    Text("The address from this conversation. To add someone else, use Contacts.")
                }
                Section {
                    TextField("First name", text: $firstName)
                        .textContentType(.givenName)
                    TextField("Last name", text: $lastName)
                        .textContentType(.familyName)
                    TextField("Company", text: $company)
                        .textContentType(.organizationName)
                } header: {
                    Text("Details")
                } footer: {
                    Text((suggestedFirst.isEmpty
                          ? "Optional. Nothing else is set: no campaigns, labels or other changes."
                          : "Taken from the sender's name; change it if it's wrong. Nothing else is set: no campaigns, labels or other changes.")
                         + " If someone adds this address first, this updates their contact instead of making a second one: what you type replaces their details and empty fields keep theirs.")
                }
                if let banner = retry.banner {
                    Section {
                        Label(banner, systemImage: "questionmark.circle")
                            .font(.footnote)
                            .foregroundStyle(WTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(WTheme.negative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(busy)
            .navigationTitle("Add as contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("Add") { Task { await prepare() } }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // Typed details are not lost to a stray swipe, and nothing closes mid-request.
        .interactiveDismissDisabled(busy || dirty)
        .onChange(of: env.session.shellIdentity) { if !busy { dismiss() } }
        .confirmationDialog("An earlier add may have gone through", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } }),
                            titleVisibility: .visible, presenting: blocked) { request in
            Button("Send these details") { Task { await send(request) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Warmbly couldn't confirm whether an earlier add of \(email) went through. Check Contacts first. Sending writes what you typed now, and if the address is already a contact it updates them.")
        }
        .sheet(isPresented: Binding(get: { reauthRequest != nil }, set: { if !$0 { reauthRequest = nil } })) {
            ReauthSheet(reason: "Adding contacts needs a recent sign-in.", actionTitle: "Confirm and add") {
                guard let request = reauthRequest else { return }
                reauthRequest = nil
                Task { await send(request) }
            }
        }
    }

    /// Freezes the input: a new add goes now, an unchanged earlier one asks for its answer, a new one after an unanswered add needs confirmation.
    private func prepare() async {
        guard !busy else { return }
        error = nil
        // Checked at the write: the role, a reseller pause or the workspace can change while the sheet is open.
        guard ContactAccess.canManage(env.session) else {
            error = String(localized: "Your role or this workspace's status no longer allows adding contacts.")
            return
        }
        guard Self.canOffer(email) else {
            error = String(localized: "This address can't be added as a contact.")
            return
        }
        let body = ContactCreateBody(
            firstName: firstName.trimmingCharacters(in: .whitespacesAndNewlines),
            lastName: lastName.trimmingCharacters(in: .whitespacesAndNewlines),
            email: email,
            company: company.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard scope.owner == env.session.workspaceOwner else {
            error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        let request: ContactCreateRequest
        do {
            let plan = try ContactCreatePlan(scope: scope, access: env.session.shellIdentity, context: nil, bodies: [body],
                                             summary: "Adding \(email)")
            guard let made = ContactCreateSender.request(plan, retry: retry) else {
                error = RequestScopeError.workspaceChanged.localizedDescription
                return
            }
            request = made
        } catch {
            self.error = error.localizedDescription
            return
        }
        if request.tap.startsOver {
            blocked = request
            return
        }
        await send(request)
    }

    /// Sends exactly the tapped request; the sheet stays open with everything typed when it doesn't finish.
    private func send(_ request: ContactCreateRequest) async {
        guard !busy else { return }
        error = nil
        busy = true
        defer { busy = false }
        do {
            let created = try await ContactCreateSender.send(request, retry: retry, env: env)
            guard let contact = created.first(where: { ContactCreatePlan.address($0.email ?? "") == ContactCreatePlan.address(email) }) else {
                error = String(localized: "The server didn't return this contact. Check Contacts before adding again.")
                return
            }
            await onAdded(contact)
            dismiss()
        } catch let failure as APIError where failure.code == "reauth_required" {
            reauthRequest = request
        } catch {
            guard !ContactAccess.isAbandoned(error) else { return }
            self.error = error.localizedDescription
        }
    }
}
