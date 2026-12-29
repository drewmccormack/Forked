#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
import Forked
@testable import ForkedCloudKit

/// A fetch can take minutes. A save can start and arrive meanwhile. Then the fetch ends with the record from before that save.
@Suite struct OlderRecords {
    /// Starts with a record of another device. Then a fetch starts, and a change is saved before that fetch ends.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    private func savedDuringFetch(from old: Set<String> = ["a", "b", "c"], to new: Set<String> = ["a", "c"]) async throws -> (Bench<RealModel>, CKRecord) {
        let record = try Bench<RealModel>.record(old)
        let bench = try Bench<RealModel>(answer: .success(try Bench<RealModel>.record(old))) // Not the same object: an upload changes it
        try await waitUntil("the record is read") { try bench.main == old }
        bench.exchange.fetchWillStart()
        try bench.edit(new)
        try await waitUntil("the save is confirmed") {
            try bench.cloud.uploads.last?.items == new && bench.resource.resource(of: .uploadingToCloudKit) == nil
        }
        return (bench, record)
    }
    
    @Test(arguments: [["a", "c"], ["a", "b", "c", "new"], ["a", "b", "changed"]] as [Set<String>])
    func recordFromBeforeOurSaveDoesNotUndoIt(change: Set<String>) async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, old) = try await savedDuringFetch(to: change)
        bench.cloud.answer = .success(try bench.ownRecord(change)) // What iCloud has now
        bench.exchange.handleFetchedRecord(old)
        #expect(try bench.main == change)
        try await waitUntil("the check is done") { bench.exchange.maySendNow }
        #expect(try bench.main == change)
        #expect(bench.cloud.fetches == 2)
    }
    
    /// The check must never drop what is really newer.
    @Test func newerRecordInALateFetchIsMerged() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, _) = try await savedDuringFetch()
        let newer = try Bench<RealModel>.record(["a", "c", "of another device"])
        bench.cloud.answer = .success(newer)
        bench.exchange.handleFetchedRecord(newer)
        try await waitUntil("the newer record is merged") { try bench.main == ["a", "c", "of another device"] }
    }
    
    /// Our save is a change since the deletion. So the content stays also when the record is really gone, as after an ordinary
    /// fetch. Then it must be sent as a new record.
    @Test(arguments: [true, false]) func deletionInALateFetch(isStillDeleted: Bool) async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, _) = try await savedDuringFetch()
        let own = try bench.ownRecord(["a", "c"])
        bench.cloud.answer = isStillDeleted ? .failure(CKError(.unknownItem)) : .success(own)
        let uploads = bench.cloud.uploads.count
        bench.exchange.handleFetchedDeletion(of: Bench<RealModel>.recordID)
        try await waitUntil("the check is done") { bench.cloud.fetches == 2 && bench.exchange.maySendNow }
        #expect(try bench.main == ["a", "c"])
        if isStillDeleted {
            try await waitUntil("it is sent again") { bench.cloud.uploads.count == uploads + 1 }
        } else {
            #expect(bench.exchange.recordFetchStatus == .fetched(own))
        }
    }
    
    @Test func recordAfterOurDeletionDoesNotUndoIt() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let old = try Bench<RealModel>.record(["a"])
        let bench = try Bench<RealModel>(answer: .success(try Bench<RealModel>.record(["a"])))
        try await waitUntil("the record is read") { try bench.main == ["a"] }
        bench.exchange.fetchWillStart()
        try bench.resource.removeContent(from: .main)
        try await waitUntil("the deletion is confirmed") { bench.cloud.deletes == 1 }
        bench.cloud.answer = .failure(CKError(.unknownItem))
        bench.exchange.handleFetchedRecord(old)
        try await waitUntil("the check is done") { bench.cloud.fetches == 2 && bench.exchange.maySendNow }
        #expect(try bench.main == [])
    }
    
    /// A fetch that starts after our save is used as it is. Also the second part of one fetch.
    @Test func ordinaryFetchesNeedNoExtraRead() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, _) = try await savedDuringFetch()
        bench.exchange.fetchDidEnd()
        for number in 0..<20 { bench.deliver(try Bench<RealModel>.record(["a", "\(number)"])) }
        bench.exchange.fetchWillStart()
        bench.exchange.handleFetchedRecord(try Bench<RealModel>.record(["a", "part 1"]))
        bench.exchange.handleFetchedRecord(try Bench<RealModel>.record(["a", "part 2"]))
        #expect(try bench.main == ["a", "part 2"])
        #expect(bench.cloud.fetches == 1)
    }
    
    /// Without a network the check waits. The old record is not used, and local changes stay and go later.
    @Test func checkWaitsForTheNetwork() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, old) = try await savedDuringFetch()
        bench.cloud.answer = .failure(CKError(.networkUnavailable))
        bench.exchange.handleFetchedRecord(old)
        try bench.edit(["a", "c", "offline"])
        try await bench.letTimePass(until: "four reads failed") { bench.cloud.fetches >= 5 }
        #expect(bench.cloud.uploads.last?.items == ["a", "c"])
        #expect(Array(bench.cloud.retryWaits.prefix(3)) == [.seconds(2), .seconds(4), .seconds(8)])
        bench.cloud.answer = .success(try Bench<RealModel>.record(["a", "c", "of another device"]))
        try await bench.letTimePass(until: "both are sent") { bench.cloud.uploads.last?.items == ["a", "c", "offline", "of another device"] }
    }
    
    /// Each delivery makes the answer old again. The reads must not follow each other without a wait.
    @Test func manyLateDeliveriesDoNotMakeALoop() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, old) = try await savedDuringFetch()
        bench.cloud.answer = nil
        for round in 1...4 {
            for _ in 0..<20 { bench.exchange.handleFetchedRecord(old) }
            try await bench.letTimePass(until: "a read waits") { bench.cloud.waitingFetchCount == 1 && bench.cloud.fetches == round + 1 }
            bench.exchange.handleFetchedRecord(old) // The answer can be from before this one
            bench.cloud.answerNextFetchesSeparately()
            bench.cloud.answerHeldBack(with: .success(old))
        }
        #expect(try bench.main == ["a", "c"])
        bench.cloud.answer = .success(try bench.ownRecord(["a", "c"]))
        try await bench.letTimePass(until: "the check is done") { bench.exchange.maySendNow }
        #expect(Array(bench.cloud.retryWaits.prefix(3)) == [.seconds(2), .seconds(4), .seconds(8)])
        #expect(try bench.main == ["a", "c"])
    }
    
    /// A fetch that starts during the check is at least as new, so the check ends without its answer.
    @Test func laterFetchEndsTheCheck() async throws {
        guard #available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *) else { return }
        let (bench, old) = try await savedDuringFetch()
        bench.cloud.answer = nil
        bench.exchange.handleFetchedRecord(old)
        bench.exchange.fetchDidEnd()
        try await waitUntil("the check reads") { bench.cloud.waitingFetchCount == 1 }
        bench.deliver(try Bench<RealModel>.record(["a", "c", "newest"]))
        #expect(try bench.main == ["a", "c", "newest"])
        bench.cloud.answer = .success(old)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try bench.main == ["a", "c", "newest"])
        try bench.edit(["a", "newest"])
        try await waitUntil("changes are sent again") { bench.cloud.uploads.last?.items == ["a", "newest"] }
    }
    
}

/// What can happen while the exchange reads the record again.
@Suite struct DuringACheck {
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    private typealias B = Bench<RealModel>
    
    /// A check whose read waits for its answer.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    private func checking() async throws -> (B, CKRecord) {
        let old = try B.record(["a", "b"])
        let b = try B(answer: .success(try B.record(["a", "b"]))) // Not the same object: an upload changes it
        try await waitUntil("read") { try b.main == ["a", "b"] }
        b.exchange.fetchWillStart()
        try b.edit(["a"])
        try await waitUntil("saved") { try b.cloud.uploads.last?.items == ["a"] && b.resource.resource(of: .uploadingToCloudKit) == nil }
        b.cloud.answer = nil
        b.exchange.handleFetchedRecord(old)
        try await waitUntil("check reads") { b.cloud.waitingFetchCount == 1 }
        #expect(!b.exchange.maySendNow)
        return (b, old)
    }
    
    /// After an account change the answer can be from another account.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test(arguments: [true, false]) func accountChangeEndsTheCheck(isSignOut: Bool) async throws {
        let (b, _) = try await checking()
        let (first, other) = (CKRecord.ID(recordName: "user A"), CKRecord.ID(recordName: "user B"))
        b.change(isSignOut ? .signOut(previousUser: first) : .switchAccounts(previousUser: first, currentUser: other))
        #expect(!b.exchange.isCheckingDelivery)
        b.cloud.answer = .success(try B.record(["of another account"]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try b.main == ["a"])
        #expect(b.cloud.callsFromCallback == 0)
    }
    
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func zoneDeleted() async throws {
        let (b, old) = try await checking()
        b.exchange.handleDeletedZone()
        #expect(!b.exchange.isCheckingDelivery)
        b.cloud.answer = .success(old)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try b.main == ["a"])
    }
    
    /// A deletion that waits to be sent must wait for the check too.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func deletionDuringCheckWaits() async throws {
        let (b, _) = try await checking()
        try b.resource.removeContent(from: .main)
        b.cloud.calls.addRecordChanges([.deleteRecord(B.recordID)]) // As if it was there before the check
        try await b.cloud.calls.sendChanges()
        #expect(b.cloud.deletes == 0)
        b.cloud.answer = .success(try b.ownRecord(["a"]))
        try await waitUntil("deleted") { b.cloud.deletes == 1 }
    }
    
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func conflictDuringCheck() async throws {
        let (b, old) = try await checking()
        let newer = try B.record(["a", "theirs"])
        b.cloud.answerNextFetchesSeparately()
        b.exchange.handleFailedSave(of: try b.ownRecord(["a"]), error: CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: newer]))
        #expect(try b.main == ["a", "theirs"])
        b.cloud.answerHeldBack(with: .success(old))
        b.cloud.answer = .success(newer)
        try await b.letTimePass(until: "may send") { b.exchange.maySendNow }
        #expect(try b.main == ["a", "theirs"])
    }
    
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func saveConfirmedDuringCheck() async throws {
        let (b, old) = try await checking()
        try b.resource.update(.uploadingToCloudKit, with: RealModel(["a", "z"]))
        try b.edit(["a", "z"])
        b.cloud.answerNextFetchesSeparately()
        b.exchange.handleSave(of: try b.ownRecord(["a", "z"]))
        b.cloud.answerHeldBack(with: .success(old))
        b.cloud.answer = .success(try b.ownRecord(["a", "z"]))
        try await b.letTimePass(until: "may send") { b.exchange.maySendNow }
        #expect(try b.main == ["a", "z"])
    }
    
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func relaunchDuringCheck() async throws {
        let (b, _) = try await checking()
        try b.edit(["a", "mine"]); try b.save()
        let r = try B(folder: b.folder, answer: .success(try B.record(["a", "theirs"])))
        try await r.letTimePass(until: "both") { r.cloud.uploads.last?.items == ["a", "mine", "theirs"] }
    }
    
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func unreadableAnswerEndsTheCheck() async throws {
        let (b, _) = try await checking()
        b.cloud.answer = .success(try B.recordWithoutItsFile())
        try await b.letTimePass(until: "may send") { b.exchange.maySendNow }
        #expect(try b.main == ["a"])
    }
    
    /// A later fetch ends the check. What was edited meanwhile must not wait for the poll.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func editDuringCheckIsSentAfterLaterFetch() async throws {
        let (b, _) = try await checking()
        try b.edit(["a", "mine"])
        try await Task.sleep(for: .milliseconds(1500)) // The exchange saw the edit, and could not send it
        b.exchange.fetchDidEnd()
        b.deliver(try b.ownRecord(["a"]))
        #expect(b.exchange.maySendNow)
        try await waitUntil("sent") { b.cloud.uploads.last?.items == ["a", "mine"] }
    }
    
    /// The state of the engine says that the delivery arrived. When the app stops before it was used, the engine must bring it
    /// again, so that state is not saved before the check ends.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test(arguments: [true, false]) func stateIsSavedAfterTheCheck(endsWithLaterFetch: Bool) async throws {
        let (b, _) = try await checking()
        let isSaved = { FileManager.default.fileExists(atPath: b.stateURL.path) }
        try b.save()
        #expect(!isSaved())
        if endsWithLaterFetch {
            b.exchange.fetchDidEnd()
            b.deliver(try b.ownRecord(["a"]))
        } else {
            b.cloud.answer = .success(try b.ownRecord(["a"]))
            try await waitUntil("the state is saved") { isSaved() }
        }
        #expect(isSaved())
    }
    
    /// The app stops during the check of a deletion. The engine brings the deletion again, and the content is sent again.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func relaunchDuringCheckOfADeletion() async throws {
        let (b, _) = try await checking()
        b.exchange.handleFetchedDeletion(of: B.recordID)
        try b.save()
        #expect(!FileManager.default.fileExists(atPath: b.stateURL.path)) // So the engine starts from before the deletion
        let relaunched = try B(folder: b.folder, answer: .failure(CKError(.unknownItem)))
        relaunched.exchange.fetchWillStart()
        relaunched.exchange.handleFetchedDeletion(of: B.recordID)
        relaunched.exchange.fetchDidEnd()
        try await relaunched.letTimePass(until: "it is sent again") { relaunched.cloud.uploads.last?.items == ["a"] }
    }
    
    /// The engine stops the app when it is asked to send inside its own callback.
    @available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
    @Test func nothingIsSentInsideACallback() async throws {
        let (b, old) = try await checking()
        b.cloud.answer = .success(try b.ownRecord(["a"]))
        try await waitUntil("the check is done") { !b.exchange.isCheckingDelivery }
        FakeCloud.$isInCallback.withValue(true) { b.exchange.handleFetchedRecord(old) } // Starts a check
        try await b.letTimePass(until: "the check is done") { !b.exchange.isCheckingDelivery }
        b.cloud.answer = nil
        b.exchange.handleFetchedRecord(old)
        b.exchange.fetchDidEnd()
        try await Task.sleep(for: .milliseconds(300)) // What the first check sent is done
        let sends = b.cloud.sends
        try FakeCloud.$isInCallback.withValue(true) { b.deliver(try b.ownRecord(["a"])) } // Ends it
        try await waitUntil("it asked to send") { b.cloud.sends > sends }
        try await Task.sleep(for: .milliseconds(100))
        #expect(b.cloud.callsFromCallback == 0)
    }
}
#endif
