#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
@testable import ForkedCloudKit

/// CKSyncEngine reports a change once. When the download fails, it must be done again.
@Suite final class FailedDownloads {
    let name = "file.m4a"
    let audio = Data("audio".utf8)
    let root = FileManager.default.temporaryDirectory.appending(component: "Assets-\(UUID().uuidString)")
    let staging = FileManager.default.temporaryDirectory.appending(component: "Staging-\(UUID().uuidString)")
    var assets: CloudKitAssets
    var fetched: [String] = []
    var content: Data? { content(of: name) }
    
    init() throws {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        assets = try CloudKitAssets(rootDirectory: root, configuration: .local)
    }
    
    deinit { for folder in [root, staging] { try? FileManager.default.removeItem(at: folder) } }
    
    func content(of name: String) -> Data? { try? Data(contentsOf: root.appending(component: name)) }
    
    func record(_ data: Data?, isDeleted: Bool = false, named other: String? = nil) throws -> CKRecord {
        let record = CKRecord(recordType: "ForkedAsset", recordID: CKRecord.ID(recordName: other ?? name))
        record["deleted"] = isDeleted
        if let data {
            let url = staging.appending(component: UUID().uuidString)
            try data.write(to: url)
            record["asset"] = CKAsset(fileURL: url)
        }
        return record
    }
    
    func record(of name: String) throws -> CKRecord { try record(audio, named: name) }
    
    /// The engine reports changed records.
    func receive(_ names: [String]? = nil, _ fetch: (String) throws -> CKRecord) async {
        await assets.download(names ?? [name]) { self.fetched.append($0); return try fetch($0) }
    }
    
    func retry(_ fetch: (String) throws -> CKRecord) async {
        await CloudKitAssets.retryDownloads(of: { self.assets }) { self.fetched.append($0); return try fetch($0) }
    }
    
    func relaunch() throws { assets = try CloudKitAssets(rootDirectory: root, configuration: .local) }
    
    /// How often the file is fetched in two syncs and after a new launch.
    func fetchCounts(_ fetch: (String) throws -> CKRecord) async throws -> [Int] {
        var counts: [Int] = []
        for isLaunch in [false, false, true] {
            if isLaunch { try relaunch() }
            fetched = []
            await retry(fetch)
            counts.append(fetched.count)
        }
        return counts
    }
    
    @Test(arguments: [false, true]) func failedDownloadIsDoneAgain(afterLaunch: Bool) async throws {
        await receive { _ in throw CKError(.networkFailure) }
        #expect(content == nil)
        if afterLaunch { try relaunch() }
        await retry { _ in try self.record(self.audio) }
        #expect(content == audio)
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 0])
    }
    
    @Test func appThatStopsDuringTheDownloadDoesItAgain() async throws {
        await receive { _ in
            try self.relaunch()
            throw CancellationError()
        }
        await retry { _ in try self.record(self.audio) }
        #expect(content == audio)
    }
    
    @Test func filesAfterAFailedOneArrive() async throws {
        await receive(["a", "b", "c"]) { if $0 == "a" { throw CKError(.networkFailure) }; return try self.record(of: $0) }
        await retry { try self.record(of: $0) }
        #expect(["a", "b", "c"].allSatisfy { content(of: $0) == audio })
    }
    
    /// For example a large file on a weak network.
    @Test(arguments: [CKError(.networkFailure), URLError(.networkConnectionLost)] as [any Swift.Error]) func fileThatAlwaysFailsDoesNotBlockOthers(error: any Swift.Error) async throws {
        let fetch = { (name: String) in
            if name == "a" { throw error }
            return try self.record(of: name)
        }
        await receive(["a", "b"], fetch)
        #expect(content(of: "b") == audio)
        await receive(["c"]) { _ in throw CKError(.networkUnavailable) }
        await retry(fetch)
        #expect(content(of: "c") == audio)
        fetched = []
        await retry(fetch)
        #expect(fetched == ["a"])
    }
    
    @Test func downloadThatIsDoneIsNotDoneAgain() async throws {
        await receive { _ in try self.record(self.audio) }
        #expect(content == audio)
        #expect(try await fetchCounts { _ in try self.record(Data()) } == [0, 0, 0])
    }
    
    // MARK: Deletions
    
    @Test func fileThatIsDeletedElsewhereStaysAway() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        await retry { _ in try self.record(nil, isDeleted: true) }
        #expect(content == nil)
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 0])
        #expect(content == nil)
    }
    
    @Test func failedDownloadOfADeletionDeletesTheFileLater() async throws {
        try audio.write(to: root.appending(component: name))
        await receive { _ in throw CKError(.networkFailure) }
        #expect(content == audio)
        await retry { _ in try self.record(nil, isDeleted: true) }
        #expect(content == nil)
    }
    
    @Test func deletionHereEndsTheDownload() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        try assets.deleteAsset(named: name)
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 0])
        #expect(content == nil)
    }
    
    /// Also when an old download was already busy.
    @Test(arguments: [nil, Data("new".utf8)], [false, true]) func changeHereDuringTheDownloadStays(change: Data?, isRetry: Bool) async throws {
        let fetch = { (_: String) in
            try self.assets.deleteAsset(named: self.name)
            if let change { try self.assets.addAsset(data: change, named: self.name) }
            return try self.record(self.audio)
        }
        if isRetry {
            await receive { _ in throw CKError(.networkFailure) }
            await retry(fetch)
        } else {
            await receive([name], fetch)
        }
        #expect(content == change)
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 0])
    }
    
    /// A change at the last moment waits until the download is stored.
    @Test(arguments: ["delete", "add data", "add file"], [false, true]) func changeDoesNotComeBetweenTheCheckAndTheNewFile(change: String, isDeletedElsewhere: Bool) throws {
        let source = staging.appending(component: "new")
        try Data("new".utf8).write(to: source)
        if change == "delete" || isDeletedElsewhere { try Data("old".utf8).write(to: root.appending(component: name)) }
        let isDone = DispatchSemaphore(value: 0)
        assets.use(try record(isDeletedElsewhere ? nil : audio, isDeleted: isDeletedElsewhere)) {
            Thread.detachNewThread { [assets, name] in
                switch change {
                case "delete": try? assets.deleteAsset(named: name)
                case "add data": try? assets.addAsset(data: Data("new".utf8), named: name)
                default: try? assets.addAsset(at: source, named: name)
                }
                isDone.signal()
            }
            #expect(isDone.wait(timeout: .now() + 0.2) == .timedOut)
            return true
        }
        #expect(isDone.wait(timeout: .now() + 5) == .success)
        // An add fails when the file is there
        #expect(content == (change == "delete" ? nil : isDeletedElsewhere ? Data("new".utf8) : audio))
    }
    
    @Test func addedFileIsNotReplacedByTheOldDownload() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        try assets.addAsset(data: Data("new".utf8), named: name)
        await retry { _ in try self.record(self.audio) }
        #expect(content == Data("new".utf8))
    }
    
    /// A change that arrives during the retry is newer than the record that the retry gets.
    @Test func newerChangeWinsFromTheRetry() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        let old = try record(Data("old".utf8))
        await CloudKitAssets.retryDownloads(of: { self.assets }) { _ in
            await self.receive { _ in try self.record(self.audio) }
            return old
        }
        #expect(content == audio)
    }
    
    @Test(arguments: [CKError.Code.networkFailure, .internalError]) func failedNewerChangeIsNotForgottenByTheRetry(oldError: CKError.Code) async throws {
        await receive { _ in throw CKError(.networkFailure) }
        await CloudKitAssets.retryDownloads(of: { self.assets }) { _ in
            await self.receive { _ in throw CKError(.networkFailure) }
            if oldError == .internalError { throw CKError(oldError) }
            return try self.record(Data("old".utf8))
        }
        #expect(content == nil)
        await retry { _ in try self.record(self.audio) }
        #expect(content == audio)
    }
    
    // MARK: The end of the retries
    
    @Test(arguments: [CKError.Code.unknownItem, .zoneNotFound, .userDeletedZone]) func recordThatIsGoneIsNotFetchedAgain(code: CKError.Code) async throws {
        await receive { _ in throw CKError(code) }
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 0])
    }
    
    @Test func recordWithoutItsContentIsNotFetchedAgain() async throws {
        await receive { _ in try self.record(nil) }
        #expect(try await fetchCounts { _ in try self.record(nil) } == [0, 0, 0])
    }
    
    @Test func recordWithAMissingPartIsFetchedOnceInEachLaunch() async throws {
        let fetch = { (_: String) in
            let record = try self.record(nil)
            record["numberOfParts"] = 2
            return record
        }
        await receive([name], fetch)
        #expect(try await fetchCounts(fetch) == [0, 0, 1])
        #expect(content == nil)
    }
    
    @Test func withoutANetworkOneFileIsTriedInEachSync() async throws {
        await receive(["a", "b", "c"]) { _ in throw CKError(.networkUnavailable) }
        #expect(fetched == ["a"])
        #expect(try await fetchCounts { _ in throw CKError(.networkUnavailable) } == [1, 1, 1])
    }
    
    /// For example a full disk. It must not download a large file in each sync.
    @Test func otherErrorsAreTriedOnceInEachLaunch() async throws {
        await receive { _ in throw CKError(.internalError) }
        #expect(try await fetchCounts { _ in throw CKError(.internalError) } == [0, 0, 1])
        await retry { _ in throw CKError(.internalError) }
        try relaunch()
        await retry { _ in try self.record(self.audio) }
        #expect(content == audio)
    }
    
    @Test func fileThatCannotBeStoredIsTriedAtTheNextLaunch() async throws {
        let source = try record(audio)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: #require((source["asset"] as? CKAsset)?.fileURL).path)
        await receive { _ in source }
        #expect(content == nil)
        #expect(try await fetchCounts { _ in try self.record(self.audio) } == [0, 0, 1])
        #expect(content == audio)
    }
    
    @Test func onlyOneRetryAtATime() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        await CloudKitAssets.retryDownloads(of: { self.assets }) { _ in
            await self.retry { _ in try self.record(self.audio) }
            throw CKError(.networkFailure)
        }
        #expect(content == nil)
        await retry { _ in try self.record(self.audio) }
        #expect(content == audio)
    }
    
    /// Another object can then use the same directory.
    @Test func retryEndsWithTheObject() async throws {
        await receive(["a", "b"]) { _ in throw CKError(.networkUnavailable) }
        var other: CloudKitAssets? = try CloudKitAssets(rootDirectory: root, configuration: .local)
        weak var isAlive = other
        await CloudKitAssets.retryDownloads(of: { [weak other] in other }) {
            self.fetched.append($0)
            other = nil
            #expect(isAlive == nil)
            return try self.record(of: $0)
        }
        #expect(fetched == ["a", "a"])
        #expect(content(of: "a") == nil)
    }
    
    /// Earlier versions list the files in the directory, and send them.
    @Test func listOfDownloadsIsNotAnAsset() async throws {
        await receive { _ in throw CKError(.networkFailure) }
        #expect(try assets.listAssets().isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }
        #expect(names == ["_CloudKitAssets_Temp"])
    }
}
#endif
