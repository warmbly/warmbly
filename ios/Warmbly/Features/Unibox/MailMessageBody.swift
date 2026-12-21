import SwiftUI

/// A message body like web `EmailBody`: remote images on request, quoted history folded, fit or actual size; plain stays native.
struct MailMessageBody: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    /// Identifies the message the consent belongs to, including any client workspace it came from.
    let messageKey: String
    let html: String?
    let plain: String?
    /// A copy this workspace sent: its tracking pixel and tracked links would record an open or click.
    var sentCopy = false
    @Binding var height: CGFloat

    @State private var consent: Consent?
    @State private var showQuoted = false
    @State private var sizeChoice: (consent: Consent, size: MailBodySize)?
    @State private var report = MailBodyReport()
    @State private var pendingLink: URL?

    /// Consent is for one body of one message, opened by one member in one workspace.
    private struct Consent: Equatable {
        var owner: WorkspaceOwner?
        var messageKey: String
        var html: String?
        var plain: String?
    }

    private var current: Consent {
        Consent(owner: env.session.workspaceOwner, messageKey: messageKey, html: html, plain: plain)
    }

    private var viewIdentity: String {
        let owner = current.owner
        return "\(owner?.userID ?? "")|\(owner?.orgID ?? "")|\(messageKey)"
    }

    private var remoteLoaded: Bool { consent == current }
    private var size: MailBodySize { sizeChoice?.consent == current ? sizeChoice?.size ?? .automatic : .automatic }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let native = UniboxWebView.nativeText(html: html, plain: plain) {
                plainBody(native)
            } else {
                richBody
            }
        }
        .onChange(of: current) {
            // A different message, body, member or workspace starts blocked, folded and automatic.
            consent = nil
            showQuoted = false
            sizeChoice = nil
            report = MailBodyReport()
            pendingLink = nil
        }
        .confirmationDialog(
            "Open this link?",
            isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }),
            titleVisibility: .visible,
            presenting: pendingLink
        ) { url in
            Button("Open \(url.host() ?? url.absoluteString)") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This is a sent copy. If the link is tracked, opening it can count as a click from your recipient.")
        }
    }

    // MARK: Rich

    @ViewBuilder
    private var richBody: some View {
        if MailDocument.hasRemoteContent(html), !remoteLoaded {
            remoteNotice
        }
        if report.wide {
            sizeBar
        }
        UniboxWebView(
            html: html,
            plain: plain,
            height: $height,
            options: MailBodyOptions(
                loadsRemote: remoteLoaded,
                collapsesQuotes: true,
                showsQuotes: showQuoted,
                size: size
            ),
            onReport: { report = $0 },
            onLink: { url in
                if sentCopy { pendingLink = url } else { openURL(url) }
            }
        )
        .frame(height: max(height, 24))
        // A fresh web view per message and member, so no layout, report or zoom carries across.
        .id(viewIdentity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Message body")
        if report.hasQuote {
            quoteToggle
        }
    }

    private var remoteNotice: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
            Text(sentCopy
                 ? "Remote images are hidden. Loading them in a sent copy can count as an open."
                 : "Remote images are hidden. Loading them can let the sender know the message was opened.")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Load images") { consent = current }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(WTheme.accent)
                .buttonStyle(.borderless)
                .accessibilityHint("Loads remote images in this message only. Other remote content stays blocked.")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WTheme.hairlineStrong, lineWidth: 1)
        )
    }

    private var sizeBar: some View {
        HStack(spacing: 8) {
            Text(report.actual ? "Scroll sideways to read more" : "Fitted to width")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
            Spacer(minLength: 4)
            Button {
                sizeChoice = (current, report.actual ? .fit : .actual)
            } label: {
                Label(report.actual ? "Fit to width" : "Actual size",
                      systemImage: report.actual ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(WTheme.accent)
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 34)
        .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var quoteToggle: some View {
        Button {
            withAnimation(.snappy) { showQuoted.toggle() }
        } label: {
            Label(showQuoted ? "Hide quoted text" : "Show quoted text", systemImage: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(WTheme.fill, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(showQuoted ? "Shown" : "Hidden")
    }

    // MARK: Plain

    @ViewBuilder
    private func plainBody(_ text: String) -> some View {
        let split = MailDocument.splitQuote(text)
        Text(MailDocument.linked(split.answer))
            .font(.system(size: 15))
            .foregroundStyle(WTheme.ink)
            .tint(WTheme.accent)
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .environment(\.openURL, linkAction)
        if let quote = split.quote {
            quoteToggle
            if showQuoted {
                Text(MailDocument.linked(quote))
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .tint(WTheme.accent)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(WTheme.hairlineStrong).frame(width: 2)
                    }
                    .environment(\.openURL, linkAction)
            }
        }
    }

    /// Native text links take the same route as the rendered body's.
    private var linkAction: OpenURLAction {
        OpenURLAction { url in
            guard MailDocument.isOpenable(url) else { return .discarded }
            if sentCopy {
                pendingLink = url
                return .handled
            }
            return .systemAction(url)
        }
    }
}
