import CryptoKit
import Foundation

struct ArchiveStore {
    private static let retainedDays = 5
    let machineRoot: URL
    let work: URL
    let now: Date
    var uploads: UploadProbe?
    private let manager = FileManager.default

    private struct Receipt: Codable {
        let checked: String
        let archive: String
        let signature: String
        let itemIDs: [String]
        let size: Int
        var retainedDays: Int?
    }

    private var day: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    private func location(_ group: String) -> URL {
        machineRoot.appendingPathComponent("Archives/\(group)")
    }

    private func receiptURL(_ group: String) -> URL {
        work.appendingPathComponent(".\(group)-receipt.json")
    }

    private func existing(_ group: String) -> (Receipt, URL)? {
        guard let data = try? Data(contentsOf: receiptURL(group)),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return nil }
        let url = location(group).appendingPathComponent(receipt.archive)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == receipt.size else { return nil }
        return (receipt, url)
    }

    func checkedToday(_ group: String, warnings: inout [String]) -> URL? {
        guard let (receipt, url) = existing(group), receipt.checked == day else { return nil }
        // Apply a new limit once on upgrade without rebuilding today's ZIP.
        if receipt.retainedDays != Self.retainedDays || uploads != nil {
            do {
                try applyRetention(to: group, keeping: url)
                guard receipt.retainedDays != Self.retainedDays else { return url }
                var updated = receipt
                updated.retainedDays = Self.retainedDays
                try JSONEncoder().encode(updated).write(to: receiptURL(group), options: .atomic)
            } catch {
                warnings.append("\(group) archive cleanup failed. \(error.localizedDescription)")
            }
        }
        return url
    }

    private func applyRetention(to group: String, keeping archive: URL) throws {
        let files = try manager.contentsOfDirectory(at: location(group), includingPropertiesForKeys: [.isRegularFileKey])
            .filter { url in
                guard url.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.zip/) != nil else { return false }
                return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        guard files.count > Self.retainedDays else { return }
        // A pending day never displaces a confirmed recovery point.
        let confirmed = files.filter { uploads?.read($0).state == .confirmed || uploads == nil }
        for file in confirmed.dropFirst(Self.retainedDays) where file.lastPathComponent != archive.lastPathComponent {
            try manager.removeItem(at: file)
        }
    }

    func publish(_ manifest: BackupManifest, from folder: URL, group: String) throws -> URL {
        guard !manifest.items.contains(where: { $0.status == .failed }) else {
            throw BackupServiceError.unableToPublishBackup(manifest.warnings.joined(separator: "\n"))
        }
        let inventory = manifest.items.map { $0.id + "\0" + $0.status.rawValue }.sorted()
            + manifest.files.map { $0.backupRelativePath + "\0" + $0.sha256 }
        let signature = Data(SHA256.hash(data: Data(inventory.joined(separator: "\0").utf8))).base64EncodedString()
        let directory = location(group)
        let archive: URL
        if let (receipt, url) = existing(group), receipt.signature == signature {
            if receipt.checked == day, receipt.retainedDays == Self.retainedDays { return url }
            archive = url
        } else {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            archive = directory.appendingPathComponent("\(day).zip")
            if let uploads, manager.fileExists(atPath: archive.path), uploads.read(archive).state != .confirmed {
                throw BackupServiceError.unableToPublishBackup("Waiting for iCloud to confirm today's existing \(group) ZIP. Try Back Up Now again after it uploads.")
            }
            let temp = folder.deletingLastPathComponent().appendingPathComponent("\(group).zip")
            try PayloadArchive.create(contentsOf: folder, archiveURL: temp)
            // Finish the entire archive locally before replacing today's recovery point.
            let transfer = directory.appendingPathComponent(".\(UUID().uuidString).zip")
            defer { try? manager.removeItem(at: transfer) }
            try manager.copyItem(at: temp, to: transfer)
            if manager.fileExists(atPath: archive.path) {
                guard uploads == nil || uploads?.read(archive).state == .confirmed else {
                    throw BackupServiceError.unableToPublishBackup("The existing ZIP is still awaiting iCloud confirmation.")
                }
                _ = try manager.replaceItemAt(archive, withItemAt: transfer)
            } else {
                try manager.moveItem(at: transfer, to: archive)
            }
        }
        try applyRetention(to: group, keeping: archive)
        let receipt = Receipt(checked: day, archive: archive.lastPathComponent, signature: signature,
                              itemIDs: manifest.items.map(\.id).sorted(),
                              size: try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1,
                              retainedDays: Self.retainedDays)
        try JSONEncoder().encode(receipt).write(to: receiptURL(group), options: .atomic)
        return archive
    }
}
