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

        XCTAssertEqual(center.homeRevision, 2)
        XCTAssertEqual(center.currentSequence, 2)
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

    func testLocalMutationInvalidatesOnlyDependentFeatures() {
        let allAreas: Set<ApplicationFeatureArea> = [
            .home, .animals, .pastures, .fieldChecks, .workingSessions
        ]
        let cases: [(DataMutationReason, Set<ApplicationFeatureArea>)] = [
            (.herd, [.home]),
            (.animal, allAreas),
            (.pasture, allAreas),
            (.fieldCheck, [.home, .pastures, .fieldChecks]),
            (.working, allAreas),
            (.tagColor, allAreas)
        ]
        XCTAssertEqual(Set(ApplicationFeatureArea.allCases), allAreas)

        for (reason, expected) in cases {
            let center = ApplicationMutationCenter()
            center.recordSuccessfulMutation(reason: reason)
            XCTAssertEqual(center.currentSequence, 1)
            for area in allAreas {
                XCTAssertEqual(
                    center.revision(for: area),
                    expected.contains(area) ? 1 : 0,
                    "Unexpected revision for \(reason), \(area)"
                )
            }
        }
    }

    func testMixedRemoteBatchIncrementsEachDependentRevisionOnce() {
        let center = ApplicationMutationCenter()
        center.recordRemoteChanges(
            storeID: "test-store",
            reasons: [.animal, .fieldCheck],
            requiresFullRefresh: false
        )

        XCTAssertEqual(center.currentSequence, 1)
        for area in ApplicationFeatureArea.allCases {
            XCTAssertEqual(center.revision(for: area), 1)
        }
    }

    func testRemoteRootAndUnknownChangesInvalidateAllFeatures() {
        let cases: [(Set<DataMutationReason>, Bool)] = [
            ([.herd], false),
            ([], false),
            ([.fieldCheck], true)
        ]
        for (reasons, requiresFullRefresh) in cases {
            let center = ApplicationMutationCenter()
            center.recordRemoteChanges(
                storeID: "test-store",
                reasons: reasons,
                requiresFullRefresh: requiresFullRefresh
            )

            XCTAssertEqual(center.currentSequence, 1)
            for area in ApplicationFeatureArea.allCases {
                XCTAssertEqual(center.revision(for: area), 1)
            }
        }
    }
}
