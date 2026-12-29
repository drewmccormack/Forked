#if canImport(CloudKit)
import CloudKit
import Forked
import os.log

@available(iOS 17.0, tvOS 17.0, watchOS 10.0, macOS 14.0, *)
extension CloudKitExchange {
    
    func handleAccountChange(_ type: CKSyncEngine.Event.AccountChange.ChangeType) {
        endCheck() // Its answer can be from another account. The engine fetches everything again
        do {
            try forkedResource.performAtomically {
                switch type {
                case .signIn, .switchAccounts:
                    try removeForks()
                    try createForks()
                case .signOut:
                    try removeForks()
                @unknown default:
                    Logger.exchange.log("Unknown account change type: \(String(describing: type))")
                }
            }
        } catch {
            Logger.exchange.error("Failure during handling of account change: \(error)")
        }
    }
    
    func handleFetchedDatabaseChanges(_ event: CKSyncEngine.Event.FetchedDatabaseChanges) {
        for deletion in event.deletions {
            switch deletion.zoneID.zoneName {
            case zoneID.zoneName:
                handleDeletedZone()
            default:
                Logger.exchange.info("Received deletion for unknown zone: \(deletion.zoneID)")
            }
        }
        Logger.exchange.info("Fetched database changes")
    }
    
    func handleDeletedZone() {
        endCheck()
        do {
            try removeForks()
        } catch {
            Logger.exchange.error("Failed to delete content when zone removed: \(error)")
        }
    }
    
    func handleFetchedRecordZoneChanges(_ event: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        Logger.exchange.info("Handling fetched record zone changes")
    
        for modification in event.modifications {
            handleFetchedRecord(modification.record)
        }
        
        for deletion in event.deletions {
            handleFetchedDeletion(of: deletion.recordID)
        }
        
        Logger.exchange.info("Fetched record zone changes")
    }
    
    func handleFetchedRecord(_ record: CKRecord) {
        let id = record.recordID.recordName
        guard self.id == id else { return }
        forkedResource.performAtomically {
            useDelivery { use(record) }
        }
    }
    
    /// Call this with the lock of the resource held.
    func use(_ record: CKRecord) {
        // Skip if the modification came from this device.
        // If we import it onto the .cloudKit fork, it will be merged into main
        // and then become the ancestor. When data from another device appears
        // it will rollback anything unchanged from the other device, because
        // it will be different to the ancestor, and will seem like a recent change.
        if let recordPeerId = record["peerId"] as? String, recordPeerId == peerId {
            recordFetchStatus = .fetched(record)
            Logger.exchange.info("Received record from our device, updating record reference only")
        } else {
            update(withDownloadedRecord: record)
            Logger.exchange.info("Updated with record: \(record.recordID.recordName)")
        }
    }
    
    func handleFetchedDeletion(of recordID: CKRecord.ID) {
        let id = recordID.recordName
        guard self.id == id else { return }
        forkedResource.performAtomically {
            useDelivery { useDeletion() }
        }
        Logger.exchange.info("Updated for deletion of record: \(id)")
    }
    
    /// Call this with the lock of the resource held.
    func useDeletion() {
        do {
            try forkedResource.removeContent(from: .cloudKit)
            try mergeIntoMainFromCloudKitFork()
            recordFetchStatus = .doesNotExist
        } catch {
            Logger.exchange.error("Failed to handle deletion of resource \(self.id): \(error)")
        }
    }
    
    func handleSentRecordZoneChanges(_ event: CKSyncEngine.Event.SentRecordZoneChanges) {
        for recordSave in event.savedRecords {
            handleSave(of: recordSave)
        }
        
        for recordDelete in event.deletedRecordIDs {
            handleDelete(of: recordDelete)
        }
        
        for failedRecordSave in event.failedRecordSaves {
            handleFailedSave(of: failedRecordSave.record, error: failedRecordSave.error)
        }
    }
    
    func handleSave(of recordSave: CKRecord) {
        let id = recordSave.recordID.recordName
        guard self.id == id else { return }
        Logger.exchange.info("Saved record to CloudKit: \(id)")

        // We have the newly uploaded data. In the meantime,
        // .main may have new changes, so we can't just merge.
        // We use a restart instead. This sets our uploaded data
        // as the new ancestor.
        do {
            try forkedResource.performAtomically {
                noteNewerRecord()
                if let uploading = try forkedResource.resource(of: .uploadingToCloudKit) {
                    try forkedResource.restart(.cloudKit, with: uploading)
                    try forkedResource.removeContent(from: .uploadingToCloudKit)
                } else {
                    Logger.exchange.error("Attempt to handle uploaded record, but no uploading resource found: \(recordSave.recordID.recordName)")
                }
            }
            
            // Clean up temporary files used for the upload
            cleanupTempFilesForRecord(recordSave)
        } catch {
            Logger.exchange.error("Exception handling sent record zone: \(error)")
        }
    }
    
    func handleDelete(of recordID: CKRecord.ID) {
        let id = recordID.recordName
        guard self.id == id else { return }
        Logger.exchange.info("Deleted record in CloudKit: \(id)")
        
        do {
            try forkedResource.performAtomically {
                noteNewerRecord()
                try forkedResource.removeContent(from: .cloudKit)
                try forkedResource.removeContent(from: .uploadingToCloudKit)
            }
        } catch {
            Logger.exchange.error("Exception handling sent record zone: \(error)")
        }
    }
    
    func handleFailedSave(of failedRecord: CKRecord, error: CKError) {
            let id = failedRecord.recordID.recordName
        guard self.id == id else { return }
        
        Logger.exchange.warning("Failed record save: \(error)")
        
        switch error.code {
        case .serverRecordChanged:
            guard let serverRecord = error.serverRecord else {
                Logger.exchange.error("No server record for conflict \(error)")
                return
            }
            let serverPeerId = serverRecord["peerId"] as? String
            if serverPeerId == peerId {
                // Our own record returned - just need the updated changeTag, no merge needed
                forkedResource.performAtomically {
                    recordFetchStatus = .fetched(serverRecord)
                }
                Logger.exchange.info("Server record was our own upload, updated changeTag for \(failedRecord.recordID)")
            } else {
                update(withDownloadedRecord: serverRecord)
                Logger.exchange.info("Server record was changed by another device for \(failedRecord.recordID), merged and will retry")
            }
            cloud.addRecordChanges([.saveRecord(failedRecord.recordID)])
        case .zoneNotFound:
            do {
                try removeForks()
                try createForks()
                let zone = CKRecordZone(zoneID: failedRecord.recordID.zoneID)
                cloud.addDatabaseChanges([.saveZone(zone)])
                cloud.addRecordChanges([.saveRecord(failedRecord.recordID)])
            } catch let recoveryError {
                Logger.exchange.error("Failed to recover from missing zone: \(recoveryError)")
            }
        case .unknownItem:
            // May be deleted by other device. Let that deletion propagate naturally.
            Logger.exchange.error("Unknown item error following upload. Ignoring: \(error)")
        case .assetFileNotFound:
            // The temporary file was cleaned up before upload. Re-enqueue the upload.
            Logger.exchange.info("Asset file not found, re-enqueueing upload")
            cloud.addRecordChanges([.saveRecord(failedRecord.recordID)])
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated, .operationCancelled:
            Logger.exchange.debug("Retryable error saving \(failedRecord.recordID): \(error)")
        default:
            Logger.exchange.fault("Unknown error saving record \(failedRecord.recordID): \(error)")
        }
    }
    
    func update(withDownloadedRecord record: CKRecord) {        
        let id = record.recordID.recordName
        let recordPeerId = record["peerId"] as? String
        guard self.id == id, let recordPeerId, recordPeerId != peerId else { return }
        
        do {
            let data = try record.extractResourceData()
            try forkedResource.performAtomically {
                let resource = try JSONDecoder().decode(R.Resource.self, from: data)
                let newContent: CommitContent = .resource(resource)
                let existingContent = try forkedResource.content(of: .cloudKit)
                guard existingContent != newContent else { 
                    recordFetchStatus = .fetched(record)
                    return 
                }
                try forkedResource.update(.cloudKit, with: resource)
                try mergeIntoMainFromCloudKitFork()
                recordFetchStatus = .fetched(record)
                Logger.exchange.info("Updated cloudKitDownload with downloaded data, and merged into main")
            }
        } catch {
            Logger.exchange.error("Failed to update resource with downloaded data: \(error)")
        }
    }
    
    
}
#endif
