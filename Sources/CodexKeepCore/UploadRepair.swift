import Foundation

/// Move one immutable file at a time. Never replace a file that appeared at either name.
struct UploadRepair {
    let machine: URL
    let work: URL

    struct Journal: Codable {
        let path: String
        let id: UUID
        let digest: String
    }

    var journal: URL { work.appendingPathComponent(".upload-recovery.json") }

    static func managed(_ path: String) -> Bool {
        path.wholeMatch(of: /Archives\/(Core|Operational)\/[0-9]{4}-[0-9]{2}-[0-9]{2}\.zip/) != nil ||
        path.wholeMatch(of: /Exchange\/Generations\/[0-9]{8}-[0-9]{6}-[0-9]{3}-[A-F0-9-]{36}\.json/) != nil ||
        path.wholeMatch(of: /Exchange\/Blobs\/[0-9a-f]{2}\/[0-9a-f]{64}/) != nil
    }

    private func urls(_ entry: Journal) throws -> (URL, URL) {
        let root = machine.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(entry.path)
        let temp = file.deletingLastPathComponent().appendingPathComponent("Keep-Retry-\(entry.id.uuidString).tmp")
        guard Self.managed(entry.path), file.resolvingSymlinksInPath().path == file.path,
              temp.resolvingSymlinksInPath().path == temp.path else {
            throw BackupServiceError.unableToPublishBackup("Unsafe iCloud retry path.")
        }
        return (file, temp)
    }

    private func belongsToKeep(_ file: URL, digest: String) throws -> Bool {
        if file.pathExtension == "json" { return SyncGenerationLayout.read(file, machine: machine) != nil }
        if file.pathExtension != "zip" {
            return digest == file.lastPathComponent && file.deletingLastPathComponent().lastPathComponent == String(digest.prefix(2))
        }
        // A dated filename alone doesn't identify an archive produced by this Mac.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", file.path, "manifest.json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        struct Owner: Decodable { let appName, machineName: String }
        let owner = try? JSONDecoder().decode(Owner.self, from: data)
        return process.terminationStatus == 0 && owner?.appName == "Codex Keep" && owner?.machineName == machine.lastPathComponent
    }

    func retry(_ path: String, version: String, probe: UploadProbe, markAttempt: () throws -> Void) throws {
        let id = UUID()
        let (file, temp) = try urls(Journal(path: path, id: id, digest: ""))
        func stillIdle() -> Bool {
            let current = probe.read(file)
            return current.canMove && current.version == version && SyncFileReadiness.isMaterialized(file)
        }
        guard stillIdle() else { return }
        let digest = try BackupService.sha256(for: file)
        guard try belongsToKeep(file, digest: digest) else {
            throw BackupServiceError.unableToPublishBackup("Could not verify ownership or contents of \(path). Retry skipped.")
        }
        guard stillIdle() else { return }
        let entry = Journal(path: path, id: id, digest: digest)
        try markAttempt()
        try JSONEncoder().encode(entry).write(to: journal, options: .withoutOverwriting)
        do {
            try move(file, to: temp, allowed: stillIdle)
            // Allow File Provider to observe the temporary name without holding the coordination lock.
            let checks = file.pathExtension == "zip" ? 120 : 20
            for _ in 0..<checks {
                let state = probe.read(temp).state
                if state != .waiting && state != .uploading && state != .unknown { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
        } catch {
            try restoreIfNeeded()
            throw error
        }
        try restoreIfNeeded()
    }

    // Called before backup publication, even after a crash just before or after either move.
    func restoreIfNeeded() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: journal.path) else { return }
        let entry = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journal))
        let (file, temp) = try urls(entry)
        func matches(_ url: URL) throws -> Bool {
            try SyncFileReadiness.isMaterialized(url) && BackupService.sha256(for: url) == entry.digest
        }
        if fm.fileExists(atPath: temp.path) {
            guard !fm.fileExists(atPath: file.path), try matches(temp) else {
                throw BackupServiceError.unableToPublishBackup("Check \(entry.path) and \(temp.lastPathComponent). Recovery stopped without overwriting either file.")
            }
            try move(temp, to: file) { true }
        }
        guard try matches(file) else {
            throw BackupServiceError.unableToPublishBackup("Could not verify \(entry.path) after iCloud retry.")
        }
        try fm.removeItem(at: journal)
    }

    private func move(_ from: URL, to: URL, allowed: () -> Bool) throws {
        let coordinator = NSFileCoordinator()
        var failure: NSError?
        var moved = false
        coordinator.coordinate(writingItemAt: from, options: .forMoving, writingItemAt: to, options: [],
                               error: &failure) { source, destination in
            guard source.path == from.path, destination.path == to.path, allowed() else { return }
            coordinator.item(at: source, willMoveTo: destination)
            guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { return }
            coordinator.item(at: source, didMoveTo: destination)
            moved = true
        }
        if let failure { throw failure }
        if !moved { throw BackupServiceError.unableToPublishBackup("Could not safely move \(from.lastPathComponent) for iCloud retry.") }
    }
}
