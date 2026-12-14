@preconcurrency import CoreData
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class LocalHerdPersistenceTests: XCTestCase {
    private func makeAssembly(replication: Bool = false) async throws -> CoreDataPersistenceAssembly {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-Tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(CoreDataPersistentContainer.storeFileName)
        let assembly = try await (replication
            ? CoreDataPersistenceAssembly.loadReplication(storeURL: url)
            : CoreDataPersistenceAssembly.load(storeURL: url))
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

    private func attributes(
        name: String, birthDate: Date, pastureID: UUID, damID: UUID? = nil
    ) -> AnimalAggregateAttributes {
        AnimalAggregateAttributes(
            name: name, sex: .female, birthDate: birthDate, status: .active,
            pastureID: pastureID, sireID: nil, damID: damID, distinguishingFeatures: [],
            saleDate: nil, salePrice: nil, reasonSold: nil, deathDate: nil,
            causeOfDeath: nil, statusReferenceID: nil
        )
    }

    func testOwnedHerdCreationAndBackupRestorePreserveExistingRecords() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let original = try await repository.createOwnedHerd(named: " North ")
        XCTAssertEqual(original.name, "North")
        let before = try repository.fetchAccessibleHerds()
        XCTAssertEqual(before.map(\.id), [original.id])
        try selection.selectAccessibleHerd(original.id, from: before)

        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let damID = UUID()
        let calfID = UUID()
        _ = try await animals.createAnimal(.init(
            animalID: damID,
            attributes: attributes(name: "Dam", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                   pastureID: pasture.id),
            tags: []
        ))
        _ = try await animals.createAnimal(.init(
            animalID: calfID,
            attributes: attributes(name: "Calf", birthDate: Date(timeIntervalSince1970: 1_700_000_000),
                                   pastureID: pasture.id, damID: damID),
            tags: []
        ))
        _ = try animals.addHealthRecord(animalID: calfID, input: .init(
            date: Date(timeIntervalSince1970: 1_710_000_000), treatment: "Vaccination", notes: "Recorded history"
        ))

        let data = try await assembly.contextFactory.makeOwnedBackup()
        let archive = try JSONDecoder().decode(HerdBackupArchive.self, from: data)
        XCTAssertEqual(archive.herds.map(\.herdID), [original.id])
        let source = try XCTUnwrap(archive.herds.first)
        XCTAssertEqual(source.records.filter { $0.identity.entity == "Animal" }.count, 2)
        XCTAssertEqual(source.records.filter { $0.identity.entity == "HealthRecord" }.count, 1)
        let restored = try await assembly.contextFactory.restoreOwnedBackup(archive)
        XCTAssertEqual(restored.restoredCount, 1)
        XCTAssertEqual(restored.recoveredCopyCount, 1)
        let after = try repository.fetchAccessibleHerds()
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first(where: { $0.id == original.id })?.summary.name, "North")
        let recovered = try XCTUnwrap(after.first(where: { $0.id != original.id }))
        XCTAssertEqual(recovered.name, "North (Recovered)")
        XCTAssertEqual(recovered.animalRecordCount, 2)

        // The original graph must be byte-value equivalent, with a separate
        // new root retaining the same scoped child identities and history.
        let afterData = try await assembly.contextFactory.makeOwnedBackup()
        let afterArchive = try JSONDecoder().decode(HerdBackupArchive.self, from: afterData)
        XCTAssertEqual(afterArchive.herds.first(where: { $0.herdID == original.id }), source)
        try selection.selectAccessibleHerd(recovered.id, from: after)
        let recoveredCalf = try XCTUnwrap(animals.fetchAnimalDetail(id: calfID))
        XCTAssertEqual(recoveredCalf.damID, damID)
        XCTAssertEqual(recoveredCalf.pastureID, pasture.id)
        let recoveredGraph = try XCTUnwrap(afterArchive.herds.first(where: { $0.herdID == recovered.id }))
        let originalHealth = try XCTUnwrap(source.records.first(where: { $0.identity.entity == "HealthRecord" }))
        let recoveredHealth = try XCTUnwrap(recoveredGraph.indexedRecords()[originalHealth.identity])
        XCTAssertEqual(recoveredHealth.attributes, originalHealth.attributes)
        XCTAssertEqual(recoveredHealth.links["animal"], originalHealth.links["animal"])
        XCTAssertEqual(recoveredHealth.links["herd"], .record(recoveredGraph.rootIdentity))

        // Fresh local storage restores the original application identities.
        let fresh = try await makeAssembly()
        let imported = try await fresh.contextFactory.restoreOwnedBackup(archive)
        XCTAssertEqual(imported.recoveredCopyCount, 0)
        let freshData = try await fresh.contextFactory.makeOwnedBackup()
        XCTAssertEqual(try JSONDecoder().decode(HerdBackupArchive.self, from: freshData).herds, archive.herds)
    }

    func testFailedMultiHerdRestoreDoesNotCommitEarlierValidHerd() async throws {
        let assembly = try await makeAssembly()
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        _ = try await repository.createOwnedHerd(named: "Original")
        let data = try await assembly.contextFactory.makeOwnedBackup()
        let baseline = try JSONDecoder().decode(HerdBackupArchive.self, from: data)

        let copy = try XCTUnwrap(baseline.recoveryGraphs(existing: [], forceCopies: true).first)
        let records = copy.records.map { record in
            var attributes = record.attributes
            if record.identity == copy.rootIdentity {
                // A schema-incompatible extra attribute passes the envelope
                // validation but must fail during Core Data staging.
                attributes["unsupportedAttribute"] = .boolean(true)
            }
            return HerdRecord(identity: record.identity, attributes: attributes, links: record.links)
        }
        let invalid = HerdRecordGraph.canonical(herdID: copy.herdID, records: records)
        let mixed = HerdBackupArchive(createdAt: baseline.createdAt, herds: baseline.herds + [invalid])
        try mixed.validate()
        do {
            _ = try await assembly.contextFactory.restoreOwnedBackup(mixed)
            XCTFail("An invalid second Herd must roll back the entire restore.")
        } catch {
            XCTAssertEqual(error as? HerdRecordError, .invalidGraph)
        }
        let afterData = try await assembly.contextFactory.makeOwnedBackup()
        XCTAssertEqual(try JSONDecoder().decode(HerdBackupArchive.self, from: afterData).herds, baseline.herds)
    }

    func testOwnedHerdRemainsWritableWhileReplicationIsUnauthorized() async throws {
        let assembly = try await makeAssembly(replication: true)
        let factory = assembly.contextFactory
        let access = try XCTUnwrap(factory.replicationAccess)
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)

        XCTAssertFalse(access.isAuthorized(access.generation))
        let original = try await repository.createOwnedHerd(named: "Offline")
        let available = try repository.fetchAccessibleHerds()
        XCTAssertEqual(available.map(\.id), [original.id])
        try selection.selectAccessibleHerd(original.id, from: available)
        let initialGeneration = access.generation
        access.invalidate(notify: false)
        XCTAssertNotEqual(access.generation, initialGeneration)
        XCTAssertFalse(access.isAuthorized(initialGeneration))

        _ = try await repository.renameCurrentHerd(to: "Edited offline")
        XCTAssertEqual(try repository.fetchCurrentHerd().name, "Edited offline")
        let ownedIDs = try await factory.replicationHerdIDs(shared: false)
        let sharedIDs = try await factory.replicationHerdIDs(shared: true)
        XCTAssertEqual(ownedIDs, [original.id])
        XCTAssertTrue(sharedIDs.isEmpty)

        let capture = try await factory.captureReplicationHerd(original.id, shared: false)
        let graph = try XCTUnwrap(capture).graph
        XCTAssertEqual(graph.records.first { $0.identity == graph.rootIdentity }?.attributes["name"],
                       .string("Edited offline"))

        let archive = HerdBackupArchive(createdAt: .now, herds: [graph])
        let desired = try XCTUnwrap(archive.recoveryGraphs(existing: [], forceCopies: true).first)
        do {
            _ = try await factory.applyReplicationHerd(
                desired, replacing: nil, shared: false, access: access, generation: initialGeneration
            )
            XCTFail("An unauthorized replication operation must not import records.")
        } catch {
            XCTAssertEqual(error as? HerdRecordError, .invalidGraph)
        }
        XCTAssertFalse(factory.canRestoreOwnedBackup)
        do {
            _ = try await factory.restoreOwnedBackup(archive)
            XCTFail("Restore must not run while synchronization is enabled.")
        } catch HerdBackupError.pauseSynchronization {
            // Expected: the local restore path is disabled in this configuration.
        }
        let remainingIDs = try await factory.replicationHerdIDs(shared: false)
        XCTAssertEqual(remainingIDs, [original.id])
        XCTAssertEqual(try repository.fetchCurrentHerd().name, "Edited offline")
    }

    func testUnauthorizedParticipantCacheIsHiddenAndExcludedFromBackup() async throws {
        let assembly = try await makeAssembly(replication: true)
        let factory = assembly.contextFactory
        let access = try XCTUnwrap(factory.replicationAccess)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        let owned = try await repository.createOwnedHerd(named: "Owned")
        let originalData = try await factory.makeOwnedBackup()
        let original = try JSONDecoder().decode(HerdBackupArchive.self, from: originalData)
        let participant = try XCTUnwrap(original.recoveryGraphs(existing: [], forceCopies: true).first)

        // Seed an existing participant cache using the real mapper, without
        // granting or simulating CloudKit membership or remote authorization.
        let sharedIdentity = try factory.replicationStoreIdentity(shared: true)
        let context = try factory.makeWriteContext()
        let rootURI = try await context.perform {
            guard let store = context.persistentStoreCoordinator?.persistentStores.first(
                where: { $0.identifier == sharedIdentity }
            ) else { throw HerdRecordError.invalidGraph }
            try CoreDataHerdRecords.stageNew(participant, in: store, context: context)
            try context.save()
            guard let root = try CoreDataLookup().herd(id: participant.herdID, in: context) else {
                throw HerdRecordError.invalidGraph
            }
            return root.objectID.uriRepresentation()
        }

        let cachedIDs = try await factory.replicationHerdIDs(shared: true)
        XCTAssertEqual(cachedIDs, [participant.herdID])
        XCTAssertFalse(access.canRead(rootURI))
        XCTAssertThrowsError(try factory.makeReadContext(expectedHerdRoot: rootURI))
        XCTAssertThrowsError(try factory.makeWriteContext(expectedHerdRoot: rootURI))
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [owned.id])

        let backup = try await factory.makeOwnedBackup()
        XCTAssertEqual(try JSONDecoder().decode(HerdBackupArchive.self, from: backup).herds, original.herds)
    }
}
