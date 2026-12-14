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
}
