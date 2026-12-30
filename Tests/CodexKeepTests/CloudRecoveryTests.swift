import Foundation
import Darwin
import Testing
@testable import CodexKeepCore

struct CloudRecoveryTests {
    private let failed = """
    last-sync:2026-12-29 01:42:27.983 nextRank:4728125 minUsedTime:0
        + network: online
        + items: client:1.2 million (1174912), server: 1.2 million (1174769)
        + sync: \u{1b}[32m[sync-up waiting for sync down]\u{1b}[0m [scheduling: <deadline sync: suspended (1)>]
          operation: 0xabc (7424826D) sync-down/com.apple.CloudDocs executing duration:14m last-error:<CKError 0xabc: "Server Rejected Request" (15/2039); op = ABC; uuid = 40B500EC-1F53-4941-9CEC-17E6734F8C2D; Retry after 4123.0 seconds; container ID = "com.apple.clouddocs"> sub {
            <CKFetchRecordZoneChangesOperation: 0xabc ABC last-error: CKErrorDomain:15 finished>,
          }
    """
    private let bird = CloudDiagnostics.Service(pid: 425, age: 50000)
    private let pending = RecoveryDemand(fingerprint: "same", paths: ["Exchange/CheckIn.json"], peer: nil)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func requiresSpecificBlockedOperationAndKnownRetry() throws {
        let stall = try #require(CloudStall.parse(failed))
        #expect(stall.retry == 4123)
        for (before, after) in [("online", "offline"), ("15/2039", "9/100"), ("4123.0", "unknown"),
                                ("uuid =", "id ="), ("waiting for", "performing"), ("CloudDocs", "Other"),
                                ("last-error:", "previous-error:")] {
            #expect(CloudStall.parse(failed.replacingOccurrences(of: before, with: after)) == nil)
        }
        #expect(CloudStall.parse(failed + "\n <CKFetchRecordZoneChangesOperation: 0xabc last-error: (null):0 executing>,") == nil)
        #expect(CloudStall.parse(failed + "\n Retry after 8000 seconds") == nil)
        #expect(CloudStall.parse(String(failed.prefix(while: { $0 != "<" }))) == nil)
    }

    private var upload: String {
        failed.replacingOccurrences(of: "sync-up waiting for sync down", with: "sync-up running")
            .replacingOccurrences(of: "sync-down/", with: "sync-up/")
            .replacingOccurrences(of: "CKFetchRecordZoneChangesOperation", with: "CKModifyRecordsOperation")
    }

    private var partialUpload: String {
        upload.replacingOccurrences(of: #"0xabc: "Server Rejected Request""#, with: """
        0xabc: "Partial Failure" (2/1011); "Failed to modify some records"; uuid = 40B500EC-1F53-4941-9CEC-17E6734F8C2D; container ID = "com.apple.clouddocs"; partial errors: {
            document/example = <CKError 0xdef: "Server Rejected Request"
        """).replacingOccurrences(of: #"; container ID = "com.apple.clouddocs"> sub {"#, with: ">\n}> sub {")
            .replacingOccurrences(of: "Domain:15", with: "Domain:2")
    }

    @Test func partialWriteNeedsOneLinkedRejectionAndFinishedChild() throws {
        let stall = try #require(CloudStall.parse(partialUpload))
        #expect(stall.retry == 4123 && stall.upload == true)
        for (before, after) in [("40B500EC-1F53-4941-9CEC-17E6734F8C2D; container", "41B500EC-1F53-4941-9CEC-17E6734F8C2D; container"),
                                ("finished", "executing"), ("15/2039", "15/1234"), ("Domain:2", "Domain:15"),
                                ("}> sub {", "another error\n}> sub {"), ("ABC last-error:", "AAA last-error:"),
                                ("4123.0 seconds", "4123.0 seconds; Retry after 8200 seconds")] {
            #expect(CloudStall.parse(partialUpload.replacingOccurrences(of: before, with: after)) == nil)
        }
        let housekeeping = partialUpload.replacingOccurrences(of: "1174912", with: "1174800")
            .replacingOccurrences(of: "4728125", with: "4728145")
        #expect(CloudStall.parse(housekeeping) == stall)
        for (before, after) in [("1174769", "1174768"), ("01:42:27", "01:43:27")] {
            let advanced = try #require(CloudStall.parse(partialUpload.replacingOccurrences(of: before, with: after)))
            #expect(advanced != stall)
        }
    }

    @Test func ignoreOnlyLocalHousekeepingWhileWatchingForTransfers() {
        let predicate = NSPredicate(format: CloudDiagnostics.progressPredicate)
        func progress(_ job: String, side: String = "fp") -> Bool {
            predicate.evaluate(with: ["process": "fileproviderd",
                "category": "com.apple.CloudDocs.iCloudDriveFileProvider/abc",
                "eventMessage": "trigger: jobCompleted(\(side)(<FP1 ✅  \(job) sched:utility>))"])
        }
        for job in ["fetch-metadata(f1) why:itemChangedInTree", "delete-item(f1) why:itemChangedRemotely",
                    "mark-parent-deleted(f1)", "resnapshot-children(f1) why:folderDeletedInTree",
                    "update-item(f1) why:itemChangedRemotely", "fetch-event-stream(.root) why:"] {
            #expect(!progress(job))
        }
        for job in ["fetch-content(f1)", "upload(f1)", "unknown(f1)", "fetch-metadata(f1) why:userRequest",
                    "update-item(f1) why:itemChangedRemotely|contentUpdate", "resnapshot-children(f1) why:other"] {
            #expect(progress(job))
        }
        let read = "fetch-content(docID(22)) why:itemChangedRemotely"
        let handoff = "create-item(propagated:<docID(22)>) why:itemChangedRemotely|contentUpdate"
        #expect(!progress(read, side: "fs"))
        #expect(progress(read, side: "fp"))
        #expect(!progress(handoff, side: "fp"))
        #expect(!progress(handoff.replacingOccurrences(of: "create-item", with: "update-item")))
        #expect(progress(handoff.replacingOccurrences(of: "docID", with: "fileID")))
        #expect(progress(handoff, side: "fs"))
        for message in ["record was deleted", "transferred"] {
            #expect(predicate.evaluate(with: ["process": "bird", "eventMessage": message]))
        }
    }

    @Test func signalOnlyVerifiedUnchangedServiceAndReportPermissionFailure() {
        var signals: [Int32] = []
        func send(_ pid: Int32, _ signal: Int32) -> Int32 {
            #expect(signal == SIGTERM)
            signals.append(pid)
            return -1
        }
        for service: CloudDiagnostics.Service? in [nil, .init(pid: 426, age: 50000), .init(pid: 425, age: 43199)] {
            #expect(!CloudDiagnostics.signalService(425, current: service, send: send))
        }
        for invalid: Int32 in [-1, 0, 1] {
            let result = CloudDiagnostics.signalService(invalid, current: .init(pid: invalid, age: 50000), send: send)
            #expect(result == false)
        }
        #expect(signals.isEmpty)
        #expect(!CloudDiagnostics.signalService(425, current: bird, send: send))
        #expect(signals == [425])
        #expect(CloudDiagnostics.signalService(425, current: bird, send: { _, _ in 0 }))
    }

    @Test func uploadNeedsFinishedRejectedWriteAndLocalDemand() throws {
        let stall = try #require(CloudStall.parse(upload))
        #expect(stall.upload == true)
        for (before, after) in [("sync-up running", "sync-down running"), ("suspended", "idle"),
                                ("finished", "executing"), ("ABC last-error", "DEF last-error"),
                                ("Domain:15", "Domain:2"), ("sync-up/", "sync-down/")] {
            #expect(CloudStall.parse(upload.replacingOccurrences(of: before, with: after)) == nil)
        }
        #expect(CloudStall.parse(upload + "\n download/com.apple.CloudDocs executing duration:2s") == nil)
        #expect(CloudStall.parse(upload + "\n Retry after 10000 seconds") == nil)
        var ledger = observations(stall)
        let now = start.addingTimeInterval(7200)
        let ready = ledger.eligible(stall, service: bird, demand: pending, now: now, uptime: 7200)
        #expect(ready)
        let peerOnly = RecoveryDemand(fingerprint: pending.fingerprint, paths: [], peer: start)
        let missing = ledger.eligible(stall, service: bird, demand: peerOnly, now: now, uptime: 7200)
        #expect(!missing)
        #expect(ledger.observation == nil)
    }

    @Test func simultaneousDocumentRejectionHonoursBothDelays() throws {
        let document = """
        com.apple.CloudDocs: 0xabc (12FF) upload/com.apple.CloudDocs records-left:1 progress:0.0% size:1 KB executing duration:1h last-error:<CKError 0xabc: "Partial Failure" (2/1011); uuid = 42B500EC-1F53-4941-9CEC-17E6734F8C2D; partial errors: {
          documentContent/example = <CKError 0xabc: "Server Rejected Request" (15/2039); op = DEF; uuid = 42B500EC-1F53-4941-9CEC-17E6734F8C2D; Retry after 8000.0 seconds>
        }> sub {
          <CKModifyRecordsOperation: 0xabc DEF last-error: CKErrorDomain:2 finished>,
        }
        """
        let dump = document + "\n" + upload.replacingOccurrences(of: "[sync-up running]", with: "[sync-up running] [sync-down waiting to be scheduled]")
        let stall = try #require(CloudStall.parse(dump))
        #expect(stall.retry == 8000)
        for parent in [partialUpload, failed] {
            let combined = try #require(CloudStall.parse(document + "\n" + parent))
            #expect(combined.retry == 8000 && combined.upload == true)
        }
        #expect(CloudStall.parse(dump.replacingOccurrences(of: "8000", with: "3000"))?.retry == 4123)
        for (before, after) in [("0.0%", "2.0%"), ("records-left:1", "records-left:2"),
                                ("Domain:2 finished", "Domain:2 executing"), ("DEF last-error", "ABC last-error")] {
            #expect(CloudStall.parse(dump.replacingOccurrences(of: before, with: after)) == nil)
        }
        var ledger = observations(stall)
        let tooEarly = ledger.eligible(stall, service: bird, demand: pending, now: start.addingTimeInterval(7200), uptime: 7200)
        #expect(!tooEarly)
        for (before, after) in [("42B500EC", "43B500EC"), ("4123", "4500")] {
            var copy = ledger
            let changed = try #require(CloudStall.parse(dump.replacingOccurrences(of: before, with: after)))
            let later = start.addingTimeInterval(7500)
            let reset = copy.eligible(changed, service: bird, demand: pending, now: later, uptime: 7500)
            #expect(!reset)
            #expect(copy.observation?.start == later)
        }
    }

    private func observations(_ stall: CloudStall) -> RecoveryLedger {
        var ledger = RecoveryLedger()
        for t in stride(from: 0.0, to: 7200, by: 300) {
            let eligible = ledger.eligible(stall, service: bird, demand: pending,
                                           now: start.addingTimeInterval(t), uptime: t)
            #expect(!eligible)
        }
        return ledger
    }

    @Test func requiresContinuousAwakeObservationsAndHonoursRetryAndRecentRestart() throws {
        let stall = try #require(CloudStall.parse(failed))
        let base = observations(stall)
        func eligible(_ source: RecoveryLedger, _ failure: CloudStall, age: Double = 50000,
                      elapsed: Double = 7200, awake: Double = 7200, pid: Int32 = 425) -> Bool {
            var copy = source
            return copy.eligible(failure, service: .init(pid: pid, age: age), demand: pending,
                                 now: start.addingTimeInterval(elapsed), uptime: awake)
        }
        #expect(eligible(base, stall))
        #expect(!eligible(base, stall, age: 43199))
        #expect(!eligible(base, stall, awake: 6910))
        #expect(!eligible(base, stall, elapsed: 8000, awake: 8000))
        #expect(!eligible(base, stall, pid: 500))
        #expect(!eligible(base, .init(operation: stall.operation, checkpoint: "advanced", retry: 4123)))
        #expect(!eligible(base, .init(operation: "retried", checkpoint: stall.checkpoint, retry: 4123)))
        let delayed = CloudStall(operation: stall.operation, checkpoint: stall.checkpoint, retry: 7500)
        var waiting = observations(delayed)
        let premature = waiting.eligible(delayed, service: bird, demand: pending, now: start.addingTimeInterval(7200), uptime: 7200)
        #expect(!premature)
        #expect(eligible(waiting, delayed, elapsed: 7500, awake: 7500))
    }

    @Test func reserveBeforeSignalAndCheckActualRecovery() throws {
        let stall = try #require(CloudStall.parse(failed))
        var ledger = observations(stall)
        let date = start.addingTimeInterval(7200)
        var saved = Data()
        var signals = [Int32]()
        try ledger.perform(now: date, service: bird, demand: pending, save: { saved = try JSONEncoder().encode($0) }) { pid in
            #expect(!saved.isEmpty)
            signals.append(pid)
            return true
        }
        #expect(signals == [425])
        var restored = try JSONDecoder().decode(RecoveryLedger.self, from: saved)
        #expect(restored.observation == nil)
        restored.followUp(now: date.addingTimeInterval(300), pid: 425, confirmed: true, peer: nil)
        #expect(restored.attempt?.returned == false)
        restored.followUp(now: date.addingTimeInterval(600), pid: 426, confirmed: false, peer: nil)
        #expect(restored.attempt?.returned == true && restored.attempt?.resolved == false)
        restored.followUp(now: date.addingTimeInterval(1800), pid: 426, confirmed: false, peer: nil)
        #expect(restored.attempt?.result.contains("unconfirmed") == true)
        restored.followUp(now: date.addingTimeInterval(2100), pid: 426, confirmed: true, peer: nil)
        #expect(restored.attempt?.resolved == true)
        for t in stride(from: 300.0, through: 43200, by: 300) {
            let ok = restored.eligible(stall, service: bird, demand: pending,
                                       now: date.addingTimeInterval(t), uptime: 7200 + t)
            #expect(ok == (t == 43200))
        }
    }

    @Test func failureToRecordPreventsRestartAndSignalFailureIsNotSuccess() throws {
        var ledger = RecoveryLedger()
        var signals = 0
        do {
            try ledger.perform(now: start, service: bird, demand: pending,
                               save: { _ in throw CocoaError(.fileWriteUnknown) }, restart: { _ in signals += 1; return true })
            Issue.record("Expected write failure")
        } catch { #expect(signals == 0) }
        try ledger.perform(now: start, service: bird, demand: pending, save: { _ in }, restart: { _ in false })
        #expect(ledger.attempt?.result.contains("failed") == true)
        #expect(ledger.attempt?.returned == false)
    }

    @Test func prunedFilesDoNotCountAsUploadConfirmation() {
        let machine = URL(fileURLWithPath: "/tmp/example")
        let paths = ["Exchange/CheckIn.json", "Archives/Core/2026-12-24.zip"]
        let missing = UploadProbe(read: { .init(state: $0.pathExtension == "zip" ? .unknown : .confirmed) })
        let uploaded = UploadProbe(read: { _ in .init(state: .confirmed) })
        #expect(!CloudRecovery.confirmed(paths, machine: machine, probe: missing))
        #expect(CloudRecovery.confirmed(paths, machine: machine, probe: uploaded))
    }

    @Test func missedPeerNeedsNewerCheckInAndStableLocalDemand() throws {
        let machine = URL(fileURLWithPath: "/tmp/example")
        let probe = UploadProbe(read: { _ in .init(state: .confirmed) })
        let old = start.addingTimeInterval(-2000)
        #expect(CloudRecovery.demand(machine: machine, files: [], peer: start, now: start, probe: probe) == nil)
        let missed = try #require(CloudRecovery.demand(machine: machine, files: [], peer: old, now: start, probe: probe))
        var ledger = RecoveryLedger()
        try ledger.perform(now: start, service: bird, demand: missed, save: { _ in }, restart: { _ in true })
        ledger.followUp(now: start, pid: 500, confirmed: true, peer: old)
        #expect(ledger.attempt?.resolved == false)
        ledger.followUp(now: start, pid: 500, confirmed: true, peer: start)
        #expect(ledger.attempt?.resolved == true)
        let check = OutstandingUpload(id: "Exchange/CheckIn.json", description: "", needsAttention: true,
                                      canRetry: false, version: "1")
        let paused = UploadProbe(read: { _ in .init(state: .paused, version: "1") })
        #expect(CloudRecovery.demand(machine: machine, files: [check], peer: old, now: start, probe: paused) == nil)
        let rejected = UploadProbe(read: { _ in .init(state: .error(4355), version: "1", canRecoverService: true) })
        #expect(CloudRecovery.demand(machine: machine, files: [check], peer: nil, now: start, probe: rejected) != nil)
    }
}
