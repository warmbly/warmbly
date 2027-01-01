import Foundation

/// A contact's handle on one channel and the consent basis for outreach there (`models.ContactSocialIdentity`).
struct ContactSocialIdentity: Codable, Hashable, Sendable {
    var handle: String
    var consentBasis: String?
    /// When the basis was set; read only.
    var consentRecordedAt: Date?

    enum CodingKeys: String, CodingKey {
        case handle
        case consentBasis = "consent_basis"
        case consentRecordedAt = "consent_recorded_at"
    }

    init(handle: String, consentBasis: String? = nil, consentRecordedAt: Date? = nil) {
        self.handle = handle
        self.consentBasis = consentBasis
        self.consentRecordedAt = consentRecordedAt
    }

    // A malformed entry costs that entry's details, never the whole contact.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = ((try? c.decodeIfPresent(String.self, forKey: .handle)) ?? nil) ?? ""
        let basis = (try? c.decodeIfPresent(String.self, forKey: .consentBasis)) ?? nil
        consentBasis = basis?.isEmpty == false ? basis : nil
        consentRecordedAt = (try? c.decodeIfPresent(Date.self, forKey: .consentRecordedAt)) ?? nil
    }

    /// Same handle and basis, which is all a write can change.
    static func sameWrite(_ a: ContactSocialIdentity?, _ b: ContactSocialIdentity?) -> Bool {
        let ah = a?.handle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bh = b?.handle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if ah.isEmpty && bh.isEmpty { return true }
        return ah == bh && a?.consentBasis == b?.consentBasis
    }
}

/// One channel's write in a contact PATCH or create; `consent_basis` is always sent so null means none.
struct ContactSocialWrite: Encodable, Hashable, Sendable {
    var handle: String
    var consentBasis: String?

    enum CodingKeys: String, CodingKey {
        case handle
        case consentBasis = "consent_basis"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(handle, forKey: .handle)
        if let consentBasis { try c.encode(consentBasis, forKey: .consentBasis) } else { try c.encodeNil(forKey: .consentBasis) }
    }
}

/// A consent basis outreach may rest on (`models.Consent*`); an unknown one is shown as read.
struct ContactConsentBasis: Hashable, Sendable {
    let id: String

    var label: String {
        switch id {
        case "opt_in": String(localized: "Opted in")
        case "existing_conversation": String(localized: "Existing conversation")
        case "imported_with_consent": String(localized: "Imported with consent")
        case "friend": String(localized: "Friend")
        default: id.replacingOccurrences(of: "_", with: " ").capitalized(with: nil)
        }
    }

    var hint: String? {
        switch id {
        case "opt_in": String(localized: "They asked to hear from you on this channel.")
        case "existing_conversation": String(localized: "You already talk with them here.")
        case "imported_with_consent": String(localized: "Your import records that they agreed.")
        case "friend": String(localized: "They are a friend of the sending profile.")
        default: nil
        }
    }
}

/// What a channel accepts for a contact's handle and consent; mirrors `models.SocialChannelSpecs`, so no catalog read is needed.
struct ContactSocialChannel: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let placeholder: String
    let hint: String
    let consentRequired: Bool
    let bases: [String]
    let symbol: String
    /// This build can validate and write it; an unknown channel is shown and kept, never written.
    let editable: Bool

    private static let consentBases = ["opt_in", "existing_conversation", "imported_with_consent"]

    static let known: [ContactSocialChannel] = [
        ContactSocialChannel(id: "linkedin", label: "LinkedIn", placeholder: "linkedin.com/in/jane-doe",
                             hint: String(localized: "A LinkedIn profile address or its public id."),
                             consentRequired: false, bases: [], symbol: "person.crop.square", editable: true),
        ContactSocialChannel(id: "instagram", label: "Instagram", placeholder: "@janedoe",
                             hint: String(localized: "An Instagram username, profile address or numeric id."),
                             consentRequired: false, bases: [], symbol: "camera", editable: true),
        ContactSocialChannel(id: "whatsapp", label: "WhatsApp", placeholder: "+447700900123",
                             hint: String(localized: "A phone number in international format, starting with + and the country code."),
                             consentRequired: true, bases: consentBases, symbol: "phone.bubble", editable: true),
        ContactSocialChannel(id: "telegram", label: "Telegram", placeholder: "@janedoe",
                             hint: String(localized: "A Telegram @username, t.me link or numeric id. Phone numbers are not accepted."),
                             consentRequired: true, bases: consentBases, symbol: "paperplane", editable: true),
        ContactSocialChannel(id: "facebook", label: "Facebook", placeholder: "facebook.com/profile.php?id=100012345678901",
                             hint: String(localized: "A Facebook numeric id, or a profile address with it (profile.php?id= or /people/…/id). Vanity names are not accepted."),
                             consentRequired: true, bases: consentBases + ["friend"], symbol: "person.2", editable: true),
    ]

    static func named(_ id: String) -> ContactSocialChannel {
        known.first { $0.id == id }
            ?? ContactSocialChannel(id: id, label: id.replacingOccurrences(of: "_", with: " ").capitalized(with: nil),
                                    placeholder: "", hint: "", consentRequired: false, bases: [], symbol: "at", editable: false)
    }

    /// Known channels first in display order, then any unknown ones the contact carries.
    static func ordered(_ ids: some Sequence<String>) -> [ContactSocialChannel] {
        let set = Set(ids)
        let unknown = set.subtracting(known.map(\.id)).sorted()
        return known.filter { set.contains($0.id) } + unknown.map(named)
    }

    /// The bases a picker offers: the channel's own, plus a stored one this build does not know so it is not lost.
    func pickerBases(keeping stored: String?) -> [String] {
        guard let stored, !stored.isEmpty, !bases.contains(stored) else { return bases }
        return bases + [stored]
    }

    /// What having no basis means for campaign steps on this channel.
    var noConsentEffect: String? {
        consentRequired ? String(localized: "No consent recorded, so campaign steps on \(label) pass this contact over.") : nil
    }
}

/// Handle checks that mirror the server's `NormalizeSocialHandle`, so a form can explain a refusal first.
enum ContactSocialHandle {
    enum Kind { case id, username, phone }

    struct Parsed {
        let kind: Kind
        let value: String
    }

    static func parse(_ channel: String, _ raw: String) -> Parsed? {
        let h = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        switch channel {
        case "linkedin":
            let pattern = #"[\p{L}\p{N}_%.-]{2,100}"#
            if looksLikeURL(h) {
                guard let u = url(h, hosts: ["linkedin.com"]) else { return nil }
                let parts = pathParts(u)
                return parts.count >= 2 && parts[0] == "in" && whole(parts[1], pattern) ? Parsed(kind: .username, value: parts[1]) : nil
            }
            return whole(h, pattern) ? Parsed(kind: .username, value: h) : nil
        case "instagram":
            let pattern = #"[A-Za-z0-9._]{1,30}"#
            if looksLikeURL(h) {
                guard let u = url(h, hosts: ["instagram.com"]) else { return nil }
                let parts = pathParts(u)
                return parts.count == 1 && whole(parts[0], pattern) ? Parsed(kind: .username, value: parts[0].lowercased()) : nil
            }
            let bare = h.hasPrefix("@") ? String(h.dropFirst()) : h
            if !h.hasPrefix("@"), whole(bare, #"\d{5,20}"#) { return Parsed(kind: .id, value: bare) }
            return whole(bare, pattern) ? Parsed(kind: .username, value: bare.lowercased()) : nil
        case "whatsapp":
            guard h.hasPrefix("+") else { return nil }
            let digits = String(h.dropFirst().filter { !" \t().-".contains($0) })
            return whole(digits, #"[1-9]\d{6,14}"#) ? Parsed(kind: .phone, value: "+" + digits) : nil
        case "telegram":
            let pattern = #"[A-Za-z][A-Za-z0-9_]{3,31}"#
            guard !h.hasPrefix("+") else { return nil }
            if looksLikeURL(h) {
                guard let u = url(h, hosts: ["t.me", "telegram.me"]) else { return nil }
                let parts = pathParts(u)
                return parts.count == 1 && whole(parts[0], pattern) ? Parsed(kind: .username, value: parts[0].lowercased()) : nil
            }
            if whole(h, #"\d{5,20}"#) { return Parsed(kind: .id, value: h) }
            let bare = h.hasPrefix("@") ? String(h.dropFirst()) : h
            return whole(bare, pattern) ? Parsed(kind: .username, value: bare.lowercased()) : nil
        case "facebook":
            let idPattern = #"\d{5,20}"#
            if whole(h, idPattern) { return Parsed(kind: .id, value: h) }
            guard looksLikeURL(h), let u = url(h, hosts: ["facebook.com", "fb.com"]) else { return nil }
            let parts = pathParts(u)
            if parts.first == "profile.php" {
                let id = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
                return whole(id, idPattern) ? Parsed(kind: .id, value: id) : nil
            }
            let last = parts.last ?? ""
            return parts.first == "people" && parts.count >= 3 && whole(last, idPattern) ? Parsed(kind: .id, value: last) : nil
        default:
            return nil
        }
    }

    /// Why a handle does not fit its channel, or nil when it does (or is blank).
    static func problem(_ channel: ContactSocialChannel, _ raw: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard channel.editable else { return String(localized: "This app can't check \(channel.label) handles yet.") }
        return parse(channel.id, raw) == nil
            ? String(localized: "That does not look like a \(channel.label) handle. \(channel.hint)")
            : nil
    }

    /// Hosts a profile link may ever point at; anything else is never opened.
    private static let profileHosts: Set<String> = ["www.linkedin.com", "www.instagram.com", "wa.me", "t.me", "www.facebook.com"]

    /// A public profile address built from the parsed handle, never from the raw text, so it cannot point elsewhere.
    static func profileURL(_ channel: String, _ handle: String) -> URL? {
        guard let p = parse(channel, handle) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        switch channel {
        case "linkedin":
            c.host = "www.linkedin.com"
            c.path = "/in/" + p.value
        case "instagram":
            guard p.kind == .username else { return nil }
            c.host = "www.instagram.com"
            c.path = "/" + p.value
        case "whatsapp":
            c.host = "wa.me"
            c.path = "/" + p.value.dropFirst()
        case "telegram":
            guard p.kind == .username else { return nil }
            c.host = "t.me"
            c.path = "/" + p.value
        case "facebook":
            c.host = "www.facebook.com"
            c.path = "/profile.php"
            c.queryItems = [URLQueryItem(name: "id", value: p.value)]
        default:
            return nil
        }
        guard let url = c.url, url.scheme == "https", let host = url.host, profileHosts.contains(host) else { return nil }
        return url
    }

    private static func whole(_ s: String, _ pattern: String) -> Bool {
        guard let regex = try? Regex(pattern) else { return false }
        return (try? regex.wholeMatch(in: s)) != nil
    }

    private static func looksLikeURL(_ h: String) -> Bool {
        let lower = h.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || whole(lower, #"[a-z0-9.-]+\.[a-z]{2,}/.*"#)
    }

    private static func url(_ raw: String, hosts: [String]) -> URL? {
        let lower = raw.lowercased()
        let text = lower.hasPrefix("http://") || lower.hasPrefix("https://") ? raw : "https://" + raw
        guard let u = URL(string: text), let host = u.host?.lowercased() else { return nil }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) } ? u : nil
    }

    private static func pathParts(_ u: URL) -> [String] {
        u.path.split(separator: "/").map(String.init)
    }
}
