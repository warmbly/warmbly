import SwiftUI

// The inbox agent's suggested reply for a thread (`GET /v1/unibox/agent-drafts`),
// waiting on a person. Nothing goes out until someone sends or discards it.

struct AgentThreadDraft: Decodable, Identifiable, Sendable, Equatable {
    var id: String
    var threadID: String
    var toAddr: String
    var subject: String
    var body: String
    var intentClass: String?
    var confidence: Double?
    var status: String
    /// The mailbox the approved reply goes out from.
    var emailAccountID: String? = nil
    var updatedAt: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, subject, body, confidence, status
        case threadID = "thread_id"
        case toAddr = "to_addr"
        case intentClass = "intent_class"
        case emailAccountID = "email_account_id"
        case updatedAt = "updated_at"
    }

    /// Whether `other` would send something different: another draft, recipient, subject, mailbox or text.
    func differs(from other: AgentThreadDraft) -> Bool {
        id != other.id || toAddr.lowercased() != other.toAddr.lowercased() || subject != other.subject
            || body != other.body || emailAccountID != other.emailAccountID
    }

    /// What changed from `older`, in words, for a member deciding whether to send.
    func changes(since older: AgentThreadDraft) -> String {
        var parts: [String] = []
        if id != older.id { parts.append("it now answers a newer message") }
        if toAddr.lowercased() != older.toAddr.lowercased() { parts.append("it now goes to \(toAddr)") }
        if subject != older.subject { parts.append("the subject is now \"\(subject.isEmpty ? "(no subject)" : subject)\"") }
        if emailAccountID != older.emailAccountID { parts.append("it sends from another mailbox") }
        if body != older.body { parts.append("the drafted text changed") }
        guard !parts.isEmpty else { return "Nothing changed." }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + String(text.dropFirst()) + "."
    }

    /// How the reply classifier read the message this answers.
    var intent: (label: String, tone: Tone)? {
        switch intentClass {
        case "positive": ("Interested", .emerald)
        case "negative": ("Not interested", .rose)
        case "neutral": ("Neutral", .slate)
        case "out_of_office": ("Out of office", .amber)
        case "auto_reply": ("Auto-reply", .slate)
        case "unsubscribe": ("Unsubscribe", .rose)
        default: nil
        }
    }
}

/// Always carries the reviewed text, since a blank body sends whatever the draft holds; `expected_subject` (exact, empty included) 409s on change.
struct AgentDraftApproveBody: Encodable {
    var body: String?
    var expectedSubject: String? = nil

    enum CodingKeys: String, CodingKey {
        case body
        case expectedSubject = "expected_subject"
    }
}

/// Every approval path sends the reviewed text, within the limit, only after confirming the server still holds the reviewed version.
enum AgentDraftApproval {
    /// What a draft writer may store (`maxThreadDraftBody`, counted in runes like Go); approve itself accepts any length.
    static let bodyLimit = 8000
    static let deliveryNote = "Warmbly may add a signature and quote the original message below your reply."

    static func length(_ text: String) -> Int { text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count }

    /// Why `text` cannot be approved as written; nil when it can.
    static func problem(_ text: String) -> String? {
        let length = length(text)
        if length == 0 { return "The reply is empty." }
        if length > bodyLimit {
            return "The reply is \(length.formatted()) characters. Drafted replies send up to \(bodyLimit.formatted()), so shorten it by \((length - bodyLimit).formatted()) to send."
        }
        return nil
    }

    /// The approve body: the reviewed text, never blank, so what goes out is what the member read.
    static func body(_ text: String) -> AgentDraftApproveBody {
        AgentDraftApproveBody(body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The single approval request (reviewed text and subject) that both the repeat-send check and the send encode.
    static func request(_ reviewed: AgentThreadDraft, text: String) -> AgentDraftApproveBody {
        AgentDraftApproveBody(body: body(text).body, expectedSubject: reviewed.subject)
    }

    /// The server's view of a draft just before it is approved.
    enum Check: Sendable {
        /// Pending and still the version the member reviewed.
        case same
        /// Pending under the same id, but its recipient, subject, mailbox or text moved on.
        case changed(AgentThreadDraft)
        /// The thread's pending draft is now another id (re-pointed at a newer message).
        case replaced(AgentThreadDraft)
        /// Sent, dismissed or out of reach.
        case gone
        /// The pending list is capped, so its absence proves nothing; the claim decides.
        case unverified
    }

    private struct Page: Decodable { var data: [AgentThreadDraft] }
    /// `ListPendingDrafts` returns at most this many.
    private static let listCap = 100

    /// Reads the pending drafts and compares the one being approved with `reviewed`.
    static func check(_ api: APIClient, reviewed: AgentThreadDraft) async throws -> Check {
        let page: Page = try await api.get("unibox/agent-drafts")
        let pending = page.data.filter { $0.status == "pending" }
        if let current = pending.first(where: { $0.id == reviewed.id }) {
            return current.differs(from: reviewed) ? .changed(current) : .same
        }
        if let replacement = pending.first(where: { $0.threadID == reviewed.threadID }) { return .replaced(replacement) }
        return page.data.count >= listCap ? .unverified : .gone
    }
}

/// The suggested reply at the foot of a thread: who it goes to, how the lead
/// read, a preview of the text, then Send, Edit and Discard. Editing happens in
/// the full reply composer, with its AI tools, not in the card.
struct AgentDraftCard: View {
    /// The version the text was reviewed against.
    let draft: AgentThreadDraft
    let text: String
    let busy: Bool
    /// A newer version the server holds while the member's edits are kept; sending asks first.
    var newer: AgentThreadDraft? = nil
    let onSend: () -> Void
    let onEdit: () -> Void
    let onRevert: () -> Void
    let onDiscard: () -> Void
    /// Replaces the edits with the newer version.
    var onUseNewer: (() -> Void)? = nil

    @State private var expanded = false

    private var edited: Bool { text != draft.body }
    private var problem: String? {
        AgentDraftApproval.length(text) > AgentDraftApproval.bodyLimit ? AgentDraftApproval.problem(text) : nil
    }
    /// Long drafts preview their opening and unfold on demand.
    private var isLong: Bool { text.count > 420 || text.filter(\.isNewline).count > 9 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                RemieSpark(size: 15, state: busy ? .thinking : .idle)
                Text(edited ? "Your edited reply" : "Drafted reply")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
                    .contentTransition(.opacity)
                if let intent = draft.intent {
                    StatusPill(text: intent.label.lowercased(), tone: intent.tone)
                }
                Spacer(minLength: 4)
                if edited {
                    Button("Revert", action: onRevert)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                        .disabled(busy)
                        .transition(.opacity)
                }
            }

            Text("To \((newer ?? draft).toAddr)")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let newer {
                VStack(alignment: .leading, spacing: 8) {
                    Label("A newer version of this draft arrived. \(newer.changes(since: draft)) Your edits are kept.",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.ink)
                    if let onUseNewer {
                        Button("Use the newer version", action: onUseNewer)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(WTheme.accent)
                            .disabled(busy)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WTheme.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let problem {
                Text(problem)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.negative)
            }

            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(text)
                        .font(.system(size: 15))
                        .foregroundStyle(WTheme.ink)
                        .lineSpacing(3)
                        .multilineTextAlignment(.leading)
                        .lineLimit(isLong && !expanded ? 8 : nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 5) {
                        Image(systemName: "pencil")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Tap to edit")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(WTheme.inkTertiary)
                }
                .padding(14)
                .background(WTheme.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(WTheme.hairline, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(TapScaleStyle())
            .disabled(busy)
            .accessibilityHint("Opens the reply editor")

            if isLong {
                Button(expanded ? "Show less" : "Show the whole reply") {
                    withAnimation(.snappy) { expanded.toggle() }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.accent)
            }

            HStack(spacing: 8) {
                Button(action: onSend) {
                    HStack(spacing: 6) {
                        if busy {
                            ProgressView().controlSize(.small).tint(WTheme.inkInverse)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text("Send reply")
                    }
                }
                .buttonStyle(InkButtonStyle(size: .small))
                .disabled(busy || AgentDraftApproval.problem(text) != nil)

                Button(action: onEdit) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text("Edit")
                    }
                }
                .buttonStyle(OutlineButtonStyle(size: .small))
                .disabled(busy)

                Spacer(minLength: 0)

                Button(action: onDiscard) {
                    Image(systemName: "trash")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                        .frame(width: 34, height: 34)
                        .background(WTheme.raised, in: Circle())
                        .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                }
                .buttonStyle(TapScaleStyle())
                .disabled(busy)
                .accessibilityLabel("Discard draft")
            }

            Text("Nothing is sent until you tap Send reply. \(AgentDraftApproval.deliveryNote)")
                .font(.system(size: 12))
                .foregroundStyle(WTheme.inkTertiary)
        }
        .padding(14)
        .background(
            LinearGradient(
                colors: [Remie.sky500.opacity(0.07), WTheme.raised],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Remie.sky500.opacity(0.22), lineWidth: 1)
        )
        .animation(.snappy, value: edited)
    }
}
