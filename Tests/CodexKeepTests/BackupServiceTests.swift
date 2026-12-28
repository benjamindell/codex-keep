import Foundation
import Testing
@testable import CodexKeepCore

@Test func defaultBackupItemsStaySelective() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let socialPresence = codexHome.appendingPathComponent("social-presence", isDirectory: true)
    let visualizations = codexHome.appendingPathComponent("visualizations", isDirectory: true)
    let cache = codexHome.appendingPathComponent("cache", isDirectory: true)
    let state = codexHome.appendingPathComponent("state", isDirectory: true)

    try fileManager.createDirectory(at: socialPresence, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: visualizations, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: cache, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: state, withIntermediateDirectories: true)
    try "memory".write(
        to: socialPresence.appendingPathComponent("voice-preference-memory.md"),
        atomically: true,
        encoding: .utf8
    )
    try "generated artifact".write(
        to: visualizations.appendingPathComponent("README.md"),
        atomically: true,
        encoding: .utf8
    )
    try "cache".write(
        to: cache.appendingPathComponent("debug.md"),
        atomically: true,
        encoding: .utf8
    )
    try "runtime state".write(
        to: state.appendingPathComponent("task.md"),
        atomically: true,
        encoding: .utf8
    )

    let items = DefaultBackupItems.items(homeDirectory: root)
    let itemPaths = items.map(\.sourcePath)

    #expect(itemPaths.contains { $0.hasSuffix("/.codex/automations") })
    #expect(itemPaths.contains { $0.hasSuffix("/.codex/AGENTS.md") })
    #expect(itemPaths.contains { $0.hasSuffix("/.codex/config.toml") })
    #expect(itemPaths.contains { $0.hasSuffix("/.codex/social-presence") })
    #expect(itemPaths.contains { $0.hasSuffix("/.aws/credentials") })
    #expect(!itemPaths.contains { $0.hasSuffix("/.codex/cache") })
    #expect(!itemPaths.contains { $0.hasSuffix("/.codex/state") })
    let visualizationItem = try #require(items.first { $0.id == "codex-visualizations" })
    #expect(visualizationItem.sourcePath.hasSuffix("/.codex/visualizations"))
    #expect(visualizationItem.defaultEnabled == false)
    #expect(!items.contains { $0.id == "codex-markdown-visualizations" })
    #expect(!itemPaths.contains { $0.hasSuffix("/.codex/auth.json") })
    #expect(!itemPaths.contains { $0.hasSuffix("/.codex/sessions") })
    #expect(!itemPaths.contains { $0.hasSuffix("/.codex/logs_2.sqlite") })
    #expect(itemPaths.contains { $0.hasSuffix("/.agents/skills") })
}

@Test func repositoryDevFilesAreOptInAndCopyOnlyLocalEnvFiles() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let repository = root.appending(relativePath: "Repositories/example-app")
    let awsCredentials = root.appending(relativePath: ".aws/credentials")
    let destination = root.appendingPathComponent("Backup", isDirectory: true)
    try writeGitConfig(
        in: repository,
        originURL: "git@github.com:example/example-app.git",
        fileManager: fileManager
    )
    try fileManager.createDirectory(at: awsCredentials.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "[default]\naws_access_key_id=test\n".write(to: awsCredentials, atomically: true, encoding: .utf8)
    try "secret".write(to: repository.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try "local".write(to: repository.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)
    try "example".write(to: repository.appendingPathComponent(".env.example"), atomically: true, encoding: .utf8)
    try "fab".write(to: repository.appendingPathComponent("fabfile_local.py"), atomically: true, encoding: .utf8)
    try "settings".write(to: repository.appendingPathComponent("local_settings.py"), atomically: true, encoding: .utf8)
    try fileManager.createDirectory(at: repository.appending(relativePath: "app/configs/common"), withIntermediateDirectories: true)
    try "nested settings".write(
        to: repository.appending(relativePath: "app/configs/common/local_settings.py"),
        atomically: true,
        encoding: .utf8
    )
    try fileManager.createDirectory(at: repository.appendingPathComponent(".vscode", isDirectory: true), withIntermediateDirectories: true)
    try "{}".write(to: repository.appending(relativePath: ".vscode/settings.json"), atomically: true, encoding: .utf8)
    try "tmp".write(to: repository.appending(relativePath: ".vscode/settings.json.tmp"), atomically: true, encoding: .utf8)
    try fileManager.createDirectory(at: repository.appendingPathComponent(".build", isDirectory: true), withIntermediateDirectories: true)
    try "nested".write(to: repository.appending(relativePath: ".build/.env"), atomically: true, encoding: .utf8)
    try "build settings".write(to: repository.appending(relativePath: ".build/local_settings.py"), atomically: true, encoding: .utf8)

    let items = DefaultBackupItems.items(homeDirectory: root, fileManager: fileManager)
    let repoItem = try #require(items.first { $0.id == "git-repo-dev-github.com-example-example-app" })
    #expect(repoItem.displayName == "Local repo dev files: example-app")
    #expect(repoItem.defaultEnabled == false)

    let disabledSettings = BackupSettings(
        destinationRootPath: destination.path,
        enabledItemIDs: Set(items.filter(\.defaultEnabled).map(\.id))
    )
    let disabledResult = try BackupService(fileManager: fileManager).runBackup(
        settings: disabledSettings,
        items: items,
        now: Date(timeIntervalSince1970: 0)
    )
    #expect(!disabledResult.manifest.files.contains { $0.backupRelativePath.contains("Git Repos/") })
    #expect(!disabledResult.manifest.files.contains { $0.backupRelativePath == "AWS/credentials" })

    let enabledSettings = BackupSettings(
        destinationRootPath: destination.path,
        enabledItemIDs: Set(items.filter(\.defaultEnabled).map(\.id)),
        syncRepositoryDevFiles: true
    )
    let enabledResult = try BackupService(fileManager: fileManager).runBackup(
        settings: enabledSettings,
        items: items,
        now: Date(timeIntervalSince1970: 1),
        forceDaily: true
    )

    let dev = root.appendingPathComponent("Dev")
    try PayloadArchive.extract(archiveURL: #require(enabledResult.latestURL), to: dev)
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.env").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "AWS/credentials").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.env.local").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/fabfile_local.py").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/local_settings.py").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/app/configs/common/local_settings.py").path))
    #expect(fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.vscode/settings.json").path))
    #expect(!fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.env.example").path))
    #expect(!fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.build/.env").path))
    #expect(!fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.build/local_settings.py").path))
    #expect(!fileManager.fileExists(atPath: dev.appending(relativePath: "Git Repos/github.com/example/example-app/.vscode/settings.json.tmp").path))
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/.env" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "AWS/credentials" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/.env.local" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/fabfile_local.py" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/local_settings.py" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/app/configs/common/local_settings.py" })
    #expect(enabledResult.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/.vscode/settings.json" })
}

@Test func repositoryDevFilesSkipSymlinkedLocalFolders() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let repository = root.appending(relativePath: "Repositories/example-app")
    let destination = root.appendingPathComponent("Backup", isDirectory: true)
    let sharedVSCode = root.appending(relativePath: "SharedVSCode")
    try writeGitConfig(
        in: repository,
        originURL: "git@github.com:example/example-app.git",
        fileManager: fileManager
    )
    try fileManager.createDirectory(at: sharedVSCode, withIntermediateDirectories: true)
    try "{}".write(to: sharedVSCode.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    try fileManager.createSymbolicLink(
        at: repository.appendingPathComponent(".vscode"),
        withDestinationURL: sharedVSCode
    )
    try "SECRET=1".write(to: repository.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

    let items = DefaultBackupItems.items(homeDirectory: root, fileManager: fileManager)
    let result = try BackupService(fileManager: fileManager).runBackup(
        settings: BackupSettings(
            destinationRootPath: destination.path,
            enabledItemIDs: Set(items.filter(\.defaultEnabled).map(\.id)),
            syncRepositoryDevFiles: true
        ),
        items: items,
        now: Date(timeIntervalSince1970: 0)
    )

    #expect(result.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/.env" })
    #expect(!result.manifest.files.contains { $0.backupRelativePath == "Git Repos/github.com/example/example-app/.vscode/settings.json" })
    let restored = root.appendingPathComponent("Restored")
    try PayloadArchive.extract(archiveURL: #require(result.latestURL), to: restored)
    #expect(!fileManager.fileExists(atPath: restored.appending(relativePath: "Git Repos/github.com/example/example-app/.vscode/settings.json").path))
}

@Test func backupCopiesOnlyEnabledItemsAndRespectsExclusions() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let agentsHome = root.appendingPathComponent(".agents", isDirectory: true)
    let automations = codexHome.appendingPathComponent("automations", isDirectory: true)
    let skills = codexHome.appendingPathComponent("skills", isDirectory: true)
    let socialPresence = codexHome.appendingPathComponent("social-presence", isDirectory: true)
    let memoriesGit = codexHome.appending(relativePath: "memories/.git")
    let systemSkill = skills.appendingPathComponent(".system", isDirectory: true)
    let customSkill = skills.appendingPathComponent("custom-skill", isDirectory: true)
    let customSkillNodeModules = customSkill.appendingPathComponent("node_modules/playwright-core", isDirectory: true)
    let customSkillPythonCache = customSkill.appendingPathComponent("scripts/__pycache__", isDirectory: true)
    let customSkillRuffCache = customSkill.appendingPathComponent("scripts/.ruff_cache/0.14.0", isDirectory: true)
    let customSkillVirtualEnvironment = customSkill.appendingPathComponent(".venv/lib", isDirectory: true)
    let customSkillBuild = customSkill.appendingPathComponent("build", isDirectory: true)
    let agentSkill = agentsHome.appendingPathComponent("skills/marketing-skill", isDirectory: true)
    let destination = root.appendingPathComponent("Backup", isDirectory: true)

    try fileManager.createDirectory(at: automations, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: socialPresence, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: memoriesGit, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: systemSkill, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkill, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkillNodeModules, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkillPythonCache, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkillRuffCache, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkillVirtualEnvironment, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: customSkillBuild, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: agentSkill, withIntermediateDirectories: true)

    try "automation".write(
        to: automations.appendingPathComponent("automation.toml"),
        atomically: true,
        encoding: .utf8
    )
    try "model = \"local\"".write(
        to: codexHome.appendingPathComponent("config.toml"),
        atomically: true,
        encoding: .utf8
    )
    try "generated".write(
        to: automations.appendingPathComponent(".run-jitter-salt"),
        atomically: true,
        encoding: .utf8
    )
    try "keep".write(
        to: socialPresence.appendingPathComponent("social-log.md"),
        atomically: true,
        encoding: .utf8
    )
    try "summary".write(
        to: codexHome.appending(relativePath: "memories/memory_summary.md"),
        atomically: true,
        encoding: .utf8
    )
    try "git index".write(
        to: memoriesGit.appendingPathComponent("index"),
        atomically: true,
        encoding: .utf8
    )
    try "do not copy".write(
        to: systemSkill.appendingPathComponent("SKILL.md"),
        atomically: true,
        encoding: .utf8
    )
    try "copy me".write(
        to: customSkill.appendingPathComponent("SKILL.md"),
        atomically: true,
        encoding: .utf8
    )
    try "finder metadata".write(
        to: customSkill.appendingPathComponent(".DS_Store"),
        atomically: true,
        encoding: .utf8
    )
    try "temporary write".write(
        to: customSkill.appendingPathComponent("memory.md.tmp"),
        atomically: true,
        encoding: .utf8
    )
    try "dependency".write(
        to: customSkillNodeModules.appendingPathComponent("cli.js"),
        atomically: true,
        encoding: .utf8
    )
    try "bytecode".write(
        to: customSkillPythonCache.appendingPathComponent("worker.cpython-314.pyc"),
        atomically: true,
        encoding: .utf8
    )
    try "cache".write(
        to: customSkillRuffCache.appendingPathComponent("lint-cache"),
        atomically: true,
        encoding: .utf8
    )
    try "environment".write(
        to: customSkillVirtualEnvironment.appendingPathComponent("dependency.py"),
        atomically: true,
        encoding: .utf8
    )
    try "build output".write(
        to: customSkillBuild.appendingPathComponent("artifact.js"),
        atomically: true,
        encoding: .utf8
    )
    try "agent skill".write(
        to: agentSkill.appendingPathComponent("SKILL.md"),
        atomically: true,
        encoding: .utf8
    )

    let settings = BackupSettings(
        destinationRootPath: destination.path,
        enabledItemIDs: [
            "codex-automations",
            "codex-config",
            "codex-skills",
            "agent-skills",
            "codex-markdown-social-presence",
            "codex-markdown-memories"
        ]
    )

    let result = try BackupService(fileManager: fileManager).runBackup(
        settings: settings,
        items: DefaultBackupItems.items(homeDirectory: root),
        now: Date(timeIntervalSince1970: 0)
    )

    let latest = root.appendingPathComponent("Unpacked")
    try PayloadArchive.extract(archiveURL: #require(result.latestURL), to: latest)
    let daily = root.appendingPathComponent("Daily")
    try PayloadArchive.extract(archiveURL: #require(result.dailyURL), to: daily)
    let machineRoot = destination.appendingPathComponent(Machine.currentName(), isDirectory: true)
    #expect(!fileManager.fileExists(atPath: machineRoot.appendingPathComponent("latest").path))

    #expect(fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/automations/automation.toml").path))
    #expect(fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/config.toml").path))
    #expect(result.manifest.files.contains { $0.backupRelativePath == "Codex/config.toml" })
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/automations/.run-jitter-salt").path))
    #expect(fileManager.fileExists(atPath: daily.appending(relativePath: "Codex/social-presence/social-log.md").path))
    #expect(fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/memories/memory_summary.md").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/memories/.git/index").path))
    #expect(fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/SKILL.md").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/.DS_Store").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/memory.md.tmp").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/.system/SKILL.md").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/node_modules/playwright-core/cli.js").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/scripts/__pycache__/worker.cpython-314.pyc").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/scripts/.ruff_cache/0.14.0/lint-cache").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/.venv/lib/dependency.py").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: "Codex/skills/custom-skill/build/artifact.js").path))
    #expect(fileManager.fileExists(atPath: latest.appending(relativePath: "Agents/skills/marketing-skill/SKILL.md").path))
    #expect(!fileManager.fileExists(atPath: latest.appending(relativePath: ".codex").path))
    #expect(fileManager.fileExists(atPath: latest.appendingPathComponent("manifest.json").path))
    #expect(!fileManager.fileExists(atPath: latest.appendingPathComponent(PayloadArchive.fileName).path))
    #expect(!result.manifest.files.contains { $0.backupRelativePath.hasSuffix(".DS_Store") })
    #expect(!result.manifest.files.contains { $0.backupRelativePath.hasSuffix(".tmp") })
    #expect(!result.manifest.files.contains { $0.backupRelativePath.contains("/.git/") })
    #expect(!result.manifest.files.contains { $0.backupRelativePath.contains("/__pycache__/") })
    #expect(!result.manifest.files.contains { $0.backupRelativePath.contains("/.ruff_cache/") })

    let extractedArchive = root.appendingPathComponent("Extracted", isDirectory: true)
    try PayloadArchive.extract(
        archiveURL: #require(result.latestURL),
        to: extractedArchive
    )
    #expect(fileManager.fileExists(atPath: extractedArchive.appending(relativePath: "Codex/skills/custom-skill/SKILL.md").path))
    #expect(fileManager.fileExists(atPath: extractedArchive.appending(relativePath: "Codex/config.toml").path))

    let generationURLs = try fileManager.contentsOfDirectory(
        at: SyncGenerationLayout.generationsURL(in: machineRoot),
        includingPropertiesForKeys: nil
    )
    #expect(generationURLs.count == 1)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let syncManifest = try decoder.decode(
        BackupManifest.self,
        from: Data(contentsOf: try #require(generationURLs.first))
    )
    #expect(syncManifest.files.contains {
        $0.backupRelativePath == "Codex/skills/custom-skill/SKILL.md"
    })
    #expect(!syncManifest.files.contains {
        $0.backupRelativePath.hasPrefix("Codex/automations/")
    })
    #expect(!syncManifest.files.contains {
        $0.backupRelativePath == "Codex/config.toml"
    })
    let skillFile = try #require(syncManifest.files.first {
        $0.backupRelativePath == "Codex/skills/custom-skill/SKILL.md"
    })
    let skillBlobURL = SyncGenerationLayout.blobURL(
        for: skillFile.sha256,
        in: SyncGenerationLayout.blobsURL(in: machineRoot)
    )
    #expect(try String(contentsOf: skillBlobURL, encoding: .utf8) == "copy me")
}

@Test func backupSyncGenerationsReuseContentAddressedBlobs() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let skillURL = root.appending(relativePath: ".codex/skills/shared/SKILL.md")
    let destination = root.appendingPathComponent("Backup", isDirectory: true)
    try fileManager.createDirectory(at: skillURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "shared skill".write(to: skillURL, atomically: true, encoding: .utf8)

    let items = DefaultBackupItems.items(homeDirectory: root, fileManager: fileManager)
    let settings = BackupSettings(
        destinationRootPath: destination.path,
        enabledItemIDs: ["codex-skills"]
    )
    let service = BackupService(fileManager: fileManager)
    _ = try service.runBackup(settings: settings, items: items, now: Date(timeIntervalSince1970: 0))
    _ = try service.runBackup(settings: settings, items: items, now: Date(timeIntervalSince1970: 1))

    let machineRoot = destination.appendingPathComponent(Machine.currentName(), isDirectory: true)
    let generations = try fileManager.contentsOfDirectory(
        at: SyncGenerationLayout.generationsURL(in: machineRoot),
        includingPropertiesForKeys: nil
    )
    let shardDirectories = try fileManager.contentsOfDirectory(
        at: SyncGenerationLayout.blobsURL(in: machineRoot),
        includingPropertiesForKeys: nil
    )
    let blobs = try shardDirectories.flatMap {
        try fileManager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
    }

    #expect(generations.count == 1)
    #expect(blobs.count == 1)
}

@Test func backupSkipsSymlinkedCodexSkillDirectories() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let codexSkills = root.appending(relativePath: ".codex/skills")
    let agentsSkill = root.appending(relativePath: ".agents/skills/heysummit-intercom-article-audit")
    let symlinkedCodexSkill = codexSkills.appendingPathComponent("heysummit-intercom-article-audit")
    let localCodexSkill = codexSkills.appendingPathComponent("heysummit-support-investigator")
    let destination = root.appendingPathComponent("Backup", isDirectory: true)
    let additionalLocalSkillNames = (0..<32).map { String(format: "local-skill-%02d", $0) }

    try fileManager.createDirectory(at: codexSkills, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: agentsSkill, withIntermediateDirectories: true)
    try "audit skill".write(
        to: agentsSkill.appendingPathComponent("SKILL.md"),
        atomically: true,
        encoding: .utf8
    )
    try "notes".write(
        to: agentsSkill.appendingPathComponent("README.md"),
        atomically: true,
        encoding: .utf8
    )
    try fileManager.createSymbolicLink(at: symlinkedCodexSkill, withDestinationURL: agentsSkill)
    try fileManager.createDirectory(at: localCodexSkill, withIntermediateDirectories: true)
    try "support skill".write(
        to: localCodexSkill.appendingPathComponent("SKILL.md"),
        atomically: true,
        encoding: .utf8
    )
    for (index, skillName) in additionalLocalSkillNames.enumerated() {
        let linkedSkill = codexSkills.appendingPathComponent(String(format: "linked-skill-%02d", index))
        try fileManager.createSymbolicLink(at: linkedSkill, withDestinationURL: agentsSkill)

        let localSkill = codexSkills.appendingPathComponent(skillName)
        try fileManager.createDirectory(at: localSkill, withIntermediateDirectories: true)
        try "local skill \(index)".write(
            to: localSkill.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
    }

    let result = try BackupService(fileManager: fileManager).runBackup(
        settings: BackupSettings(destinationRootPath: destination.path, enabledItemIDs: ["codex-skills"]),
        items: DefaultBackupItems.items(homeDirectory: root, fileManager: fileManager),
        now: Date(timeIntervalSince1970: 0)
    )

    let extracted = root.appendingPathComponent("Unpacked")
    try PayloadArchive.extract(archiveURL: #require(result.latestURL), to: extracted)
    #expect(!fileManager.fileExists(atPath: extracted.appending(relativePath: "Codex/skills/heysummit-intercom-article-audit/SKILL.md").path))
    #expect(!fileManager.fileExists(atPath: extracted.appending(relativePath: "Codex/skills/heysummit-intercom-article-audit/README.md").path))
    #expect(!result.manifest.files.contains {
        $0.backupRelativePath == "Codex/skills/heysummit-intercom-article-audit/SKILL.md"
    })
    #expect(fileManager.fileExists(
        atPath: extracted.appending(
            relativePath: "Codex/skills/heysummit-support-investigator/SKILL.md"
        ).path
    ))
    #expect(result.manifest.files.contains {
        $0.backupRelativePath == "Codex/skills/heysummit-support-investigator/SKILL.md"
    })
    for skillName in additionalLocalSkillNames {
        #expect(fileManager.fileExists(
            atPath: extracted.appending(
                relativePath: "Codex/skills/\(skillName)/SKILL.md"
            ).path
        ))
    }

    let extractedArchive = root.appendingPathComponent("Extracted", isDirectory: true)
    try PayloadArchive.extract(
        archiveURL: #require(result.latestURL),
        to: extractedArchive
    )
    #expect(!fileManager.fileExists(
        atPath: extractedArchive.appending(
            relativePath: "Codex/skills/heysummit-intercom-article-audit/SKILL.md"
        ).path
    ))
    #expect(fileManager.fileExists(
        atPath: extractedArchive.appending(
            relativePath: "Codex/skills/heysummit-support-investigator/SKILL.md"
        ).path
    ))
}

@Test func manualBackupReplacesTodaysArchiveWithoutChangingLegacyFolders() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let automations = codexHome.appendingPathComponent("automations", isDirectory: true)
    let destination = root.appendingPathComponent("Backup", isDirectory: true)

    try fileManager.createDirectory(at: automations, withIntermediateDirectories: true)
    try "first".write(
        to: automations.appendingPathComponent("automation.toml"),
        atomically: true,
        encoding: .utf8
    )

    let settings = BackupSettings(
        destinationRootPath: destination.path,
        enabledItemIDs: ["codex-automations"]
    )
    let service = BackupService(fileManager: fileManager)
    let firstResult = try service.runBackup(
        settings: settings,
        items: DefaultBackupItems.items(homeDirectory: root),
        now: Date(timeIntervalSince1970: 0)
    )

    let legacy = destination.appendingPathComponent(Machine.currentName()).appendingPathComponent("latest")
    try fileManager.createDirectory(at: legacy, withIntermediateDirectories: true)
    let original = legacy.appendingPathComponent("manifest.json")
    try Data("original".utf8).write(to: original)
    try "second".write(
        to: automations.appendingPathComponent("automation.toml"),
        atomically: true,
        encoding: .utf8
    )

    let secondResult = try service.runBackup(
        settings: settings,
        items: DefaultBackupItems.items(homeDirectory: root),
        now: Date(timeIntervalSince1970: 1),
        forceDaily: true
    )

    #expect(secondResult.latestURL == firstResult.latestURL)
    let unpacked = root.appendingPathComponent("Unpacked")
    try PayloadArchive.extract(archiveURL: #require(secondResult.latestURL), to: unpacked)
    #expect(try String(contentsOf: unpacked.appendingPathComponent("Codex/automations/automation.toml"), encoding: .utf8) == "second")
    #expect(try Data(contentsOf: original) == Data("original".utf8))
}

@Test func archivesKeepTheFiveMostRecentChangedDaysIndependently() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    let codex = root.appendingPathComponent(".codex")
    let core = codex.appendingPathComponent("automations/automation.toml")
    let operational = codex.appendingPathComponent("operational-data/data.json")
    for file in [core, operational] {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let destination = root.appendingPathComponent("Backup")
    let machine = destination.appendingPathComponent(Machine.currentName())
    let coreFolder = machine.appendingPathComponent("Archives/Core")
    try fm.createDirectory(at: coreFolder, withIntermediateDirectories: true)
    let unrelated = coreFolder.appendingPathComponent("manual.zip")
    try Data("keep".utf8).write(to: unrelated)

    let settings = BackupSettings(destinationRootPath: destination.path,
                                  enabledItemIDs: ["codex-automations", "codex-markdown-operational-data"])
    let calendar = Calendar(identifier: .gregorian)
    let service = BackupService()
    for day in 1...12 {
        try Data("day \(day)".utf8).write(to: core)
        if day % 2 == 1 {
            try Data("day \(day)".utf8).write(to: operational)
        }
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: day, hour: 12)))
        let result = try service.runBackup(settings: settings, items: DefaultBackupItems.items(homeDirectory: root), now: now)
        #expect(result.latestURL != nil)
        #expect(result.dailyURL != nil)
    }

    let coreNames = try fm.contentsOfDirectory(atPath: coreFolder.path).sorted()
    #expect(coreNames == ["2026-01-08.zip", "2026-01-09.zip", "2026-01-10.zip", "2026-01-11.zip", "2026-01-12.zip", "manual.zip"])
    let operationalNames = try fm.contentsOfDirectory(atPath: machine.appendingPathComponent("Archives/Operational").path).sorted()
    #expect(operationalNames == ["2026-01-03.zip", "2026-01-05.zip", "2026-01-07.zip", "2026-01-09.zip", "2026-01-11.zip"])
    #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
    let generations = try fm.contentsOfDirectory(atPath: SyncGenerationLayout.generationsURL(in: machine).path)
    #expect(generations.count == 1) // Neither category participates in peer sync.
}

@Test func upgradingArchiveLimitReusesTodaysBackupWithoutReplacingIt() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let settings = BackupSettings(destinationRootPath: root.path, enabledItemIDs: [])
    let machine = root.appendingPathComponent(Machine.currentName())
    let folder = machine.appendingPathComponent("Archives/Core")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for day in 1...7 {
        try Data([UInt8(day)]).write(to: folder.appendingPathComponent("2026-01-0\(day).zip"))
    }
    let receipt = """
    {"checked":"2026-01-07","archive":"2026-01-07.zip","signature":"original","itemIDs":[],"size":1}
    """
    try Data(receipt.utf8).write(to: machine.appendingPathComponent(".Core-receipt.json"))
    let now = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 1, day: 7, hour: 12)))
    let result = try BackupService().runBackup(settings: settings, items: [], now: now)
    #expect(result.manifest.warnings.isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == [
        "2026-01-03.zip", "2026-01-04.zip", "2026-01-05.zip", "2026-01-06.zip", "2026-01-07.zip"
    ])
    let current = try #require(result.latestURL)
    #expect(try Data(contentsOf: current) == Data([7]))
}

@Test func settingsStoreEnablesNewDefaultItemsForExistingSettings() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let socialPresence = codexHome.appendingPathComponent("social-presence", isDirectory: true)
    let repository = root.appending(relativePath: "Repositories/example-app")
    let settingsURL = root.appending(relativePath: "Application Support/Codex Keep/settings.json")

    try fileManager.createDirectory(at: socialPresence, withIntermediateDirectories: true)
    try writeGitConfig(
        in: repository,
        originURL: "git@github.com:example/example-app.git",
        fileManager: fileManager
    )
    try "keep".write(
        to: socialPresence.appendingPathComponent("social-log.md"),
        atomically: true,
        encoding: .utf8
    )
    try fileManager.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let previousSettings = BackupSettings(
        destinationRootPath: root.appendingPathComponent("Backup", isDirectory: true).path,
        enabledItemIDs: ["codex-automations"]
    )
    let encoder = JSONEncoder()
    try encoder.encode(previousSettings).write(to: settingsURL)

    let store = SettingsStore(
        fileManager: fileManager,
        settingsURL: settingsURL,
        homeDirectory: root
    )

    #expect(store.settings.enabledItemIDs.contains("codex-automations"))
    #expect(store.settings.enabledItemIDs.contains("codex-markdown-social-presence"))
    #expect(!store.settings.enabledItemIDs.contains("git-repo-dev-github.com-example-example-app"))
    #expect(store.settings.syncRepositoryDevFiles == false)
    #expect(store.settings.secondaryMachineMode == false)
}

private func writeGitConfig(in repository: URL, originURL: String, fileManager: FileManager) throws {
    let gitDirectory = repository.appendingPathComponent(".git", isDirectory: true)
    try fileManager.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
    try """
    [remote "origin"]
        url = \(originURL)
    """.write(to: gitDirectory.appendingPathComponent("config"), atomically: true, encoding: .utf8)
}

private extension URL {
    func appending(relativePath: String) -> URL {
        relativePath
            .split(separator: "/")
            .reduce(self) { partialURL, component in
                partialURL.appendingPathComponent(String(component))
            }
    }
}
