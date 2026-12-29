import Foundation
import Darwin

/// Only recognise a specific CloudDocs failure. An executing sync-down can spend
/// hours applying records without advancing last-sync. Unknown formats fail closed.
struct CloudStall: Codable, Equatable {
    let operation: String
    let checkpoint: String
    let retry: TimeInterval

    static func parse(_ dump: String) -> Self? {
        let lines = dump.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func unique(_ prefix: String) -> String? {
            let matches = lines.filter { $0.hasPrefix(prefix) }
            return matches.count == 1 ? matches.first : nil
        }
        guard unique("+ network:") == "+ network: online",
              let last = unique("last-sync:")?.prefix(55), last.contains("nextRank:"),
              let items = unique("+ items:"), items.contains("client:"), items.contains("server:"),
              let sync = unique("+ sync:"), sync.contains("[sync-up waiting for sync down]"),
              let op = unique("operation:"),
              let id = op.firstMatch(of: /\(([A-Fa-f0-9]+)\) sync-down\/com\.apple\.CloudDocs\s/),
              op.contains("last-error:<CKError"), op.contains(#""Server Rejected Request" (15/2039)"#),
              let attempt = op.firstMatch(of: /uuid = ([a-fA-F0-9-]+);/), UUID(uuidString: String(attempt.1)) != nil,
              let delay = op.firstMatch(of: /Retry after ([0-9]+(?:\.[0-9]+)?) seconds/),
              let seconds = Double(delay.1), seconds.isFinite,
              lines.filter({ $0.localizedCaseInsensitiveContains("retry after") }).count == 1,
              !lines.contains(where: { $0.hasPrefix("<CK") && $0.contains(" executing") })
        else { return nil }
        return Self(operation: "\(id.1)-\(attempt.1)", checkpoint: "\(last) \(items)", retry: seconds)
    }
}

enum CloudDiagnostics {
    private static var service: String { "gui/\(getuid())/com.apple.bird" }
    private static let executable = "/System/Library/PrivateFrameworks/iCloudDriveCore.framework/Versions/A/Support/bird"

    // Read only the diagnostic header, never the file listing. Limit time and
    // memory even if a utility wedges or the unified log is very busy.
    static func output(_ path: String, _ arguments: [String], through marker: String? = nil) -> String? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        let reader = pipe.fileHandleForReading
        defer {
            try? reader.close()
            if process.isRunning { process.terminate() }
        }
        let deadline = DispatchTime.now() + 5
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        let boundary = marker.map { Data($0.utf8) }
        while DispatchTime.now() < deadline && data.count < 512 * 1024 {
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 { return nil }
            if ready == 0 { continue }
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            let start = max(0, data.count - (boundary?.count ?? 0))
            data.append(chunk)
            if let boundary, let range = data.range(of: boundary, in: start..<data.count) {
                return String(data: data[..<range.lowerBound], encoding: .utf8)
            }
        }
        guard marker == nil, data.count < 512 * 1024, done.wait(timeout: deadline) == .success,
              process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func stall() -> CloudStall? {
        guard let dump = output("/usr/bin/brctl", ["dump", "-i", "com~apple~CloudDocs"], through: "server items (last-sync:")
        else { return nil }
        return CloudStall.parse(dump)
    }

    // Overlap adjacent five-minute observations. A failed or overfull log
    // query also vetoes recovery. Silence alone can never trigger a restart.
    static func quiet() -> Bool {
        let predicate = #"(process == "bird" AND (eventMessage CONTAINS "record was" OR eventMessage CONTAINS "transferred")) OR (process == "fileproviderd" AND eventMessage CONTAINS "iCloudDriveFileProvider" AND eventMessage CONTAINS "jobCompleted(" AND eventMessage CONTAINS "✅")"#
        guard let log = output("/usr/bin/log", ["show", "--last", "12m", "--info", "--style", "compact", "--predicate", predicate])
        else { return false }
        let rows = log.split(separator: "\n")
        return rows.count == 1 && rows[0].hasPrefix("Timestamp")
    }

    struct Service {
        let pid: Int32
        let age: TimeInterval
    }

    static func bird() -> Service? {
        guard getuid() != 0, getuid() == geteuid(),
              let job = output("/bin/launchctl", ["print", service]),
              job.contains("\n\tprogram = \(executable)\n"),
              let match = job.firstMatch(of: /\n\tpid = ([0-9]+)\n/), let pid = Int32(match.1), pid > 1,
              let ps = output("/bin/ps", ["-p", String(pid), "-o", "etime=,uid=,comm="]) else { return nil }
        let fields = ps.split(whereSeparator: \.isWhitespace)
        guard fields.count == 3, fields[1] == String(getuid()), fields[2] == executable,
              let time = fields[0].wholeMatch(of: /(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)/) else { return nil }
        let days = Double(time.1 ?? "0") ?? 0
        let hours = Double(time.2 ?? "0") ?? 0
        let minutes = Double(time.3) ?? 0
        return Service(pid: pid, age: days * 86400 + hours * 3600 + minutes * 60 + (Double(time.4) ?? 0))
    }

    static func restart(_ expected: Int32) -> Bool {
        guard bird()?.pid == expected else { return false }
        return output("/bin/launchctl", ["kill", "SIGTERM", service]) != nil
    }
}
