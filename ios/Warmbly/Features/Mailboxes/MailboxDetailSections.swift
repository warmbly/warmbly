import Foundation
import SwiftUI
import UIKit

// Mailbox detail list sections; every write goes through the detail's WorkspaceAction (retried on fresh sign-in, dropped on switch).

// MARK: - Shared rows

struct MailboxNote: View {
    let text: String
    var tone: Tone = .slate
    var symbol: String = "info.circle"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tone == .slate ? WTheme.inkTertiary : tone.color)
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MailboxFactRow: View {
    let label: String
    let value: String
    var mono = false

    var body: some View {
        LabeledContent {
            Text(value)
                .font(mono ? WFont.meta(12.5) : .system(size: 14))
                .foregroundStyle(WTheme.inkSecondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        } label: {
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
        }
    }
}

/// A switch row with a title and one line of help.
struct MailboxToggleRow: View {
    let title: String
    let help: String
    let isOn: Bool
    let enabled: Bool
    let set: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { set($0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Text(help)
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(WTheme.accent)
        .disabled(!enabled)
        .padding(.vertical, 4)
    }
}

// MARK: - Sending state (overview)

/// Why the mailbox is or isn't sending, with the one action that helps.
struct MailboxSendStateSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool
    let onReconnect: () -> Void

    @Environment(AppEnvironment.self) private var env
    @State private var confirmOff = false

    private var account: EmailAccount { store.account }
    private var analytics: AccountAnalytics? { store.analytics }

    var body: some View {
        Section {
            switchRow
            if let error = analytics?.credentialError {
                credentialRow(error)
            }
            if let pause = analytics?.sendPause {
                pauseRows(pause)
            } else if let reason = analytics?.sendRecoveryReason, !reason.isEmpty {
                MailboxNote(text: recoveryCopy(reason), tone: .amber, symbol: "exclamationmark.shield")
            }
            if let ramp = analytics?.coldRamp, let ceiling = ramp.ceiling, let cap = ramp.mailboxCap, ceiling < cap {
                MailboxNote(
                    text: "Easing into cold sending: \(ceiling) of \(cap) a day. "
                        + (ramp.held == true ? "Recent negative feedback is holding the pacing policy. " : "")
                        + "In campaigns that ramp as replies come in, this mailbox starts low and gains volume as recipients reply. No full-speed date is guaranteed.",
                    tone: .sky, symbol: "gauge.with.dots.needle.33percent"
                )
            }
            holdRow
        } header: {
            EyebrowLabel("Sending")
        }
        .confirmationDialog("Switch \(account.email) off?", isPresented: $confirmOff, titleVisibility: .visible) {
            Button("Switch off", role: .destructive) { setStatus(false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Campaign sending, warmup and sync stop until you switch it back on. Nothing is deleted.")
        }
    }

    private var switchRow: some View {
        MailboxToggleRow(
            title: account.isSwitchedOff ? "Switched off" : "Switched on",
            help: account.status == "revoked"
                ? "The provider revoked access. Reconnect it to switch it back on."
                : "Off stops campaign sending, warmup and sync without deleting anything.",
            isOn: account.status == "active",
            enabled: canManage && account.status != "revoked"
        ) { on in
            if on { setStatus(true) } else { confirmOff = true }
        }
    }

    private func setStatus(_ on: Bool) {
        action.run({ try await store.setStatus(env.api, on: on) }, in: env.session.currentOrgID)
    }

    @ViewBuilder
    private func credentialRow(_ error: MailboxAccountError) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MailboxNote(
                text: account.isDelegated
                    ? "\(error.title ?? "Sign-in failed"). This mailbox signs in through its domain's grant, so it recovers when the grant is fixed by whoever manages it."
                    : "\(error.title ?? "Sign-in failed"). \(error.message ?? "Reconnect it with its current password or authorization.")",
                tone: .rose, symbol: "key.slash"
            )
            if canManage, !account.isDelegated, !store.isRemovalLocked {
                Button("Reconnect mailbox", action: onReconnect)
                    .buttonStyle(InkButtonStyle(size: .small))
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func pauseRows(_ pause: MailboxSendPause) -> some View {
        let copy = pause.copy
        VStack(alignment: .leading, spacing: 10) {
            Text(copy.title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Text(copy.body)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = pause.providerMessage, !message.isEmpty {
                Text(message)
                    .font(WFont.meta(11.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .textSelection(.enabled)
            }
            if let when = pause.resumesAt, when > .now {
                Text("Tries again \(WFormat.relative(when)).")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            if canManage {
                switch copy.action {
                case .resume where pause.resumable != false:
                    Button("I fixed it, resume sending") { resume() }
                        .buttonStyle(InkButtonStyle(size: .small))
                case .reconnect where !account.isDelegated && !store.isRemovalLocked:
                    Button("Reconnect mailbox", action: onReconnect)
                        .buttonStyle(InkButtonStyle(size: .small))
                case .fixDNS:
                    Button("Recheck DNS and record") {
                        action.run({ try await store.recordAuthCheck(env.api) }, in: env.session.currentOrgID)
                    }
                    .buttonStyle(InkButtonStyle(size: .small))
                default:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func resume() {
        action.run({
            let result = try await store.resumeSending(env.api)
            if result.holdReleased != true, result.cooldownCleared != true {
                action.notice = "Nothing was holding this mailbox, so sending continues as it was."
            }
        }, in: env.session.currentOrgID)
    }

    private func recoveryCopy(_ reason: String) -> String {
        switch reason {
        case "authentication": "Campaign sends are held: the server refused this mailbox's sign-in. Reconnect it to resume."
        case "domain_auth": "Campaign sends are held until the sending domain's SPF, DKIM and DMARC pass. Fix DNS, then record the check."
        case "permanent": "Campaign sends are held after the server refused this mailbox. Fix it with the provider, then resume."
        default: "A safety hold is stopping campaign sends from this mailbox until it is resolved."
        }
    }

    private var holdRow: some View {
        let state = analytics?.sendLifecycle?.state
        return VStack(alignment: .leading, spacing: 6) {
            MailboxToggleRow(
                title: "Hold from campaigns",
                help: "Keeps this mailbox out of campaign sending until you turn the hold off. Warmup is not affected, and Warmbly never releases a hold on its own.",
                isOn: state == "reserve",
                enabled: canManage && analytics != nil
            ) { hold in
                action.run({ try await store.setHold(env.api, hold) }, in: env.session.currentOrgID)
            }
            if state == "resting" {
                MailboxNote(
                    text: "Resting: it is out of campaign rotation until its warmup health recovers.",
                    tone: .amber, symbol: "bed.double"
                )
            }
        }
    }
}

// MARK: - Sync and coverage

struct MailboxSyncSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var editFolders = false
    @State private var retrying = 0

    /// Folder choices only exist on IMAP, and writing them takes Manage mailboxes.
    private var isIMAP: Bool { store.account.provider == "smtp_imap" }
    private var mayEditFolders: Bool { canManage && store.access.manage && isIMAP && store.syncLoad != .denied }

    var body: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                content(now: context.date)
            }
        } header: {
            EyebrowLabel("Sync")
        }
        // A retry belongs to this section: leaving it cancels the read and its answer is dropped.
        .task(id: retrying) {
            guard retrying > 0 else { return }
            await store.loadSync(env.api)
        }
        .sheet(isPresented: $editFolders) {
            MailboxSyncSkipSheet(store: store)
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        switch store.syncLoad {
        case .denied:
            MailboxNote(text: "Your role can't read this mailbox's sync status.", symbol: "lock")
        case .empty:
            MailboxNote(text: "The server answered without any sync status for this mailbox.", tone: .amber, symbol: "questionmark.circle")
            retryButton
        case .idle where store.sync == nil:
            MailboxNote(text: "Sync status hasn't been read yet.")
            retryButton
        case .loading where store.sync == nil:
            HStack(spacing: 10) {
                ProgressView()
                Text("Reading sync status…").font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
            }
            .frame(minHeight: 44)
        case let .failed(message) where store.sync == nil:
            MailboxNote(text: "Couldn't read sync status. \(message)", tone: .rose, symbol: "exclamationmark.triangle")
            retryButton
        default:
            if let sync = store.sync { status(sync, now: now) }
        }
    }

    @ViewBuilder
    private func status(_ sync: MailboxSyncStatus, now: Date) -> some View {
        if case let .failed(message) = store.syncLoad {
            MailboxNote(text: "Couldn't refresh, so this is what was read \(store.syncReadAt.map(WFormat.relative) ?? "earlier"). \(message)", tone: .amber, symbol: "exclamationmark.arrow.circlepath")
            retryButton
        }
        let summary = MailboxSyncSummary.make(sync, now: now)
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.headline).font(.system(size: 15, weight: .medium)).foregroundStyle(WTheme.ink)
                if let detail = summary.detail {
                    Text(detail).font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                }
            }
        } icon: {
            Image(systemName: summary.symbol).foregroundStyle(color(summary.tone))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        if let state = sync.state {
            if state.backfillStatus == "running", (state.throttledUntil ?? .distantPast) <= now,
               let cap = sync.policy?.backfillMessages, cap > 0 {
                let synced = state.backfillSynced ?? 0
                ProgressView(value: Double(min(synced, cap)), total: Double(cap)) {
                    Text("\(synced.formatted()) of up to \(cap.formatted()) messages").font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                }
                .tint(WTheme.accent)
            }
            if let last = state.lastSyncedAt {
                MailboxFactRow(label: "Last successful check", value: WFormat.relative(last))
            } else {
                MailboxFactRow(label: "Last successful check", value: "None reported yet")
            }
            importRows(state, policy: sync.policy)
            if let deferred = state.deferred, deferred > 0 {
                MailboxNote(text: "Last observed backlog: \(deferred.formatted()) message\(deferred == 1 ? "" : "s") waiting on the server. They're re-offered, never dropped, and the current total may have changed.", tone: .amber, symbol: "tray.and.arrow.down")
            }
            if let cap = state.foldersSkippedCap, cap > 0 {
                MailboxNote(text: "\(cap.formatted()) folder\(cap == 1 ? " isn't" : "s aren't") synced: this mailbox has more folders than Warmbly follows. Inbox, sent, drafts, archive, spam and trash are always included.", tone: .amber, symbol: "folder.badge.minus")
            }
            if let conflict = state.foldersSkippedConflict, conflict > 0 {
                MailboxNote(text: "Your mail server listed \(conflict.formatted()) folder name\(conflict == 1 ? "" : "s") more than once, so only the first of each is synced. Renaming one of them on the mail server clears this.", tone: .amber, symbol: "folder.badge.questionmark")
            }
        }
        if let policy = sync.policy { budgetRows(policy) }
        if isIMAP { folderRow(sync) }
        if let read = store.syncReadAt {
            Text("Status read \(WFormat.relative(read)).").font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
        }
    }

    @ViewBuilder
    private func importRows(_ state: MailboxSyncState, policy: MailboxSyncPolicy?) -> some View {
        if state.backfillStatus == "complete" {
            let synced = state.backfillSynced ?? 0
            MailboxFactRow(label: "Imported", value: "\(synced.formatted()) message\(synced == 1 ? "" : "s")")
            if let done = state.backfillCompletedAt {
                MailboxFactRow(label: "Import finished", value: done.formatted(date: .abbreviated, time: .shortened))
            }
        } else if let started = state.backfillStartedAt {
            MailboxFactRow(label: "Import started", value: started.formatted(date: .abbreviated, time: .shortened))
        }
        if let since = state.backfillSince {
            MailboxFactRow(label: "Imports mail since", value: since.formatted(date: .abbreviated, time: .omitted))
        }
    }

    @ViewBuilder
    private func budgetRows(_ policy: MailboxSyncPolicy) -> some View {
        if let days = policy.backfillDays, days > 0, let cap = policy.backfillMessages, cap > 0 {
            MailboxFactRow(label: "Import window", value: "Last \(days) days, up to \(cap.formatted())")
        }
        if let daily = policy.dailyMessages, daily > 0 {
            MailboxFactRow(label: "New mail per day", value: daily.formatted())
        }
        if let org = policy.orgDailyMessages, org > 0 {
            MailboxFactRow(label: "Workspace per day", value: org.formatted())
        }
        if let seconds = policy.fullCheckSeconds, seconds > 0 {
            MailboxFactRow(label: "Full check", value: "Every \(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))")
        }
        if policy.dailyMessages ?? 0 > 0 {
            Text("Replies to this mailbox's own sends have a separate budget of the same size. Budgets reset each UTC day.")
                .font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
        }
    }

    @ViewBuilder
    private func folderRow(_ sync: MailboxSyncStatus) -> some View {
        let skipped = sync.skipFolders ?? []
        let listed = sync.folders?.count ?? 0
        Button {
            editFolders = true
        } label: {
            HStack {
                Text("Folders not synced").font(.system(size: 15)).foregroundStyle(WTheme.ink)
                Spacer()
                Text(skipped.isEmpty ? "None" : "\(skipped.count)")
                    .font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
                if mayEditFolders {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium)).foregroundStyle(WTheme.inkTertiary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!mayEditFolders)
        .accessibilityHint(mayEditFolders ? "Choose folders the sync leaves alone" : "")
        if !skipped.isEmpty {
            Text(skipped.joined(separator: ", ")).font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary).lineLimit(3)
        }
        if listed > 0 {
            Text("The mail server last listed \(listed) folder\(listed == 1 ? "" : "s"). A skipped folder also covers its subfolders and drops out of that list once sync stops following it.")
                .font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
        }
    }

    private var retryButton: some View {
        Button {
            retrying += 1
        } label: {
            Label("Try again", systemImage: "arrow.clockwise").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(store.syncLoad == .loading)
    }

    private func color(_ tone: MailboxSyncSummary.Tone) -> Color {
        switch tone {
        case .neutral: WTheme.inkTertiary
        case .progress: WTheme.accent
        case .warning: WTheme.warning
        case .good: WTheme.positive
        }
    }
}

// MARK: - Server certificates (SMTP/IMAP)

struct MailboxCertificatesSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var confirmTrust = false

    private var certificates: MailboxCertificates? { store.certificates }

    /// Fingerprints offered for pinning: an observed key differing from the pinned one, or one no authority vouches for.
    private var offered: (smtp: String?, imap: String?) {
        func pick(_ server: MailboxServerCertificate?) -> String? {
            guard let server, let seen = server.observed, let fp = seen.fingerprint else { return nil }
            if server.pinMismatch { return fp }
            if !server.isPinned, seen.trusted == false { return fp }
            return nil
        }
        return (pick(certificates?.smtp), pick(certificates?.imap))
    }

    var body: some View {
        if store.account.provider == "smtp_imap", !store.account.isDelegated {
            Section {
                if let certificates {
                    serverRows("SMTP", certificates.smtp)
                    serverRows("IMAP", certificates.imap)
                } else {
                    MailboxNote(text: "Certificate details are not available right now.")
                }
                if canManage {
                    HStack(spacing: 10) {
                        Button("Test connection") {
                            action.run({ try await store.checkCertificates(env.api) }, in: env.session.currentOrgID, announce: false)
                        }
                        .buttonStyle(OutlineButtonStyle(size: .small))
                        if offered.smtp != nil || offered.imap != nil {
                            Button("Trust shown certificate") { confirmTrust = true }
                                .buttonStyle(InkButtonStyle(size: .small))
                        }
                    }
                    .listRowSeparator(.hidden)
                }
            } header: {
                EyebrowLabel("Server certificates")
            }
            .confirmationDialog("Trust this certificate?", isPresented: $confirmTrust, titleVisibility: .visible) {
                Button("Trust and pin") {
                    let pins = offered
                    action.run({
                        try await store.confirmCertificates(env.api, smtpPin: pins.smtp, imapPin: pins.imap)
                    }, in: env.session.currentOrgID)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(trustMessage)
            }
        }
    }

    private var trustMessage: String {
        var lines = ["Only trust it if these fingerprints match what your mail host publishes. Warmbly will then accept exactly this key and refuse any other."]
        if let smtp = offered.smtp { lines.append("SMTP: \(MailboxFingerprint.format(smtp))") }
        if let imap = offered.imap { lines.append("IMAP: \(MailboxFingerprint.format(imap))") }
        return lines.joined(separator: "\n\n")
    }

    @ViewBuilder
    private func serverRows(_ label: String, _ server: MailboxServerCertificate?) -> some View {
        if let server {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(label)
                        .font(WFont.meta(12, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                    Text("\(server.host ?? "")\(server.port.map { ":\($0)" } ?? "")")
                        .font(WFont.meta(12))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                    Spacer()
                    if server.pinMismatch {
                        StatusPill(text: "Key changed", tone: .rose)
                    } else if server.isPinned {
                        StatusPill(text: "Pinned", tone: .sky)
                    } else {
                        StatusPill(text: "Authority", tone: .emerald)
                    }
                }
                if let pin = server.tlsPin, server.isPinned {
                    Text("Pinned \(MailboxFingerprint.format(pin))")
                        .font(WFont.meta(10.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .textSelection(.enabled)
                }
                if let seen = server.observed {
                    if let fp = seen.fingerprint {
                        Text("Shown now \(MailboxFingerprint.format(fp))")
                            .font(WFont.meta(10.5))
                            .foregroundStyle(server.pinMismatch ? WTheme.negative : WTheme.inkTertiary)
                            .textSelection(.enabled)
                    }
                    if let subject = seen.subject, !subject.isEmpty {
                        Text(subject).font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary)
                    }
                    if seen.selfSigned == true {
                        Text("Self-signed").font(.system(size: 12.5)).foregroundStyle(WTheme.warning)
                    }
                }
            }
            .padding(.vertical, 3)
        }
    }
}

// MARK: - Sending identity and signature

struct MailboxIdentitySection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var confirmImport = false
    @State private var editSignature = false

    private var account: EmailAccount { store.account }

    var body: some View {
        Section {
            if let identity = store.identity, identity.supported == true {
                sendAsRow(identity)
                if let synced = identity.syncedAt {
                    MailboxFactRow(label: "Addresses read", value: WFormat.relative(synced))
                }
                if canManage {
                    HStack(spacing: 10) {
                        Button("Refresh from provider") {
                            action.run({ try await store.refreshIdentity(env.api, importSignature: false) }, in: env.session.currentOrgID)
                        }
                        .buttonStyle(OutlineButtonStyle(size: .small))
                        Button("Import signature") { confirmImport = true }
                            .buttonStyle(OutlineButtonStyle(size: .small))
                    }
                    .listRowSeparator(.hidden)
                }
            }
            MailboxToggleRow(
                title: "Add signature",
                help: "Campaign steps, replies and new emails get the signature under the body.",
                isOn: account.signatureSync == true,
                enabled: canManage
            ) { on in
                action.run({ try await store.patch(env.api, MailboxUpdateBody(signatureSync: on)) }, in: env.session.currentOrgID)
            }
            Button {
                editSignature = true
            } label: {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        if let format = signatureFormat {
                            Text(format)
                                .font(WFont.meta(10, weight: .medium))
                                .foregroundStyle(WTheme.inkTertiary)
                        }
                        Text(signaturePreview)
                            .font(.system(size: 14))
                            .foregroundStyle(signaturePreview == "No signature" ? WTheme.inkTertiary : WTheme.inkSecondary)
                            .lineLimit(5)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    if canManage {
                        Text("Edit").font(.system(size: 13.5, weight: .medium)).foregroundStyle(WTheme.ink)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canManage)
            if store.identity?.signatureSource == "provider", let at = store.identity?.signatureImportedAt {
                MailboxNote(text: "Imported from the provider \(WFormat.relative(at)).")
            }
        } header: {
            EyebrowLabel("Sending identity")
        }
        .confirmationDialog("Import the provider's signature?", isPresented: $confirmImport, titleVisibility: .visible) {
            Button("Import and replace") {
                action.run({ try await store.refreshIdentity(env.api, importSignature: true) }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the signature stored in Warmbly with the one set at the provider.")
        }
        .sheet(isPresented: $editSignature) {
            MailboxSignatureSheet(store: store)
        }
    }

    private var signatureHTML: String {
        (account.signatureHTML ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Text only: the formatted signature is read locally, so no image or link it holds is fetched.
    private var signaturePreview: String {
        if !signatureHTML.isEmpty {
            let text = EmailPlainText.outreach(html: signatureHTML)
            if !text.isEmpty { return text }
        }
        let plain = (account.signaturePlain ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty { return plain }
        return signatureHTML.isEmpty ? "No signature" : "Formatted signature with no text"
    }

    /// Which version is shown, and that images appear as their alt text.
    private var signatureFormat: String? {
        guard !signatureHTML.isEmpty else {
            return (account.signaturePlain ?? "").isEmpty ? nil : "Plain text"
        }
        let images = signatureHTML.lowercased().components(separatedBy: "<img").count - 1
        let kind = account.signatureCode == true ? "HTML" : "Formatted"
        return images > 0 ? "\(kind), \(images) image\(images == 1 ? "" : "s") shown as alt text" : kind
    }

    @ViewBuilder
    private func sendAsRow(_ identity: MailboxSendIdentity) -> some View {
        let current = identity.sendAsEmail ?? account.sendAsEmail ?? ""
        let own = identity.mailboxEmail ?? account.email
        let options = (identity.identities ?? []).filter { $0.email.lowercased() != own.lowercased() }
        HStack {
            Text("Send as")
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
            Spacer()
            if canManage, !options.isEmpty {
                Menu {
                    Button { choose("") } label: {
                        if current.isEmpty { Label(own, systemImage: "checkmark") } else { Text(own) }
                    }
                    ForEach(options, id: \.email) { alias in
                        Button { choose(alias.email) } label: {
                            if current.lowercased() == alias.email.lowercased() {
                                Label(alias.email, systemImage: "checkmark")
                            } else {
                                Text(alias.verified == false ? "\(alias.email) (unverified)" : alias.email)
                            }
                        }
                        .disabled(alias.verified == false)
                    }
                } label: {
                    Text(current.isEmpty ? own : current)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                }
            } else {
                Text(current.isEmpty ? own : current)
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .lineLimit(1)
            }
        }
    }

    private func choose(_ email: String) {
        action.run({ try await store.patch(env.api, MailboxUpdateBody(sendAsEmail: email)) }, in: env.session.currentOrgID)
    }
}

// MARK: - Tracking

struct MailboxTrackingSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var editDomain = false

    var body: some View {
        Section {
            let tracking = store.tracking
            let domain = tracking?.trackingDomain ?? store.account.trackingDomain ?? ""
            Button {
                editDomain = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Tracking domain")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WTheme.ink)
                        Text(domain.isEmpty ? "Warmbly's shared tracking host" : domain)
                            .font(WFont.meta(12.5))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    Spacer()
                    if !domain.isEmpty {
                        StatusPill(text: store.account.trackingDomainVerified == true ? "Verified" : "Pending", tone: tracking?.tone ?? .amber)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let message = tracking?.message, !message.isEmpty, !domain.isEmpty {
                MailboxNote(text: message, tone: tracking?.tone ?? .slate)
            }
            MailboxToggleRow(
                title: "Track one-to-one mail",
                help: "Adds open and click tracking to emails you write by hand from the unibox. Applies to mail sent from now on.",
                isOn: store.account.trackDirectMail == true,
                enabled: canManage
            ) { on in
                action.run({ try await store.setDirectTracking(env.api, on) }, in: env.session.currentOrgID)
            }
        } header: {
            EyebrowLabel("Tracking")
        }
        .sheet(isPresented: $editDomain) {
            MailboxTrackingDomainSheet(store: store, canManage: canManage)
        }
    }
}

// MARK: - Mail handling

struct MailboxHandlingSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Section {
            if store.account.provider == "smtp_imap" {
                MailboxToggleRow(
                    title: "Save to Sent",
                    help: "Files a copy of each send in the Sent folder. Turn it off when your server already files one.",
                    isOn: store.account.saveToSent ?? true,
                    enabled: canManage
                ) { on in
                    action.run({ try await store.patch(env.api, MailboxUpdateBody(saveToSent: on)) }, in: env.session.currentOrgID)
                }
            }
            MailboxToggleRow(
                title: "Mirror unibox filing",
                help: "Archive, Delete and Move to inbox in the unibox move the message in the mailbox too.",
                isOn: store.account.relayFolderMoves ?? true,
                enabled: canManage
            ) { on in
                action.run({ try await store.patch(env.api, MailboxUpdateBody(relayFolderMoves: on)) }, in: env.session.currentOrgID)
            }
        } header: {
            EyebrowLabel("Mail handling")
        }
    }
}

// MARK: - Warmup options

struct MailboxWarmupOptionsSection: View {
    let store: MailboxDetailStore
    let action: WorkspaceAction
    let canManage: Bool

    @Environment(AppEnvironment.self) private var env
    @State private var editFolder = false
    @State private var folderDraft = ""
    @State private var customTag = false
    @State private var tagDraft = ""
    @State private var confirmTagOff = false

    private var account: EmailAccount { store.account }

    private static let retentionChoices = [0, 3, 7, 14, 30, 60, 90]

    var body: some View {
        Section {
            picker("Warmup mail goes to", current: account.warmupPlacement ?? "folder", options: [
                MailboxChoice("folder", "A folder"), MailboxChoice("inbox", "Inbox"), MailboxChoice("archive", "Archive"),
            ]) { placement in
                patch(MailboxUpdateBody(warmupPlacement: placement))
            }
            if (account.warmupPlacement ?? "folder") == "folder" {
                Button {
                    folderDraft = account.warmupFolder ?? ""
                    editFolder = true
                } label: {
                    HStack {
                        Text("Folder").font(.system(size: 15)).foregroundStyle(WTheme.ink)
                        Spacer()
                        Text((account.warmupFolder ?? "").isEmpty ? "Warmbly (default)" : account.warmupFolder ?? "")
                            .font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canManage)
            }
            picker("Keep warmup mail", current: "\(account.warmupRetentionDays ?? 0)",
                   options: Self.retentionChoices.map { MailboxChoice("\($0)", $0 == 0 ? "Workspace default" : "\($0) days") }) { raw in
                patch(MailboxUpdateBody(warmupRetentionDays: Int(raw) ?? 0))
            }

            picker("Premium pool", current: account.premiumPoolPreference ?? "auto", options: [
                MailboxChoice("auto", "Automatic"), MailboxChoice("prefer", "Prefer this mailbox"), MailboxChoice("never", "Never"),
            ]) { preference in
                action.run({ try await store.setPremiumPoolPreference(env.api, preference) }, in: env.session.currentOrgID)
            }
            MailboxNote(text: "Decides whether this mailbox takes one of the workspace's Premium pool slots when one is free. It never buys a slot.")

            MailboxToggleRow(
                title: "Warmed by another service",
                help: "Tells the Advisor this mailbox is warmed elsewhere, so it stops suggesting warmup here.",
                isOn: account.externalWarmup == true,
                enabled: canManage
            ) { on in
                action.run({ try await store.patch(env.api, MailboxUpdateBody(externalWarmup: on)) }, in: env.session.currentOrgID)
            }

            if canManage { filterTagRows }
        } header: {
            EyebrowLabel("Warmup options")
        }
        .alert("Warmup folder", isPresented: $editFolder) {
            TextField("Warmbly", text: $folderDraft)
            Button("Save") {
                let folder = folderDraft.trimmingCharacters(in: .whitespaces)
                action.run({ try await store.patch(env.api, MailboxUpdateBody(warmupFolder: folder)) }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave empty to use the default folder.")
        }
        .alert("Custom filter tag", isPresented: $customTag) {
            TextField("Tag", text: $tagDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save") {
                let tag = tagDraft.trimmingCharacters(in: .whitespaces)
                guard !tag.isEmpty else { return }
                action.run({ try await store.setFilterTag(env.api, tag) }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Letters, digits and dashes work best in a mail filter.")
        }
        .confirmationDialog("Stop tagging warmup mail?", isPresented: $confirmTagOff, titleVisibility: .visible) {
            Button("Turn off", role: .destructive) {
                action.run({ try await store.clearFilterTag(env.api) }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Filters you built on the current tag stop matching new warmup mail.")
        }
    }

    @ViewBuilder
    private var filterTagRows: some View {
        let tag = store.filterTag?.tag ?? ""
        MailboxToggleRow(
            title: "Filter tag",
            help: "Off by default. When on, Warmbly appends a short code to the warmup mail this mailbox receives so you can filter it in your mail client.",
            isOn: !tag.isEmpty,
            enabled: store.filterTag != nil
        ) { on in
            if on {
                action.run({ try await store.setFilterTag(env.api, nil) }, in: env.session.currentOrgID)
            } else {
                confirmTagOff = true
            }
        }
        if !tag.isEmpty {
            HStack {
                Text(tag)
                    .font(WFont.meta(13, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .textSelection(.enabled)
                Spacer()
                Button("Copy") { UIPasteboard.general.string = tag }
                    .buttonStyle(.borderless)
                Button("Change") {
                    tagDraft = tag
                    customTag = true
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func patch(_ body: MailboxUpdateBody) {
        action.run({ try await store.patch(env.api, body) }, in: env.session.currentOrgID)
    }

    /// A menu row; choosing the current value does nothing.
    private func picker(_ title: String, current: String, options: [MailboxChoice], choose: @escaping (String) -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundStyle(WTheme.ink)
            Spacer()
            let label = options.first { $0.value == current }?.label ?? current
            if canManage {
                Menu {
                    ForEach(options) { option in
                        Button {
                            if option.value != current { choose(option.value) }
                        } label: {
                            if option.value == current { Label(option.label, systemImage: "checkmark") } else { Text(option.label) }
                        }
                    }
                } label: {
                    Text(label).font(.system(size: 14, weight: .medium))
                }
            } else {
                Text(label).font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
            }
        }
    }
}

struct MailboxChoice: Identifiable, Hashable {
    let value: String
    let label: String
    var id: String { value }

    init(_ value: String, _ label: String) {
        self.value = value
        self.label = label
    }
}

// MARK: - Warmup ban and appeal

struct MailboxBanSection: View {
    let store: MailboxDetailStore
    let canManage: Bool

    @State private var appealing = false

    var body: some View {
        if let ban = store.banStatus, ban.blocked == true {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Blocked from warmup", systemImage: "hand.raised.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.negative)
                    if let reason = ban.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.system(size: 13.5))
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    HStack(spacing: 12) {
                        if let at = ban.blockedAt {
                            Text("Since \(at.formatted(date: .abbreviated, time: .omitted))")
                        }
                        if let until = ban.blockedUntil {
                            Text("Until \(until.formatted(date: .abbreviated, time: .omitted))")
                        } else {
                            Text("Until reviewed")
                        }
                    }
                    .font(WFont.meta(11.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    if ban.pendingAppeal == true {
                        StatusPill(text: "Appeal under review", tone: .amber)
                    } else if ban.canAppeal == true, canManage {
                        Button("Appeal this block") { appealing = true }
                            .buttonStyle(OutlineButtonStyle(size: .small))
                    }
                }
                .padding(.vertical, 6)
            } header: {
                EyebrowLabel("Warmup standing")
            }
            .sheet(isPresented: $appealing) {
                MailboxAppealSheet(store: store)
            }
        }
    }
}

// MARK: - Sending behaviour and timezone

struct MailboxBehaviorSection: View {
    let store: MailboxDetailStore
    let canManage: Bool

    @State private var editing = false
    @State private var pickingZone = false

    var body: some View {
        Section {
            Button {
                pickingZone = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Timezone").font(.system(size: 15, weight: .medium)).foregroundStyle(WTheme.ink)
                        Text("Sending hours and warmup windows run on this clock.")
                            .font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                    }
                    Spacer()
                    Text((store.account.timezone ?? "").isEmpty ? "Not set" : store.account.timezone ?? "")
                        .font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canManage)

            if store.behaviorAvailable {
                let behavior = store.behavior
                Button {
                    editing = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Send like a person").font(.system(size: 15, weight: .medium)).foregroundStyle(WTheme.ink)
                            Text(summary(behavior)).font(.system(size: 13)).foregroundStyle(WTheme.inkSecondary)
                        }
                        Spacer()
                        StatusPill(text: behavior?.enabled == true ? "On" : "Off", tone: behavior?.enabled == true ? .emerald : .slate)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canManage || behavior == nil)
                if let plan = store.plan, behavior?.enabled == true {
                    planRows(plan)
                }
            }
        } header: {
            EyebrowLabel("Schedule")
        }
        .sheet(isPresented: $editing) { MailboxBehaviorSheet(store: store) }
        .sheet(isPresented: $pickingZone) { MailboxTimezoneSheet(store: store) }
    }

    private func summary(_ behavior: MailboxSendingBehavior?) -> String {
        guard let b = behavior else { return "Not loaded yet." }
        guard b.enabled else { return "Campaign sends follow the campaign schedule and the caps below." }
        return "\(b.dailyLimitMin)-\(b.dailyLimitMax) a day, \(MailboxClock.text(b.workStartMin))-\(MailboxClock.text(b.workEndMax)), \(MailboxClock.gap(b.gapMinSeconds))-\(MailboxClock.gap(b.gapMaxSeconds)) apart"
    }

    @ViewBuilder
    private func planRows(_ plan: MailboxDailyPlan) -> some View {
        if plan.isWorkingDay == false {
            MailboxNote(text: "Today is not a sending day for this mailbox.", symbol: "moon.zzz")
        } else {
            MailboxFactRow(
                label: "Today",
                value: "\(MailboxClock.text(plan.workStartMinute ?? 0))-\(MailboxClock.text(plan.workEndMinute ?? 0))"
            )
            if let start = plan.lunchStartMinute, let end = plan.lunchEndMinute {
                MailboxFactRow(label: "Break", value: "\(MailboxClock.text(start))-\(MailboxClock.text(end))")
            }
            MailboxFactRow(
                label: "Sent today",
                value: "\(plan.sentToday ?? 0) of \(plan.dailyLimit ?? 0), \(plan.remainingToday ?? 0) left"
            )
        }
    }
}
