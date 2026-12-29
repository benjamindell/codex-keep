import Foundation
import Testing
@testable import CodexKeepCore

struct CloudRecoveryTests {
    private let failed = """
    last-sync:2026-12-29 01:42:27.983 nextRank:4728125 minUsedTime:0
        + network: online
        + items: client:1.2 million (1174912), server: 1.2 million (1174769)
        + sync: \u{1b}[32m[sync-up waiting for sync down]\u{1b}[0m [scheduling: <deadline sync: suspended (1)>]
          operation: 0xabc (7424826D) sync-down/com.apple.CloudDocs executing duration:14m last-error:<CKError 0xabc: "Server Rejected Request" (15/2039); op = ABC; uuid = 40B500EC-1F53-4941-9CEC-17E6734F8C2D; Retry after 4123.0 seconds; container ID = "com.apple.clouddocs"> sub {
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
            + "\n <CKModifyRecordsOperation: 0xabc ABC last-error: CKErrorDomain:15 finished>,\n }"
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
