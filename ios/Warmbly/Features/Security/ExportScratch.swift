import Foundation
import os

/// The app's own export staging folders in the temporary directory, and one sweep of those an earlier process left.
enum ExportScratch {
    /// The exact folder families; a name is ours only as prefix plus a canonical UUID.
    enum Kind: String, CaseIterable {
        case protected = "protected-export-"
        case form = "form-export-"
        case domains = "domains-"
    }

    private struct State {
        var swept = false
        var attempts = 0
        /// Folders this process made; the sweep never touches them, whatever the order.
        var made = Set<String>()
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// A new protected folder excluded from backup; removed again if either cannot be set.
    static func makeFolder(_ kind: Kind, id: UUID = UUID()) throws -> URL {
        let manager = FileManager.default
        let name = kind.rawValue + id.uuidString
        let folder = manager.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try state.withLock { state in
            sweep(&state)
            state.made.insert(name)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                        attributes: [.protectionKey: FileProtectionType.complete])
        }
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try excluded.setResourceValues(values)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
        return folder
    }

    /// Removes leftovers of earlier processes once; called at launch and on activation, retried only while the folder can't be read.
    static func sweepLeftovers() {
        state.withLock { sweep(&$0) }
    }

    private static func sweep(_ state: inout State) {
        guard !state.swept, state.attempts < 5 else { return }
        state.attempts += 1
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        // Unreadable before the first unlock; the next activation tries again.
        guard let items = try? manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: keys) else { return }
        var clean = true
        for item in items where isOurs(item.lastPathComponent) && !state.made.contains(item.lastPathComponent) {
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            do { try manager.removeItem(at: item) } catch { clean = false }
        }
        state.swept = clean
    }

    private static func isOurs(_ name: String) -> Bool {
        Kind.allCases.contains { kind in
            guard name.hasPrefix(kind.rawValue) else { return false }
            let rest = String(name.dropFirst(kind.rawValue.count))
            return UUID(uuidString: rest)?.uuidString == rest
        }
    }
}
