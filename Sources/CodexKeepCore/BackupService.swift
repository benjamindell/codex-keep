import CryptoKit
import Foundation

public enum BackupServiceError: LocalizedError, Equatable {
    case destinationInsideSource(source: String, destination: String)
    case unableToPublishBackup(String)

    public var errorDescription: String? {
        switch self {
        case let .destinationInsideSource(source, destination):
            "Backup destination \(destination) cannot be inside source \(source)."
        case let .unableToPublishBackup(message):
            "Could not publish the backup: \(message)"
        }
    }
}

public final class BackupService {
    private let fileManager: FileManager
    var probeForDestination: (URL) -> UploadProbe? = UploadProbe.forDestination
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func runBackup(
        settings: BackupSettings,
        items: [BackupItem] = DefaultBackupItems.items(),
        now: Date = Date(),
        forceDaily: Bool = false
    ) throws -> BackupResult {
        let machineRoot = URL(fileURLWithPath: settings.destinationRootPath).standardizedFileURL
            .appendingPathComponent(Machine.currentName(), isDirectory: true)
        let work = settings.workRoot
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let uploads = probeForDestination(machineRoot)
        if uploads != nil { try UploadRepair(machine: machineRoot, work: work).restoreIfNeeded() }
        let selection = SyncSelection(settings: settings, items: items)
        let archives = ArchiveStore(machineRoot: machineRoot, work: work, now: now, uploads: uploads)
        var warnings: [String] = []
        let existingCore = forceDaily ? nil : archives.checkedToday("Core", warnings: &warnings)
        if existingCore == nil {
            do {
                try BackupRetentionPolicy.pruneMachineRoot(work, fileManager: fileManager, now: now)
            } catch {
                warnings.append("Local housekeeping failed. \(error.localizedDescription)")
            }
        }
        let staging = work.appendingPathComponent(".staging-\(UUID().uuidString)")
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: staging) }
        let enabled = items.filter(settings.isEnabled)
        let operational = enabled.filter(settings.usesOperationalArchive)

        // Between backups, leave automation history and other backup-only files untouched.
        let inputs = existingCore == nil ? enabled.filter { !settings.usesOperationalArchive($0) } : selection.items
        let coreURL = staging.appendingPathComponent("Core")
        let manifest = try stage(inputs, at: coreURL, settings: settings, now: now)
        var result = BackupResult(manifest: manifest, latestURL: existingCore)

        // Failed archives have no successful receipt for today. Retry them on the next check
        // without blocking trusted-machine sync or the other archive.
        if existingCore == nil {
            do {
                result.latestURL = try archives.publish(manifest, from: coreURL, group: "Core")
            } catch {
                result.manifest.warnings.append("Core backup failed. \(error.localizedDescription)")
            }
        }
        if !operational.isEmpty {
            do {
                if !forceDaily, let existing = archives.checkedToday("Operational", warnings: &warnings) {
                    result.dailyURL = existing
                } else {
                    let dailyURL = staging.appendingPathComponent("Operational")
                    let data = try stage(operational, at: dailyURL, settings: settings, now: now)
                    result.dailyURL = try archives.publish(data, from: dailyURL, group: "Operational")
                    result.manifest.warnings += data.warnings
                }
            } catch {
                result.manifest.warnings.append("Operational backup failed. \(error.localizedDescription)")
            }
        }
        result.manifest.warnings += warnings

        // Never publish an incomplete set of shared files as a new sync generation.
        let sharedIDs = Set(selection.items.map(\.id))
        guard !manifest.items.contains(where: { $0.status == .failed && sharedIDs.contains($0.id) }) else {
            throw BackupServiceError.unableToPublishBackup(manifest.warnings.joined(separator: "\n"))
        }
        let publication = try publishSyncGeneration(
            in: settings.exchangeRoot.appendingPathComponent(Machine.currentName()), from: coreURL,
            manifest: manifest, now: now, migrationSource: settings.directSync == nil ? nil : machineRoot,
            selection: selection, approvals: settings.approvedGrowth
        )
        result.growthReviews = publication.holds
        result.generationURL = publication.url.resolvingSymlinksInPath()
        return result
    }

    private func stage(_ items: [BackupItem], at stagingURL: URL, settings: BackupSettings, now: Date) throws -> BackupManifest {
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        let machineName = Machine.currentName()
        var warnings: [String] = []
        var manifestItems: [BackupManifestItem] = []
        var manifestFiles: [BackupManifestFile] = []

        for item in items {
            let sourceURL = URL(fileURLWithPath: item.sourcePath).standardizedFileURL
            let destinationURL = stagingURL.appendingRelativePath(item.destinationPath)

            do {
                try validateDestination(destinationURL, isNotInside: sourceURL)

                guard fileManager.fileExists(atPath: sourceURL.path) else {
                    let warning = "\(item.displayName) was not found at \(sourceURL.path)."
                    if item.required {
                        warnings.append(warning)
                    }

                    manifestItems.append(BackupManifestItem(
                        id: item.id,
                        displayName: item.displayName,
                        sourcePath: sourceURL.path,
                        destinationPath: destinationURL.path,
                        status: .missing,
                        fileCount: 0,
                        byteCount: 0,
                        message: warning
                    ))
                    continue
                }

                try fileManager.createDirectory(
                    at: destinationURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                let stats = try copyItem(from: sourceURL, to: destinationURL, item: item)
                manifestFiles.append(contentsOf: try fileRecords(
                    for: item,
                    sourceURL: sourceURL,
                    backupURL: destinationURL
                ))

                manifestItems.append(BackupManifestItem(
                    id: item.id,
                    displayName: item.displayName,
                    sourcePath: sourceURL.path,
                    destinationPath: destinationURL.path,
                    status: .copied,
                    fileCount: stats.fileCount,
                    byteCount: stats.byteCount,
                    message: nil
                ))
            } catch {
                warnings.append("\(item.displayName) failed: \(error.localizedDescription)")
                manifestItems.append(BackupManifestItem(
                    id: item.id,
                    displayName: item.displayName,
                    sourcePath: item.sourcePath,
                    destinationPath: destinationURL.path,
                    status: .failed,
                    fileCount: 0,
                    byteCount: 0,
                    message: error.localizedDescription
                ))
            }
        }

        let manifest = BackupManifest(
            appName: "Codex Keep",
            schemaVersion: 1,
            createdAt: now,
            machineName: machineName,
            items: manifestItems,
            files: manifestFiles.sorted { first, second in
                first.backupRelativePath.localizedStandardCompare(second.backupRelativePath) == .orderedAscending
            },
            tombstones: manifestTombstones(from: settings, copiedFiles: manifestFiles),
            warnings: warnings,
            secondaryMachineMode: settings.secondaryMachineMode
        )

        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: stagingURL.appendingPathComponent("manifest.json"), options: .atomic)
        return manifest
    }

    private func publishSyncGeneration(
        in machineRoot: URL,
        from stagingURL: URL,
        manifest: BackupManifest,
        now: Date,
        migrationSource: URL?, selection: SyncSelection,
        approvals: [String: String]
    ) throws -> (url: URL, holds: [GrowthReview]) {
        let generationsURL = SyncGenerationLayout.generationsURL(in: machineRoot)
        let blobsURL = SyncGenerationLayout.blobsURL(in: machineRoot)
        try fileManager.createDirectory(at: generationsURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: blobsURL, withIntermediateDirectories: true)

        let previousURL = try fileManager.contentsOfDirectory(at: generationsURL, includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles).filter { $0.pathExtension == "json" }.max { $0.lastPathComponent < $1.lastPathComponent }
        let previous = previousURL.flatMap { url -> BackupManifest? in
            guard SyncFileReadiness.isMaterialized(url, fileManager: fileManager),
                  let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(BackupManifest.self, from: data)
        }
        let candidates = manifest.files.filter { selection.contains($0.backupRelativePath) }
        // Carry forward only the growth baseline. Never use the cloud generation as a direct publication.
        let baseline = previous ?? migrationSource.flatMap { source -> BackupManifest? in
            guard let check = CheckIn.read(source), check.generation == (check.generation as NSString).lastPathComponent else { return nil }
            return SyncGenerationLayout.read(SyncGenerationLayout.generationsURL(in: source)
                .appendingPathComponent(check.generation), machine: source)
        }
        let holds = GrowthReview.holds(candidates, previous: baseline?.files ?? [], approvals: approvals)
        let held = Set(holds.map(\.id))
        let syncableFiles = candidates.filter { !held.contains(GrowthReview.group($0.backupRelativePath)) }
        for file in syncableFiles {
            try publishSyncBlob(
                for: file,
                from: stagingURL,
                blobsURL: blobsURL, verifyLocal: migrationSource != nil
            )
        }

        let syncManifest = BackupManifest(
            appName: manifest.appName,
            schemaVersion: manifest.schemaVersion,
            createdAt: manifest.createdAt,
            machineName: manifest.machineName,
            items: [],
            files: syncableFiles,
            tombstones: manifest.tombstones.filter {
                selection.contains($0.backupRelativePath) && !held.contains(GrowthReview.group($0.backupRelativePath))
            },
            warnings: [],
            secondaryMachineMode: manifest.secondaryMachineMode
        )
        if let previous, let previousURL,
           previous.machineName == manifest.machineName,
           previous.secondaryMachineMode == manifest.secondaryMachineMode,
           // ISO 8601 in the manifest drops subsecond precision from in-memory deletion dates.
           try encoder.encode(previous.tombstones) == encoder.encode(syncManifest.tombstones),
           previous.files.elementsEqual(syncableFiles, by: {
               $0.backupRelativePath == $1.backupRelativePath && $0.sha256 == $1.sha256
           }) {
            // The previous publication may have deferred cleanup while uploading.
            try pruneSyncGenerations(in: generationsURL, blobsURL: blobsURL)
            return (previousURL, holds)
        }
        let generationFileName = SyncGenerationLayout.generationFileName(now: now)
        let generationURL = generationsURL.appendingPathComponent(generationFileName)
        let temporaryGenerationURL = generationsURL
            .appendingPathComponent(".publish-\(UUID().uuidString).json")

        do {
            try encoder.encode(syncManifest).write(to: temporaryGenerationURL, options: .atomic)
            try fileManager.moveItem(at: temporaryGenerationURL, to: generationURL)
            try pruneSyncGenerations(in: generationsURL, blobsURL: blobsURL)
            return (generationURL, holds)
        } catch {
            if fileManager.fileExists(atPath: temporaryGenerationURL.path) {
                try? fileManager.removeItem(at: temporaryGenerationURL)
            }
            throw BackupServiceError.unableToPublishBackup(
                "Could not publish the committed sync generation: \(error.localizedDescription)"
            )
        }
    }

    private func publishSyncBlob(
        for file: BackupManifestFile,
        from stagingURL: URL,
        blobsURL: URL, verifyLocal: Bool
    ) throws {
        let destinationURL = SyncGenerationLayout.blobURL(for: file.sha256, in: blobsURL)
        if fileManager.fileExists(atPath: destinationURL.path) {
            guard verifyLocal,
                try Self.sha256(for: destinationURL) != file.sha256 else { return }
            let source = stagingURL.appendingRelativePath(file.backupRelativePath)
            try Data(contentsOf: source).write(to: destinationURL, options: .atomic)
            return
        }

        let sourceURL = stagingURL.appendingRelativePath(file.backupRelativePath)
        let parentURL = destinationURL.deletingLastPathComponent()
        let temporaryURL = parentURL.appendingPathComponent(".publish-\(UUID().uuidString)")
        try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)

        do {
            try fileManager.copyItem(at: sourceURL, to: temporaryURL)
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
        } catch {
            if fileManager.fileExists(atPath: temporaryURL.path) {
                try? fileManager.removeItem(at: temporaryURL)
            }
            throw error
        }
    }

    func pruneSyncGenerations(in generationsURL: URL, blobsURL: URL) throws {
        let generationURLs = try fileManager.contentsOfDirectory(
            at: generationsURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent > $1.lastPathComponent }

        let limit = SyncGenerationLayout.retainedGenerationCount
        guard generationURLs.count > limit else { return }
        let machine = generationsURL.deletingLastPathComponent().deletingLastPathComponent()
        let uploads = probeForDestination(machine)
        var referencedHashes: Set<String> = []
        var allHashes: Set<String> = []
        for (index, url) in generationURLs.enumerated() {
            guard uploads == nil || uploads?.read(url).state == .confirmed,
                  let manifest = SyncGenerationLayout.read(url, machine: machine) else { return }
            let hashes = manifest.files.map(\.sha256)
            if index < limit { referencedHashes.formUnion(hashes) }
            allHashes.formUnion(hashes)
        }
        // A manifest on its own is not a usable restore point.
        if let uploads {
            for hash in allHashes {
                let blob = SyncGenerationLayout.blobURL(for: hash, in: blobsURL)
                guard uploads.read(blob).state == .confirmed else { return }
            }
        }
        for url in generationURLs.dropFirst(limit) {
            try fileManager.removeItem(at: url)
        }

        guard let shardURLs = try? fileManager.contentsOfDirectory(
            at: blobsURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for shardURL in shardURLs {
            guard let blobURLs = try? fileManager.contentsOfDirectory(
                at: shardURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for blobURL in blobURLs where !referencedHashes.contains(blobURL.lastPathComponent) {
                guard blobURL.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                      uploads == nil || uploads?.read(blobURL).state == .confirmed else { continue }
                try fileManager.removeItem(at: blobURL)
            }
            if (try? fileManager.contentsOfDirectory(atPath: shardURL.path).isEmpty) == true {
                try fileManager.removeItem(at: shardURL)
            }
        }
    }

    private func validateDestination(_ destinationURL: URL, isNotInside sourceURL: URL) throws {
        let source = sourceURL.standardizedFileURL.path
        let destination = destinationURL.standardizedFileURL.path

        if destination == source || destination.hasPrefix(source + "/") {
            throw BackupServiceError.destinationInsideSource(source: source, destination: destination)
        }
    }

    private func copyItem(from sourceURL: URL, to destinationURL: URL, item: BackupItem) throws -> CopyStats {
        var isDirectory: ObjCBool = false
        fileManager.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory)

        let sourceValues = try sourceURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        if sourceValues.isSymbolicLink == true {
            return CopyStats()
        }

        if item.syncsRepositoryDevFiles, isDirectory.boolValue {
            return try copyRepositoryDevFiles(from: sourceURL, to: destinationURL)
        }

        if isDirectory.boolValue {
            return try copyDirectory(from: sourceURL, to: destinationURL, excluding: Set(item.excludedRelativePaths))
        }

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
        let byteCount = try byteCount(for: destinationURL)
        return CopyStats(fileCount: 1, byteCount: byteCount)
    }

    private func copyRepositoryDevFiles(from sourceURL: URL, to destinationURL: URL) throws -> CopyStats {
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        let contents = try fileManager.contentsOfDirectory(
            at: sourceURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: []
        )

        var stats = CopyStats()
        for sourceChild in contents where isRepositoryDevRootItem(sourceChild.lastPathComponent) {
            let destinationChild = destinationURL.appendingPathComponent(sourceChild.lastPathComponent)
            let values = try sourceChild.resourceValues(forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ])

            guard values.isSymbolicLink != true else {
                continue
            }

            if values.isDirectory == true, sourceChild.lastPathComponent == ".vscode" {
                stats.merge(try copyDirectory(from: sourceChild, to: destinationChild, excluding: []))
            } else if values.isRegularFile == true {
                try fileManager.copyItem(at: sourceChild, to: destinationChild)
                stats.fileCount += 1
                stats.byteCount += UInt64(values.fileSize ?? 0)
            }
        }

        stats.merge(try copyRepositoryNamedDevFiles(from: sourceURL, to: destinationURL))
        return stats
    }

    private func isRepositoryDevRootItem(_ fileName: String) -> Bool {
        if fileName == "fabfile_local.py" || fileName == "local_settings.py" || fileName == ".vscode" {
            return true
        }

        return isRepositoryEnvFile(fileName)
    }

    private func isRepositoryEnvFile(_ fileName: String) -> Bool {
        guard fileName == ".env" || fileName.hasPrefix(".env.") else {
            return false
        }

        let excludedNames: Set<String> = [
            ".env.example",
            ".env.sample",
            ".env.template"
        ]
        return !excludedNames.contains(fileName.lowercased())
    }

    private func copyRepositoryNamedDevFiles(from sourceURL: URL, to destinationURL: URL) throws -> CopyStats {
        let includedFileNames: Set<String> = [
            "fabfile_local.py",
            "local_settings.py"
        ]
        guard let enumerator = fileManager.enumerator(
            at: sourceURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return CopyStats()
        }

        var stats = CopyStats()
        let sourcePath = sourceURL.standardizedFileURL.path
        for case let sourceChild as URL in enumerator {
            let values = try sourceChild.resourceValues(forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ])
            let relativePath = relativePath(from: sourcePath, to: sourceChild.standardizedFileURL.path)

            if values.isSymbolicLink == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            if values.isDirectory == true {
                if shouldSkipRepositoryDevDirectory(sourceChild.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }

            guard values.isRegularFile == true,
                  includedFileNames.contains(sourceChild.lastPathComponent),
                  !BackupPathFilter.shouldExclude(relativePath: relativePath)
            else {
                continue
            }

            let destinationChild = destinationURL.appendingRelativePath(relativePath)
            guard !fileManager.fileExists(atPath: destinationChild.path) else {
                continue
            }

            try fileManager.createDirectory(
                at: destinationChild.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: sourceChild, to: destinationChild)
            stats.fileCount += 1
            stats.byteCount += UInt64(values.fileSize ?? 0)
        }

        return stats
    }

    private func shouldSkipRepositoryDevDirectory(_ directoryName: String) -> Bool {
        let excludedNames: Set<String> = [
            ".build",
            ".git",
            ".mypy_cache",
            ".pytest_cache",
            ".ruff_cache",
            ".tox",
            ".venv",
            "__pycache__",
            "build",
            "dist",
            "node_modules",
            "venv"
        ]
        return excludedNames.contains(directoryName.lowercased())
    }

    private func relativePath(from rootPath: String, to childPath: String) -> String {
        guard childPath.hasPrefix(rootPath + "/") else {
            return URL(fileURLWithPath: childPath).lastPathComponent
        }

        return String(childPath.dropFirst(rootPath.count + 1))
    }

    private func copyDirectory(from sourceURL: URL, to destinationURL: URL, excluding excludedPaths: Set<String>) throws -> CopyStats {
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        var stats = CopyStats()
        guard let enumerator = fileManager.enumerator(
            at: sourceURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return stats
        }

        let canonicalSourcePath = sourceURL.resolvingSymlinksInPath().path

        for case let sourceChild as URL in enumerator {
            let resourceValues = try sourceChild.resourceValues(forKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ])
            if resourceValues.isSymbolicLink == true {
                continue
            }

            let canonicalChildPath = sourceChild.resolvingSymlinksInPath().path
            guard canonicalChildPath.hasPrefix(canonicalSourcePath + "/") else {
                continue
            }

            let relativePath = String(canonicalChildPath.dropFirst(canonicalSourcePath.count + 1))
            if shouldExclude(relativePath: relativePath, excludedPaths: excludedPaths) {
                if resourceValues.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            let destinationChild = destinationURL.appendingRelativePath(relativePath)

            if resourceValues.isDirectory == true {
                try fileManager.createDirectory(at: destinationChild, withIntermediateDirectories: true)
            } else {
                try fileManager.createDirectory(
                    at: destinationChild.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try fileManager.copyItem(at: sourceChild, to: destinationChild)
                stats.fileCount += 1
                stats.byteCount += UInt64(resourceValues.fileSize ?? 0)
            }
        }

        return stats
    }

    private func shouldExclude(relativePath: String, excludedPaths: Set<String>) -> Bool {
        if BackupPathFilter.shouldExclude(relativePath: relativePath) {
            return true
        }

        return excludedPaths.contains { excludedPath in
            if relativePath == excludedPath || relativePath.hasPrefix(excludedPath + "/") {
                return true
            }

            if !excludedPath.contains("/") {
                return relativePath.split(separator: "/").contains(Substring(excludedPath))
            }

            return false
        }
    }

    private func byteCount(for url: URL) throws -> UInt64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values.fileSize ?? 0)
    }

    private func fileRecords(
        for item: BackupItem,
        sourceURL: URL,
        backupURL: URL
    ) throws -> [BackupManifestFile] {
        var isDirectory: ObjCBool = false
        fileManager.fileExists(atPath: backupURL.path, isDirectory: &isDirectory)

        if !isDirectory.boolValue {
            return [
                try fileRecord(
                    for: item,
                    sourceURL: sourceURL,
                    backupFileURL: backupURL,
                    relativePath: ""
                )
            ]
        }

        guard let enumerator = fileManager.enumerator(
            at: backupURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        let rootPath = backupURL.standardizedFileURL.path
        var records: [BackupManifestFile] = []
        for case let childURL as URL in enumerator {
            let values = try childURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else {
                continue
            }

            let childPath = childURL.standardizedFileURL.path
            guard childPath.hasPrefix(rootPath + "/") else {
                continue
            }

            let relativePath = String(childPath.dropFirst(rootPath.count + 1))
            guard !BackupPathFilter.shouldExclude(relativePath: relativePath) else {
                continue
            }

            records.append(try fileRecord(
                for: item,
                sourceURL: sourceURL.appendingRelativePath(relativePath),
                backupFileURL: childURL,
                relativePath: relativePath
            ))
        }

        return records
    }

    private func fileRecord(
        for item: BackupItem,
        sourceURL: URL,
        backupFileURL: URL,
        relativePath: String
    ) throws -> BackupManifestFile {
        let values = try backupFileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let backupRelativePath = relativePath.isEmpty
            ? item.destinationPath
            : "\(item.destinationPath)/\(relativePath)"

        return BackupManifestFile(
            itemID: item.id,
            itemDisplayName: item.displayName,
            relativePath: relativePath,
            backupRelativePath: backupRelativePath,
            sourcePath: sourceURL.standardizedFileURL.path,
            byteCount: UInt64(values.fileSize ?? 0),
            sha256: try Self.sha256(for: backupFileURL),
            modifiedAt: values.contentModificationDate
        )
    }

    private func manifestTombstones(
        from settings: BackupSettings,
        copiedFiles: [BackupManifestFile]
    ) -> [SyncTombstone] {
        let copiedPaths = Set(copiedFiles.map(\.backupRelativePath))

        return settings.syncTombstones.values
            .filter { !copiedPaths.contains($0.backupRelativePath) }
            .filter { !BackupPathFilter.shouldExclude(relativePath: $0.backupRelativePath) }
            .sorted { first, second in
                first.backupRelativePath.localizedStandardCompare(second.backupRelativePath) == .orderedAscending
            }
    }

    static func sha256(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        let digest = hash.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private extension URL {
    func appendingRelativePath(_ relativePath: String) -> URL {
        relativePath
            .split(separator: "/")
            .reduce(self) { partialURL, component in
                partialURL.appendingPathComponent(String(component))
            }
    }
}

private struct CopyStats: Equatable {
    var fileCount: Int = 0
    var byteCount: UInt64 = 0

    mutating func merge(_ other: CopyStats) {
        fileCount += other.fileCount
        byteCount += other.byteCount
    }
}
