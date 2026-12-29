#if canImport(CloudKit)
import CloudKit
import AsyncAlgorithms
import os.log

private enum AssetRecordKey {
    case deleted
    case asset
    case numberOfParts
    case totalSize
    case assetPart(Int)
    
    var string: String {
        switch self {
        case .deleted:
            return "deleted"
        case .asset:
            return "asset"
        case .numberOfParts:
            return "numberOfParts"
        case .totalSize:
            return "totalSize"
        case .assetPart(let partNumber):
            return "asset_part\(partNumber)"
        }
    }
}

public struct AssetChange: Sendable {
    public let fileName: String
    public let initiatedLocally: Bool
}

/// A class that manages file assets with CloudKit synchronization.
///
/// This class handles the storage and synchronization of files using CloudKit. It automatically splits large files
/// into parts for storage, with a maximum total size of 250MB per asset. Files larger than this limit will be rejected.
///
/// The class maintains a local copy of all assets and synchronizes changes with CloudKit, ensuring that all devices
/// have access to the same set of files. It uses soft deletion to track removed assets while maintaining metadata.
///
/// The class can also operate in a local-only mode, which is useful for setting up assets while offline or when
/// CloudKit synchronization is not needed. When switching from local-only mode to CloudKit mode, all local files
/// will be automatically uploaded to CloudKit.
@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
public final class CloudKitAssets: @unchecked Sendable {
    public enum Error: Swift.Error {
        case sourceIsNotAFile
        case assetAlreadyExists
        case assetNotFound
        case syncEngineNotReady
        case assetTooLarge
    }

    public enum Configuration {
        case local
        case cloudKit(container: CKContainer, zoneName: String, syncImmediately: Bool = true)
    }
    
    public let rootDirectory: URL
    public let configuration: Configuration

    private static let stateFileName = "_CloudKitAssets_State.json"
    private static let tempDirName = "_CloudKitAssets_Temp"
    /// Hidden, so that earlier versions do not take it for an asset.
    private static let downloadsFileName = ".CloudKitAssets_Downloads.json"
    private static let versionsFileName = ".CloudKitAssets_Versions.json"
    private static let maxTotalSize: Int64 = 250 * 1024 * 1024 // 250MB in bytes

    public let recordType: CKRecord.RecordType = "ForkedAsset"
    
    private var engine: CKSyncEngine?
    private let stateURL: URL
    private let tempDirURL: URL
    private let lock = NSRecursiveLock()
    
    /// The files to download, each with the number of its last change. The engine reports a change only once, so the
    /// names are also on disk until the download is done.
    private var downloads: [String: Int] = [:]
    private var lastDownloadNumber = 0
    /// How often a download failed since the launch, and when it can be tried again. Without a time, at the next launch.
    private var failures: [String: (count: Int, nextTry: ContinuousClock.Instant?)] = [:]
    /// Each try can download most of a large file again. After these waits, it is tried at the next launch.
    private static let waitsAfterLostConnection: [Duration] = [.seconds(60), .seconds(5 * 60), .seconds(30 * 60)]
    var now: () -> ContinuousClock.Instant = { .now } // Tests change it
    private var isRetryingDownloads = false
    
    private struct Versions: Codable, Equatable {
        /// The change tag in iCloud of each file, as far as this device knows it.
        var tags: [String: String] = [:]
        /// The files that were deleted here, until iCloud has that. Each with the change tag that it had, or an empty string
        /// when that is not known. iCloud can still have this version, or a newer one from another device, which must stay.
        var deletes: [String: String] = [:]
    }
    private var versions = Versions()
    /// What iCloud has, from saves that failed because of that. For when the record cannot be fetched before the next try.
    private var conflicts: [String: CKRecord] = [:]
    var changeTag: (CKRecord) -> String? = { $0.recordChangeTag } // Tests change it
    var didChangePendingSave: ((CKRecord.ID, _ isAdded: Bool) -> Void)? // For tests, which have no engine
    
    private typealias StreamID = UInt64
    private var nextStreamID: StreamID = 0
    private var continuations: [StreamID: AsyncStream<AssetChange>.Continuation] = [:]
    
    /// Initializes a new CloudKitAssets instance with the specified directory and configuration.
    /// If configuration is .local, the instance will operate in local-only mode.
    /// If configuration is .cloudKit, syncImmediately determines whether to start syncing right away.
    public init(rootDirectory: URL, configuration: Configuration) throws {
        self.rootDirectory = rootDirectory
        self.configuration = configuration
        self.stateURL = rootDirectory.appendingPathComponent(Self.stateFileName)
        self.tempDirURL = rootDirectory.appendingPathComponent(Self.tempDirName)
        
        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        
        // Clean temp directory by removing and recreating it
        try? FileManager.default.removeItem(at: tempDirURL)
        try FileManager.default.createDirectory(at: tempDirURL, withIntermediateDirectories: true)
        
        if let data = try? Data(contentsOf: downloadsURL), let names = try? JSONDecoder().decode([String].self, from: data) {
            for name in names { downloads[name] = 0 }
        }
        if let data = try? Data(contentsOf: versionsURL), let saved = try? JSONDecoder().decode(Versions.self, from: data) {
            versions = saved
        }
        
        if case .cloudKit(_, _, let syncImmediately) = configuration, syncImmediately {
            startSyncing()
        }
    }
     
    /// Starts the CloudKit sync engine, loading any existing state and creating the zone if needed.
    /// If this is the first sync (no state file exists), it will automatically add all local files to CloudKit.
    public func startSyncing() {
        guard engine == nil else { return }
        guard case .cloudKit(let container, let zoneName, _) = configuration else { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName)
        
        // Load state serialization
        let stateSerialization: CKSyncEngine.State.Serialization?
        let isFirstSync = !FileManager.default.fileExists(atPath: stateURL.path)
        
        if !isFirstSync,
           let data = try? Data(contentsOf: stateURL),
           let state = try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data) {
            stateSerialization = state
        } else {
            stateSerialization = nil
        }
        
        // Setup engine
        let configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: stateSerialization,
            delegate: self
        )
        engine = CKSyncEngine(configuration)
        
        // Create zone if it doesn't exist
        let zone = CKRecordZone(zoneID: zoneID)
        engine!.state.add(pendingDatabaseChanges: [.saveZone(zone)])
        
        // If this is first sync, add all local files
        if isFirstSync {
            uploadAllLocalFiles()
        }
        addOpenDeletes(in: zoneID)
        
        Task { [weak self] in
            let fetch = { (fileName: String) in
                try await container.privateCloudDatabase.record(for: CKRecord.ID(recordName: fileName, zoneID: zoneID))
            }
            await Self.retryDownloads(of: { self }, fetch: fetch)
            // Earlier versions could make downloaded files empty
            await Self.restoreEmptyAssets(of: { self }, fetch: fetch)
        }
    }
    
    private func uploadAllLocalFiles() {
        guard let engine = engine,
              case .cloudKit(_, let zoneName, _) = configuration else { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName)
        if let files = try? listAssets() {
            let recordIDs = files.map { fileURL in
                let fileName = fileURL.lastPathComponent
                return CKRecord.ID(recordName: fileName, zoneID: zoneID)
            }
            let recordChanges: [CKSyncEngine.PendingRecordZoneChange] = recordIDs.map { .saveRecord($0) }
            engine.state.add(pendingRecordZoneChanges: recordChanges)
        }
    }
    
    private func deleteStateFileIfLocalOnly() {
        if case .local = configuration {
            try? FileManager.default.removeItem(at: stateURL)
        }
    }
    
    /// Adds a file asset from the specified URL, optionally with a custom name.
    /// The file must be under 250MB in size.
    public func addAsset(at fileURL: URL, named fileName: String? = nil) throws {
        if case .cloudKit = configuration {
            guard engine != nil else {
                throw Error.syncEngineNotReady
            }
        }
        
        // Verify the source URL points to a file
        let resourceValues = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
        guard let isDirectory = resourceValues.isDirectory,
              !isDirectory else {
            throw Error.sourceIsNotAFile
        }
        
        // Check file size
        guard let fileSize = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64,
              fileSize <= Self.maxTotalSize else {
            throw Error.assetTooLarge
        }
        
        let sourceFileName = fileURL.lastPathComponent
        let targetFileName = fileName ?? sourceFileName
        let assetURL = rootDirectory.appendingPathComponent(targetFileName)
        
        try serialize {
            // Check if asset already exists
            if FileManager.default.fileExists(atPath: assetURL.path) {
                throw Error.assetAlreadyExists
            }
            
            // Copy file to our directory
            try FileManager.default.copyItem(at: fileURL, to: assetURL)
            endDownload(of: targetFileName)
        }
        
        // Create metadata record
        if case .cloudKit(_, let zoneName, _) = configuration {
            let zoneID = CKRecordZone.ID(zoneName: zoneName)
            let recordID = CKRecord.ID(recordName: targetFileName, zoneID: zoneID)
            
            // Add to sync engine
            engine!.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
        } else {
            deleteStateFileIfLocalOnly()
        }
        
        // Notify of local change
        addToChangeStreams(AssetChange(fileName: targetFileName, initiatedLocally: true))
    }
    
    /// Adds a data asset with the specified name.
    public func addAsset(data: Data, named fileName: String) throws {
        if case .cloudKit = configuration {
            guard engine != nil else {
                throw Error.syncEngineNotReady
            }
        }
        
        let assetURL = rootDirectory.appendingPathComponent(fileName)
        
        try serialize {
            // Check if asset already exists
            if FileManager.default.fileExists(atPath: assetURL.path) {
                throw Error.assetAlreadyExists
            }
            
            // Write data to file
            try data.write(to: assetURL, options: .atomic)
            endDownload(of: fileName)
        }
        
        // Create metadata record
        if case .cloudKit(_, let zoneName, _) = configuration {
            let zoneID = CKRecordZone.ID(zoneName: zoneName)
            let recordID = CKRecord.ID(recordName: fileName, zoneID: zoneID)
            
            // Add to sync engine
            engine!.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
        } else {
            deleteStateFileIfLocalOnly()
        }
        
        // Notify of local change
        addToChangeStreams(AssetChange(fileName: fileName, initiatedLocally: true))
    }
    
    /// Deletes an asset by name, removing it locally and marking it as deleted in CloudKit.
    public func deleteAsset(named fileName: String) throws {
        if case .cloudKit = configuration {
            guard engine != nil else {
                throw Error.syncEngineNotReady
            }
        }
        
        let assetURL = rootDirectory.appendingPathComponent(fileName)
        
        // One step, because the engine can ask for the record, and a download can end, at any time
        serialize {
            if engine != nil || didChangePendingSave != nil, versions.deletes[fileName] == nil {
                changeVersions { $0.deletes[fileName] = $0.tags[fileName] ?? "" }
            }
            conflicts[fileName] = nil // Can be of an earlier version than this delete
            // A download that failed before must not bring it back
            endDownload(of: fileName)
            try? FileManager.default.removeItem(at: assetURL)
            
            if case .cloudKit(_, let zoneName, _) = configuration {
                // The engine asks for the record later, and `recordForUpload` marks it as deleted
                setPendingSave(of: CKRecord.ID(recordName: fileName, zoneID: CKRecordZone.ID(zoneName: zoneName)), true)
            } else {
                deleteStateFileIfLocalOnly()
                setPendingSave(of: CKRecord.ID(recordName: fileName), true)
            }
        }
        
        // Notify of local change
        addToChangeStreams(AssetChange(fileName: fileName, initiatedLocally: true))
    }
    
    /// Lists all assets in the root directory, excluding hidden files and system files.
    public func listAssets() throws -> [URL] {
        let contents = try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.isHiddenKey, .isDirectoryKey])
        return contents.filter { url in
            // Skip our state file and .DS_Store
            let fileName = url.lastPathComponent
            guard fileName != Self.stateFileName,
                  fileName != ".DS_Store" else {
                return false
            }
            
            // Skip hidden files and directories
            guard let resourceValues = try? url.resourceValues(forKeys: [.isHiddenKey, .isDirectoryKey]),
                  let isHidden = resourceValues.isHidden,
                  let isDirectory = resourceValues.isDirectory,
                  !isHidden,
                  !isDirectory else {
                return false
            }
            
            return true
        }
    }
    
    /// Returns the data for an asset with the specified name.
    public func data(forAssetNamed fileName: String) throws -> Data {
        let assetURL = rootDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: assetURL.path) else {
            throw Error.assetNotFound
        }
        return try Data(contentsOf: assetURL)
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitAssets {
    private func serialize<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
    
    /// Returns a stream of asset changes, including both local and remote modifications.
    public var changeStream: AsyncStream<AssetChange> {
        AsyncStream { continuation in
            serialize {
                let currentID = nextStreamID
                continuations[currentID] = continuation
                continuation.onTermination = { @Sendable [weak self] _ in
                    guard let self else { return }
                    serialize {
                        continuations[currentID] = nil
                    }
                }
                nextStreamID += 1
            }
        }
    }
    
    private func addToChangeStreams(_ change: AssetChange) {
        serialize {
            for continuation in continuations.values {
                continuation.yield(change)
            }
        }
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitAssets: CKSyncEngineDelegate {
    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let event):
            // Save state when it changes
            try? JSONEncoder().encode(event.stateSerialization).write(to: stateURL, options: .atomic)
            
        case .accountChange(let event):
            handleAccountChange(event.changeType)
            
        case .fetchedRecordZoneChanges(let event):
            guard case .cloudKit(_, let zoneName, _) = configuration else { break }
            let zoneID = CKRecordZone.ID(zoneName: zoneName)
            noteEvent(of: event.modifications.map(\.record))
            await download(event.modifications.map { $0.record.recordID.recordName }) { fileName in
                try await syncEngine.database.record(for: CKRecord.ID(recordName: fileName, zoneID: zoneID))
            }
            
        case .didFetchChanges:
            guard case .cloudKit(_, let zoneName, _) = configuration else { break }
            let zoneID = CKRecordZone.ID(zoneName: zoneName)
            let database = syncEngine.database
            Task { [weak self] in
                await Self.retryDownloads(of: { self }) { fileName in
                    try await database.record(for: CKRecord.ID(recordName: fileName, zoneID: zoneID))
                }
            }
            
        case .sentRecordZoneChanges(let event):
            // Clean up temp files for records that were successfully saved
            noteSaves(of: event.savedRecords)
            for failedSave in event.failedRecordSaves {
                handleFailedSave(of: failedSave.record.recordID, error: failedSave.error)
            }
            for recordSave in event.savedRecords {
                cleanupTempFilesForRecord(recordSave)
            }
            
        default:
            break
        }
    }
    
    func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange.ChangeType) {
        switch change {
        case .signIn, .switchAccounts:
            // When signing in or switching accounts, remove the old state file
            // since it's specific to the previous account
            try? FileManager.default.removeItem(at: stateURL)
            
            // Upload all local files
            uploadAllLocalFiles()
        case .signOut:
            // When signing out, we keep both local files and CloudKit assets
            // This allows other devices to access the assets when they sign in
            // Remove the state file since it's specific to the previous account
            try? FileManager.default.removeItem(at: stateURL)
            break
        @unknown default:
            break
        }
        
        switch change {
        case .signOut, .switchAccounts:
            // These are files of the previous account. After a sign-in the engine reports all files again,
            // but only without the state file, so that is removed first.
            endAllDownloads()
            // The tags too. Last, because a download notes them.
            serialize { conflicts = [:] }
            changeVersions { $0 = Versions() }
        default:
            break
        }
    }
    
    /// Cleans up temporary files associated with a record after successful upload
    private func cleanupTempFilesForRecord(_ record: CKRecord) {
        // Check if this record has parts
        if let numberOfParts = record[AssetRecordKey.numberOfParts.string] as? Int {
            let fileName = record.recordID.recordName
            
            // Delete all part files for this record
            for partNumber in 1...numberOfParts {
                let partFileName = "\(fileName)_part\(partNumber)"
                let partURL = tempDirURL.appendingPathComponent(partFileName)
                try? FileManager.default.removeItem(at: partURL)
            }
        }
    }
    
    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pendingChanges) { [self] recordID in
            await recordForUpload(recordID, existing: fetchResult(recordID, from: syncEngine.database))
        }
    }
    
    private func fetchResult(_ recordID: CKRecord.ID, from database: CKDatabase) async -> Result<CKRecord, Swift.Error> {
        do { return .success(try await database.record(for: recordID)) } catch { return .failure(error) }
    }
    
    /// Applies a record from iCloud to the local file, if `isCurrent` is still true at the end.
    /// - Returns: false when the content is in iCloud, but could not be stored here.
    @discardableResult func use(_ record: CKRecord, isCurrent: () -> Bool = { true }) -> Bool {
        let fileName = record.recordID.recordName
        let fileURL = rootDirectory.appendingPathComponent(fileName)
        if record.assetContent == .empty, FileManager.default.fileExists(atPath: fileURL.path), !fileURL.isEmptyFile { return true }
        var isDone = true
        do {
            guard try record.reconstructAsset(to: fileURL, lock: lock, if: isCurrent) else { return true }
        } catch {
            Logger.exchange.error("Failed to store an asset: \(fileName) \(error)")
            // There is nothing to store, or the file to delete is not there
            isDone = record.assetContent == .empty || (record.assetContent == .deleted && !FileManager.default.fileExists(atPath: fileURL.path))
        }
        addToChangeStreams(AssetChange(fileName: fileName, initiatedLocally: false))
        return isDone
    }
    
    /// The record to send for a file, or `nil` to send nothing now.
    /// After a failed fetch this is a new record. iCloud does not accept it over an existing one, and
    /// without a network the engine tries again.
    func recordForUpload(_ recordID: CKRecord.ID, existing: Result<CKRecord, Swift.Error>) -> CKRecord? {
        let assetURL = rootDirectory.appendingPathComponent(recordID.recordName)
        var record = (try? existing.get()) ?? CKRecord(recordType: recordType, recordID: recordID)
        
        var markAsDeleted = false
        let isMissing = serialize {
            guard !FileManager.default.fileExists(atPath: assetURL.path) else { return false }
            if case .failure = existing, let conflict = conflicts[recordID.recordName]?.copy() as? CKRecord { record = conflict }
            markAsDeleted = mayDelete(record)
            return true
        }
        if isMissing {
            guard markAsDeleted else { return nil }
            record[AssetRecordKey.deleted.string] = true
            return record
        }
        
        if assetURL.isEmptyFile {
            // Never send an empty file over content, or when it is not known what iCloud has
            switch existing {
            case .success(let existing) where existing.assetContent == .present:
                if restoreEmptyAsset(at: assetURL, from: existing) {
                    engine?.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                }
                return nil
            case .success(let existing) where existing.assetContent == .unknown:
                return nil
            case .failure(let error) where (error as? CKError)?.code != .unknownItem:
                return nil
            default:
                break
            }
        }
        
        do {
            try record.addAsset(assetURL, tempDir: tempDirURL)
            return record
        } catch {
            return nil
        }
    }
    
    /// Fetches the content of the local files that are empty. This never sends anything.
    /// It ends when `assets` is gone, because another object can then use the same directory.
    static func restoreEmptyAssets(of assets: () -> CloudKitAssets?, fetch: (String) async throws -> CKRecord) async {
        for fileURL in (try? assets()?.listAssets()) ?? [] where fileURL.isEmptyFile && assets() != nil {
            guard let record = try? await fetch(fileURL.lastPathComponent), record.assetContent == .present else { continue }
            assets()?.restoreEmptyAsset(at: fileURL, from: record)
        }
    }
    
    @discardableResult private func restoreEmptyAsset(at fileURL: URL, from record: CKRecord) -> Bool {
        do {
            guard try record.reconstructAsset(to: fileURL, lock: lock, if: { fileURL.isEmptyFile }) else { return false }
            addToChangeStreams(AssetChange(fileName: fileURL.lastPathComponent, initiatedLocally: false))
            return true
        } catch {
            return false
        }
    }
}

// MARK: Versions in iCloud

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitAssets {
    private var versionsURL: URL { rootDirectory.appendingPathComponent(Self.versionsFileName) }
    
    private func changeVersions(_ change: (inout Versions) -> Void) {
        serialize {
            let old = versions
            change(&versions)
            guard versions != old else { return }
            do {
                try JSONEncoder().encode(versions).write(to: versionsURL, options: .atomic)
            } catch {
                Logger.exchange.error("Failed to save the versions of the assets: \(error)")
            }
        }
    }
    
    func noteTags(of records: [CKRecord]) {
        changeVersions { versions in
            for record in records {
                versions.tags[record.recordID.recordName] = record.assetContent == .deleted ? nil : changeTag(record)
            }
        }
    }
    
    /// The engine reports records. A file that is here still has the earlier version, until the new one is stored. A delete is
    /// of the version that is here.
    func noteEvent(of records: [CKRecord]) {
        serialize {
            noteTags(of: records.filter { !isHere($0.recordID.recordName) })
        }
    }
    
    /// The app can have stopped after a file was deleted, and before the state of the engine was saved. Not for a delete of an
    /// unknown version: nothing would tell that another device added the file again since then.
    func addOpenDeletes(in zoneID: CKRecordZone.ID) {
        serialize {
            for (fileName, tag) in versions.deletes where !tag.isEmpty && !isHere(fileName) {
                setPendingSave(of: CKRecord.ID(recordName: fileName, zoneID: zoneID), true)
            }
        }
    }
    
    private func isHere(_ fileName: String) -> Bool {
        FileManager.default.fileExists(atPath: rootDirectory.appendingPathComponent(fileName).path)
    }
    
    /// Our own saves arrived.
    func noteSaves(of records: [CKRecord]) {
        serialize {
            noteTags(of: records)
            for record in records { conflicts[record.recordID.recordName] = nil }
            changeVersions { versions in
                for record in records {
                    let fileName = record.recordID.recordName
                    guard versions.deletes[fileName] != nil else { continue }
                    if isHere(fileName) || record.assetContent == .deleted {
                        versions.deletes[fileName] = nil
                    } else {
                        // This upload arrived after the file was deleted. It is the version to delete.
                        versions.deletes[fileName] = changeTag(record) ?? ""
                        setPendingSave(of: record.recordID, true)
                    }
                }
            }
        }
    }
    
    /// The engine does not repeat a save after a conflict. A delete is tried again, and then compared with what iCloud has.
    /// Without that record, the next try could fail in the same way, again and again.
    func handleFailedSave(of recordID: CKRecord.ID, error: CKError) {
        serialize {
            guard error.code == .serverRecordChanged, let deleted = versions.deletes[recordID.recordName], !deleted.isEmpty, let serverRecord = error.serverRecord else { return }
            conflicts[recordID.recordName] = serverRecord
            setPendingSave(of: recordID, true)
        }
    }
    
    /// Whether a file that is not here can be marked as deleted in iCloud. If not, it is downloaded at the next sync.
    /// Another device can have saved it after it was deleted here. A change tag gives no order, but any other version than the
    /// deleted one is kept. A file that comes back is better than one that is gone. Call this with the lock held.
    private func mayDelete(_ record: CKRecord) -> Bool {
        let fileName = record.recordID.recordName
        if let deleted = versions.deletes[fileName] {
            guard record.assetContent != .deleted, !deleted.isEmpty, let tag = changeTag(record), tag != deleted else { return true }
            lastDownloadNumber += 1
            downloads[fileName] = lastDownloadNumber
            failures[fileName] = nil
            saveDownloads() // First, so the file is not forgotten if the app stops here
            cancelDelete(of: record.recordID)
            return false
        }
        // The file is on its way to this device, so it is not deleted here
        guard downloads[fileName] != nil else { return true }
        setPendingSave(of: record.recordID, false)
        return false
    }
    
    private func cancelDelete(of recordID: CKRecord.ID) {
        guard versions.deletes[recordID.recordName] != nil else { return }
        conflicts[recordID.recordName] = nil
        changeVersions { $0.deletes[recordID.recordName] = nil }
        if !isHere(recordID.recordName) { setPendingSave(of: recordID, false) } // Else it is the save of a new file
    }
    
    private func setPendingSave(of recordID: CKRecord.ID, _ isPending: Bool) {
        let change = CKSyncEngine.PendingRecordZoneChange.saveRecord(recordID)
        if isPending { engine?.state.add(pendingRecordZoneChanges: [change]) } else { engine?.state.remove(pendingRecordZoneChanges: [change]) }
        didChangePendingSave?(recordID, isPending)
    }
}

// MARK: Downloads that failed

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitAssets {
    private var downloadsURL: URL { rootDirectory.appendingPathComponent(Self.downloadsFileName) }
    
    /// Downloads files that changed in iCloud. What fails is done again by `retryDownloads`.
    func download(_ fileNames: [String], fetch: (String) async throws -> CKRecord) async {
        let numbers = serialize {
            for fileName in fileNames {
                lastDownloadNumber += 1
                downloads[fileName] = lastDownloadNumber
                failures[fileName] = nil
            }
            if !fileNames.isEmpty { saveDownloads() }
            return downloads
        }
        for fileName in fileNames {
            guard let number = numbers[fileName] else { continue }
            guard await Self.download(fileName, number: number, for: { self }, fetch: fetch) else { return }
        }
    }
    
    /// Does the downloads that failed before. It ends when `assets` is gone, because another object can then use the
    /// same directory.
    static func retryDownloads(of assets: () -> CloudKitAssets?, fetch: (String) async throws -> CKRecord) async {
        guard let waiting = assets()?.startRetry() else { return }
        for (fileName, number) in waiting {
            guard await download(fileName, number: number, for: assets, fetch: fetch) else { break }
        }
        assets()?.endRetry()
    }
    
    /// - Returns: false when other downloads would fail too.
    private static func download(_ fileName: String, number: Int, for assets: () -> CloudKitAssets?, fetch: (String) async throws -> CKRecord) async -> Bool {
        guard assets()?.isCurrentDownload(fileName, number) == true else { return assets() != nil }
        do {
            let record = try await fetch(fileName)
            guard let assets = assets() else { return false }
            guard assets.prepareToStore(record, number: number) else { return true }
            if assets.use(record, isCurrent: { assets.isCurrentDownload(fileName, number) }) {
                assets.finishDownload(of: record, number: number)
            } else {
                assets.addFailure(of: fileName, number)
            }
        } catch let error as CKError where [.unknownItem, .zoneNotFound, .userDeletedZone].contains(error.code) {
            assets()?.endDownload(of: fileName, number: number)
        } catch {
            Logger.exchange.error("Failed to download an asset: \(fileName) \(error)")
            if error.stopsAllDownloads { return false }
            assets()?.addFailure(of: fileName, number, isLostConnection: error.isLostConnection)
        }
        return true
    }
    
    /// - Returns: false when the record has the version that was deleted here. Then the download is not needed.
    private func prepareToStore(_ record: CKRecord, number: Int) -> Bool {
        serialize {
            let fileName = record.recordID.recordName
            guard isCurrentDownload(fileName, number) else { return true } // Nothing will be stored
            if let deleted = versions.deletes[fileName], !deleted.isEmpty, deleted == changeTag(record) {
                setPendingSave(of: record.recordID, true) // The engine can have dropped it after an error
                endDownload(of: fileName, number: number)
                return false
            }
            if record.assetContent != .deleted { cancelDelete(of: record.recordID) }
            return true
        }
    }
    
    private func finishDownload(of record: CKRecord, number: Int) {
        serialize {
            guard isCurrentDownload(record.recordID.recordName, number) else { return }
            noteTags(of: [record])
            endDownload(of: record.recordID.recordName, number: number)
        }
    }
    
    /// - Returns: `nil` when a retry is busy.
    private func startRetry() -> [(String, Int)]? {
        serialize {
            guard !isRetryingDownloads else { return nil }
            isRetryingDownloads = true
            let now = now()
            return downloads.filter { download in
                guard let failure = failures[download.key] else { return true }
                return failure.nextTry.map { $0 <= now } ?? false
            }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        }
    }
    
    private func endRetry() { serialize { isRetryingDownloads = false } }
    
    private func isCurrentDownload(_ fileName: String, _ number: Int) -> Bool { serialize { downloads[fileName] == number } }
    
    private func addFailure(of fileName: String, _ number: Int, isLostConnection: Bool = false) {
        serialize {
            guard downloads[fileName] == number else { return }
            let count = failures[fileName]?.count ?? 0
            let wait = isLostConnection && count < Self.waitsAfterLostConnection.count ? Self.waitsAfterLostConnection[count] : nil
            failures[fileName] = (count + 1, wait.map { now() + $0 })
        }
    }
    
    /// Without a number it always ends. With a number it does not end when there is a newer change.
    private func endDownload(of fileName: String, number: Int? = nil) {
        serialize {
            guard let current = downloads[fileName], number == nil || number == current else { return }
            downloads[fileName] = nil
            failures[fileName] = nil
            saveDownloads()
        }
    }
    
    private func endAllDownloads() {
        serialize {
            guard !downloads.isEmpty else { return }
            downloads = [:]
            failures = [:]
            saveDownloads()
        }
    }
    
    private func saveDownloads() {
        do {
            try JSONEncoder().encode(downloads.keys.sorted()).write(to: downloadsURL, options: .atomic)
        } catch {
            Logger.exchange.error("Failed to save the list of asset downloads: \(error)")
        }
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
private extension Swift.Error {
    /// Without a network or an account, or when iCloud asks to wait.
    var stopsAllDownloads: Bool {
        guard let error = self as? CKError else { return self is CancellationError }
        return [.networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy, .notAuthenticated,
                .accountTemporarilyUnavailable, .operationCancelled].contains(error.code)
    }
    
    /// A large file can fail on a weak network when others do not.
    var isLostConnection: Bool { (self as? CKError)?.code == .networkFailure || self is URLError }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CKRecord {
    static let maxPartSize: Int64 = 50 * 1024 * 1024 // 50MB in bytes
    static let maxParts = 5
    
    enum AssetContent { case present, empty, deleted, unknown }
    
    var assetContent: AssetContent {
        if self[AssetRecordKey.deleted.string] as? Bool == true { return .deleted }
        if self[AssetRecordKey.numberOfParts.string] != nil { return .present }
        guard let asset = self[AssetRecordKey.asset.string] as? CKAsset else { return .empty }
        guard let size = asset.fileURL?.fileSize else { return .unknown }
        return size == 0 ? .empty : .present
    }
    
    func addAsset(_ fileURL: URL, tempDir: URL) throws {
        // Get file size - empty files will have size 0
        let fileSize = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64 ?? 0
        
        guard fileSize <= Self.maxPartSize * Int64(Self.maxParts) else { throw CloudKitAssets.Error.assetTooLarge }
        
        // Clear any deletion marker
        self[AssetRecordKey.deleted.string] = false
        
        // Handle empty files and small files (under maxPartSize) as single assets
        if fileSize == 0 || fileSize <= Self.maxPartSize {
            // For empty files and small files, use the original asset field
            let asset = CKAsset(fileURL: fileURL)
            self[AssetRecordKey.asset.string] = asset
            
            // Clear any part properties that might exist from a previous version
            self[AssetRecordKey.numberOfParts.string] = nil
            self[AssetRecordKey.totalSize.string] = nil
            for partNumber in 1...Self.maxParts {
                self[AssetRecordKey.assetPart(partNumber).string] = nil
            }
        } else {
            // For large files, split into parts
            let numberOfParts = Swift.min(Self.maxParts, Int((fileSize + Self.maxPartSize - 1) / Self.maxPartSize))
            
            // Clear the single asset property
            self[AssetRecordKey.asset.string] = nil
            
            // Clear any existing part properties beyond what we need
            if numberOfParts < Self.maxParts {
                for partNumber in (numberOfParts + 1)...Self.maxParts {
                    self[AssetRecordKey.assetPart(partNumber).string] = nil
                }
            }
            
            // Split file into parts using the provided temp directory
            let fileHandle = try FileHandle(forReadingFrom: fileURL)
            defer { try? fileHandle.close() }
            
            for partNumber in 1...numberOfParts {
                // Create a unique filename based on the source file's name
                let fileName = fileURL.lastPathComponent
                let partURL = tempDir.appendingPathComponent("\(fileName)_part\(partNumber)")
                
                // Read and write the part
                let bytesToRead = Swift.min(Self.maxPartSize, fileSize - Int64(partNumber - 1) * Self.maxPartSize)
                try autoreleasepool {
                    guard let data = try fileHandle.read(upToCount: Int(bytesToRead)), data.count == bytesToRead else {
                        throw CloudKitAssets.Error.assetNotFound
                    }
                    try data.write(to: partURL)
                }
                
                // Add the part to the record
                let partAsset = CKAsset(fileURL: partURL)
                self[AssetRecordKey.assetPart(partNumber).string] = partAsset
            }
            
            // Add metadata about the parts
            self[AssetRecordKey.numberOfParts.string] = numberOfParts
            self[AssetRecordKey.totalSize.string] = fileSize
        }
    }
    
    /// Replaces the file in one step, when the new one is complete. After an error the old file is still there.
    /// Only that step is done with the lock, and only if `condition` is true then.
    /// - Returns: false when nothing changed.
    func reconstructAsset(to destinationURL: URL, lock: NSRecursiveLock, if condition: () -> Bool) throws -> Bool {
        let fileManager = FileManager.default
        
        // Check if this record is marked for deletion
        if let isDeleted = self[AssetRecordKey.deleted.string] as? Bool, isDeleted {
            return try lock.withLock {
                guard condition() else { return false }
                try fileManager.removeItem(at: destinationURL)
                return true
            }
        }
        
        // Build the new file on the same volume
        let tempDir = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destinationURL, create: true)
        defer { try? fileManager.removeItem(at: tempDir) }
        let newURL = tempDir.appendingPathComponent("asset")
        
        if let numberOfParts = self[AssetRecordKey.numberOfParts.string] as? Int {
            try Data().write(to: newURL)
            let outputHandle = try FileHandle(forWritingTo: newURL)
            defer { try? outputHandle.close() }
            
            for partNumber in 1...Swift.max(1, numberOfParts) {
                guard let partAsset = self[AssetRecordKey.assetPart(partNumber).string] as? CKAsset,
                      let sourceURL = partAsset.fileURL else {
                    throw CloudKitAssets.Error.assetNotFound
                }
                try autoreleasepool {
                    try outputHandle.write(contentsOf: Data(contentsOf: sourceURL))
                }
            }
            
            if let totalSize = self[AssetRecordKey.totalSize.string] as? Int64, newURL.fileSize != totalSize {
                throw CloudKitAssets.Error.assetNotFound
            }
        } else if let assetReference = self[AssetRecordKey.asset.string] as? CKAsset,
                  let sourceURL = assetReference.fileURL {
            // Handle single asset (under 50MB)
            try fileManager.copyItem(at: sourceURL, to: newURL)
        } else {
            throw CloudKitAssets.Error.assetNotFound
        }
        
        #if !os(macOS)
        // CloudKit's file can have a stricter protection class, and then it is not readable on a locked device
        do {
            let directory = try fileManager.attributesOfItem(atPath: destinationURL.deletingLastPathComponent().path)
            let protection = directory[.protectionKey] ?? FileProtectionType.completeUntilFirstUserAuthentication
            try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: newURL.path)
        } catch {
            Logger.exchange.error("Failed to set the file protection of an asset: \(error)")
        }
        #endif
        
        return try lock.withLock {
            guard condition() else { return false }
            guard rename(newURL.path, destinationURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        }
    }
}

private extension URL {
    var fileSize: Int64? { try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64 }
    
    /// False if there is no file, or if its size is not known.
    var isEmptyFile: Bool { fileSize == 0 }
}

#endif
