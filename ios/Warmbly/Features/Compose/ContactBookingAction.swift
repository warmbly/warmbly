import SwiftUI

// MARK: - Contact booking action

/// "Book a call": opens a contact-prefilled scheduling page once one is read; inside a `Menu`, present `ContactBookingSheet` instead.
struct ContactBookingAction: View {
    @Environment(AppEnvironment.self) private var env

    let contact: Contact
    /// Space above the button, applied only while it shows, so a hidden action leaves no gap in a stack.
    var topSpacing: CGFloat = 0

    @State private var booking = ComposeBookingLink()
    @State private var showSheet = false

    /// Whether this member may read the contact and the workspace's connections.
    @MainActor
    static func allowed(_ session: SessionStore) -> Bool {
        session.can(.viewContacts) && BookingConnections.allowed(session)
    }

    var body: some View {
        // The zero-size host keeps the loader and sheet mounted before any link is read; a Group with no content runs neither.
        ZStack(alignment: .leading) {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if Self.allowed(env.session), !booking.targets(env.session).isEmpty {
                Button {
                    showSheet = true
                } label: {
                    Label("Book a call", systemImage: "calendar.badge.plus")
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityHint("Choose a scheduling page to open, prefilled for this contact")
                .padding(.top, topSpacing)
            }
        }
        // `load` reads only for a member allowed to, and once per workspace; a role change re-checks it.
        .task(id: env.session.shellIdentity) { await booking.load(env.api, session: env.session) }
        .sheet(isPresented: $showSheet) {
            ContactBookingSheet(contact: contact)
        }
        .onChange(of: env.session.shellIdentity) { showSheet = false }
        .onChange(of: contact.id) { showSheet = false }
    }
}

// MARK: - Sheet

/// Lists eligible scheduling pages and what each receives, re-reads connections, then only opens the chosen page.
struct ContactBookingSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let contact: Contact

    private enum Phase: Equatable {
        case loading
        case denied
        case failed(String)
        case loaded
    }

    /// What the contact looked like when the sheet read its links; a change refuses the open.
    private struct Snapshot: Equatable {
        var id: String
        var email: String?
        var name: String?
    }

    @State private var phase: Phase = .loading
    @State private var targets: [BookingTarget] = []
    @State private var choice: String?
    @State private var owner: WorkspaceOwner?
    @State private var shell = ""
    @State private var snapshot: Snapshot?
    @State private var generation = 0
    @State private var opening = false
    @State private var notice: String?

    private var current: Snapshot {
        let email = contact.email.map(UniboxAddress.bare).flatMap { ComposeEmailAddress.isValid($0) ? $0 : nil }
        let full = [contact.firstName, contact.lastName].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return Snapshot(id: contact.id, email: email, name: BookingTarget.cleanName(full))
    }

    private var chosen: BookingTarget? { targets.first { $0.id == choice } }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Book a call")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if phase == .loaded, !targets.isEmpty { openBar }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: "\(env.session.shellIdentity)|\(contact.id)") { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView("Loading scheduling links…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .denied:
            ContentUnavailableView("Scheduling links aren't available to you",
                                   systemImage: "lock",
                                   description: Text("Reading this workspace's integrations needs permission to manage settings or use integrations."))
        case let .failed(message):
            ContentUnavailableView {
                Label("Couldn't load scheduling links", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded:
            if targets.isEmpty {
                ContentUnavailableView("No scheduling link",
                                       systemImage: "calendar",
                                       description: Text("Connect Calendly or Cal.com and save a secure (https) booking link under Integrations to book from here."))
            } else {
                list
            }
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(targets) { target in
                    Button {
                        choice = target.id
                        notice = nil
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: choice == target.id ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(choice == target.id ? WTheme.accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(target.host + target.url.path())
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(opening)
                    .accessibilityAddTraits(choice == target.id ? .isSelected : [])
                }
            } header: {
                Text(targets.count == 1 ? "Scheduling page" : "Choose a scheduling page")
            }
            Section {
                shareRow("Name", value: current.name, key: "name", missing: "No name on this contact; none is sent.")
                shareRow("Email", value: current.email, key: "email", missing: "No valid email on this contact; none is sent.")
                shareRow("Contact ID", value: current.id.isEmpty ? nil : current.id, key: "utm_content",
                         missing: "No contact ID; the booking can't be attributed to this contact.")
            } header: {
                Text("Sent with the link")
            } footer: {
                Text(chosen.map { "These go to \($0.providerName) at \($0.host) in the page address. \($0.providerName) returns the contact ID with the booking so Warmbly can attribute the meeting to this contact, even if they book with another email. The page opens in your browser; nothing is booked until someone picks a time." }
                     ?? "Choose a page to see where these go.")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func shareRow(_ title: String, value: String?, key: String, missing: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(key).font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            Text(value ?? missing)
                .font(value == nil ? .caption : .caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private var openBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                Task { await open() }
            } label: {
                Group {
                    if opening { ProgressView() } else {
                        Text(chosen.map { "Open \($0.providerName) page" } ?? "Choose a page")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(chosen == nil || opening)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Loading and opening

    private func load() async {
        generation += 1
        let gen = generation
        notice = nil
        opening = false
        guard ContactBookingAction.allowed(env.session), let owner = env.session.workspaceOwner else {
            phase = .denied
            targets = []
            return
        }
        let shell = env.session.shellIdentity
        let snapshot = current
        phase = .loading
        do {
            let fresh = try await BookingConnections.fetch(env.api, owner: owner)
            guard gen == generation, owner == env.session.workspaceOwner, shell == env.session.shellIdentity else { return }
            self.owner = owner
            self.shell = shell
            self.snapshot = snapshot
            targets = fresh
            // One page is preselected; with several the member chooses, and a vanished choice is cleared, never swapped.
            if fresh.count == 1 { choice = fresh[0].id } else if !fresh.contains(where: { $0.id == choice }) { choice = nil }
            phase = .loaded
        } catch let error as APIError {
            guard gen == generation else { return }
            if case let .server(status, _) = error, status == 403 { phase = .denied } else { phase = .failed(error.localizedDescription) }
        } catch {
            guard gen == generation else { return }
            phase = .failed("Scheduling links couldn't be loaded. Check your connection and try again.")
        }
    }

    /// Re-reads the connections and opens the chosen page only if access, contact and that exact page are unchanged.
    private func open() async {
        guard let target = chosen, let owner, let snapshot, !opening else { return }
        generation += 1
        let gen = generation
        opening = true
        defer { if gen == generation { opening = false } }
        let fresh = try? await BookingConnections.fetch(env.api, owner: owner)
        guard gen == generation else { return }
        guard ContactBookingAction.allowed(env.session), owner == env.session.workspaceOwner, shell == env.session.shellIdentity else {
            notice = "Your access or workspace changed, so the page wasn't opened."
            return
        }
        guard current == snapshot else {
            notice = "This contact changed. Check what will be sent, then open the page again."
            self.snapshot = current
            return
        }
        guard let fresh else {
            notice = "The scheduling link couldn't be checked again, so it wasn't opened. Try again."
            return
        }
        guard let still = fresh.first(where: { $0.id == target.id }), still == target else {
            targets = fresh
            if fresh.count == 1 { choice = fresh[0].id } else if !fresh.contains(where: { $0.id == choice }) { choice = nil }
            notice = "That scheduling link changed or was removed. Review the choice and open it again."
            return
        }
        let url = still.prefilled(email: snapshot.email, name: snapshot.name, contactID: snapshot.id.isEmpty ? nil : snapshot.id)
        guard BookingTarget.validated(url.absoluteString) != nil else {
            notice = "That scheduling link isn't a secure web address, so it wasn't opened."
            return
        }
        openURL(url)
        dismiss()
    }
}
