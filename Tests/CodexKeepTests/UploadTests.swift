import Foundation
import Testing
@testable import CodexKeepCore

private final class Drive {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let service = BackupService()
    var settings: BackupSettings { BackupSettings(destinationRootPath: root.path, enabledItemIDs: ["codex-skills"]) }
    var machine: URL { settings.workRoot }
    var states: [String: UploadProbe.State] = [:]
    var refreshable: Set<String> = []
    var version = "v1"
    var online = true
    var moves = 0
    var probe: UploadProbe {
        UploadProbe(read: { [unowned self] url in
            if url.pathExtension == "tmp" { moves += 1 }
            let state = states[url.lastPathComponent] ?? .confirmed
            return .init(state: state, version: version, canMove: state == .waiting,
                         canRefresh: refreshable.contains(url.lastPathComponent))
        }, online: { [unowned self] in online })
    }

    init() { service.probeForDestination = { [unowned self] _ in probe } }
    deinit { try? FileManager.default.removeItem(at: root) }

    func run(_ index: Int = 0, day: Int = 0, force: Bool = false) throws -> BackupResult {
        let skill = root.appendingPathComponent(".codex/skills/demo/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("skill \(index)".utf8).write(to: skill)
        return try service.runBackup(settings: settings, items: DefaultBackupItems.items(homeDirectory: root),
                                     now: start.addingTimeInterval(Double(day * 86400 + index)), forceDaily: force)
    }

    func check(_ result: BackupResult, _ minutes: Int, retry: OutstandingUpload? = nil) throws -> UploadReport {
        try UploadMonitor(machine: machine, work: machine, probe: probe)
            .check(result, now: start.addingTimeInterval(Double(minutes * 60)), update: true, retry: retry)
    }

    func blob(_ result: BackupResult) throws -> URL {
        let generation = try #require(result.generationURL)
        let hash = try #require(SyncGenerationLayout.read(generation, machine: machine)?.files.first?.sha256)
        return SyncGenerationLayout.blobURL(for: hash, in: SyncGenerationLayout.blobsURL(in: machine))
    }
}

private func modified(_ url: URL) throws -> Date {
    try #require(URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
}

@Test func stalledExchangeRefreshesFileThenItsFolderOnlyOnceWithoutMovingContent() throws {
    let d = Drive()
    let result = try d.run()
    let file = try d.blob(result)
    let folder = file.deletingLastPathComponent()
    let original = try Data(contentsOf: file)
    let old = try modified(file)
    let folderDate = try modified(folder)
    d.states[file.lastPathComponent] = .error(4355)
    d.refreshable = [file.lastPathComponent, folder.lastPathComponent]
    for minute in stride(from: 0, through: 25, by: 5) { _ = try d.check(result, minute) }
    _ = try UploadMonitor(machine: d.machine, work: d.machine, probe: d.probe)
        .check(result, now: d.start.addingTimeInterval(1800), update: false)
    d.online = false
    #expect(try d.check(result, 30).needsAttention)
    #expect(try modified(file) == old)
    d.online = true
    _ = try d.check(result, 35)
    let after = try modified(file)
    #expect(after != old)
    d.version = "changed by timestamp"
    for minute in stride(from: 40, through: 65, by: 5) {
        #expect(try d.check(result, minute).needsAttention)
    }
    #expect(try modified(folder) == folderDate)
    _ = try d.check(result, 70)
    let refreshedFolder = try modified(folder)
    #expect(refreshedFolder != folderDate)
    d.states.removeAll()
    #expect(try d.check(result, 75).files.isEmpty)
    d.states[file.lastPathComponent] = .error(4355)
    for minute in stride(from: 80, through: 150, by: 5) { _ = try d.check(result, minute) }
    #expect(try modified(file) == after)
    #expect(try modified(folder) == refreshedFolder)
    #expect(try Data(contentsOf: file) == original)
    #expect(d.moves == 0)
}

@Test func recoveryRequiresContinuousIdleErrorAndVerifiedContent() throws {
    let d = Drive()
    let result = try d.run()
    let file = try d.blob(result)
    let generation = try #require(result.generationURL)
    try Data("corrupted".utf8).write(to: file)
    let original = try modified(file)
    let before = try modified(generation)
    d.states = [file.lastPathComponent: .error(4355), generation.lastPathComponent: .error(4355)]
    d.refreshable = [file.lastPathComponent, generation.lastPathComponent]
    for minute in stride(from: 0, through: 25, by: 5) { _ = try d.check(result, minute) }
    d.refreshable.remove(generation.lastPathComponent)
    _ = try d.check(result, 30)
    d.refreshable.insert(generation.lastPathComponent)
    _ = try d.check(result, 35)
    for minute in stride(from: 60, through: 85, by: 5) { _ = try d.check(result, minute) }
    #expect(try modified(generation) == before)
    d.states["CheckIn.json"] = .error(4354)
    try CheckIn.publish(settings: d.settings, result: result)
    _ = try d.check(result, 90)
    #expect(try modified(generation) == before)
    d.states.removeValue(forKey: "CheckIn.json")
    _ = try d.check(result, 95)
    #expect(try modified(generation) != before)
    #expect(try modified(file) == original)
    #expect(d.moves == 0)
}

@Test func coalescesUnconfirmedCheckInsWithoutDelayingNewGenerations() throws {
    let d = Drive()
    try CheckIn.publish(settings: d.settings, result: d.run())
    let first = try #require(CheckIn.read(d.machine))
    func publish(_ minutes: Int, _ generation: String, _ state: UploadProbe.State) throws {
        try CheckIn.publish(CheckIn(machine: first.machine, checked: first.checked.addingTimeInterval(Double(minutes * 60)),
                                    generation: generation, secondary: first.secondary), in: d.machine, state: state)
    }
    try publish(5, first.generation, .uploading)
    #expect(CheckIn.read(d.machine)?.checked == first.checked)
    try publish(30, first.generation, .error(4355))
    #expect(CheckIn.read(d.machine)?.checked == first.checked.addingTimeInterval(1800))
    try publish(35, "new", .waiting)
    try publish(40, "conflicting", .conflict)
    #expect(CheckIn.read(d.machine)?.generation == "new")
    try publish(45, "new", .confirmed)
    #expect(CheckIn.read(d.machine)?.checked == first.checked.addingTimeInterval(2700))
}

@Test func recoveryIsBoundedAcrossRestartsAndNeverRefreshesLinkedFiles() throws {
    let d = Drive()
    let result = try d.run()
    let blobRoot = SyncGenerationLayout.blobsURL(in: d.machine)
    let source = d.root.appendingPathComponent("source")
    let fm = FileManager.default
    let old = Date(timeIntervalSince1970: 1_700_000_000)
    var files: [URL] = []
    for index in 0..<8 {
        try Data("sync \(index)".utf8).write(to: source)
        let digest = try BackupService.sha256(for: source)
        let blob = SyncGenerationLayout.blobURL(for: digest, in: blobRoot)
        try fm.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: source.path)
        if index == 7 {
            try fm.linkItem(at: source, to: blob)
        } else {
            try fm.copyItem(at: source, to: blob)
        }
        files.append(blob)
        d.states[digest] = .error(4355)
        d.refreshable.insert(digest)
    }
    let ledger = d.machine.appendingPathComponent(".pending-uploads.json")
    try Data(#"{"pending":{},"attempts":{}}"#.utf8).write(to: ledger)
    for minute in stride(from: 0, through: 30, by: 5) { _ = try d.check(result, minute) }
    let changed = try files.filter { try modified($0) != old }
    #expect(changed.count == 4)
    _ = try d.check(result, 35)
    _ = try d.check(result, 40)
    let stillWaiting = try files.filter { try modified($0) == old }
    #expect(stillWaiting == [files[7]])
    #expect(try modified(source) == old)
}

@Test func archiveRotationWaitsForFiveConfirmedDaysAndProtectsPendingSameDayZIP() throws {
    let d = Drive()
    let first = try #require(d.run().latestURL)
    for day in 1...4 { _ = try d.run(day, day: day) }
    let date = DateFormatter()
    date.dateFormat = "yyyy-MM-dd"
    let name = date.string(from: d.start.addingTimeInterval(5 * 86400)) + ".zip"
    d.states[name] = .unknown
    let last = try #require(d.run(5, day: 5).latestURL)
    let original = try Data(contentsOf: last)
    let forced = try d.run(6, day: 5, force: true)
    #expect(forced.latestURL == nil)
    #expect(!forced.manifest.warnings.isEmpty)
    #expect(try Data(contentsOf: last) == original)
    #expect(FileManager.default.fileExists(atPath: first.path))
    d.states[name] = .confirmed
    _ = try d.run(6, day: 5)
    #expect(!FileManager.default.fileExists(atPath: first.path))
}

@Test func exchangeCleanupWaitsForManifestAndContentEvenWhenNextCheckIsUnchanged() throws {
    let d = Drive()
    let first = try #require(d.run().generationURL)
    let original = try #require(SyncGenerationLayout.read(first, machine: d.machine)?.files.first)
    let blobs = SyncGenerationLayout.blobsURL(in: d.machine)
    let oldBlob = SyncGenerationLayout.blobURL(for: original.sha256, in: blobs)
    for index in 1...6 { _ = try d.run(index) }
    let originalProbe = d.probe
    d.service.probeForDestination = { _ in
        UploadProbe(read: { $0.pathExtension == "json" ? .init(state: .uploading) : originalProbe.read($0) })
    }
    let last = try #require(d.run(7).generationURL)
    #expect(FileManager.default.fileExists(atPath: first.path))
    let newest = try #require(SyncGenerationLayout.read(last, machine: d.machine)?.files.first)
    d.service.probeForDestination = { [unowned d] _ in d.probe }
    d.states[newest.sha256] = .waiting
    _ = try d.run(7)
    #expect(FileManager.default.fileExists(atPath: oldBlob.path))
    #expect(FileManager.default.fileExists(atPath: first.path))
    d.states.removeAll()
    _ = try d.run(7)
    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(!FileManager.default.fileExists(atPath: oldBlob.path))
}

@Test func retryRequiresThirtyIdleMinutesAndOnlineStatusAndOnlyRunsOnce() throws {
    let d = Drive()
    let result = try d.run()
    let file = try #require(result.latestURL)
    let digest = try BackupService.sha256(for: file)
    d.states[file.lastPathComponent] = .waiting
    for minute in stride(from: 0, through: 25, by: 5) {
        #expect(try !d.check(result, minute).needsAttention)
    }
    d.online = false
    #expect(try d.check(result, 30).needsAttention)
    #expect(d.moves == 0)
    d.online = true
    let report = try d.check(result, 35)
    #expect(report.files.first?.description.contains("retry used") == true)
    #expect(try BackupService.sha256(for: file) == digest)
    _ = try d.check(result, 40)
    #expect(d.moves == 1)
    d.states[file.lastPathComponent] = .confirmed
    #expect(try d.check(result, 45).files.isEmpty)
    d.states[file.lastPathComponent] = .waiting
    for minute in 10...16 { _ = try d.check(result, minute * 5) }
    #expect(d.moves == 1)
}

@Test func activeTransfersErrorsPausesConflictsAndVersionChangesResetEligibility() throws {
    let d = Drive()
    let result = try d.run()
    let name = try #require(result.latestURL).lastPathComponent
    for (index, state) in [UploadProbe.State.uploading, .paused, .unknown, .conflict, .error(4355)].enumerated() {
        d.states[name] = state
        _ = try d.check(result, index * 5)
    }
    d.states[name] = .waiting
    for minute in 5...10 { _ = try d.check(result, minute * 5) }
    d.version = "v2"
    #expect(try !d.check(result, 55).needsAttention)
    #expect(d.moves == 0)
}

@Test func exchangeRequiresExplicitRetryAndFreshHeartbeatIsNotAnAlert() throws {
    let d = Drive()
    let result = try d.run()
    let generation = try #require(result.generationURL)
    try CheckIn.publish(settings: d.settings, result: result)
    d.states["CheckIn.json"] = .error(4355)
    d.states[generation.lastPathComponent] = .waiting
    #expect(try !d.check(result, 0).needsAttention)
    d.states.removeValue(forKey: "CheckIn.json")
    for minute in 1...6 { _ = try d.check(result, minute * 5) }
    let manual = try #require(d.check(result, 35).files.first)
    #expect(manual.canRetry)
    #expect(d.moves == 0)
    let report = try d.check(result, 36, retry: manual)
    #expect(d.moves == 1)
    #expect(report.files.first?.canRetry == false)
    #expect(SyncGenerationLayout.read(generation, machine: d.machine) != nil)
}

@Test func interruptedRepairRestoresOriginalNameAndRefusesCollisionsAndTampering() throws {
    let d = Drive()
    let file = try #require(d.run().latestURL)
    let repair = UploadRepair(machine: d.machine, work: d.machine)
    let data = try Data(contentsOf: file)
    let entry = UploadRepair.Journal(path: "Archives/Core/" + file.lastPathComponent, id: UUID(),
                                     digest: try BackupService.sha256(for: file))
    try JSONEncoder().encode(entry).write(to: repair.journal)
    let temp = file.deletingLastPathComponent().appendingPathComponent("Keep-Retry-\(entry.id.uuidString).tmp")
    try FileManager.default.moveItem(at: file, to: temp)
    try Data("collision".utf8).write(to: file)
    #expect(throws: (any Error).self) { try repair.restoreIfNeeded() }
    #expect(try Data(contentsOf: file) == Data("collision".utf8))
    #expect(try Data(contentsOf: temp) == data)
    try FileManager.default.removeItem(at: file)
    try Data("corrupt".utf8).write(to: temp)
    #expect(throws: (any Error).self) { try repair.restoreIfNeeded() }
    try data.write(to: temp)
    _ = try d.run()
    #expect(try Data(contentsOf: file) == data)
    #expect(!FileManager.default.fileExists(atPath: repair.journal.path))
}

@Test func unrecognisedArchivesAndUnreadableManifestsCannotBeRetried() throws {
    let d = Drive()
    let result = try d.run()
    let zip = try #require(result.latestURL)
    let generation = try #require(result.generationURL)
    try Data("foreign".utf8).write(to: zip)
    try Data("broken".utf8).write(to: generation)
    d.states[zip.lastPathComponent] = .waiting
    for minute in 0...5 { _ = try d.check(result, minute * 5) }
    #expect(throws: (any Error).self) { try d.check(result, 30) }
    d.states.removeAll()
    let report = try d.check(result, 35)
    #expect(report.files.count == 1)
    #expect(report.files.first?.canRetry == false)
    #expect(report.needsAttention)
    #expect(d.moves == 0)
    #expect(try Data(contentsOf: zip) == Data("foreign".utf8))
}
