import SwiftUI

/// The contact's handle on each social channel with its consent basis, and Add, Edit and Remove for members who manage contacts.
struct ContactSocialCard: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    let store: ContactDetailStore
    /// Called with the stored contact after a change, so the list shows it too.
    var onSaved: (Contact) -> Void = { _ in }

    @State private var editing: ContactSocialEditTarget?
    @State private var removing: ContactSocialChannel?
    @State private var busy = false
    @State private var warning: String?

    private var social: [String: ContactSocialIdentity] {
        (store.contact.social ?? [:]).filter { !$0.value.handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var canManage: Bool { ContactAccess.canManage(env.session) && store.unavailable == nil }
    private var present: [ContactSocialChannel] { ContactSocialChannel.ordered(social.keys) }
    private var missing: [ContactSocialChannel] { ContactSocialChannel.known.filter { social[$0.id] == nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Social profiles").font(.system(size: 15, weight: .semibold)).foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                if canManage, !missing.isEmpty {
                    Menu {
                        ForEach(missing) { channel in
                            Button(channel.label, systemImage: channel.symbol) {
                                editing = ContactSocialEditTarget(channel: channel, seen: nil)
                            }
                        }
                    } label: {
                        Label("Add", systemImage: "plus").font(.system(size: 13, weight: .semibold)).frame(minHeight: 44)
                    }
                    .disabled(busy)
                }
            }
            if present.isEmpty {
                Text("No social profiles yet. Campaign steps on a channel pass over a contact with no handle there.")
                    .font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(present) { channel in
                if let identity = social[channel.id] { row(channel, identity) }
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12.5)).foregroundStyle(WTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        .sheet(item: $editing) { target in
            ContactSocialEditor(store: store, target: target) { saved in
                warning = nil
                onSaved(saved)
            }
        }
        .confirmationDialog(
            removing.map { "Remove the \($0.label) handle?" } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { channel in
            Button("Remove", role: .destructive) { remove(channel) }
            Button("Cancel", role: .cancel) {}
        } message: { channel in
            Text("Campaign steps on \(channel.label) pass this contact over until a handle is added again. Any consent recorded for it is removed with it.")
        }
        .onChange(of: env.session.workspaceOwner) { editing = nil; removing = nil; warning = nil }
        .onChange(of: canManage) { _, allowed in if !allowed { editing = nil; removing = nil } }
    }

    private func row(_ channel: ContactSocialChannel, _ identity: ContactSocialIdentity) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: channel.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.label).font(.system(size: 12, weight: .medium)).foregroundStyle(WTheme.inkTertiary)
                Text(verbatim: identity.handle)
                    .font(.system(size: 14)).foregroundStyle(WTheme.ink)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
                consentLine(channel, identity)
                if !channel.editable {
                    Text("This app version shows this channel but can't change it.")
                        .font(.system(size: 11.5)).foregroundStyle(WTheme.inkTertiary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 6)
            let link = ContactSocialHandle.profileURL(channel.id, identity.handle)
            if link != nil || (canManage && channel.editable) {
                Menu {
                    if let link {
                        // Opened only on this tap, outside the app; nothing from the profile is loaded here.
                        Button("Open profile in \(channel.label)", systemImage: "arrow.up.right.square") { openURL(link) }
                    }
                    if canManage, channel.editable {
                        Button("Edit", systemImage: "pencil") {
                            editing = ContactSocialEditTarget(channel: channel, seen: identity)
                        }
                        Button("Remove", systemImage: "trash", role: .destructive) { removing = channel }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(channel.label) actions")
                .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private func consentLine(_ channel: ContactSocialChannel, _ identity: ContactSocialIdentity) -> some View {
        if let basis = identity.consentBasis {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield").font(.system(size: 10.5, weight: .semibold))
                Text(ContactConsentBasis(id: basis).label)
                if let at = identity.consentRecordedAt {
                    Text("· \(WFormat.relative(at))").foregroundStyle(WTheme.inkTertiary)
                }
            }
            .font(.system(size: 12)).foregroundStyle(WTheme.positive)
        } else if let effect = channel.noConsentEffect {
            Text(effect).font(.system(size: 12)).foregroundStyle(WTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func remove(_ channel: ContactSocialChannel) {
        guard canManage, !busy else { return }
        let seen = social[channel.id]
        let owner = env.session.workspaceOwner
        busy = true
        warning = nil
        Task {
            defer { busy = false }
            do {
                let saved = try await store.writeSocial(env, channel: channel.id, seen: seen, write: nil)
                guard env.session.workspaceOwner == owner else { return }
                onSaved(saved)
            } catch {
                guard env.session.workspaceOwner == owner, !ContactAccess.isAbandoned(error) else { return }
                env.session.notePartnerRefusal((error as? APIError)?.code, in: owner?.orgID)
                warning = error.localizedDescription
            }
        }
    }
}

/// Which channel the editor opens on, and the identity the member saw when they opened it (nil to add one).
struct ContactSocialEditTarget: Identifiable {
    let channel: ContactSocialChannel
    let seen: ContactSocialIdentity?
    var id: String { channel.id }
}

/// Add or edit one handle and its consent basis. Consent is only ever what the member picks here.
private struct ContactSocialEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: ContactDetailStore
    let channel: ContactSocialChannel
    let onSaved: (Contact) -> Void

    @State private var seen: ContactSocialIdentity?
    @State private var handle: String
    @State private var basis: String?
    @State private var saving = false
    @State private var error: String?
    @State private var confirmConsent = false
    @State private var confirmDiscard = false

    init(store: ContactDetailStore, target: ContactSocialEditTarget, onSaved: @escaping (Contact) -> Void) {
        self.store = store
        channel = target.channel
        self.onSaved = onSaved
        _seen = State(initialValue: target.seen)
        _handle = State(initialValue: target.seen?.handle ?? "")
        _basis = State(initialValue: target.seen?.consentBasis)
    }

    private var canManage: Bool { ContactAccess.canManage(env.session) && store.unavailable == nil }
    private var trimmed: String { handle.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var problem: String? { ContactSocialHandle.problem(channel, handle) }
    private var handleChanged: Bool { trimmed != (seen?.handle ?? "") }
    /// A new identity starts without consent; an earlier basis is never carried over to it.
    private var carriedBasis: String? { handleChanged ? nil : seen?.consentBasis }
    private var dirty: Bool { handleChanged || basis != (seen?.consentBasis) }
    private var canSave: Bool { canManage && !saving && !trimmed.isEmpty && problem == nil && dirty }
    /// Recording a basis the identity did not already hold is a claim the member makes, so it is confirmed.
    private var assertsConsent: Bool { basis != nil && basis != carriedBasis }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(channel.placeholder, text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(channel.id == "whatsapp" ? .phonePad : .default)
                        .disabled(!canManage || saving)
                        .onChange(of: handle) { _, _ in
                            error = nil
                            // A changed identity needs its own consent choice.
                            if handleChanged, basis != nil, basis == seen?.consentBasis { basis = nil }
                        }
                } header: {
                    Text("\(channel.label) handle")
                } footer: {
                    if let problem { Text(problem).foregroundStyle(WTheme.negative) } else { Text(channel.hint) }
                }
                if !channel.bases.isEmpty || basis != nil {
                    Section {
                        Picker("Consent", selection: $basis) {
                            Text("No consent recorded").tag(String?.none)
                            ForEach(channel.pickerBases(keeping: carriedBasis), id: \.self) { id in
                                Text(ContactConsentBasis(id: id).label).tag(String?.some(id))
                            }
                        }
                        .disabled(!canManage || saving)
                    } header: {
                        Text("Consent for outreach")
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            if let hint = basis.flatMap({ ContactConsentBasis(id: $0).hint }) {
                                Text(hint)
                            } else if basis == nil, let effect = channel.noConsentEffect {
                                Text(effect)
                            }
                            if handleChanged, seen?.consentBasis != nil {
                                Text("Consent recorded for the old handle doesn't carry over. Choose it again only if it applies to this one.")
                            }
                            Text("Record only consent you actually hold. Warmbly never fills this in for you.")
                        }
                    }
                }
                if !canManage {
                    Section {
                        Label("Your role or this workspace's status no longer allows changing contacts.", systemImage: "lock")
                            .foregroundStyle(WTheme.warning)
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    }
                }
            }
            .contactFormChrome()
            .navigationTitle(seen == nil ? "Add \(channel.label)" : "Edit \(channel.label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") { if assertsConsent { confirmConsent = true } else { save() } }
                            .fontWeight(.semibold)
                            .disabled(!canSave)
                    }
                }
            }
            .interactiveDismissDisabled(dirty || saving)
            .confirmationDialog("Record consent?", isPresented: $confirmConsent, titleVisibility: .visible) {
                Button("Record \(basis.map { ContactConsentBasis(id: $0).label } ?? "")") { save() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Campaign steps on \(channel.label) may then reach this contact. Only record it if they agreed or you already talk with them there.")
            }
            .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func save() {
        guard canSave else { return }
        let write = ContactSocialWrite(handle: trimmed, consentBasis: basis)
        let owner = env.session.workspaceOwner
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let saved = try await store.writeSocial(env, channel: channel.id, seen: seen, write: write)
                guard env.session.workspaceOwner == owner else { return }
                onSaved(saved)
                dismiss()
            } catch is ContactSocialConflict {
                // The member's typing stays; the baseline moves to what is stored now.
                seen = store.contact.social?[channel.id]
                self.error = ContactSocialConflict().errorDescription
            } catch {
                guard env.session.workspaceOwner == owner, !ContactAccess.isAbandoned(error) else { return }
                env.session.notePartnerRefusal((error as? APIError)?.code, in: owner?.orgID)
                self.error = error.localizedDescription
            }
        }
    }
}
