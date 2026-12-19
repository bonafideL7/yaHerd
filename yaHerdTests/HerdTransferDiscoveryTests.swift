import CloudKit
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class HerdTransferDiscoveryTests: XCTestCase {
    func testFreshDiscoveryExcludesUnrelatedZonesAndIncludesNewHerds() {
        let owned = HerdTransferZone.owned(UUID()).zoneID
        let shared = HerdTransferZone(herdID: UUID(), owner: "other-owner").zoneID
        let legacy = CKRecordZone.ID(zoneName: "com.apple.coredata.cloudkit.zone")
        let probe = CKRecordZone.ID(zoneName: "yaHerd.SchemaProbe.example")
        let scope = HerdTransferZone.fetchScope(for: [owned, shared, legacy, probe])

        XCTAssertTrue(scope.contains(owned))
        XCTAssertTrue(scope.contains(shared))
        XCTAssertTrue(scope.contains(HerdTransferZone.owned(UUID()).zoneID))
        XCTAssertFalse(scope.contains(legacy))
        XCTAssertFalse(scope.contains(probe))
    }

    func testEmptyInventoryStillAllowsNewHerdDiscovery() {
        let scope = HerdTransferZone.fetchScope(for: [])
        XCTAssertTrue(scope.contains(HerdTransferZone.owned(UUID()).zoneID))
    }

    func testSingleRecordPartialFailurePreservesExactItemError() {
        let id = CKRecord.ID(recordName: "marker")
        let missing = NSError(domain: CKErrorDomain, code: CKError.Code.unknownItem.rawValue)
        let failure = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [id: missing]
        ])

        XCTAssertEqual((HerdRecordTransport.recordFailure(failure, for: id) as NSError).code, missing.code)
        let other = CKRecord.ID(recordName: "other")
        XCTAssertEqual((HerdRecordTransport.recordFailure(failure, for: other) as NSError).code, failure.code)

        let denied = NSError(domain: CKErrorDomain, code: CKError.Code.permissionFailure.rawValue)
        let deniedFailure = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [id: denied]
        ])
        XCTAssertEqual((HerdRecordTransport.recordFailure(deniedFailure, for: id) as NSError).code, denied.code)
    }

    func testMixedPartialFailureIsNotTreatedAsMissingRecord() {
        let id = CKRecord.ID(recordName: "marker")
        let missing = NSError(domain: CKErrorDomain, code: CKError.Code.unknownItem.rawValue)
        let denied = NSError(domain: CKErrorDomain, code: CKError.Code.permissionFailure.rawValue)
        let failure = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [id: missing, CKRecord.ID(recordName: "other"): denied]
        ])

        XCTAssertEqual((HerdRecordTransport.recordFailure(failure, for: id) as NSError).code, failure.code)
    }

    func testPartialFailureReportsUnderlyingIssue() {
        let id = CKRecord.ID(recordName: "marker")
        let denied = NSError(domain: CKErrorDomain, code: CKError.Code.permissionFailure.rawValue)
        let failure = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [id: denied]
        ])
        XCTAssertEqual(CloudStoreActivity.Issue.classify(failure), .permission)
    }

    func testUnclassifiedCloudErrorRetainsDiagnosticCode() {
        let error = NSError(domain: CKErrorDomain, code: CKError.Code.serverRejectedRequest.rawValue)
        XCTAssertEqual(
            CloudStoreActivity.Issue.classify(error),
            .other(domain: CKErrorDomain, code: CKError.Code.serverRejectedRequest.rawValue)
        )
    }
}

extension HerdTransferDiscoveryTests {
    func testBatchCandidatesKeepInitialRootLastAndRejectStaleVersions() {
        let herdID = UUID()
        let rootID = HerdRecordIdentity(entity: "Herd", id: herdID)
        let childID = HerdRecordIdentity(entity: "Animal", id: UUID())
        let root = HerdTransferValue(identity: rootID, record: .init(identity: rootID, attributes: [:], links: [:]))
        let child = HerdTransferValue(identity: childID, record: .init(
            identity: childID, attributes: [:], links: ["herd": .record(rootID)]
        ))
        var entry = HerdTransferZoneState()
        entry.fetched = true
        entry.pending[root.recordName] = .init(value: root, expectedChangeTag: nil)
        entry.pending[child.recordName] = .init(value: child, expectedChangeTag: nil)
        XCTAssertEqual(entry.sendableRecordNames, [child.recordName])

        entry.remote[child.recordName] = .init(value: child, systemFields: Data(), changeTag: "newer")
        XCTAssertTrue(entry.sendableRecordNames.isEmpty)
        entry.pending.removeValue(forKey: child.recordName)
        XCTAssertEqual(entry.sendableRecordNames, [root.recordName])

        entry.refreshRequired = true
        XCTAssertTrue(entry.sendableRecordNames.isEmpty)
    }
}
