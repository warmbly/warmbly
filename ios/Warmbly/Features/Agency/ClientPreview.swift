import SwiftUI

/// View as client: display-only narrowing (never widening) of a staff member's access to one client role, held in memory.
struct ClientPreview: Equatable, Sendable {
    /// "owner" draws the member's own access unchanged; anything else is a workspace role's id.
    static let ownerRole = "owner"

    /// The agency page the view was opened from, which its way back returns to.
    enum Return: Equatable, Sendable { case agency, branding }

    /// The client's public brand: a name, an `#rrggbb` accent and an https icon, nothing executable.
    struct Brand: Equatable, Sendable {
        var name: String
        var accent: String
        var iconURL: String
    }

    var userID: String
    var orgID: String
    var origin: String
    var agencyID: String
    /// Empty until a role has been chosen in the opened workspace; nothing is drawn as allowed meanwhile.
    var roleID: String
    var roleName: String
    var permissions: OrgPermissions
    var returnTo: Return
    var brand: Brand?
    /// Which view this is (`SessionStore.beginClientPreview`), so a late answer for an earlier one changes nothing.
    var serial: Int
    /// The sign-in it began in (`SessionStore.clientPreviewSignIn`).
    var signIn: Int

    var pending: Bool { roleID.isEmpty }
}

/// Opens, re-reads and leaves client views. Outlives the shell, which is rebuilt as the view opens and changes role.
@MainActor @Observable
final class ClientPreviewFlow {
    static let shared = ClientPreviewFlow()

    /// The workspace a view is being opened for.
    private(set) var opening: String?
    /// The view `opening` belongs to; only its own task clears it.
    @ObservationIgnored private var openingSerial: Int?
    /// The opened workspace's roles, read there for this member; empty for a restricted member, who cannot read them.
    private(set) var roles: [WorkspaceDocument] = []
    @ObservationIgnored private var rolesFor: WorkspaceOwner?
    @ObservationIgnored private var rolesOrigin: String?
    /// The view the roles were read for; a later view of the same client reads its own.
    @ObservationIgnored private var rolesSerial: Int?
    /// The team pulse the roles were last read at; the bar re-reads only when the team changed since.
    @ObservationIgnored private var rolesPulse: Int?
    /// Only the latest roles read may land.
    @ObservationIgnored private var rolesRead = 0
    /// An agency page to reopen after leaving a view, taken once by `AgencyView`.
    @ObservationIgnored private var handoff: AgencyReturn?

    struct AgencyReturn: Equatable {
        var userID: String
        var origin: String
        var signIn: Int
        var agencyID: String
        var branding: Bool
        var at: Date
    }

    /// A roles answer with a row Warmbly can't read exactly; nothing of it is drawn.
    private struct UntrustedRoles: Error {}

    /// Why `orgID` cannot be viewed as a client from `agencyID`, or nil when it can.
    static func refusal(_ orgID: String, agencyID: String, access: String, session: SessionStore) -> String? {
        if orgID.isEmpty || agencyID.isEmpty { return "This client can\u{2019}t be opened." }
        if access == "none" { return "You aren\u{2019}t a member of this workspace, so it can\u{2019}t be viewed as a client." }
        guard let membership = session.memberships.first(where: { $0.organizationID == orgID }) else {
            return "You aren\u{2019}t a member of this workspace, so it can\u{2019}t be viewed as a client."
        }
        if membership.agency?.id != agencyID { return "This workspace isn\u{2019}t a client of this agency any more." }
        if session.isSwitchingOrganization { return "A workspace is still opening. Try again in a moment." }
        return nil
    }

    /// What a client view of `orgID` does and does not change, said before one opens.
    static func explanation(_ orgID: String, session: SessionStore) -> String {
        var text = orgID == session.currentOrgID
            ? "This workspace is drawn as one of its roles sees it, with its brand."
            : "The app switches to this workspace and draws it as one of its roles sees it, with its brand. Anything open in the current workspace closes."
        text += " You stay signed in as yourself and can change the role or exit at any time. Only what both you and the role can do is shown, and what you do still changes this workspace."
        if session.memberships.first(where: { $0.organizationID == orgID })?.accessScope == "restricted" {
            text += " Your own access there is limited to what you were granted."
        }
        if !WorkspaceActivity.shared.idle { text += " You have an edit open; finish or close it first if you want to keep it." }
        return text
    }

    /// Switches to the client, picks its most common (then narrowest) role and brand, and opens a usable tab; sends nothing.
    func enter(orgID: String, agencyID: String, returnTo: ClientPreview.Return, env: AppEnvironment, router: AppRouter) {
        let session = env.session
        if opening != nil {
            session.sessionNotice = "A client view is still opening. Try again in a moment."
            return
        }
        if let refusal = Self.refusal(orgID, agencyID: agencyID, access: "", session: session) {
            session.sessionNotice = refusal
            return
        }
        guard let userID = session.user?.id,
              let serial = session.beginClientPreview(orgID: orgID, agencyID: agencyID, returnTo: returnTo) else {
            session.sessionNotice = "This client can\u{2019}t be opened."
            return
        }
        let origin = APIClient.originKey()
        resetRoles()
        opening = orgID
        openingSerial = serial
        Task {
            defer { if openingSerial == serial { opening = nil; openingSerial = nil } }
            do {
                if session.currentOrgID != orgID { try await session.switchOrganization(orgID) }
            } catch {
                session.endClientPreview(serial: serial, notice: "The client view didn\u{2019}t open. \(error.localizedDescription)")
                return
            }
            // Exited or replaced meanwhile: that choice stands and nothing is said.
            guard session.holdsClientPreview(serial) else { return }
            // Access may have gone during the switch: the view opens only in the workspace, account and agency it was asked for.
            guard session.user?.id == userID, APIClient.originKey() == origin, session.currentOrgID == orgID,
                  session.activeClientPreview?.serial == serial else {
                session.endClientPreview(serial: serial, notice: "The client view didn\u{2019}t open because your access to that workspace changed.")
                return
            }
            let owner = WorkspaceOwner(userID: userID, orgID: orgID)
            let role: (id: String, name: String, permissions: OrgPermissions)
            if session.restricted {
                // A restricted member reads no role list; their own grants are the narrowest truthful view.
                role = (ClientPreview.ownerRole, "Your access", .owner)
            } else {
                do {
                    rolesPulse = env.realtime.pulse(for: .team)
                    try await readRoles(env, owner: owner, serial: serial)
                } catch is CancellationError {
                    session.endClientPreview(serial: serial)
                    return
                } catch is UntrustedRoles {
                    session.endClientPreview(serial: serial, notice: "The client view didn\u{2019}t open because its roles came back in a form Warmbly can\u{2019}t check. You see your own access.")
                    return
                } catch {
                    session.endClientPreview(serial: serial, notice: "The client view didn\u{2019}t open because its roles couldn\u{2019}t be read. \(error.localizedDescription)")
                    return
                }
                if let pick = Self.defaultRole(roles), let bits = Self.exactPermissions(pick) {
                    role = (pick.recordID, pick.text("name", "Role"), bits)
                } else {
                    // A workspace with no custom roles: the member's own access, as the web does.
                    role = (ClientPreview.ownerRole, "Owner", .owner)
                }
            }
            guard session.workspaceOwner == owner, session.activeClientPreview?.serial == serial else {
                session.endClientPreview(serial: serial)
                return
            }
            session.setClientPreviewRole(serial: serial, roleID: role.id, roleName: role.name, permissions: role.permissions)
            await readBrand(env, owner: owner, agencyID: agencyID, serial: serial)
            guard session.workspaceOwner == owner, session.activeClientPreview?.serial == serial else { return }
            // Open on a page the role can use, not on one that only says it cannot.
            if !session.restricted, session.can(.manageEmails) { return }
            if session.can(.viewCampaigns) { router.open(.campaigns) }
            else if session.can(.accessUnibox) { router.open(.inbox) }
            else if !session.restricted, session.can(.viewContacts) { router.open(.contacts) }
        }
    }

    /// Draws the open view as `role` (a row of `roles` read for this view), or the member's own access for nil.
    func choose(_ role: WorkspaceDocument?, session: SessionStore) {
        // Mid-switch the role holds as it is; only Exit changes the view then.
        guard let preview = session.activeClientPreview, !preview.pending, !session.isSwitchingOrganization else { return }
        if let role {
            guard rolesSerial == preview.serial, roles.contains(where: { $0.recordID == role.recordID }),
                  !role.recordID.isEmpty, let bits = Self.exactPermissions(role) else { return }
            session.setClientPreviewRole(serial: preview.serial, roleID: role.recordID, roleName: role.text("name", "Role"), permissions: bits)
        } else {
            session.setClientPreviewRole(serial: preview.serial, roleID: ClientPreview.ownerRole,
                                         roleName: session.restricted ? "Your access" : "Owner", permissions: .owner)
        }
    }

    /// Re-reads roles after a team change; a refusal or uncheckable answer ends the view, a transient failure keeps it.
    func revalidate(_ env: AppEnvironment, pulse: Int) async {
        let session = env.session
        guard let preview = session.activeClientPreview, !preview.pending, !session.restricted, !session.isSwitchingOrganization,
              let owner = session.workspaceOwner,
              rolesPulse != pulse || rolesFor != owner || rolesSerial != preview.serial else { return }
        let serial = preview.serial
        rolesPulse = pulse
        do {
            try await readRoles(env, owner: owner, serial: serial)
        } catch is CancellationError {
            return
        } catch is UntrustedRoles {
            session.endClientPreview(serial: serial, notice: "Client view ended because its roles came back in a form Warmbly can\u{2019}t check. You see your own access again.")
            resetRoles()
            return
        } catch {
            if !MigrationStore.transient(error), session.workspaceOwner == owner, session.holdsClientPreview(serial) {
                session.endClientPreview(serial: serial, notice: "Client view ended because its roles can no longer be read. You see your own access again.")
                resetRoles()
            }
            return
        }
        guard session.workspaceOwner == owner, let current = session.activeClientPreview, current.serial == serial,
              current.roleID != ClientPreview.ownerRole else { return }
        if let same = roles.first(where: { $0.recordID == current.roleID }) {
            choose(same, session: session)
        } else if let pick = Self.defaultRole(roles) {
            choose(pick, session: session)
        } else {
            choose(nil, session: session)
        }
    }

    /// Leaves the view back to the member's real access (and the agency page if asked); always works, even mid-open.
    func exit(_ env: AppEnvironment, router: AppRouter, toAgency: Bool) {
        let session = env.session
        let preview = session.clientPreview
        if let preview { session.endClientPreview(serial: preview.serial) }
        resetRoles()
        opening = nil
        openingSerial = nil
        guard let preview, toAgency, let userID = session.user?.id else { return }
        handoff = AgencyReturn(userID: userID, origin: APIClient.originKey(), signIn: session.clientPreviewSignIn,
                               agencyID: preview.agencyID, branding: preview.returnTo == .branding, at: .now)
        router.open(.agency)
    }

    /// The agency page to reopen, once, for the sign-in and server that left the view within the last minute.
    func takeReturn(_ session: SessionStore) -> AgencyReturn? {
        guard let ticket = handoff else { return nil }
        handoff = nil
        guard ticket.userID == session.user?.id, ticket.signIn == session.clientPreviewSignIn,
              ticket.origin == APIClient.originKey(), Date.now.timeIntervalSince(ticket.at) < 60 else { return nil }
        return ticket
    }

    /// Roles read for the view on screen only; another view's, member's or workspace's list is never shown.
    func rolesShown(_ session: SessionStore) -> [WorkspaceDocument] {
        guard let preview = session.activeClientPreview, rolesSerial == preview.serial,
              rolesFor == session.workspaceOwner, rolesOrigin == APIClient.originKey() else { return [] }
        return roles
    }

    /// The role most members hold, then the one with the fewest permissions (`defaultClientRole`).
    static func defaultRole(_ roles: [WorkspaceDocument]) -> WorkspaceDocument? {
        roles.filter { !$0.recordID.isEmpty && exactPermissions($0) != nil }.min { a, b in
            let ca = memberCount(a) ?? 0, cb = memberCount(b) ?? 0
            if ca != cb { return ca > cb }
            return bits(a) < bits(b)
        }
    }

    /// A role's permission bits only when the server sent a whole number that fits them exactly; never clamped.
    static func exactPermissions(_ role: WorkspaceDocument) -> OrgPermissions? {
        guard case .number(let value) = role["permissions"],
              let bits = exactInteger(value, max: Int(UInt16.max)), let raw = UInt16(exactly: bits) else { return nil }
        return OrgPermissions(rawValue: raw)
    }

    static func memberCount(_ role: WorkspaceDocument) -> Int? {
        guard case .number(let value) = role["member_count"] else { return nil }
        return exactInteger(value, max: Int(Int32.max))
    }

    private static func exactInteger(_ value: Decimal, max: Int) -> Int? {
        guard value.isFinite, value >= 0, value <= Decimal(max) else { return nil }
        var source = value
        var whole = Decimal()
        NSDecimalRound(&whole, &source, 0, .plain)
        guard whole == value else { return nil }
        return Int(exactly: NSDecimalNumber(decimal: whole).int64Value)
    }

    private static func bits(_ role: WorkspaceDocument) -> Int {
        (exactPermissions(role)?.rawValue ?? UInt16.max).nonzeroBitCount
    }

    /// Every row of a roles answer, or nil when any row lacks a unique id, a name or exact counts.
    private static func trustedRoles(_ value: WorkspaceValue) -> [WorkspaceDocument]? {
        guard case .array(let items) = value.record["data"] else { return nil }
        var rows: [WorkspaceDocument] = []
        var seen: Set<String> = []
        for item in items {
            guard case .object(let row) = item, case .string(let id) = row["id"], !id.isEmpty, !seen.contains(id),
                  case .string = row["name"], exactPermissions(row) != nil, memberCount(row) != nil else { return nil }
            seen.insert(id)
            rows.append(row)
        }
        return rows
    }

    private func resetRoles() {
        rolesRead += 1
        roles = []
        rolesFor = nil
        rolesOrigin = nil
        rolesSerial = nil
        rolesPulse = nil
    }

    private func readRoles(_ env: AppEnvironment, owner: WorkspaceOwner, serial: Int) async throws {
        let origin = APIClient.originKey()
        rolesRead += 1
        let read = rolesRead
        let value: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("organization/roles") }
        guard read == rolesRead, env.session.workspaceOwner == owner, APIClient.originKey() == origin,
              env.session.holdsClientPreview(serial) else { throw CancellationError() }
        guard let rows = Self.trustedRoles(value) else { throw UntrustedRoles() }
        roles = rows
        rolesFor = owner
        rolesOrigin = origin
        rolesSerial = serial
    }

    /// The client's brand, else its agency's (restricted members can't read the workspace's); a failure keeps the agency name.
    private func readBrand(_ env: AppEnvironment, owner: WorkspaceOwner, agencyID: String, serial: Int) async {
        let session = env.session
        let fallbackName = session.currentAgency?.name ?? ""
        var brand = ClientPreview.Brand(name: fallbackName, accent: "", iconURL: "")
        if session.restricted {
            if let value: WorkspaceValue = try? await WorkspaceContext.$owner.withValue(owner, operation: { try await env.api.get("agency/\(agencyID)/brand") }) {
                let settings = value.record.object("brand")
                brand = ClientPreview.Brand(name: settings.text("display_name", fallbackName),
                                            accent: settings.text("accent_color"),
                                            iconURL: value.record.text("icon_url", settings.text("logo_url")))
            }
        } else if let value: WorkspaceValue = try? await WorkspaceContext.$owner.withValue(owner, operation: { try await env.api.get("organization/brand") }) {
            let effective = value.record.object("effective")
            if effective.text("source") != "deployment" {
                let shown = effective.object("brand")
                brand = ClientPreview.Brand(name: shown.text("name", fallbackName), accent: shown.text("accent_color"),
                                            iconURL: shown.text("icon_url", shown.text("logo_url")))
            }
        }
        guard session.workspaceOwner == owner, session.holdsClientPreview(serial) else { return }
        brand.accent = Self.safeHex(brand.accent)
        brand.iconURL = Self.safeImage(brand.iconURL)
        session.setClientPreviewBrand(serial: serial, brand: brand.name.isEmpty && brand.iconURL.isEmpty ? nil : brand)
    }

    private static func safeHex(_ raw: String) -> String {
        let hex = raw.trimmingCharacters(in: .whitespaces)
        return hex.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil ? "" : hex
    }

    /// Only an https image with a host is drawn.
    private static func safeImage(_ raw: String) -> String {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespaces)), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else { return "" }
        return url.absoluteString
    }
}

extension View {
    /// Asks before opening `client` (an agency overview or client row) as a client view, then opens it.
    func agencyViewsAsClient(_ client: Binding<WorkspaceDocument?>, agencyID: String, access: @escaping (String) -> String,
                             returnTo: ClientPreview.Return = .agency) -> some View {
        modifier(ClientPreviewConfirm(client: client, agencyID: agencyID, access: access, returnTo: returnTo))
    }
}

private struct ClientPreviewConfirm: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Binding var client: WorkspaceDocument?
    let agencyID: String
    let access: (String) -> String
    let returnTo: ClientPreview.Return

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: Binding(get: { client != nil }, set: { if !$0 { client = nil } }),
                                titleVisibility: .visible, presenting: client) { selected in
                let id = selected.agencyOrgID
                if refusal(id) == nil {
                    Button("View as client") {
                        ClientPreviewFlow.shared.enter(orgID: id, agencyID: agencyID, returnTo: returnTo, env: env, router: router)
                    }
                    Button("Cancel", role: .cancel) {}
                } else {
                    Button("OK", role: .cancel) {}
                }
            } message: { selected in
                Text(message(selected))
            }
    }

    private var title: String { "View \(client?.text("name", "this client") ?? "this client") as a client?" }

    private func refusal(_ id: String) -> String? {
        ClientPreviewFlow.refusal(id, agencyID: agencyID, access: access(id), session: env.session)
    }

    private func message(_ selected: WorkspaceDocument) -> String {
        let id = selected.agencyOrgID
        if let refusal = refusal(id) { return refusal }
        return ClientPreviewFlow.explanation(id, session: env.session)
    }
}

/// The strip over a client view: whose workspace, which role, and the way out. Always on screen while a view is.
struct ClientPreviewBar: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var flow = ClientPreviewFlow.shared

    var body: some View {
        if let preview = env.session.activeClientPreview {
            content(preview)
                .task(id: env.realtime.pulse(for: .team)) { await flow.revalidate(env, pulse: env.realtime.pulse(for: .team)) }
        }
    }

    private func content(_ preview: ClientPreview) -> some View {
        let name = preview.brand?.name.isEmpty == false ? preview.brand?.name ?? "" : (env.session.currentOrg?.name ?? "this workspace")
        // At accessibility sizes the controls take their own row so neither they nor the name are clipped.
        let stacked = typeSize.isAccessibilitySize
        return VStack(alignment: .leading, spacing: 6) {
            if stacked {
                identity(preview, name: name, lines: 3)
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    controls(preview)
                }
            } else {
                HStack(spacing: 10) {
                    identity(preview, name: name, lines: 2)
                    Spacer(minLength: 4)
                    controls(preview)
                }
            }
            Text("You stay signed in as yourself. Only what both you and this role can do is shown, and your actions still affect this workspace.")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.12))
        // The client's accent as an edge only, so text keeps the bar's contrast whatever colour it is.
        .overlay(alignment: .leading) {
            if let accent = preview.brand?.accent, !accent.isEmpty {
                Rectangle().fill(Color(adminHex: accent, fallback: .clear)).frame(width: 4).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Client view of \(name)")
    }

    private func identity(_ preview: ClientPreview, name: String, lines: Int) -> some View {
        HStack(spacing: 10) {
            if let brand = preview.brand {
                AdminAvatar(url: brand.iconURL, fallback: brand.name, size: 26, square: true, tint: .white)
            } else {
                Image(systemName: "eye").foregroundStyle(.white).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Viewing \(name) as a client")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(lines)
                    .fixedSize(horizontal: false, vertical: true)
                Text(preview.pending ? "Opening\u{2026}" : "Role: \(preview.roleName)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(lines)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .layoutPriority(1)
    }

    /// The role menu and Exit keep their full size; the name gives way instead.
    private func controls(_ preview: ClientPreview) -> some View {
        HStack(spacing: 6) {
            if preview.pending || env.session.isSwitchingOrganization {
                ProgressView().tint(.white).frame(minWidth: 44, minHeight: 44)
            } else {
                menu(preview)
            }
            Button {
                flow.exit(env, router: router, toAgency: false)
            } label: {
                Text("Exit").font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(.white))
                    .foregroundStyle(Color.black)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Exit client view")
            .accessibilityHint("Shows your own access again. You stay signed in.")
        }
        .fixedSize()
    }

    private func menu(_ preview: ClientPreview) -> some View {
        let roles = flow.rolesShown(env.session)
        return Menu {
            Section("Draw the workspace as") {
                Button {
                    flow.choose(nil, session: env.session)
                } label: {
                    roleLabel(env.session.restricted ? "Your access" : "Owner",
                              detail: "Up to your own access", selected: preview.roleID == ClientPreview.ownerRole)
                }
                ForEach(roles, id: \.recordID) { role in
                    let count = role.int64("member_count")
                    Button {
                        flow.choose(role, session: env.session)
                    } label: {
                        roleLabel(role.text("name", "Role"), detail: count == 1 ? "1 member" : "\(count) members",
                                  selected: preview.roleID == role.recordID)
                    }
                }
            }
            Section {
                Button(preview.returnTo == .branding ? "Back to agency branding" : "Back to agency", systemImage: "arrow.uturn.backward") {
                    flow.exit(env, router: router, toAgency: true)
                }
            }
        } label: {
            Label("Role", systemImage: "person.crop.circle.badge.questionmark")
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Change role or go back to the agency")
    }

    @ViewBuilder private func roleLabel(_ title: String, detail: String, selected: Bool) -> some View {
        if selected {
            Label { Text(title); Text(detail) } icon: { Image(systemName: "checkmark") }
        } else {
            Text(title)
            Text(detail)
        }
    }
}
