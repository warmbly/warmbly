import SwiftUI
import UIKit

/// A local run-through of the draft. It never submits, records views or loads a visitor's page.
struct HostedFormPreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    let draft: WorkspaceDocument
    let assets: FormAssets
    var captcha = false
    var redirectActive: Bool?
    @State private var screen = 0
    @State private var answers: WorkspaceDocument = [:]
    @State private var errors: [String: String] = [:]
    @State private var finished = false
    @State private var device: Device = .fit
    @State private var forward = true

    enum Device: String, CaseIterable, Identifiable {
        case phone, tablet, fit
        var id: String { rawValue }
        var label: String { self == .fit ? "This screen" : rawValue.workspaceLabel }
        var width: CGFloat? { self == .phone ? 390 : self == .tablet ? 820 : nil }
    }

    private var look: FormLook { FormLook(draft.object("design")) }
    private var screens: [FormPaging.Page] { FormPaging.screens(draft.rows("fields"), focus: look.focus) }
    private var current: FormPaging.Page { screens.indices.contains(screen) ? screens[screen] : .init(title: "", fields: []) }
    private var isLast: Bool { screen >= screens.count - 1 }
    private var compact: Bool { sizeClass == .compact || device == .phone }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    FormSurface(look: look, assets: assets, compact: compact) {
                        if finished { completion } else { form }
                    }
                    .id("top")
                    .frame(maxWidth: device.width ?? .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: device == .fit ? 0 : 20))
                    .padding(device == .fit ? 0 : 16)
                    .frame(maxWidth: .infinity)
                }
                .background(WTheme.surface)
                .onChange(of: screen) { withAnimation { proxy.scrollTo("top", anchor: .top) } }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Start over", systemImage: "arrow.counterclockwise", action: restart)
                        if sizeClass == .regular {
                            Picker("Width", selection: $device) {
                                ForEach(Device.allCases) { Text($0.label).tag($0) }
                            }
                        }
                    } label: { Label("Preview options", systemImage: "ellipsis.circle") }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Label("Answers stay on this device. Nothing is submitted or counted.", systemImage: "lock")
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder private var form: some View {
        if look.showProgress && screens.count > 1 {
            ProgressView(value: Double(screen + 1), total: Double(screens.count))
                .tint(look.accent)
                .accessibilityLabel("Step \(screen + 1) of \(screens.count)")
        }
        if !look.focus, !current.title.isEmpty {
            Text(current.title).font(look.font(17, .semibold, relativeTo: .headline)).accessibilityAddTraits(.isHeader)
        }
        let shown = current.fields.filter { FormBlockKind(field: $0) != .hidden }
        if shown.isEmpty {
            Text("Nothing on this page yet").foregroundStyle(look.placeholder).frame(maxWidth: .infinity, minHeight: 80)
        }
        Group {
            ForEach(Array(FormPaging.rows(shown).enumerated()), id: \.offset) { _, row in
                FormRowLayout(gap: look.gap) {
                    ForEach(row, id: \.recordID) { field in
                        FormBlockView(field: field, look: look, answer: answer(field.recordID), error: errors[field.recordID])
                    }
                }
            }
        }
        .id(screen)
        .transition(.asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                                removal: .opacity))
        if isLast && captcha {
            Label("Spam protection challenge appears here", systemImage: "checkmark.shield")
                .font(.footnote).foregroundStyle(look.placeholder)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .overlay(RoundedRectangle(cornerRadius: look.inputRadius).strokeBorder(look.inputBorder, style: .init(lineWidth: 1, dash: [4, 3])))
        }
        HStack {
            if screen > 0 {
                Button("Back") { go(-1) }.foregroundStyle(look.text).frame(minHeight: 44)
            }
            if screen > 0 || !isLast { Spacer() }
            FormSubmitButton(look: look, title: isLast ? nil : "Next") { advance() }
        }
        .frame(maxWidth: .infinity, alignment: look.centered ? .center : .leading)
    }

    @ViewBuilder private var completion: some View {
        let redirect = draft.text("redirect_url").trimmedField
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(look.accent).accessibilityHidden(true)
            if !redirect.isEmpty && redirectActive != false {
                Text("Visitors are sent to").font(look.font(15))
                Text(redirect).font(.footnote.monospaced()).textSelection(.enabled)
            } else {
                Text(draft.text("success_message", "Thanks! Your submission has been received."))
                    .font(look.font(17, .medium, relativeTo: .headline))
                    .multilineTextAlignment(.center)
                if !redirect.isEmpty {
                    Text("The redirect is not on one of this workspace's domains, so visitors see this message instead.")
                        .font(.footnote).foregroundStyle(look.placeholder).multilineTextAlignment(.center)
                }
            }
            Button("Preview again", action: restart).foregroundStyle(look.accent).frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private func answer(_ id: String) -> Binding<WorkspaceValue?> {
        Binding(get: { answers[id] }, set: { value in
            answers[id] = value
            errors[id] = nil
        })
    }

    private func advance() {
        var found: [String: String] = [:]
        for field in current.fields where FormBlockKind(field: field).isVisibleInput {
            if let issue = FormValidation.answerIssue(field, answers[field.recordID]) { found[field.recordID] = issue }
        }
        errors = found
        if let first = found.values.first {
            UIAccessibility.post(notification: .announcement, argument: first)
            return
        }
        if isLast {
            withAnimation { finished = true }
        } else {
            go(1)
        }
    }

    private func go(_ delta: Int) {
        forward = delta > 0
        withAnimation(.snappy) { screen = min(max(screen + delta, 0), max(screens.count - 1, 0)) }
    }

    private func restart() {
        answers = [:]
        errors = [:]
        finished = false
        screen = 0
    }
}
