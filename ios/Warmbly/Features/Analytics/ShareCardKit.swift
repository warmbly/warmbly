import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Content

/// The web share card's ratios in layout points; the PNG renders at `ShareCardRenderer.scale`, so its pixels are twice these.
enum ShareCardAspect: String, CaseIterable, Identifiable, Sendable {
    case square = "1:1"
    case landscape = "3:2"
    case wide = "16:9"

    var id: String { rawValue }
    var label: String { rawValue }

    var size: CGSize {
        switch self {
        case .square: CGSize(width: 1080, height: 1080)
        case .landscape: CGSize(width: 1620, height: 1080)
        case .wide: CGSize(width: 1920, height: 1080)
        }
    }

    var suffix: String {
        switch self {
        case .square: "1x1"
        case .landscape: "3x2"
        case .wide: "16x9"
        }
    }

    var accessibilityName: String {
        switch self {
        case .square: "Square, 1 to 1"
        case .landscape: "Landscape, 3 to 2"
        case .wide: "Widescreen, 16 to 9"
        }
    }
}

/// One headline figure: a value that is never a stand-in, and what it is of.
struct ShareCardMetric: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case normal, muted, warning }

    var label: String
    var value: String
    var detail: String?
    var tone: Tone = .normal

    static let unknown = "—"
}

/// Sends per UTC day; nil is a day whose number did not come back, never a quiet day.
struct ShareCardSeries: Equatable, Sendable {
    var days: [Date]
    var values: [Int?]
    /// Why none of the daily numbers can be drawn; nil when the known ones can.
    var unavailable: String?

    init(days: [Date], values: [Int?], unavailable: String? = nil) {
        self.days = days
        // A negative count is not a count.
        self.values = values.map { $0.flatMap { $0 >= 0 ? $0 : nil } }
        self.unavailable = unavailable
    }

    var known: [Int] { unavailable == nil ? values.compactMap { $0 } : [] }
    var hasSends: Bool { known.contains { $0 > 0 } }
    var partial: Bool { unavailable == nil && values.contains(nil) }
    /// Every day came back and every one was zero.
    var quiet: Bool { unavailable == nil && !values.isEmpty && !values.contains(nil) && !hasSends }
    var peak: Int { known.max() ?? 0 }
    /// The days' sum, only when every day came back and it fits.
    var total: Int? { unavailable == nil && !values.contains(nil) ? known.checkedSum : nil }

    /// Leaves the days off when the total counted sends the days don't show, so a lost trend never reads as a quiet one.
    func checked(against sent: Int?) -> ShareCardSeries {
        guard unavailable == nil, let sent, sent > 0, !hasSends else { return self }
        var copy = self
        copy.unavailable = "Sends were counted, but their daily numbers didn't come back."
        return copy
    }

    /// What the chart area says instead of a line, or nil when there is a line to draw.
    var placeholder: String? {
        if let unavailable { return unavailable }
        if hasSends { return nil }
        if quiet { return "No sends on these days" }
        return known.isEmpty ? "Daily numbers unavailable" : "No sends on the days that came back"
    }

    /// The peak, saying when some days are missing from it.
    var peakLabel: String? {
        guard hasSends else { return nil }
        return partial ? "Highest reported day \(peak.formatted())" : "Peak \(peak.formatted()) a day"
    }
}

/// Everything drawn on a card; numbers are already formatted.
struct ShareCardContent: Equatable, Sendable {
    var eyebrow: String
    var title: String
    var metrics: [ShareCardMetric]
    var trend: ShareCardSeries
    var trendCaption: String
    var note: String?
    var fileStem: String

    var accessibilitySummary: String {
        let figures = metrics.map { metric in
            [metric.label, metric.value, metric.detail].compactMap { $0 }.joined(separator: " ")
        }
        let chart: String = if let placeholder = trend.placeholder {
            placeholder
        } else if let total = trend.total {
            "\(total.formatted()) sent across these days, peak \(trend.peak.formatted()) in a day"
        } else {
            "Some days' numbers didn't come back. \(trend.peakLabel ?? "")"
        }
        return ([eyebrow, title] + figures + [trendCaption, chart] + [note].compactMap { $0 }).joined(separator: ". ")
    }
}

/// A card's content plus the exact question it answers: member, workspace, role, sign-in, server, source, dates and filter.
struct ShareCardSnapshot: Equatable, Sendable {
    var content: ShareCardContent
    var binding: String
    /// When the numbers were read; printed on the card.
    var readAt: Date
}

/// Whether the screen's numbers can be put on a card right now, and why not when they can't.
enum ShareCardAvailability: Equatable, Sendable {
    case ready(ShareCardSnapshot)
    case unavailable(String)

    var snapshot: ShareCardSnapshot? {
        if case let .ready(snapshot) = self { return snapshot }
        return nil
    }
}

/// A sheet opened for one snapshot.
struct ShareCardRequest: Identifiable {
    let id = UUID()
    let snapshot: ShareCardSnapshot
}

// MARK: - Formatting

enum ShareCardFormat {
    static func count(_ value: Int?) -> String {
        validCount(value).map { $0.formatted() } ?? ShareCardMetric.unknown
    }

    /// A count the server could have meant: never negative.
    static func validCount(_ value: Int?) -> Int? {
        value.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// A percentage between 0 and 100 inclusive; anything else is not shown.
    static func validRate(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 && $0 <= 100 ? $0 : nil }
    }

    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + "%"
    }

    /// "Sep 1 – Sep 7, 2026" over UTC days.
    static func window(_ from: Date, _ to: Date) -> String {
        CampaignTrendWindow(from: from, to: to).label
    }

    /// A rate of all sends: no sends and a missing figure are said, never drawn as 0%.
    static func rate(_ label: String, _ rate: Double?, sent: Int?, detail: String?) -> ShareCardMetric {
        let rate = validRate(rate)
        guard let sent = validCount(sent) else { return ShareCardMetric(label: label, value: ShareCardMetric.unknown, detail: "unavailable", tone: .muted) }
        if sent == 0 { return ShareCardMetric(label: label, value: ShareCardMetric.unknown, detail: "no sends", tone: .muted) }
        guard let rate else { return ShareCardMetric(label: label, value: ShareCardMetric.unknown, detail: "unavailable", tone: .muted) }
        return ShareCardMetric(label: label, value: percent(rate), detail: detail)
    }

    /// `trackedRate` / `trackedUnit`: an older server sends no tracked count and its rate stands; none tracked is Not tracked.
    static func openRate(_ rate: Double?, tracked: Int?, sent: Int?) -> ShareCardMetric {
        let rate = validRate(rate)
        let tracked = validCount(tracked)
        guard let sent = validCount(sent) else { return ShareCardMetric(label: "Open rate", value: ShareCardMetric.unknown, detail: "unavailable", tone: .muted) }
        if sent == 0 { return ShareCardMetric(label: "Open rate", value: ShareCardMetric.unknown, detail: "no sends", tone: .muted) }
        if tracked == 0 { return ShareCardMetric(label: "Open rate", value: "Not tracked", detail: "tracking off", tone: .warning) }
        guard let rate else { return ShareCardMetric(label: "Open rate", value: ShareCardMetric.unknown, detail: "unavailable", tone: .muted) }
        let detail: String = if let tracked, tracked < sent { "of \(tracked.formatted()) tracked" } else { "after delivery" }
        return ShareCardMetric(label: "Open rate", value: percent(rate), detail: detail)
    }

    static func sent(_ value: Int?) -> ShareCardMetric {
        let value = validCount(value)
        return ShareCardMetric(label: "Sent", value: count(value), detail: value == nil ? "unavailable" : "emails",
                        tone: value == nil ? .muted : .normal)
    }

    /// Lowercase, hyphenated, no identifiers: only the source and the ratio name the file.
    static func fileName(_ stem: String, _ aspect: ShareCardAspect, brand: ShareCardBrand) -> String {
        let prefix = brand.fileSlug.map { "\($0)-" } ?? ""
        return "\(prefix)\(stem)-\(aspect.suffix).png"
    }
}

// MARK: - Brand

/// The deployment's brand from `GET auth/config`; absent fields render nothing, so a self-host card never carries another company's branding.
struct ShareCardBrand: Equatable, Sendable {
    var name: String?
    var websiteLabel: String?
    var tagline: String?

    static let neutral = ShareCardBrand()

    /// The deployment's brand, except in an agency client's workspace, whose own brand the app can't read.
    @MainActor
    func applying(_ session: SessionStore) -> ShareCardBrand {
        session.currentAgency == nil ? self : .neutral
    }

    var fileSlug: String? {
        guard let name else { return nil }
        let slug = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        return slug.isEmpty || slug.count > 24 ? nil : slug
    }
}

@MainActor
enum ShareCardBrandLoader {
    private struct Body: Decodable {
        struct Brand: Decodable {
            var name: String?
            var websiteLabel: String?
            enum CodingKeys: String, CodingKey {
                case name
                case websiteLabel = "website_label"
            }
        }

        var brand: Brand?
        var selfHosted: Bool?
        enum CodingKeys: String, CodingKey {
            case brand
            case selfHosted = "self_hosted"
        }
    }

    /// Per server for this launch only; nothing is written to disk.
    private static var cache: [String: ShareCardBrand] = [:]

    /// The deployment's public brand; the neutral fallback when it can't be read.
    static func load(_ api: APIClient) async -> ShareCardBrand {
        let origin = APIClient.originKey()
        if let cached = cache[origin] { return cached }
        guard let body: Body = try? await api.get("auth/config", authorized: false),
              APIClient.originKey() == origin else { return .neutral }
        let name = clean(body.brand?.name, limit: 40)
        let website = clean(body.brand?.websiteLabel, limit: 48)
        // The service's own line, only on its own hosted service.
        let tagline = body.selfHosted == false && name == "Warmbly" && website != nil ? "Cold email, warmed up." : nil
        let brand = ShareCardBrand(name: name, websiteLabel: website, tagline: tagline)
        cache[origin] = brand
        return brand
    }

    private static func clean(_ raw: String?, limit: Int) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.count <= limit, !text.contains(where: { $0.isNewline }) else { return nil }
        return text
    }
}

// MARK: - Canvas

/// The card as exported: a bright sky, one white panel, light whatever the device appearance.
struct ShareCardCanvas: View {
    let content: ShareCardContent
    let brand: ShareCardBrand
    let aspect: ShareCardAspect
    let readAt: Date

    private enum Ink {
        static let title = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255)
        static let body = Color(red: 51 / 255, green: 65 / 255, blue: 85 / 255)
        static let label = Color(red: 100 / 255, green: 116 / 255, blue: 139 / 255)
        static let rule = Color(red: 226 / 255, green: 232 / 255, blue: 240 / 255)
        static let baseline = Color(red: 148 / 255, green: 163 / 255, blue: 184 / 255)
        static let eyebrow = Color(red: 3 / 255, green: 105 / 255, blue: 161 / 255)
        static let line = Color(red: 2 / 255, green: 132 / 255, blue: 199 / 255)
        static let fill = Color(red: 14 / 255, green: 165 / 255, blue: 233 / 255)
        static let warning = Color(red: 180 / 255, green: 83 / 255, blue: 9 / 255)
        static let onSky = Color(red: 8 / 255, green: 47 / 255, blue: 73 / 255)
    }

    private var landscape: Bool { aspect != .square }
    private var pad: CGFloat { aspect == .wide ? 64 : aspect == .landscape ? 56 : 48 }
    private var titleSize: CGFloat { aspect == .wide ? 50 : aspect == .landscape ? 46 : 40 }
    private var valueSize: CGFloat { landscape ? 50 : 44 }

    var body: some View {
        ZStack {
            sky
            VStack(alignment: .leading, spacing: 0) {
                header
                panel.padding(.top, 24)
                footer
            }
            .padding(pad)
        }
        .frame(width: aspect.size.width, height: aspect.size.height)
        .environment(\.colorScheme, .light)
    }

    private var sky: some View {
        ZStack {
            RadialGradient(
                colors: [Color(red: 159 / 255, green: 224 / 255, blue: 251 / 255), Color(red: 116 / 255, green: 206 / 255, blue: 247 / 255),
                         Color(red: 78 / 255, green: 193 / 255, blue: 246 / 255), Color(red: 47 / 255, green: 182 / 255, blue: 242 / 255),
                         Color(red: 24 / 255, green: 171 / 255, blue: 237 / 255)],
                center: UnitPoint(x: 0.5, y: -0.12), startRadius: 0, endRadius: aspect.size.width * 1.1
            )
            LinearGradient(colors: [Color(red: 186 / 255, green: 230 / 255, blue: 253 / 255).opacity(0.4), .clear],
                           startPoint: .bottom, endPoint: UnitPoint(x: 0.5, y: 0.45))
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            if let name = brand.name {
                Text(name)
                    .font(.system(size: landscape ? 40 : 36, weight: .heavy, design: .rounded))
                    .foregroundStyle(Ink.onSky)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Spacer(minLength: 16)
            Text("Read " + readAt.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: TimeZone(identifier: "UTC") ?? .gmt)))
                .font(.system(size: 17, weight: .medium).monospacedDigit())
                .foregroundStyle(Ink.onSky.opacity(0.85))
                .lineLimit(1)
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(content.eyebrow.uppercased())
                .font(.system(size: 15, weight: .semibold))
                .tracking(2)
                .foregroundStyle(Ink.eyebrow)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            Text(content.title)
                .font(.system(size: titleSize, weight: .semibold))
                .foregroundStyle(Ink.title)
                .lineLimit(2)
                .minimumScaleFactor(0.55)
                .padding(.top, 8)
            metrics.padding(.top, 30)
            Rectangle().fill(Ink.rule).frame(height: 1).padding(.top, 30)
            HStack(alignment: .firstTextBaseline) {
                Text(content.trendCaption.uppercased())
                    .font(.system(size: 14, weight: .medium))
                    .tracking(1.6)
                    .foregroundStyle(Ink.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 12)
                if let peak = content.trend.peakLabel {
                    Text(peak)
                        .font(.system(size: 14, weight: .medium).monospacedDigit())
                        .foregroundStyle(Ink.label)
                        .lineLimit(1)
                }
            }
            .padding(.top, 22)
            chart.padding(.top, 14)
            if let note = content.note {
                Text(note)
                    .font(.system(size: 15))
                    .foregroundStyle(Ink.label)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .padding(.top, 10)
            }
        }
        .padding(landscape ? 44 : 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.white, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: Ink.onSky.opacity(0.12), radius: 24, y: 10)
    }

    private var metrics: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(content.metrics.prefix(4).enumerated()), id: \.offset) { index, metric in
                if index > 0 { Rectangle().fill(Ink.rule).frame(width: 1).padding(.horizontal, 24) }
                VStack(alignment: .leading, spacing: 10) {
                    Text(metric.label.uppercased())
                        .font(.system(size: 14, weight: .medium))
                        .tracking(1.6)
                        .foregroundStyle(Ink.label)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(metric.value)
                        .font(.system(size: valueSize, weight: .medium, design: .monospaced))
                        .foregroundStyle(metric.tone == .warning ? Ink.warning : metric.tone == .muted ? Ink.label : Ink.title)
                        .lineLimit(1)
                        .minimumScaleFactor(0.35)
                    if let detail = metric.detail {
                        Text(detail)
                            .font(.system(size: 15))
                            .foregroundStyle(Ink.label)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chart: some View {
        let series = content.trend
        let peak = Double(max(1, series.peak))
        let points = series.values.map { $0.map { Double($0) / peak } }
        return VStack(spacing: 10) {
            ZStack {
                if series.placeholder == nil {
                    ShareCardTrendShape(points: points, closed: true)
                        .fill(LinearGradient(colors: [Ink.fill.opacity(0.28), Ink.fill.opacity(0)], startPoint: .top, endPoint: .bottom))
                    ShareCardTrendShape(points: points, closed: false)
                        .stroke(Ink.line, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                } else {
                    Text(series.placeholder ?? "")
                        .font(.system(size: 18))
                        .foregroundStyle(Ink.label)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) { Rectangle().fill(Ink.baseline).frame(height: 2) }
            HStack {
                Text(series.days.first.map(Self.day) ?? "")
                Spacer()
                if series.partial { Text("Gaps are days whose numbers didn't come back") }
                Spacer()
                Text(series.days.last.map(Self.day) ?? "")
            }
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .foregroundStyle(Ink.label)
            .lineLimit(1)
        }
        .frame(maxHeight: .infinity)
    }

    private static func day(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return date.formatted(style)
    }

    @ViewBuilder
    private var footer: some View {
        if brand.websiteLabel != nil || brand.tagline != nil {
            HStack {
                if let website = brand.websiteLabel {
                    Text(website).font(.system(size: 18, weight: .semibold))
                }
                Spacer()
                if let tagline = brand.tagline {
                    Text(tagline).font(.system(size: 18)).opacity(0.85)
                }
            }
            .foregroundStyle(Ink.onSky)
            .lineLimit(1)
            .padding(.top, 20)
        }
    }
}

/// Sends drawn from 0 at the baseline to the window's peak at the top; a missing day breaks the line.
struct ShareCardTrendShape: Shape {
    /// Each day as a fraction of the peak; nil where the number is unknown.
    let points: [Double?]
    /// Closed down to the baseline, for the fill.
    let closed: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let inset: CGFloat = 4
        let top = rect.minY + 10
        let base = rect.maxY
        let width = rect.width - inset * 2
        let step = points.count > 1 ? width / CGFloat(points.count - 1) : 0
        func x(_ i: Int) -> CGFloat { points.count > 1 ? rect.minX + inset + CGFloat(i) * step : rect.midX }
        func y(_ v: Double) -> CGFloat { base - CGFloat(v) * (base - top) }
        var run: [(CGFloat, CGFloat)] = []
        func flush() {
            defer { run = [] }
            guard let first = run.first, let last = run.last else { return }
            if run.count == 1 {
                // One known day between gaps is a short tick, not a missing point.
                let half = max(3, step / 4)
                if closed {
                    path.addRect(CGRect(x: first.0 - half, y: first.1, width: half * 2, height: base - first.1))
                } else {
                    path.move(to: CGPoint(x: first.0 - half, y: first.1))
                    path.addLine(to: CGPoint(x: first.0 + half, y: first.1))
                }
                return
            }
            path.move(to: CGPoint(x: first.0, y: closed ? base : first.1))
            if closed { path.addLine(to: CGPoint(x: first.0, y: first.1)) }
            for point in run.dropFirst() { path.addLine(to: CGPoint(x: point.0, y: point.1)) }
            if closed {
                path.addLine(to: CGPoint(x: last.0, y: base))
                path.closeSubpath()
            }
        }
        for (i, value) in points.enumerated() {
            if let value { run.append((x(i), y(min(1, max(0, value))))) } else { flush() }
        }
        flush()
        return path
    }
}

// MARK: - Rendering and export

@MainActor
enum ShareCardRenderer {
    /// Pixels per layout point: 2160 px tall in every ratio, sharp on a Retina iPad without the web's 3x square.
    static let scale: CGFloat = 2

    /// A PNG of the card at `scale` times its layout size; nil when the system could not draw it.
    static func png(_ snapshot: ShareCardSnapshot, brand: ShareCardBrand, aspect: ShareCardAspect) -> (data: Data, image: UIImage)? {
        let canvas = ShareCardCanvas(content: snapshot.content, brand: brand, aspect: aspect, readAt: snapshot.readAt)
            .environment(\.dynamicTypeSize, .large)
        let renderer = ImageRenderer(content: canvas)
        renderer.proposedSize = ProposedViewSize(aspect.size)
        renderer.scale = scale
        renderer.isOpaque = true
        guard let image = renderer.uiImage, let pixels = image.cgImage, pixels.width > 0, pixels.height > 0,
              let data = image.pngData() else { return nil }
        return (data, image)
    }
}

/// The PNG handed to the system share sheet; bytes stay in memory.
struct ShareCardPNG: Transferable, Sendable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
            .suggestedFileName { $0.name }
    }
}

/// The PNG written where the member picks in Files.
struct ShareCardPNGDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.png]
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Sheet

/// Previews the exact PNG first; copying, saving and sharing are each a deliberate tap on that same image.
struct ShareCardSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    /// The numbers on screen now; nil or different means the opened card is no longer current.
    let live: ShareCardAvailability

    @State private var shown: ShareCardSnapshot
    @State private var aspect: ShareCardAspect = .square
    @State private var brand: ShareCardBrand?
    @State private var rendered: Rendered?
    @State private var renderFailed = false
    @State private var exporting: ShareCardPNGDocument?
    @State private var notice: Notice?

    /// What the last action did; a failure never shows as a success.
    private enum Notice: Equatable {
        case done(String)
        case failed(String)
    }

    private struct RenderKey: Equatable {
        let snapshot: ShareCardSnapshot
        let aspect: ShareCardAspect
        let brand: ShareCardBrand?
    }

    private struct Rendered {
        let key: RenderKey
        let data: Data
        let image: UIImage

        /// The PNG's real pixel size, as encoded.
        var pixels: String {
            let width = image.cgImage?.width ?? Int(image.size.width * image.scale)
            let height = image.cgImage?.height ?? Int(image.size.height * image.scale)
            return "\(width) × \(height) px PNG"
        }
    }

    init(snapshot: ShareCardSnapshot, live: ShareCardAvailability) {
        _shown = State(initialValue: snapshot)
        self.live = live
    }

    /// The brand the card may carry now: none until read, and neutral in an agency client's workspace.
    private var effectiveBrand: ShareCardBrand? { brand?.applying(env.session) }
    private var key: RenderKey { RenderKey(snapshot: shown, aspect: aspect, brand: effectiveBrand) }
    private var current: Rendered? { rendered.flatMap { $0.key == key ? $0 : nil } }

    private enum Freshness: Equatable { case current, newer(ShareCardSnapshot), waiting(String), changed }

    private var freshness: Freshness {
        switch live {
        case let .ready(latest):
            if latest == shown { return .current }
            if latest.binding == shown.binding { return .newer(latest) }
            return .changed
        case let .unavailable(reason):
            return .waiting(reason)
        }
    }

    private var exportable: Bool { freshness == .current && current != nil }
    private var fileName: String { ShareCardFormat.fileName(shown.content.fileStem, aspect, brand: effectiveBrand ?? .neutral) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Aspect", selection: $aspect) {
                        ForEach(ShareCardAspect.allCases) { Text($0.label).tag($0).accessibilityLabel($0.accessibilityName) }
                    }
                    .pickerStyle(.segmented)
                    preview
                    if let current {
                        Text(current.pixels)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    status
                    actions
                    Text("Nothing is shared until you choose to. The image holds exactly what the preview shows, including names as they are written in the workspace, so check it before you share. It carries no links or IDs.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Share image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { brand = await ShareCardBrandLoader.load(env.api) }
            .task(id: key) { await render() }
            .onChange(of: aspect) { notice = nil }
            .fileExporter(isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
                          document: exporting, contentType: .png, defaultFilename: fileName) { result in
                switch result {
                case .success: notice = .done("Saved to Files.")
                case let .failure(error):
                    if (error as? CocoaError)?.code != .userCancelled { notice = .failed("Couldn't save: \(error.localizedDescription)") }
                }
                exporting = nil
            }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var preview: some View {
        let ratio = aspect.size.width / aspect.size.height
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(.secondarySystemBackground))
            if let current {
                Image(uiImage: current.image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityLabel("Share image preview, \(aspect.accessibilityName)")
                    .accessibilityValue(shown.content.accessibilitySummary)
            } else if renderFailed {
                VStack(spacing: 8) {
                    Label("Couldn't draw the image.", systemImage: "exclamationmark.triangle")
                    Button("Try again") { Task { await render() } }
                }
                .font(.subheadline)
            } else {
                ProgressView("Drawing…")
            }
        }
        .aspectRatio(ratio, contentMode: .fit)
        .frame(maxHeight: 460)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var status: some View {
        switch freshness {
        case .current:
            switch notice {
            case let .done(text):
                Label(text, systemImage: "checkmark.circle").font(.subheadline).foregroundStyle(.secondary)
            case let .failed(text):
                Label(text, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(WTheme.negative)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }
        case let .newer(latest):
            VStack(alignment: .leading, spacing: 8) {
                Label("The numbers changed since this preview. Update it before sharing.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use the latest numbers") {
                    notice = nil
                    shown = latest
                }
                .font(.subheadline.weight(.semibold))
            }
        case let .waiting(reason):
            Label(reason + " Sharing waits until the numbers on screen are current.", systemImage: "hourglass")
                .font(.subheadline)
                .foregroundStyle(WTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
        case .changed:
            Label("The workspace, access, dates or filter changed since this card was made. Close it and share again.", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(WTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { actionButtons }
            VStack(spacing: 10) { actionButtons }
        }
        .disabled(!exportable)
    }

    @ViewBuilder
    private var actionButtons: some View {
        Button {
            guard exportable, let current else { return }
            UIPasteboard.general.setData(current.data, forPasteboardType: UTType.png.identifier)
            notice = .done("Image copied.")
        } label: {
            Label("Copy image", systemImage: "doc.on.doc").frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        Button {
            guard exportable, let current else { return }
            exporting = ShareCardPNGDocument(data: current.data)
        } label: {
            Label("Save to Files", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        if let current, exportable {
            ShareLink(item: ShareCardPNG(data: current.data, name: fileName),
                      preview: SharePreview(shown.content.title, image: Image(uiImage: current.image))) {
                Label("Share…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {} label: {
                Label("Share…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func render() async {
        let asked = key
        guard asked.brand != nil else { return }
        renderFailed = false
        // Let the aspect change land before the heavier draw.
        await Task.yield()
        guard !Task.isCancelled, asked == key else { return }
        guard let output = ShareCardRenderer.png(asked.snapshot, brand: asked.brand ?? .neutral, aspect: asked.aspect) else {
            if asked == key { renderFailed = true }
            return
        }
        guard asked == key else { return }
        rendered = Rendered(key: asked, data: output.data, image: output.image)
    }
}

/// The small round button that opens a share card from a screen's controls.
struct ShareCardButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.inkSecondary)
                .frame(width: 34, height: 34)
                .surfaceCard(in: Circle())
                // A 44pt target around the 34pt circle.
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TapScaleStyle())
        .accessibilityLabel("Share image")
        .accessibilityHint("Previews an image of these numbers before you copy, save or share it.")
    }
}
