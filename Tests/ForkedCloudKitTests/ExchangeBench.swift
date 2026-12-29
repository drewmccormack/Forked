#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
import Forked
@testable import ForkedCloudKit

/// A set of notes with a 3-way merge.
protocol NoteModel: Codable, Equatable, Sendable, Mergeable, VersionedModel {
    init(_ items: Set<String>)
    var items: Set<String> { get }
}

/// The plain models, without macros.
protocol PlainNotes: NoteModel {}

private enum NoteKeys: CodingKey { case modelVersion, items }

extension PlainNotes {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: NoteKeys.self)
        try container.encodeIfPresent(modelVersion, forKey: .modelVersion)
        try container.encode(items.sorted(), forKey: .items)
    }
    
    func merged(withSubordinate other: Self, commonAncestor: Self) throws -> Self {
        let deleted = commonAncestor.items.subtracting(items.intersection(other.items))
        return Self(items.union(other.items).subtracting(deleted))
    }
}

/// Without a common ancestor, one side wins. That is the default rule, so also the rule of every `@ForkedModel`.
struct OneSideNotes: PlainNotes {
    static let currentModelVersion = 1
    var modelVersion: Int? = Self.currentModelVersion
    var items: Set<String>

    init(_ items: Set<String>) { self.items = items }
}

/// Without a common ancestor, it keeps everything from both sides.
struct Notes: PlainNotes {
    static let currentModelVersion = 1
    var modelVersion: Int? = Self.currentModelVersion
    var items: Set<String>

    init(_ items: Set<String>) { self.items = items }
    func salvaging(from other: Notes) throws -> Notes {
        Notes(items.union(other.items))
    }
}

/// A lock that can be used in an async function that does not suspend while it holds it.
final class OneAtATime: @unchecked Sendable {
    private let mutex = NSLock()
    func lock() { mutex.lock() }
    func unlock() { mutex.unlock() }
}

/// Stands in for iCloud and the sync engine. Time only moves when a test calls `wake()`.
@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
final class FakeCloud: @unchecked Sendable {
    /// True inside a delegate callback. The real engine stops the app when it is asked to send or fetch there,
    /// also from a `Task` that such a callback started.
    @TaskLocal static var isInCallback = false
    
    typealias FetchAnswer = Result<CKRecord, CKError>

    private let lock = NSRecursiveLock()
    private let sending = OneAtATime()
    private func locked<T>(_ block: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return block()
    }

    // What the test sets
    private var _answer: FetchAnswer?
    /// The answer to every fetch of the record by its id. While it is `nil`, fetches wait.
    var answer: FetchAnswer? {
        get { locked { _answer } }
        set {
            let waiting = locked {
                _answer = newValue
                guard newValue != nil else { return [CheckedContinuation<FetchAnswer, Never>]() }
                defer { waitingFetches = [] }
                return waitingFetches
            }
            if let newValue { waiting.forEach { $0.resume(returning: newValue) } }
        }
    }
    /// Reads the items from the data of a record.
    var items: @Sendable (Data) throws -> Set<String> = { try JSONDecoder().decode(Notes.self, from: $0).items }
    var recordForUpload: (@Sendable (CKRecord.ID) -> CKRecord?)?
    /// Tells the exchange that a save arrived, as the engine does.
    var didSave: (@Sendable (CKRecord) -> Void)?
    var didDelete: (@Sendable (CKRecord.ID) -> Void)?
    var mayDelete: (@Sendable (CKRecord.ID) -> Bool)?

    // What the exchange did
    private var waitingFetches: [CheckedContinuation<FetchAnswer, Never>] = []
    private var sleepers: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pending: [CKSyncEngine.PendingRecordZoneChange] = []
    private var _fetches = 0, _polls = 0, _sends = 0
    private var _uploads: [Notes] = []
    private var _deletes = 0
    private var _callsFromCallback = 0
    private var _zoneSaves = 0
    private var _waits: [Duration] = []

    var fetches: Int { locked { _fetches } }
    var waitingFetchCount: Int { locked { waitingFetches.count } }
    var polls: Int { locked { _polls } }
    var sends: Int { locked { _sends } }
    var sleeperCount: Int { locked { sleepers.count } }
    /// Every value that was handed to the engine for upload.
    var uploads: [Notes] { locked { _uploads } }
    var callsFromCallback: Int { locked { _callsFromCallback } }
    var zoneSaves: Int { locked { _zoneSaves } }
    /// How often the record was deleted in iCloud.
    var deletes: Int { locked { _deletes } }
    /// The waits other than the regular poll of 60 seconds.
    var retryWaits: [Duration] { locked { _waits.filter { $0 != .seconds(60) } } }

    private func endSleep(_ id: UUID) { locked { sleepers.removeValue(forKey: id) }?.resume() }
    
    func wake() {
        let woken = locked {
            defer { sleepers = [:] }
            return sleepers.values
        }
        woken.forEach { $0.resume() }
    }

    private var heldBack: [CheckedContinuation<FetchAnswer, Never>] = []
    /// Sets the fetches that wait now apart, so a later answer does not reach them.
    func answerNextFetchesSeparately() { locked { heldBack = waitingFetches; waitingFetches = [] } }
    func answerHeldBack(with answer: FetchAnswer) {
        let held = locked {
            defer { heldBack = [] }
            return heldBack
        }
        held.forEach { $0.resume(returning: answer) }
    }

    /// The engine clears its pending changes when the account changes (`CKSyncEngineEvent.h`).
    func clearPending() { locked { pending = [] } }

    var calls: CloudCalls {
        CloudCalls(
            fetchRecord: { [self] _ in
                try await withCheckedContinuation { continuation in
                    let answer: FetchAnswer? = locked {
                        _fetches += 1
                        if _answer == nil { waitingFetches.append(continuation) }
                        return _answer
                    }
                    if let answer { continuation.resume(returning: answer) }
                }.get()
            },
            fetchChanges: { [self] in
                locked {
                    _polls += 1
                    if Self.isInCallback { _callsFromCallback += 1 }
                }
            },
            sendChanges: { [self] in
                if Self.isInCallback { locked { _callsFromCallback += 1 } }
                sending.lock() // The engine sends one batch at a time
                defer { sending.unlock() }
                for case .saveRecord(let id) in locked({ pending }) {
                    guard let record = recordForUpload?(id) else { continue }
                    let notes = try Notes(items(record.extractResourceData()))
                    locked {
                        _uploads.append(notes)
                        pending.removeAll { $0 == .saveRecord(id) }
                    }
                    didSave?(record)
                }
                for case .deleteRecord(let id) in locked({ pending }) where mayDelete?(id) ?? false {
                    locked {
                        _deletes += 1
                        pending.removeAll { $0 == .deleteRecord(id) }
                    }
                    didDelete?(id)
                }
                locked { _sends += 1 }
            },
            addDatabaseChanges: { [self] changes in locked { _zoneSaves += changes.count } },
            addRecordChanges: { [self] changes in
                locked { for change in changes where !pending.contains(change) { pending.append(change) } }
            },
            removeRecordChanges: { [self] changes in locked { pending.removeAll { changes.contains($0) } } },
            sleep: { [self] duration in
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        locked {
                            _waits.append(duration)
                            sleepers[id] = continuation
                        }
                        if Task.isCancelled { endSleep(id) }
                    }
                } onCancel: { [self] in
                    endSleep(id)
                }
                try Task.checkCancellation()
            }
        )
    }
}

/// What one app has on disk.
final class Folder: Sendable {
    let url = FileManager.default.temporaryDirectory.appending(component: "ExchangeBench-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// One exchange on a fake iCloud, with its own folder.
@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
final class Bench<Model: NoteModel>: @unchecked Sendable {
    let cloud = FakeCloud()
    let resource: ForkedResource<AtomicRepository<Model>>
    let exchange: CloudKitExchange<AtomicRepository<Model>>
    
    let folder: Folder
    var stateURL: URL { folder.url.appending(component: "Notes.json") }
    /// - Parameter folder: The folder of an earlier exchange, to play a relaunch of the app. Only what was saved is there.
    init(local: Set<String> = [], folder earlier: Folder? = nil, answer: FakeCloud.FetchAnswer?, setUp: (FakeCloud) -> Void = { _ in }) throws {
        folder = try earlier ?? Folder()
        resource = try ForkedResource(repository: AtomicRepository<Model>(managedFileURL: folder.url.appending(component: "Resource.json")))
        if !local.isEmpty { try resource.update(.main, with: Model(local)) }
        cloud.items = { try JSONDecoder().decode(Model.self, from: $0).items }
        cloud.answer = answer
        setUp(cloud)
        exchange = try CloudKitExchange(id: "Notes", forkedResource: resource, container: nil, directory: folder.url, cloud: cloud.calls) { _ in }
        cloud.recordForUpload = { [weak exchange] in exchange?.recordForUpload($0) }
        cloud.didSave = { [weak exchange] in exchange?.handleSave(of: $0) }
        cloud.didDelete = { [weak exchange] in exchange?.handleDelete(of: $0) }
        cloud.mayDelete = { [weak exchange] in exchange?.changesToSend([.deleteRecord($0)]).isEmpty == false }
    }

    /// What the engine makes the exchange do from time to time (`stateUpdate`).
    func save() throws {
        try resource.performAtomically { try exchange.saveResourceAndState() }
    }
    
    /// Changes the account as the engine reports it.
    func change(_ type: CKSyncEngine.Event.AccountChange.ChangeType) {
        cloud.clearPending()
        FakeCloud.$isInCallback.withValue(true) { exchange.handleAccountChange(type) }
    }
    
    /// The engine fetches, and delivers this record at once.
    func deliver(_ record: CKRecord) {
        exchange.fetchWillStart()
        exchange.handleFetchedRecord(record)
        exchange.fetchDidEnd()
    }
    
    var main: Set<String> { get throws { try resource.resource(of: .main)?.items ?? [] } }

    func edit(_ items: Set<String>) throws { try resource.update(.main, with: Model(items)) }

    static var recordID: CKRecord.ID { CKRecord.ID(recordName: "Notes", zoneID: CKRecordZone.ID(zoneName: "Forked")) }

    static func record(_ data: Data) -> CKRecord {
        let record = CKRecord(recordType: "ForkedResource", recordID: recordID)
        record.encryptedValues["resourceData"] = data
        record["peerId"] = "another device"
        return record
    }

    static func record(_ items: Set<String>) throws -> CKRecord {
        record(try JSONEncoder().encode(Model(items)))
    }

    /// A record that this device wrote.
    func ownRecord(_ items: Set<String>) throws -> CKRecord {
        let record = try Self.record(items)
        record["peerId"] = exchange.peerId
        return record
    }
    
    /// A record whose data is in a file that is not there, as after an upload conflict (`CKAsset.h`).
    static func recordWithoutItsFile() throws -> CKRecord {
        let record = CKRecord(recordType: "ForkedResource", recordID: recordID)
        let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try Data("large".utf8).write(to: file)
        record["largeData"] = CKAsset(fileURL: file)
        record["peerId"] = "another device"
        try FileManager.default.removeItem(at: file)
        return record
    }

    /// Lets time pass until something is true. Every wait of the exchange ends at once.
    func letTimePass(until what: Comment, _ condition: @escaping () throws -> Bool) async throws {
        try await waitUntil(what) {
            self.cloud.wake()
            return try condition()
        }
    }
}

struct TimedOut: Swift.Error, CustomStringConvertible {
    let description: String
}

func waitUntil(_ what: Comment, _ condition: () throws -> Bool) async throws {
    for _ in 0..<150 {
        if try condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TimedOut(description: "Never happened within 3 s: \(what)")
}
#endif
