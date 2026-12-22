import SwiftUI

// Shared template pieces; `internal/app/template/service.go` fills `{{.Key}}` from a flat map only: no pipes, defaults or sender fields.

// MARK: - Variables

enum TemplateVariables {
    /// The contact fields every reply renders, as the web template editor lists them.
    static let contact: [EmailEditorInsertion] = CampaignVariables.contact

    private static let contactKeys: Set<String> = ["firstname", "lastname", "email", "company", "phone"]

    /// Contact fields, then this workspace's custom fields, as plain `{{.Key}}` tokens.
    static func insertions(custom: [String]) -> [EmailEditorInsertion] {
        let fields = custom.filter { !CampaignVariables.shadowed($0) && !$0.contains("}") && !$0.contains("{") }
            .map { EmailEditorInsertion($0, token: "{{.\($0)}}") }
        return contact + fields
    }

    /// Every `{{...}}` in the text, in first-use order, with its inner text trimmed.
    static func tokens(in text: String) -> [String] {
        var seen: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            let inner = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if !seen.contains(inner) { seen.append(inner) }
            rest = rest[close.upperBound...]
        }
        return seen
    }

    /// The field keys the renderer fills, in first-use order.
    static func keys(in text: String) -> [String] {
        tokens(in: text).compactMap { $0.hasPrefix(".") ? String($0.dropFirst()) : nil }.filter { !$0.isEmpty }
    }

    /// One thing in the copy that will not fill in the way it reads.
    struct Issue: Identifiable, Hashable {
        let token: String
        let message: String
        var id: String { token }
    }

    /// Tokens the renderer leaves empty or ignores; `custom` is nil while unknown so a real custom field is never flagged.
    static func issues(in text: String, custom: [String]?) -> [Issue] {
        let known = custom.map { Set(contactKeys).union($0.map { $0.lowercased() }) }
        return tokens(in: text).compactMap { inner in
            guard inner.hasPrefix(".") else {
                let suggestion = suggestedKey(inner).map { " Write {{.\($0)}} instead." } ?? ""
                return Issue(token: "{{\(inner)}}", message: "Templates only fill fields written with a dot, so this stays as typed.\(suggestion)")
            }
            let key = String(inner.dropFirst())
            if key.contains("|") || key.contains(" ") {
                return Issue(token: "{{\(inner)}}", message: "Reply templates take a plain field name. Fallbacks and functions render as nothing.")
            }
            if key.hasPrefix("Sender.") || key == "UnsubscribeLink" {
                return Issue(token: "{{\(inner)}}", message: "Sender and unsubscribe fields belong to campaign steps. In a reply template they render as nothing.")
            }
            if let known, !known.contains(key.lowercased()) {
                return Issue(token: "{{\(inner)}}", message: "No contact field is called \(key) in this workspace, so it renders as nothing.")
            }
            return nil
        }
    }

    private static func suggestedKey(_ inner: String) -> String? {
        switch inner.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "") {
        case "firstname": "FirstName"
        case "lastname": "LastName"
        case "email": "Email"
        case "company": "Company"
        case "phone": "Phone"
        default: nil
        }
    }

    /// The server's substitution for a local preview: each `{{.Key}}` once, left to right, unknown keys empty, HTML-escaped values.
    static func render(_ text: String, values: [String: String], html: Bool) -> String {
        var output = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{."), let close = rest[open.lowerBound...].range(of: "}}") {
            let key = String(rest[open.upperBound..<close.lowerBound])
            var value = values[key] ?? ""
            if html {
                value = value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&#34;")
                    .replacingOccurrences(of: "'", with: "&#39;")
            }
            output += String(rest[..<open.lowerBound])
            output += value
            rest = rest[close.upperBound...]
        }
        return output + String(rest)
    }

    /// Sample values for a local preview, the ones the web editor shows.
    static let samples: [String: String] = [
        "FirstName": "Alex", "LastName": "Rivera", "Email": "alex@acme.com", "Company": "Acme", "Phone": "+1 555-0100",
    ]
}

// MARK: - Starters

/// Starting points for a new template, the same set the web editor offers.
struct TemplateStarter: Identifiable, Hashable {
    let id: String
    let label: String
    let tag: String
    let summary: String
    let name: String
    let subject: String
    let body: String

    static let all: [TemplateStarter] = [
        .init(id: "cold-intro", label: "Cold intro", tag: "Sales", summary: "First touch, no prior context", name: "Cold intro · Product",
              subject: "Quick question, {{.FirstName}}",
              body: "Hi {{.FirstName}},\n\nI was reading up on what {{.Company}} is doing and figured this was worth a quick note. We help teams in your shape sort out [the problem you solve], usually without adding more tools to the stack.\n\nWorth a 15 minute call next week to see if it lines up? Happy to send a few times that work on my side.\n\nThanks,\n[your name]"),
        .init(id: "follow-up", label: "Follow up", tag: "Sales", summary: "Bump after 3 days of silence", name: "Follow-up · 3 days",
              subject: "Re: Quick question",
              body: "Hey {{.FirstName}},\n\nJust bumping this up in case it got buried earlier in the week. No worries if the timing is off, totally get it.\n\nStill happy to walk you through how we'd think about it if you can spare 15 minutes.\n\nThanks,\n[your name]"),
        .init(id: "soft-close", label: "Soft close", tag: "Sales", summary: "Last message in a sequence, no pressure", name: "Final follow-up · soft close",
              subject: "Should I close this out?",
              body: "Hi {{.FirstName}},\n\nHaven't heard back so I'll go ahead and stop poking. Not a problem, timing matters more than the pitch.\n\nIf something changes down the road, you know where to find me.\n\nAll the best,\n[your name]"),
        .init(id: "re-engage", label: "Re-engagement", tag: "Nurture", summary: "Reach out after a long quiet stretch", name: "Re-engagement · 30 days",
              subject: "Still on your radar?",
              body: "Hi {{.FirstName}},\n\nIt's been a while since we last spoke. A few things have shifted on our side that might change the picture for {{.Company}}.\n\nWant me to send a short note on what's new, or skip it for now?\n\nThanks,\n[your name]"),
        .init(id: "meeting-confirm", label: "Meeting confirm", tag: "Ops", summary: "Confirm a call that is already booked", name: "Meeting confirm",
              subject: "Looking forward to our chat",
              body: "Hi {{.FirstName}},\n\nJust confirming our call. The calendar invite is already in your inbox.\n\nIf anything comes up and you need to move it, just send a note and we'll find another slot.\n\nTalk soon,\n[your name]"),
        .init(id: "thanks-reply", label: "Thanks reply", tag: "Reply", summary: "Acknowledge a reply and ask one follow-up", name: "Thanks for the reply",
              subject: "Re: thanks",
              body: "Hi {{.FirstName}},\n\nThanks for getting back to me, appreciate it.\n\nQuick follow-up: [one specific question that unlocks the next step]. Once I have that I can put together something useful instead of generic.\n\nThanks,\n[your name]"),
        .init(id: "polite-no", label: "Polite no thanks", tag: "Reply", summary: "Close out a decline graciously", name: "Polite reply · no thanks",
              subject: "Re: thanks for letting me know",
              body: "Hi {{.FirstName}},\n\nNo problem at all, thanks for being upfront. If things change down the road, my inbox is open.\n\nAll the best,\n[your name]"),
        .init(id: "intro-ask", label: "Intro ask", tag: "Nurture", summary: "Ask for a referral inside their company", name: "Intro ask",
              subject: "Quick favor",
              body: "Hi {{.FirstName}},\n\nLong shot, but is there someone on your team who handles [topic]? I can keep it short and easy for them, just need a name and I'll take it from there.\n\nThanks either way,\n[your name]"),
    ]
}

// MARK: - Template helpers

extension EmailTemplate {
    /// The `{{.Field}}` names a template fills in, in first-use order.
    var mergeFields: [String] {
        let text = [subject, bodyPlain, bodyHTML].compactMap { $0 }.joined(separator: "\n")
        return TemplateVariables.keys(in: text)
    }

    /// The fields the editor and review read, as the API spells them.
    var document: WorkspaceDocument {
        ["name": .string(name), "subject": .string(subject ?? ""), "body_html": .string(bodyHTML ?? ""), "body_plain": .string(bodyPlain ?? "")]
    }

    /// Text with its `{{...}}` tokens tinted, so they read as fill-ins.
    static func tinted(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let regex = try? Regex(#"\{\{[^}]*\}\}"#) else { return result }
        for match in text.matches(of: regex) {
            if let range = Range(match.range, in: result) {
                result[range].foregroundColor = Tone.indigo.color
            }
        }
        return result
    }

    /// A merge field as words: `FirstName` and `first_name` both become "First name".
    static func fieldLabel(_ field: String) -> String {
        var words = ""
        for char in field {
            if char == "_" || char == "." {
                if !words.isEmpty { words.append(" ") }
            } else if char.isUppercase, !words.isEmpty, words.last != " " {
                words.append(" ")
                words.append(contentsOf: char.lowercased())
            } else {
                words.append(char)
            }
        }
        let lower = words.lowercased()
        return lower.prefix(1).uppercased() + lower.dropFirst()
    }
}

/// A short row of merge-field chips, with a "+N" for the rest.
struct MergeFieldChips: View {
    let fields: [String]
    var limit = 99

    var body: some View {
        HStack(spacing: 5) {
            ForEach(fields.prefix(limit), id: \.self) { field in
                Text(EmailTemplate.fieldLabel(field))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Tone.indigo.color)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Tone.indigo.background, in: Capsule())
            }
            if fields.count > limit {
                Text("+\(fields.count - limit)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
    }
}

/// A stable tone per template name, so its monogram keeps its color.
enum TemplateTone {
    static func of(_ name: String) -> Tone {
        let tones: [Tone] = [.sky, .indigo, .emerald, .orange, .amber, .rose]
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return tones[abs(sum) % tones.count]
    }
}

/// The variables a draft uses and anything in it that will not fill in.
struct TemplateVariableReview: View {
    let content: WorkspaceDocument
    let custom: [String]?

    var body: some View {
        let text = ["subject", "body_plain", "body_html"].map { content.text($0) }.joined(separator: "\n")
        let keys = TemplateVariables.keys(in: text)
        let issues = TemplateVariables.issues(in: text, custom: custom)
        Section {
            if keys.isEmpty {
                Text("No variables yet. Every reply sends this copy as written.")
                    .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            } else {
                ScrollView(.horizontal) { MergeFieldChips(fields: keys) }.scrollIndicators(.hidden)
            }
            ForEach(issues) { issue in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.token).font(.subheadline.monospaced()).foregroundStyle(WTheme.ink)
                        Text(issue.message).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.warning)
                }
            }
        } header: {
            Text("Variables")
        } footer: {
            Text("A contact without a value gets an empty space, so write sentences that still read without it.")
        }
    }
}

// MARK: - Preview

/// Subject and both bodies of a draft or stored copy, as a recipient sees them.
struct TemplatePreview: View {
    let content: WorkspaceDocument

    var body: some View {
        if !content.text("subject").isEmpty { Text(EmailTemplate.tinted(content.text("subject"))).font(.headline) }
        if !content.text("body_html").isEmpty {
            HTMLBodyView(html: content.text("body_html")).frame(minHeight: 260)
        }
        if !content.text("body_plain").isEmpty { Text(EmailTemplate.tinted(content.text("body_plain"))).textSelection(.enabled) }
    }
}

/// The web's copy checks: the free rules score and, on a confirmed tap, the paid AI read; nil `applySubject` (read-only) only allows copying.
struct ContentReview: View {
    let data: WorkspaceDocument
    var applySubject: ((String) -> Void)? = nil

    var body: some View {
        CopyReviewSection(input: .effective(data), applySubject: applySubject,
                          subjectNote: applySubject == nil ? "Open the template to edit it if you want this subject." : nil)
    }
}

// MARK: - HTML body

/// Template HTML as an inert preview (no scripts, remote content or links), scrolling inside the caller's frame.
struct HTMLBodyView: View {
    let html: String
    @State private var height: CGFloat = 0

    var body: some View {
        UniboxWebView(html: html, plain: nil, height: $height, isPreview: true,
                      options: MailBodyOptions(scrolls: true))
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
    }
}
