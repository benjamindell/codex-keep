import Foundation
import Testing
@testable import CodexKeepCore

private func publishTestSkill(root: URL, name: String, contents: String, date: Date) throws -> URL {
    let machine = root.appendingPathComponent(name)
    let generations = SyncGenerationLayout.generationsURL(in: machine)
    let file = generations.appendingPathComponent(SyncGenerationLayout.generationFileName(now: date))
    let path = "Codex/skills/demo/SKILL.md"
    try FileManager.default.createDirectory(at: generations, withIntermediateDirectories: true)
    let data = Data(contents.utf8)
    let temp = root.appendingPathComponent("input")
    try data.write(to: temp)
    let hash = try BackupService.sha256(for: temp)
    let blob = SyncGenerationLayout.blobURL(for: hash, in: SyncGenerationLayout.blobsURL(in: machine))
    try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: blob)
    let item = BackupManifestFile(itemID: "codex-skills", itemDisplayName: "Skills", relativePath: "demo/SKILL.md",
        backupRelativePath: path, sourcePath: "", byteCount: UInt64(data.count), sha256: hash, modifiedAt: date)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(BackupManifest(appName: "Codex Keep", schemaVersion: 1, createdAt: date,
        machineName: name, items: [], files: [item], warnings: [])).write(to: file)
    try CheckIn.publish(CheckIn(machine: name, checked: date, generation: file.lastPathComponent,
        secondary: false), in: machine, state: .confirmed)
    return blob
}

private func transfer(_ a: URL, _ b: URL) async throws -> (sent: Int, received: Int) {
    let forward = Pipe(), reverse = Pipe()
    let task = Task.detached {
        defer { try? reverse.fileHandleForWriting.close() }
        return try DirectSession(input: forward.fileHandleForReading, output: reverse.fileHandleForWriting,
            root: b, local: "Book", peer: "Studio").exchange(initiates: false)
    }
    defer { try? forward.fileHandleForWriting.close() }
    let result = try DirectSession(input: reverse.fileHandleForReading, output: forward.fileHandleForWriting,
        root: a, local: "Studio", peer: "Book").exchange(initiates: true)
    _ = try await task.value
    return result
}

@Test func directExchangeCommitsOnlyVerifiedChangesInBothDirections() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b"), date = Date()
    _ = try publishTestSkill(root: a, name: "Studio", contents: "from studio", date: date)
    _ = try publishTestSkill(root: b, name: "Book", contents: "from book", date: date)
    let first = try await transfer(a, b)
    #expect(first.sent == 1 && first.received == 1)
    let idle = try await transfer(a, b)
    #expect(idle.sent == 0 && idle.received == 0)
    let cache = SyncGenerationLayout.blobsURL(in: b.appendingPathComponent("Studio"))
    let shard = try #require(try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first)
    let cached = try #require(try FileManager.default.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil).first)
    try Data("broken".utf8).write(to: cached)
    let healed = try await transfer(a, b)
    #expect(healed.sent == 1 && healed.received == 0)
    #expect(try Data(contentsOf: cached) == Data("from studio".utf8))
    let before = try #require(CheckIn.read(b.appendingPathComponent("Studio")))
    let blob = try publishTestSkill(root: a, name: "Studio", contents: "changed", date: date.addingTimeInterval(60))
    try Data("corrupt".utf8).write(to: blob)
    await #expect(throws: (any Error).self) { try await transfer(a, b) }
    #expect(CheckIn.read(b.appendingPathComponent("Studio"))?.generation == before.generation)
    try Data("changed".utf8).write(to: blob)
    let retry = try await transfer(a, b)
    #expect(retry.sent == 1 && retry.received == 0)
    #expect(CheckIn.read(b.appendingPathComponent("Studio"))?.generation != before.generation)
}

@Test func directSyncKeepsDailyArchivesSeparateAndDoesNotFallBackToCloud() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cloud = root.appendingPathComponent("Cloud")
    let skill = root.appendingPathComponent(".codex/skills/demo/SKILL.md")
    try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("local".utf8).write(to: skill)
    var settings = BackupSettings(destinationRootPath: cloud.path, enabledItemIDs: ["codex-skills"], trustedMachineNames: ["Book"])
    let pair = DirectPair(peer: "Book", address: "100.64.1.2", initiates: true)
    settings.directSync = pair
    #expect(pair.allows(settings))
    #expect(!DirectPair(peer: "Book", address: "192.168.1.1", initiates: true).allows(settings))
    let result = try BackupService().runBackup(settings: settings, items: DefaultBackupItems.items(homeDirectory: root))
    try CheckIn.publish(settings: settings, result: result)
    #expect(result.latestURL?.path.contains("/Archives/Core/") == true)
    #expect(!FileManager.default.fileExists(atPath: settings.workRoot.appendingPathComponent("Exchange").path))
    #expect(CheckIn.read(settings.exchangeRoot.appendingPathComponent(Machine.currentName())) != nil)
    _ = try publishTestSkill(root: cloud, name: "Book", contents: "stale", date: Date())
    let service = PeerSyncService(allowLegacy: false, manifestWaitDuration: 0)
    func plans() throws -> [PeerSyncPlan] {
        try service.makePlans(settings: settings, localManifest: result.manifest, homeDirectory: root)
    }
    #expect(try plans().isEmpty)
    _ = try publishTestSkill(root: settings.exchangeRoot, name: "Book", contents: "peer", date: Date())
    let plan = try #require(try plans().first)
    #expect(plan.automaticItemIDs.isEmpty)
    #expect(plan.reviewItemCount == 1)
    settings.removeMachine("Book")
    #expect(!pair.allows(settings))
    #expect(try plans().isEmpty)
}
