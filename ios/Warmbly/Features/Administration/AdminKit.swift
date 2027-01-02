import PhotosUI
import SwiftUI
import UIKit

/// One bit of `models.OrganizationPermission`, as the web's PERMISSION_CATALOG describes it.
struct AdminPermission: Identifiable, Hashable {
    enum Category: String, CaseIterable {
        case data = "Data"
        case send = "Sending"
        case people = "People"
        case admin = "Workspace"

        var detail: String {
            switch self {
            case .data: "Campaigns, contacts, reports."
            case .send: "Mailboxes and campaign delivery."
            case .people: "Members and ownership."
            case .admin: "Settings, billing, API."
            }
        }
    }

    let bit: Int
    let label: String
    let detail: String
    let category: Category
    var id: Int { bit }
}

enum AdminCatalog {
    static let transferOwnership = 4096

    static let permissions: [AdminPermission] = [
        .init(bit: 1024, label: "View campaigns", detail: "Read campaign settings, steps and analytics.", category: .data),
        .init(bit: 4, label: "Manage campaigns", detail: "Create, edit, pause and archive campaigns.", category: .data),
        .init(bit: 2048, label: "View contacts", detail: "Read contacts, segments and tags.", category: .data),
        .init(bit: 8, label: "Manage contacts", detail: "Create, edit and delete contacts.", category: .data),
        .init(bit: 256, label: "Manage steps", detail: "Edit step content and spacing inside a campaign.", category: .data),
        .init(bit: 32, label: "View analytics", detail: "See deliverability and engagement reports.", category: .data),
        .init(bit: 16384, label: "Use integrations", detail: "Push contacts and deals to connected CRMs and tools.", category: .data),
        .init(bit: 32768, label: "Use AI", detail: "Use Remie and AI drafting, charged to the workspace AI balance where this server meters AI.", category: .data),
        .init(bit: 1, label: "Manage team", detail: "Invite, remove and re-role members.", category: .people),
        .init(bit: 4096, label: "Transfer ownership", detail: "Hand workspace ownership to another member.", category: .people),
        .init(bit: 16, label: "Manage mailboxes", detail: "Connect, disconnect and configure sending mailboxes.", category: .send),
        .init(bit: 64, label: "Send campaigns", detail: "Start and resume campaigns. Pausing needs only Manage campaigns.", category: .send),
        .init(bit: 128, label: "Use unified inbox", detail: "Read and reply from the shared inbox.", category: .send),
        .init(bit: 512, label: "Manage settings", detail: "Edit workspace-wide settings.", category: .admin),
        .init(bit: 2, label: "Manage billing", detail: "Change or cancel the plan and open the billing portal.", category: .admin),
        .init(bit: 8192, label: "Manage API keys", detail: "Create and revoke workspace API keys.", category: .admin),
    ]

    /// Ownership transfer never lives in a role; the API refuses it.
    static let editable = permissions.filter { $0.bit != transferOwnership }
    static let allDefined = permissions.reduce(0) { $0 | $1.bit }

    /// Mirrors models.RestrictedReadPermissions and ScopeActionPermissions.
    static let scopeReads = 1024 | 32 | 128
    static let scopeActions = scopeReads | 4 | 64

    struct Template: Identifiable {
        let name: String
        let summary: String
        let color: String
        let permissions: Int
        var actsInScope = false
        var id: String { name }
    }

    static let templates: [Template] = [
        .init(name: "Admin", summary: "Everything except ownership.", color: "#8b5cf6", permissions: allDefined & ~transferOwnership),
        .init(name: "Manager", summary: "Campaigns, contacts, mailboxes, inbox and integrations.", color: "#10b981",
              permissions: 4 | 8 | 16 | 64 | 256 | 32 | 1024 | 2048 | 128 | 16384),
        .init(name: "Viewer", summary: "Reads campaigns, contacts and analytics.", color: "#f59e0b", permissions: 1024 | 2048 | 32),
    ]

    /// One-tap roles for members limited to selected resources (web CLIENT_ROLE_PRESETS).
    static let clientPresets: [Template] = [
        .init(name: "Inbox teammate", summary: "Reads, replies, labels, archives and snoozes in the selected mailboxes. Sees no campaigns or analytics.",
              color: "#8b5cf6", permissions: 128, actsInScope: true),
        .init(name: "Client: view only", summary: "Sees the shared campaigns and their analytics, and reads the shared mailboxes' conversations.",
              color: "#64748b", permissions: scopeReads),
        .init(name: "Client: can reply", summary: "View only, plus replying, labelling, archiving and snoozing in the shared mailboxes.",
              color: "#0ea5e9", permissions: scopeReads, actsInScope: true),
        .init(name: "Client: manage campaigns", summary: "Can reply, plus editing the shared campaigns' steps and schedule and starting or pausing them.",
              color: "#10b981", permissions: scopeActions, actsInScope: true),
    ]

    static let swatches = ["#0ea5e9", "#8b5cf6", "#10b981", "#f59e0b", "#f43f5e", "#06b6d4", "#84cc16", "#64748b"]

    static func labels(_ mask: Int) -> [String] {
        permissions.filter { mask & $0.bit == $0.bit }.map(\.label)
    }

    static func summary(_ mask: Int) -> String {
        let names = labels(mask)
        if names.isEmpty { return "No permissions" }
        if mask & allDefined == allDefined { return "Full control" }
        if names.count > 3 { return names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" }
        return names.joined(separator: ", ")
    }

    /// What a restricted member holding a role may do inside their grants.
    static func clientReach(_ mask: Int, actsInScope: Bool) -> Int {
        mask & (actsInScope ? scopeActions : scopeReads)
    }

    /// Manage team, billing, settings and API keys: each reaches who gets in, money or credentials.
    static let powerful = 1 | 2 | 512 | 8192

    /// A sentence naming the powerful permissions `mask` adds over `before`, or nil when it adds none.
    static func riskNote(_ mask: Int, over before: Int = 0, restricted: Bool = false) -> String? {
        // A restricted member never reaches these, whatever their roles hold.
        guard !restricted else { return nil }
        let added = mask & powerful & ~before
        guard added != 0 else { return nil }
        return "This grants " + labels(added).map { $0.lowercased() }.joined(separator: ", ")
            + ", which reach who can get in, billing or credentials."
    }
}

extension SessionStore {
    /// The caller's own bits, narrowed by a client view; the server refuses granting or changing anything beyond the real ones.
    var heldPermissions: Int { isOwner ? Int(UInt16.max) : Int(effectivePermissions.rawValue) }

    func holds(_ mask: Int) -> Bool { heldPermissions & mask == mask }
}

extension Color {
    /// `#rrggbb`, else the fallback.
    init(adminHex raw: String, fallback: Color = WTheme.inkSecondary) {
        var hex = raw.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.count == 6, let value = UInt32(hex, radix: 16) {
            self.init(hex: value)
        } else {
            self = fallback
        }
    }

    /// Lowercase `#rrggbb` in sRGB.
    var adminHex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return "" }
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }
}

/// A member's resource scope (`models.MemberAccess`). A workspace scope carries no grants.
struct AccessDraft: Equatable {
    var restricted = false
    var folders: [String] = []
    var campaigns: [String] = []
    var mailboxes: [String] = []

    init() {}

    init(_ doc: WorkspaceDocument) {
        restricted = doc.text("scope") == "restricted"
        folders = doc.strings("campaign_folder_ids")
        campaigns = doc.strings("campaign_ids")
        mailboxes = doc.strings("email_account_ids")
    }

    var document: WorkspaceDocument {
        [
            "scope": .string(restricted ? "restricted" : "workspace"),
            "campaign_folder_ids": .strings(restricted ? folders : []),
            "campaign_ids": .strings(restricted ? campaigns : []),
            "email_account_ids": .strings(restricted ? mailboxes : []),
        ]
    }

    var grantsNothing: Bool { restricted && folders.isEmpty && campaigns.isEmpty && mailboxes.isEmpty }

    /// `models.MaxAccessGrants`: the server refuses more than this in any one list.
    static let maxGrants = 500
    var overLimit: Bool { restricted && [folders, campaigns, mailboxes].contains { $0.count > Self.maxGrants } }

    var summary: String {
        guard restricted else { return "Entire workspace" }
        let parts = [(folders.count, "folder"), (campaigns.count, "campaign"), (mailboxes.count, "mailbox")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : ($0.1 == "mailbox" ? "es" : "s"))" }
        return parts.isEmpty ? "Selected resources, nothing picked" : "Only " + parts.joined(separator: ", ")
    }
}

enum AdminImage {
    /// Re-encodes a picked photo (often HEIC) into something the upload routes accept, at most `side` px.
    static func encode(_ data: Data, png: Bool, side: CGFloat = 1024) -> Data? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = min(1, side / max(image.size.width, image.size.height))
        let target = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = !png
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return png ? rendered.pngData() : rendered.jpegData(compressionQuality: 0.88)
    }
}

/// Picks a photo and hands the re-encoded bytes to `upload`.
struct AdminPhotoButton: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    var png = false
    let upload: @MainActor (APIClient.UploadFile) async throws -> Void
    @State private var item: PhotosPickerItem?
    @State private var action = WorkspaceAction()

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            Label(title, systemImage: "photo.on.rectangle")
        }
        .frame(minHeight: 44)
        .onChange(of: item) { _, picked in
            guard let picked else { return }
            item = nil
            let png = png
            action.run({
                guard let raw = try await picked.loadTransferable(type: Data.self),
                      let data = AdminImage.encode(raw, png: png)
                else { throw WorkspaceIssue("That image couldn't be read. Try another one.") }
                try await upload(.init(field: "file", filename: png ? "image.png" : "image.jpg",
                                       mimeType: png ? "image/png" : "image/jpeg", data: data))
            }, in: env.session.currentOrgID)
        }
        .workspaceAction(action)
    }
}

/// A square or round image from a URL, with initials when there is none.
struct AdminAvatar: View {
    let url: String
    let fallback: String
    var size: CGFloat = 40
    var square = false
    var tint: Color = WTheme.accentDeep

    private var initials: String {
        let words = fallback.split(separator: " ").prefix(2)
        let letters = words.compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: square ? size * 0.24 : size / 2)
        ZStack {
            shape.fill(tint.opacity(0.14))
            Text(initials).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(tint)
            if let link = URL(string: url), !url.isEmpty {
                AsyncImage(url: link) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

/// A small colored capsule, for roles and states.
struct AdminChip: View {
    let text: String
    var color: Color = WTheme.inkSecondary

    init(_ text: String, color: Color = WTheme.inkSecondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .lineLimit(1)
    }
}

/// Wraps chips onto as many lines as they need.
struct AdminChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}

/// Color swatches plus the system picker for anything else.
struct AdminColorField: View {
    let title: String
    @Binding var hex: String
    var allowsEmpty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if allowsEmpty {
                    swatch(nil)
                }
                ForEach(AdminCatalog.swatches, id: \.self) { swatch($0) }
                ColorPicker("Custom color", selection: Binding(
                    get: { Color(adminHex: hex, fallback: WTheme.accent) },
                    set: { hex = $0.adminHex }
                ), supportsOpacity: false)
                .labelsHidden()
            }
        }
        .padding(.vertical, 4)
    }

    private func swatch(_ value: String?) -> some View {
        let selected = (value ?? "").lowercased() == hex.lowercased()
        return Button {
            hex = value ?? ""
        } label: {
            ZStack {
                Circle().fill(value.map { Color(adminHex: $0) } ?? WTheme.fill)
                if value == nil { Image(systemName: "slash.circle").foregroundStyle(WTheme.inkSecondary) }
                if selected { Circle().strokeBorder(WTheme.ink, lineWidth: 2) }
            }
            .frame(width: 26, height: 26)
            .frame(width: 32, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(value.map { "Color \($0)" } ?? "Default color")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Copies text and says so, for ids, keys and links.
struct AdminCopyRow: View {
    let title: String
    let value: String
    var monospaced = true
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            copied = true
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    Text(value)
                        .font(monospaced ? .footnote.monospaced() : .body)
                        .foregroundStyle(WTheme.ink)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? WTheme.positive : WTheme.accentDeep)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Copy \(title)")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

extension View {
    /// Refreshes open workspace lists when the realtime spine reports a change in `domain`.
    func adminRealtime(_ domains: [RealtimeDomain]) -> some View {
        modifier(AdminRealtimeModifier(domains: domains))
    }
}

private struct AdminRealtimeModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let domains: [RealtimeDomain]

    func body(content: Content) -> some View {
        content.onChange(of: domains.map { env.realtime.pulse(for: $0) }) {
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        }
    }
}

enum AdminFormat {
    static func date(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
        return parsed?.formatted(date: .abbreviated, time: .omitted) ?? raw
    }

    static func parse(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }
}

/// Links into the selected server's own dashboard, built from the `app_url` it publishes.
enum AdminDashboardLink {
    /// `<app_url><path>?<query>`, keeping the dashboard's scheme, host, port and base path.
    static func url(base: URL, path: String, query: [String: String]) -> URL? {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false else { return nil }
        var basePath = parts.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        parts.path = basePath + path
        // Strict encoding, so a token's `+`, `&` or `=` survives every query parser.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        parts.percentEncodedQueryItems = query.sorted { $0.key < $1.key }.map {
            URLQueryItem(name: $0.key, value: $0.value.addingPercentEncoding(withAllowedCharacters: allowed))
        }
        parts.fragment = nil
        return parts.url
    }

    /// The dashboard address to build links on, read now for the selected server; throws when it publishes none.
    static func base(_ api: APIClient) async throws -> URL {
        let read = try await PastedToken.linkBase(api)
        guard read.current else { throw RequestScopeError.serverChanged }
        guard let url = read.url else {
            throw WorkspaceIssue("This server hasn’t published its dashboard address (APP_URL), so the app can’t make a link that works. Send the invitation again by email instead.")
        }
        return url
    }
}
