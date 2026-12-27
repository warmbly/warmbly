import EventKit
import EventKitUI
import SwiftUI

/// What a meeting puts in a calendar: one line each, a real start, and an end (30 minutes when the booking has none, as the dashboard does).
struct CRMCalendarDraft: Identifiable, Equatable {
    let id = UUID()
    let uid: String
    let title: String
    let start: Date
    let end: Date
    let assumedEnd: Bool
    let location: String
    let joinURL: URL?
    let inviteeName: String
    let inviteeEmail: String

    static let assumedMinutes = 30

    /// Nil for a canceled meeting or one with no time.
    init?(_ meeting: CRMMeeting) {
        guard meeting.status != "canceled", let start = meeting.scheduledFor else { return nil }
        let uid = String(meeting.id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
            .map(Character.init))
        guard !uid.isEmpty, uid.count <= 128 else { return nil }
        self.uid = uid + "@warmbly"
        self.start = start
        if let end = meeting.endTime, end > start {
            self.end = end
            assumedEnd = false
        } else {
            end = start.addingTimeInterval(TimeInterval(Self.assumedMinutes * 60))
            assumedEnd = true
        }
        let title = Self.line(meeting.eventName)
        self.title = title.isEmpty ? "Meeting" : title
        location = Self.line(meeting.location)
        joinURL = CRMMeeting.webURL(meeting.joinURL).flatMap(Self.safeLink)
        inviteeName = Self.line(meeting.inviteeName)
        inviteeEmail = Self.line(meeting.inviteeEmail)
    }

    /// One line of plain text: breaks and other control characters become spaces.
    static func line(_ value: String?) -> String {
        let scalars = (value ?? "").unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) }
        return String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A join link only when it is a plain web address with no credentials in it.
    private static func safeLink(_ url: URL) -> URL? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, let host = parts.host, !host.isEmpty,
              !url.absoluteString.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) })
        else { return nil }
        return url
    }

    /// Where the event happens: the place, or the join link when there is none.
    var place: String { location.isEmpty ? joinURL?.absoluteString ?? "" : location }

    // MARK: .ics

    /// One VEVENT, times in UTC, text escaped and lines folded at 75 octets (RFC 5545).
    func ics(stamp: Date = .now) -> Data {
        var lines = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Warmbly//Meetings//EN",
            "CALSCALE:GREGORIAN",
            "METHOD:PUBLISH",
            "BEGIN:VEVENT",
            "UID:" + uid,
            "DTSTAMP:" + Self.utc(stamp),
            "DTSTART:" + Self.utc(start),
            "DTEND:" + Self.utc(end),
            "SUMMARY:" + Self.escape(title),
        ]
        if !place.isEmpty { lines.append("LOCATION:" + Self.escape(place)) }
        if let joinURL {
            lines.append("URL:" + joinURL.absoluteString)
            lines.append("DESCRIPTION:" + Self.escape("Join: " + joinURL.absoluteString))
        }
        lines += ["END:VEVENT", "END:VCALENDAR"]
        return Data((lines.map(Self.fold).joined(separator: "\r\n") + "\r\n").utf8)
    }

    static func utc(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func escape(_ text: String) -> String {
        var out = ""
        for ch in line(text) {
            switch ch {
            case "\\": out += "\\\\"
            case ";": out += "\\;"
            case ",": out += "\\,"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Splits a content line into 75-octet pieces without cutting a character; continuations start with a space.
    static func fold(_ line: String) -> String {
        var pieces: [String] = []
        var current = ""
        var octets = 0
        for ch in line {
            let size = String(ch).utf8.count
            let limit = pieces.isEmpty ? 75 : 74
            if octets + size > limit {
                pieces.append(current)
                current = ""
                octets = 0
            }
            current.append(ch)
            octets += size
        }
        pieces.append(current)
        return pieces.joined(separator: "\r\n ")
    }

    // MARK: Google Calendar

    /// Google's event template, the dashboard's third-party option. Opening it sends these fields to Google.
    var googleURL: URL? {
        var details: [String] = []
        if !inviteeName.isEmpty { details.append("With " + inviteeName) }
        if !inviteeEmail.isEmpty { details.append(inviteeEmail) }
        if let joinURL { details.append(joinURL.absoluteString) }
        var query: [(String, String)] = [("action", "TEMPLATE"), ("text", title), ("dates", Self.utc(start) + "/" + Self.utc(end))]
        if !details.isEmpty { query.append(("details", details.joined(separator: "\n"))) }
        if !location.isEmpty { query.append(("location", location)) }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = query.compactMap { key, value in
            value.addingPercentEncoding(withAllowedCharacters: allowed).map { key + "=" + $0 }
        }
        guard encoded.count == query.count else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "calendar.google.com"
        parts.path = "/calendar/render"
        parts.percentEncodedQuery = encoded.joined(separator: "&")
        return parts.url
    }
}

/// Which of the three ways to keep a meeting is being confirmed, and what is open; lives with the detail screen.
@MainActor @Observable final class CRMMeetingCalendarModel {
    enum Kind { case calendar, file, google }

    struct Pending {
        let kind: Kind
        let meeting: CRMMeeting
        let draft: CRMCalendarDraft
    }

    var pending: Pending?
    var editing: CRMCalendarDraft?
    var exportRequest: ProtectedExportRequest?
    /// The scope the screen opened under; nothing runs once it differs.
    var opened: String?

    /// Member, server, workspace, read access and record; a change abandons whatever was started.
    static func scope(_ session: SessionStore, meetingID: String) -> String? {
        guard let owner = session.workspaceOwner, session.can(.viewContacts) else { return nil }
        return [owner.userID, owner.orgID, APIClient.originKey(), meetingID].joined(separator: "|")
    }

    func allows(_ scope: String?) -> Bool { opened != nil && opened == scope }

    func reset() {
        pending = nil
        editing = nil
        exportRequest = nil
    }
}

/// The buttons: the system calendar editor, a file in Files, or a Google Calendar draft. Each is confirmed first.
struct CRMMeetingCalendarSection: View {
    let meeting: CRMMeeting
    let model: CRMMeetingCalendarModel
    let allowed: Bool

    var body: some View {
        if let draft = CRMCalendarDraft(meeting) {
            Section {
                Button("Add to Calendar", systemImage: "calendar.badge.plus") { ask(.calendar, draft) }
                    .frame(minHeight: 44)
                Button("Save calendar file", systemImage: "square.and.arrow.down") { ask(.file, draft) }
                    .frame(minHeight: 44)
                    .disabled(model.exportRequest != nil)
                if draft.googleURL != nil {
                    Button("Google Calendar draft", systemImage: "arrow.up.forward.app") { ask(.google, draft) }
                        .frame(minHeight: 44)
                }
            } header: {
                Text("Your calendar")
            } footer: {
                Text(footer(draft))
            }
            .disabled(!allowed)
        }
    }

    private func footer(_ draft: CRMCalendarDraft) -> String {
        if !allowed { return "Your access changed, so this meeting can't be added to a calendar here." }
        var text = "Nothing changes in Warmbly"
        text += meeting.isManual ? "." : " or at \(meeting.sourceLabel)."
        if draft.assumedEnd { text += " The meeting has no end time, so the event lasts \(CRMCalendarDraft.assumedMinutes) minutes." }
        return text
    }

    private func ask(_ kind: CRMMeetingCalendarModel.Kind, _ draft: CRMCalendarDraft) {
        guard allowed else { return }
        model.pending = .init(kind: kind, meeting: meeting, draft: draft)
    }
}

extension View {
    /// The confirmations, the calendar editor and the Files picker for `CRMMeetingCalendarSection`, attached to the screen.
    func crmMeetingCalendar(_ model: CRMMeetingCalendarModel, meeting: CRMMeeting, action: WorkspaceAction) -> some View {
        modifier(CRMMeetingCalendarPresenter(model: model, meeting: meeting, action: action))
    }
}

private struct CRMMeetingCalendarPresenter: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    @Bindable var model: CRMMeetingCalendarModel
    let meeting: CRMMeeting
    let action: WorkspaceAction

    private var scope: String? { CRMMeetingCalendarModel.scope(env.session, meetingID: meeting.id) }
    private var ownScope: Bool { model.allows(scope) }

    func body(content: Content) -> some View {
        content
            .onAppear { if model.opened == nil { model.opened = scope } }
            .onChange(of: scope) { if !ownScope { model.reset() } }
            // A meeting canceled or left without a time closes whatever was open for it.
            .onChange(of: meeting) { if CRMCalendarDraft(meeting) == nil { model.reset() } }
            .confirmationDialog(model.pending.map(title) ?? "",
                                isPresented: Binding(get: { model.pending != nil }, set: { if !$0 { model.pending = nil } }),
                                titleVisibility: .visible, presenting: model.pending) { choice in
                Button(confirmLabel(choice.kind)) { perform(choice) }
                Button("Cancel", role: .cancel) {}
            } message: { choice in
                Text(message(choice))
            }
            .sheet(item: Binding(get: { model.editing }, set: { if $0 == nil, model.editing != nil { model.editing = nil; action.notice = "Not added to your calendar." } })) { draft in
                CRMCalendarEventEditor(draft: draft) { saved in
                    guard model.editing?.id == draft.id else { return }
                    model.editing = nil
                    guard ownScope else { return }
                    action.notice = saved ? "Added to your calendar. Warmbly won't update it if the meeting changes." : "Not added to your calendar."
                }
                .ignoresSafeArea()
            }
            .protectedExport($model.exportRequest, scope: ownScope ? model.opened : nil) { outcome in
                switch outcome {
                case .saved: action.notice = "Calendar file saved. It isn't in a calendar until you open it there."
                case .cancelled: action.notice = "Not saved. No file was made."
                case .abandoned: break
                case .failed: action.error = "The calendar file couldn't be made on this device."
                }
            }
    }

    private func title(_ choice: CRMMeetingCalendarModel.Pending) -> String {
        switch choice.kind {
        case .calendar: "Add to a calendar on this device?"
        case .file: "Save a calendar file?"
        case .google: "Open a Google Calendar draft?"
        }
    }

    private func confirmLabel(_ kind: CRMMeetingCalendarModel.Kind) -> String {
        switch kind {
        case .calendar: "Open the calendar editor"
        case .file: "Choose where to save"
        case .google: "Open Google Calendar"
        }
    }

    private func message(_ choice: CRMMeetingCalendarModel.Pending) -> String {
        let d = choice.draft
        var fields = "the title, \(d.start.formatted(date: .abbreviated, time: .shortened)) to \(d.end.formatted(date: .abbreviated, time: .shortened))"
        if !d.place.isEmpty { fields += ", the place" }
        if d.joinURL != nil { fields += ", the join link" }
        switch choice.kind {
        case .calendar:
            return "The system editor opens with \(fields). Nothing is added until you tap Add there. Warmbly doesn't read your calendars, and no invitations are sent."
        case .file:
            return "An .ics file with \(fields) is saved where you pick in Files. Anyone with the file can read them."
        case .google:
            var sent = fields
            if !d.inviteeName.isEmpty || !d.inviteeEmail.isEmpty { sent += ", and the invitee's name and email" }
            return "Your browser opens Google Calendar with \(sent). Google receives them. Nothing is saved until you save it there."
        }
    }

    private func perform(_ choice: CRMMeetingCalendarModel.Pending) {
        model.pending = nil
        // The meeting on screen must still be the one chosen and still open to this member.
        guard ownScope, let opened = model.opened else { return }
        guard choice.meeting == meeting, let draft = CRMCalendarDraft(meeting) else {
            action.error = "This meeting changed while you were choosing. Check it and try again."
            return
        }
        switch choice.kind {
        case .calendar:
            model.editing = draft
        case .file:
            model.exportRequest = ProtectedExportRequest(filename: "meeting.ics", data: draft.ics(), scope: opened)
        case .google:
            guard let url = draft.googleURL else {
                action.error = "This meeting can't be sent to Google Calendar."
                return
            }
            openURL(url) { accepted in
                guard ownScope else { return }
                if accepted {
                    action.notice = "Opened Google Calendar. The event is added only if you save it there."
                } else {
                    action.error = "Google Calendar couldn't be opened."
                }
            }
        }
    }
}

/// Apple's prefilled calendar editor; it runs out of process on iOS 17+, so no calendar access is requested or read.
private struct CRMCalendarEventEditor: UIViewControllerRepresentable {
    let draft: CRMCalendarDraft
    let done: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = EKEventStore()
        let event = EKEvent(eventStore: store)
        event.title = draft.title
        event.startDate = draft.start
        event.endDate = draft.end
        if !draft.place.isEmpty { event.location = draft.place }
        if let url = draft.joinURL {
            event.url = url
            event.notes = "Join: " + url.absoluteString
        }
        let editor = EKEventEditViewController()
        editor.eventStore = store
        editor.event = event
        editor.editViewDelegate = context.coordinator
        return editor
    }

    func updateUIViewController(_ editor: EKEventEditViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, @preconcurrency EKEventEditViewDelegate {
        let done: @MainActor (Bool) -> Void
        init(done: @escaping @MainActor (Bool) -> Void) { self.done = done }

        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            done(action == .saved)
        }
    }
}
