import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class WorkingTreatmentPlanRulesTests: XCTestCase {
    func testDuplicatePlanIdentifiersAreRejected() {
        let item = WorkingTreatmentPlanItem(name: "Vaccine")
        XCTAssertThrowsError(try WorkingTreatmentPlanRules.validate([item, item])) {
            XCTAssertEqual($0 as? WorkingRepositoryError, .duplicateTreatmentItemIdentifiers)
        }
    }

    func testNegativePlannedDoseIsRejected() {
        let item = WorkingTreatmentPlanItem(
            name: "Vaccine",
            suggestedDose: WorkingTreatmentDose(amount: -1)
        )
        XCTAssertThrowsError(try WorkingTreatmentPlanRules.validate([item])) {
            XCTAssertEqual($0 as? WorkingRepositoryError, .invalidTreatmentDose)
        }
    }

    func testUnspecifiedAndZeroPlannedDosesAreAccepted() {
        XCTAssertNoThrow(try WorkingTreatmentPlanRules.validate([
            WorkingTreatmentPlanItem(name: "Vaccine"),
            WorkingTreatmentPlanItem(name: "Treatment", suggestedDose: WorkingTreatmentDose(amount: 0))
        ]))
    }

    func testDuplicateTreatmentEntriesAreRejected() {
        let entry = makeEntry(amount: 2)
        XCTAssertThrowsError(try WorkingTreatmentPlanRules.validate([entry, entry])) {
            XCTAssertEqual($0 as? WorkingRepositoryError, .duplicateTreatmentItemIdentifiers)
        }
    }

    func testNegativeRecordedDoseIsRejectedEvenForUnplannedTreatment() {
        XCTAssertThrowsError(try WorkingTreatmentPlanRules.validate(
            [makeEntry(amount: -1)],
            against: []
        )) {
            XCTAssertEqual($0 as? WorkingRepositoryError, .invalidTreatmentDose)
        }
    }

    func testOneOffTreatmentIsAcceptedAlongsidePlannedTreatment() {
        let planned = WorkingTreatmentPlanItem(name: "Vaccine")
        let plannedEntry = makeEntry(id: planned.id, amount: 2)
        let extraEntry = makeEntry(amount: nil)
        XCTAssertNoThrow(try WorkingTreatmentPlanRules.validate(
            [plannedEntry, extraEntry],
            against: [planned]
        ))
    }

    private func makeEntry(id: UUID = UUID(), amount: Double?) -> WorkingTreatmentEntryInput {
        WorkingTreatmentEntryInput(
            date: Date(timeIntervalSince1970: 0),
            treatmentItemID: id,
            itemName: "Treatment",
            given: true,
            dose: WorkingTreatmentDose(amount: amount)
        )
    }
}
