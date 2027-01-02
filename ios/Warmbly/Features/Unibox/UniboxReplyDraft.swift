import Foundation

/// A saved draft's key: conversation, answered or forwarded message, holding mailbox and mode, so a draft never moves to another message.
struct UniboxReplyDraftKey: Equatable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case reply, forward
    }

    var kind: Kind
    var threadID: String
    var sourceMessageID: String
    var holderMailboxID: String

    init(kind: Kind, threadID: String, sourceMessageID: String, holderMailboxID: String) {
        self.kind = kind
        self.threadID = threadID
        self.sourceMessageID = sourceMessageID
        self.holderMailboxID = holderMailboxID
    }

    /// Nil for a reply that names no stored message: it has nothing exact to be filed under.
    init?(context: UniboxComposeContext) {
        guard let thread = context.threadID, !thread.isEmpty,
              let source = context.sourceMessageID ?? context.forward?.messageID, !source.isEmpty else { return nil }
        kind = context.forward == nil ? .reply : .forward
        threadID = thread
        sourceMessageID = source
        holderMailboxID = context.holderMailboxID ?? context.defaultSenderID
    }

    /// Hashed by the vault into the file name, so no id becomes a path.
    var resource: String {
        ["unibox-reply-draft", kind.rawValue, threadID, sourceMessageID, holderMailboxID].joined(separator: "\n")
    }
}

/// Exactly what the member typed into a reply or forward; nothing from the server or the AI tools is kept.
struct UniboxReplyDraft: Equatable, Sendable {
    var to: [String]
    var toText: String
    var cc: [String]
    var ccText: String
    var bcc: [String]
    var bccText: String
    var showCcBcc: Bool
    var subject: String
    var body: String
    var html: String?
    var senderMailboxID: String
    var senderEmail: String?
    /// What the reply quotes; a draft saved before quoting reads as the default.
    var quote = UniboxQuoteChoice()
    /// Set once this text was handed to the server to send, so a copy found later never reads as plainly unsent.
    var sendMark: SendMark? = nil

    /// How far a send got (handed off or accepted, and when); nothing of the request itself is kept.
    struct SendMark: Equatable, Sendable {
        enum State: String, Sendable {
            /// Handed to the server; whether it went out was never confirmed.
            case handedOff = "handed_off"
            /// The server accepted it; what is kept is text typed while or after it sent.
            case accepted
        }

        var state: State
        var at: Date
    }

    fileprivate static let version = "unibox-reply-draft-1"

    var document: WorkspaceDocument {
        [
            "to": .strings(to), "to_text": .string(toText),
            "cc": .strings(cc), "cc_text": .string(ccText),
            "bcc": .strings(bcc), "bcc_text": .string(bccText),
            "show_cc_bcc": .bool(showCcBcc),
            "subject": .string(subject),
            "body": .string(body),
            "html": html.map(WorkspaceValue.string) ?? .null,
            "sender_mailbox_id": .string(senderMailboxID),
            "sender_email": senderEmail.map(WorkspaceValue.string) ?? .null,
            "quote_off": .bool(quote.off),
            "quote_history_ids": quote.parents.map(WorkspaceValue.strings) ?? .null,
            "send_state": sendMark.map { .string($0.state.rawValue) } ?? .null,
            "send_state_at": sendMark.map { .string($0.at.ISO8601Format()) } ?? .null,
        ]
    }

    init(to: [String], toText: String, cc: [String], ccText: String, bcc: [String], bccText: String, showCcBcc: Bool,
         subject: String, body: String, html: String?, senderMailboxID: String, senderEmail: String?,
         quote: UniboxQuoteChoice = UniboxQuoteChoice(), sendMark: SendMark? = nil) {
        self.to = to
        self.toText = toText
        self.cc = cc
        self.ccText = ccText
        self.bcc = bcc
        self.bccText = bccText
        self.showCcBcc = showCcBcc
        self.subject = subject
        self.body = body
        self.html = html
        self.senderMailboxID = senderMailboxID
        self.senderEmail = senderEmail
        self.quote = quote
        self.sendMark = sendMark
    }

    /// Nil when the stored record is not a whole draft of this version; nothing partial is offered.
    init?(_ document: WorkspaceDocument) {
        guard case let .string(subject)? = document["subject"], case let .string(body)? = document["body"],
              case let .string(sender)? = document["sender_mailbox_id"], !sender.isEmpty else { return nil }
        to = document.strings("to")
        toText = document.text("to_text")
        cc = document.strings("cc")
        ccText = document.text("cc_text")
        bcc = document.strings("bcc")
        bccText = document.text("bcc_text")
        showCcBcc = document.flag("show_cc_bcc")
        self.subject = subject
        self.body = body
        if case let .string(html)? = document["html"] { self.html = html } else { html = nil }
        senderMailboxID = sender
        if case let .string(email)? = document["sender_email"], !email.isEmpty { senderEmail = email } else { senderEmail = nil }
        quote.off = document.flag("quote_off")
        if case .array? = document["quote_history_ids"] { quote.parents = document.strings("quote_history_ids") }
        // A mark that can't be read still means the send may have gone, so it reads as handed off, never as unsent.
        if case let .string(raw)? = document["send_state"] {
            var at = Date.distantPast
            if case let .string(stamp)? = document["send_state_at"], let parsed = try? Date(stamp, strategy: .iso8601) { at = parsed }
            sendMark = SendMark(state: SendMark.State(rawValue: raw) ?? .handedOff, at: at)
        }
    }

    /// The same typed content: the shown address, the Cc row being open and the send mark are not something typed.
    func sameContent(as other: UniboxReplyDraft?) -> Bool {
        guard var other else { return false }
        var mine = self
        mine.senderEmail = nil
        other.senderEmail = nil
        mine.showCcBcc = false
        other.showCcBcc = false
        mine.sendMark = nil
        other.sendMark = nil
        return mine == other
    }
}

/// Reply and forward drafts in the protected device vault, filed per server, member, workspace and reply; out of backups, removed with the account.
@MainActor
enum UniboxReplyDrafts {
    static let folder = "ReplyDrafts"

    static func scope(_ key: UniboxReplyDraftKey, owner: WorkspaceOwner?) -> EditorDraftScope? {
        EditorDraftScope(owner: owner, resource: key.resource)
    }

    static func load(_ scope: EditorDraftScope) -> (draft: UniboxReplyDraft, savedAt: Date)? {
        guard let record = EditorDraftVault.read(folder, scope), record.base == UniboxReplyDraft.version,
              let draft = UniboxReplyDraft(record.draft) else { return nil }
        return (draft, record.savedAt)
    }

    /// False when nothing was written: the member or workspace changed, or the device refused the file.
    static func save(_ draft: UniboxReplyDraft, scope: EditorDraftScope, current: WorkspaceOwner?) -> Bool {
        EditorDraftVault.write(folder, scope, base: UniboxReplyDraft.version, draft: draft.document, current: current)
    }

    /// True once no file is left under `scope`, checked on disk: a file that is only locked or unreadable is not gone.
    static func clear(_ scope: EditorDraftScope) -> Bool {
        EditorDraftVault.remove(folder, scope)
    }

    /// Whether anything is filed under `scope`, readable or not.
    static func exists(_ scope: EditorDraftScope) -> Bool {
        if case .absent = EditorDraftVault.inspect(folder, scope) { return false }
        return true
    }

    /// What is filed under `scope` now, without removing anything.
    enum Stored {
        case absent
        case draft(UniboxReplyDraft, savedAt: Date)
        /// There is a file, but it could not be read (the device is locked, or it is damaged).
        case unreadable
    }

    static func stored(_ scope: EditorDraftScope) -> Stored {
        switch EditorDraftVault.inspect(folder, scope) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case let .present(record):
            guard record.base == UniboxReplyDraft.version, let draft = UniboxReplyDraft(record.draft) else { return .unreadable }
            return .draft(draft, savedAt: record.savedAt)
        }
    }

    /// What clearing a sent draft did.
    enum Settle: Equatable {
        /// Nothing is left under the scope.
        case removed
        /// The file holds other text (saved from another window during the send), so it was left as it is.
        case keptNewer
        /// The file is still there and could not be read or removed.
        case failed
    }

    /// Removes the draft under `scope` only while it still holds `expected`'s text; newer text is never thrown away.
    static func clear(_ scope: EditorDraftScope, ifStill expected: UniboxReplyDraft) -> Settle {
        switch stored(scope) {
        case .absent: return .removed
        case .unreadable: return .failed
        case let .draft(draft, _):
            guard draft.sameContent(as: expected) else { return .keptNewer }
            return clear(scope) ? .removed : .failed
        }
    }

    /// Sets the send mark on the file while it holds `expected`'s text (or nothing); text saved since is left alone.
    static func mark(_ scope: EditorDraftScope, _ mark: UniboxReplyDraft.SendMark?, on expected: UniboxReplyDraft,
                     current: WorkspaceOwner?) -> Bool {
        switch stored(scope) {
        case .unreadable: return false
        case let .draft(draft, _) where !draft.sameContent(as: expected): return false
        case .absent, .draft:
            var marked = expected
            marked.sendMark = mark
            return save(marked, scope: scope, current: current)
        }
    }

    /// Keys among `keys` with a device file, matched by hashed names off the main actor; nothing opened, only this member's folder.
    static func filed(_ keys: [UniboxReplyDraftKey], owner: WorkspaceOwner) async -> Set<UniboxReplyDraftKey> {
        var byName: [String: UniboxReplyDraftKey] = [:]
        for key in keys {
            guard let scope = scope(key, owner: owner) else { continue }
            byName[EditorDraftVault.fileName(scope)] = key
        }
        guard !byName.isEmpty else { return [] }
        let names = await EditorDraftVault.storedNames(folder, owner: owner)
        return Set(names.compactMap { byName[$0] })
    }
}
