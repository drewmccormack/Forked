#if canImport(CloudKit)
import CloudKit
import os.log
import Forked

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitExchange: CKSyncEngineDelegate {
    
    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let event):
            do {
                try forkedResource.performAtomically {
                    syncState.stateSerialization = event.stateSerialization
                    try saveResourceAndState()
                }
            } catch {
                Logger.exchange.error("Failed to save state: \(error)")
            }
        case .accountChange(let event):
            handleAccountChange(event.changeType)
        case .fetchedDatabaseChanges(let event):
            handleFetchedDatabaseChanges(event)
        case .fetchedRecordZoneChanges(let event):
            handleFetchedRecordZoneChanges(event)
        case .sentRecordZoneChanges(let event):
            handleSentRecordZoneChanges(event)
        case .sentDatabaseChanges:
            break
        case .willFetchChanges:
            fetchWillStart()
        case .didFetchChanges:
            fetchDidEnd()
        case .willFetchRecordZoneChanges, .didFetchRecordZoneChanges, .willSendChanges, .didSendChanges:
            break
        @unknown default:
            Logger.exchange.info("Received unknown event: \(event)")
        }
    }
    
    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pendingChanges = changesToSend(syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) })
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pendingChanges) { [self] recordID in
            recordForUpload(recordID)
        }
    }
    
    /// Nothing while a delivery is checked. A deletion is sent without a call of `recordForUpload`, so it must stop here.
    func changesToSend(_ pending: [CKSyncEngine.PendingRecordZoneChange]) -> [CKSyncEngine.PendingRecordZoneChange] {
        forkedResource.performAtomically { isCheckingDelivery ? [] : pending }
    }
    
    /// The record to send for a pending change, or `nil` to skip it.
    func recordForUpload(_ recordID: CKRecord.ID) -> CKRecord? {
        forkedResource.performAtomically {
            guard recordID.recordName == id, maySendNow else {
                return nil
            }
            
            do {
                if let resourceValue = try resourceForUpload() {
                    let record = recordFetchStatus.record ?? CKRecord(recordType: recordType, recordID: recordID)
                    let data = try JSONEncoder().encode(resourceValue)
                    
                    // Check if the data has change
                    let existingData = try? record.extractResourceData()
                    if data != existingData {
                        try record.update(withResourceData: data, peerId: peerId, tempDir: tempDirURL)
                        try forkedResource.update(.uploadingToCloudKit, with: resourceValue)
                        return record
                    } else {
                        try forkedResource.removeContent(from: .uploadingToCloudKit)
                        cloud.removeRecordChanges([.saveRecord(recordID)])
                        return nil
                    }
                } else {
                    try forkedResource.removeContent(from: .uploadingToCloudKit)
                    cloud.removeRecordChanges([.saveRecord(recordID)])
                    return nil
                }
            } catch {
                Logger.exchange.error("Error while preparing batch of changes: \(error)")
                return nil
            }
        }
    }
    
}
#endif

