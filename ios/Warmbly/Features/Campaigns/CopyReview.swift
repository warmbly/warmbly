import SwiftUI

// Native web ContentScore.tsx: free warmlint on a debounce, paid AI only on a confirmed tap; both advisory, never blocking or writing.

// MARK: - Input

/// Exactly the subject and bodies a review reads, with a key that changes when any of them does.
struct CopyReviewInput: Equatable {
    var subject: String
    var bodyHTML: String
    var bodyPlain: String

    /// The stored plain text, else the HTML's reading as the web derives it; `subjectSent` false (threaded reply) reads the body only.
    @MainActor
    static func effective(_ data: WorkspaceDocument, subjectSent: Bool = true) -> CopyReviewInput {
        let html = data.text("body_html")
        let stored = data.text("body_plain")
        let plain = stored.trimmedField.isEmpty && !html.trimmedField.isEmpty ? EmailPlainText.outreach(html: html) : stored
        return CopyReviewInput(subject: subjectSent ? data.text("subject") : "", bodyHTML: html, bodyPlain: plain)
    }

    var key: String { [subject, bodyHTML, bodyPlain].joined(separator: "\u{0}") }
    var isEmpty: Bool { subject.trimmedField.isEmpty && bodyPlain.trimmedField.isEmpty && bodyHTML.trimmedField.isEmpty }
    /// `analyzeMaxLen` in internal/api/handler/template_analyze.go, counted the way Go's `len` counts.
    var analyzable: Bool { subject.utf8.count + bodyHTML.utf8.count + bodyPlain.utf8.count <= 60_000 }

    var body: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let doc: WorkspaceDocument = ["subject": .string(subject), "body_html": .string(bodyHTML), "body_plain": .string(bodyPlain)]
        return try? encoder.encode(doc)
    }
}

// MARK: - Results

enum CopyField: String {
    case subject, body
    var label: String { self == .subject ? "Subject" : "Body" }
}

enum CopySeverity: String {
    case high, warn, info

    init(_ raw: String) { self = CopySeverity(rawValue: raw) ?? .warn }

    var words: String {
        switch self {
        case .high: "High risk"
        case .warn: "Worth fixing"
        case .info: "Note"
        }
    }

    var symbol: String {
        switch self {
        case .high: "exclamationmark.octagon.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .high: WTheme.negative
        case .warn: WTheme.warning
        case .info: WTheme.info
        }
    }
}

struct CopySpan: Hashable {
    var field: CopyField?
    var text: String
    var line: Int?
    var excerpt: String

    init(_ doc: WorkspaceDocument) {
        field = CopyField(rawValue: doc.text("field"))
        text = doc.text("text")
        line = Int(doc.text("line"))
        excerpt = doc.text("excerpt")
    }
}

struct CopyRuleIssue: Hashable {
    var severity: CopySeverity
    var code: String
    var message: String
    var field: CopyField?
    var spans: [CopySpan]
    var suggestion: String

    init(_ doc: WorkspaceDocument) {
        severity = CopySeverity(doc.text("severity"))
        code = doc.text("code")
        message = doc.text("message")
        field = CopyField(rawValue: doc.text("field"))
        spans = doc.rows("spans").map(CopySpan.init)
        suggestion = doc.text("suggestion")
    }

    /// An issue with no single field but fragments in both halves is in both.
    var place: String? {
        if let field { return field.label }
        return Set(spans.compactMap(\.field)).count > 1 ? "Subject and body" : nil
    }
}

struct CopyRules: Equatable {
    var score: Int
    var issues: [CopyRuleIssue]

    init?(_ doc: WorkspaceDocument) {
        guard let value = Double(doc.text("score")) else { return nil }
        score = Int(value.rounded())
        issues = doc.rows("issues").map(CopyRuleIssue.init)
    }
}

struct CopyFinding: Hashable {
    var severity: CopySeverity
    var field: CopyField?
    var text: String
    var line: Int?
    var excerpt: String
    var issue: String
    var suggestion: String
    var category: String

    init(_ doc: WorkspaceDocument) {
        severity = CopySeverity(doc.text("severity"))
        field = CopyField(rawValue: doc.text("field"))
        text = doc.text("text")
        line = Int(doc.text("line"))
        excerpt = doc.text("excerpt")
        issue = doc.text("issue")
        suggestion = doc.text("suggestion")
        category = doc.text("category")
    }
}

/// TypeSafe's reading of the copy; thresholds mirror internal/app/copyjudge.
struct CopyJudgment: Equatable {
    var readsAs: Double
    var personalization: Double
    var ask: String
    var spamClaim: Double
    var confidence: Double
    var model: String

    init?(_ doc: WorkspaceDocument) {
        guard !doc.isEmpty, let reads = Double(doc.text("reads_as")) else { return nil }
        readsAs = reads
        personalization = Double(doc.text("personalization")) ?? 0
        ask = doc.text("ask")
        spamClaim = Double(doc.text("spam_claim")) ?? 0
        confidence = Double(doc.text("confidence")) ?? 0
        model = doc.text("model")
    }

    var unsure: Bool { confidence < 0.7 }
    var claims: Bool { spamClaim >= 0.7 }
    var readsAsBulk: Bool { (readsAs >= 0.75 && confidence >= 0.7) || claims }

    var readsAsWords: (String, Color) {
        if readsAs < 1.0 / 3 { return ("Personal note", WTheme.positive) }
        if readsAs < 2.0 / 3 { return ("Somewhere between", WTheme.warning) }
        return ("Bulk mail", WTheme.negative)
    }

    var personalWords: (String, Color) {
        personalization < 0.5 ? ("Written for this reader", WTheme.positive) : ("Could be sent to anyone", WTheme.warning)
    }

    var askWords: (String, Color) {
        switch ask {
        case "one_clear_ask": ("One clear ask", WTheme.positive)
        case "several_asks": ("Several asks", WTheme.warning)
        default: ("No ask", WTheme.warning)
        }
    }
}

struct CopyAnalysis: Equatable {
    var score: Int
    var verdict: String
    var findings: [CopyFinding]
    var suggestedSubject: String
    var improvements: [String]
    var rules: CopyRules?
    var judgment: CopyJudgment?
    var model: String
    var tokens: Int
    var chargedUSD: Double?
    var balanceUSD: Double?

    init?(_ doc: WorkspaceDocument) {
        guard let value = Double(doc.text("score")) else { return nil }
        score = Int(value.rounded())
        verdict = doc.text("verdict")
        findings = doc.rows("findings").map(CopyFinding.init)
        suggestedSubject = doc.text("suggested_subject").trimmedField
        improvements = doc.strings("improvements")
        rules = CopyRules(doc.object("rules"))
        judgment = CopyJudgment(doc.object("judgment"))
        model = doc.text("model")
        tokens = doc.int("tokens_used")
        chargedUSD = Double(doc.text("charged_usd"))
        balanceUSD = Double(doc.text("balance_usd"))
    }
}

// MARK: - State

/// One review's results, each tagged with the exact copy and owner it was read from.
@MainActor
@Observable
final class CopyReviewModel {
    struct Scored<T: Equatable>: Equatable {
        var key: String
        var value: T
    }

    var rules: Scored<CopyRules>?
    var rulesFailed: String?
    var rulesBusy = false
    var analysis: Scored<CopyAnalysis>?
    var previousAIScore: Int?
    var aiUnavailable = false
    /// The copy on screen now, readable from a run that started on an earlier draft.
    @ObservationIgnored var latestKey = ""
    @ObservationIgnored private var owner = ""

    /// A different member, workspace or server sees nothing scored for someone else.
    func adopt(owner next: String) {
        guard next != owner else { return }
        owner = next
        rules = nil
        rulesFailed = nil
        rulesBusy = false
        analysis = nil
        previousAIScore = nil
        aiUnavailable = false
    }

    var currentOwner: String { owner }
}

// MARK: - View

/// Content check for a step, variant, personalized email or reply template; nil `applySubject` where the subject is fixed.
struct CopyReviewSection: View {
    @Environment(AppEnvironment.self) private var env
    let input: CopyReviewInput
    var applySubject: ((String) -> Void)?
    /// Why a suggested subject cannot be applied here, shown instead of the button.
    var subjectNote: String?
    @State private var model = CopyReviewModel()
    @State private var action = WorkspaceAction()
    @State private var confirmAnalyze = false
    @State private var confirmSubject: String?
    /// The paid request that may have run, kept across copy edits, owner changes and screen rebuilds.
    private let run = CampaignAIRun.at(.copyAnalysis)
    private static let analyzePath = "templates/analyze"

    /// Restricted members never reach /templates, and the AI half spends, so it takes an acting AI role.
    private var canScore: Bool { !env.session.restricted && env.session.can(.viewCampaigns) }
    private var canAnalyze: Bool { canScore && env.session.canAct(.useAI) }
    private var ownerKey: String {
        "\(env.session.user?.id ?? "")|\(env.session.currentOrgID ?? "")|\(APIClient.originKey())"
    }

    private var currentRules: CopyRules? {
        guard let rules = model.rules, rules.key == input.key else { return nil }
        return rules.value
    }

    private var stale: Bool { model.analysis.map { $0.key != input.key } ?? false }

    /// The exact bytes an analysis of the copy on screen sends.
    private var analyzeBody: Data? {
        CampaignAIRun.encoded(["subject": .string(input.subject), "body_html": .string(input.bodyHTML), "body_plain": .string(input.bodyPlain)])
    }

    private var kept: CampaignAIRun.Standing? {
        run.standing(for: env.session.workspaceOwner, path: Self.analyzePath, body: analyzeBody)
    }

    var body: some View {
        if canScore {
            Section {
                rulesBody
            } header: {
                Text("Content check")
            } footer: {
                Text("An advisory read on wording, links and formatting. It never blocks saving or sending, and no score predicts where mail lands.")
            }
            .task(id: "\(ownerKey)\u{1}\(input.key)") { await scoreRules() }
            .onChange(of: input.key, initial: true) { _, key in model.latestKey = key }
            .onChange(of: ownerKey, initial: true) { _, next in
                if model.currentOwner != next { action.abandon() }
                model.adopt(owner: next)
            }
            if canAnalyze || model.analysis != nil {
                Section {
                    aiBody
                } header: {
                    Text("AI analysis")
                }
                .workspaceAction(action)
                .confirmationDialog("Analyze this copy with AI?", isPresented: $confirmAnalyze, titleVisibility: .visible) {
                    Button("Analyze") { analyze() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(WorkspaceAICost.confirm(env.session.aiMetered, "this uses the workspace's AI balance, by usage.") + " The result is advice on the copy, not a promise about delivery.")
                }
                .confirmationDialog("Replace the subject?", isPresented: Binding(
                    get: { confirmSubject != nil }, set: { if !$0 { confirmSubject = nil } }
                ), titleVisibility: .visible) {
                    Button("Use suggested subject") {
                        if let confirmSubject { applySubject?(confirmSubject) }
                        confirmSubject = nil
                    }
                    Button("Keep mine", role: .cancel) { confirmSubject = nil }
                } message: {
                    Text("Your subject has fields, variations or AI blocks. The suggestion replaces all of it. Nothing is saved until you save the draft.")
                }
            }
        }
    }

    // MARK: Rules

    @ViewBuilder private var rulesBody: some View {
        if input.isEmpty {
            Text("Write a subject or body to check it.").foregroundStyle(WTheme.inkSecondary)
        } else if let rules = currentRules {
            CopyScoreRow(title: "Rules score", score: rules.score)
            if rules.issues.isEmpty {
                Label("No content issues found.", systemImage: "checkmark.shield").foregroundStyle(WTheme.positive)
            } else {
                ForEach(Array(rules.issues.enumerated()), id: \.offset) { _, issue in
                    CopyIssueRow(issue: issue)
                }
            }
        } else if model.rulesFailed == input.key {
            Label("Couldn't score this copy.", systemImage: "exclamationmark.circle").foregroundStyle(WTheme.negative)
            Button("Try again", systemImage: "arrow.clockwise") { Task { await scoreRules(debounce: false) } }
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking the copy…").foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    private func scoreRules(debounce: Bool = true) async {
        guard canScore, !input.isEmpty, let body = input.body else { return }
        let key = input.key
        let owner = ownerKey
        if debounce {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
        }
        model.rulesBusy = true
        defer { if model.currentOwner == owner { model.rulesBusy = false } }
        do {
            let value: WorkspaceValue = try await env.api.request(.post, "templates/score", bodyData: body)
            guard !Task.isCancelled, model.currentOwner == owner, let rules = CopyRules(value.record) else { return }
            model.rules = .init(key: key, value: rules)
            if model.rulesFailed == key { model.rulesFailed = nil }
        } catch {
            guard !Task.isCancelled, model.currentOwner == owner else { return }
            model.rulesFailed = key
        }
    }

    // MARK: AI

    @ViewBuilder private var aiBody: some View {
        if let scored = model.analysis {
            analysisBody(scored.value)
        }
        if let kept {
            if canAnalyze {
                CampaignAIUncertainNote(run: run, standing: kept, noun: "analysis") { analyze($0) }
                    .disabled(action.busy || input.isEmpty || !input.analyzable)
                if action.busy {
                    HStack(spacing: 8) { ProgressView(); Text("Reading the copy…").foregroundStyle(WTheme.inkSecondary) }
                }
            } else {
                Label("An earlier AI analysis didn’t come back and may have finished.", systemImage: "questionmark.circle.fill")
                    .foregroundStyle(WTheme.warning)
            }
        } else if model.aiUnavailable {
            Text("AI analysis is not configured on this server.").foregroundStyle(WTheme.inkSecondary)
        } else if canAnalyze {
            if !input.analyzable {
                Text("This copy is over 60,000 bytes, which is more than an AI analysis reads. Shorten it to analyze.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            Button(model.analysis == nil ? "Analyze with AI" : "Analyze again", systemImage: "sparkles") { confirmAnalyze = true }
                .disabled(input.isEmpty || !input.analyzable || action.busy)
            if action.busy {
                HStack(spacing: 8) { ProgressView(); Text("Reading the copy…").foregroundStyle(WTheme.inkSecondary) }
            }
            if model.analysis == nil {
                Text(WorkspaceAICost.join("Names the words and sentences that hurt deliverability, in the subject and in the body.", WorkspaceAICost.charge(env.session.aiMetered, "each run uses the workspace's AI balance.")))
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
    }

    @ViewBuilder private func analysisBody(_ analysis: CopyAnalysis) -> some View {
        if stale {
            Label("You’ve edited the copy since this analysis. It describes the earlier version.", systemImage: "clock.arrow.circlepath")
                .font(.subheadline).foregroundStyle(WTheme.info)
        }
        CopyScoreRow(title: "AI score", score: analysis.score)
        if let previous = model.previousAIScore {
            let diff = analysis.score - previous
            Text(diff == 0 ? "No change since the previous analysis." : "\(diff > 0 ? "+" : "")\(diff) since the previous analysis")
                .font(.footnote)
                .foregroundStyle(diff > 0 ? WTheme.positive : diff < 0 ? WTheme.negative : WTheme.inkSecondary)
        }
        if !analysis.verdict.isEmpty { Text(analysis.verdict).foregroundStyle(WTheme.inkSecondary) }
        if let judgment = analysis.judgment { CopyJudgmentRows(judgment: judgment) }
        if analysis.findings.isEmpty {
            if !(analysis.judgment?.readsAsBulk ?? false) {
                Label("Nothing in this copy stood out as spammy.", systemImage: "checkmark.shield").foregroundStyle(WTheme.positive)
            }
        } else {
            ForEach(Array(analysis.findings.enumerated()), id: \.offset) { _, finding in
                CopyFindingRow(finding: finding)
            }
        }
        if !analysis.suggestedSubject.isEmpty, analysis.suggestedSubject != input.subject.trimmedField {
            VStack(alignment: .leading, spacing: 6) {
                Text("Suggested subject").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                Text(analysis.suggestedSubject).textSelection(.enabled)
                if let applySubject, !stale {
                    Button("Use this subject", systemImage: "wand.and.stars") {
                        let current = input.subject
                        if current.contains("{") || current.contains("[[ai:") {
                            confirmSubject = analysis.suggestedSubject
                        } else {
                            applySubject(analysis.suggestedSubject)
                        }
                    }
                    .buttonStyle(.borderless)
                } else if let subjectNote {
                    Text(subjectNote).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
        }
        if !analysis.improvements.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Also worth doing").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                ForEach(Array(analysis.improvements.enumerated()), id: \.offset) { _, tip in
                    Label(tip, systemImage: "circle.fill").labelStyle(CopyBulletStyle())
                }
            }
        }
        Text(usage(analysis)).font(.footnote).foregroundStyle(WTheme.inkTertiary)
    }

    private func usage(_ analysis: CopyAnalysis) -> String {
        var parts: [String] = []
        if !analysis.model.isEmpty { parts.append(analysis.model) }
        if analysis.tokens > 0 { parts.append("\(analysis.tokens.formatted()) tokens") }
        parts += WorkspaceAICost.reported(env.session.aiMetered, charged: analysis.chargedUSD, balance: analysis.balanceUSD)
        return parts.joined(separator: " · ")
    }

    /// Runs the paid pass for the copy on screen in this context; `choice` is a confirmed new run, or a retry or restart of its kept key.
    private func analyze(_ choice: CampaignAIRun.Choice = .fresh) {
        guard canAnalyze, !input.isEmpty, input.analyzable, let body = analyzeBody else { return }
        let copy = input
        let owner = ownerKey
        let api = env.api
        let model = model
        let run = run
        let metered = env.session.aiMetered
        let dispatch = CampaignAIRun.Dispatch(choice)
        action.run({
            let value: WorkspaceValue
            do {
                guard let answered = try await run.send(api, Self.analyzePath, body: body, dispatch: dispatch, timeout: 90) else { return }
                value = answered
            } catch let failure as APIError where failure.code == "ai_not_configured" {
                if model.currentOwner == owner { model.aiUnavailable = true }
                return
            }
            guard model.currentOwner == owner else { return }
            guard let result = CopyAnalysis(value.record) else { throw CampaignAIRun.unreadable("analysis", metered: metered) }
            model.previousAIScore = model.analysis?.value.score
            model.analysis = .init(key: copy.key, value: result)
            // One request scored both passes; its rules half is adopted only for the copy still on screen.
            if let rules = result.rules, copy.key == model.latestKey {
                model.rules = .init(key: copy.key, value: rules)
            }
        }, in: env.session.currentOrgID, announce: false)
    }
}

// MARK: - Rows

private struct CopyBulletStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.font(.system(size: 4)).foregroundStyle(WTheme.inkTertiary)
            configuration.title.font(.subheadline).foregroundStyle(WTheme.inkSecondary)
        }
    }
}

struct CopyScoreRow: View {
    let title: String
    let score: Int

    private var band: (String, Color) {
        if score >= 80 { return ("Looks good", WTheme.positive) }
        if score >= 50 { return ("Could improve", WTheme.warning) }
        return ("Needs work", WTheme.negative)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).foregroundStyle(WTheme.inkSecondary)
                Spacer()
                Text("\(score)").font(.title2.weight(.light).monospacedDigit()).foregroundStyle(band.1)
                Text("/ 100").font(.caption).foregroundStyle(WTheme.inkTertiary)
            }
            ProgressView(value: Double(min(max(score, 0), 100)), total: 100).tint(band.1)
            Text(band.0).font(.footnote.weight(.medium)).foregroundStyle(band.1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(score) out of 100, \(band.0)")
    }
}

/// Where the problem is: which box, and which line of the body.
private struct CopyPlace: View {
    let place: String?
    var line: Int?
    var field: CopyField?

    var body: some View {
        if let place {
            let lineText = field == .body && (line ?? 0) > 1 ? " · line \(line ?? 0)" : ""
            Text(place.uppercased() + lineText.uppercased())
                .font(.system(size: 10, weight: .semibold)).tracking(0.8)
                .foregroundStyle(WTheme.inkSecondary)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(WTheme.fill, in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

private struct CopyQuote: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.monospaced())
            .foregroundStyle(WTheme.ink)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 4))
            .textSelection(.enabled)
    }
}

private struct CopySeverityTag: View {
    let severity: CopySeverity
    var body: some View {
        Label(severity.words, systemImage: severity.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(severity.color)
    }
}

private struct CopyIssueRow: View {
    let issue: CopyRuleIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                CopySeverityTag(severity: issue.severity)
                CopyPlace(place: issue.place, line: issue.spans.first?.line, field: issue.field ?? issue.spans.first?.field)
                Spacer(minLength: 0)
            }
            Text(issue.message).font(.subheadline)
            if !issue.spans.isEmpty {
                let mixed = Set(issue.spans.compactMap(\.field)).count > 1
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(Array(issue.spans.enumerated()), id: \.offset) { _, span in
                            if mixed, let field = span.field {
                                Text(field.label).font(.caption2).foregroundStyle(WTheme.inkTertiary)
                            }
                            CopyQuote(text: span.text)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            if let first = issue.spans.first, !first.excerpt.isEmpty, first.excerpt != first.text {
                Text(first.excerpt).font(.footnote).italic().foregroundStyle(WTheme.inkTertiary).lineLimit(2)
            }
            if !issue.suggestion.isEmpty {
                Text(issue.suggestion).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            if !issue.code.isEmpty {
                Text(issue.code).font(.caption2.monospaced()).foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct CopyFindingRow: View {
    let finding: CopyFinding

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                CopySeverityTag(severity: finding.severity)
                CopyPlace(place: finding.field?.label, line: finding.line, field: finding.field)
                if !finding.category.isEmpty {
                    Text(finding.category).font(.caption2).foregroundStyle(WTheme.inkTertiary)
                }
                Spacer(minLength: 0)
            }
            if !finding.text.isEmpty { CopyQuote(text: finding.text) }
            if !finding.excerpt.isEmpty, finding.excerpt != finding.text {
                Text(finding.excerpt).font(.footnote).italic().foregroundStyle(WTheme.inkTertiary).lineLimit(2)
            }
            Text(finding.issue).font(.subheadline)
            if !finding.suggestion.isEmpty {
                Text("Try: \(finding.suggestion)").font(.footnote).foregroundStyle(WTheme.positive)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct CopyJudgmentRows: View {
    let judgment: CopyJudgment

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Reads as").font(.caption.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                Spacer()
                Text("Confidence \(Int((judgment.confidence * 100).rounded()))%\(judgment.unsure ? ", low" : "")")
                    .font(.caption).foregroundStyle(WTheme.inkTertiary)
            }
            row("To the reader", judgment.readsAsWords, value: judgment.readsAs)
            row("Personalization", judgment.personalWords, value: judgment.personalization)
            row("Ask", judgment.askWords, value: nil)
            if judgment.claims {
                Label("Makes a claim a spam filter would object to.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(WTheme.negative)
            }
        }
    }

    private func row(_ name: String, _ words: (String, Color), value: Double?) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.footnote).foregroundStyle(WTheme.inkSecondary).frame(width: 110, alignment: .leading)
            if let value {
                ProgressView(value: min(max(value, 0), 1)).tint(words.1)
            } else {
                Spacer()
            }
            Text(words.0).font(.footnote.weight(.medium)).foregroundStyle(words.1)
        }
        .accessibilityElement(children: .combine)
    }
}
