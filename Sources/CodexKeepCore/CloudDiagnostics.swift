import Foundation
import Darwin

/// Only recognise a specific CloudDocs failure. An executing sync-down can spend
/// hours applying records without advancing last-sync. Unknown formats fail closed.
struct CloudStall: Codable, Equatable {
    let operation: String
    let checkpoint: String
    let retry: TimeInterval
    // Optional so a ledger from 0.2.6 (download stalls only) retains its cooldown.
    let upload: Bool?

    init(operation: String, checkpoint: String, retry: TimeInterval, upload: Bool? = nil) {
        self.operation = operation
        self.checkpoint = checkpoint
        self.retry = retry
        self.upload = upload
    }

    private struct Rejection {
        let request: Substring
        let uuid: Substring
        let delay: Double
        let code: Int
    }

    // A partial failure is only actionable if the rejected record belongs to
    // this exact parent. Never borrow a retry delay from another operation.
    private static func rejection(_ op: String, lines: [String]) -> Rejection? {
        guard op.contains("last-error:<CKError") else { return nil }
        let partial = op.contains(#""Partial Failure" (2/1011)"#)
        let line: String
        if partial {
            guard op.hasSuffix("partial errors: {"), let index = lines.firstIndex(of: op),
                  index + 2 < lines.count, lines[index + 2] == "}> sub {" else { return nil }
            line = lines[index + 1]
            guard line.contains("<CKError") else { return nil }
        } else {
            line = op
        }
        guard let attempt = line.firstMatch(of: /"Server Rejected Request" \(15\/2039\); op = ([A-Fa-f0-9]+); uuid = ([a-fA-F0-9-]+); Retry after ([0-9]+(?:\.[0-9]+)?) seconds/),
              UUID(uuidString: String(attempt.2)) != nil,
              op.contains("uuid = \(attempt.2);"),
              let seconds = Double(attempt.3), seconds.isFinite else { return nil }
        return Rejection(request: attempt.1, uuid: attempt.2, delay: seconds, code: partial ? 2 : 15)
    }

    static func parse(_ dump: String) -> Self? {
        let lines = dump.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func unique(_ prefix: String) -> String? {
            let matches = lines.filter { $0.hasPrefix(prefix) }
            return matches.count == 1 ? matches.first : nil
        }
        guard unique("+ network:") == "+ network: online",
              let last = unique("last-sync:")?.firstMatch(of: /^last-sync:(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) nextRank:\d+/),
              let server = unique("+ items:")?.firstMatch(of: /client:.*\(\d+\),\s+server:.*\((\d+)\)/),
              let sync = unique("+ sync:"),
              let op = unique("operation:"),
              let id = op.firstMatch(of: /\(([A-Fa-f0-9]+)\) sync-(up|down)\/com\.apple\.CloudDocs executing\s/),
              let failure = rejection(op, lines: lines)
        else { return nil }
        let retries = lines.filter { $0.localizedCaseInsensitiveContains("retry after") }
        guard retries.allSatisfy({ $0.matches(of: /Retry after/).count == 1 }) else { return nil }
        let children = lines.filter { $0.hasPrefix("<CK") }
        let executing = lines.filter { $0.contains(" executing ") }
        // Local indexing and removal of old folders change the client count
        // and rank even while the same rejected CloudKit request is waiting.
        let checkpoint = "\(last.1) \(server.1)"
        let uploading = id.2 == "up"
        let operation = "\(id.2)-\(id.1)-\(failure.request)-\(failure.uuid)"
        func finished(_ failure: Rejection, write: Bool) -> Bool {
            let type = write ? "CKModifyRecordsOperation" : "CKFetchRecordZoneChangesOperation"
            return children.contains { $0.hasPrefix("<\(type): ")
                && $0.hasSuffix(" \(failure.request) last-error: CKErrorDomain:\(failure.code) finished>,") }
        }
        if uploading {
            guard sync.wholeMatch(of: /\+ sync:\s+\[sync-up running\](?: \[sync-down waiting to be scheduled\])? \[scheduling: <deadline sync: suspended \(1\)>\]/) != nil else { return nil }
        } else {
            guard failure.code == 15,
                  sync.wholeMatch(of: /\+ sync:\s+\[sync-up waiting for sync down\] \[scheduling: <deadline sync: suspended \(1\)>\]/) != nil else { return nil }
        }
        guard finished(failure, write: uploading), children.count == retries.count,
              executing.count == retries.count, lines.allSatisfy({ !$0.contains(" executing>") }) else { return nil }
        if retries.count == 1 {
            return Self(operation: operation, checkpoint: checkpoint, retry: failure.delay, upload: uploading)
        }

        // CloudDocs can separately report a single rejected document upload.
        // Track both attempts and restart the observation if either one changes.
        guard retries.count == 2, let file = executing.first(where: { $0 != op }),
              file.hasPrefix("com.apple.CloudDocs: "),
              let fileID = file.firstMatch(of: /\(([A-Fa-f0-9]+)\) upload\/com\.apple\.CloudDocs records-left:1 progress:0\.0%\s/),
              let extra = rejection(file, lines: lines), extra.code == 2, finished(extra, write: true),
              extra.uuid != failure.uuid, extra.request != failure.request else { return nil }
        return Self(operation: "\(operation)-\(fileID.1)-\(extra.request)-\(extra.uuid)",
                    checkpoint: "\(checkpoint) \(failure.delay) \(extra.delay)",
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

    // Filter known local housekeeping at source so thousands of deletion
    // jobs cannot overflow the log buffer. Keep transfers, user requests,
    // server changes and unfamiliar successful jobs as vetoes. An FS read
    // followed by a local handoff to FP can succeed with CloudKit blocked.
    private static let localHandoff = #"""
        (eventMessage CONTAINS "jobCompleted(fp("
         AND (eventMessage CONTAINS " create-item(propagated:<docID(" OR eventMessage CONTAINS " update-item(propagated:<docID(")
         AND eventMessage CONTAINS "why:itemChangedRemotely|contentUpdate sched:")
        OR (eventMessage CONTAINS "jobCompleted(fs(" AND eventMessage CONTAINS " fetch-content(docID("
            AND eventMessage CONTAINS "why:itemChangedRemotely sched:")
        """#

    private static let housekeeping = #"""
        (eventMessage CONTAINS "jobCompleted(fp(" AND eventMessage CONTAINS " fetch-event-stream(.root) why: sched:")
        OR (eventMessage CONTAINS " update-item(" AND eventMessage CONTAINS "why:itemChangedRemotely sched:")
        OR eventMessage CONTAINS " fetch-metadata(" OR eventMessage CONTAINS " delete-item("
        OR eventMessage CONTAINS " delete-folder-if-empty(" OR eventMessage CONTAINS " deletion-acked("
        OR eventMessage CONTAINS " mark-parent-deleted("
        OR (eventMessage CONTAINS " resnapshot-children(" AND eventMessage CONTAINS "folderDeletedInTree")
        """#

    static let progressPredicate = #"""
        (process == "bird" AND (eventMessage CONTAINS "record was" OR eventMessage CONTAINS "transferred"))
        OR (process == "fileproviderd" AND category BEGINSWITH "com.apple.CloudDocs.iCloudDriveFileProvider"
            AND eventMessage CONTAINS "jobCompleted(" AND eventMessage CONTAINS "✅"
            AND (eventMessage CONTAINS "userRequest" OR
                (NOT (\#(localHandoff)) AND (eventMessage CONTAINS "contentUpdate" OR NOT (\#(housekeeping))))))
        """#

    // Overlap adjacent five-minute observations. Failed or overfull queries veto recovery.
    static func quiet() -> Bool {
        guard let log = output("/usr/bin/log", ["show", "--last", "12m", "--info", "--style", "compact", "--predicate", progressPredicate])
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
        // launchctl can inspect this protected job but may refuse to signal it.
        // Recheck the current user's exact executable and PID immediately before SIGTERM.
        return signalService(expected, current: bird(), send: Darwin.kill)
    }

    static func signalService(_ expected: Int32, current: Service?, send: (Int32, Int32) -> Int32) -> Bool {
        guard expected > 1, let current, current.pid == expected,
              current.age >= RecoveryLedger.cooldown else { return false }
        return send(expected, SIGTERM) == 0
    }
}
