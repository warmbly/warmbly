import SwiftUI
import UIKit

/// A file the member asked to keep, handed only to the system Files picker.
struct ProtectedExportRequest: Identifiable {
    let id = UUID()
    let filename: String
    let data: Data
    /// The member, server, workspace and role it was made for; a mismatch discards it.
    let scope: String
}

enum ProtectedExportOutcome: Equatable {
    case saved, cancelled, abandoned, failed
}

extension View {
    /// Shows the Files picker for `request`, removing the protected intermediate on every outcome.
    func protectedExport(_ request: Binding<ProtectedExportRequest?>, scope: String?,
                         completion: @escaping @MainActor (ProtectedExportOutcome) -> Void) -> some View {
        modifier(ProtectedExportModifier(request: request, scope: scope, completion: completion))
    }
}

/// One staged copy in its own folder, excluded from backup and unreadable while the device is locked.
private struct StagedExport: Identifiable {
    let id: UUID
    let folder: URL
    let url: URL
    let scope: String

    static func write(_ request: ProtectedExportRequest) throws -> StagedExport {
        let folder = try ExportScratch.makeFolder(.protected, id: request.id)
        let url = folder.appendingPathComponent(request.filename, isDirectory: false)
        do {
            try request.data.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return StagedExport(id: request.id, folder: folder, url: url, scope: request.scope)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

private struct ProtectedExportModifier: ViewModifier {
    @Binding var request: ProtectedExportRequest?
    let scope: String?
    let completion: @MainActor (ProtectedExportOutcome) -> Void
    @State private var staged: StagedExport?

    func body(content: Content) -> some View {
        content
            .onChange(of: request?.id) { stage() }
            .onChange(of: scope) {
                if let staged, staged.scope != scope { finish(staged, .abandoned) }
                if let request, request.scope != scope { self.request = nil }
            }
            .onDisappear { if let staged { finish(staged, .abandoned) } }
            .sheet(item: Binding(get: { staged }, set: { if $0 == nil, let staged { finish(staged, .cancelled) } })) { file in
                ProtectedExportPicker(url: file.url) { saved in finish(file, saved ? .saved : .cancelled) }
                    .ignoresSafeArea()
            }
    }

    private func stage() {
        guard let pending = request else { return }
        request = nil
        guard let scope, pending.scope == scope else { completion(.abandoned); return }
        if let staged { finish(staged, .abandoned) }
        do {
            staged = try StagedExport.write(pending)
        } catch {
            completion(.failed)
        }
    }

    /// Ends one staged export once; a late callback from an earlier picker changes nothing.
    private func finish(_ file: StagedExport, _ outcome: ProtectedExportOutcome) {
        guard staged?.id == file.id else { return }
        staged = nil
        file.remove()
        completion(file.scope == scope ? outcome : .abandoned)
    }
}

/// The system Files picker in export mode; it copies the file to the place the member picks.
private struct ProtectedExportPicker: UIViewControllerRepresentable {
    let url: URL
    let done: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let done: @MainActor (Bool) -> Void
        init(done: @escaping @MainActor (Bool) -> Void) { self.done = done }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(!urls.isEmpty) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(false) }
    }
}

/// Where the iPad print and popover UI points from; a plain view behind the control that asked.
@MainActor final class ProtectedPrintAnchor {
    weak var view: UIView?
}

struct ProtectedPrintAnchorView: UIViewRepresentable {
    let anchor: ProtectedPrintAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}

enum ProtectedPrintOutcome {
    case sent, cancelled, failed
}

/// Plain text through the system print sheet, only when the member chose it.
@MainActor enum ProtectedPrint {
    /// One print job; the shared controller is this job's only while it still holds its formatter.
    @MainActor final class Job {
        fileprivate let formatter: UISimpleTextPrintFormatter
        fileprivate let done: @MainActor (ProtectedPrintOutcome) -> Void
        fileprivate init(formatter: UISimpleTextPrintFormatter, done: @escaping @MainActor (ProtectedPrintOutcome) -> Void) {
            self.formatter = formatter
            self.done = done
        }
    }

    private static var current: Job?

    static var available: Bool { UIPrintInteractionController.isPrintingAvailable }

    /// Opens the sheet and returns its job, or nil after reporting `.failed`; `done` never fires for a job already ended.
    @discardableResult
    static func present(_ text: String, jobName: String, from anchor: ProtectedPrintAnchor,
                        done: @escaping @MainActor (ProtectedPrintOutcome) -> Void) -> Job? {
        // A sheet another screen left open is closed and told so before this one takes the controller.
        if let earlier = current {
            end(earlier)
            earlier.done(.cancelled)
        }
        let controller = UIPrintInteractionController.shared
        // Another part of the system holds the shared controller; it is not ours to take.
        guard controller.printFormatter == nil else { done(.failed); return nil }
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let view = anchor.view
        // On iPad the sheet needs an attached view to point from; the phone presentation is not a fallback there.
        if pad, view?.window == nil { done(.failed); return nil }
        let info = UIPrintInfo.printInfo()
        info.outputType = .grayscale
        info.jobName = jobName
        controller.printInfo = info
        controller.showsNumberOfCopies = true
        let formatter = UISimpleTextPrintFormatter(text: text)
        formatter.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        formatter.perPageContentInsets = UIEdgeInsets(top: 54, left: 54, bottom: 54, right: 54)
        controller.printFormatter = formatter
        let job = Job(formatter: formatter, done: done)
        current = job
        let finished: UIPrintInteractionController.CompletionHandler = { _, completed, error in
            // A callback for a job already ended or replaced changes nothing.
            guard current === job else { return }
            release(job)
            done(error != nil ? .failed : completed ? .sent : .cancelled)
        }
        let shown: Bool
        if pad, let view {
            shown = controller.present(from: view.bounds, in: view, animated: true, completionHandler: finished)
        } else {
            shown = controller.present(animated: true, completionHandler: finished)
        }
        guard shown else {
            if current === job { release(job) }
            done(.failed)
            return nil
        }
        return job
    }

    /// Closes `job`'s sheet without printing and drops its text, whether or not the system calls back.
    static func end(_ job: Job) {
        guard current === job else { return }
        // Cleared first, so a completion the dismissal triggers is ignored.
        current = nil
        let controller = UIPrintInteractionController.shared
        guard controller.printFormatter === job.formatter else { return }
        controller.dismiss(animated: false)
        controller.printFormatter = nil
    }

    private static func release(_ job: Job) {
        let controller = UIPrintInteractionController.shared
        if controller.printFormatter === job.formatter { controller.printFormatter = nil }
        if current === job { current = nil }
    }
}
