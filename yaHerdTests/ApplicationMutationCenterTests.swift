import XCTest
@testable import yaHerd

@MainActor
final class ApplicationMutationCenterTests: XCTestCase {
    func testUnrelatedLocalMutationsPreserveFeatureInvalidationWithoutRefreshingColors() {
        let center = ApplicationMutationCenter()

        center.recordSuccessfulMutation(reason: .pasture)
        XCTAssertEqual(center.tagColorRefreshSequence, 0)
        XCTAssertEqual(center.animalRevision, 1)
        XCTAssertEqual(center.pastureRevision, 1)

        center.recordSuccessfulMutation(reason: .fieldCheck)
        XCTAssertEqual(center.tagColorRefreshSequence, 0)
        XCTAssertEqual(center.fieldCheckRevision, 2)

        center.recordSuccessfulMutation(reason: .dashboard)
        XCTAssertEqual(center.tagColorRefreshSequence, 0)
        XCTAssertEqual(center.homeRevision, 3)
        XCTAssertEqual(center.currentSequence, 3)
    }

    func testColorRefreshSequencePreservesRelevantChangesAcrossCoalescedMutations() {
        let center = ApplicationMutationCenter()

        for reason: DataMutationReason in [.animal, .working, .herd, .tagColor] {
            let previousSequence = center.currentSequence
            center.recordSuccessfulMutation(reason: reason)
            let relevantSequence = center.currentSequence
            XCTAssertEqual(center.tagColorRefreshSequence, relevantSequence)

            center.recordSuccessfulMutation(reason: .fieldCheck)
            center.recordSuccessfulMutation(reason: .pasture)
            XCTAssertEqual(center.tagColorRefreshSequence, relevantSequence)
            XCTAssertGreaterThan(center.tagColorRefreshSequence, previousSequence)
            XCTAssertLessThan(center.tagColorRefreshSequence, center.currentSequence)
        }
    }

    func testRemoteChangesAlwaysInvalidateColorsEvenWithoutExplicitColorReason() {
        let center = ApplicationMutationCenter()

        center.recordRemoteChanges(
            storeID: "test", reasons: [.fieldCheck], requiresFullRefresh: false
        )
        XCTAssertEqual(center.tagColorRefreshSequence, center.currentSequence)
        XCTAssertEqual(center.fieldCheckRevision, 1)
        XCTAssertEqual(center.animalRevision, 0)

        center.recordRemoteChanges(
            storeID: "test", reasons: [.pasture, .tagColor], requiresFullRefresh: false
        )
        XCTAssertEqual(center.tagColorRefreshSequence, center.currentSequence)

        center.recordRemoteChanges(
            storeID: "test", reasons: [], requiresFullRefresh: true
        )
        XCTAssertEqual(center.tagColorRefreshSequence, center.currentSequence)
        XCTAssertEqual(center.animalRevision, 2)
    }
}
