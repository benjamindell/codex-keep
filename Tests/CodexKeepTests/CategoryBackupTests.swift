import Foundation
import Testing
@testable import CodexKeepCore

private struct Scenario {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var home: URL { root.appendingPathComponent("Mac") }
    var output: URL { root.appendingPathComponent("Drive") }
    var items: [BackupItem] { DefaultBackupItems.items(homeDirectory: home) }
    var settings: BackupSettings {
        BackupSettings(destinationRootPath: output.path, enabledItemIDs: Set(items.filter(\.defaultEnabled).map(\.id)))
    }

    func put(_ path: String, _ value: String = "example") throws {
        let url = home.appendingPathComponent(".codex/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }

    func read(_ result: BackupResult) throws -> BackupManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupManifest.self, from: Data(contentsOf: #require(result.generationURL)))
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

@Test func discoveredCategoriesAreBackedUpIndependentlyAndRestoreOnAFreshMac() throws {
    let s = Scenario()
    defer { s.clean() }
    try s.put("skills/new/SKILL.md")
    try s.put("automations/report/automation.toml")
    try s.put("operational-data/report/data.json", "first")
    try s.put("future-output/log.md")
    let service = BackupService()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let result = try service.runBackup(settings: s.settings, items: s.items, now: now)
    #expect(try s.read(result).files.map(\.backupRelativePath) == ["Codex/skills/new/SKILL.md"])
    #expect(result.manifest.items.contains { $0.id == "codex-automations" })
    let fresh = s.root.appendingPathComponent("Fresh")
    let deploy = DeployService()
    let plan = try deploy.makePlan(sourceURL: #require(result.dailyURL), homeDirectory: fresh)
    defer { plan.removeTemporaryFiles() }
    #expect(Set(plan.items.map(\.id)) == ["codex-markdown-operational-data", "codex-markdown-future-output"])
    _ = try deploy.deploy(plan: plan, selectedItemIDs: ["codex-markdown-operational-data"], settings: s.settings)
    #expect(try Data(contentsOf: fresh.appendingPathComponent(".codex/operational-data/report/data.json")) == Data("first".utf8))
    let core = try deploy.makePlan(sourceURL: #require(result.latestURL), homeDirectory: fresh)
    defer { core.removeTemporaryFiles() }
    #expect(core.items.contains { $0.id == "codex-skills" })
    try s.put("operational-data/report/data.json", "next")
    let same = try service.runBackup(settings: s.settings, items: s.items, now: now.addingTimeInterval(1800))
    #expect(same.generationURL?.lastPathComponent == result.generationURL?.lastPathComponent)
    let before = try deploy.makePlan(sourceURL: #require(same.dailyURL), homeDirectory: fresh)
    defer { before.removeTemporaryFiles() }
    #expect(before.items.first { $0.id == "codex-markdown-operational-data" }?.status == .unchanged)
    let next = try service.runBackup(settings: s.settings, items: s.items, now: now.addingTimeInterval(86400))
    #expect(next.latestURL == result.latestURL)
    #expect(next.generationURL?.lastPathComponent == result.generationURL?.lastPathComponent)
    #expect(next.dailyURL != result.dailyURL)
    #expect(!FileManager.default.fileExists(atPath: s.output.appendingPathComponent(Machine.currentName() + "/latest").path))
}

@Test func restoringDevelopmentFilesPreservesTheCheckout() throws {
    let s = Scenario()
    defer { s.clean() }
    let repo = s.home.appendingPathComponent("Repositories/Example")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let env = repo.appendingPathComponent(".env")
    let other = repo.appendingPathComponent("uncommitted.txt")
    try Data("saved".utf8).write(to: env)
    var settings = s.settings
    settings.syncRepositoryDevFiles = true
    let result = try BackupService().runBackup(settings: settings, items: s.items)
    try Data("changed".utf8).write(to: env)
    try Data("keep".utf8).write(to: other)
    let service = DeployService()
    let plan = try service.makePlan(sourceURL: #require(result.latestURL), homeDirectory: s.home)
    defer { plan.removeTemporaryFiles() }
    let selected = plan.items.filter { $0.id.hasPrefix("git-repo-dev-") }
    #expect(selected.map(\.displayName) == ["Example/.env"])
    _ = try service.deploy(plan: plan, selectedItemIDs: Set(selected.map(\.id)), settings: settings)
    #expect(try Data(contentsOf: env) == Data("saved".utf8))
    #expect(try Data(contentsOf: other) == Data("keep".utf8))
    #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path))
}

@Test func categoryChoicesPersistAndDisablingDoesNotPublishDeletions() throws {
    let s = Scenario()
    defer { s.clean() }
    try s.put("skills/new/SKILL.md")
    try s.put("future/report.md")
    try s.put("operational-data/report.md")
    let file = s.root.appendingPathComponent("settings.json")
    let store = SettingsStore(settingsURL: file, homeDirectory: s.home)
    let skill = try #require(s.items.first { $0.id == "codex-skills" })
    let future = try #require(s.items.first { $0.id == "codex-markdown-future" })
    let op = try #require(s.items.first { $0.id == "codex-markdown-operational-data" })
    #expect(!store.settings.syncs(future))
    let path = "Codex/skills/new/SKILL.md"
    try store.update {
        $0.destinationRootPath = s.output.path
        $0.setCategory(skill, backup: false, sync: false)
        $0.setCategory(future, backup: true, sync: true)
        $0.setCategory(op, backup: true, sync: true)
        $0.syncStates[path] = SyncFileState(sha256: "old", updatedAt: Date(), machineName: "Peer")
    }
    let settings = SettingsStore(settingsURL: file, homeDirectory: s.home).settings
    #expect(!settings.isEnabled(skill))
    #expect(settings.syncs(future))
    #expect(!settings.syncs(op))
    let result = try BackupService().runBackup(settings: settings, items: s.items)
    let updated = PeerSyncService().settingsByRecordingLocalState(settings, localManifest: result.manifest, items: s.items)
    #expect(updated.syncTombstones[path] == nil)
    #expect(try s.read(result).files.map(\.backupRelativePath) == ["Codex/future/report.md"])
    #expect(FileManager.default.fileExists(atPath: s.home.appendingPathComponent(".codex/skills/new/SKILL.md").path))
}

@Test func largeSkillIsIsolatedAndApprovalAppliesToOnlyThatVersion() throws {
    let s = Scenario()
    defer { s.clean() }
    for index in 1...101 { try s.put("skills/large/generated/\(index).txt") }
    try s.put("skills/small/SKILL.md")
    let service = BackupService()
    var settings = s.settings
    let result = try service.runBackup(settings: settings, items: s.items)
    let hold = try #require(result.growthReviews.first)
    #expect(hold.fileCount == 101)
    #expect(try s.read(result).files.count == 1)
    #expect(result.manifest.files.count == 102)
    settings.approvedGrowth[hold.id] = hold.signature
    let approved = try service.runBackup(settings: settings, items: s.items)
    #expect(try s.read(approved).files.count == 102)
    let receiver = s.root.appendingPathComponent("Receiver")
    var other = settings
    other.trustedMachineNames = [Machine.currentName()]
    let local = BackupManifest(appName: "Codex Keep", schemaVersion: 1, createdAt: Date(), machineName: "Receiver", items: [], warnings: [])
    let peer = PeerSyncService(allowLegacy: false)
    let plans = try peer.makePlans(settings: other, localManifest: local, homeDirectory: receiver)
    #expect(plans.first?.reviewItemCount == 101)
    let auto = Set(plans.flatMap(\.automaticItemIDs))
    #expect(auto.count == 1)
    _ = try peer.apply(plans: plans, selectedItemIDs: auto, settings: other)
    #expect(FileManager.default.fileExists(atPath: receiver.appendingPathComponent(".codex/skills/small/SKILL.md").path))
    try s.put("skills/large/another.bin", String(repeating: "a", count: 10 * 1024 * 1024 + 1))
    let changed = try service.runBackup(settings: settings, items: s.items)
    #expect(changed.growthReviews.count == 1)
    #expect(changed.growthReviews.first?.signature != hold.signature)
}

@Test func fiveMinuteCheckDeliversEditedSkillWithoutRestagingBackups() throws {
    let s = Scenario()
    defer { s.clean() }
    try s.put("skills/new/SKILL.md", "old")
    try s.put("automations/report/automation.toml", "old")
    try s.put("operational-data/report/data.json", "old")
    let service = BackupService()
    let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
    let initial = try service.runBackup(settings: s.settings, items: s.items, now: start)
    let core = try #require(initial.latestURL)
    let operational = try #require(initial.dailyURL)
    let savedCore = try Data(contentsOf: core)
    let savedOperational = try Data(contentsOf: operational)

    try s.put("skills/new/SKILL.md", "updated")
    try s.put("automations/report/automation.toml", "updated")
    try s.put("operational-data/report/data.json", "updated")
    // A fresh service must respect today's receipts even after restarting the app.
    #expect(BackupSettings.syncInterval == 300)
    let tick = try BackupService().runBackup(settings: s.settings, items: s.items,
                                              now: start.addingTimeInterval(BackupSettings.syncInterval))
    #expect(!tick.manifest.items.contains { $0.id == "codex-automations" })
    #expect(tick.generationURL != initial.generationURL)
    #expect(try s.read(tick).files.map(\.backupRelativePath) == ["Codex/skills/new/SKILL.md"])
    #expect(try Data(contentsOf: core) == savedCore)
    #expect(try Data(contentsOf: operational) == savedOperational)

    let receiver = s.root.appendingPathComponent("Receiver")
    var other = s.settings
    other.trustedMachineNames = [Machine.currentName()]
    let local = BackupManifest(appName: "Codex Keep", schemaVersion: 1, createdAt: start,
                               machineName: "Receiver", items: [], warnings: [])
    let peer = PeerSyncService(allowLegacy: false)
    let plans = try peer.makePlans(settings: other, localManifest: local, homeDirectory: receiver)
    let applied = try peer.apply(plans: plans, selectedItemIDs: Set(plans.flatMap(\.automaticItemIDs)), settings: other)
    #expect(applied.appliedItemCount == 1)
    let received = receiver.appendingPathComponent(".codex/skills/new/SKILL.md")
    #expect(try String(contentsOf: received, encoding: .utf8) == "updated")

    let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: start))
    let next = try service.runBackup(settings: s.settings, items: s.items, now: tomorrow)
    #expect(next.latestURL != core)
    let nextOperational = try #require(next.dailyURL)
    #expect(nextOperational != operational)
    let restored = s.root.appendingPathComponent("Restored")
    try PayloadArchive.extract(archiveURL: #require(next.latestURL), to: restored)
    for path in ["Codex/skills/new/SKILL.md", "Codex/automations/report/automation.toml"] {
        #expect(try String(contentsOf: restored.appendingPathComponent(path), encoding: .utf8) == "updated")
    }
}

@Test func failedCoreArchiveDoesNotStopExchangeAndRetriesOnNextCheck() throws {
    let s = Scenario()
    defer { s.clean() }
    try s.put("skills/new/SKILL.md")
    try s.put("operational-data/report/data.json")
    let root = s.output.appendingPathComponent(Machine.currentName())
    let archives = root.appendingPathComponent("Archives")
    try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: true)
    let blocked = archives.appendingPathComponent("Core")
    try Data("blocked".utf8).write(to: blocked)
    let service = BackupService()
    let first = try service.runBackup(settings: s.settings, items: s.items)
    #expect(first.latestURL == nil)
    #expect(first.manifest.warnings.contains { $0.contains("Core backup failed") })
    #expect(first.dailyURL != nil)
    #expect(try s.read(first).files.map(\.backupRelativePath) == ["Codex/skills/new/SKILL.md"])
    try FileManager.default.removeItem(at: blocked)
    let retry = try service.runBackup(settings: s.settings, items: s.items)
    let recovered = try #require(retry.latestURL)
    #expect(retry.dailyURL == first.dailyURL)
    #expect(retry.generationURL == first.generationURL)
    try FileManager.default.removeItem(at: recovered)
    let repaired = try service.runBackup(settings: s.settings, items: s.items)
    #expect(repaired.latestURL == recovered)
    #expect(FileManager.default.fileExists(atPath: recovered.path))
}

@Test func unchangedDeletionReusesGenerationAcrossSyncChecks() throws {
    let s = Scenario()
    defer { s.clean() }
    try s.put("skills/new/SKILL.md")
    var settings = s.settings
    let path = "Codex/skills/old/SKILL.md"
    let deleted = Date(timeIntervalSince1970: 1_800_000_000.625)
    settings.syncTombstones[path] = SyncTombstone(backupRelativePath: path, deletedAt: deleted,
                                                 machineName: Machine.currentName())
    let service = BackupService()
    let first = try service.runBackup(settings: settings, items: s.items, now: deleted)
    #expect(try s.read(first).tombstones.count == 1)
    let second = try service.runBackup(settings: settings, items: s.items, now: deleted.addingTimeInterval(300))
    #expect(second.generationURL == first.generationURL)
    settings.syncTombstones[path]?.deletedAt = deleted.addingTimeInterval(301)
    let changed = try service.runBackup(settings: settings, items: s.items, now: deleted.addingTimeInterval(600))
    #expect(changed.generationURL != second.generationURL)
}
