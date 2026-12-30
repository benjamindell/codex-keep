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
        let root = settings.exchangeRoot
        let machine = root.appendingPathComponent(record.machine)
        let file = url(machine)
        let state = FileManager.default.fileExists(atPath: file.path)
            ? UploadProbe.forDestination(machine)?.read(file).state : nil
        try publish(record, in: machine, state: state ?? .confirmed)
        guard settings.directSync == nil else { return }
        for peer in settings.trustedMachineNames {
            SyncFileReadiness.request(url(root.appendingPathComponent(peer)))
        }
    }

    // A missed check-in should not create a new iCloud version every five minutes.
    static func publish(_ record: Self, in machine: URL, state: UploadProbe.State) throws {
        guard state != .paused, state != .conflict else { return }
        if state != .confirmed, let previous = read(machine),
           previous.generation == record.generation, previous.secondary == record.secondary,
           record.checked.timeIntervalSince(previous.checked) < 30 * 60 { return }
        try JSONEncoder().encode(record).write(to: url(machine), options: .atomic)
    }

    public static func uploadStatus(settings: BackupSettings, result: BackupResult,
                                    update: Bool = false, retry: OutstandingUpload? = nil) throws -> UploadReport {
        let machine = URL(fileURLWithPath: settings.destinationRootPath).standardizedFileURL
            .appendingPathComponent(Machine.currentName(), isDirectory: true)
        guard let probe = UploadProbe.forDestination(machine) else {
            return UploadReport(summary: "Local folder", files: [])
        }
        return try UploadMonitor(machine: machine, work: settings.workRoot, probe: probe, archivesOnly: settings.directSync != nil)
            .check(result, update: update, retry: retry)
    }
}
