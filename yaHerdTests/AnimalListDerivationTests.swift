import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class AnimalListDerivationTests: XCTestCase {
    func testCombinedFiltersPreserveNaturalTagOrderAndExcludeNonmatchingAnimals() {
        let pasture = UUID()
        let otherPasture = UUID()
        let ten = animal(tag: "10", pastureID: pasture)
        let two = animal(tag: "2", pastureID: pasture)
        let items = [
            ten,
            animal(tag: "3", sex: .male, pastureID: pasture),
            animal(tag: "4", type: .heifer, pastureID: pasture),
            animal(tag: "5", pastureID: otherPasture),
            animal(tag: "6", status: .sold, pastureID: pasture),
            animal(tag: "7", archived: true, pastureID: pasture),
            animal(tag: "8", pastureID: pasture, location: .workingPen),
            two
        ]
        let filter = AnimalFilter(
            sex: .female, animalType: .cow, status: .active,
            pasture: .pasture(pasture), location: .pasture
        )
        XCTAssertEqual(
            matching(items, query: " w ", filter: filter).map(\.id),
            [two.id, ten.id]
        )
        XCTAssertEqual(
            matching(items, query: "W", sort: .tagDescending, filter: filter).map(\.id),
            [ten.id, two.id]
        )
    }

    func testVisibilityTogglesAndArchivedActiveIssueComposeWithStatus() {
        let active = animal(tag: "1")
        let archived = animal(tag: "2", archived: true)
        let sold = animal(tag: "3", status: .sold)
        let archivedDead = animal(tag: "4", status: .dead, archived: true)
        let items = [archivedDead, sold, archived, active]
        XCTAssertEqual(matching(items).map(\.id), [active.id])
        XCTAssertEqual(matching(items, showRemoved: true).map(\.id), [active.id, sold.id])
        XCTAssertEqual(matching(items, showArchived: true).map(\.id), [active.id, archived.id])
        XCTAssertEqual(
            matching(items, showRemoved: true, showArchived: true).map(\.id),
            [active.id, archived.id, sold.id, archivedDead.id]
        )

        let filter = AnimalFilter(recordIssue: .archivedActive)
        XCTAssertTrue(matching(items, filter: filter).isEmpty)
        XCTAssertEqual(
            matching(items, filter: filter, showRemoved: true, showArchived: true).map(\.id),
            [archived.id]
        )
    }

    func testRecordIssuesRespectWorkingPenAndActiveVisibility() {
        let missing = animal(tag: "1")
        let pen = animal(tag: "2", location: .workingPen)
        let assigned = animal(tag: "3", pastureID: UUID())
        let untagged = animal(tag: " ", sex: .unknown)
        let sold = animal(tag: "", sex: .unknown, status: .sold)
        let archived = animal(tag: "", sex: .unknown, archived: true)
        let items = [missing, pen, assigned, untagged, sold, archived]

        XCTAssertEqual(
            Set(matching(items, filter: AnimalFilter(recordIssue: .missingPasture),
                         showRemoved: true, showArchived: true).map(\.id)),
            Set([missing.id, untagged.id])
        )
        XCTAssertEqual(
            matching(items, filter: AnimalFilter(recordIssue: .missingTag),
                     showRemoved: true, showArchived: true).map(\.id),
            [untagged.id]
        )
        XCTAssertEqual(
            matching(items, filter: AnimalFilter(recordIssue: .unknownSex),
                     showRemoved: true, showArchived: true).map(\.id),
            [untagged.id]
        )
        XCTAssertEqual(
            Set(matching(items, filter: AnimalFilter(pasture: .noPasture)).map(\.id)),
            Set([missing.id, untagged.id])
        )
    }

    func testSearchUsesNameRawAndFormattedTagAndSkipsExcludedAnimals() {
        let first = animal(tag: "12", name: "Daisy")
        let excluded = animal(tag: "99", name: "Daisy", sex: .male)
        let items = [first, excluded]
        let filter = AnimalFilter(sex: .female)
        for query in ["dAiSy", "12", " w12 "] {
            XCTAssertEqual(matching(items, query: query, filter: filter).map(\.id), [first.id])
        }

        var formattedNumbers: [String] = []
        let result = AnimalListDerivations.filteredAndSortedAnimals(
            items: items, searchText: "W", sortOrder: .tagAscending, filter: filter,
            showRemovedStatuses: false, showArchivedRecords: false
        ) { number, _ in
            formattedNumbers.append(number)
            return "W" + number
        }
        XCTAssertEqual(result.map(\.id), [first.id])
        XCTAssertEqual(formattedNumbers, ["12"])
    }

    private func matching(
        _ items: [AnimalSummary], query: String = "", sort: AnimalSortOrder = .tagAscending,
        filter: AnimalFilter = AnimalFilter(), showRemoved: Bool = false,
        showArchived: Bool = false
    ) -> [AnimalSummary] {
        AnimalListDerivations.filteredAndSortedAnimals(
            items: items, searchText: query, sortOrder: sort, filter: filter,
            showRemovedStatuses: showRemoved, showArchivedRecords: showArchived
        ) { number, _ in "W" + number }
    }

    private func animal(
        tag: String, name: String = "", sex: Sex = .female, type: AnimalType = .cow,
        status: AnimalStatus = .active, archived: Bool = false, pastureID: UUID? = nil,
        location: AnimalLocation = .pasture
    ) -> AnimalSummary {
        AnimalSummary(
            id: UUID(), name: name, displayTagNumber: tag, displayTagColorID: nil,
            damDisplayTagNumber: nil, damDisplayTagColorID: nil, sex: sex, animalType: type,
            firstDistinguishingFeature: nil, birthDate: Date(timeIntervalSince1970: 0),
            status: status, isArchived: archived, pastureID: pastureID,
            pastureName: nil, location: location
        )
    }
}
