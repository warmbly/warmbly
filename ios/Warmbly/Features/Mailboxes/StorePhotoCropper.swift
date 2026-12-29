import CoreGraphics
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Limits

/// The dashboard's square crop and the server's `store/photos` limits (PNG or JPG, 2 MB, 2048 px a side).
enum StorePhotoLimits {
    /// The largest picked file opened at all; the cropped result is far smaller.
    static let maxInputBytes = 20 << 20
    /// The upload limit `UploadStorePhoto` holds after normalising.
    static let maxOutputBytes = 2 << 20
    /// The square the crop is drawn to, as on the web.
    static let output = 512
    static let maxZoom = 4.0
    /// The smallest side a crop or a picked photo may have, in pixels.
    static let minSide = 64.0
    /// The crop never shows fewer source pixels than this, so zooming can't magnify a handful of pixels.
    static let minCropSide = 128.0
    /// PNG decodes whole, so it gets a tighter pixel budget than JPEG, which ImageIO subsamples.
    static let maxPNGPixels = 24_000_000.0
    static let maxJPEGPixels = 100_000_000.0
    /// The working copy: the shorter side reaches 2048 px when it can, the longer never passes 4096 px.
    static let workShort = 2048.0
    static let workLong = 4096.0
    static let qualities: [CGFloat] = [0.88, 0.75, 0.6]
}

struct StorePhotoProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Decoded source

/// A picked photo decoded in memory, upright and bounded in size; never written to disk.
struct StorePhotoSource: Identifiable, @unchecked Sendable {
    let id = UUID()
    let image: CGImage
    var width: Double { Double(image.width) }
    var height: Double { Double(image.height) }
}

enum StorePhotoDecoder {
    nonisolated static func decode(_ data: Data) throws -> StorePhotoSource {
        guard !data.isEmpty else { throw StorePhotoProblem("That file is empty.") }
        guard data.count <= StorePhotoLimits.maxInputBytes else { throw tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw unreadable
        }
        return try decode(source)
    }

    /// Reads a file in place (security scoped), so no copy of it is made.
    nonisolated static func decode(url: URL) throws -> StorePhotoSource {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else { throw StorePhotoProblem("That file is empty or couldn't be opened.") }
        guard size <= StorePhotoLimits.maxInputBytes else { throw tooLarge }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw unreadable
        }
        return try decode(source)
    }

    private static let tooLarge = StorePhotoProblem("That photo is too large. Choose one under \(StorePhotoLimits.maxInputBytes >> 20) MB.")
    private static let unreadable = StorePhotoProblem("That file couldn't be read as a photo. Choose a PNG or JPG.")

    private nonisolated static func decode(_ source: CGImageSource) throws -> StorePhotoSource {
        let type = CGImageSourceGetType(source) as String?
        let png = type == UTType.png.identifier
        guard png || type == UTType.jpeg.identifier else { throw StorePhotoProblem("Choose a PNG or JPG photo.") }
        guard CGImageSourceGetCount(source) >= 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { throw unreadable }
        let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        guard rawW >= 1, rawH >= 1 else { throw unreadable }
        guard rawW * rawH <= (png ? StorePhotoLimits.maxPNGPixels : StorePhotoLimits.maxJPEGPixels) else {
            throw StorePhotoProblem("That photo has too many pixels to crop here. Choose a smaller one.")
        }
        // EXIF orientations 5 to 8 turn the photo a quarter, swapping its sides.
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let (w, h) = (5...8).contains(orientation) ? (rawH, rawW) : (rawW, rawH)
        let long = max(w, h)
        let short = min(w, h)
        let target = min(long, StorePhotoLimits.workLong, (StorePhotoLimits.workShort * long / short).rounded(.up))
        guard short >= StorePhotoLimits.minSide, (short * target / long).rounded(.down) >= StorePhotoLimits.minSide else {
            throw StorePhotoProblem("That photo is too small or too long and narrow to crop square.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(target),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              Double(image.width) >= StorePhotoLimits.minSide, Double(image.height) >= StorePhotoLimits.minSide else {
            throw unreadable
        }
        return StorePhotoSource(image: image)
    }
}

// MARK: - Crop geometry

/// The square shown, in the source's pixels: a centre and a zoom (1 fills the square with the shorter side).
struct StorePhotoCrop: Equatable, Sendable {
    var zoom: Double
    var centerX: Double
    var centerY: Double
    let width: Double
    let height: Double

    static func centred(width: Double, height: Double) -> StorePhotoCrop {
        StorePhotoCrop(zoom: 1, centerX: width / 2, centerY: height / 2, width: width, height: height)
    }

    var short: Double { min(width, height) }
    var maxZoom: Double { max(1, min(StorePhotoLimits.maxZoom, short / StorePhotoLimits.minCropSide)) }
    /// The visible square's side in source pixels.
    var side: Double { short / zoom }
    var isCentred: Bool { self == Self.centred(width: width, height: height) }

    /// Zoom kept in range and the square kept inside the photo, so no edge is ever empty.
    func clamped() -> StorePhotoCrop {
        var next = self
        next.zoom = zoom.isFinite ? min(maxZoom, max(1, zoom)) : 1
        let half = next.side / 2
        next.centerX = centerX.isFinite ? min(width - half, max(half, centerX)) : width / 2
        next.centerY = centerY.isFinite ? min(height - half, max(half, centerY)) : height / 2
        return next
    }

    /// Zooms about the square's centre.
    func zoomed(to value: Double) -> StorePhotoCrop {
        var next = self
        next.zoom = value
        return next.clamped()
    }

    /// Follows a finger: dragging right by `dx` points moves the photo right inside a square `view` points wide.
    func panned(dx: Double, dy: Double, view: Double) -> StorePhotoCrop {
        guard view > 0 else { return self }
        var next = self
        let perPoint = side / view
        next.centerX -= dx * perPoint
        next.centerY -= dy * perPoint
        return next.clamped()
    }

    /// Moves by a fraction of the visible square, for buttons, keys and VoiceOver.
    func nudged(x: Double, y: Double) -> StorePhotoCrop {
        var next = self
        next.centerX += x * side
        next.centerY += y * side
        return next.clamped()
    }

    /// The source pixels drawn to the output, whole and inside the photo.
    var pixelRect: CGRect {
        let size = max(1, min(short, side.rounded(.down)))
        let x = min(width - size, max(0, (centerX - size / 2).rounded()))
        let y = min(height - size, max(0, (centerY - size / 2).rounded()))
        return CGRect(x: x, y: y, width: size, height: size)
    }

    var accessibilityValue: String {
        let percent = Int((zoom * 100).rounded())
        if isCentred { return "Zoom \(percent) percent, centred" }
        let horizontal = centerX < width / 2 - 1 ? "left of centre" : centerX > width / 2 + 1 ? "right of centre" : "centred across"
        let vertical = centerY < height / 2 - 1 ? "above centre" : centerY > height / 2 + 1 ? "below centre" : "centred down"
        return "Zoom \(percent) percent, \(horizontal), \(vertical)"
    }
}

// MARK: - Output

/// A cropped square ready to upload: a metadata-free JPEG within the server's limits, and its preview.
struct StorePhotoCropped: Identifiable, @unchecked Sendable {
    let id = UUID()
    let jpeg: Data
    let preview: CGImage
}

enum StorePhotoRenderer {
    nonisolated static func render(_ source: StorePhotoSource, crop: StorePhotoCrop) throws -> StorePhotoCropped {
        let failed = StorePhotoProblem("That photo couldn't be cropped. Try another one.")
        guard crop.width == source.width, crop.height == source.height,
              let region = source.image.cropping(to: crop.clamped().pixelRect) else { throw failed }
        let side = StorePhotoLimits.output
        let full = CGRect(x: 0, y: 0, width: side, height: side)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failed }
        context.interpolationQuality = .high
        // A transparent PNG lands on white, as the JPEG has no alpha.
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(full)
        context.draw(region, in: full)
        guard let square = context.makeImage() else { throw failed }
        for quality in StorePhotoLimits.qualities {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw failed
            }
            // Only the quality is passed, so no EXIF, location or other metadata is written.
            CGImageDestinationAddImage(destination, square, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw failed }
            if data.length > 0, data.length <= StorePhotoLimits.maxOutputBytes {
                return StorePhotoCropped(jpeg: data as Data, preview: square)
            }
        }
        throw StorePhotoProblem("That photo couldn't be made small enough. Try another one.")
    }
}

// MARK: - Choice

/// What will be sent: a cropped square from this device, or a server-side copy of the member's own profile photo.
enum StorePhotoChoice: Equatable {
    case cropped(StorePhotoCropped)
    case profile(UUID)

    var id: UUID {
        switch self {
        case let .cropped(photo): photo.id
        case let .profile(id): id
        }
    }

    var isProfile: Bool { if case .profile = self { true } else { false } }

    static func == (a: StorePhotoChoice, b: StorePhotoChoice) -> Bool { a.id == b.id }
}

/// The member, workspace, server, role and permission a photo flow was opened under; nil once it can't change mailboxes.
@MainActor
enum StorePhotoScope {
    static func key(_ session: SessionStore) -> String? {
        guard let owner = session.workspaceOwner, session.canAct(.manageEmails) else { return nil }
        return [owner.userID, owner.orgID, APIClient.originKey(), session.shellIdentity].joined(separator: "|")
    }
}

// MARK: - Picking

/// The pick in progress and the chosen photo, shared by the rows and the form's modifiers. Nothing here uploads.
@MainActor @Observable
final class StorePhotoPicker {
    /// What Use photo or the profile button chose last; a cancelled replacement leaves it as it was.
    private(set) var choice: StorePhotoChoice?
    var item: PhotosPickerItem?
    var importing = false
    private(set) var reading = false
    var issue: String?
    /// The decoded photo waiting in the crop editor.
    var editing: StorePhotoSource?
    /// Set while a run uses the choice, so it can't change under it.
    private(set) var locked = false
    /// Bumped on every new pick, so a slower earlier read never replaces a later choice.
    @ObservationIgnored private var pick = 0

    func chooseProfile() {
        guard !locked else { return }
        drop()
        if choice?.isProfile != true { choice = .profile(UUID()) }
    }

    func adopt(_ cropped: StorePhotoCropped, for source: StorePhotoSource) {
        guard !locked, editing == nil || editing?.id == source.id else { return }
        pick += 1
        choice = .cropped(cropped)
    }

    func lock(_ on: Bool) {
        locked = on
        if on { drop() }
    }

    /// Forgets any read or crop still open; the current choice stays.
    func drop() {
        pick += 1
        reading = false
        issue = nil
        editing = nil
        importing = false
        item = nil
    }

    func open(_ load: @escaping @MainActor () async throws -> StorePhotoSource) {
        guard !locked else { return }
        pick += 1
        let token = pick
        reading = true
        issue = nil
        Task {
            do {
                let source = try await load()
                guard token == pick, !locked else { return }
                reading = false
                editing = source
            } catch {
                guard token == pick else { return }
                reading = false
                issue = (error as? StorePhotoProblem)?.message ?? "That photo couldn't be read. Choose a PNG or JPG."
            }
        }
    }
}

/// Choose from Photos or Files, or the member's own profile photo. Pair with `.storePhotoPicking` on the form.
struct StorePhotoPickRows: View {
    @Bindable var picker: StorePhotoPicker

    var body: some View {
        StorePhotoChoicePreview(choice: picker.choice)
        // The picker label is @Sendable, so it reads a value taken here rather than the main-actor picker.
        let first = picker.choice == nil || picker.choice?.isProfile == true
        PhotosPicker(selection: $picker.item, matching: .images, preferredItemEncoding: .compatible) {
            Label(first ? "Choose from Photos" : "Choose another photo",
                  systemImage: "photo.on.rectangle")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(picker.locked)
        Button {
            picker.importing = true
        } label: {
            Label("Choose a PNG or JPG file", systemImage: "folder")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(picker.locked)
        Button {
            picker.chooseProfile()
        } label: {
            Label("Use my own profile photo", systemImage: "person.crop.circle")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(picker.locked)
        .accessibilityAddTraits(picker.choice?.isProfile == true ? .isSelected : [])
        if picker.reading {
            HStack(spacing: 10) {
                ProgressView()
                Text("Opening the photo…").foregroundStyle(WTheme.inkSecondary)
            }
            .frame(minHeight: 44)
        }
        if let issue = picker.issue {
            Text(issue).font(.footnote).foregroundStyle(WTheme.negative)
        }
    }
}

extension View {
    /// Reads a pick off the main actor and opens the crop editor; attach once, to the form holding the rows.
    func storePhotoPicking(_ picker: StorePhotoPicker) -> some View { modifier(StorePhotoPicking(picker: picker)) }
}

private struct StorePhotoPicking: ViewModifier {
    @Bindable var picker: StorePhotoPicker

    func body(content: Content) -> some View {
        content
            .onChange(of: picker.item) { _, picked in
                guard let picked else { return }
                picker.item = nil
                picker.open { () async throws -> StorePhotoSource in
                    guard let data = try await picked.loadTransferable(type: Data.self) else {
                        throw StorePhotoProblem("That photo couldn't be read. Choose a PNG or JPG.")
                    }
                    return try await Task.detached(priority: .userInitiated) { try StorePhotoDecoder.decode(data) }.value
                }
            }
            .fileImporter(isPresented: $picker.importing, allowedContentTypes: [.png, .jpeg]) { result in
                switch result {
                case let .success(url):
                    picker.open { try await Task.detached(priority: .userInitiated) { try StorePhotoDecoder.decode(url: url) }.value }
                case let .failure(error):
                    if (error as? CocoaError)?.code != .userCancelled { picker.issue = error.localizedDescription }
                }
            }
            .sheet(item: $picker.editing) { source in
                NavigationStack {
                    StorePhotoCropSheet(source: source) { cropped in picker.adopt(cropped, for: source) }
                }
            }
    }
}

/// The chosen square as recipients will see it, or a plain note for the server-side profile copy.
struct StorePhotoChoicePreview: View {
    let choice: StorePhotoChoice?

    var body: some View {
        switch choice {
        case let .cropped(photo):
            HStack {
                Spacer()
                Image(decorative: photo.preview, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 112, height: 112)
                    .clipShape(Circle())
                    .overlay { Circle().strokeBorder(WTheme.inkSecondary.opacity(0.2)) }
                    .accessibilityHidden(true)
                Spacer()
            }
            .padding(.vertical, 6)
            .accessibilityElement()
            .accessibilityLabel("The cropped photo, ready to review")
        case .profile:
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Your own profile photo")
                    Text("Warmbly copies it from your account when you apply it. It isn't shown here first.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            } icon: {
                Image(systemName: "person.crop.circle.badge.checkmark")
            }
            .frame(minHeight: 44)
        case nil:
            Text("No photo chosen yet.").foregroundStyle(WTheme.inkSecondary).frame(minHeight: 44)
        }
    }
}

// MARK: - Crop editor

/// Drag to move, pinch or the slider to zoom; buttons, keys and VoiceOver actions do the same. Use hands back a square.
struct StorePhotoCropSheet: View {
    let source: StorePhotoSource
    let use: (StorePhotoCropped) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var crop: StorePhotoCrop
    @State private var dragStart: StorePhotoCrop?
    @State private var pinchStart: Double?
    @State private var available = CGSize(width: 320, height: 480)
    @State private var rendering = false
    @State private var issue: String?
    @FocusState private var focused: Bool

    init(source: StorePhotoSource, use: @escaping (StorePhotoCropped) -> Void) {
        self.source = source
        self.use = use
        _crop = State(initialValue: .centred(width: source.width, height: source.height))
    }

    /// Fits the width and, when rotated, leaves room for the controls below it.
    private var viewSide: CGFloat {
        let byWidth = available.width - 32
        let byHeight = available.height * 0.6
        return max(160, min(420, byWidth, byHeight))
    }

    private static let step = 0.08

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                cropArea
                zoomRow
                nudgeRow
                Text("Recipients see the round part next to the sender name. The corners are still sent.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let issue {
                    Text(issue).font(.footnote).foregroundStyle(WTheme.negative).multilineTextAlignment(.center)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { available = $0 }
        .background(WTheme.groupedPage)
        .navigationTitle("Crop photo")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(rendering)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(rendering)
            }
            ToolbarItem(placement: .confirmationAction) {
                if rendering {
                    ProgressView()
                } else {
                    Button("Use photo") { finish() }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private var cropArea: some View {
        let side = Double(viewSide)
        let scale = side / crop.side
        return ZStack {
            Image(decorative: source.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: crop.width * scale, height: crop.height * scale)
                .position(x: side / 2 + (crop.width / 2 - crop.centerX) * scale,
                          y: side / 2 + (crop.height / 2 - crop.centerY) * scale)
            // The round shape mail clients show.
            Path { path in
                let rect = CGRect(x: 0, y: 0, width: side, height: side)
                path.addRect(rect)
                path.addEllipse(in: rect)
            }
            .fill(Color.black.opacity(0.4), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5).allowsHitTesting(false)
        }
        .frame(width: viewSide, height: viewSide)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .gesture(drag(side: side).simultaneously(with: pinch))
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, "+", "=", "-", "0"]) { press in
            let big = press.modifiers.contains(.shift) ? 3.0 : 1.0
            switch press.key {
            // The photo moves the way the arrow points, as with the buttons.
            case .leftArrow: crop = crop.nudged(x: Self.step * big, y: 0)
            case .rightArrow: crop = crop.nudged(x: -Self.step * big, y: 0)
            case .upArrow: crop = crop.nudged(x: 0, y: Self.step * big)
            case .downArrow: crop = crop.nudged(x: 0, y: -Self.step * big)
            case "+", "=": crop = crop.zoomed(to: crop.zoom * 1.1)
            case "-": crop = crop.zoomed(to: crop.zoom / 1.1)
            default: crop = .centred(width: crop.width, height: crop.height)
            }
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel("Photo crop")
        .accessibilityValue(crop.accessibilityValue)
        .accessibilityHint("Swipe up or down to zoom. Use the actions to move the photo.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: crop = crop.zoomed(to: crop.zoom * 1.2)
            case .decrement: crop = crop.zoomed(to: crop.zoom / 1.2)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Move photo left") { crop = crop.nudged(x: Self.step, y: 0) }
        .accessibilityAction(named: "Move photo right") { crop = crop.nudged(x: -Self.step, y: 0) }
        .accessibilityAction(named: "Move photo up") { crop = crop.nudged(x: 0, y: Self.step) }
        .accessibilityAction(named: "Move photo down") { crop = crop.nudged(x: 0, y: -Self.step) }
        .accessibilityAction(named: "Centre and reset zoom") { crop = .centred(width: crop.width, height: crop.height) }
    }

    private func drag(side: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                // Panned from where the finger landed, at whatever zoom a pinch has reached since.
                var base = start
                base.zoom = crop.zoom
                crop = base.clamped().panned(dx: value.translation.width, dy: value.translation.height, view: side)
            }
            .onEnded { _ in dragStart = nil }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? crop.zoom
                if pinchStart == nil { pinchStart = crop.zoom }
                crop = crop.zoomed(to: start * value.magnification)
            }
            .onEnded { _ in pinchStart = nil }
    }

    private var zoomRow: some View {
        HStack(spacing: 4) {
            Button {
                crop = crop.zoomed(to: crop.zoom / 1.2)
            } label: {
                Image(systemName: "minus.magnifyingglass").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Zoom out")
            .disabled(crop.zoom <= 1)
            Slider(value: Binding(get: { crop.zoom }, set: { crop = crop.zoomed(to: $0) }), in: 1...max(crop.maxZoom, 1.01)) {
                Text("Zoom")
            }
            .disabled(crop.maxZoom <= 1)
            .accessibilityValue("\(Int((crop.zoom * 100).rounded())) percent")
            Button {
                crop = crop.zoomed(to: crop.zoom * 1.2)
            } label: {
                Image(systemName: "plus.magnifyingglass").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Zoom in")
            .disabled(crop.zoom >= crop.maxZoom)
        }
        .buttonStyle(.borderless)
        .frame(maxWidth: 420)
    }

    /// Moves without dragging; each tap shifts the photo a little.
    private var nudgeRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                arrows
                reset
            }
            VStack(spacing: 4) {
                HStack(spacing: 4) { arrows }
                reset
            }
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var arrows: some View {
        nudge("arrow.left", label: "Move photo left", x: Self.step, y: 0)
        nudge("arrow.up", label: "Move photo up", x: 0, y: Self.step)
        nudge("arrow.down", label: "Move photo down", x: 0, y: -Self.step)
        nudge("arrow.right", label: "Move photo right", x: -Self.step, y: 0)
    }

    private var reset: some View {
        Button {
            crop = .centred(width: crop.width, height: crop.height)
        } label: {
            Label("Reset", systemImage: "arrow.counterclockwise")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(crop.isCentred)
        .accessibilityLabel("Centre and reset zoom")
    }

    /// The photo moves the way the arrow points, so the crop's centre goes the other way.
    private func nudge(_ symbol: String, label: String, x: Double, y: Double) -> some View {
        Button {
            crop = crop.nudged(x: x, y: y)
        } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private func finish() {
        guard !rendering else { return }
        rendering = true
        issue = nil
        let source = source
        let crop = crop
        Task {
            do {
                let cropped = try await Task.detached(priority: .userInitiated) { try StorePhotoRenderer.render(source, crop: crop) }.value
                rendering = false
                use(cropped)
                dismiss()
            } catch {
                rendering = false
                issue = (error as? StorePhotoProblem)?.message ?? "That photo couldn't be cropped. Try another one."
            }
        }
    }
}
