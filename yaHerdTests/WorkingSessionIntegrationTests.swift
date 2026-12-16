import Foundation
import XCTest
@testable import yaHerd

private enum InjectedWorkingFailure: Error, Sendable {
    case beforeSave
}

@MainActor
final class WorkingSessionIntegrationTests: XCTestCase {
    private struct Fixture {
        let assembly: CoreDataPersistenceAssembly
        let herdID: UUID
        let animals: CoreDataAnimalRepository
        let working: CoreDataWorkingRepository
        let sourceID: UUID
        let destinationID: UUID
        let animalID: UUID

        @MainActor
        func graph() async throws -> HerdRecordGraph {
            let capture = try await assembly.contextFactory.captureReplicationHerd(herdID, shared: false)
            return try XCTUnwrap(capture).graph
        }

        @MainActor
        func start() async throws -> UUID {
            try await working.startSession(input: .init(
                date: Date(timeIntervalSince1970: 1_750_000_000),
                sourcePastureID: sourceID, treatmentTemplateName: nil,
                plannedTreatments: [], animalIDs: [animalID]
            ))
        }
    }

    private func makeFixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-WorkingTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let assembly = try await CoreDataPersistenceAssembly.load(
            storeURL: directory.appendingPathComponent(CoreDataPersistentContainer.storeFileName)
        )
        let factory = assembly.contextFactory
        addTeardownBlock {
            factory.beginRuntimeReload()
            guard await factory.closeForRuntimeReload() else {
                XCTFail("Could not safely detach the temporary SQLite store.")
                return
            }
            try FileManager.default.removeItem(at: directory)
        }
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let source = try pastures.create(input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let destination = try pastures.create(input: .init(name: "East", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let animal = try await animals.createAnimal(.init(
            animalID: UUID(),
            attributes: AnimalAggregateAttributes(
                name: "Cow", sex: .female, birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                status: .active, pastureID: source.id, sireID: nil, damID: nil,
                distinguishingFeatures: [], saleDate: nil, salePrice: nil, reasonSold: nil,
                deathDate: nil, causeOfDeath: nil, statusReferenceID: nil
            ),
            tags: []
        ))
        return Fixture(
            assembly: assembly, herdID: herd.id, animals: animals,
            working: CoreDataWorkingRepository(selection: selection, assembly: assembly),
            sourceID: source.id, destinationID: destination.id, animalID: animal.animal.id
        )
    }

    func testCompletionPersistsWorkAndMovementAndReopeningPreservesHistory() async throws {
        let fixture = try await makeFixture()
        let id = try await fixture.start()
        let detail = try XCTUnwrap(fixture.working.fetchSessionDetail(id: id))
        let item = try XCTUnwrap(detail.queueItems.first)
        XCTAssertEqual(detail.queueItems.count, 1)
        XCTAssertEqual(item.animalID, fixture.animalID)
        XCTAssertEqual(item.collectedFromPastureID, fixture.sourceID)
        XCTAssertNil(try XCTUnwrap(fixture.animals.fetchAnimalAggregateForEditing(id: fixture.animalID)).animal.pastureID)

        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let treatment = WorkingTreatmentEntryInput(
            date: date, treatmentItemID: UUID(), itemName: "Vaccine", given: true,
            dose: WorkingTreatmentDose(amount: 2, unit: .milliliter, route: .subcutaneous)
        )
        try await fixture.working.complete(
            queueItemID: item.id, inSessionID: id, treatmentEntries: [treatment],
            pregnancyCheck: .init(date: date, result: .pregnant, estimatedDaysPregnant: 90, dueDate: nil, sireAnimalID: nil),
            markCastrated: false, observationNotes: "  Observation  "
        )
        let worked = try XCTUnwrap(fixture.working.fetchSessionDetail(id: id))
        XCTAssertEqual(worked.doneCount, 1)
        let before = try await fixture.graph()
        XCTAssertEqual(before.records.filter { $0.identity.entity == "WorkingTreatmentRecord" }.count, 1)
        XCTAssertEqual(before.records.filter { $0.identity.entity == "PregnancyCheck" }.count, 1)
        XCTAssertEqual(before.records.filter { $0.identity.entity == "HealthRecord" }.count, 1)

        try await fixture.working.completeSession(
            id: id, assignments: [.init(queueItemID: item.id, destinationPastureID: fixture.destinationID)]
        )
        let finished = try XCTUnwrap(fixture.working.fetchSessionDetail(id: id))
        XCTAssertEqual(finished.status, .finished)
        XCTAssertEqual(finished.queueItems.first?.destinationPastureID, fixture.destinationID)
        XCTAssertEqual(try XCTUnwrap(fixture.animals.fetchAnimalAggregateForEditing(id: fixture.animalID)).animal.pastureID, fixture.destinationID)
        let graph = try await fixture.graph()
        let movement = try XCTUnwrap(graph.records.first {
            $0.identity.entity == "MovementRecord" && $0.attributes["toPastureIDSnapshot"] == .uuid(fixture.destinationID)
        })
        XCTAssertEqual(movement.attributes["fromPastureIDSnapshot"], .uuid(fixture.sourceID))
        let review = try XCTUnwrap(fixture.working.fetchSessionLifecycleReview(id: id))
        XCTAssertTrue(review.activeAnimalIDs.isEmpty)
        try await fixture.working.reopenSession(id: id, expected: review)
        let reopened = try XCTUnwrap(fixture.working.fetchSessionLifecycleReview(id: id))
        XCTAssertEqual(reopened.detail.status, .active)
        XCTAssertEqual(reopened.records, review.records)
        XCTAssertTrue(reopened.activeAnimalIDs.isEmpty)
    }

    func testCompletionRollbackAndInvalidAssignmentsLeavePersistedGraphUnchanged() async throws {
        let fixture = try await makeFixture()
        let id = try await fixture.start()
        let detail = try XCTUnwrap(fixture.working.fetchSessionDetail(id: id))
        let item = try XCTUnwrap(detail.queueItems.first)
        let assignment = WorkingQueueDestinationAssignment(queueItemID: item.id, destinationPastureID: fixture.destinationID)
        let before = try await fixture.graph()
        do {
            try await fixture.working.completeSession(id: id, assignments: [])
            XCTFail("Incomplete assignments must be rejected.")
        } catch {
            XCTAssertEqual(error as? WorkingRepositoryError, .assignmentSetDoesNotMatchSession)
        }
        let afterInvalid = try await fixture.graph()
        XCTAssertEqual(afterInvalid, before)
        do {
            try await fixture.working.completeSession(id: id, assignments: [assignment], beforeSave: { _ in
                throw InjectedWorkingFailure.beforeSave
            })
            XCTFail("Injected failure must prevent completion.")
        } catch {
            XCTAssertTrue(error is InjectedWorkingFailure)
        }
        let afterFailure = try await fixture.graph()
        XCTAssertEqual(afterFailure, before)
        try await fixture.working.completeSession(id: id, assignments: [assignment])
        XCTAssertEqual(try fixture.working.fetchSessionDetail(id: id)?.status, .finished)
    }

    func testDeletingActiveSessionRestoresAnimalToSource() async throws {
        let fixture = try await makeFixture()
        let id = try await fixture.start()
        let review = try XCTUnwrap(fixture.working.fetchSessionLifecycleReview(id: id))
        XCTAssertEqual(review.activeAnimalIDs, [fixture.animalID])
        try await fixture.working.deleteSession(id: id, expected: review)
        XCTAssertNil(try fixture.working.fetchSessionDetail(id: id))
        XCTAssertEqual(try XCTUnwrap(fixture.animals.fetchAnimalAggregateForEditing(id: fixture.animalID)).animal.pastureID, fixture.sourceID)
    }
}
