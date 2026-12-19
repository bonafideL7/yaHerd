import CloudKit
import Foundation

extension HerdRecordTransport {
    static let deletionRecordType = "YaHerdDeletionV1"
    static let deletionDateField = "deletedAt"

    nonisolated static func makeDeletionRecord(id: CKRecord.ID, deletedAt: Date = Date()) -> CKRecord {
        let record = CKRecord(recordType: deletionRecordType, recordID: id)
        record[deletionDateField] = deletedAt as NSDate
        return record
    }
}
