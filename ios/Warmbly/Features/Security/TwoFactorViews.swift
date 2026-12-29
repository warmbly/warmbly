import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// MARK: - Enrolment

/// Enrolls TOTP and shows recovery codes; the key and codes live only in this sheet's state.
struct TwoFactorEnrollSheet: View {
    let enrollment: TwoFactorEnrollment
    let onFinished: () -> Void

    private enum Step: Equatable {
        case scan, verify
        case codes([String])
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var step = Step.scan
    @State private var code = ""
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var reauth = false
    @State private var copied = false

    private var showingCodes: Bool {
        if case .codes = step { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch step {
                    case .scan: scanStep
                    case .verify: verifyStep
                    case let .codes(codes):
                        RecoveryCodesPanel(codes: codes, title: "Two-factor is on") {
                            onFinished()
                            dismiss()
                        }
                    }
                }
                .padding(20)
                .animation(.snappy, value: step)
            }
            .background(GroupedSurface.page)
            .navigationTitle(showingCodes ? "Recovery codes" : "Authenticator app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !showingCodes {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            }
        }
        // The codes are shown once; leaving needs the explicit "saved" tap.
        .interactiveDismissDisabled(showingCodes || busy)
        .sensoryFeedback(.error, trigger: errorMessage)
        .sensoryFeedback(.success, trigger: showingCodes)
        .sheet(isPresented: $reauth) {
            ReauthSheet(reason: "Turning on two-factor needs a recent sign-in.", actionTitle: "Confirm and continue") {
                Task { await confirm() }
            }
        }
    }

    // MARK: Scan

    private var scanStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(1, "Add Warmbly to your authenticator", "Scan the QR code with an authenticator on another device or enter the setup key in your authenticator.")

            HStack {
                Spacer()
                QRCodeImage(text: enrollment.otpauthURI)
                    .frame(width: 196, height: 196)
                    .padding(14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WTheme.hairlineStrong))
                    .blur(radius: phase == .active ? 0 : 14)
                    .privacySensitive()
                    .accessibilityLabel("QR code for your authenticator app")
                Spacer()
            }

            if let url = URL(string: enrollment.otpauthURI), url.scheme == "otpauth", url.host() == "totp" {
                Button {
                    openURL(url) { accepted in
                        if !accepted { errorMessage = "No authenticator opened the key. Scan the code or type the key instead." }
                    }
                } label: {
                    Label("Add to an authenticator on this device", systemImage: "key.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            VStack(alignment: .leading, spacing: 8) {
                EyebrowLabel("Or enter this key")
                Text(phase == .active ? enrollment.groupedSecret : String(repeating: "•", count: 16))
                    .font(WFont.code(17))
                    .foregroundStyle(WTheme.ink)
                    .textSelection(.disabled)
                    .privacySensitive()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                HStack {
                    Button(copied ? "Copied" : "Copy key", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        DevClipboard.copy(enrollment.secret, secret: true)
                        withAnimation(.snappy) { copied = true }
                    }
                    .font(.system(size: 14.5, weight: .medium))
                    Spacer()
                    Text(detailLine)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                Text("A copied key leaves the clipboard after two minutes and never syncs to your other devices.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkSecondary)
            }

            errorLine

            Button("I've added it") {
                errorMessage = nil
                step = .verify
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        if let account = enrollment.account, !account.isEmpty { parts.append(account) }
        parts.append("\(enrollment.digits ?? 6) digits")
        parts.append("\(enrollment.period ?? 30)s")
        return parts.joined(separator: " · ")
    }

    // MARK: Verify

    private var verifyStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(2, "Enter the code it shows", "This proves the app and Warmbly agree before two-factor turns on.")
            OTPCodeField(code: $code, boxCount: enrollment.digits ?? 6) { _ in
                Task { await confirm() }
            }
            errorLine
            Button {
                Task { await confirm() }
            } label: {
                if busy { ProgressView().tint(WTheme.inkInverse) } else { Text("Turn on two-factor") }
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            .disabled(code.count < (enrollment.digits ?? 6))
            .allowsHitTesting(!busy)
            Button("Back to the key") {
                code = ""
                errorMessage = nil
                step = .scan
            }
            .font(.system(size: 14.5, weight: .medium))
            .frame(maxWidth: .infinity)
        }
    }

    private func confirm() async {
        guard !busy, code.count >= (enrollment.digits ?? 6) else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            let result: TwoFactorRecoveryCodes = try await env.api.post("auth/2fa/enroll/confirm", body: ["code": code])
            code = ""
            step = .codes(result.recoveryCodes)
        } catch let error as APIError where error.needsFreshSignIn {
            reauth = true
        } catch {
            code = ""
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    @ViewBuilder
    private var errorLine: some View {
        if let errorMessage {
            Text(errorMessage)
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.negative)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
        }
    }

    private func stepHeader(_ number: Int, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Step \(number) of 2")
                .font(WFont.meta(11, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(WTheme.inkTertiary)
            Text(title)
                .displayFont(24, weight: .semibold)
                .foregroundStyle(WTheme.ink)
            Text(detail)
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Disable and regenerate

/// Both take a current authenticator or recovery code; regenerating then shows the new set once.
struct TwoFactorCodeSheet: View {
    enum Purpose {
        case disable, regenerate
    }

    let purpose: Purpose
    let onDone: () -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var useRecovery = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var newCodes: [String]?
    @State private var confirmDisable = false
    @FocusState private var recoveryFocused: Bool

    private var trimmed: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let newCodes {
                        RecoveryCodesPanel(codes: newCodes, title: "New recovery codes") {
                            onDone()
                            dismiss()
                        }
                    } else {
                        entry
                    }
                }
                .padding(20)
            }
            .background(GroupedSurface.page)
            .navigationTitle(purpose == .disable ? "Turn off two-factor" : "New recovery codes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if newCodes == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(newCodes != nil || busy)
        .sensoryFeedback(.error, trigger: errorMessage)
        .confirmationDialog("Turn off two-factor?", isPresented: $confirmDisable, titleVisibility: .visible) {
            Button("Turn off two-factor", role: .destructive) { Task { await submit() } }
        } message: {
            Text("Signing in will take only your password or a provider again, and your recovery codes stop working.")
        }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(purpose == .disable
                ? "Enter a code from your authenticator app, or one of your recovery codes, to turn two-factor off."
                : "Enter a code from your authenticator app, or a recovery code. Your current recovery codes stop working once the new ones are made.")
                .font(.system(size: 14.5))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if useRecovery {
                TextField("xxxxx-xxxxx", text: $code)
                    .font(.system(size: 18, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($recoveryFocused)
                    .submitLabel(.go)
                    .onSubmit(primary)
                    .padding(.horizontal, 16)
                    .frame(height: 54)
                    .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WTheme.hairlineStrong))
                    .onAppear { recoveryFocused = true }
            } else {
                OTPCodeField(code: $code) { _ in primary() }
            }

            Button(useRecovery ? "Use your authenticator app" : "Use a recovery code") {
                withAnimation(.snappy) {
                    useRecovery.toggle()
                    code = ""
                    errorMessage = nil
                }
            }
            .font(.system(size: 14.5, weight: .semibold))
            .foregroundStyle(WTheme.accent)
            .frame(maxWidth: .infinity)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(role: purpose == .disable ? .destructive : nil, action: primary) {
                if busy {
                    ProgressView().tint(WTheme.inkInverse)
                } else {
                    Text(purpose == .disable ? "Turn off" : "Make new codes")
                }
            }
            .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
            .disabled(trimmed.isEmpty)
            .allowsHitTesting(!busy)
        }
    }

    private func primary() {
        guard !trimmed.isEmpty, !busy else { return }
        if purpose == .disable {
            confirmDisable = true
        } else {
            Task { await submit() }
        }
    }

    private func submit() async {
        guard !busy, !trimmed.isEmpty else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            switch purpose {
            case .disable:
                let _: WorkspaceValue = try await env.api.delete("auth/2fa", body: ["code": trimmed])
                onDone()
                dismiss()
            case .regenerate:
                let result: TwoFactorRecoveryCodes = try await env.api.post("auth/2fa/recovery-codes", body: ["code": trimmed])
                code = ""
                newCodes = result.recoveryCodes
            }
        } catch {
            code = ""
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}

// MARK: - Recovery codes

/// Recovery codes, shown once: masked in background, local expiring clipboard, file or print only on confirmation.
struct RecoveryCodesPanel: View {
    let codes: [String]
    let title: String
    let onDone: () -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var phase
    @State private var saved = false
    @State private var copied = false
    @State private var opened: String?
    @State private var asking: RecoveryCodesKeep?
    @State private var exportRequest: ProtectedExportRequest?
    @State private var printJob: ProtectedPrint.Job?
    /// Tells this panel's latest print request from an earlier one whose answer arrives late.
    @State private var printToken: UUID?
    @State private var printAnchor = ProtectedPrintAnchor()
    @State private var keepNote: RecoveryCodesNote?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .displayFont(24, weight: .semibold)
                    .foregroundStyle(WTheme.ink)
                Text("Each code signs you in once if you lose your authenticator. Save them somewhere safe, like a password manager. They won't be shown again.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(Array(codes.enumerated()), id: \.offset) { _, code in
                    Text(phase == .active && scopeHolds ? code : "•••••-•••••")
                        .font(WFont.code(15.5))
                        .foregroundStyle(WTheme.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .privacySensitive()
            .textSelection(.disabled)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(codes.count) recovery codes")

            Button(copied ? "Copied" : "Copy all codes", systemImage: copied ? "checkmark" : "doc.on.doc") {
                guard scopeHolds, phase == .active else { return }
                DevClipboard.copy(codes.joined(separator: "\n"), secret: true)
                withAnimation(.snappy) { copied = true }
            }
            .disabled(!scopeHolds)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .frame(maxWidth: .infinity)

            keepOptions

            Toggle(isOn: $saved) {
                Text("I saved these codes")
                    .font(.system(size: 15.5, weight: .medium))
            }
            .tint(WTheme.positive)
            .padding(14)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Button("Done", action: onDone)
                .buttonStyle(InkButtonStyle(size: .large, fullWidth: true))
                .disabled(!saved)
        }
        .onAppear { claimScope() }
        .onChange(of: currentScope) {
            claimScope()
            if !scopeHolds { endKeeping() }
        }
        .onChange(of: phase) { if phase == .background { endPrint() } }
        .onDisappear { endKeeping() }
        .confirmationDialog(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { choice in
            Button(choice.confirm) { keep(choice) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(choice.message)
        }
        .protectedExport($exportRequest, scope: ownScope ? opened : nil) { outcome in
            switch outcome {
            case .saved: keepNote = .init(text: "Saved. Keep the file somewhere only you can reach.", good: true)
            case .cancelled: keepNote = .init(text: "Not saved. No file was made.", good: false)
            case .abandoned: keepNote = nil
            case .failed: keepNote = .init(text: "The file couldn't be made on this device. Nothing was saved.", good: false)
            }
        }
    }

    /// The account and server these codes belong to; nothing is kept for another.
    private var currentScope: String {
        guard let id = env.session.user?.id, !id.isEmpty else { return "" }
        return id + "|" + APIClient.originKey()
    }

    private var ownScope: Bool { opened != nil && opened == currentScope && !currentScope.isEmpty }

    /// Codes stay readable until the session they were opened in is known and then while it holds.
    private var scopeHolds: Bool { opened == nil || ownScope }

    private var printing: Bool { printToken != nil }

    private func claimScope() { if opened == nil, !currentScope.isEmpty { opened = currentScope } }

    @ViewBuilder private var keepOptions: some View {
        let printable = ProtectedPrint.available
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button("Save to Files", systemImage: "square.and.arrow.down") { asking = .file }
                    .disabled(!ownScope || exportRequest != nil)
                Button("Print", systemImage: "printer") { asking = .print }
                    .disabled(!ownScope || !printable || printing)
                    .background(ProtectedPrintAnchorView(anchor: printAnchor))
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            if !ownScope {
                note("Signed in as someone else now, so these codes can't be saved or printed here.")
            } else if !printable {
                note("Printing isn't available on this device.")
            }
            if let keepNote {
                Text(keepNote.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(keepNote.good ? WTheme.positive : WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(WTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
    }

    private func keep(_ choice: RecoveryCodesKeep) {
        asking = nil
        guard ownScope, let opened else { return }
        let text = RecoveryCodesSheet.text(codes, account: env.session.user?.email ?? "")
        switch choice {
        case .file:
            exportRequest = ProtectedExportRequest(filename: "recovery-codes.txt", data: Data(text.utf8), scope: opened)
        case .print:
            endPrint()
            let token = UUID()
            printToken = token
            let job = ProtectedPrint.present(text, jobName: "Recovery codes", from: printAnchor) { outcome in
                guard printToken == token else { return }
                printToken = nil
                printJob = nil
                guard ownScope else { keepNote = nil; return }
                switch outcome {
                case .sent: keepNote = .init(text: "Sent to the printer. Collect the page and keep it somewhere safe.", good: true)
                case .cancelled: keepNote = .init(text: "Not printed.", good: false)
                case .failed: keepNote = .init(text: "The print sheet couldn't open. Nothing was printed.", good: false)
                }
            }
            if printToken == token { printJob = job }
        }
    }

    /// Closes this panel's print sheet and releases its text, even when the system never answers.
    private func endPrint() {
        if let printJob { ProtectedPrint.end(printJob) }
        printJob = nil
        printToken = nil
    }

    private func endKeeping() {
        asking = nil
        exportRequest = nil
        endPrint()
    }
}

private enum RecoveryCodesKeep: Identifiable {
    case file, print
    var id: Self { self }

    var title: String { self == .file ? "Save the codes to Files?" : "Print the codes?" }
    var confirm: String { self == .file ? "Choose where to save" : "Choose a printer" }
    var message: String {
        switch self {
        case .file: "The file holds every code in plain text, and anyone with it can get past your second step. Save it somewhere only you can reach, like an encrypted drive, and delete copies you don't need."
        case .print: "Anyone holding the page can get past your second step. Use a printer you trust, collect the page right away and keep it somewhere safe."
        }
    }
}

private struct RecoveryCodesNote: Equatable {
    let text: String
    let good: Bool
}

/// The same sheet the dashboard downloads and prints.
private enum RecoveryCodesSheet {
    static func text(_ codes: [String], account: String) -> String {
        let day = Date.now.formatted(.iso8601.year().month().day())
        var lines = ["Two-factor recovery codes"]
        if !account.isEmpty { lines.append("Account: \(account)") }
        lines += ["Made: \(day)", "",
                  "Each code signs you in once if you lose your authenticator.",
                  "Keep this somewhere safe, such as a password manager.", ""]
        lines += codes.map { "  \($0)" }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}

// MARK: - QR

/// A crisp QR code drawn on device; the URI never leaves the app.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let image = Self.render(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .resizable()
                .scaledToFit()
                .foregroundStyle(WTheme.inkTertiary)
        }
    }

    private static func render(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
