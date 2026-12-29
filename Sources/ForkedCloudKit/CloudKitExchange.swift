#if canImport(CloudKit)
import CloudKit
import SwiftUI
#if canImport(AsyncAlgorithms)
import AsyncAlgorithms
#endif
import Forked
public import os.log

public extension Logger {
    static let exchange = Logger(subsystem: "forked", category: "CloudKitExchange")
}

extension Fork {
    /// Represents the last known state of the resource on the cloud.
    static let cloudKit: Self = .init(name: "cloudKit")
    
    /// Used as temporary storage for uploading data. It's a staging area. We never merge it.
    /// We have this, because we don't want to update .cloudKit before we know that the upload
    /// definitely took place.
    static let uploadingToCloudKit: Self = .init(name: "uploadingToCloudKit")
}

private enum ResourceRecordKey {
    case resourceData
    case largeData
    case peerId
    
    var string: String {
        switch self {
        case .resourceData:
            return "resourceData"
        case .largeData:
            return "largeData"
        case .peerId:
            return "peerId"
        }
    }
}

enum RecordFetchStatus: Equatable {
    case uninitialized
    case fetched(CKRecord)
    case doesNotExist
    
    var record: CKRecord? {
        guard case .fetched(let record) = self else { return nil }
        return record
    }
}

public enum Error: Swift.Error {
    case unknownVersionEncountered(version: Int, type: String)
    case noDataFound
}

/// The wait before a record is read again. It doubles each time, up to the longest wait.
@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
private enum ReadWait {
    static let first: Duration = .seconds(2)
    static let longest: Duration = .seconds(60)
}

/// The calls an exchange makes to iCloud, so tests can stand in for it.
@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
internal struct CloudCalls: Sendable {
    var fetchRecord: @Sendable (CKRecord.ID) async throws -> CKRecord
    var fetchChanges: @Sendable () async throws -> Void
    var sendChanges: @Sendable () async throws -> Void
    var addDatabaseChanges: @Sendable ([CKSyncEngine.PendingDatabaseChange]) -> Void
    var addRecordChanges: @Sendable ([CKSyncEngine.PendingRecordZoneChange]) -> Void
    var removeRecordChanges: @Sendable ([CKSyncEngine.PendingRecordZoneChange]) -> Void
    var sleep: @Sendable (Duration) async throws -> Void
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudCalls {
    init(engine: CKSyncEngine) {
        self.init(
            fetchRecord: { try await engine.database.record(for: $0) },
            fetchChanges: { try await engine.fetchChanges() },
            sendChanges: { try await engine.sendChanges() },
            addDatabaseChanges: { engine.state.add(pendingDatabaseChanges: $0) },
            addRecordChanges: { engine.state.add(pendingRecordZoneChanges: $0) },
            removeRecordChanges: { engine.state.remove(pendingRecordZoneChanges: $0) },
            sleep: { try await Task.sleep(for: $0) }
        )
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
public final class CloudKitExchange<R: Repository>: @unchecked Sendable where R.Resource: Codable & Sendable & Mergeable & VersionedModel {
    public let id: String
    public let forkedResource: ForkedResource<R>
    public var cloudKitContainer: CKContainer { container! }
    private let container: CKContainer? // Only nil in tests: making one traps in a process without the iCloud entitlement
    public let zoneID: CKRecordZone.ID = .init(zoneName: "Forked")
    public let recordType: CKRecord.RecordType = "ForkedResource"
    public var recordID: CKRecord.ID { CKRecord.ID(recordName: id, zoneID: zoneID) }
    
    /// An exchange can terminate when an unknown model is encountered.
    /// The user should upgrade to continue.
    public private(set) var exchangeTerminatedDueToUnknownModelVersion: Bool = false
    
    /// This is called if an unknown model version is downloaded. It means this copy
    /// of the app is out-of-date and the user should be told to update. The exchange
    /// will stop trying to merge downloaded data to prevent data loss, and uploads
    /// will also stop as a result.
    internal let unknownModelVersionHandler: (Error) -> Void
    
    internal private(set) var engine: CKSyncEngine!
    internal private(set) var cloud: CloudCalls!
    internal var recordFetchStatus: RecordFetchStatus = .uninitialized {
        didSet { noteNewerRecord() }
    }
    
    /// Nothing is sent before the record in iCloud is known, or while a delivery is checked.
    internal var maySendNow: Bool { recordFetchStatus != .uninitialized && !isCheckingDelivery }
    
    /// True while the record is read because a delivery could be old. What is known stays valid, but nothing new is sent, so
    /// our own saves cannot make the answer old again and again.
    internal private(set) var isCheckingDelivery = false
    /// Goes up when a check starts or ends, so a late answer is not used.
    private var checkNumber = 0
    private var checkTask: Task<(), Never>?
    
    /// Goes up when we learn a newer record, or that there is one. Something that started before that can bring an older one.
    private var recordNumber = 0
    /// The value of `recordNumber` when the current fetch of the engine started, or `nil` when there is none.
    private var recordNumberAtFetchStart: Int?

    private let dataURL: URL
    internal let tempDirURL: URL
    public let peerId: String
    
    // Constants
    private let stateFileName = "CloudKitExchange_State.json"
    private let tempDirName = "_CloudKitExchange_Temp"
    
    internal struct SyncState: Codable {
        var stateSerialization: CKSyncEngine.State.Serialization?
    }
    internal var syncState: SyncState
    
    private let changeStream: ChangeStream
    private var monitorTask: Task<(), Never>?
    private var pollingTask: Task<(), Swift.Error>?
        
    public convenience init(id: String, forkedResource: ForkedResource<R>, cloudKitContainer: CKContainer = .default(), unknownModelVersionHandler: @escaping (Error) -> Void) throws {
        let dirURL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appending(component: "CloudKitExchange")
        try self.init(id: id, forkedResource: forkedResource, container: cloudKitContainer, directory: dirURL, cloud: nil, unknownModelVersionHandler: unknownModelVersionHandler)
    }
    
    /// - Parameter directory: Where the sync state, the peer id and the temporary files are kept.
    /// - Parameter calls: The calls to iCloud. Pass `nil` to use a `CKSyncEngine` on the container.
    internal init(id: String, forkedResource: ForkedResource<R>, container: CKContainer?, directory dirURL: URL, cloud calls: CloudCalls?, unknownModelVersionHandler: @escaping (Error) -> Void) throws {
        self.id = id
        self.forkedResource = forkedResource
        self.changeStream = forkedResource.changeStream
        self.container = container
        self.unknownModelVersionHandler = unknownModelVersionHandler
        self.dataURL = dirURL
            .appending(component: id)
            .appendingPathExtension("json")
        self.tempDirURL = dirURL
            .appendingPathComponent(tempDirName)
        
        // Create directory in Application Support if it doesn't exist
        if !FileManager.default.fileExists(atPath: dirURL.path()) {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        }
        
        // Create temp directory if it doesn't exist
        if !FileManager.default.fileExists(atPath: tempDirURL.path()) {
            try FileManager.default.createDirectory(at: tempDirURL, withIntermediateDirectories: true)
        }
        
        // Clean up the specific temp file for this exchange if it exists
        let tempFileURL = tempDirURL.appendingPathComponent(id)
        try? FileManager.default.removeItem(at: tempFileURL)
        
        // Setup peerId. This allows us to skip changes from this device.
        var peerIdURL = dirURL.appendingPathComponent("PeerId_\(id).txt")
        if FileManager.default.fileExists(atPath: peerIdURL.path), let idRead = try? String(contentsOf: peerIdURL, encoding: .utf8) {
            self.peerId = idRead
        } else {
            let newPeerId = UUID().uuidString
            try newPeerId.write(to: peerIdURL, atomically: true, encoding: .utf8)
            self.peerId = newPeerId
            var res = URLResourceValues()
            res.isExcludedFromBackup = true
            try peerIdURL.setResourceValues(res)
        }
        
        // Restore state
        let stateData = (try? Data(contentsOf: dataURL)) ?? Data()
        self.syncState = (try? JSONDecoder().decode(SyncState.self, from: stateData)) ?? SyncState()
        
        // Setup engine. It can send its first event at once, so handlers wait for the lock until `cloud` is there.
        forkedResource.performAtomically {
            if let calls {
                self.cloud = calls
            } else {
                let configuration: CKSyncEngine.Configuration =
                    .init(
                        database: cloudKitContainer.privateCloudDatabase,
                        stateSerialization: self.syncState.stateSerialization,
                        delegate: self
                    )
                engine = CKSyncEngine(configuration)
                self.cloud = CloudCalls(engine: engine)
            }
        }

        // Create zone if it doesn't exist
        let zone = CKRecordZone(zoneID: zoneID)
        self.cloud.addDatabaseChanges([.saveZone(zone)])

        // Forks for sync
        try createForks()
        
        // Fetch the initial record using syncEngine's database
        Task { [self] in
            do {
                let fetchedRecord = try await self.cloud.fetchRecord(recordID)
                forkedResource.performAtomically {
                    guard recordFetchStatus == .uninitialized else { return }
                    let recordPeerId = fetchedRecord["peerId"] as? String
                    if recordPeerId == peerId {
                        // Our own record - no merge needed, just update status
                        recordFetchStatus = .fetched(fetchedRecord)
                        Logger.exchange.info("Fetched initial record from this device, no merge needed.")
                    } else {
                        update(withDownloadedRecord: fetchedRecord)
                        Logger.exchange.info("Successfully fetched and merged initial record from syncEngine's database.")
                    }
                }
            } catch let error as CKError where error.code == .unknownItem {
                // Record doesn't exist on server - this is a valid state for new records
                forkedResource.performAtomically {
                    recordFetchStatus = .doesNotExist
                }
                Logger.exchange.info("No record exists on server yet, ready for first upload.")
            } catch {
                // Network error or other failure - leave as .uninitialized to block uploads
                // until we can successfully fetch the current server state.
                // CKSyncEngine will retry and eventually deliver the record via delegate.
                Logger.exchange.error("Failed to fetch initial record (will retry via sync engine): \(error)")
            }
        }
        
        // Monitor changes to main
        monitorTask = Task { [weak self, changeStream] in
            await self?.uploadMain()
            let filtered = changeStream
                .filter({
                    $0.fork == .main &&
                    .cloudKit != $0.mergingFork
                })
            #if canImport(AsyncAlgorithms)
            for await _ in filtered.debounce(for: .seconds(1)) {
                guard let self else { break }
                Logger.exchange.info("Main fork changed, so will upload")
                await uploadMain()
            }
            #else
            for await _ in filtered {
                guard let self else { break }
                Logger.exchange.info("Main fork changed, so will upload")
                await uploadMain()
            }
            #endif
        }
        
        // Regularly check if an upload is needed,
        // in case the monitor task fails
        pollingTask = Task { [weak self] in
            while true {
                guard let self else { break }
                try Task.checkCancellation()
                try await cloud.sleep(.seconds(60))
                Logger.exchange.info("Polling for new changes in cloud")
                try? await cloud.fetchChanges()
                try  mergeIntoMainFromCloudKitFork()
                await uploadMain()
            }
        }
    }
    
    deinit {
        monitorTask?.cancel()
        pollingTask?.cancel()
        checkTask?.cancel()
    }
    
    internal func noteNewerRecord() { forkedResource.performAtomically { recordNumber += 1 } }
    
    internal func fetchWillStart() { forkedResource.performAtomically { recordNumberAtFetchStart = recordNumber } }
    internal func fetchDidEnd() { forkedResource.performAtomically { recordNumberAtFetchStart = nil } }
    
    /// Uses what the engine delivers, or reads the record again when the delivery can be old. A fetch can take minutes, and
    /// iCloud can have answered it before a save that is confirmed by now. Then the old record would undo that save.
    /// CloudKit gives no order of records to compare: a change tag only tells that they are different.
    /// Call this with the lock of the resource held.
    internal func useDelivery(_ use: () -> Void) {
        guard recordNumberAtFetchStart == recordNumber else { return checkDelivery() }
        let endsCheck = isCheckingDelivery
        if endsCheck { // This fetch started after the delivery that is checked, so it is at least as new
            endCheck()
            // What was edited during the check waits. Detached, because this can be inside a callback of the engine.
            Task.detached { [weak self] in await self?.uploadMain() }
        }
        use()
        if recordNumberAtFetchStart != nil { recordNumberAtFetchStart = recordNumber } // The same fetch can bring more
        if endsCheck { saveAfterCheck() }
    }
    
    /// Reads what iCloud has now, and uses that. Nothing is sent until then.
    private func checkDelivery() {
        // Nothing is merged or sent any more. The first read after an update of the app gets the newest record
        guard !exchangeTerminatedDueToUnknownModelVersion else { return }
        Logger.exchange.info("The delivered record can be old. Reading it again")
        noteNewerRecord() // An answer that is on its way can be older than this delivery
        guard !isCheckingDelivery else { return }
        isCheckingDelivery = true
        checkNumber += 1
        // Detached, because a plain task counts as part of the callback of the engine that starts this, and the engine stops
        // the app when it is asked to send there.
        checkTask = Task.detached { [weak self, cloud = self.cloud!, recordID, checkNumber] in
            var wait = ReadWait.first
            var hasRepeated = false
            while let recordNumber = self?.recordNumberForCheck(checkNumber) {
                var pause = wait
                do {
                    let record: CKRecord?
                    var zoneExists = true
                    do {
                        record = try await cloud.fetchRecord(recordID)
                    } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                        record = nil
                        zoneExists = error.code == .unknownItem
                    }
                    if self?.finishCheck(checkNumber, with: record, zoneExists: zoneExists, recordNumber: recordNumber) != false {
                        await self?.uploadMain()
                        return
                    }
                    // Something newer came during the read. The second read follows at once, later ones wait.
                    if !hasRepeated {
                        hasRepeated = true
                        continue
                    }
                } catch {
                    Logger.exchange.error("Failed to read the record, will try again: \(error)")
                    if let seconds = (error as? CKError)?.retryAfterSeconds { pause = max(wait, .seconds(seconds)) }
                }
                try? await cloud.sleep(pause)
                wait = min(wait * 2, ReadWait.longest)
            }
        }
    }
    
    /// The current `recordNumber`, or `nil` when this check is not needed any more.
    private func recordNumberForCheck(_ number: Int) -> Int? {
        forkedResource.performAtomically { isCheckingDelivery && number == checkNumber ? recordNumber : nil }
    }
    
    /// - Parameter record: The record in iCloud, or `nil` if there is none.
    /// - Returns: false when the answer can be old already. Then the record must be read again.
    private func finishCheck(_ number: Int, with record: CKRecord?, zoneExists: Bool, recordNumber: Int) -> Bool {
        forkedResource.performAtomically {
            guard let current = recordNumberForCheck(number) else { return true }
            guard current == recordNumber else { return false }
            if let record {
                use(record)
            } else if zoneExists {
                useDeletion()
            } // Without the zone, the engine reports that, or the next save fails
            isCheckingDelivery = false
            saveAfterCheck()
            return true
        }
    }
    
    /// The state of the engine was not saved during the check.
    private func saveAfterCheck() {
        do {
            try saveResourceAndState()
        } catch {
            Logger.exchange.error("Failed to save state: \(error)")
        }
    }
    
    /// Ends a check without its answer.
    internal func endCheck() {
        forkedResource.performAtomically {
            guard isCheckingDelivery else { return }
            isCheckingDelivery = false
            checkNumber += 1
            checkTask?.cancel()
        }
    }
    
    func resourceForUpload() throws -> R.Resource? {
        try forkedResource.performAtomically {
            try mergeIntoMainFromCloudKitFork()
            return try forkedResource.resource(of: .main)
        }
    }
    
    internal func mergeIntoMainFromCloudKitFork() throws {
        try forkedResource.performAtomically {
            guard let value = try forkedResource.value(in: .cloudKit) else { return }
            guard value.canLoadModelVersion else {
                let error = Error.unknownVersionEncountered(version: value.modelVersion ?? 0, type: String(describing: type(of: value)))
                stopExchangingDueToUnknownModelVersion(with: error)
                throw error
            }
            _ = try forkedResource.mergeIntoMain(from: .cloudKit)
        }
    }
    
    private func stopExchangingDueToUnknownModelVersion(with error: Error) {
        guard !exchangeTerminatedDueToUnknownModelVersion else { return }
        exchangeTerminatedDueToUnknownModelVersion = true
        monitorTask?.cancel()
        pollingTask?.cancel()
        unknownModelVersionHandler(error)
    }
    
    private func enqueueUploadOfMainIfNeeded() {
        guard forkedResource.performAtomically({ maySendNow }) else { return }
        do {
            try forkedResource.performAtomically {
                try mergeIntoMainFromCloudKitFork()
                if try forkedResource.hasUnmergedCommitsInMain(for: .cloudKit) {
                    let cloudKitContent = try forkedResource.content(of: .cloudKit)
                    let mainContent = try forkedResource.content(of: .main)
                    guard cloudKitContent != mainContent else { return }
                    
                    Logger.exchange.info("Main fork has unmerged changes. Uploading...")
                    if case .none = mainContent {
                        cloud.addRecordChanges([.deleteRecord(recordID)])
                    } else {
                        cloud.addRecordChanges([.saveRecord(recordID)])
                    }
                }
            }
        } catch {
            Logger.exchange.error("Failure monitoring changes: \(error)")
        }
    }
    
    private func uploadMain() async {
        enqueueUploadOfMainIfNeeded()
        try? await cloud.sendChanges()
    }
    
    /// Call this with the lock of the resource held.
    internal func saveResourceAndState() throws {
        // Careful to save resource first, so if there is a crash,
        // we continue from the previous state and don't lose anything
        if let r = forkedResource.repository as? (any Persistent) {
            try r.persist()
        }
        // The state says that the delivery that is checked has arrived. It is not used yet, so the engine must bring it again
        // when the app stops now.
        guard !isCheckingDelivery else { return }
        try saveState()
    }
    
    internal func saveState() throws {
        let data = try JSONEncoder().encode(syncState)
        try data.write(to: dataURL, options: .atomic)
    }
    
    /// Cleans up temporary files associated with a record after successful upload
    internal func cleanupTempFilesForRecord(_ record: CKRecord) {
        // After successful upload to CloudKit, we can clean up the temporary file
        // used for the CKAsset. Since we're using recordID as the filename, it's easy to identify.
        if record[ResourceRecordKey.largeData.string] != nil {
            let fileName = record.recordID.recordName
            let fileURL = tempDirURL.appendingPathComponent(fileName)
            
            if FileManager.default.fileExists(atPath: fileURL.path()) {
                try? FileManager.default.removeItem(at: fileURL)
                Logger.exchange.info("Cleaned up temporary asset file: \(fileName)")
            }
        }
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
internal extension CloudKitExchange {
    
    nonisolated func createForks() throws {
        for fork in [Fork.cloudKit, Fork.uploadingToCloudKit] where !forkedResource.has(fork) {
            try forkedResource.create(fork)
        }
    }
    
    nonisolated func removeForks() throws {
        try? mergeIntoMainFromCloudKitFork()
        try forkedResource.delete(.cloudKit)
        try forkedResource.delete(.uploadingToCloudKit)
    }
    
    func createRecordWithData(_ data: Data, recordID: CKRecord.ID) throws -> CKRecord {
        let record = CKRecord(recordType: recordType, recordID: recordID)
        
        try record.update(withResourceData: data, peerId: peerId, tempDir: tempDirURL)
        return record
    }
}

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CKRecord {
    static let maxEncryptedDataSize = 1024 * 1024 // 1MB
    
    func update(withResourceData data: Data, peerId: String, tempDir: URL) throws {
        if data.count <= Self.maxEncryptedDataSize {
            // For small data, use encrypted values
            encryptedValues[ResourceRecordKey.resourceData.string] = data
            self[ResourceRecordKey.largeData.string] = nil
        } else {
            // For large data, create a file in the temp directory using recordID as the filename
            let fileName = recordID.recordName
            let fileURL = tempDir.appendingPathComponent(fileName)
            try data.write(to: fileURL)
            
            let asset = CKAsset(fileURL: fileURL)
            self[ResourceRecordKey.largeData.string] = asset
            encryptedValues[ResourceRecordKey.resourceData.string] = nil
        }
        
        self[ResourceRecordKey.peerId.string] = peerId
    }
    
    func extractResourceData() throws -> Data {
        if let data = encryptedValues[ResourceRecordKey.resourceData.string] as? Data {
            return data
        } else if let asset = self[ResourceRecordKey.largeData.string] as? CKAsset,
           let fileURL = asset.fileURL {
            return try Data(contentsOf: fileURL)
        } else {
            throw Error.noDataFound
        }
    }
}
#endif

