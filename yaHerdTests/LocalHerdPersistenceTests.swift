import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class LocalHerdPersistenceTests: XCTestCase {
    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaHerd-Tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(CoreDataPersistentContainer.storeFileName)
    }

    func testOwnedHerdCreationAndBackupRestorePreserveExistingRecords() async throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let assembly = try await CoreDataPersistenceAssembly.load(storeURL: url)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        let original = try await repository.createOwnedHerd(named: " North ")
        XCTAssertEqual(original.name, "North")
        let before = try repository.fetchAccessibleHerds()
        XCTAssertEqual(before.map(\.id), [original.id])

        let data = try await assembly.contextFactory.makeOwnedBackup()
        let archive = try JSONDecoder().decode(HerdBackupArchive.self, from: data)
        XCTAssertEqual(archive.herds.map(\.herdID), [original.id])
        let restored = try await assembly.contextFactory.restoreOwnedBackup(archive)
        XCTAssertEqual(restored.restoredCount, 1)
        XCTAssertEqual(restored.recoveredCopyCount, 1)
        let after = try repository.fetchAccessibleHerds()
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first(where: { $0.id == original.id })?.summary.name, "North")
        XCTAssertEqual(after.first(where: { $0.id != original.id })?.summary.name, "North (Recovered)")

        // A fresh database must recover the same application identity without
        // requiring a migration, account binding or iCloud connection.
        let freshURL = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: freshURL.deletingLastPathComponent()) }
        let fresh = try await CoreDataPersistenceAssembly.load(storeURL: freshURL)
        let imported = try await fresh.contextFactory.restoreOwnedBackup(archive)
        XCTAssertEqual(imported.recoveredCopyCount, 0)
        let freshRepository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: fresh)
        XCTAssertEqual(try freshRepository.fetchAccessibleHerds().map(\.id), [original.id])
    }
}
