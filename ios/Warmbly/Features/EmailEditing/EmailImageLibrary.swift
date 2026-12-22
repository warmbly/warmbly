import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Workspace image library (/email-images), public objects; list needs view_campaigns, upload/delete manage_campaigns, none for restricted members.

struct EmailLibraryImage: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var filename: String
    var mimeType: String?
    var size: Int64?
    var width: Int?
    var height: Int?
    var url: String
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, filename, size, width, height, url
        case mimeType = "mime_type"
        case createdAt = "created_at"
    }

    /// The alt text a placed image starts with: its name without the extension.
    var defaultAlt: String { (filename as NSString).deletingPathExtension }

    /// The library's own HTTPS object, the only image the editor previews.
    var thumbnailURL: URL? {
        guard let url = URL(string: url), url.scheme?.lowercased() == "https", url.host() != nil else { return nil }
        return url
    }
}

private struct EmailLibraryImagePage: Decodable {
    var data: [EmailLibraryImage]?
    var pagination: Pagination?

    struct Pagination: Decodable {
        var nextCursor: String?
        var hasMore: Bool?

        enum CodingKeys: String, CodingKey {
            case nextCursor = "next_cursor"
            case hasMore = "has_more"
        }
    }
}

/// Who may do what with the library; the same checks gate every entry point.
@MainActor
enum EmailImageAccess {
    static func canView(_ session: SessionStore) -> Bool {
        !session.restricted && session.can(.viewCampaigns)
    }

    static func canManage(_ session: SessionStore) -> Bool {
        canView(session) && session.canAct(.manageCampaigns)
    }
}

@MainActor @Observable
final class EmailImageLibraryStore {
    private(set) var images: [EmailLibraryImage] = []
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var nextCursor: String?
    var error: String?
    /// The member and workspace `images` belong to; only a load for another one clears them.
    private(set) var owner: WorkspaceOwner?
    private var generation = 0

    /// Drops everything when the library now belongs to someone else, or to nobody.
    func reset(for owner: WorkspaceOwner?) {
        guard owner != self.owner else { return }
        self.owner = owner
        generation += 1
        images = []
        nextCursor = nil
        loaded = false
        loading = false
        error = nil
    }

    /// Loads the first or next page; a refresh supersedes one in flight and a cancelled load changes nothing.
    func load(_ api: APIClient, owner: WorkspaceOwner?, more: Bool = false) async {
        reset(for: owner)
        guard let owner else { return }
        if more { guard !loading, nextCursor != nil else { return } }
        generation += 1
        let gen = generation
        loading = true
        defer { if gen == generation { loading = false } }
        var query: [String: String?] = ["limit": "60"]
        if more { query["cursor"] = nextCursor }
        let request = query
        do {
            let page: EmailLibraryImagePage = try await WorkspaceContext.$owner.withValue(owner) {
                try await api.get("email-images", query: request)
            }
            guard gen == generation, owner == self.owner else { return }
            let fresh = page.data ?? []
            if more {
                let known = Set(images.map(\.id))
                images += fresh.filter { !known.contains($0.id) }
            } else {
                images = fresh
            }
            nextCursor = page.pagination?.hasMore == true ? page.pagination?.nextCursor : nil
            loaded = true
            error = nil
        } catch is CancellationError {
            return
        } catch RequestScopeError.workspaceChanged {
            return
        } catch {
            guard gen == generation, owner == self.owner else { return }
            self.error = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Runs inside a `WorkspaceAction`, which binds the request to the workspace it was chosen in.
    func upload(_ api: APIClient, file: APIClient.UploadFile, owner: WorkspaceOwner?) async throws -> EmailLibraryImage {
        let image: EmailLibraryImage = try await api.postMultipart("email-images", fields: [:], file: file)
        if owner == self.owner, !images.contains(where: { $0.id == image.id }) { images.insert(image, at: 0) }
        return image
    }

    func delete(_ api: APIClient, _ image: EmailLibraryImage, owner: WorkspaceOwner?) async throws {
        let _: EmptyBody = try await api.delete("email-images/\(image.id)")
        if owner == self.owner { images.removeAll { $0.id == image.id } }
    }
}

/// Encodes picks for upload (PNG, JPEG, GIF, WebP; max 5 MB, 4000 px); stills are redrawn without metadata, GIFs kept for animation.
enum EmailImageEncoder {
    static let maxBytes = 5 * 1024 * 1024
    static let maxSide = 4000
    /// Larger picks are refused before decoding, to keep memory bounded.
    static let maxInputBytes = 60 * 1024 * 1024
    /// What an upload sends, said where the member picks one.
    static let uploadNote = "Photos are saved again at up to 2000 px without location, camera or other details. "
        + "GIFs keep every frame and their animation; comments and embedded metadata are removed. "
        + "Uploaded images are public links anyone with the email can open."
    static func file(from data: Data, name: String?) throws -> APIClient.UploadFile {
        guard data.count <= maxInputBytes else {
            throw WorkspaceIssue("That file is over 60 MB. Pick a smaller image.")
        }
        let base = sanitized(name) ?? "image"
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) > 0 else {
            throw WorkspaceIssue("That file isn't an image this editor can read.")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longest = max(width, height)

        if isGIF(data) {
            guard let clean = GIFMetadataStripper.strip(data) else {
                throw WorkspaceIssue("That GIF couldn't be read, so it wasn't uploaded. Export it again or pick another image.")
            }
            guard clean.count <= maxBytes, longest <= maxSide else {
                throw WorkspaceIssue("GIFs keep their frames so they keep moving, and this one is over 5 MB or 4000 px. Export a smaller GIF and try again.")
            }
            return APIClient.UploadFile(field: "file", filename: base + ".gif", mimeType: "image/gif", data: clean)
        }

        let alpha = props[kCGImagePropertyHasAlpha] as? Bool ?? false
        let first = longest > 0 ? min(longest, 2000) : 2000
        for side in [first, 1400, 1000] where side <= first {
            if let out = encode(source, side: side, png: alpha), out.count <= maxBytes {
                return APIClient.UploadFile(field: "file", filename: base + (alpha ? ".png" : ".jpg"),
                                            mimeType: alpha ? "image/png" : "image/jpeg", data: out)
            }
        }
        throw WorkspaceIssue("That image is too large for an email even after shrinking it. Try a smaller one.")
    }

    /// Downsamples straight from the encoded bytes (no full-size decode) and writes no metadata.
    private static func encode(_ source: CGImageSource, side: Int, png: Bool) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        let type = (png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        let properties: [CFString: Any] = png ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    private static func isGIF(_ data: Data) -> Bool {
        data.prefix(4).elementsEqual([0x47, 0x49, 0x46, 0x38])
    }

    private static func sanitized(_ name: String?) -> String? {
        guard let name else { return nil }
        let stem = (name as NSString).deletingPathExtension
        let clean = stem.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || "-_ ".unicodeScalars.contains($0) }
        let out = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? nil : String(out.prefix(80))
    }
}

/// Copies a GIF block by block, keeping frames, timing and loop count, dropping comment and application (metadata) blocks.
enum GIFMetadataStripper {
    /// Application blocks that only steer playback or color.
    private static let keptApplications: Set<String> = ["NETSCAPE2.0", "ANIMEXTS1.0", "ICCRGBG1012"]

    /// The cleaned GIF, or nil when the bytes are not a well-formed GIF.
    static func strip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 13, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = 13
        let screenFlags = bytes[10]
        if screenFlags & 0x80 != 0 { i += 3 << Int((screenFlags & 0x07) + 1) }
        guard i <= bytes.count else { return nil }
        out.append(contentsOf: bytes[0 ..< i])

        /// The end of a run of sub-blocks starting at `start`, after its zero terminator.
        func subBlocksEnd(_ start: Int) -> Int? {
            var j = start
            while j < bytes.count {
                let size = Int(bytes[j])
                if size == 0 { return j + 1 }
                j += size + 1
            }
            return nil
        }

        while i < bytes.count {
            switch bytes[i] {
            case 0x3B:
                out.append(0x3B)
                return Data(out)
            case 0x2C:
                guard i + 10 <= bytes.count else { return nil }
                var end = i + 10
                let flags = bytes[i + 9]
                if flags & 0x80 != 0 { end += 3 << Int((flags & 0x07) + 1) }
                // LZW minimum code size, then the image data.
                guard end < bytes.count, let dataEnd = subBlocksEnd(end + 1) else { return nil }
                out.append(contentsOf: bytes[i ..< dataEnd])
                i = dataEnd
            case 0x21:
                guard i + 2 < bytes.count, let end = subBlocksEnd(i + 2) else { return nil }
                let label = bytes[i + 1]
                var keep = label == 0xF9 || label == 0x01
                if label == 0xFF, i + 3 + 11 <= bytes.count, bytes[i + 2] == 11 {
                    let identifier = String(decoding: bytes[(i + 3) ..< (i + 14)], as: UTF8.self)
                    keep = keptApplications.contains(identifier)
                }
                if keep { out.append(contentsOf: bytes[i ..< end]) }
                i = end
            default:
                return nil
            }
        }
        // Some encoders omit the trailer; every frame was read, so close the file.
        out.append(0x3B)
        return Data(out)
    }
}

/// Image library; with `onInsert` a tap places an image. A picker closes and a manager restarts when the workspace or access changes.
struct EmailImageLibrarySheet: View {
    var onInsert: ((EmailLibraryImage, String) -> Void)?

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var store = EmailImageLibraryStore()
    @State private var action = WorkspaceAction()
    @State private var photo: PhotosPickerItem?
    @State private var pickingPhoto = false
    @State private var importing = false
    @State private var placing: EmailLibraryImage?
    @State private var alt = ""
    @State private var deleting: EmailLibraryImage?
    /// The member and workspace this sheet opened in.
    @State private var openedFor: WorkspaceOwner?

    init(onInsert: ((EmailLibraryImage, String) -> Void)? = nil) {
        self.onInsert = onInsert
    }

    private var current: WorkspaceOwner? { env.session.workspaceOwner }
    private var canView: Bool { EmailImageAccess.canView(env.session) && current != nil }
    private var canManage: Bool { canView && EmailImageAccess.canManage(env.session) }
    /// The owner whose library is shown: a picker stays with the one it opened in.
    private var owner: WorkspaceOwner? {
        guard canView else { return nil }
        return onInsert == nil ? current : (openedFor == current ? current : nil)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(onInsert == nil ? "Image library" : "Insert image")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(onInsert == nil ? "Done" : "Cancel") { dismiss() }
                    }
                    if canManage, owner != nil {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button { pickingPhoto = true } label: { Label("Photo library", systemImage: "photo.on.rectangle") }
                                Button { importing = true } label: { Label("Files", systemImage: "folder") }
                            } label: {
                                Label("Upload", systemImage: "plus")
                            }
                            .disabled(action.busy)
                        }
                    }
                }
        }
        .workspaceAction(action)
        .photosPicker(isPresented: $pickingPhoto, selection: $photo, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            guard canManage, let owner else { return }
            action.run({
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw WorkspaceIssue("That photo couldn't be read. Try another one.")
                }
                try await upload(data, name: nil, owner: owner)
            }, in: owner.orgID)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .gif, .webP, .heic, .image]) { result in
            guard case let .success(url) = result, canManage, let owner else { return }
            action.run({
                let data = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard size <= EmailImageEncoder.maxInputBytes else {
                        throw WorkspaceIssue("That file is over 60 MB. Pick a smaller image.")
                    }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }.value
                try await upload(data, name: url.lastPathComponent, owner: owner)
            }, in: owner.orgID)
        }
        .alert("Insert image", isPresented: Binding(get: { placing != nil }, set: { if !$0 { placing = nil } })) {
            TextField("Description", text: $alt)
            Button("Insert") {
                if let placing, owner != nil { onInsert?(placing, alt.trimmingCharacters(in: .whitespacesAndNewlines)) }
                placing = nil
                dismiss()
            }
            Button("Cancel", role: .cancel) { placing = nil }
        } message: {
            Text("Describe the image for people who read with images off or use a screen reader.")
        }
        .confirmationDialog("Delete this image?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { image in
            Button("Delete image", role: .destructive) {
                guard canManage, let owner else { return }
                action.run({ try await store.delete(env.api, image, owner: owner) }, in: owner.orgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Emails already sent with this image will show it as missing, and templates or steps using it lose it too.")
        }
        .onAppear { if openedFor == nil { openedFor = current } }
        .onChange(of: env.session.shellIdentity) { closeIfStale() }
        .onChange(of: canManage) {
            guard !canManage else { return }
            pickingPhoto = false
            importing = false
            deleting = nil
        }
        .task(id: "\(owner?.userID ?? "")|\(owner?.orgID ?? "")") {
            await store.load(env.api, owner: owner)
        }
        // Teammates' uploads and deletes arrive through the audit spine.
        .onChange(of: env.realtime.pulse(for: .templates)) { refresh() }
        .onChange(of: env.realtime.pulse(for: .campaigns)) { refresh() }
    }

    /// A picker belongs to its workspace and the member's access; either changing closes it.
    private func closeIfStale() {
        if openedFor == nil { openedFor = current }
        guard onInsert != nil else { return }
        if !canView || openedFor != current {
            placing = nil
            store.reset(for: nil)
            dismiss()
        }
    }

    private func refresh() {
        guard let owner, !store.loading else { return }
        Task { await store.load(env.api, owner: owner) }
    }

    @ViewBuilder
    private var content: some View {
        if !canView || owner == nil {
            ContentUnavailableView("No access to images", systemImage: "lock",
                                   description: Text(env.session.restricted
                                       ? "Your access to this workspace is limited to selected campaigns and mailboxes, which doesn't include the image library."
                                       : "Your role in this workspace can't open the image library."))
        } else if store.images.isEmpty, store.loaded {
            ContentUnavailableView {
                Label("No images yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text(canManage ? "Upload a logo or photo to use it in signatures, templates and campaign emails. " + EmailImageEncoder.uploadNote
                     : "Images teammates upload appear here.")
            } actions: {
                if canManage { Button("Upload an image") { pickingPhoto = true }.buttonStyle(.borderedProminent) }
            }
        } else if let error = store.error, store.images.isEmpty {
            ContentUnavailableView {
                Label("Couldn't load images", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try again") { Task { await store.load(env.api, owner: owner) } }
            }
        } else if !store.loaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            grid
        }
    }

    private var grid: some View {
        ScrollView {
            if canManage {
                Text(EmailImageEncoder.uploadNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10) {
                ForEach(store.images) { image in
                    cell(image)
                }
            }
            .padding(16)
            if store.nextCursor != nil {
                Button(store.loading ? "Loading…" : "Load more") {
                    Task { await store.load(env.api, owner: owner, more: true) }
                }
                .disabled(store.loading)
                .padding(.bottom, 24)
            }
        }
        .refreshable { await store.load(env.api, owner: owner) }
    }

    private func cell(_ image: EmailLibraryImage) -> some View {
        Button {
            guard onInsert != nil else { return }
            alt = image.defaultAlt
            placing = image
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                EmailLibraryThumbnail(image: image)
                    .frame(height: 96)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Text(image.filename)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                if let width = image.width, let height = image.height, width > 0 {
                    Text("\(width) × \(height)").font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(image.filename)
        .accessibilityHint(onInsert == nil ? "" : "Inserts the image")
        .contextMenu {
            if onInsert != nil {
                Button { alt = image.defaultAlt; placing = image } label: { Label("Insert", systemImage: "plus") }
            }
            Button { UIPasteboard.general.string = image.url } label: { Label("Copy link", systemImage: "link") }
            if canManage {
                Button(role: .destructive) { deleting = image } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    /// Encodes off the main thread, then uploads in the workspace the pick was made in.
    private func upload(_ data: Data, name: String?, owner: WorkspaceOwner) async throws {
        let file = try await Task.detached(priority: .userInitiated) {
            try EmailImageEncoder.file(from: data, name: name)
        }.value
        guard canManage, owner == current else { throw RequestScopeError.workspaceChanged }
        _ = try await store.upload(env.api, file: file, owner: owner)
    }
}

/// A library thumbnail: the workspace's own uploaded image, never anything from message content.
private struct EmailLibraryThumbnail: View {
    let image: EmailLibraryImage

    var body: some View {
        if let url = image.thumbnailURL {
            AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
                switch phase {
                case let .success(picture): picture.resizable().scaledToFit().padding(4)
                case .failure: placeholder("photo.badge.exclamationmark")
                default: ProgressView()
                }
            }
        } else {
            placeholder("photo")
        }
    }

    private func placeholder(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.title2).foregroundStyle(.tertiary)
    }
}
