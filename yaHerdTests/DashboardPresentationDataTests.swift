import XCTest
@testable import yaHerd

@MainActor
final class DashboardPresentationDataTests: XCTestCase {
    func testCompositionUsesOnlyActiveNonArchivedAnimals() {
        let pastureID = UUID()
        let records = DashboardRecords(
            animals: [
                animal(sex: .female, type: .cow, pastureID: pastureID),
                animal(sex: .female, type: .cow),
                animal(sex: .male, type: .bull, location: .workingPen),
                animal(sex: .unknown, type: .calf, pastureID: pastureID),
                animal(sex: .female, type: .heifer, isArchived: true),
                animal(sex: .male, type: .steer, status: .sold),
                animal(sex: .male, type: .bull, status: .dead)
            ],
            pastures: [],
            workingSessions: []
        )

        let service = DashboardService()
        let snapshot = service.makeSnapshot(records: records, now: Date(timeIntervalSince1970: 1_767_225_600))
        let presentation = DashboardPresentationData(snapshot: snapshot, fieldCheckSessions: [])

        XCTAssertEqual(snapshot.activeAnimals.count, 4)
        XCTAssertEqual(
            presentation.animalTypeMixValues,
            [
                DashboardCategoryCountValue(label: "Cow", count: 2),
                DashboardCategoryCountValue(label: "Bull", count: 1),
                DashboardCategoryCountValue(label: "Calf", count: 1)
            ]
        )
        XCTAssertEqual(
            presentation.sexMixValues,
            [
                DashboardCategoryCountValue(label: "Female", count: 2),
                DashboardCategoryCountValue(label: "Male", count: 1),
                DashboardCategoryCountValue(label: "Unknown", count: 1)
            ]
        )
        XCTAssertEqual(
            presentation.herdLocationValues,
            [
                DashboardCategoryCountValue(label: "Pasture assigned", count: 2),
                DashboardCategoryCountValue(label: "Working pen", count: 1),
                DashboardCategoryCountValue(label: "Pasture unassigned", count: 1)
            ]
        )
        // Home still consumes the alert derivation independently of the charts.
        XCTAssertEqual(service.alerts(in: records).map(\.title), ["1 animals not assigned to a pasture"])
    }

    private func animal(
        sex: Sex,
        type: AnimalType,
        pastureID: UUID? = nil,
        location: AnimalLocation = .pasture,
        status: AnimalStatus = .active,
        isArchived: Bool = false
    ) -> DashboardAnimalRecord {
        DashboardAnimalRecord(
            id: UUID(),
            displayTagNumber: "12",
            displayTagColorID: nil,
            damID: nil,
            damDisplayTagNumber: nil,
            damDisplayTagColorID: nil,
            sex: sex,
            animalType: type,
            status: status,
            isArchived: isArchived,
            pastureID: pastureID,
            pastureName: nil,
            location: location,
            lastPregnancyCheckDate: nil,
            lastPregnancyStatus: nil,
            expectedCalvingDate: nil,
            lastTreatmentDate: nil,
            birthDate: Date(timeIntervalSince1970: 1_700_000_000),
            saleDate: nil,
            deathDate: nil,
            healthRecords: [],
            offspringCount: 0
        )
    }
}
