import CryptoKit
import Foundation

struct ArchiveStore {
    let machineRoot: URL
    let work: URL
    let now: Date
    private let manager = FileManager.default

    private struct Receipt: Codable {
        let checked: String
        let archive: String
        let signature: String
        let itemIDs: [String]
        let size: Int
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

    func checkedToday(items: [BackupItem]) -> URL? {
        guard let (receipt, url) = existing("Operational"),
              receipt.checked == day, receipt.itemIDs == items.map(\.id).sorted() else { return nil }
        return url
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
            if receipt.checked == day { return url }
            archive = url
        } else {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            archive = directory.appendingPathComponent("\(day).zip")
            let temp = folder.deletingLastPathComponent().appendingPathComponent("\(group).zip")
            try PayloadArchive.create(contentsOf: folder, archiveURL: temp)
            // Finish the entire archive locally before replacing today's recovery point.
            let transfer = directory.appendingPathComponent(".\(UUID().uuidString).zip")
            defer { try? manager.removeItem(at: transfer) }
            try manager.copyItem(at: temp, to: transfer)
            if manager.fileExists(atPath: archive.path) {
                _ = try manager.replaceItemAt(archive, withItemAt: transfer)
            } else {
                try manager.moveItem(at: transfer, to: archive)
            }
        }
        let names = try manager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.zip/) != nil }
            .sorted(by: >)
        for name in names.dropFirst(7) where name != archive.lastPathComponent {
            try manager.removeItem(at: directory.appendingPathComponent(name))
        }
        let receipt = Receipt(checked: day, archive: archive.lastPathComponent, signature: signature,
                              itemIDs: manifest.items.map(\.id).sorted(),
                              size: try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        try JSONEncoder().encode(receipt).write(to: receiptURL(group), options: .atomic)
        return archive
    }
}
