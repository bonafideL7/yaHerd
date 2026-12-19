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

    func testUnclassifiedCloudErrorRetainsDiagnosticCode() {
        let error = NSError(domain: CKErrorDomain, code: CKError.Code.serverRejectedRequest.rawValue)
        XCTAssertEqual(
            CloudStoreActivity.Issue.classify(error),
            .other(domain: CKErrorDomain, code: CKError.Code.serverRejectedRequest.rawValue)
        )
    }
}
