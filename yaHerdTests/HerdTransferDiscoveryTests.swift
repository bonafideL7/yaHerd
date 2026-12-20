import CloudKit
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class HerdTransferDiscoveryTests: XCTestCase {
    func testFreshDiscoveryIncludesOnlyInventoriedHerdZones() {
        let owned = HerdTransferZone.owned(UUID()).zoneID
        let shared = HerdTransferZone(herdID: UUID(), owner: "other-owner").zoneID
        let legacy = CKRecordZone.ID(zoneName: "com.apple.coredata.cloudkit.zone")
        let probe = CKRecordZone.ID(zoneName: "yaHerd.SchemaProbe.example")
        let unrelated = CKRecordZone.default().zoneID
        let zones = HerdTransferZone.fetchZoneIDs(for: [owned, shared, legacy, probe, unrelated])

        XCTAssertEqual(Set(zones), Set([owned, shared]))
        let newHerd = HerdTransferZone.owned(UUID()).zoneID
        XCTAssertFalse(zones.contains(newHerd))
        XCTAssertTrue(HerdTransferZone.fetchZoneIDs(for: [owned, newHerd]).contains(newHerd))
    }

    func testEmptyOrUnrelatedInventoryNeedsNoZoneFetch() {
        XCTAssertTrue(HerdTransferZone.fetchZoneIDs(for: []).isEmpty)
        XCTAssertTrue(HerdTransferZone.fetchZoneIDs(for: [CKRecordZone.default().zoneID]).isEmpty)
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
    func testIncompleteZoneRequiresRefreshWithoutReauthorizingRemovedOrBlockedZones() throws {
        var entry = HerdTransferZoneState()
        let id = HerdRecordIdentity(entity: "Herd", id: UUID())
        let original = HerdRecord(identity: id, attributes: ["name": .string("Original")], links: [:])
        let updated = HerdRecord(identity: id, attributes: ["name": .string("Updated")], links: [:])
        let previous = HerdTransferValue(identity: id, record: original)
        let value = HerdTransferValue(identity: id, record: updated)
        entry.acknowledged = .canonical(herdID: id.id, records: [original])
        entry.queuedGraph = .canonical(herdID: id.id, records: [updated])
        entry.remote[previous.recordName] = .init(value: previous, systemFields: Data(), changeTag: "original")
        entry.pending[value.recordName] = .init(value: value, expectedChangeTag: "original")

        XCTAssertTrue(entry.requireRefreshForIncompleteFetch())
        XCTAssertEqual(entry.refreshRequired, true)
        XCTAssertFalse(entry.requireRefreshForIncompleteFetch())
        XCTAssertTrue(entry.sendableRecordNames.isEmpty)

        // The repair decision and pending work survive a restart.
        let persisted = try JSONEncoder().encode(entry)
        var restored = try JSONDecoder().decode(HerdTransferZoneState.self, from: persisted)
        restored.completeRefresh(records: entry.remote, herdID: id.id, shared: false)
        XCTAssertTrue(restored.fetched)
        XCTAssertNil(restored.refreshRequired)
        XCTAssertEqual(restored.pending, entry.pending)
        XCTAssertEqual(restored.acknowledged, entry.acknowledged)
        XCTAssertEqual(restored.queuedGraph, entry.queuedGraph)
        XCTAssertEqual(restored.sendableRecordNames, [value.recordName])
        XCTAssertFalse(restored.requireRefreshForIncompleteFetch())

        var removed = HerdTransferZoneState()
        removed.removed = true
        XCTAssertFalse(removed.requireRefreshForIncompleteFetch())
        var blocked = HerdTransferZoneState()
        blocked.markPhysicalDeletion()
        XCTAssertFalse(blocked.requireRefreshForIncompleteFetch())
    }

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
