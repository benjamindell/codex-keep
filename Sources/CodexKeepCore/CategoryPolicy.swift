import CryptoKit
import Foundation

public struct CategoryChoice: Codable, Equatable, Sendable {
    public var backup: Bool
    public var sync: Bool

    public init(backup: Bool, sync: Bool) {
        self.backup = backup
        self.sync = sync
    }
}

public extension BackupItem {
    var categoryID: String { id.hasPrefix("git-repo-dev-") ? "repositories" : id }

    static func isRepositoryFile(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let name = parts.last, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !BackupPathFilter.shouldExclude(relativePath: path) else { return false }
        if name == "fabfile_local.py" || name == "local_settings.py" || parts.first == ".vscode" { return true }
        return parts.count == 1 && (name == ".env" || name.hasPrefix(".env.")) &&
            ![".env.example", ".env.sample", ".env.template"].contains(name.lowercased())
    }

    var categoryName: String {
        categoryID == "repositories" ? "Local repository files" : displayName
    }

    var allowsSync: Bool {
        !["codex-automations", "codex-config", "codex-visualizations",
          "codex-markdown-operational-data"].contains(categoryID)
    }

    var syncByDefault: Bool {
        ["codex-agents", "codex-rules", "codex-skills", "agent-skills",
         "codex-markdown-memories", "codex-markdown-memories_v2",
         "codex-markdown-instructions", "codex-markdown-prompts"].contains(categoryID)
    }
}

public extension BackupSettings {
    func syncs(_ item: BackupItem) -> Bool {
        guard item.allowsSync, isEnabled(item) else { return false }
        return categoryChoices[item.categoryID]?.sync
            ?? (item.syncsRepositoryDevFiles ? syncRepositoryDevFiles : item.syncByDefault)
    }

    func usesOperationalArchive(_ item: BackupItem) -> Bool {
        !syncs(item) && !item.syncByDefault &&
            (item.id.hasPrefix("codex-markdown-") || item.id == "codex-visualizations")
    }

    mutating func setCategory(_ item: BackupItem, backup: Bool, sync: Bool) {
        categoryChoices[item.categoryID] = CategoryChoice(backup: backup, sync: backup && sync && item.allowsSync)
    }

    // Safety snapshots and backup bookkeeping must never go through iCloud Drive.
    var workRoot: URL {
        let destination = URL(fileURLWithPath: destinationRootPath).standardizedFileURL.resolvingSymlinksInPath()
        if destination.path.contains("/Library/Mobile Documents/") ||
            destination.path.contains("/Library/CloudStorage/") ||
            FileManager.default.isUbiquitousItem(at: destination) {
            let id = SHA256.hash(data: Data(destination.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Codex Keep/Local/\(id)/\(Machine.currentName())")
        }
        return destination.appendingPathComponent(Machine.currentName())
    }
}

struct SyncSelection {
    let items: [BackupItem]

    init(settings: BackupSettings, items: [BackupItem]) {
        self.items = items.filter(settings.syncs)
    }

    func contains(_ path: String) -> Bool {
        guard SyncPathPolicy.isSyncable(path),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                  $0.isEmpty || $0 == ".." || $0 == "."
              }) else { return false }
        return items.contains { item in
            if item.categoryID == "repositories" {
                let prefix = item.destinationPath + "/"
                return path.hasPrefix(prefix) && BackupItem.isRepositoryFile(String(path.dropFirst(prefix.count)))
            }
            return path == item.destinationPath || path.hasPrefix(item.destinationPath + "/")
        }
    }
}

public struct GrowthReview: Equatable, Sendable, Identifiable {
    public let id: String
    public let signature: String
    public let fileCount: Int
    public let bytes: UInt64

    public var summary: String {
        "\(id) · \(fileCount) files · \(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))"
    }

    static func group(_ path: String) -> String {
        let parts = path.split(separator: "/")
        let depth = path.hasPrefix("Git Repos/") ? 4 : parts.dropFirst().first == "skills" ? 3 : 2
        return parts.prefix(depth).joined(separator: "/")
    }

    static func holds(_ files: [BackupManifestFile], previous: [BackupManifestFile], approvals: [String: String]) -> [GrowthReview] {
        let known = Dictionary(previous.map { ($0.backupRelativePath, $0.sha256) }, uniquingKeysWith: { a, _ in a })
        let groups = Dictionary(grouping: files) { group($0.backupRelativePath) }
        return groups.compactMap { name, entries in
            let changes = entries.filter { known[$0.backupRelativePath] != $0.sha256 }
            let bytes = changes.reduce(UInt64(0)) { total, file in
                let sum = total.addingReportingOverflow(file.byteCount)
                return sum.overflow ? UInt64.max : sum.partialValue
            }
            guard changes.count > 100 || bytes > 25 * 1024 * 1024 || changes.contains(where: { $0.byteCount > 10 * 1024 * 1024 }) else { return nil }
            let fingerprint = entries.map { $0.backupRelativePath + "\0" + $0.sha256 }.sorted().joined(separator: "\0")
            let signature = Data(SHA256.hash(data: Data(fingerprint.utf8))).base64EncodedString()
            guard approvals[name] != signature else { return nil }
            return GrowthReview(id: name, signature: signature, fileCount: changes.count, bytes: bytes)
        }.sorted { $0.id < $1.id }
    }
}
