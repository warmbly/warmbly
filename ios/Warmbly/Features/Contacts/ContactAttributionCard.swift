import SwiftUI

/// First-touch attribution from `GET /contacts/:id`, read-only; nothing shows when the server didn't send it.
enum ContactAttribution {
    /// The dashboard's wording for each `contacts.source`; an unfamiliar one is shown as sent.
    static func sourceLabel(_ source: String?) -> String {
        switch source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" {
        case "manual": String(localized: "Added manually")
        case "campaign": String(localized: "Added from a campaign")
        case "import": String(localized: "Imported from a file")
        case "sheet_sync": String(localized: "Synced from Google Sheets")
        case "crm_sync": String(localized: "CRM sync")
        case "api": String(localized: "Created via the API")
        case "ai_assistant": String(localized: "Created by Remie")
        case "form": String(localized: "Submitted a form")
        case "automation": String(localized: "Created by an automation")
        case "apollo": String(localized: "Imported from Apollo")
        case "clay": String(localized: "Sent from Clay")
        case "lead_finder": String(localized: "Found with the lead finder")
        case "", "unknown": String(localized: "Unknown")
        case let other: other
        }
    }

    /// "Imported from a file · leads.csv", or nil when the server sent no source at all.
    static func cameFrom(_ contact: Contact) -> String? {
        guard let source = contact.source else { return nil }
        let label = sourceLabel(source)
        let detail = contact.sourceDetail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return detail.isEmpty ? label : "\(label) · \(detail)"
    }

    /// The real first-seen instant; Go's zero time and anything unparseable or before 1971 are treated as absent.
    static func firstSeen(_ contact: Contact) -> Date? {
        guard let raw = contact.firstSeenAtRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
        guard let date, date.timeIntervalSince1970 > 365 * 86_400 else { return nil }
        return date
    }
}

/// The dashboard's "Source" block: came from, then the localized first-seen date and time.
struct ContactAttributionCard: View {
    let contact: Contact

    var body: some View {
        let cameFrom = ContactAttribution.cameFrom(contact)
        let firstSeen = ContactAttribution.firstSeen(contact)
        if cameFrom != nil || firstSeen != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text("Source")
                    .font(WFont.meta(10, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(1.2)
                    .foregroundStyle(WTheme.inkTertiary)
                VStack(spacing: 0) {
                    if let cameFrom {
                        row("Came from", cameFrom)
                    }
                    if cameFrom != nil, firstSeen != nil { Hairline() }
                    if let firstSeen {
                        row("First seen", firstSeen.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            }
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }
}
