import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A CSV written to a protected temporary file, handed to the system exporter without loading it into memory.
struct FormCSVFileURL: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let url: URL
    /// Tells this file from a later one, so a late exporter callback only ever ends its own.
    let id = UUID()

    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try FileWrapper(url: url) }
}

/// Exports every submission, spooled to a protected file since removed fields' columns are known only at the end; each run cleans up only its own files.
@MainActor @Observable
final class FormSubmissionsExport {
    private(set) var running = false
    /// Rows written to the spool so far.
    private(set) var exported = 0
    /// Every row is in; the CSV itself is being written.
    private(set) var writing = false
    private(set) var file: FormCSVFileURL?
    var issue: String?
    @ObservationIgnored private var current: Run?
    /// The folder holding `file`, owned by the screen once its run handed it over.
    @ObservationIgnored private var fileFolder: URL?

    @MainActor private final class Run {
        let owner: WorkspaceOwner
        var task: Task<Void, Never>?
        var background: UIBackgroundTaskIdentifier = .invalid
        var folder: URL?

        init(owner: WorkspaceOwner) { self.owner = owner }

        /// Ends this run's own background allowance, once.
        func endBackground() {
            guard background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }

        func removeFolder() {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            folder = nil
        }
    }

    /// A screen that goes away removes its finished file and stops its run, which removes its own folder.
    isolated deinit {
        if let run = current { run.task?.cancel(); run.endBackground() }
        if let fileFolder { try? FileManager.default.removeItem(at: fileFolder) }
    }

    /// Every submission, or only `ids` when given (a selection, from the rows already loaded).
    func start(_ api: APIClient, path: String, owner: WorkspaceOwner?, identity bound: Int? = nil, fields: [WorkspaceDocument], name: String,
               only rows: [WorkspaceDocument]? = nil) {
        guard !running, let owner else { return }
        discardFile()
        let run = Run(owner: owner)
        current = run
        running = true
        writing = false
        exported = 0
        issue = nil
        run.background = UIApplication.shared.beginBackgroundTask(withName: "Form export") { [weak self, weak run] in
            // Called on the main thread; the allowance has to end before this returns.
            MainActor.assumeIsolated {
                guard let run else { return }
                self?.expire(run)
            }
        }
        run.task = Task { [weak self] in
            let result: Result<URL, Error>
            do {
                let identity = await api.identity
                // Pinned to the sign-in the rows were read under; a newer one is refused.
                if let bound, bound != identity { throw RequestScopeError.signedOut }
                let url = try await WorkspaceContext.$identity.withValue(identity) {
                    try await WorkspaceContext.$owner.withValue(owner) {
                        try await Self.write(api, run: run, path: path, fields: fields, name: name, only: rows) { count, writing in
                            self?.progress(run, exported: count, writing: writing)
                        }
                    }
                }
                result = .success(url)
            } catch {
                result = .failure(error)
            }
            if let self { self.settle(run, result) } else { run.removeFolder(); run.endBackground() }
        }
    }

    func cancel() {
        if let run = current {
            current = nil
            run.task?.cancel()
            // The run removes its own folder once it stops; the allowance ends now.
            run.endBackground()
        }
        running = false
        writing = false
        discardFile()
    }

    /// The exporter for file `id` closed: that file is no longer needed on this device. A newer file stays.
    func done(_ id: UUID?) {
        guard let id, file?.id == id else { return }
        discardFile()
    }

    private func progress(_ run: Run, exported count: Int, writing: Bool) {
        guard current === run else { return }
        exported = count
        self.writing = writing
    }

    /// The system is taking the background time back: this run stops and says why.
    private func expire(_ run: Run) {
        run.task?.cancel()
        run.endBackground()
        guard current === run else { return }
        current = nil
        running = false
        writing = false
        issue = "The export stopped because Warmbly was in the background too long. Try again with the app open."
    }

    /// Every terminal path of a run ends here; only the current run changes what the screen shows.
    private func settle(_ run: Run, _ result: Result<URL, Error>) {
        run.endBackground()
        guard current === run else {
            run.removeFolder()
            return
        }
        current = nil
        running = false
        writing = false
        switch result {
        case .success(let url) where !Task.isCancelled:
            fileFolder = run.folder
            run.folder = nil
            file = FormCSVFileURL(url: url)
        case .success:
            run.removeFolder()
        case .failure(let error):
            run.removeFolder()
            if !(error is CancellationError) { issue = error.localizedDescription }
        }
    }

    private func discardFile() {
        file = nil
        if let fileFolder { try? FileManager.default.removeItem(at: fileFolder) }
        fileFolder = nil
    }

    private static func write(_ api: APIClient, run: Run, path: String, fields: [WorkspaceDocument], name: String,
                              only rows: [WorkspaceDocument]?,
                              progress: @MainActor (Int, Bool) -> Void) async throws -> URL {
        let folder = try ExportScratch.makeFolder(.form)
        run.folder = folder
        let spool = try FormExportSpool(folder: folder, fields: fields)
        if let rows {
            // The exact rows chosen, in slices so progress moves and a cancel lands between them.
            var start = 0
            while start < rows.count {
                try Task.checkCancellation()
                let end = min(start + 250, rows.count)
                progress(try await spool.append(Array(rows[start..<end])), false)
                start = end
            }
        } else {
            var next: FormSubmissionsLoader.Next?
            var followed = Set<String>()
            repeat {
                try Task.checkCancellation()
                let page = try await FormSubmissionsLoader.fetch(api, path: path, org: run.owner.orgID, after: next)
                let before = await spool.count
                let count = try await spool.append(page.0)
                progress(count, false)
                next = page.1
                // A marker already followed, or a page of rows already written, would loop or cut the file short.
                if let next, !followed.insert(next.key).inserted || (!page.0.isEmpty && count == before) {
                    throw FormPagingIssue.repeated
                }
            } while next != nil
        }
        progress(await spool.count, true)
        return try await spool.finish(named: FormCSV.safeFileName(name) + "-submissions.csv")
    }
}

/// Spools rows and writes the CSV off the main actor, in one run's folder.
private actor FormExportSpool {
    private let folder: URL
    private let spoolURL: URL
    private var handle: FileHandle?
    private let inputs: [WorkspaceDocument]
    private let inputIDs: Set<String>
    private var extra: [String] = []
    private var extraKeys = Set<String>()
    private var seen = Set<String>()
    private(set) var count = 0

    init(folder: URL, fields: [WorkspaceDocument]) throws {
        self.folder = folder
        spoolURL = folder.appendingPathComponent("rows.jsonl")
        handle = try Self.handle(spoolURL)
        inputs = fields.filter { FormBlockKind(field: $0).isInput }
        inputIDs = Set(inputs.map(\.recordID))
    }

    private static func handle(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try FileHandle(forWritingTo: url)
    }

    /// Appends rows not already spooled and returns how many are in.
    func append(_ rows: [WorkspaceDocument]) throws -> Int {
        guard let handle else { throw CocoaError(.fileWriteUnknown) }
        let encoder = JSONEncoder()
        var chunk = Data()
        for row in rows {
            let id = row.recordID
            guard id.isEmpty || seen.insert(id).inserted else { continue }
            for key in row.object("data").keys.sorted() where !inputIDs.contains(key) && extraKeys.insert(key).inserted {
                extra.append(key)
            }
            chunk.append(try encoder.encode(row))
            chunk.append(0x0A)
            count += 1
        }
        try handle.write(contentsOf: chunk)
        return count
    }

    /// Streams the spool into the CSV and removes the spool. Throws on cancellation between chunks.
    func finish(named name: String) throws -> URL {
        try handle?.close()
        handle = nil
        let csv = folder.appendingPathComponent(name)
        let out = try Self.handle(csv)
        defer { try? out.close() }
        try out.write(contentsOf: Data("\u{FEFF}".utf8) + FormCSV.header(inputs: inputs, extra: extra))
        let reader = try FileHandle(forReadingFrom: spoolURL)
        defer { try? reader.close() }
        let decoder = JSONDecoder()
        var buffer = Data()
        while true {
            try Task.checkCancellation()
            let chunk = try reader.read(upToCount: 256 * 1024) ?? Data()
            buffer.append(chunk)
            var lines = Data()
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0A) {
                let line = buffer[start..<newline]
                start = buffer.index(after: newline)
                guard !line.isEmpty else { continue }
                // Every spooled line was written by `append`, so one that does not read back is a damaged file, not a row to skip.
                let row = try decoder.decode(WorkspaceDocument.self, from: Data(line))
                lines.append(FormCSV.line(row, inputs: inputs, extra: extra))
            }
            buffer.removeSubrange(buffer.startIndex..<start)
            try out.write(contentsOf: lines)
            if chunk.isEmpty { break }
        }
        try? FileManager.default.removeItem(at: spoolURL)
        return csv
    }
}
