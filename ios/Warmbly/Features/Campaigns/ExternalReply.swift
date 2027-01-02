import SwiftUI

// MARK: - Model

/// A reply a teammate recorded by hand (`models.ExternalReply`): a call, a text, an answer in person.
struct ExternalReply: Codable, Hashable, Sendable {
    var id: String?
    var source: String?
    var note: String?
    var stopScope: String?
    var recordedBy: String?
    var recordedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, source, note
        case stopScope = "stop_scope"
        case recordedBy = "recorded_by"
        case recordedAt = "recorded_at"
    }

    /// The same object read from a contact's campaign row; nil when the lead has none.
    init?(_ row: WorkspaceDocument) {
        guard !row.isEmpty else { return nil }
        id = row.text("id")
        source = row.text("source")
        note = row.text("note")
        stopScope = row.text("stop_scope")
        recordedBy = row.text("recorded_by")
        recordedAt = CampaignDates.instant(row.text("recorded_at"))
    }

    var label: String { "Replied · \(ExternalReplyChannel.label(source))" }
}

enum ExternalReplyChannel: String, CaseIterable, Identifiable {
    case phone, sms, linkedin, whatsapp, email
    case inPerson = "in_person"
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .phone: "Phone"
        case .sms: "SMS"
        case .linkedin: "LinkedIn"
        case .whatsapp: "WhatsApp"
        case .email: "Email"
        case .inPerson: "In person"
        case .other: "Other"
        }
    }

    /// A channel in words; one this build doesn't know is still named.
    static func label(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Other" }
        return Self(rawValue: raw)?.label ?? raw.workspaceLabel
    }
}

/// What recording a reply does to the lead's follow-ups.
enum ExternalReplyStop: String, CaseIterable, Identifiable {
    case campaign
    case allActive = "all_active"
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .campaign: "Stop in this campaign"
        case .allActive: "Stop here and in all active campaigns"
        case .none: "Keep follow-ups as scheduled"
        }
    }
}

// MARK: - Target

/// The leads and saved reply on screen when the sheet opened, with the member and workspace they belong to.
struct ExternalReplyTarget: Identifiable {
    let id = UUID()
    let campaignID: String
    let campaignName: String
    let contactIDs: [String]
    let name: String
    let reply: ExternalReply?
    let owner: WorkspaceOwner
    let shell: String

    /// `handler.BulkLeadMax`.
    static let bulkMax = 500
    static let bulkRefusal = "Select up to 500 individual leads to mark replies"

    @MainActor
    init?(campaignID: String, campaignName: String, contactIDs: [String], name: String, reply: ExternalReply? = nil, session: SessionStore) {
        guard let owner = session.workspaceOwner, !campaignID.isEmpty, !contactIDs.isEmpty, contactIDs.count <= Self.bulkMax else { return nil }
        // Without the permission there is nothing to open but a saved reply.
        guard reply != nil || CampaignAccess(session: session).markReplied else { return nil }
        self.campaignID = campaignID
        self.campaignName = campaignName
        self.contactIDs = contactIDs
        self.name = name
        self.reply = reply
        self.owner = owner
        shell = session.shellIdentity
    }

    @MainActor func current(_ session: SessionStore) -> Bool {
        session.workspaceOwner == owner && session.shellIdentity == shell && !session.isSwitchingOrganization
    }
}

// MARK: - Badge

/// "Replied · Phone" on a lead somebody marked by hand.
struct ExternalReplyBadge: View {
    let reply: ExternalReply

    var body: some View {
        Label(reply.label, systemImage: "checkmark")
            .font(.caption.weight(.medium))
            .foregroundStyle(WTheme.positive)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(WTheme.positive.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(reply.label)
    }
}

// MARK: - Sheet

/// Records a reply by hand, or shows the saved one with Undo for members who manage campaigns.
struct ExternalReplySheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let target: ExternalReplyTarget
    /// Runs after the server answered, so the screen behind refreshes.
    let onChanged: @MainActor () async -> Void

    @State private var channel: ExternalReplyChannel?
    @State private var stop = ExternalReplyStop.campaign
    @State private var note = ""
    @State private var action = WorkspaceAction()
    @State private var result: String?

    private static let noteMax = 500

    private var access: CampaignAccess { CampaignAccess(session: env.session) }
    private var readOnly: Bool { !access.markReplied }
    private var trimmed: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var noteLength: Int { trimmed.unicodeScalars.count }

    var body: some View {
        NavigationStack {
            Form { content }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(target.reply?.label ?? "Mark as replied")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .sensoryFeedback(.success, trigger: result) { _, now in now != nil }
        .presentationDetents(target.reply == nil ? [.large] : [.medium, .large])
        .onChange(of: env.session.shellIdentity) { if result == nil { dismiss() } }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(result != nil ? "Done" : readOnly || target.reply != nil ? "Close" : "Cancel") { dismiss() }
        }
        if result == nil, target.reply == nil, !readOnly {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: mark)
                    .disabled(channel == nil || noteLength > Self.noteMax || action.busy)
                    .accessibilityLabel("Mark as replied")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        Section {
            LabeledContent(target.contactIDs.count == 1 ? "Lead" : "Leads", value: target.name)
            LabeledContent("Campaign", value: target.campaignName)
        }
        if let result {
            Section {
                Label(result, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
            }
        } else if let reply = target.reply {
            saved(reply)
        } else if !readOnly {
            form
        }
    }

    // MARK: Saved

    @ViewBuilder
    private func saved(_ reply: ExternalReply) -> some View {
        Section {
            Text(recordedLine(reply)).foregroundStyle(WTheme.inkSecondary)
            if let text = reply.note, !text.isEmpty {
                Text(text).textSelection(.enabled)
            }
        }
        if !readOnly {
            let blocked = access.restricted && reply.stopScope == ExternalReplyStop.allActive.rawValue
            Section {
                Button("Undo reply", systemImage: "arrow.uturn.backward", role: .destructive) { undo(reply) }
                    .frame(minHeight: 32)
                    .disabled(blocked || (reply.id ?? "").isEmpty || action.busy)
            } footer: {
                Text(blocked ? "Ask a workspace manager to undo this reply across campaigns." : undoNote(reply))
            }
        }
    }

    private func recordedLine(_ reply: ExternalReply) -> String {
        let by = (reply.recordedBy ?? "").isEmpty ? "a teammate" : reply.recordedBy ?? ""
        guard let at = reply.recordedAt else { return "Recorded by \(by)." }
        return "Recorded by \(by) on \(at.formatted(date: .abbreviated, time: .shortened))."
    }

    private func undoNote(_ reply: ExternalReply) -> String {
        switch reply.stopScope {
        case ExternalReplyStop.none.rawValue:
            "Undo removes this response from reporting. Follow-ups stay as scheduled."
        case ExternalReplyStop.allActive.rawValue:
            "Undo removes this response from reporting and can resume follow-ups in every campaign paused by this reply. Other pauses stay in place."
        default:
            "Undo removes this response from reporting and can resume follow-ups in this campaign. Other pauses stay in place."
        }
    }

    // MARK: Form

    @ViewBuilder
    private var form: some View {
        Section("How did they respond?") {
            RecipientFlow(spacing: 8) {
                ForEach(ExternalReplyChannel.allCases) { item in chip(item) }
            }
            .padding(.vertical, 4)
        }
        Section("Follow-ups") {
            Picker("Follow-ups", selection: $stop) {
                ForEach(stops) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section {
            TextField("What did they say?", text: $note, axis: .vertical)
                .lineLimit(3...8)
                .accessibilityLabel("Note, optional")
        } header: {
            Text("Note (optional)")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if noteLength > Self.noteMax {
                    Text("Keep the note to \(Self.noteMax) characters. It has \(noteLength).").foregroundStyle(WTheme.negative)
                }
                Text(footnote)
            }
        }
    }

    /// A restricted member can't reach campaigns outside their scope, so that choice isn't theirs.
    private var stops: [ExternalReplyStop] {
        ExternalReplyStop.allCases.filter { $0 != .allActive || !access.restricted }
    }

    private var footnote: String {
        "Counts as an external reply in this campaign. Your email reply rate stays the same."
            + (target.contactIDs.count > 1 ? " Leads already marked manually will be skipped." : "")
    }

    private func chip(_ item: ExternalReplyChannel) -> some View {
        let on = channel == item
        return Button { channel = item } label: {
            Text(item.label)
                .font(.subheadline.weight(on ? .semibold : .medium))
                .foregroundStyle(on ? WTheme.accent : WTheme.ink)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background(on ? WTheme.accentSoft : WTheme.fill, in: Capsule())
                .overlay(Capsule().strokeBorder(on ? WTheme.accent.opacity(0.4) : WTheme.hairlineStrong, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Writes

    private func mark() {
        guard let channel else { return }
        let ids = target.contactIDs
        var body: WorkspaceDocument = [
            "source": .string(channel.rawValue), "note": .string(trimmed), "stop_scope": .string(stop.rawValue),
        ]
        if ids.count > 1 { body["contact_ids"] = .strings(ids) }
        let path = ids.count > 1
            ? "campaigns/\(target.campaignID)/leads/bulk/external-reply"
            : "campaigns/\(target.campaignID)/leads/\(ids[0])/external-reply"
        send {
            let changed = try await env.api.change(.post, path, body).record.int("changed")
            let skipped = ids.count - changed
            if changed == 0 { return "Already marked as replied" }
            return (changed == 1 ? "Reply recorded" : "\(changed.formatted()) replies recorded")
                + (skipped > 0 ? " · \(skipped.formatted()) already marked" : "")
        }
    }

    private func undo(_ reply: ExternalReply) {
        guard let id = reply.id, !id.isEmpty, let contact = target.contactIDs.first else { return }
        let path = "campaigns/\(target.campaignID)/leads/\(contact)/external-reply/\(id)"
        send {
            let changed = try await env.api.change(.delete, path).record.int("changed")
            return changed > 0 ? "Reply removed" : "This reply was already removed"
        }
    }

    private func send(_ write: @escaping @MainActor () async throws -> String) {
        let session = env.session
        action.run({
            guard target.current(session), CampaignAccess(session: session).markReplied else {
                throw WorkspaceIssue(WorkspaceAsk<Void>.outdated)
            }
            do {
                result = try await write()
            } catch let error as APIError where error.code == "reauth_required" {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                switch SheetSendOutcome.classify(error) {
                case let .refused(text), let .moved(text): throw WorkspaceIssue(text)
                case .lost, .unknown:
                    // Both calls settle on the same result when repeated, so trying again is safe.
                    await onChanged()
                    throw WorkspaceIssue("Warmbly didn't confirm this. You can try again: nothing is recorded or removed twice.")
                }
            }
            await onChanged()
        }, in: target.owner.orgID)
    }
}
