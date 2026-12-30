import Foundation
import CryptoKit
import Darwin

/// A single, explicitly paired Mac. Only the initiator needs outbound SSH access.
public struct DirectPair: Codable, Equatable, Sendable {
    public let peer: String
    let address: String
    let initiates: Bool

    func allows(_ settings: BackupSettings) -> Bool {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { UInt8($0).map(String.init) == String($0) }
            && octets[0] == "100" && (64...127).contains(Int(octets[1]) ?? 0)
            && peer.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil && peer != Machine.currentName()
            && settings.trustedMachineNames.contains(peer) && !settings.removedMachineNames.contains(peer)
    }
}

extension BackupSettings {
    var exchangeRoot: URL {
        if directSync != nil { return workRoot.appendingPathComponent("Direct", isDirectory: true) }
        return URL(fileURLWithPath: destinationRootPath).standardizedFileURL
    }
}

enum DirectError: Error { case unavailable, invalid, interrupted }

/// A length-prefixed conversation over one authenticated SSH channel. Each side
/// offers only its current generation, never arbitrary filenames or backup ZIPs.
struct DirectSession {
    let input: FileHandle
    let output: FileHandle
    let root: URL
    let local: String
    let peer: String

    private func write(_ data: Data) throws {
        guard data.count <= 64 * 1024 * 1024 else { throw DirectError.invalid }
        var size = UInt32(data.count).bigEndian
        try output.write(contentsOf: withUnsafeBytes(of: &size) { Data($0) })
        try output.write(contentsOf: data)
    }

    private func read(_ limit: Int) throws -> Data {
        func exact(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                guard let part = try input.read(upToCount: count - data.count), !part.isEmpty else {
                    throw DirectError.interrupted
                }
                data.append(part)
            }
            return data
        }
        let size = try exact(4).reduce(0) { ($0 << 8) | Int($1) }
        guard size <= limit else { throw DirectError.invalid }
        return try exact(size)
    }

    private func valid(_ record: CheckIn, name: String) -> Bool {
        record.machine == name && record.generation.wholeMatch(of: /[0-9]{8}-[0-9]{6}-[0-9]{3}-[A-F0-9-]{36}\.json/) != nil
    }

    private func decode(_ data: Data, name: String) throws -> BackupManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(BackupManifest.self, from: data)
        let paths = manifest.files.map(\.backupRelativePath) + manifest.tombstones.map(\.backupRelativePath)
        guard manifest.appName == "Codex Keep", manifest.schemaVersion == 1, manifest.machineName == name,
              Set(paths).count == paths.count, paths.allSatisfy({ path in
                  SyncPathPolicy.isSyncable(path) && !path.contains("\0") &&
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
              }), manifest.files.allSatisfy({ $0.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil && $0.byteCount <= 64 * 1024 * 1024 })
        else { throw DirectError.invalid }
        return manifest
    }

    private func send(_ record: CheckIn, from machine: URL) throws -> Int {
        let requested = try read(1)
        if requested == Data([0]) { return 0 }
        guard requested == Data([1]) else { throw DirectError.invalid }
        let url = SyncGenerationLayout.generationsURL(in: machine).appendingPathComponent(record.generation)
        let data = try Data(contentsOf: url)
        let manifest = try decode(data, name: local)
        try write(data)
        let hashes = try JSONDecoder().decode([String].self, from: read(8 * 1024 * 1024))
        let offered = Set(manifest.files.map(\.sha256))
        guard Set(hashes).count == hashes.count, offered.isSuperset(of: hashes) else { throw DirectError.invalid }
        for hash in hashes {
            let blob = SyncGenerationLayout.blobURL(for: hash, in: SyncGenerationLayout.blobsURL(in: machine))
            guard try blob.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw DirectError.invalid }
            let bytes = try Data(contentsOf: blob)
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hash else {
                throw DirectError.invalid
            }
            try write(bytes)
        }
        guard try read(1) == Data([1]) else { throw DirectError.interrupted }
        return hashes.count
    }

    private func receive(_ record: CheckIn) throws -> Int {
        let machine = root.appendingPathComponent(peer)
        let generations = SyncGenerationLayout.generationsURL(in: machine)
        let blobs = SyncGenerationLayout.blobsURL(in: machine)
        let url = generations.appendingPathComponent(record.generation)
        let previous = CheckIn.read(machine)
        if let previous, previous.generation > record.generation || previous.checked > record.checked {
            throw DirectError.invalid
        }
        if previous?.generation == record.generation, let cached = SyncGenerationLayout.read(url, machine: machine),
           cached.files.allSatisfy({ file in
               let blob = SyncGenerationLayout.blobURL(for: file.sha256, in: blobs)
               return (try? BackupService.sha256(for: blob)) == file.sha256
           }) {
            try CheckIn.publish(record, in: machine, state: .confirmed)
            try write(Data([0]))
            return 0
        }
        try write(Data([1]))
        let data = try read(16 * 1024 * 1024)
        let manifest = try decode(data, name: peer)
        let sizes = Dictionary(manifest.files.map { ($0.sha256, $0.byteCount) }, uniquingKeysWith: { a, _ in a })
        let missing = sizes.keys.filter { hash in
            let url = SyncGenerationLayout.blobURL(for: hash, in: blobs)
            return (try? BackupService.sha256(for: url)) != hash
        }
        try write(JSONEncoder().encode(missing))
        let fm = FileManager.default
        for hash in missing {
            guard let size = sizes[hash] else { throw DirectError.invalid }
            let bytes = try read(Int(size))
            guard bytes.count == size, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hash
            else { throw DirectError.invalid }
            let blob = SyncGenerationLayout.blobURL(for: hash, in: blobs)
            try fm.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: blob, options: .atomic)
        }
        // The check-in is the commit point. Interrupted transfers leave the prior generation usable.
        try fm.createDirectory(at: generations, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try CheckIn.publish(record, in: machine, state: .confirmed)
        try write(Data([1]))
        try BackupService().pruneSyncGenerations(in: generations, blobsURL: blobs)
        return missing.count
    }

    func exchange(initiates: Bool) throws -> (sent: Int, received: Int) {
        let machine = root.appendingPathComponent(local)
        guard let own = CheckIn.read(machine), valid(own, name: local) else { throw DirectError.unavailable }
        try write(JSONEncoder().encode(own))
        let remote = try JSONDecoder().decode(CheckIn.self, from: read(4096))
        guard valid(remote, name: peer) else { throw DirectError.invalid }
        if initiates {
            let sent = try send(own, from: machine)
            return (sent, try receive(remote))
        }
        let received = try receive(remote)
        return (try send(own, from: machine), received)
    }
}

public enum DirectSync {
    public static func respond() throws {
        _ = alarm(90)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let settings = try decoder.decode(BackupSettings.self, from: Data(contentsOf: SettingsStore.defaultSettingsURL()))
        guard let pair = settings.directSync, !pair.initiates, pair.allows(settings),
              ProcessInfo.processInfo.environment["SSH_CONNECTION"]?.split(separator: " ").first == Substring(pair.address)
        else { throw DirectError.unavailable }
        _ = try DirectSession(input: .standardInput, output: .standardOutput, root: settings.exchangeRoot,
                              local: Machine.currentName(), peer: pair.peer).exchange(initiates: false)
    }

    public static func connect(settings: BackupSettings) throws -> String? {
        guard let pair = settings.directSync, pair.initiates else { return nil }
        guard pair.allows(settings) else { throw DirectError.unavailable }
        let hosts = SettingsStore.defaultSettingsURL().deletingLastPathComponent().appendingPathComponent("direct_hosts")
        let process = Process(), outgoing = Pipe(), incoming = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", "/dev/null", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                             "-oGlobalKnownHostsFile=/dev/null", "-oUserKnownHostsFile=\"\(hosts.path)\"",
                             "-oUpdateHostKeys=no", "-oConnectTimeout=6", "-oServerAliveInterval=10",
                             "-oServerAliveCountMax=2", pair.address,
                             "'/Applications/Codex Keep.app/Contents/MacOS/CodexKeep' --direct-exchange"]
        process.standardInput = outgoing
        process.standardOutput = incoming
        process.standardError = FileHandle.nullDevice
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
            if process.isRunning { process.terminate() }
        }
        defer {
            try? outgoing.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let result = try DirectSession(input: incoming.fileHandleForReading, output: outgoing.fileHandleForWriting,
                                       root: settings.exchangeRoot, local: Machine.currentName(), peer: pair.peer)
            .exchange(initiates: true)
        try outgoing.fileHandleForWriting.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DirectError.interrupted }
        return "Direct sync with \(pair.peer) · sent \(result.sent), received \(result.received) content files"
    }
}
