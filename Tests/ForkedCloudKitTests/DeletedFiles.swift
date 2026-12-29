#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
@testable import ForkedCloudKit

/// The person deletes a file. Before iCloud has that delete, the engine can report a change of the same file.
extension FailedDownloads {
    /// A test cannot set the change tag of a record.
    private func useTags() {
        assets.changeTag = { $0["testTag"] as? String }
        assets.didChangePendingSave = { [self] in pendingSaves.append($1) }
    }
    
    private func record(_ text: String, tag: String) throws -> CKRecord {
        let record = try record(Data(text.utf8))
        record["testTag"] = tag
        return record
    }
    
    private var recordID: CKRecord.ID { CKRecord.ID(recordName: name) }
    
    private func isDeleteSent(over existing: CKRecord) -> Bool {
        assets.recordForUpload(recordID, existing: .success(existing))?["deleted"] as? Bool == true
    }
    
    /// Has the file as version 1, and deletes it.
    private func deleteVersion1() async throws {
        useTags()
        await receive { _ in try self.record("one", tag: "1") }
        #expect(content == Data("one".utf8))
        try assets.deleteAsset(named: name)
    }
    
    @Test(arguments: [false, true]) func eventForTheDeletedFileDoesNotBringItBack(afterLaunch: Bool) async throws {
        try await deleteVersion1()
        if afterLaunch { try relaunch(); useTags() }
        await receive { _ in try self.record("one", tag: "1") }
        #expect(content == nil)
        #expect(pendingSaves.last == true) // The engine can have dropped the delete
        #expect(isDeleteSent(over: try record("one", tag: "1")))
    }
    
    /// Another device imported the file again, maybe with the same content. The event comes before our delete is sent.
    @Test(arguments: ["one", "two"]) func newerFileStaysWhenTheEventComesFirst(text: String) async throws {
        try await deleteVersion1()
        await receive { _ in try self.record(text, tag: "2") }
        #expect(content == Data(text.utf8))
        #expect(!isDeleteSent(over: try record(text, tag: "2")))
    }
    
    /// Our delete is sent before the event comes. It must not go over the newer file, and the file must arrive.
    @Test(arguments: ["one", "two"], [false, true]) func newerFileStaysWhenTheDeleteIsSentFirst(text: String, afterLaunch: Bool) async throws {
        try await deleteVersion1()
        if afterLaunch { try relaunch(); useTags() }
        // The engine can ask again: before the download is done, and after a launch, when it did not save that it needs not
        for _ in 0..<2 {
            #expect(assets.recordForUpload(recordID, existing: .success(try record(text, tag: "2"))) == nil)
            #expect(pendingSaves.last == false)
            if afterLaunch { try relaunch(); useTags() }
        }
        await retry { _ in try self.record(text, tag: "2") }
        #expect(content == Data(text.utf8))
    }
    
    /// The file was removed before its download was done. The event told which version it was.
    @Test func fileThatNeverArrivedStaysDeleted() async throws {
        useTags()
        assets.noteEvent(of: [try record("one", tag: "1")])
        await receive { _ in throw CKError(.networkFailure) }
        try assets.deleteAsset(named: name)
        await receive { _ in try self.record("one", tag: "1") }
        #expect(content == nil)
        #expect(isDeleteSent(over: try record("one", tag: "1")))
    }
    
    /// The person deletes a file while its first upload is on its way. That upload is not a newer file.
    @Test func deleteDuringOurUpload() async throws {
        useTags()
        try assets.addAsset(data: audio, named: name)
        let sent = try record("audio", tag: "1")
        try assets.deleteAsset(named: name)
        pendingSaves = []
        assets.noteSaves(of: [sent])
        #expect(pendingSaves == [true])
        await receive { _ in sent }
        #expect(content == nil)
        #expect(isDeleteSent(over: sent))
    }
    
    /// Also when a late event reports the deleted version.
    @Test func fileAddedAgainHereIsSentAndStays() async throws {
        try await deleteVersion1()
        try assets.addAsset(data: Data("again".utf8), named: name)
        await receive { _ in try self.record("one", tag: "1") }
        #expect(!isDeleteSent(over: try record("one", tag: "1")))
        #expect(content == Data("again".utf8))
        assets.noteSaves(of: [try record("again", tag: "2")])
        await receive { _ in try self.record("three", tag: "3") }
        #expect(content == Data("three".utf8))
    }
    
    /// The engine can ask for the record as soon as the delete is pending, so the file must be gone then.
    @Test func deleteIsOneStep() async throws {
        useTags()
        await receive { _ in try self.record("one", tag: "1") }
        var sent: [Bool] = []
        assets.didChangePendingSave = { [self] _, _ in sent.append((try? isDeleteSent(over: record("one", tag: "1"))) ?? false) }
        try assets.deleteAsset(named: name)
        #expect(sent == [true])
    }
    
    /// The record cannot be fetched before the next try. The conflict told what iCloud has, so this ends.
    @Test(arguments: ["1", "2"]) func deleteIsTriedAgainAfterAConflict(tag: String) async throws {
        try await deleteVersion1()
        let offline = CKError(.networkFailure)
        #expect(assets.recordForUpload(recordID, existing: .failure(offline)) != nil)
        pendingSaves = []
        let inCloud = try record("one", tag: tag)
        assets.handleFailedSave(of: recordID, error: CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: inCloud]))
        #expect(pendingSaves == [true])
        let next = assets.recordForUpload(recordID, existing: .failure(offline))
        #expect(next?["testTag"] == (tag == "1" ? "1" : nil))
        #expect((next?["deleted"] as? Bool) == (tag == "1" ? true : nil))
        #expect(pendingSaves.last == (tag == "1"))
    }
    
    @Test func conflictWithoutTheRecordIsNotRepeated() async throws {
        try await deleteVersion1()
        pendingSaves = []
        assets.handleFailedSave(of: recordID, error: CKError(.serverRecordChanged))
        #expect(pendingSaves == [])
    }
    
    /// An empty record brings no file, so the new file must still be sent.
    @Test func emptyRecordDoesNotStopTheUploadOfANewFile() async throws {
        try await deleteVersion1()
        try assets.addAsset(data: Data("again".utf8), named: name)
        pendingSaves = []
        await receive { _ in try self.record("", tag: "2") }
        #expect(content == Data("again".utf8))
        #expect(!pendingSaves.contains(false))
    }
    
    /// Version 2 is on its way when the person deletes version 1.
    @Test func deleteOfTheEarlierVersionKeepsTheNewerOne() async throws {
        useTags()
        await receive { _ in try self.record("one", tag: "1") }
        assets.noteEvent(of: [try record("two", tag: "2")])
        await receive { _ in throw CKError(.networkFailure) }
        #expect(content == Data("one".utf8))
        try assets.deleteAsset(named: name)
        #expect(assets.recordForUpload(recordID, existing: .success(try record("two", tag: "2"))) == nil)
        await retry { _ in try self.record("two", tag: "2") }
        #expect(content == Data("two".utf8))
    }
    
    @Test func openDeleteIsPendingAgainAfterALaunch() async throws {
        try await deleteVersion1()
        try relaunch()
        useTags()
        pendingSaves = []
        assets.addOpenDeletes(in: CKRecordZone.ID(zoneName: "Assets"))
        #expect(pendingSaves == [true])
        try assets.addAsset(data: Data("again".utf8), named: name)
        pendingSaves = []
        assets.addOpenDeletes(in: CKRecordZone.ID(zoneName: "Assets"))
        #expect(pendingSaves == [])
    }
    
    /// After our delete arrived, a later import with this name is an ordinary new file.
    @Test func newFileAfterTheDeleteArrived() async throws {
        try await deleteVersion1()
        let deleted = try record(nil, isDeleted: true)
        deleted["testTag"] = "2"
        assets.noteSaves(of: [deleted])
        await receive { _ in try self.record("three", tag: "3") }
        #expect(content == Data("three".utf8))
    }
    
    /// Files from before this version have no known tag. A delete of those goes to iCloud as before.
    @Test func deleteOfAFileWithoutAKnownTagIsSent() async throws {
        useTags()
        await receive { _ in try self.record(self.audio) }
        try assets.deleteAsset(named: name)
        #expect(isDeleteSent(over: try record("audio", tag: "1")))
    }
    
    /// Another device can have added the file again meanwhile, and nothing would show that.
    @Test func openDeleteOfAnUnknownVersionIsNotRepeatedAfterALaunch() async throws {
        useTags()
        await receive { _ in try self.record(self.audio) }
        try assets.deleteAsset(named: name)
        try relaunch()
        useTags()
        pendingSaves = []
        assets.addOpenDeletes(in: CKRecordZone.ID(zoneName: "Assets"))
        #expect(pendingSaves == [])
    }
    
    @Test func conflictOfAnEarlierDeleteIsForgotten() async throws {
        try await deleteVersion1()
        let two = try record("two", tag: "2")
        assets.handleFailedSave(of: recordID, error: CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: two]))
        await receive { _ in try self.record("three", tag: "3") }
        try assets.deleteAsset(named: name)
        let next = assets.recordForUpload(recordID, existing: .failure(CKError(.networkFailure)))
        #expect(next?["testTag"] == nil)
        #expect(next?["deleted"] as? Bool == true)
    }
    
    @Test func signInKeepsAnOpenDelete() async throws {
        try await deleteVersion1()
        assets.handleAccountChange(.signIn(currentUser: Self.user))
        #expect(assets.recordForUpload(recordID, existing: .success(try record("two", tag: "2"))) == nil)
    }
    
    /// Tags of another account say nothing.
    @Test func signOutForgetsTheVersions() async throws {
        try await deleteVersion1()
        assets.handleAccountChange(.signOut(previousUser: Self.user))
        #expect(isDeleteSent(over: try record("two", tag: "2")))
    }
}
#endif
