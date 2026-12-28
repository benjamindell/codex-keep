import Foundation

public struct CheckIn: Codable, Sendable {
    let machine: String
    let checked: Date
    let generation: String
    let secondary: Bool

    static func url(_ machineRoot: URL) -> URL {
        SyncGenerationLayout.rootURL(in: machineRoot).appendingPathComponent("CheckIn.json")
    }

    static func read(_ machineRoot: URL) -> Self? {
        let file = url(machineRoot)
        guard SyncFileReadiness.isMaterialized(file),
              let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.machine == machineRoot.lastPathComponent else { return nil }
        return record
    }

    public static func publish(settings: BackupSettings, result: BackupResult) throws {
        guard let generation = result.generationURL else { return }
        let record = Self(machine: result.manifest.machineName, checked: result.manifest.createdAt,
                          generation: generation.lastPathComponent, secondary: settings.secondaryMachineMode)
        let root = URL(fileURLWithPath: settings.destinationRootPath)
        try JSONEncoder().encode(record).write(to: url(root.appendingPathComponent(record.machine)), options: .atomic)
        for peer in settings.trustedMachineNames {
            SyncFileReadiness.request(url(root.appendingPathComponent(peer)))
        }
    }

    public static func uploadStatus(result: BackupResult) -> (String, Bool) {
        guard let generation = result.generationURL else { return ("Waiting for sync files", true) }
        let machine = generation.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = [result.latestURL, result.dailyURL, result.generationURL, url(machine)].compactMap { $0 }
        guard machine.path.contains("/Library/Mobile Documents/") || FileManager.default.isUbiquitousItem(at: machine)
        else { return ("Local folder", false) }
        var pending = 0
        var problem: NSError?
        var targets = files
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard SyncFileReadiness.isMaterialized(generation),
              let data = try? Data(contentsOf: generation),
              let manifest = try? decoder.decode(BackupManifest.self, from: data),
              read(machine)?.generation == generation.lastPathComponent else {
            return ("Waiting to verify iCloud sync files", true)
        }
        let blobs = SyncGenerationLayout.blobsURL(in: machine)
        targets += Set(manifest.files.map(\.sha256)).map { SyncGenerationLayout.blobURL(for: $0, in: blobs) }
        for target in targets {
            let url = URL(fileURLWithPath: target.path)
            // File Provider can omit an upload error unless the same request
            // also asks for the item's iCloud and in-progress flags.
            let status = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemIsUploadingKey,
                .ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey
            ])
            if status?.ubiquitousItemIsUploaded != true {
                pending += 1
                if let error = status?.ubiquitousItemUploadingError { problem = error as NSError }
            }
        }
        if let problem { return ("iCloud error \(problem.code) · \(pending) pending", true) }
        if pending > 0 { return ("iCloud · \(pending) awaiting upload", true) }
        let time = result.manifest.createdAt.formatted(date: .abbreviated, time: .shortened)
        return ("iCloud confirmed for \(time)", false)
    }
}
