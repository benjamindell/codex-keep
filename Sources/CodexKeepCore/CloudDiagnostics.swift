import Foundation
import Darwin

/// Only recognise a specific CloudDocs failure. An executing sync-down can spend
/// hours applying records without advancing last-sync. Unknown formats fail closed.
struct CloudStall: Codable, Equatable {
    let operation: String
    let checkpoint: String
    let retry: TimeInterval
    // Optional so a ledger from 0.2.6 (download stalls only) retains its cooldown.
    var upload: Bool?

    private static func rejection(_ line: String) -> (request: Substring, uuid: Substring, delay: Double)? {
        guard line.contains(#""Server Rejected Request" (15/2039)"#),
              let attempt = line.firstMatch(of: /op = ([A-Fa-f0-9]+); uuid = ([a-fA-F0-9-]+); Retry after ([0-9]+(?:\.[0-9]+)?) seconds/),
              UUID(uuidString: String(attempt.2)) != nil,
              let seconds = Double(attempt.3), seconds.isFinite else { return nil }
        return (attempt.1, attempt.2, seconds)
    }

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
              let sync = unique("+ sync:"),
              let op = unique("operation:"),
              let id = op.firstMatch(of: /\(([A-Fa-f0-9]+)\) sync-(up|down)\/com\.apple\.CloudDocs executing\s/),
              op.contains("last-error:<CKError"), let failure = rejection(op)
        else { return nil }
        let retries = lines.filter { $0.localizedCaseInsensitiveContains("retry after") }
        let children = lines.filter { $0.hasPrefix("<CK") }
        let executing = lines.filter { $0.contains(" executing ") }
        var stall = Self(operation: "\(id.1)-\(failure.uuid)", checkpoint: "\(last) \(items)", retry: failure.delay)
        if id.2 == "down" {
            guard sync.contains("[sync-up waiting for sync down]"), retries.count == 1,
                  executing == [op], children.allSatisfy({ $0.contains(" finished>") }) else { return nil }
            return stall
        }

        // The parent remains 'executing' during backoff. Only the matching,
        // finished CloudKit write is safe to treat as idle.
        func finished(_ request: Substring, code: Int) -> Bool {
            children.contains { $0.hasPrefix("<CKModifyRecordsOperation: ")
                && $0.hasSuffix(" \(request) last-error: CKErrorDomain:\(code) finished>,") }
        }
        guard sync.wholeMatch(of: /\+ sync:\s+\[sync-up running\](?: \[sync-down waiting to be scheduled\])? \[scheduling: <deadline sync: suspended \(1\)>\]/) != nil,
              finished(failure.request, code: 15), children.count == retries.count,
              executing.count == retries.count else { return nil }
        if retries.count == 1 {
            stall.upload = true
            return stall
        }

        // CloudDocs can separately report a single rejected document upload.
        // Track both attempts and restart the observation if either one changes.
        guard retries.count == 2, let file = executing.first(where: { $0 != op }),
              file.hasPrefix("com.apple.CloudDocs: "),
              let fileID = file.firstMatch(of: /\(([A-Fa-f0-9]+)\) upload\/com\.apple\.CloudDocs records-left:1 progress:0\.0%\s/),
              file.contains(#""Partial Failure" (2/1011)"#),
              let detail = unique("documentContent/"), let extra = rejection(detail),
              file.contains("uuid = \(extra.uuid);"), finished(extra.request, code: 2),
              extra.uuid != failure.uuid else { return nil }
        return Self(operation: "\(stall.operation)-\(fileID.1)-\(extra.uuid)",
                    checkpoint: "\(stall.checkpoint) \(failure.delay) \(extra.delay)",
                    retry: max(failure.delay, extra.delay), upload: true)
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
        let predicate = #"""
        (process == "bird" AND (eventMessage CONTAINS "record was" OR eventMessage CONTAINS "transferred"))
        OR (process == "fileproviderd" AND category BEGINSWITH "com.apple.CloudDocs.iCloudDriveFileProvider"
            AND ((eventMessage CONTAINS "jobCompleted(" AND eventMessage CONTAINS "✅")
                 OR eventMessage CONTAINS "delete:ready"))
        """#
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
