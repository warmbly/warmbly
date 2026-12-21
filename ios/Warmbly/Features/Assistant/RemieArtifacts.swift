import SwiftUI

// MARK: - Send preview

/// The resolved send on an approval card: who it is from, who gets it, and what it says.
struct RemieSendPreview: View {
    let preview: AgentSendPreview
    @State private var height: CGFloat = 88

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            line("From", preview.from)
            line("To", (preview.to ?? []).joined(separator: ", "))
            line("Subject", preview.subject)
            if let html = preview.bodyHTML, !html.isEmpty {
                UniboxWebView(html: html, plain: preview.body, height: $height, isPreview: true)
                    .frame(height: max(44, height))
                Text("Links and remote images are disabled in this preview.")
                    .font(.caption).foregroundStyle(WTheme.inkSecondary)
                if let body = preview.body, !body.isEmpty {
                    DisclosureGroup("Plain text") { Text(body).textSelection(.enabled) }
                }
            } else if let body = preview.body, !body.isEmpty {
                Text(body)
                    .font(.system(size: 14))
                    .lineSpacing(2)
                    .foregroundStyle(WTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
        }
        .padding(12)
        .background(WTheme.canvas.opacity(0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func line(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
                    .frame(width: 54, alignment: .leading)
                Text(value)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.ink)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - One-time secret

/// A value a step returned for the member alone: shown once here, never to Remie, never stored.
struct RemieSecretBox: View {
    let secrets: [String: String]
    @Environment(\.scenePhase) private var scenePhase
    @State private var copied: String?
    @State private var revealed: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Shown once. Save it now. Remie can't see it.", systemImage: "key.fill")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Remie.amber)
            ForEach(secrets.keys.sorted(), id: \.self) { key in
                let value = secrets[key] ?? ""
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key.workspaceLabel)
                            .font(.system(size: 12))
                            .foregroundStyle(WTheme.inkTertiary)
                        Text(scenePhase == .active && revealed.contains(key) ? value : String(repeating: "•", count: 16))
                            .font(WFont.code(12.5))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(2)
                            .privacySensitive()
                    }
                    Spacer(minLength: 4)
                    Button(revealed.contains(key) ? "Hide" : "Show") {
                        if revealed.contains(key) { revealed.remove(key) } else { revealed.insert(key) }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 13, weight: .medium))
                    Button(copied == key ? "Copied" : "Copy") {
                        DevClipboard.copy(value, secret: true)
                        copied = key
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 13, weight: .semibold))
                }
                .frame(minHeight: 44)
            }
        }
        .padding(12)
        .background(Remie.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onChange(of: scenePhase) { if scenePhase != .active { revealed.removeAll() } }
    }
}

// MARK: - Draft artifact

/// A draft a tool created (campaign or automation), opened natively.
struct RemieDraftLink: View {
    @Environment(AppEnvironment.self) private var env
    let entityType: String
    let entityID: String

    private var title: String { entityType == "automation" ? "Open automation draft" : "Open campaign draft" }

    private var allowed: Bool {
        guard !env.session.restricted || entityType == "campaign" else { return false }
        return entityType == "automation"
            ? env.session.can(.manageSettings) || env.session.can(.useIntegrations)
            : env.session.can(.viewCampaigns)
    }

    var body: some View {
        if allowed {
            NavigationLink {
                RemieDraftDestination(entityType: entityType, entityID: entityID)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: entityType == "automation" ? "point.3.connected.trianglepath.dotted" : "paperplane")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Remie.sky500)
                        .frame(width: 32, height: 32)
                        .background(Remie.sky500.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                .padding(10)
                .frame(minHeight: 44)
                .background(WTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(TapScaleStyle())
        }
    }
}

private struct RemieDraftDestination: View {
    @Environment(AppEnvironment.self) private var env
    let entityType: String
    let entityID: String
    @State private var campaign: Campaign?
    @State private var flow: WorkspaceDocument?
    @State private var issue: String?

    var body: some View {
        Group {
            if let campaign, campaign.id.lowercased() == entityID.lowercased() {
                // The detail caches its store, so it is rebuilt for another campaign.
                CampaignDetailView(campaign: campaign).id(campaign.id)
            } else if let flow {
                AutomationEditor(flow: flow)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't open the draft", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .task(id: env.session.currentOrgID) { await load() }
    }

    private func load() async {
        let org = env.session.currentOrgID
        issue = nil
        campaign = nil
        flow = nil
        do {
            if entityType == "automation" {
                let page: WorkspaceValue = try await env.api.get("automations/\(entityID)")
                guard org == env.session.currentOrgID, !Task.isCancelled else { return }
                flow = page.record.object("automation")
            } else {
                let fresh: Campaign = try await env.api.get("campaigns/\(entityID)")
                guard org == env.session.currentOrgID, !Task.isCancelled else { return }
                campaign = fresh
            }
        } catch is CancellationError {
        } catch {
            guard org == env.session.currentOrgID else { return }
            issue = error.localizedDescription
        }
    }
}
