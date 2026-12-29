import CryptoKit
import Foundation

/// Where an unsaved editor draft belongs: the server, the member, the workspace and the record.
struct EditorDraftScope: Equatable, Sendable {
    var origin: String
    var owner: WorkspaceOwner
    var resource: String

    init?(owner: WorkspaceOwner?, resource: String) {
        guard let owner, !owner.userID.isEmpty, !owner.orgID.isEmpty, !resource.isEmpty else { return nil }
        origin = APIClient.originKey()
        self.owner = owner
        self.resource = resource
    }
}

/// Unsaved drafts at `Application Support/<folder>/<ownerKey>/<digest>.json` (no raw ids in paths, as `AccountDrafts.purge(owner:)` expects), backup-excluded and complete-protected.
@MainActor
enum EditorDraftVault {
    struct Record: Codable {
        var origin: String
        var user: String
        var org: String
        var resource: String
        /// The server version the draft was edited from.
        var base: String
        var savedAt: Date
        var draft: WorkspaceDocument
    }

    private static var sweptLegacy = false

    private nonisolated static func root(_ folder: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(folder, isDirectory: true)
    }

    private static func file(_ folder: String, _ scope: EditorDraftScope) -> URL? {
        let owner = AccountDrafts.ownerKey(scope.owner.userID)
        // `AccountDrafts.purge` refuses short keys, so a draft it could not remove is never written.
        guard owner.count >= 8, let root = root(folder) else { return nil }
        return root.appendingPathComponent(owner, isDirectory: true).appendingPathComponent(fileName(scope))
    }

    /// The file a draft for `scope` is filed under: a digest of server, workspace and record, never a raw id.
    nonisolated static func fileName(_ scope: EditorDraftScope) -> String {
        SHA256.hash(data: Data([scope.origin, scope.owner.orgID, scope.resource].joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// The names of the drafts filed in `folder` for `owner`, listed off the main actor; nothing is opened or decoded.
    nonisolated static func storedNames(_ folder: String, owner: WorkspaceOwner) async -> Set<String> {
        let key = AccountDrafts.ownerKey(owner.userID)
        guard key.count >= 8, let root = root(folder) else { return [] }
        let directory = root.appendingPathComponent(key, isDirectory: true)
        return await Task.detached(priority: .utility) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return Set(names.filter { $0.hasSuffix(".json") })
        }.value
    }

    /// What is filed for `scope`: nothing, a bound record, or an unreadable file (locked, corrupt or bound elsewhere). Unlike `read`, never removes anything.
    enum Presence {
        case absent
        case present(Record)
        case unreadable
    }

    static func inspect(_ folder: String, _ scope: EditorDraftScope) -> Presence {
        guard let url = file(folder, scope) else { return .unreadable }
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(Record.self, from: data),
              record.origin == scope.origin, record.user == scope.owner.userID, record.org == scope.owner.orgID,
              record.resource == scope.resource else { return .unreadable }
        return .present(record)
    }

    /// Removes the file for `scope` and says whether it is gone, checked on disk rather than assumed.
    @discardableResult
    static func remove(_ folder: String, _ scope: EditorDraftScope) -> Bool {
        guard let url = file(folder, scope) else { return false }
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { try? manager.removeItem(at: url) }
        return !manager.fileExists(atPath: url.path)
    }

    /// Writes only while `scope` is still the signed-in member's open workspace on the same server.
    @discardableResult
    static func write(_ folder: String, _ scope: EditorDraftScope, base: String, draft: WorkspaceDocument,
                      current: WorkspaceOwner?) -> Bool {
        guard current == scope.owner, APIClient.originKey() == scope.origin, let url = file(folder, scope),
              let root = root(folder) else { return false }
        sweepLegacy()
        let record = Record(origin: scope.origin, user: scope.owner.userID, org: scope.owner.orgID, resource: scope.resource,
                            base: base, savedAt: .now, draft: draft)
        do {
            let manager = FileManager.default
            let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: protection)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var backupRoot = root
            try? backupRoot.setResourceValues(excluded)
            let data = try JSONEncoder().encode(record)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            return false
        }
    }

    /// The draft filed for `scope`, only when every part of its binding matches.
    static func read(_ folder: String, _ scope: EditorDraftScope) -> Record? {
        guard let url = file(folder, scope), let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        guard record.origin == scope.origin, record.user == scope.owner.userID, record.org == scope.owner.orgID,
              record.resource == scope.resource, !record.draft.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return record
    }

    static func clear(_ folder: String, _ scope: EditorDraftScope?) {
        guard let scope, let url = file(folder, scope) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Earlier builds filed drafts without the server or member; they can't be attributed, so they go.
    private static func sweepLegacy() {
        guard !sweptLegacy else { return }
        sweptLegacy = true
        let manager = FileManager.default
        if let root = root("FormDrafts"), let items = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "json" { try? manager.removeItem(at: item) }
        }
        if let root = root("AutomationDrafts"), let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for folder in folders {
                guard let items = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
                for item in items where item.lastPathComponent.hasPrefix("automation-draft-") { try? manager.removeItem(at: item) }
                if (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? manager.removeItem(at: folder) }
            }
        }
    }
}
