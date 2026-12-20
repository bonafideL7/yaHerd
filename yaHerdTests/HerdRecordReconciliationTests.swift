import Foundation
import XCTest
@testable import yaHerd

final class HerdRecordReconciliationTests: XCTestCase {
    private let herdID = UUID()
    private let animalID = UUID()
    private let secondAnimalID = UUID()

    private func graph(_ name: String, sex: String = "female", second: String? = "Second") -> HerdRecordGraph {
        let root = HerdRecordIdentity(entity: "Herd", id: herdID)
        let date = Date(timeIntervalSinceReferenceDate: 700_000_000)
        var records = [
            HerdRecord(identity: root, attributes: [
                "name": .string("North"), "createdAt": .date(date), "updatedAt": .date(date)
            ], links: [:]),
            HerdRecord(identity: .init(entity: "Animal", id: animalID),
                       attributes: ["name": .string(name), "sexRawValue": .string(sex)],
                       links: ["herd": .record(root)])
        ]
        if let second {
            records.append(HerdRecord(identity: .init(entity: "Animal", id: secondAnimalID),
                                      attributes: ["name": .string(second)],
                                      links: ["herd": .record(root)]))
        }
        return .canonical(herdID: herdID, records: records)
    }

    private func snapshot(remote: HerdRecordGraph?, base: HerdRecordGraph? = nil) -> HerdTransferSnapshot {
        .init(zone: .owned(herdID), acknowledged: base, previouslyQueued: nil, unacknowledged: [],
              remote: remote, revision: [:], removed: false, fetched: true, blocked: false, failure: nil)
    }

    func testFetchedVersionDoesNotAcknowledgePendingWrite() throws {
        let desired = graph("Updated")
        let record = try XCTUnwrap(desired.records.first { $0.identity.id == animalID })
        let value = HerdTransferValue(identity: record.identity, record: record)
        let version = HerdTransferVersion(value: value, systemFields: Data(), changeTag: "downloaded")
        var entry = HerdTransferZoneState()
        entry.queuedGraph = desired
        entry.pending[value.recordName] = .init(value: value, expectedChangeTag: "old")

        try entry.accept(version, isAcknowledgement: false)

        XCTAssertEqual(entry.remote[value.recordName], version)
        XCTAssertNotNil(entry.pending[value.recordName])
        XCTAssertEqual(entry.queuedGraph, desired)
        XCTAssertNil(entry.acknowledged)
    }

    func testBatchAcknowledgementsPreserveQueuedGraphUntilFinalWrite() throws {
        let desired = graph("Updated")
        var entry = HerdTransferZoneState()
        entry.queuedGraph = desired
        let versions = desired.records.map {
            HerdTransferVersion(value: .init(identity: $0.identity, record: $0),
                                systemFields: Data(), changeTag: "saved")
        }
        for version in versions {
            entry.pending[version.value.recordName] = .init(value: version.value, expectedChangeTag: nil)
        }

        for version in versions.dropLast() {
            try entry.accept(version, isAcknowledgement: true)
            XCTAssertEqual(entry.queuedGraph, desired)
            XCTAssertNil(entry.acknowledged)
        }
        try entry.accept(XCTUnwrap(versions.last), isAcknowledgement: true)

        XCTAssertTrue(entry.pending.isEmpty)
        XCTAssertEqual(entry.acknowledged, desired)
        XCTAssertNil(entry.queuedGraph)
        XCTAssertTrue(entry.initialPublicationBase.isEmpty)
    }

    func testEmptyDiscoveredZoneWaitsForPublication() {
        XCTAssertThrowsError(try snapshot(remote: nil).reconciledGraph(local: nil, shared: false)) { error in
            XCTAssertEqual(error as? HerdTransferError, .incompleteRemoteGraph)
        }
    }

    func testFetchedEmptyLedgerRequiresVerifiedRefreshBeforeReconciliation() throws {
        var entry = HerdTransferZoneState()
        entry.fetched = true
        entry.failure = HerdTransferError.incompleteRemoteGraph.localizedDescription

        XCTAssertFalse(entry.reconcileUnpublishedZone())
        XCTAssertFalse(entry.fetched)
        XCTAssertEqual(entry.refreshRequired, true)
        XCTAssertNotNil(entry.failure)

        // The recovery request survives a restart and a missing completion.
        let persisted = try JSONEncoder().encode(entry)
        var restored = try JSONDecoder().decode(HerdTransferZoneState.self, from: persisted)
        XCTAssertFalse(restored.reconcileUnpublishedZone())
        restored.completeRefresh(records: [:], herdID: herdID, shared: false)
        XCTAssertTrue(restored.reconcileUnpublishedZone())
        XCTAssertTrue(restored.fetched)
        XCTAssertNil(restored.refreshRequired)
        XCTAssertNil(restored.failure)
        XCTAssertFalse(restored.mayCreate)
        XCTAssertNil(restored.acknowledged)
        XCTAssertTrue(restored.pending.isEmpty)

        let confirmed = try JSONEncoder().encode(restored)
        var reopened = try JSONDecoder().decode(HerdTransferZoneState.self, from: confirmed)
        XCTAssertTrue(reopened.reconcileUnpublishedZone())
        XCTAssertEqual(reopened, restored)
    }

    func testEmptyZoneRecoveryNeverDiscardsPublicationOrRemovalEvidence() throws {
        var confirmed = HerdTransferZoneState()
        confirmed.completeRefresh(records: [:], herdID: herdID, shared: false)
        let desired = graph("Local")
        let root = try XCTUnwrap(desired.indexedRecords()[desired.rootIdentity])
        let value = HerdTransferValue(identity: root.identity, record: root)

        var pending = confirmed
        pending.pending[value.recordName] = .init(value: value, expectedChangeTag: nil)
        var queued = confirmed
        queued.queuedGraph = desired
        var baseline = confirmed
        baseline.acknowledged = desired
        var initial = confirmed
        initial.initialPublicationBase[value.recordName] = value
        var removed = confirmed
        removed.removed = true
        var deleted = confirmed
        deleted.permanentlyDeleted = true
        var blocked = confirmed
        blocked.markPhysicalDeletion()
        var refreshing = confirmed
        refreshing.refreshRequired = true

        for original in [pending, queued, baseline, initial, removed, deleted, blocked, refreshing] {
            var entry = original
            XCTAssertFalse(entry.reconcileUnpublishedZone())
            XCTAssertEqual(entry, original)
        }
    }

    func testConfirmedEmptyZoneCanStillImportLaterRootLastPublication() throws {
        var entry = HerdTransferZoneState()
        entry.completeRefresh(records: [:], herdID: herdID, shared: false)
        XCTAssertTrue(entry.reconcileUnpublishedZone())

        let published = graph("Remote")
        let versions = published.records.map {
            HerdTransferVersion(value: .init(identity: $0.identity, record: $0),
                                systemFields: Data(), changeTag: "downloaded")
        }
        for child in versions where child.value.identity != published.rootIdentity {
            try entry.accept(child, isAcknowledgement: false)
        }
        XCTAssertNil(entry.emptyZoneConfirmed)
        XCTAssertFalse(entry.reconcileUnpublishedZone())
        XCTAssertThrowsError(try HerdRecordTransport.downloadedGraph(
            herdID: herdID, records: entry.remote.values.compactMap(\.value.record),
            hasRemoteHistory: true, hasRootVersion: false, acknowledged: nil
        )) { error in
            XCTAssertEqual(error as? HerdTransferError, .incompleteRemoteGraph)
        }

        let root = try XCTUnwrap(versions.first { $0.value.identity == published.rootIdentity })
        try entry.accept(root, isAcknowledgement: false)
        let downloaded = try HerdRecordTransport.downloadedGraph(
            herdID: herdID, records: entry.remote.values.compactMap(\.value.record),
            hasRemoteHistory: true, hasRootVersion: true, acknowledged: nil
        )
        XCTAssertEqual(try snapshot(remote: downloaded).reconciledGraph(local: nil, shared: false), published)
        XCTAssertFalse(entry.reconcileUnpublishedZone())
    }

    func testEmptyRefreshCannotErasePreviouslyObservedRecords() throws {
        var entry = HerdTransferZoneState()
        let published = graph("Remote")
        let root = try XCTUnwrap(published.indexedRecords()[published.rootIdentity])
        let value = HerdTransferValue(identity: root.identity, record: root)
        let version = HerdTransferVersion(value: value, systemFields: Data(), changeTag: "observed")
        try entry.accept(version, isAcknowledgement: false)
        entry.refreshRequired = true

        entry.completeRefresh(records: [:], herdID: herdID, shared: false)

        XCTAssertTrue(entry.blocked)
        XCTAssertNil(entry.emptyZoneConfirmed)
        XCTAssertEqual(entry.remote[value.recordName], version)
        XCTAssertFalse(entry.reconcileUnpublishedZone())
    }

    func testFreshInstallationImportsPublishedGraph() throws {
        let published = graph("Original")
        XCTAssertEqual(try snapshot(remote: published).reconciledGraph(local: nil, shared: false), published)
    }

    func testNewOwnedGraphCanStillPublish() throws {
        let local = graph("New")
        XCTAssertEqual(try snapshot(remote: nil).reconciledGraph(local: local, shared: false), local)
    }

    func testDivergentGraphsWithoutBaselineStillConflict() {
        XCTAssertThrowsError(try snapshot(remote: graph("Remote")).reconciledGraph(local: graph("Local"), shared: false)) {
            XCTAssertEqual($0 as? HerdRecordError, .conflict(.init(entity: "Herd", id: self.herdID), "baseline"))
        }
    }

    func testMissingPreviouslyAcknowledgedGraphStillConflicts() {
        XCTAssertThrowsError(try snapshot(remote: nil, base: graph("Original")).reconciledGraph(local: nil, shared: false)) {
            XCTAssertEqual($0 as? HerdRecordError, .conflict(.init(entity: "Herd", id: self.herdID), "baseline"))
        }
    }

    func testRootLastPublicationCannotBeImportedEarly() {
        let children = graph("Original").records.filter { $0.identity.entity != "Herd" }
        XCTAssertThrowsError(try HerdRecordTransport.downloadedGraph(
            herdID: herdID, records: children, hasRemoteHistory: true, hasRootVersion: false, acknowledged: nil
        )) { error in
            XCTAssertEqual(error as? HerdTransferError, .incompleteRemoteGraph)
        }
        XCTAssertThrowsError(try HerdRecordTransport.downloadedGraph(
            herdID: herdID, records: children, hasRemoteHistory: true, hasRootVersion: true, acknowledged: nil
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .invalidGraph)
        }
    }

    func testInterruptedUpdateResumesOnlyProvenPendingWrites() throws {
        let base = graph("Original", second: nil)
        let target = HerdRecordIdentity(entity: "Animal", id: secondAnimalID)
        let source = HerdRecordIdentity(entity: "Animal", id: animalID)
        let queued = HerdRecordGraph.canonical(herdID: herdID, records: graph("Original").records.map { record in
            guard record.identity == source else { return record }
            var links = record.links
            links["dam"] = .record(target)
            return HerdRecord(identity: record.identity, attributes: record.attributes, links: links)
        })
        let partial = HerdRecordGraph.canonical(herdID: herdID, records: queued.records.filter { $0.identity != target })
        XCTAssertThrowsError(try partial.indexedRecords())
        var entry = HerdTransferZoneState()
        entry.fetched = true
        entry.acknowledged = base
        entry.queuedGraph = queued
        for record in partial.records {
            let value = HerdTransferValue(identity: record.identity, record: record)
            entry.remote[value.recordName] = .init(value: value, systemFields: Data(), changeTag: "confirmed")
        }
        let targetValue = HerdTransferValue(identity: target, record: try queued.indexedRecords()[target])
        entry.pending[targetValue.recordName] = .init(value: targetValue, expectedChangeTag: nil)
        XCTAssertEqual(try entry.interruptedUpdatePending(herdID: herdID), entry.pending)

        var refreshing = entry
        refreshing.fetched = false
        refreshing.blocked = true
        refreshing.refreshRequired = true
        refreshing.completeRefresh(records: entry.remote, herdID: herdID, shared: false)
        XCTAssertTrue(refreshing.fetched)
        XCTAssertFalse(refreshing.blocked)
        XCTAssertNil(refreshing.refreshRequired)
        XCTAssertEqual(refreshing.pending, entry.pending)
        XCTAssertEqual(refreshing.acknowledged, base)
        XCTAssertEqual(try refreshing.interruptedUpdatePending(herdID: herdID), entry.pending)

        var changed = entry
        changed.remote[targetValue.recordName] = .init(
            value: .init(identity: target, record: nil), systemFields: Data(), changeTag: "competing"
        )
        XCTAssertNil(try changed.interruptedUpdatePending(herdID: herdID))
        changed = entry
        let sourceName = HerdTransferValue(identity: source, record: nil).recordName
        let previous = try XCTUnwrap(changed.remote[sourceName]?.value.record)
        var attributes = previous.attributes
        attributes["name"] = .string("Competing edit")
        let edited = HerdRecord(identity: source, attributes: attributes, links: previous.links)
        changed.remote[sourceName] = .init(
            value: .init(identity: source, record: edited), systemFields: Data(), changeTag: "competing"
        )
        XCTAssertNil(try changed.interruptedUpdatePending(herdID: herdID))

        var competingRefresh = entry
        competingRefresh.fetched = false
        competingRefresh.refreshRequired = true
        competingRefresh.completeRefresh(records: changed.remote, herdID: herdID, shared: false)
        XCTAssertFalse(competingRefresh.fetched)
        XCTAssertEqual(competingRefresh.refreshRequired, true)
        XCTAssertEqual(competingRefresh.remote, entry.remote)
        XCTAssertEqual(competingRefresh.pending, entry.pending)
    }

    func testIndependentFieldEditsSurvive() throws {
        let result = try HerdRecordGraph.reconcile(
            base: graph("Original"), local: graph("Local"), remote: graph("Original", sex: "male")
        )
        XCTAssertEqual(result, graph("Local", sex: "male"))
    }

    func testCompetingFieldEditsAreNotSilentlyDiscarded() {
        XCTAssertThrowsError(try HerdRecordGraph.reconcile(
            base: graph("Original"), local: graph("Local"), remote: graph("Remote")
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .conflict(.init(entity: "Animal", id: self.animalID), "name"))
        }
    }

    func testDeletionAgainstConcurrentEditRequiresReview() {
        XCTAssertThrowsError(try HerdRecordGraph.reconcile(
            base: graph("Original"), local: graph("Original", second: nil),
            remote: graph("Original", second: "Edited")
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .conflict(.init(entity: "Animal", id: self.secondAnimalID), "record"))
        }
    }

    func testPartiallyAcknowledgedUploadDoesNotConflictWithNewerLocalEdit() throws {
        let result = try HerdRecordGraph.reconcile(
            base: graph("Original"), local: graph("Newer", second: "Pending"),
            remote: graph("Uploaded"), previouslyQueued: graph("Uploaded", second: "Pending"),
            unacknowledged: [.init(entity: "Animal", id: secondAnimalID)]
        )
        XCTAssertEqual(result, graph("Newer", second: "Pending"))
    }

    func testUnacknowledgedConcurrentEditStillRequiresReview() {
        XCTAssertThrowsError(try HerdRecordGraph.reconcile(
            base: graph("Original"), local: graph("Newer", second: "Pending"),
            remote: graph("Uploaded"), previouslyQueued: graph("Uploaded", second: "Pending"),
            unacknowledged: [
                .init(entity: "Animal", id: animalID), .init(entity: "Animal", id: secondAnimalID)
            ]
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .conflict(.init(entity: "Animal", id: self.animalID), "name"))
        }
    }

    func testBackupRoundTripAndCopyPreserveChildIdentityAndRebindRoot() throws {
        let original = graph("Original")
        let archive = HerdBackupArchive(createdAt: Date(timeIntervalSinceReferenceDate: 700_000_000), herds: [original])
        let decoded = try JSONDecoder().decode(HerdBackupArchive.self, from: JSONEncoder().encode(archive))
        try decoded.validate()
        XCTAssertEqual(try decoded.recoveryGraphs(existing: [], forceCopies: false), [original])
        let recovered = try XCTUnwrap(decoded.recoveryGraphs(existing: [herdID], forceCopies: false).first)
        XCTAssertNotEqual(recovered.herdID, herdID)
        let records = try recovered.indexedRecords()
        XCTAssertEqual(records[recovered.rootIdentity]?.attributes["name"], .string("North (Recovered)"))
        let originalChild = try XCTUnwrap(original.indexedRecords()[.init(entity: "Animal", id: animalID)])
        let restoredChild = try XCTUnwrap(records[originalChild.identity])
        XCTAssertEqual(restoredChild.attributes, originalChild.attributes)
        XCTAssertEqual(restoredChild.links["herd"], .record(recovered.rootIdentity))
    }

    func testInvalidArchiveWithDuplicateHerdsIsRejected() {
        let original = graph("Original")
        let archive = HerdBackupArchive(createdAt: .now, herds: [original, original])
        XCTAssertThrowsError(try archive.validate())
    }

    func testConfirmedInsertionCanReceiveSubsequentLocalEdit() throws {
        let base = graph("Original", second: nil)
        let queued = graph("Pending", second: "New calf")
        let remote = graph("Original", second: "New calf")
        let local = graph("Pending", second: "Renamed calf")
        let result = try HerdRecordGraph.reconcile(
            base: base, local: local, remote: remote, previouslyQueued: queued,
            unacknowledged: [.init(entity: "Animal", id: animalID)]
        )
        XCTAssertEqual(result, local)
    }

    func testConfirmedDeletionCanBeFollowedByLocalRecreation() throws {
        let base = graph("Original")
        let queued = graph("Pending", second: nil)
        let remote = graph("Original", second: nil)
        let local = graph("Pending", second: "Recreated")
        let result = try HerdRecordGraph.reconcile(
            base: base, local: local, remote: remote, previouslyQueued: queued,
            unacknowledged: [.init(entity: "Animal", id: animalID)]
        )
        XCTAssertEqual(result, local)
    }

    func testUnrecognizedPendingIdentityRejectsReconciliation() {
        let original = graph("Original")
        XCTAssertThrowsError(try HerdRecordGraph.reconcile(
            base: original, local: original, remote: original, previouslyQueued: original,
            unacknowledged: [.init(entity: "Animal", id: UUID())]
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .invalidGraph)
        }
    }

    func testConcurrentDeletionAndNewRelationshipCannotProduceDanglingGraph() throws {
        let base = graph("Original")
        let target = HerdRecordIdentity(entity: "Animal", id: secondAnimalID)
        let source = HerdRecordIdentity(entity: "Animal", id: animalID)
        let remote = HerdRecordGraph.canonical(herdID: herdID, records: base.records.map { record in
            guard record.identity == source else { return record }
            var links = record.links
            links["dam"] = .record(target)
            return HerdRecord(identity: record.identity, attributes: record.attributes, links: links)
        })
        _ = try remote.indexedRecords()
        XCTAssertThrowsError(try HerdRecordGraph.reconcile(
            base: base, local: graph("Original", second: nil), remote: remote
        )) { error in
            XCTAssertEqual(error as? HerdRecordError, .invalidGraph)
        }
    }

    func testGraphRejectsDuplicateRecordIdentity() {
        let original = graph("Original")
        let duplicate = HerdRecordGraph.canonical(
            herdID: herdID, records: original.records + original.records
        )
        XCTAssertThrowsError(try duplicate.indexedRecords()) { error in
            XCTAssertEqual(error as? HerdRecordError, .invalidIdentity)
        }
    }

    func testForcedBackupCopyUsesIndependentIdentityEvenWhenOriginalIsAbsent() throws {
        let original = graph("Original")
        let archive = HerdBackupArchive(createdAt: .now, herds: [original])
        let recovered = try XCTUnwrap(archive.recoveryGraphs(existing: [], forceCopies: true).first)
        XCTAssertNotEqual(recovered.herdID, original.herdID)
        let index = try recovered.indexedRecords()
        let child = try XCTUnwrap(index[.init(entity: "Animal", id: animalID)])
        XCTAssertEqual(child.links["herd"], .record(recovered.rootIdentity))
        XCTAssertEqual(index[recovered.rootIdentity]?.attributes["name"], .string("North (Recovered)"))
    }
}
