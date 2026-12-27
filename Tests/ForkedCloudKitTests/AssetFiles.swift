#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
@testable import ForkedCloudKit

/// A good file must never become empty, here or in iCloud.
@Suite final class AssetFiles {
    enum InICloud: CaseIterable { case noAsset, emptyFile, unreadable, deleted }
    
    static let partSize = 50 * 1024 * 1024
    let name = "file.m4a"
    let audio = Data("audio".utf8)
    let root = FileManager.default.temporaryDirectory.appending(component: "Assets-\(UUID().uuidString)")
    let staging = FileManager.default.temporaryDirectory.appending(component: "Staging-\(UUID().uuidString)")
    let assets: CloudKitAssets
    var file: URL { root.appending(component: name) }
    var id: CKRecord.ID { CKRecord.ID(recordName: name) }
    var content: Data? { try? Data(contentsOf: file) }
    
    init() throws {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        assets = try CloudKitAssets(rootDirectory: root, configuration: .local)
    }
    
    deinit { for folder in [root, staging] { try? FileManager.default.removeItem(at: folder) } }
    
    func record(_ data: Data?) throws -> CKRecord {
        let record = CKRecord(recordType: "ForkedAsset", recordID: id)
        record["deleted"] = false
        if let data {
            let url = staging.appending(component: UUID().uuidString)
            try data.write(to: url)
            record["asset"] = CKAsset(fileURL: url)
        }
        return record
    }
    
    func record(_ state: InICloud) throws -> CKRecord {
        switch state {
        case .noAsset: return try record(nil)
        case .emptyFile: return try record(Data())
        case .unreadable:
            let record = try record(audio)
            try FileManager.default.removeItem(at: #require((record["asset"] as? CKAsset)?.fileURL))
            return record
        case .deleted:
            let record = try record(nil)
            record["deleted"] = true
            return record
        }
    }
    
    // MARK: Downloads
    
    @Test(arguments: [1, partSize, partSize + 1, 2 * partSize + 1], [nil, Data(), Data("old".utf8)])
    func fileOfAnySizeArrives(size: Int, old: Data?) throws {
        var data = Data()
        while data.count < size { data.append(Data(repeating: UInt8(data.count / Self.partSize + 1), count: min(Self.partSize, size - data.count))) }
        let source = staging.appending(component: "source")
        try data.write(to: source)
        let record = CKRecord(recordType: "ForkedAsset", recordID: id)
        try record.addAsset(source, tempDir: staging)
        try old?.write(to: file)
        assets.use(record)
        let isSame = content == data // Without the bytes in the report
        #expect(isSame)
    }
    
    @Test(arguments: [InICloud.noAsset, .emptyFile, .unreadable]) func recordWithoutContentKeepsAGoodFile(state: InICloud) throws {
        try audio.write(to: file)
        assets.use(try record(state))
        #expect(content == audio)
    }
    
    @Test func downloadWithAMissingPartKeepsTheFile() throws {
        try audio.write(to: file)
        let record = try record(nil)
        record["asset_part1"] = try self.record(Data("part".utf8))["asset"] as? CKAsset
        record["numberOfParts"] = 2
        record["totalSize"] = 8
        assets.use(record)
        #expect(content == audio)
    }
    
    @Test func downloadThatIsCutOffKeepsTheFile() throws {
        try audio.write(to: file)
        let record = try record(nil)
        record["asset_part1"] = try self.record(Data("part".utf8))["asset"] as? CKAsset
        record["numberOfParts"] = 1
        record["totalSize"] = 5
        assets.use(record)
        #expect(content == audio)
    }
    
    @Test func deletionElsewhereDeletesTheFile() throws {
        try audio.write(to: file)
        assets.use(try record(.deleted))
        #expect(content == nil)
    }
    
    // MARK: Uploads
    
    @Test func emptyFileGetsTheContentInICloudAndIsNotSent() throws {
        try Data().write(to: file)
        #expect(assets.recordForUpload(id, existing: .success(try record(audio))) == nil)
        #expect(content == audio)
    }
    
    @Test func emptyFileIsNotSentWhenTheContentInICloudIsUnknown() throws {
        try Data().write(to: file)
        #expect(assets.recordForUpload(id, existing: .success(try record(.unreadable))) == nil)
        #expect(assets.recordForUpload(id, existing: .failure(CKError(.networkUnavailable))) == nil)
    }
    
    /// The engine sees the failed upload, and tries again.
    @Test(arguments: [CKError.Code.networkUnavailable, .unknownItem]) func goodFileIsSentAfterAFailedFetch(code: CKError.Code) throws {
        try audio.write(to: file)
        let record = try #require(assets.recordForUpload(id, existing: .failure(CKError(code))))
        let sent = try #require((record["asset"] as? CKAsset)?.fileURL)
        #expect(try Data(contentsOf: sent) == audio)
    }
    
    @Test(arguments: InICloud.allCases) func goodFileIsSent(state: InICloud) throws {
        try audio.write(to: file)
        let record = try #require(assets.recordForUpload(id, existing: .success(try record(state))))
        let sent = try #require((record["asset"] as? CKAsset)?.fileURL)
        #expect(try Data(contentsOf: sent) == audio)
        #expect(record["deleted"] as? Bool == false)
    }
    
    @Test func newEmptyFileIsSent() throws {
        try Data().write(to: file)
        #expect(assets.recordForUpload(id, existing: .failure(CKError(.unknownItem)))?["asset"] is CKAsset)
    }
    
    @Test func recordIsNotSentWithoutTheContentOfALargeFile() throws {
        try Data(count: Self.partSize + 1).write(to: file)
        try FileManager.default.removeItem(at: root.appending(component: "_CloudKitAssets_Temp"))
        #expect(assets.recordForUpload(id, existing: .success(try record(audio))) == nil)
    }
    
    /// An add with data does not check the size.
    @Test func fileThatIsTooLargeIsNotSentInPart() throws {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(5 * Self.partSize + 1))
        try handle.close()
        #expect(assets.recordForUpload(id, existing: .failure(CKError(.unknownItem))) == nil)
    }
    
    @Test func deletionIsSent() throws {
        #expect(assets.recordForUpload(id, existing: .success(try record(audio)))?["deleted"] as? Bool == true)
        #expect(assets.recordForUpload(id, existing: .failure(CKError(.networkUnavailable)))?["deleted"] as? Bool == true)
    }
    
    // MARK: Empty files at launch
    
    @Test func onlyEmptyFilesAreFetched() async throws {
        try Data().write(to: file)
        try audio.write(to: root.appending(component: "good"))
        var fetched: [String] = []
        await CloudKitAssets.restoreEmptyAssets(of: { self.assets }) { fetched.append($0); return try self.record(Data("in iCloud".utf8)) }
        #expect(fetched == [name])
        #expect(content == Data("in iCloud".utf8))
        #expect(try assets.data(forAssetNamed: "good") == audio)
    }
    
    @Test(arguments: InICloud.allCases) func emptyFileStaysWithoutContentInICloud(state: InICloud) async throws {
        try Data().write(to: file)
        await CloudKitAssets.restoreEmptyAssets(of: { self.assets }) { _ in try self.record(state) }
        #expect(content == Data())
    }
    
    @Test func fetchDoesNotKeepTheObjectAlive() async throws {
        for name in ["a", "b"] { try Data().write(to: root.appending(component: name)) }
        var other: CloudKitAssets? = try CloudKitAssets(rootDirectory: root, configuration: .local)
        weak var isAlive = other
        var count = 0
        await CloudKitAssets.restoreEmptyAssets(of: { [weak other] in other }) { _ in
            count += 1
            other = nil
            #expect(isAlive == nil)
            return try self.record(self.audio)
        }
        #expect(count == 1)
    }
    
    @Test func failedFetchDoesNotStopTheNextFile() async throws {
        for name in ["a", "b"] { try Data().write(to: root.appending(component: name)) }
        var count = 0
        await CloudKitAssets.restoreEmptyAssets(of: { self.assets }) { _ in
            count += 1
            if count == 1 { throw CKError(.networkFailure) }
            return try self.record(self.audio)
        }
        #expect(count == 2)
        #expect(try ["a", "b"].filter { try assets.data(forAssetNamed: $0) == audio }.count == 1)
    }
    
    @Test(arguments: [nil, Data("new".utf8)]) func changeDuringTheFetchStays(change: Data?) async throws {
        try Data().write(to: file)
        await CloudKitAssets.restoreEmptyAssets(of: { self.assets }) { _ in
            try self.assets.deleteAsset(named: self.name)
            if let change { try self.assets.addAsset(data: change, named: self.name) }
            return try self.record(self.audio)
        }
        #expect(content == change)
    }
}
#endif
