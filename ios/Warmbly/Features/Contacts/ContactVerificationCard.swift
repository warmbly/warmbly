import SwiftUI

/// Why a contact got its verdict (web `VerificationCard.tsx`), with a gated re-check; missing engagement is never listed, as it proves nothing.
struct ContactVerificationCard: View {
    @Environment(AppEnvironment.self) private var env
    let contact: Contact
    /// Called after a re-check was queued, so the header is read again.
    var onRequested: @MainActor () async -> Void = {}

    @State private var confirm = false
    @State private var sending = false
    @State private var send = ContactKeyedSendState()
    @State private var notice: String?
    @State private var warning: String?

    private var detail: ContactVerificationDetail? { contact.verificationDetail }
    private var state: ContactVerificationState { contact.verification }
    private var status: ContactVerification { ContactVerification(wire: detail?.status ?? contact.verificationStatus) }
    private var confidence: Int { max(0, min(100, detail?.confidence ?? contact.verificationConfidence ?? 0)) }
    private var requested: Bool { (detail?.requestedAt ?? contact.verificationRequestedAt) != nil }
    private var checkedAt: Date? { detail?.checkedAt ?? contact.verificationCheckedAt }
    private var canRequest: Bool { ContactAccess.canManage(env.session) && !(contact.email ?? "").isEmpty }

    private var sourceLine: String {
        let source = detail?.source ?? contact.verificationSource
        var words: String
        switch source {
        case "probe": words = "Checked by Warmbly"
        case "provider":
            let name = ContactTimelineWords.nonEmpty(detail?.providerLabel) ?? ContactTimelineWords.nonEmpty(detail?.provider ?? contact.verificationProvider)?.workspaceLabel
            words = name.map { "Verified with \($0)" } ?? "Verified with a verification service"
        case "imported": words = "Imported with the list"
        case "manual": words = "Marked by a teammate"
        default: words = "Not checked yet"
        }
        if let check = detail?.checkStatus, !check.isEmpty, check != detail?.status, source == "provider" || source == "probe" {
            words += ", which said \(ContactVerification(wire: check).label.lowercased())"
        }
        if let checkedAt { words += " · \(WFormat.relative(checkedAt))" }
        return words
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    Circle().stroke(WTheme.hairlineStrong, lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: CGFloat(confidence) / 100)
                        .stroke(status.tone.color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.spring(duration: 0.8), value: confidence)
                    Image(systemName: status.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(status.tone.color)
                }
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(status.label).font(.system(size: 15, weight: .semibold)).foregroundStyle(WTheme.ink)
                        if confidence > 0 {
                            Text("\(confidence)% confidence").font(.system(size: 12)).monospacedDigit().foregroundStyle(WTheme.inkTertiary)
                        }
                        if detail?.decisive == true {
                            Text("from real mail")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(WTheme.positive)
                                .padding(.horizontal, 6).frame(height: 18)
                                .background(WTheme.positive.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(sourceLine).font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary)
                    if let sub = state.subStatus.flatMap(ContactVerificationState.subLabel) {
                        Text(sub.capitalized(with: nil)).font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
            }

            if let reasons = detail?.reasons?.filter({ !$0.isEmpty }), !reasons.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(reasons.prefix(3), id: \.self) { reason in
                        Label(reason.prefix(1).uppercased() + reason.dropFirst(), systemImage: "smallcircle.filled.circle")
                            .labelStyle(ContactBulletLabel())
                    }
                }
            }

            if let evidence = detail?.evidence, !evidence.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(evidence.prefix(6).enumerated()), id: \.offset) { _, item in
                        let words = Self.evidence(item.kind)
                        HStack(spacing: 8) {
                            Image(systemName: words.symbol).font(.system(size: 11)).foregroundStyle(words.tone.color).frame(width: 16)
                            Text([words.label, ContactTimelineWords.nonEmpty(item.detail)].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                            Spacer(minLength: 6)
                            if let at = item.observedAt {
                                Text(WFormat.ago(at)).font(WFont.meta(11)).monospacedDigit().foregroundStyle(WTheme.inkTertiary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            if requested || sending {
                Label("Re-checking. The current verdict stands until the result lands, which updates here on its own.", systemImage: "hourglass")
                    .font(.system(size: 12.5)).foregroundStyle(WTheme.accent)
            }
            if let warning = send.failure?.message ?? warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(WTheme.warning)
            }
            if canRequest {
                ContactKeyedUncertainActions(send: send, busy: sending, what: "this contact's verification", resend: request) {
                    send.forget()
                    warning = nil
                }
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.borderless)
            }
            if let notice {
                Text(notice).font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary)
            }
            if canRequest {
                Button {
                    confirm = true
                } label: {
                    Label(requested || sending ? "Checking" : checkedAt == nil ? "Verify now" : "Re-verify",
                          systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                // A queued re-check is not asked for twice, nor a new one while an earlier one may have gone out.
                .disabled(requested || sending || send.uncertain)
            }
        }
        .padding(14)
        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        .confirmationDialog("Check this address again?", isPresented: $confirm, titleVisibility: .visible) {
            Button(checkedAt == nil ? "Verify now" : "Re-verify") { request() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your workspace's verifier checks it in the background and may use its credits. The current verdict stands until the result lands.")
        }
        .task { await send.capture(env.api) }
        .onChange(of: env.session.workspaceOwner) { notice = nil; warning = nil; send.clearSettled() }
    }

    private func request() {
        guard canRequest, !sending, !requested else { return }
        guard let owner = env.session.workspaceOwner, !env.session.isSwitchingOrganization else {
            send.block(WorkspaceAsk<Void>.outdated)
            return
        }
        let body: WorkspaceDocument = ["contacts": .strings([contact.id]), "action": .string("verify")]
        guard let post = send.prepare("contacts/verification", body, owner: owner, access: env.session.shellIdentity) else { return }
        let attempt = send.begin(post)
        sending = true
        warning = nil
        notice = nil
        let session = env.session
        let lost = "Warmbly didn't answer, so this check may already be queued. Send the same request again to ask Warmbly for the first answer."
        Task {
            defer { sending = false }
            let answer: WorkspaceValue
            do {
                answer = try await post.send(session)
            } catch {
                send.fail(ContactVerifySheet.translate(error), lostText: lost, attempt: attempt)
                if send.uncertain { await onRequested() }
                return
            }
            let result = answer.record
            // Only a verify answer with its count and queued flag is a known outcome.
            guard result.text("action") == "verify", result.keyedFlag("queued") != nil, let affected = result.keyedCount("affected") else {
                send.unreadable(attempt)
                await onRequested()
                return
            }
            guard send.succeeded(attempt) else { return }
            let label = result.text("verifier_label")
            let problem = result.text("verifier_error")
            if affected == 0 {
                notice = "Warmbly queued no check for this address."
            } else if !problem.isEmpty {
                warning = "Queued with the built-in check. \(problem)"
            } else {
                notice = label.isEmpty || result.text("verifier") == "builtin" ? "Re-checking this address." : "Re-verifying with \(label)."
            }
            await onRequested()
        }
    }

    static func evidence(_ kind: String?) -> (label: String, symbol: String, tone: Tone) {
        switch kind {
        case "delivered": ("Delivered, no bounce", "envelope.badge", .emerald)
        case "opened": ("Opened by a person", "envelope.open", .emerald)
        case "clicked": ("Clicked a link", "cursorarrow.rays", .emerald)
        case "replied": ("Replied", "arrowshape.turn.up.left", .emerald)
        case "auto_replied": ("Automatic reply (mailbox is live)", "arrowshape.turn.up.left", .emerald)
        case "bounced_recipient": ("Bounced: mailbox does not exist", "exclamationmark.triangle", .rose)
        default: ("Bounced for another reason", "exclamationmark.triangle", .slate)
        }
    }
}

private struct ContactBulletLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(WTheme.inkTertiary).frame(width: 4, height: 4).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
            configuration.title.font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary)
        }
    }
}
