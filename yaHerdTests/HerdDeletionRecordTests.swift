import CloudKit
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class HerdDeletionRecordTests: XCTestCase {
    func testDeletionRecordContainsTimestampAndPreservesIdentity() {
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let markerID = CKRecord.ID(recordName: "DeletedHerd.00000000-0000-0000-0000-000000000001")
        let probeID = CKRecord.ID(
            recordName: "deletion-schema-probe",
            zoneID: CKRecordZone.ID(zoneName: "yaHerd.SchemaProbe.test")
        )

        for id in [markerID, probeID] {
            let record = HerdRecordTransport.makeDeletionRecord(id: id, deletedAt: deletedAt)
            XCTAssertEqual(record.recordType, "YaHerdDeletionV1")
            XCTAssertEqual(record.recordID, id)
            XCTAssertEqual(record["deletedAt"] as? Date, deletedAt)
            XCTAssertEqual(Set(record.allKeys()), ["deletedAt"])
        }
    }
}
