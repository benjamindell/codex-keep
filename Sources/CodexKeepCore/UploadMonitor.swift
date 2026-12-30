import Foundation
import Network

struct UploadProbe {
    enum State: Equatable {
        case confirmed, uploading, waiting, unknown, paused, conflict, error(Int)
        var label: String {
            switch self {
            case .confirmed: "uploaded"
            case .waiting: "waiting"
            case .uploading: "uploading"
            case .unknown: "unverified"
            case .paused: "paused"
            case .conflict: "conflict"
            case .error(let code): "iCloud error \(code)"
            }
        }
    }

    struct Reading {
        let state: State
        var version = ""
        var canMove = false
        var canRefresh = false
        var canRecoverService = false
    }

    var read: (URL) -> Reading
    var online: () -> Bool = {
        guard FileManager.default.ubiquityIdentityToken != nil else { return false }
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let ready = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { _ in ready.signal() }
        monitor.start(queue: .global(qos: .utility))
        return ready.wait(timeout: .now() + 2) == .success && monitor.currentPath.status == .satisfied
    }

    static func forDestination(_ folder: URL) -> Self? {
        let root = folder.resolvingSymlinksInPath()
        guard root.path.contains("/Library/Mobile Documents/") ||
                FileManager.default.isUbiquitousItem(at: root) ||
                FileManager.default.isUbiquitousItem(at: root.deletingLastPathComponent()) else { return nil }
        return Self(read: inspect)
    }

    private static func inspect(_ file: URL) -> Reading {
        // Use a fresh URL and query the progress flags together or File Provider can omit errors.
        let url = URL(fileURLWithPath: file.path)
        var keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
            .isUbiquitousItemKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey,
            .ubiquitousItemUploadingErrorKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingStatusKey
        ]
        if #available(macOS 26, *) { keys.insert(.ubiquitousItemIsSyncPausedKey) }
        guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true || v.isDirectory == true,
              v.isSymbolicLink == false, v.isUbiquitousItem == true,
              let date = v.contentModificationDate else { return Reading(state: .unknown) }
        let size = v.fileSize ?? 0
        let version = "\(date.timeIntervalSinceReferenceDate.bitPattern)-\(size)"
        var paused: Bool?
        if #available(macOS 26, *) { paused = v.ubiquitousItemIsSyncPaused }
        let state: State
        if v.ubiquitousItemHasUnresolvedConflicts == true { state = .conflict }
        else if paused == true { state = .paused }
        else if let error = v.ubiquitousItemUploadingError { state = .error((error as NSError).code) }
        else if v.ubiquitousItemIsUploading == true { state = .uploading }
        else if v.ubiquitousItemIsUploaded == true { state = .confirmed }
        else if v.ubiquitousItemIsUploaded == false { state = .waiting }
        else { state = .unknown }
        let idle = paused == false && v.ubiquitousItemHasUnresolvedConflicts == false
            && v.ubiquitousItemIsUploading == false && v.ubiquitousItemIsDownloading == false
            && v.ubiquitousItemIsUploaded == false && v.ubiquitousItemDownloadingStatus == .current
        let unavailable = state == .error(NSUbiquitousFileUbiquityServerNotAvailable)
            && (v.ubiquitousItemUploadingError as NSError?)?.domain == NSCocoaErrorDomain
        if v.isDirectory == true {
            return Reading(state: .unknown, version: version, canRefresh: idle && (state == .waiting || unavailable))
        }
        guard v.fileSize != nil else { return Reading(state: .unknown) }
        let local = idle && SyncFileReadiness.isMaterialized(url)
        return Reading(state: state, version: version, canMove: local && state == .waiting,
                       canRefresh: local && unavailable,
                       // A server rejection can leave isUploading set alongside error 4355.
                       canRecoverService: paused == false && v.ubiquitousItemHasUnresolvedConflicts == false
                           && v.ubiquitousItemIsDownloading == false && v.ubiquitousItemIsUploaded == false
                           && v.ubiquitousItemDownloadingStatus == .current && (unavailable || state == .waiting))
    }
}

public struct OutstandingUpload: Identifiable, Sendable {
    public let id: String
    public let description: String
    public let needsAttention: Bool
    public let canRetry: Bool
    let version: String
}

public struct UploadReport: Sendable {
    public let summary: String
    public let files: [OutstandingUpload]
    public var needsAttention: Bool { files.contains(where: \.needsAttention) }
}

struct UploadMonitor {
    let machine: URL
    let work: URL
    let probe: UploadProbe
    var archivesOnly = false
    private static let delay: TimeInterval = 30 * 60

    private struct Record: Codable {
        var version: String
        var firstSeen: Date
        var lastSeen: Date
        var idleSince: Date?
        var stalledSince: Date?
    }

    private struct Ledger: Codable {
        var pending: [String: Record] = [:]
        // Keep the attempt even if File Provider briefly reports success then backtracks.
        var attempts: [String: String] = [:]
        // Exchange names are immutable. A timestamp change must not buy another attempt.
        var refreshed: [String: Date]?
    }

    private var ledger: URL { work.appendingPathComponent(".pending-uploads.json") }

    // Read every retained generation, including older blobs that the latest manifest no longer uses.
    private func inventory(_ result: BackupResult) throws -> (paths: Set<String>, unreadable: Set<String>) {
        let fm = FileManager.default
        func children(_ relative: String) throws -> [URL] {
            let dir = machine.appendingPathComponent(relative)
            guard fm.fileExists(atPath: dir.path) else { return [] }
            return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        }
        var paths = Set<String>()
        var unreadable = Set<String>()
        for group in ["Core", "Operational"] {
            for file in try children("Archives/" + group) where file.pathExtension == "zip" {
                let path = "Archives/\(group)/\(file.lastPathComponent)"
                if UploadRepair.managed(path) { paths.insert(path) }
            }
        }
        for file in [result.latestURL, result.dailyURL, archivesOnly ? nil : result.generationURL].compactMap({ $0 }) {
            paths.insert(file.pathComponents.suffix(3).joined(separator: "/"))
        }
        if archivesOnly { return (paths, unreadable) }
        for url in try children("Exchange/Generations") where url.pathExtension == "json" {
            paths.insert("Exchange/Generations/" + url.lastPathComponent)
            guard let manifest = SyncGenerationLayout.read(url, machine: machine) else {
                unreadable.insert("Exchange/Generations/" + url.lastPathComponent)
                continue
            }
            for file in manifest.files {
                paths.insert("Exchange/Blobs/\(file.sha256.prefix(2))/\(file.sha256)")
            }
        }
        for shard in try children("Exchange/Blobs") where shard.lastPathComponent.wholeMatch(of: /[0-9a-f]{2}/) != nil {
            let prefix = "Exchange/Blobs/" + shard.lastPathComponent + "/"
            for file in try children(prefix) where file.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil {
                paths.insert(prefix + file.lastPathComponent)
            }
        }
        if fm.fileExists(atPath: CheckIn.url(machine).path) { paths.insert("Exchange/CheckIn.json") }
        return (paths, unreadable)
    }

    // Only the backup worker records observations or moves files. Opening the menu is read-only.
    func check(_ result: BackupResult, now: Date = Date(), update: Bool, retry: OutstandingUpload? = nil) throws -> UploadReport {
        let inventory = try inventory(result)
        let previous = FileManager.default.fileExists(atPath: ledger.path)
            ? try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: ledger)) : Ledger()
        var next = Ledger(attempts: previous.attempts.filter { inventory.paths.contains($0.key) })
        let parents = Set(inventory.paths.map { ($0 as NSString).deletingLastPathComponent })
        next.refreshed = previous.refreshed?.filter { inventory.paths.contains($0.key) || parents.contains($0.key) } ?? [:]
        var files: [OutstandingUpload] = []
        var candidate: String?
        var refreshes: [(path: String, key: String, version: String)] = []
        var blocked = false
        var recoveryBlocked = false
        for path in inventory.paths.sorted() {
            var item = probe.read(machine.appendingPathComponent(path))
            if inventory.unreadable.contains(path) {
                if item.state == .confirmed { item = .init(state: .unknown, version: item.version) }
                item.canMove = false
                item.canRefresh = false
            }
            guard item.state != .confirmed else { continue }
            let heartbeat = path == "Exchange/CheckIn.json"
            let shared = path.hasPrefix("Exchange/")
            // A newer check-in can replace one whose upload is still unconfirmed.
            var record = previous.pending[path] ?? Record(version: item.version, firstSeen: now, lastSeen: now)
            let refreshed = next.refreshed?[path]
            if !heartbeat && !item.version.isEmpty && item.version != record.version {
                let firstSeen = refreshed == nil ? now : record.firstSeen
                record = Record(version: item.version, firstSeen: firstSeen, lastSeen: now)
            }
            if case .error(let code) = item.state {
                blocked = true
                if code != NSUbiquitousFileUbiquityServerNotAvailable { recoveryBlocked = true }
            }
            if item.state == .paused { recoveryBlocked = true }
            let gap = now.timeIntervalSince(record.lastSeen) > 2.5 * BackupSettings.syncInterval
            if !item.canMove || gap {
                record.idleSince = nil
            }
            if item.canMove && record.idleSince == nil { record.idleSince = now }
            let stalled = shared && item.canRefresh && !item.version.isEmpty && UploadRepair.managed(path)
                && item.state == .error(NSUbiquitousFileUbiquityServerNotAvailable)
            if gap || !stalled { record.stalledSince = nil }
            if stalled && record.stalledSince == nil { record.stalledSince = now }
            if let since = record.stalledSince, now.timeIntervalSince(since) >= Self.delay {
                if let refreshed {
                    let shard = (path as NSString).deletingLastPathComponent
                    if path.hasPrefix("Exchange/Blobs/"), next.refreshed?[shard] == nil,
                       now.timeIntervalSince(refreshed) >= Self.delay {
                        refreshes.append((path, shard, item.version))
                    }
                } else {
                    refreshes.append((path, path, item.version))
                }
            }
            record.lastSeen = now
            let age = max(0, now.timeIntervalSince(record.firstSeen))
            let attempted = next.attempts[path] == record.version
            let eligible = item.canMove && !attempted && !heartbeat && UploadRepair.managed(path)
                && now.timeIntervalSince(record.idleSince ?? now) >= Self.delay
            if eligible && candidate == nil && (retry == nil ? !shared : shared && retry?.id == path && retry?.version == item.version) {
                candidate = path
            }
            next.pending[path] = record
            let label = heartbeat && age < Self.delay ? "checking in" : item.state.label
            let reason = attempted ? " · retry used" : refreshed != nil ? " · timestamp refreshed" : ""
            let elapsed = age < 60 ? "<1 min" : "\(Int(age / 60)) min"
            files.append(OutstandingUpload(id: path, description: "\(label) · \(elapsed)\(reason)",
                needsAttention: age >= Self.delay,
                canRetry: eligible && shared, version: item.version))
        }

        if update {
            if !next.pending.isEmpty || !previous.pending.isEmpty || next.attempts != previous.attempts ||
                next.refreshed != previous.refreshed {
                try JSONEncoder().encode(next).write(to: ledger, options: .atomic)
            }
            if retry == nil, !refreshes.isEmpty, !recoveryBlocked, probe.online() {
                let repair = UploadRepair(machine: machine, work: work)
                var changed = 0
                var directories = Set<String>()
                for request in refreshes {
                    let (path, key, version) = request
                    // File Provider can coalesce several events in the same directory.
                    let directory = (path as NSString).deletingLastPathComponent
                    guard !directories.contains(directory) else { continue }
                    try repair.refresh(path, version: version, parent: path != key, probe: probe) {
                        next.refreshed?[key] = now
                        directories.insert(directory)
                        try JSONEncoder().encode(next).write(to: ledger, options: .atomic)
                        changed += 1
                    }
                    if changed == 4 { break }
                }
                if changed > 0 {
                    let report = try check(result, now: now, update: false)
                    return UploadReport(summary: "\(report.summary) · refreshed \(changed) timestamps", files: report.files)
                }
            }
            if let path = candidate, let record = next.pending[path] {
                guard !blocked, probe.online() else {
                    if retry != nil {
                        throw BackupServiceError.unableToPublishBackup("Retry deferred. Check the network and iCloud errors.")
                    }
                    return UploadReport(summary: "iCloud · \(files.count) awaiting confirmation · retry deferred", files: files)
                }
                let repair = UploadRepair(machine: machine, work: work)
                try repair.retry(path, version: record.version, probe: probe) {
                    next.attempts[path] = record.version
                    try JSONEncoder().encode(next).write(to: ledger, options: .atomic)
                }
                return try check(result, now: now, update: false)
            }
        }
        let service = archivesOnly ? "iCloud backups" : "iCloud"
        let summary = files.isEmpty ? (archivesOnly ? "iCloud backups confirmed" : "iCloud uploads confirmed") : "\(service) · \(files.count) awaiting confirmation"
        return UploadReport(summary: summary, files: files)
    }
}
