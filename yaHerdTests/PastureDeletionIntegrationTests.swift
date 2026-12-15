import Foundation
import XCTest
@testable import yaHerd

private enum InjectedPastureDeletionFailure: Error, Equatable, Sendable {
    case beforeSave
}

@MainActor
final class PastureDeletionIntegrationTests: XCTestCase {
    @MainActor
    private struct Fixture {
        let assembly: CoreDataPersistenceAssembly
        let herdID: UUID
        let pastures: CoreDataPastureRepository
        let animals: CoreDataAnimalRepository
        let checks: CoreDataFieldCheckRepository
        let writer: CoreDataPastureDeletionTransactionWriter
        let sourceID: UUID
        let otherID: UUID
        let resident: AnimalAggregateEditSnapshot
        let archived: AnimalAggregateEditSnapshot
        let checkID: UUID

        func graph() async throws -> HerdRecordGraph {
            let capture = try await assembly.contextFactory.captureReplicationHerd(herdID, shared: false)
            return try XCTUnwrap(capture).graph
        }

        func plan(archivedAt: Date) -> DeletePasturesTransactionPlan {
            DeletePasturesTransactionPlan(
                expectedStates: [.init(pastureID: sourceID, residentAnimalIDs: [resident.animal.id])],
                operations: [
                    .moveAnimals(animalIDs: [resident.animal.id], fromPastureID: sourceID, toPastureID: nil),
                    .archiveFieldChecks(pastureIDs: [sourceID], archivedAt: archivedAt),
                    .deletePastures(ids: [sourceID])
                ]
            )
        }
    }

    private func createAnimal(
        in pastureID: UUID, named name: String, using animals: CoreDataAnimalRepository
    ) async throws -> AnimalAggregateEditSnapshot {
        try await animals.createAnimal(.init(
            animalID: UUID(),
            attributes: AnimalAggregateAttributes(
                name: name, sex: .female, birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                status: .active, pastureID: pastureID, sireID: nil, damID: nil,
                distinguishingFeatures: [], saleDate: nil, salePrice: nil, reasonSold: nil,
                deathDate: nil, causeOfDeath: nil, statusReferenceID: nil
            ),
            tags: []
        ))
    }

    private func makeFixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-PastureTests-" + UUID().uuidString, isDirectory: true)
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
        let other = try pastures.create(input: .init(name: "East", acreage: 30, usableAcreage: 24, targetAcresPerHead: 2))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let resident = try await createAnimal(in: source.id, named: "Resident", using: animals)
        let former = try await createAnimal(in: source.id, named: "Archived", using: animals)
        try animals.archive(ids: [former.animal.id])
        let archived = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: former.animal.id))
        let checks = CoreDataFieldCheckRepository(selection: selection, assembly: assembly)
        let checkID = try await checks.createSession(input: .init(
            pastureID: source.id, startedAt: Date(timeIntervalSince1970: 1_750_000_000), notes: "Retain this check"
        ))
        return Fixture(
            assembly: assembly, herdID: herd.id, pastures: pastures, animals: animals,
            checks: checks, writer: CoreDataPastureDeletionTransactionWriter(selection: selection, assembly: assembly),
            sourceID: source.id, otherID: other.id, resident: resident, archived: archived, checkID: checkID
        )
    }

    func testProductionDeletionPreservesResidentsAndArchivedFieldCheckHistory() async throws {
        let fixture = try await makeFixture()
        let archivedAt = Date(timeIntervalSince1970: 1_750_000_100)
        let before = try XCTUnwrap(fixture.checks.fetchSessionDetail(id: fixture.checkID))
        XCTAssertEqual(before.expectedHeadCountSnapshot, 1)
        XCTAssertEqual(before.animalChecks.map(\.animalID), [fixture.resident.animal.id])
        let command = DeletePasturesAtomicallyUseCase(pastureReader: fixture.pastures, transactionWriter: fixture.writer)
        try await command.deletePastures(ids: [fixture.sourceID], archivedAt: archivedAt)

        XCTAssertNil(try fixture.pastures.fetchPastureDetail(id: fixture.sourceID))
        XCTAssertNotNil(try fixture.pastures.fetchPastureDetail(id: fixture.otherID))
        let resident = try XCTUnwrap(fixture.animals.fetchAnimalAggregateForEditing(id: fixture.resident.animal.id))
        let archived = try XCTUnwrap(fixture.animals.fetchAnimalAggregateForEditing(id: fixture.archived.animal.id))
        XCTAssertNil(resident.animal.pastureID)
        XCTAssertFalse(resident.animal.isArchived)
        XCTAssertNotEqual(resident.revision, fixture.resident.revision)
        XCTAssertNil(archived.animal.pastureID)
        XCTAssertTrue(archived.animal.isArchived)
        XCTAssertNotEqual(archived.revision, fixture.archived.revision)

        let check = try XCTUnwrap(fixture.checks.fetchSessionDetail(id: fixture.checkID))
        XCTAssertTrue(check.isPastureArchived)
        XCTAssertEqual(check.pastureArchivedAt, archivedAt)
        XCTAssertEqual(check.pastureID, fixture.sourceID)
        XCTAssertEqual(check.pastureName, "West")
        XCTAssertEqual(check.notes, before.notes)
        XCTAssertEqual(check.animalChecks, before.animalChecks)

        let graph = try await fixture.graph()
        let movements = graph.records.filter { $0.identity.entity == "MovementRecord" }
        XCTAssertEqual(movements.count, 1)
        let movement = try XCTUnwrap(movements.first)
        XCTAssertEqual(movement.attributes["fromPastureIDSnapshot"], .uuid(fixture.sourceID))
        XCTAssertEqual(movement.attributes["fromPastureNameSnapshot"], .string("West"))
        XCTAssertEqual(movement.attributes["toPastureIDSnapshot"], .null)
        XCTAssertEqual(movement.links["animal"], .record(.init(entity: "Animal", id: resident.animal.id)))
    }

    func testDeletionRejectsChangedResidentSetWithoutMutatingGraph() async throws {
        let fixture = try await makeFixture()
        let plan = fixture.plan(archivedAt: Date(timeIntervalSince1970: 1_750_000_100))
        let newcomer = try await createAnimal(in: fixture.sourceID, named: "New resident", using: fixture.animals)
        let before = try await fixture.graph()

        do {
            try await fixture.writer.deletePastures(plan)
            XCTFail("A stale deletion plan must not delete a pasture with new residents.")
        } catch {
            XCTAssertEqual(error as? PastureDeletionTransactionError, .residentSetChanged(pastureID: fixture.sourceID))
        }
        let after = try await fixture.graph()
        XCTAssertEqual(after, before)
        XCTAssertEqual(try fixture.animals.fetchAnimalAggregateForEditing(id: newcomer.animal.id), newcomer)
        XCTAssertTrue(fixture.writer.lastExecutedOperations.isEmpty)
    }

    func testFailureBeforeCommitRollsBackEveryDeletionOperationAndAllowsRetry() async throws {
        let fixture = try await makeFixture()
        let plan = fixture.plan(archivedAt: Date(timeIntervalSince1970: 1_750_000_100))
        let before = try await fixture.graph()

        do {
            try await fixture.writer.deletePastures(plan, beforeSave: { _ in
                throw InjectedPastureDeletionFailure.beforeSave
            })
            XCTFail("A failure before commit must roll back all staged operations.")
        } catch {
            XCTAssertEqual(error as? InjectedPastureDeletionFailure, .beforeSave)
        }
        let afterFailure = try await fixture.graph()
        XCTAssertEqual(afterFailure, before)
        XCTAssertTrue(fixture.writer.lastExecutedOperations.isEmpty)
        try await fixture.writer.deletePastures(plan)
        XCTAssertEqual(fixture.writer.lastExecutedOperations, plan.operations)
        XCTAssertNil(try fixture.pastures.fetchPastureDetail(id: fixture.sourceID))
        XCTAssertTrue(try XCTUnwrap(fixture.checks.fetchSessionDetail(id: fixture.checkID)).isPastureArchived)
    }
}
