import SwiftUI

/// `POST /meetings` answers `{"meeting": {...}}`.
private struct CRMMeetingCreated: Decodable {
    var meeting: CRMMeeting
}

/// `POST /meetings` body: a meeting logged by hand (source "manual").
private struct CRMMeetingCreateBody: Encodable {
    var title: String
    var inviteeName: String
    var inviteeEmail: String
    var scheduledFor: String
    var durationMinutes: Int
    var location: String
    var joinURL: String
    var contactID: String

    enum CodingKeys: String, CodingKey {
        case title, location
        case inviteeName = "invitee_name"
        case inviteeEmail = "invitee_email"
        case scheduledFor = "scheduled_for"
        case durationMinutes = "duration_minutes"
        case joinURL = "join_url"
        case contactID = "contact_id"
    }
}

/// One meeting; a hand-logged one can be deleted here, a Calendly or Cal.com booking is moved or canceled on its own page.
struct CRMMeetingDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    private let opened: CRMMeeting
    private let latest: () -> CRMMeeting?
    let onDeleted: () -> Void
    @State private var confirmDelete = false
    @State private var action = WorkspaceAction()
    @State private var calendar = CRMMeetingCalendarModel()

    /// `latest` reads the list's current copy, so an update or cancellation shows here as it arrives.
    init(meeting: CRMMeeting, onDeleted: @escaping () -> Void, latest: @escaping () -> CRMMeeting? = { nil }) {
        opened = meeting
        self.onDeleted = onDeleted
        self.latest = latest
    }

    private var meeting: CRMMeeting { latest().flatMap { $0.id == opened.id ? $0 : nil } ?? opened }

    private var canWrite: Bool { env.session.canAct(.manageContacts) }
    private var canceled: Bool { meeting.status == "canceled" }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        StatusPill(text: CRMMeeting.statusTitle(meeting.status ?? "booked"), tone: meeting.statusTone)
                        Text(meeting.isManual ? "Logged in Warmbly" : meeting.sourceLabel)
                            .font(.system(size: 13)).foregroundStyle(WTheme.inkTertiary)
                    }
                    Text(meeting.displayTitle)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(canceled ? WTheme.inkSecondary : WTheme.ink)
                        .strikethrough(canceled, color: WTheme.inkTertiary)
                    if let type = meeting.eventType, !type.isEmpty, type != meeting.eventName {
                        Text(type).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("When") {
                if let start = meeting.scheduledFor {
                    LabeledContent("Starts", value: start.formatted(date: .complete, time: .shortened))
                    if let end = meeting.endTime {
                        LabeledContent("Ends", value: end.formatted(date: .omitted, time: .shortened))
                    }
                    if let minutes = meeting.durationMinutes {
                        LabeledContent("Length", value: minutes >= 60 && minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes) min")
                    }
                } else {
                    Text("No time set").foregroundStyle(WTheme.inkTertiary)
                }
            }
            Section("With") {
                if let name = meeting.inviteeName, !name.isEmpty { LabeledContent("Name", value: name) }
                if let email = meeting.inviteeEmail, !email.isEmpty {
                    LabeledContent("Email") {
                        if let url = URL(string: "mailto:\(email)") { Link(email, destination: url) } else { Text(email) }
                    }
                }
                if let contactID = meeting.contactID, !contactID.isEmpty, env.session.can(.viewContacts) {
                    NavigationLink {
                        WorkspaceContact(id: contactID)
                    } label: {
                        Label(meeting.contactName?.isEmpty == false ? meeting.contactName! : "Linked contact", systemImage: "person.crop.circle")
                    }
                } else {
                    Text("Not linked to a contact. A contact with the invitee's address links itself.")
                        .font(.footnote).foregroundStyle(WTheme.inkTertiary)
                }
            }
            if meeting.location?.isEmpty == false || CRMMeeting.webURL(meeting.joinURL) != nil {
                Section("Where") {
                    if let location = meeting.location, !location.isEmpty {
                        Label(location, systemImage: "mappin.and.ellipse").textSelection(.enabled)
                    }
                    if let url = CRMMeeting.webURL(meeting.joinURL), !canceled {
                        Link(destination: url) { Label("Join the call", systemImage: "video.fill") }
                    }
                }
            }
            CRMMeetingCalendarSection(meeting: meeting, model: calendar,
                                      allowed: calendar.allows(CRMMeetingCalendarModel.scope(env.session, meetingID: meeting.id)))
            if canceled, let reason = meeting.canceledReason, !reason.isEmpty {
                Section("Why it was canceled") { Text(reason) }
            }
            if !meeting.isManual, !canceled,
               meeting.schedulerURL(meeting.rescheduleURL) != nil || meeting.schedulerURL(meeting.cancelURL) != nil {
                Section {
                    if let url = meeting.schedulerURL(meeting.rescheduleURL) {
                        Link(destination: url) { Label("Reschedule", systemImage: "calendar") }
                    }
                    if let url = meeting.schedulerURL(meeting.cancelURL) {
                        Link(destination: url) { Label("Cancel the booking", systemImage: "calendar.badge.minus") }
                            .foregroundStyle(WTheme.negative)
                    }
                } header: {
                    Text(meeting.sourceLabel)
                } footer: {
                    Text("Opens \(meeting.sourceLabel), which tells the invitee. Warmbly updates when the booking changes.")
                }
            }
            if canWrite, meeting.isManual {
                Section {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete meeting", systemImage: "trash") }
                } footer: {
                    Text("Removes it from Warmbly only. Nobody is told and no calendar changes.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(GroupedSurface.page)
        .readableMargins()
        .navigationTitle("Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this meeting?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete meeting", role: .destructive) {
                action.run({
                    let _: CRMDeletedResponse = try await env.api.delete("meetings/\(meeting.id)")
                    onDeleted()
                    dismiss()
                }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        }
        .crmMeetingCalendar(calendar, meeting: meeting, action: action)
        .workspaceAction(action)
    }
}

/// Logs a meeting by hand; the server links the contact picked here or the one matching the invitee's address.
struct CRMMeetingRecordSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let created: (CRMMeeting) -> Void

    @State private var title = ""
    @State private var inviteeName = ""
    @State private var inviteeEmail = ""
    @State private var contact: [String] = []
    @State private var start = CRMMeetingRecordSheet.nextSlot()
    @State private var duration = 30
    @State private var location = ""
    @State private var joinURL = ""
    @State private var confirmDiscard = false
    @State private var action = WorkspaceAction()
    @State private var done = false

    private static func nextSlot() -> Date {
        let calendar = Calendar.current
        let now = Date()
        let minute = calendar.component(.minute, from: now)
        let rounded = calendar.date(byAdding: .minute, value: 30 - minute % 30, to: now) ?? now
        return calendar.date(bySetting: .second, value: 0, of: rounded) ?? rounded
    }

    private var trimmedEmail: String { inviteeEmail.trimmingCharacters(in: .whitespaces) }
    private var emailValid: Bool { trimmedEmail.isEmpty || (trimmedEmail.contains("@") && trimmedEmail.contains(".") && !trimmedEmail.contains(" ")) }
    private var joinValid: Bool { joinURL.trimmingCharacters(in: .whitespaces).isEmpty || CRMMeeting.webURL(joinURL) != nil }
    private var hasInvitee: Bool { !inviteeName.trimmingCharacters(in: .whitespaces).isEmpty || !trimmedEmail.isEmpty }
    private var valid: Bool { hasInvitee && emailValid && joinValid }
    private var dirty: Bool {
        !(title + inviteeName + inviteeEmail + location + joinURL).isEmpty || !contact.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title, prompt: Text("Call"))
                } footer: {
                    Text("Shown on the agenda and the contact's timeline.")
                }
                Section {
                    TextField("Name", text: $inviteeName).textContentType(.name)
                    TextField("Email", text: $inviteeEmail)
                        .keyboardType(.emailAddress).textContentType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    WorkspaceSelection(title: "Contact", source: .contacts, selected: $contact)
                } header: {
                    Text("With")
                } footer: {
                    if !emailValid {
                        Text("Enter a full email address.").foregroundStyle(WTheme.negative)
                    } else if !hasInvitee {
                        Text("Add a name or an email.")
                    } else {
                        Text("Without a contact picked, a contact with this email is linked.")
                    }
                }
                Section("When") {
                    DatePicker("Starts", selection: $start)
                    Stepper(value: $duration, in: 15...480, step: 15) {
                        LabeledContent("Length", value: duration % 60 == 0 ? "\(duration / 60) h" : duration > 60 ? "\(duration / 60) h \(duration % 60) min" : "\(duration) min")
                    }
                }
                Section {
                    TextField("Location", text: $location)
                    TextField("Join link", text: $joinURL, prompt: Text("https://"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Where")
                } footer: {
                    if !joinValid { Text("Use a web address starting with https://.").foregroundStyle(WTheme.negative) }
                }
            }
            .navigationTitle("Record meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }
                        .confirmationDialog("Discard this meeting?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) { dismiss() }
                            Button("Keep editing", role: .cancel) {}
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!valid || action.busy || done)
                }
            }
            .interactiveDismissDisabled(dirty || action.busy)
            .workspaceAction(action)
        }
    }

    private func save() {
        let body = CRMMeetingCreateBody(
            title: title.trimmingCharacters(in: .whitespaces),
            inviteeName: inviteeName.trimmingCharacters(in: .whitespaces),
            inviteeEmail: trimmedEmail,
            scheduledFor: start.ISO8601Format(),
            durationMinutes: duration,
            location: location.trimmingCharacters(in: .whitespaces),
            joinURL: joinURL.trimmingCharacters(in: .whitespaces),
            contactID: contact.first ?? ""
        )
        action.run({
            guard !done else { return }
            let response: CRMMeetingCreated = try await env.api.post("meetings", body: body, idempotent: true)
            done = true
            created(response.meeting)
            dismiss()
        }, in: env.session.currentOrgID)
    }
}
