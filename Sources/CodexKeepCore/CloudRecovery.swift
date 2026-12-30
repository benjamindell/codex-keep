import Foundation
import CryptoKit
import Darwin

struct RecoveryDemand: Equatable {
    let fingerprint: String
    let paths: [String]
    let peer: Date?
}

struct RecoveryLedger: Codable, Equatable {
    struct Observation: Codable, Equatable {
        let stall: CloudStall
        let pid: Int32
        let demand: String
        let start: Date
        var last: Date
        var uptime: TimeInterval
    }

    struct Attempt: Codable, Equatable {
        let date: Date
        let pid: Int32
        let paths: [String]
        let peer: Date?
        var result: String
        var returned = false
        var resolved = false
        var updated: Date
    }

    var observation: Observation?
    var attempt: Attempt?
    static let cooldown: TimeInterval = 12 * 3600

    mutating func eligible(_ stall: CloudStall, service: CloudDiagnostics.Service, demand: RecoveryDemand,
                           now: Date, uptime: TimeInterval) -> Bool {
        let gap = now.timeIntervalSince(observation?.last ?? now)
        let awake = uptime - (observation?.uptime ?? uptime)
        guard stall.upload != true || !demand.paths.isEmpty else {
            observation = nil
            return false
        }
        guard var old = observation, old.pid == service.pid, old.stall == stall, old.demand == demand.fingerprint,
              gap >= 0, gap <= 2 * BackupSettings.syncInterval, awake >= 0, abs(awake - gap) < 5 else {
            observation = Observation(stall: stall, pid: service.pid, demand: demand.fingerprint,
                                      start: now, last: now, uptime: uptime)
            return false
        }
        old.last = now
        old.uptime = uptime
        observation = old
        // Measure Apple's entire delay from first sight of this specific failure.
        return now.timeIntervalSince(old.start) >= max(7200, stall.retry)
            && service.age >= Self.cooldown
            && (attempt.map { now.timeIntervalSince($0.date) >= Self.cooldown } ?? true)
    }

    mutating func followUp(now: Date, pid: Int32?, confirmed: Bool, peer: Date?) {
        guard var a = attempt, !a.resolved else { return }
        let returned = a.returned || (pid != nil && pid != a.pid)
        let progress = !a.paths.isEmpty ? confirmed : peer.map { $0 > (a.peer ?? .distantFuture) } == true
        let result: String
        if returned && progress {
            result = !a.paths.isEmpty ? "Uploads confirmed after restart" : "New peer check-in received after restart"
            a.resolved = true
        } else if now.timeIntervalSince(a.date) >= 1800 {
            result = returned ? "Service returned, sync still unconfirmed" : "Service restart unconfirmed"
        } else if returned {
            result = "Service returned, checking sync"
        } else { return }
        guard result != a.result || returned != a.returned else { return }
        a.returned = returned
        a.result = result
        a.updated = now
        attempt = a
    }

    // Reserve the slot before signalling bird, even if Keep quits or the signal fails.
    mutating func perform(now: Date, service: CloudDiagnostics.Service, demand: RecoveryDemand,
                          save: (Self) throws -> Void, restart: (Int32) -> Bool) throws {
        observation = nil
        attempt = Attempt(date: now, pid: service.pid, paths: demand.paths, peer: demand.peer,
                          result: "Restart requested", updated: now)
        try save(self)
        if restart(service.pid) {
            attempt?.result = "Restart signal sent, checking service"
        } else {
            attempt?.result = "Restart signal failed or service changed"
            attempt?.resolved = true
        }
        try save(self)
    }
}

public enum CloudRecovery {
    public static let preference = "AutomaticallyRecoverICloud"
    static var enabled: Bool { UserDefaults.standard.object(forKey: preference) as? Bool ?? true }
    private static var ledger: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Codex Keep/iCloud-recovery.json")
    }

    private static func load() throws -> RecoveryLedger {
        guard FileManager.default.fileExists(atPath: ledger.path) else { return RecoveryLedger() }
        return try JSONDecoder().decode(RecoveryLedger.self, from: Data(contentsOf: ledger))
    }

    private static func save(_ state: RecoveryLedger) throws {
        try JSONEncoder().encode(state).write(to: ledger, options: .atomic)
    }

    public static var lastResult: String? {
        guard let attempt = try? load().attempt else { return nil }
        return "\(attempt.date.formatted()) · \(attempt.result)"
    }

    static func demand(machine: URL, files: [OutstandingUpload], peer: Date?, now: Date,
                       probe: UploadProbe) -> RecoveryDemand? {
        // A peer may simply be asleep. Even an overdue check-in needs an
        // independently verified, persistent rejection on this Mac.
        guard !files.isEmpty || (peer.map { now.timeIntervalSince($0) > 900 } ?? false) else { return nil }
        var keys = [machine.path, String(peer?.timeIntervalSince1970 ?? 0)]
        for file in files {
            let heartbeat = file.id == "Exchange/CheckIn.json"
            guard heartbeat || UploadRepair.managed(file.id) else { return nil }
            let value = probe.read(machine.appendingPathComponent(file.id))
            guard value.canRecoverService, !value.version.isEmpty, value.version == file.version else { return nil }
            keys.append(heartbeat ? file.id : file.id + value.version)
        }
        if files.isEmpty, probe.read(CheckIn.url(machine)).state != .confirmed { return nil }
        let digest = SHA256.hash(data: Data(keys.joined(separator: "\n").utf8))
        return RecoveryDemand(fingerprint: Data(digest).base64EncodedString(), paths: files.map(\.id), peer: peer)
    }

    // A file pruned during retention is not proof of a successful upload.
    static func confirmed(_ paths: [String], machine: URL, probe: UploadProbe) -> Bool {
        !paths.isEmpty && paths.allSatisfy { path in
            (UploadRepair.managed(path) || path == "Exchange/CheckIn.json")
                && probe.read(machine.appendingPathComponent(path)).state == .confirmed
        }
    }

    // Called on the serial backup worker before replacing this Mac's check-in.
    public static func check(settings: BackupSettings, report: UploadReport, result: BackupResult) throws -> String? {
        guard #available(macOS 26, *) else { return nil }
        let root = URL(fileURLWithPath: settings.destinationRootPath).resolvingSymlinksInPath()
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard root.path.hasPrefix(home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/").path + "/"),
              let probe = UploadProbe.forDestination(root) else { return nil }
        let directory = ledger.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent(".recovery.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        let old = try load()
        var state = old
        let machine = root.appendingPathComponent(Machine.currentName())
        func latestPeer() -> Date? {
            guard settings.directSync == nil else { return nil }
            return settings.trustedMachineNames.compactMap { CheckIn.read(root.appendingPathComponent($0))?.checked }.max()
        }
        let now = Date(), peer = latestPeer()
        if old.attempt?.resolved == false {
            state.followUp(now: now, pid: CloudDiagnostics.bird()?.pid,
                           confirmed: report.files.isEmpty && confirmed(old.attempt?.paths ?? [], machine: machine, probe: probe),
                           peer: peer)
        }
        func finish(_ message: String?) throws -> String? {
            if state != old { try save(state) }
            return state.attempt != old.attempt ? state.attempt?.result : message
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard enabled, let demand = demand(machine: machine, files: report.files, peer: peer, now: now, probe: probe),
              probe.online(), let failure = CloudDiagnostics.stall(), let service = CloudDiagnostics.bird(),
              CloudDiagnostics.quiet() else {
            state.observation = nil
            return try finish(nil)
        }
        guard state.eligible(failure, service: service, demand: demand, now: now, uptime: uptime) else {
            return try finish("iCloud server rejection · waiting for sync progress, Apple’s retry delay and restart limits")
        }
        let fresh = try CheckIn.uploadStatus(settings: settings, result: result)
        guard enabled, probe.online(), Self.demand(machine: machine, files: fresh.files, peer: latestPeer(),
              now: Date(), probe: probe) == demand, CloudDiagnostics.stall() == failure,
              CloudDiagnostics.quiet(), CloudDiagnostics.bird()?.pid == service.pid,
              Date().timeIntervalSince(now) < 45, enabled else {
            state.observation = nil
            return try finish("iCloud recovery deferred after recheck")
        }
        try state.perform(now: Date(), service: service, demand: demand, save: save, restart: CloudDiagnostics.restart)
        return state.attempt?.result
    }
}
