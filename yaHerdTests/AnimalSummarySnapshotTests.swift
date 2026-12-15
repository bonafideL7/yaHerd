@preconcurrency import CoreData
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class AnimalSummarySnapshotTests: XCTestCase {
    func testFullSnapshotMatchesPagedReadAcrossHydrationBatchBoundary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-SnapshotTests-" + UUID().uuidString, isDirectory: true)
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
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herdID = try await repository.createOwnedHerd(named: "Snapshot").id
        try selection.selectAccessibleHerd(herdID, from: repository.fetchAccessibleHerds())
        let reader = CoreDataReadModelActor(
            contextFactory: factory, lookup: assembly.lookup,
            currentSelection: { selection.snapshot }
        )
        let empty = try await reader.fetchAnimalSummarySnapshot()
        XCTAssertTrue(empty.isEmpty)

        // Cross the 250-record hydration boundary in one committed SQLite generation.
        // Include repeated tags, repeated names, untagged, archived and removed animals.
        let context = try factory.makeWriteContext(expectedHerdRoot: selection.selectedRootIdentity)
        try await context.perform {
            guard let herd = try CoreDataLookup().herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            let birthDate = Date(timeIntervalSince1970: 1_500_000_000)
            let features = try JSONEncoder().encode([DistinguishingFeature]())
            for index in 0..<253 {
                let animal = CDAnimal(context: context)
                animal.id = UUID()
                animal.editorRevision = UUID()
                animal.name = "Animal \(index % 7)"
                animal.sexRawValue = Sex.female.rawValue
                animal.statusRawValue = index == 1 ? AnimalStatus.sold.rawValue : AnimalStatus.active.rawValue
                animal.birthDate = birthDate
                animal.isArchived = index == 2
                animal.distinguishingFeaturesData = features
                animal.herd = herd
                if index > 2 {
                    let tag = CDAnimalTag(context: context)
                    tag.id = UUID()
                    tag.number = " \(index % 19 + 1) "
                    tag.isPrimary = true
                    tag.isActive = true
                    tag.assignedAt = birthDate
                    tag.animal = animal
                    tag.herd = herd
                }
            }
            try context.save()
        }

        let snapshot = try await reader.fetchAnimalSummarySnapshot()
        let page = try await reader.fetchAnimalSummaryPage(ReadPageRequest(limit: 500))
        XCTAssertEqual(snapshot.count, 253)
        XCTAssertEqual(Set(snapshot.map(\.id)).count, 253)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(snapshot, page.animals)
        XCTAssertEqual(snapshot.filter(\.isArchived).count, 1)
        XCTAssertEqual(snapshot.filter { $0.status == .sold }.count, 1)
        XCTAssertEqual(snapshot.filter { $0.displayTagNumber.isEmpty }.count, 3)
    }
}
