import CoreImage
import Foundation
import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

struct SocialConnectionView: View {
    @Environment(AppEnvironment.self) private var env
    var account: WorkspaceDocument = [:]
    @State private var flow: WorkspaceDocument?
    @State private var channels: [WorkspaceDocument] = []
    @State private var channel = ""
    @State private var accepted = false
    @State private var error: String?
    private var retry: SocialRetry {
        .shared("connect:\(account.recordID)", noun: "connection", place: "Connected accounts", owner: env.session.workspaceOwner)
    }
    /// Fixed when the screen opens, so a retry sends the same request even if the device's zone changes.
    @State private var timezone = TimeZone.current.identifier

    private var selected: WorkspaceDocument {
        channels.first { $0.text("channel") == channel } ?? [:]
    }

    var body: some View {
        let params = account.isEmpty ? [:] : ["account_id": account.recordID]
        if !(env.session.can(.manageEmails) && env.session.can(.manageBilling)) {
            ContentUnavailableView("Access changed", systemImage: "lock", description: Text("Connecting needs the Manage emails and Manage billing permissions."))
        } else {
            WorkspaceScreen(account.isEmpty ? "Connect account" : "Reconnect", .init("social/connect-quote", query: params)) { page, _ in
                if let flow {
                    SocialSignInSteps(session: flow, spec: selected, update: { self.flow = $0 })
                        .id(flow.recordID)
                } else if Self.free(page.root) {
                    Section("Channel") {
                        if page.root.flag("included") {
                            Text("Business includes this account at no extra cost.").font(.footnote).foregroundStyle(.secondary)
                        }
                        if let error {
                            Text(error).foregroundStyle(WTheme.negative)
                            Button("Try again") { Task { await loadChannels() } }
                        } else if channels.isEmpty { ProgressView() }
                        else if account.isEmpty {
                            Picker("Network", selection: $channel) {
                                Text("Select").tag("")
                                ForEach(channels, id: \.channelName) { row in
                                    Text(row.text("label")).tag(row.text("channel"))
                                }
                            }.onChange(of: channel) { accepted = false }
                        } else { Text(account.displayTitle) }
                    }
                    if !selected.isEmpty {
                        Section {
                            Toggle("I understand \(selected.text("label")) may restrict an automated account, and I accept that risk for this account.", isOn: $accepted)
                            if let banner = retry.banner {
                                Text(banner).font(.footnote).foregroundStyle(WTheme.negative)
                            }
                            continueButton(params)
                        } footer: {
                            Text("Only continue for accounts you’re authorized to connect. Mobile cannot accept a paid seat.")
                        }
                    }
                } else if page.root["free"] == .bool(false) {
                    Section {
                        Text("This connection requires a paid seat. Billing is read-only on mobile.")
                        LabeledContent("Due now", value: SocialMoney.format(page.root.int("due_now_micros")))
                        LabeledContent("Monthly", value: SocialMoney.format(page.root.int("monthly_micros")))
                    }
                } else {
                    Section {
                        Text("Warmbly couldn't confirm what this connection costs, so it can't be started on mobile. Try again later.")
                    }
                }
            }
            .task(id: env.session.workspaceOwner) { flow = nil; accepted = false; await loadChannels() }
        }
    }

    private static let connectPath = "social/connections"

    /// The connection as it would be started now: network, account, consent and time zone, with `accept` always false.
    private var connectRequest: Data? {
        guard !channel.isEmpty, accepted else { return nil }
        var fields: WorkspaceDocument = [
            "channel": .string(channel), "timezone": .string(timezone),
            "acknowledged": .bool(true), "accept": .bool(false)
        ]
        if !account.isEmpty { fields["account_id"] = .string(account.recordID) }
        return try? SendAttempt.encode(fields)
    }

    /// Starts the shown connection after rereading the free quote; a retry resends the same bytes and key, and re-auth reruns only that request.
    private func continueButton(_ params: [String: String]) -> some View {
        let frozen = connectRequest
        let connecting = account.isEmpty
        let retry = retry, api = env.api, session = env.session
        // The tap this button stands for: this request, against the kept connection as it is now.
        let tap = frozen.flatMap { retry.dispatch(Self.connectPath, body: $0) }
        let replays = tap?.replays == true, startsOver = tap?.startsOver == true
        return WorkspaceButton(replays ? "Check the earlier connection" : startsOver ? "Start a new connection" : "Continue",
                               destructive: startsOver,
                               confirmation: startsOver
                                ? "An earlier connection may already have started. Check Connected accounts first. Start a new one anyway? It is still refused if it would add a paid seat."
                                : nil) {
            guard let tap else { return }
            guard session.canAct(.manageEmails), session.canAct(.manageBilling) else {
                throw WorkspaceIssue("Connecting needs the Manage emails and Manage billing permissions.")
            }
            let response: WorkspaceValue
            do {
                // A started connect answers 201 with its session; anything without one proves nothing.
                response = try await retry.post(api, tap, summary: "The connection",
                                                accept: { !$0.record.object("session").recordID.isEmpty }) {
                    // An unchanged retry asks about the earlier request; anything new reads the price again first.
                    if !tap.replays {
                        let quote: WorkspaceDocument = try await api.get("social/connect-quote", query: params.mapValues { Optional($0) })
                        guard Self.free(quote) else {
                            throw WorkspaceIssue("This connection now needs a paid seat, or its price couldn't be confirmed. Billing is read-only on mobile, so nothing was connected.")
                        }
                    }
                    guard session.canAct(.manageEmails), session.canAct(.manageBilling) else {
                        throw WorkspaceIssue("Your permissions changed, so nothing was connected.")
                    }
                }
            } catch is WorkspaceIssue where connecting && retry.lastCode == "social_state_conflict" {
                throw WorkspaceIssue("The connection changed. Finish or cancel any open sign-in and check the price again.")
            } catch is WorkspaceIssue where Self.charged(retry.lastCode) {
                // `accept` is always false here, so a seat that would be charged is refused before anything is bought.
                throw WorkspaceIssue("This account would add a paid seat. Billing is read-only on mobile, so nothing was charged or connected.")
            }
            flow = response.record.object("session")
        }
        .disabled(tap == nil || retry.running)
    }

    /// Only an explicit `free: true` with nothing due now; a missing or unfamiliar answer is never free.
    private static func free(_ quote: WorkspaceDocument) -> Bool {
        guard quote["free"] == .bool(true) else { return false }
        switch quote["due_now_micros"] {
        case nil, .null?: return true
        case .number(let due)?: return due == 0
        default: return false
        }
    }

    private static func charged(_ code: String?) -> Bool {
        ["social_accept_required", "social_checkout_required"].contains(code ?? "")
    }

    private func loadChannels() async {
        error = nil
        do {
            channels = try await WorkspaceQuery("social/channels", key: "channels").fetch(env.api).rows
            channel = account.text("channel")
        } catch { self.error = error.localizedDescription }
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var channelName: String { text("channel") }
}

private struct SocialSignInSteps: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let session: WorkspaceDocument
    let spec: WorkspaceDocument
    let update: (WorkspaceDocument) -> Void
    @State private var method = ""
    @State private var input: WorkspaceDocument = [:]
    @State private var answer: WorkspaceDocument = [:]
    @State private var action = WorkspaceAction()

    private var path: String { "social/connections/\(session.recordID)" }
    // Older backends may return provider success while the first billing period is still pending.
    private static func awaitingAccount(_ row: WorkspaceDocument) -> Bool {
        guard row.text("kind") == "connect", row.text("status") == "succeeded" else { return false }
        let account = row.object("account"), billing = account.object("billing")
        return account.isEmpty || (billing.text("mode") == "store" && billing.text("paid_through").isEmpty)
    }

    private var status: String { Self.awaitingAccount(session) ? "checkpoint" : session.text("status") }
    private var checkpoint: WorkspaceDocument { session.object("checkpoint") }
    private var kind: String { Self.awaitingAccount(session) ? "loading" : checkpoint.text("type") }
    private var live: Bool { ["checkpoint", "sign_in"].contains(status) }

    var body: some View {
        Group {
            Section(spec.text("label")) {
                if status == "succeeded" {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                    WorkspaceFacts(record: session.object("account"), keys: ["display_name", "headline", "status"])
                } else if status == "sign_in" {
                    signIn
                } else if status == "checkpoint" {
                    challenge
                } else {
                    Text(status.workspaceLabel)
                }
                WorkspaceFacts(record: session.object("error"), keys: ["message"])
            }
            if live {
                Section {
                    Button("Check status") { action.run { update(try await env.api.get(path)) } }
                    WorkspaceButton("Cancel connection", destructive: true) {
                        try await env.api.change(.delete, path)
                        input = [:]; answer = [:]
                        dismiss()
                    }
                }
            } else { Button("Done") { dismiss() } }
        }
        .privacySensitive()
        .workspaceAction(action)
        .onAppear { method = spec.strings("auth_methods").first ?? "" }
        .onDisappear { input = [:]; answer = [:] }
        .task(id: kind) {
            guard ["qr_code", "pairing_code", "loading", "app_approval", "otp_or_app"].contains(kind),
                  let owner = env.session.workspaceOwner else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                    if action.busy { continue }
                    // Polled only for the member and workspace that started it; a switch ends the wait.
                    let next: WorkspaceDocument = try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get(path) }
                    try Task.checkCancellation()
                    guard env.session.workspaceOwner == owner else { return }
                    guard !action.busy else { continue }
                    update(next)
                    if next.text("status") != "checkpoint" && !Self.awaitingAccount(next) { return }
                } catch { return }
            }
        }
    }

    @ViewBuilder private var signIn: some View {
        Picker("Sign in with", selection: $method) {
            ForEach(spec.strings("auth_methods"), id: \.self) { Text($0.workspaceLabel).tag($0) }
        }.onChange(of: method) { input = [:] }
        switch method {
        case "password":
            TextField("Username, email or phone", text: $input.string("username"))
                .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
            SecureField("Password", text: $input.string("password")).textContentType(.password)
        case "pairing_code":
            TextField("Phone with country code", text: $input.string("phone_number")).keyboardType(.phonePad)
        case "cookie":
            let names = spec.object("cookie_names")
            ForEach(names.strings("required") + names.strings("optional"), id: \.self) { name in
                SecureField(name + (names.strings("required").contains(name) ? " *" : ""), text: $input.object("cookies").string(name))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        case "qr": Text("Continue to get a QR code to scan with the network’s app.")
        default: EmptyView()
        }
        if spec.text("channel") == "linkedin" { Toggle("Recruiter", isOn: $input.flag("recruiter")) }
        if spec.text("channel") == "telegram" { SecureField("Two-step password, if set", text: $input.string("two_factor_password")) }
        TextField("Country code (optional)", text: $input.string("country")).textInputAutocapitalization(.characters).autocorrectionDisabled()
        Button("Sign in") {
            action.run {
                var fields = input
                input = [:]
                fields["method"] = .string(method)
                // Only the cookies the member filled in; an empty optional one is not a cookie.
                let cookies = fields.object("cookies").filter { !$0.value.text.trimmedField.isEmpty }
                fields["cookies"] = cookies.isEmpty ? nil : .object(cookies)
                update(try await post("sign-in", fields))
            }
        }.disabled(method.isEmpty)
    }

    @ViewBuilder private var challenge: some View {
        WorkspaceFacts(record: checkpoint, keys: ["delivery", "attempts_remaining", "last_error", "expires_at"])
        switch kind {
        case "qr_code":
            WorkspaceQRCode(value: checkpoint.text("qr_code"))
            Text("Scan this code in the network’s app on another device.")
        case "pairing_code":
            Text(checkpoint.text("pairing_code")).font(.title.monospaced()).textSelection(.enabled)
        case "loading", "app_approval":
            ProgressView(kind == "loading" ? "Finishing your connection" : "Approve sign-in in the network’s app")
        case "choose_method", "choose_contract", "encrypted_history":
            let choices = checkpoint.rows("choices").map { ($0.recordID, $0.text("label", $0.recordID)) }
            WorkspaceFields(data: $answer, fields: [.init("choice", "Choose", .options(choices))])
            if kind == "encrypted_history" { SecureField("PIN or recovery code", text: $answer.string("secret")) }
            Button("Continue") {
                if kind == "choose_method" { submit("method", fields: ["challenge": .string(answer.text("choice"))]) }
                else { submit("answer", fields: answer) }
            }.disabled(answer.text("choice").isEmpty)
        case "phone_number", "two_factor", "otp", "otp_or_app", "captcha":
            if kind == "captcha" {
                let image = checkpoint.text("captcha_data")
                if image.hasPrefix("data:image/"), let encoded = image.split(separator: ",").last,
                   let bytes = Data(base64Encoded: String(encoded)), let decoded = UIImage(data: bytes) {
                    Image(uiImage: decoded).resizable().scaledToFit().frame(maxHeight: 160)
                } else { Text("The network requires an interactive challenge. Open its app to finish signing in.") }
            }
            SecureField(kind == "phone_number" ? "Phone with country code" : "Verification code", text: $answer.string("code"))
                .textContentType(.oneTimeCode)
            Button("Verify") { submit("answer", fields: answer) }.disabled(answer.text("code").isEmpty)
            if session.flag("can_resend") { Button("Send another code") { submit("resend", fields: [:]) } }
        default: Text("Complete this challenge in the network’s app, then check the status.")
        }
    }

    private func submit(_ operation: String, fields: WorkspaceDocument) {
        answer = [:]
        action.run { update(try await post(operation, fields)) }
    }

    /// Sign-in and checkpoint answers carry credentials, so they go once with no Idempotency-Key (`socialSecrets` in routes.go); other steps are keyed.
    private func post(_ operation: String, _ fields: WorkspaceDocument) async throws -> WorkspaceDocument {
        let target = "\(path)/\(operation)"
        guard ["sign-in", "answer"].contains(operation) else { return try await env.api.change(.post, target, fields).record }
        let body = try SendAttempt.encode(fields)
        let value: WorkspaceValue = try await env.api.request(.post, target, bodyData: body, idempotencyKey: nil)
        return value.record
    }
}

struct WorkspaceQRCode: View {
    let value: String
    private var code: UIImage? {
        guard !value.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 6, y: 6)),
              let result = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: result)
    }
    var body: some View {
        if let code {
            Image(uiImage: code).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 250).padding()
                .background(.white).privacySensitive().accessibilityLabel("Sign-in QR code")
        }
    }
}
