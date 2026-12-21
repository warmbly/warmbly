import SwiftUI

/// Each timezone's share of leads, with unplaced and still-resolving leads counted separately.
struct CampaignLeadTimezonesView: View {
    let campaignID: String
    @State private var load = CampaignInsightLoad<CampaignLeadTimezones>()

    var body: some View {
        CampaignInsightFrame(title: "Lead timezones", path: "campaigns/\(campaignID)/lead-timezones", load: load) { report in
            CampaignLeadTimezonesContent(report: report)
        }
    }
}

private struct CampaignLeadTimezonesContent: View {
    let report: CampaignLeadTimezones
    @State private var search = ""

    private var total: Int { report.total ?? 0 }
    private var zones: [CampaignLeadTimezones.Zone] { (report.zones ?? []).sorted { ($0.leads ?? 0) > ($1.leads ?? 0) } }
    private var known: Int { zones.reduce(0) { $0 + ($1.leads ?? 0) } }
    private var recipientMode: Bool { report.timezoneMode == "recipient" }
    private var campaignZone: String { report.timezone?.insightNonEmpty ?? "UTC" }

    var body: some View {
        Section {
            LabeledContent("Leads", value: CampaignInsightFormat.count(total))
            LabeledContent("Placed in a timezone", value: share(known))
            LabeledContent("No location found", value: share(report.unknown))
            if (report.resolving ?? 0) > 0 {
                LabeledContent("Still being read", value: share(report.resolving))
            }
            LabeledContent("Sending on", value: recipientMode ? "Each lead's local time" : "The campaign's timezone")
        } header: {
            Text("Overview")
        } footer: {
            Text(recipientMode
                 ? "Windows are read on each lead's own clock. A lead with no location is sent on \(campaignZone). Each mailbox still sends only inside its own hours."
                 : "Every lead gets mail inside the windows on \(campaignZone), wherever they are.")
        }
        .monospacedDigit()

        if total == 0 {
            Section {
                Text("Add leads to see their timezones. Warmbly reads a timezone, country, state, city or location from each lead's record, then the phone number and the email domain.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } else {
            Section {
                if zones.count > 8 {
                    TextField("Filter timezones or countries", text: $search)
                        .autocorrectionDisabled()
                }
                if zones.isEmpty {
                    Text("None of the leads is placed in a timezone yet.").foregroundStyle(WTheme.inkSecondary)
                }
                ForEach(filtered, id: \.self) { zone in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(zone.timezone.replacingOccurrences(of: "_", with: " "))
                                let detail = [country(zone.country), offset(zone.timezone)].compactMap { $0 }.joined(separator: " · ")
                                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(WTheme.inkSecondary) }
                            }
                            Spacer()
                            Text("\(CampaignInsightFormat.count(zone.leads)) · \(CampaignInsightFormat.percent(zone.leads, of: total))")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(WTheme.inkSecondary)
                        }
                        CampaignShareBar(label: "\(zone.timezone) share of leads",
                                         value: total > 0 ? Double(zone.leads ?? 0) / Double(total) : 0)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("\(zones.count) \(zones.count == 1 ? "timezone" : "timezones")")
            } footer: {
                Text("Shares are of all \(total.formatted()) leads, so leads with no location and those still being read make up the rest.")
            }
        }
    }

    private var filtered: [CampaignLeadTimezones.Zone] {
        let term = search.trimmedField
        guard !term.isEmpty else { return zones }
        return zones.filter { zone in
            zone.timezone.localizedCaseInsensitiveContains(term) || (country(zone.country) ?? "").localizedCaseInsensitiveContains(term)
        }
    }

    private func share(_ value: Int?) -> String {
        "\(CampaignInsightFormat.count(value)) · \(CampaignInsightFormat.percent(value, of: total))"
    }

    private func country(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return Locale.current.localizedString(forRegionCode: code) ?? code
    }

    /// The zone's offset from UTC right now.
    private func offset(_ identifier: String) -> String? {
        guard let zone = TimeZone(identifier: identifier) else { return nil }
        var style = Date.FormatStyle().timeZone(.localizedGMT(.short))
        style.timeZone = zone
        return Date.now.formatted(style)
    }
}
