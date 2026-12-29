import SwiftUI

/// The shared tracking and redirect choice for an import's domains, with a way into each domain on its own.
struct ImportDomainChoicesCard: View {
    @Bindable var model: ImportDomainChoiceModel
    /// Reads failed suggestions again; nil when the domains came from a file preview.
    var retry: (() -> Void)? = nil

    @Environment(AppEnvironment.self) private var env
    @State private var browsing = false

    private var usable: [ImportDomainInfo] { model.usable }
    private var many: Bool { usable.count > 1 }
    private var loading: Bool { usable.contains(where: \.trackingLoading) }
    private var withTracking: [ImportDomainInfo] { usable.filter { $0.tracking != nil } }
    private var newHosts: Int { withTracking.filter { $0.tracking?.status == "suggested" }.count }
    private var track: Bool { model.picks.track ?? true }
    private var redirect: Bool { model.picks.redirect ?? false }
    private var changed: Int { usable.filter { !(model.picks.each[$0.domain]?.isEmpty ?? true) }.count }

    var body: some View {
        if !usable.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text(many ? "For all \(usable.count) domains" : usable[0].domain)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if loading { ProgressView().controlSize(.small) }
                }
                if !withTracking.isEmpty { trackingChoice }
                redirectChoice
                notes
                if many {
                    Button {
                        browsing = true
                    } label: {
                        HStack {
                            Text(changed > 0 ? "Each domain (\(changed) changed)" : "Change a domain on its own")
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(WTheme.inkTertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .font(.system(size: 14, weight: .medium))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            .sheet(isPresented: $browsing) { ImportDomainChoiceList(model: model) }
            // One read of the workspace's domains, only once a redirect is wanted, for the website to suggest.
            .task(id: "\(redirect)|\(model.owner?.orgID ?? "")") {
                if redirect { await model.readWebsite(api: env.api) }
            }
        }
    }

    @ViewBuilder private var trackingChoice: some View {
        Toggle(isOn: Binding(get: { track }, set: { model.picks.track = $0 })) {
            Text("Own tracking domain").font(.system(size: 14))
        }
        .tint(WTheme.ink)
        .frame(minHeight: 44)
        if track && newHosts > 0 {
            HStack(spacing: 0) {
                TextField("link", text: Binding(get: { model.picks.label ?? ImportDomainPicks.defaultLabel },
                                                set: { model.picks.label = $0.trimmedField.lowercased() }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 14, design: .monospaced))
                    .frame(maxWidth: 96)
                    .accessibilityLabel("Tracking subdomain")
                Text("." + (many ? "each domain" : usable[0].domain))
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(WTheme.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minHeight: 44)
        }
        Text(trackingHint)
            .font(.system(size: 12.5))
            .foregroundStyle(WTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var trackingHint: String {
        let example = many ? "a host on each domain" : model.picks.effective(usable[0]).host
        var text = "Links and the open pixel use \(example) instead of a host shared with other senders."
        guard track, newHosts > 0 else { return text }
        let byVendor = withTracking.filter { $0.tracking?.status == "suggested" && $0.vendor?.writesCNAME == true }
        if let first = byVendor.first {
            text += " \(first.vendorName) adds the DNS record for \(byVendor.count == newHosts ? (many ? "every new one" : "it") : "\(byVendor.count) of \(newHosts)")."
            if byVendor.count < newHosts { text += " The rest need a CNAME you add after the import." }
        } else {
            text += " \(newHosts == 1 ? "It needs" : "Each new one needs") a CNAME you add after the import; links switch over once it resolves."
        }
        if withTracking.count < usable.count { text += " A domain new to the workspace gets no host here; set one in Sending domains after the import." }
        return text
    }

    @ViewBuilder private var redirectChoice: some View {
        Toggle(isOn: Binding(get: { redirect }, set: { model.setSharedRedirect($0) })) {
            Text(many ? "Redirect every root to a website" : "Redirect the root to a website").font(.system(size: 14))
        }
        .tint(WTheme.ink)
        .frame(minHeight: 44)
        if redirect {
            TextField(model.suggestedWebsite ?? "https://yourcompany.com", text: Binding(get: { model.picks.url ?? "" }, set: { model.picks.url = $0 }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(size: 14))
                .frame(minHeight: 44)
            if let seeded = model.seededURL, model.picks.url == seeded {
                Text("Suggested: \(SendingDomain.short(DomainBulk.normalizedURL(seeded))), where most of your sending domains already send visitors. Change it or clear it before importing.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.accentDeep)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        Text(redirectHint)
            .font(.system(size: 12.5))
            .foregroundStyle(WTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var redirectHint: String {
        var text = "Someone who types \(many ? "one of these domains" : usable[0].domain) into a browser lands on your website instead of an empty page."
        guard redirect else { return text + " A redirect a domain already has stays unless you change it here." }
        let forward = usable.filter { $0.vendor?.canForward == true }
        if let first = forward.first {
            text += " \(first.vendorName) forwards \(forward.count == usable.count ? (many ? "all of them" : "it") : "\(forward.count) of \(usable.count)") with no DNS to add."
            if forward.contains(where: { $0.vendor?.forwardingReviewed == true }) { text += " Its staff apply forwarding by hand, so it can take a while." }
        } else {
            text += " The DNS records to add are listed in Sending domains after the import."
        }
        return text
    }

    @ViewBuilder private var notes: some View {
        if let issue = model.issue, !issue.hasPrefix("Still reading") {
            Label(issue, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.negative)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.unread > 0 {
            HStack(alignment: .firstTextBaseline) {
                Text("\(ImportDomainPicks.count(model.unread, "domain"))'s tracking host couldn't be read, so \(model.unread == 1 ? "it imports" : "they import") without one.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if let retry {
                    Spacer(minLength: 6)
                    Button("Read again", action: retry).font(.system(size: 13, weight: .medium)).buttonStyle(.borderless)
                }
            }
        }
        if model.capped > 0 {
            Text("\(ImportDomainPicks.count(model.capped, "more domain")) \(model.capped == 1 ? "isn't" : "aren't") listed and \(model.capped == 1 ? "gets" : "get") no choice here. Set them up in Sending domains after the import.")
                .font(.system(size: 12.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Every domain with its own values, searchable when there are many.
struct ImportDomainChoiceList: View {
    @Bindable var model: ImportDomainChoiceModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var rows: [ImportDomainInfo] {
        let term = search.trimmedField
        return term.isEmpty ? model.usable : model.usable.filter { $0.domain.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        NavigationStack {
            List {
                if rows.isEmpty {
                    Text("No domain matches.").foregroundStyle(WTheme.inkSecondary)
                }
                ForEach(rows) { info in
                    NavigationLink {
                        ImportDomainChoiceDetail(model: model, domain: info.domain)
                    } label: {
                        row(info)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Each domain")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Find a domain")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ info: ImportDomainInfo) -> some View {
        let e = model.picks.effective(info)
        let own = !(model.picks.each[info.domain]?.isEmpty ?? true)
        let parts = [e.track ? e.host : (info.tracking == nil ? "No tracking host offered" : "Shared tracking host"),
                     e.redirect ? "Redirects to " + SendingDomain.short(DomainBulk.normalizedURL(e.url)) : "No redirect change"]
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(info.domain).font(.system(size: 15, weight: .medium)).lineLimit(1)
                if own { StatusPill(text: "own choice", tone: .sky) }
            }
            Text(parts.joined(separator: " · ")).font(.footnote).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One domain's own tracking host and redirect.
private struct ImportDomainChoiceDetail: View {
    @Bindable var model: ImportDomainChoiceModel
    let domain: String

    private var info: ImportDomainInfo? { model.usable.first { $0.domain == domain } }

    var body: some View {
        if let info {
            let e = model.picks.effective(info)
            let own = model.picks.each[domain] ?? ImportDomainPick()
            List {
                Section {
                    if let tracking = info.tracking {
                        Toggle("Own tracking domain", isOn: Binding(get: { e.track }, set: { v in model.picks.set(domain) { $0.track = v } }))
                        if e.track {
                            TextField("link.\(domain)", text: Binding(get: { e.host }, set: { v in model.picks.set(domain) { $0.host = v } }))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(size: 15, design: .monospaced))
                            if own.host != nil, let problem = SendingDomain.trackingHostProblem(e.host, domain: domain) {
                                Text(problem).font(.footnote).foregroundStyle(WTheme.negative)
                            }
                            Text(trackingStatus(info, tracking: tracking, host: e.host)).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                    } else if info.trackingLoading {
                        HStack { ProgressView(); Text("Reading its tracking host…").foregroundStyle(WTheme.inkSecondary) }
                    } else {
                        Text("No tracking host is offered for this domain here. Set one in Sending domains after the import.")
                            .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                } header: {
                    Text("Tracking")
                }

                Section {
                    Toggle("Redirect the root", isOn: Binding(get: { e.redirect }, set: { v in model.picks.set(domain) { $0.redirect = v } }))
                    if e.redirect {
                        TextField("https://yourcompany.com", text: Binding(get: { e.url }, set: { v in model.picks.set(domain) { $0.url = v } }))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        if let problem = SendingDomain.redirectTargetProblem(e.url, domain: domain) {
                            Text(problem).font(.footnote).foregroundStyle(WTheme.negative)
                        }
                        Text(redirectStatus(info, url: e.url)).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                } header: {
                    Text("Redirect")
                } footer: {
                    if let redirect = info.redirect, !redirect.targetURL.isEmpty {
                        Text("It redirects to \(SendingDomain.short(redirect.targetURL)) now\(redirect.verified ? "" : ", waiting for DNS"). Turning this off here leaves that as it is.")
                    }
                }

                if !own.isEmpty {
                    Section {
                        Button("Use the choice for every domain", systemImage: "arrow.uturn.backward") { model.picks.each[domain] = nil }
                            .frame(minHeight: 44)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(domain)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Not in this import", systemImage: "globe", description: Text("This domain is no longer among the picked mailboxes."))
        }
    }

    private func trackingStatus(_ info: ImportDomainInfo, tracking: ImportDomainInfo.Tracking, host: String) -> String {
        if !info.needsRecord(host) { return tracking.status == "active" ? "Already in use and working." : "Its DNS already points here." }
        if info.vendor?.writesCNAME == true { return "\(info.vendorName) writes the CNAME through its API during the import." }
        return tracking.cnameTarget.isEmpty ? "Needs a CNAME you add after the import." : "After the import, add a CNAME for \(host) pointing at \(tracking.cnameTarget)."
    }

    private func redirectStatus(_ info: ImportDomainInfo, url: String) -> String {
        if let redirect = info.redirect, redirect.verified, DomainBulk.sameURL(redirect.targetURL, url) { return "Already live." }
        if info.vendor?.canForward == true {
            return "\(info.vendorName) forwards the domain itself, so there is no DNS to add" + (info.vendor?.forwardingReviewed == true ? "; its staff apply it by hand, later." : ".")
        }
        return "The DNS records to add are listed in Sending domains after the import."
    }
}
