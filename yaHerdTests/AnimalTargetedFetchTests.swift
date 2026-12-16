@preconcurrency import CoreData
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class AnimalTargetedFetchTests: XCTestCase {
    func testPersistedSelectionPreservesOrderAndDoesNotLoadUnrelatedAnimals() async throws {
        let assembly = try await makeAssembly()
        let context = try assembly.contextFactory.makeWriteContext()
        let herdID = UUID()
        let ids = (0..<265).map { _ in UUID() }
        let otherHerdOnlyID = UUID()

        try await context.perform {
            let herd = Self.makeHerd(id: herdID, in: context)
            let otherHerd = Self.makeHerd(id: UUID(), in: context)
            for id in ids {
                _ = Self.makeAnimal(id: id, herd: herd, in: context)
            }
            // UUID identity is scoped to a Herd, not the whole store.
            _ = Self.makeAnimal(id: ids[0], herd: otherHerd, in: context)
            _ = Self.makeAnimal(id: otherHerdOnlyID, herd: otherHerd, in: context)
            try context.save()
            context.reset()

            context.retainsRegisteredObjects = true
            let root = try XCTUnwrap(CoreDataLookup().herd(id: herdID, in: context))
            let expected = Array(ids.prefix(252).reversed())
            let requested = [otherHerdOnlyID] + expected + [expected[0], UUID()]
            let animals = try CoreDataAnimalMutation.fetchAnimals(ids: requested, herd: root, in: context)

            XCTAssertEqual(try animals.map { try $0.requiredID() }, expected)
            XCTAssertTrue(animals.allSatisfy { $0.herd === root })
            let registered = context.registeredObjects.compactMap { $0 as? CDAnimal }
            XCTAssertEqual(registered.count, expected.count)
            XCTAssertEqual(Set(try registered.map { try $0.requiredID() }), Set(expected))
        }
    }

    func testPersistedSelectionRejectsUnrequestedCorruptIdentitiesAndOrphans() async throws {
        let assembly = try await makeAssembly()
        let context = try assembly.contextFactory.makeWriteContext()
        let herdID = UUID()
        let targetID = UUID()
        let duplicateID = UUID()
        let orphanID = UUID()

        try await context.perform {
            let herd = Self.makeHerd(id: herdID, in: context)
            _ = Self.makeAnimal(id: targetID, herd: herd, in: context)
            _ = Self.makeAnimal(id: duplicateID, herd: herd, in: context)
            _ = Self.makeAnimal(id: duplicateID, herd: herd, in: context)
            try context.save()
            context.reset()

            let root = try XCTUnwrap(CoreDataLookup().herd(id: herdID, in: context))
            XCTAssertThrowsError(try CoreDataAnimalMutation.fetchAnimals(ids: [targetID], herd: root, in: context)) { error in
                XCTAssertEqual(error as? CoreDataPersistenceError,
                               .duplicateApplicationID(entity: CDAnimal.coreDataEntityName, id: duplicateID, herdID: herdID))
            }

            // Repair the duplicate, then persist an unrelated missing identity.
            let request = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
            request.predicate = NSPredicate(format: "id == %@", duplicateID as NSUUID)
            let duplicate = try XCTUnwrap(context.fetch(request).first)
            duplicate.id = nil
            try context.save()
            context.reset()

            let missingIDRoot = try XCTUnwrap(CoreDataLookup().herd(id: herdID, in: context))
            XCTAssertThrowsError(try CoreDataAnimalMutation.fetchAnimals(ids: [targetID], herd: missingIDRoot, in: context)) { error in
                XCTAssertEqual(error as? CoreDataPersistenceError, .missingApplicationID(entity: CDAnimal.coreDataEntityName))
            }

            request.predicate = NSPredicate(format: "id == nil")
            let missingID = try XCTUnwrap(context.fetch(request).first)
            missingID.id = orphanID
            missingID.herd = nil
            try context.save()
            context.reset()

            let orphanRoot = try XCTUnwrap(CoreDataLookup().herd(id: herdID, in: context))
            XCTAssertThrowsError(try CoreDataAnimalMutation.fetchAnimals(ids: [targetID], herd: orphanRoot, in: context)) { error in
                XCTAssertEqual(error as? CoreDataReadModelError,
                               .invalidHerdOwnership(entity: CDAnimal.coreDataEntityName, id: orphanID,
                                                     expectedHerdID: herdID, actualHerdID: nil))
            }
        }
    }

    func testPendingChangesAreIncludedAndUnrelatedDuplicatesStillFail() async throws {
        let assembly = try await makeAssembly()
        let context = try assembly.contextFactory.makeWriteContext()

        try await context.perform {
            let herd = Self.makeHerd(id: UUID(), in: context)
            let removed = Self.makeAnimal(id: UUID(), herd: herd, in: context)
            let changed = Self.makeAnimal(id: UUID(), herd: herd, in: context)
            try context.save()

            let removedID = try removed.requiredID()
            let originalID = try changed.requiredID()
            let changedID = UUID()
            let insertedID = UUID()
            context.delete(removed)
            changed.id = changedID
            _ = Self.makeAnimal(id: insertedID, herd: herd, in: context)

            let result = try CoreDataAnimalMutation.fetchAnimals(
                ids: [removedID, insertedID, originalID, changedID, insertedID],
                herd: herd, in: context
            )
            XCTAssertEqual(try result.map { try $0.requiredID() }, [insertedID, changedID])

            _ = Self.makeAnimal(id: changedID, herd: herd, in: context)
            let herdID = try herd.requiredID()
            XCTAssertThrowsError(try CoreDataAnimalMutation.fetchAnimals(ids: [insertedID], herd: herd, in: context)) { error in
                XCTAssertEqual(error as? CoreDataPersistenceError,
                               .duplicateApplicationID(entity: CDAnimal.coreDataEntityName, id: changedID, herdID: herdID))
            }
        }
    }

    private func makeAssembly() async throws -> CoreDataPersistenceAssembly {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-Tests-" + UUID().uuidString, isDirectory: true)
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
        return assembly
    }

    private nonisolated static func makeHerd(id: UUID, in context: NSManagedObjectContext) -> CDHerd {
        let herd = CDHerd(context: context)
        herd.id = id
        herd.name = "Herd"
        herd.createdAt = .now
        herd.updatedAt = .now
        return herd
    }

    private nonisolated static func makeAnimal(
        id: UUID, herd: CDHerd, in context: NSManagedObjectContext
    ) -> CDAnimal {
        let animal = CDAnimal(context: context)
        animal.id = id
        animal.editorRevision = UUID()
        animal.birthDate = Date(timeIntervalSince1970: 1_500_000_000)
        animal.sexRawValue = Sex.female.rawValue
        animal.statusRawValue = AnimalStatus.active.rawValue
        animal.herd = herd
        return animal
    }
}
