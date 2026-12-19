@preconcurrency import CoreData
import Foundation
import CloudKit
import CryptoKit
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

    private func registerTeardown(
        _ assembly: CoreDataPersistenceAssembly, storeURL: URL, removeDirectory: Bool = true
    ) {
        let factory = assembly.contextFactory
        addTeardownBlock {
            factory.beginRuntimeReload()
            guard await factory.closeForRuntimeReload() else {
                XCTFail("Could not safely detach the temporary SQLite store.")
                return
            }
            if removeDirectory {
                try FileManager.default.removeItem(at: storeURL.deletingLastPathComponent())
            }
        }
    }

    private func makeAssembly(replication: Bool = false) async throws -> CoreDataPersistenceAssembly {
        let url = try makeStoreURL()
        let assembly = try await (replication
            ? CoreDataPersistenceAssembly.loadReplication(storeURL: url)
            : CoreDataPersistenceAssembly.load(storeURL: url))
        registerTeardown(assembly, storeURL: url)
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

    func testEngineSignInMustMatchVerifiedAccount() {
        let original = CKRecord.ID(recordName: "original")
        let other = CKRecord.ID(recordName: "other")
        let digest = Data(SHA256.hash(data: Data(original.recordName.utf8)))
        XCTAssertTrue(HerdRecordTransport.matchesVerifiedSignIn(.signIn(currentUser: original), digest: digest))
        XCTAssertFalse(HerdRecordTransport.matchesVerifiedSignIn(.signIn(currentUser: other), digest: digest))
        XCTAssertFalse(HerdRecordTransport.matchesVerifiedSignIn(.signOut(previousUser: original), digest: digest))
        XCTAssertFalse(HerdRecordTransport.matchesVerifiedSignIn(.switchAccounts(previousUser: original, currentUser: other), digest: digest))
    }

    func testReplicationVerificationFailurePreservesOwnedAccessAndRejectsStaleResults() async throws {
        let assembly = try await makeAssembly(replication: true)
        let access = try XCTUnwrap(assembly.contextFactory.replicationAccess)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        let owned = try await repository.createOwnedHerd(named: "Offline")
        let originalGeneration = access.generation

        access.invalidate(generation: originalGeneration, verificationError: .differentAccount)
        XCTAssertTrue(access.activity.accountVerificationDeferred)
        XCTAssertEqual(access.activity.accountVerificationError, .differentAccount)
        XCTAssertFalse(access.activity.accessState.blocksHerdAccess)
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [owned.id])

        // An obsolete attempt must not replace a newer account event or grant access.
        access.invalidate()
        let currentGeneration = access.generation
        access.invalidate(generation: originalGeneration, verificationError: .differentAccount)
        access.report(start: Date(), owned: .complete, shared: .complete,
                      olderCloudFormatPresent: false, generation: originalGeneration)
        XCTAssertEqual(access.generation, currentGeneration)
        XCTAssertNil(access.activity.accountVerificationError)
        XCTAssertTrue(access.activity.accountVerificationDeferred)

        access.report(start: Date(), owned: .failed, shared: .failed,
                      olderCloudFormatPresent: false, generation: currentGeneration,
                      verificationError: .accountTemporarilyUnavailable)
        XCTAssertEqual(access.activity.accountVerificationError, .accountTemporarilyUnavailable)
        XCTAssertFalse(access.activity.accessState.blocksHerdAccess)
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [owned.id])
    }

    func testStalledTransferReportsServiceIssueWithoutBlockingOwnedRecords() async throws {
        let assembly = try await makeAssembly(replication: true)
        let access = try XCTUnwrap(assembly.contextFactory.replicationAccess)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        let owned = try await repository.createOwnedHerd(named: "Offline")
        let generation = access.generation

        access.report(start: Date(), owned: .failed, shared: .waiting,
                      olderCloudFormatPresent: false, generation: generation, ownedIssue: .service)
        XCTAssertEqual(access.activity.owned?.importing?.issue, .service)
        XCTAssertEqual(access.activity.shared?.importing?.state, .waiting)
        XCTAssertEqual(access.activity.accessState, .failed)
        XCTAssertFalse(access.activity.accessState.blocksHerdAccess)
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [owned.id])

        access.invalidate()
        access.report(start: Date(), owned: .failed, shared: .failed,
                      olderCloudFormatPresent: false, generation: access.generation)
        XCTAssertNil(access.activity.owned?.importing?.issue)
        XCTAssertTrue(access.activity.accountVerificationDeferred)
    }

    func testCompletedSharedRemovalIsNotOutstandingButOwnedRemovalRequiresRecovery() {
        let digest = Data(repeating: 1, count: 32)
        let shared = HerdTransferScope(accountDigest: digest, environment: "Development",
                                       storeIdentity: "participant", shared: true)
        let owned = HerdTransferScope(accountDigest: digest, environment: "Development",
                                      storeIdentity: "owner", shared: false)
        XCTAssertFalse(shared.tracksOutstandingZone(removed: true, permanentlyDeleted: false))
        XCTAssertTrue(shared.tracksOutstandingZone(removed: false, permanentlyDeleted: false))
        XCTAssertTrue(owned.tracksOutstandingZone(removed: true, permanentlyDeleted: false))
        XCTAssertFalse(owned.tracksOutstandingZone(removed: true, permanentlyDeleted: true))
    }

    func testSynchronizationActivityTracksAttemptsAndPreservesPreviousSuccess() async throws {
        let assembly = try await makeAssembly(replication: true)
        let access = try XCTUnwrap(assembly.contextFactory.replicationAccess)
        let generation = access.generation
        let start = Date()
        access.beginSynchronization(start: start, generation: generation)
        XCTAssertEqual(access.activity.synchronizationStarted, start)

        access.report(start: start, owned: .complete, shared: .complete,
                      olderCloudFormatPresent: false, generation: generation)
        XCTAssertNil(access.activity.synchronizationStarted)
        let success = try XCTUnwrap(access.activity.owned?.importing?.lastSuccessfulCompletion)
        // An unverified fixture must not publish an account-wide success timestamp.
        XCTAssertNil(access.activity.lastSuccessfulSynchronization)

        access.beginSynchronization(start: Date(), generation: generation)
        access.report(start: Date(), owned: .failed, shared: .waiting,
                      olderCloudFormatPresent: false, generation: generation, ownedIssue: .network)
        XCTAssertNil(access.activity.synchronizationStarted)
        XCTAssertEqual(access.activity.owned?.importing?.lastSuccessfulCompletion, success)
        XCTAssertEqual(access.activity.owned?.importing?.consecutiveFailures, 1)

        access.beginSynchronization(start: Date(), generation: generation)
        access.invalidate()
        let newGeneration = access.generation
        let newStart = Date()
        access.beginSynchronization(start: newStart, generation: newGeneration)
        access.endSynchronization(generation: generation)
        XCTAssertEqual(access.activity.synchronizationStarted, newStart)
        access.endSynchronization(generation: newGeneration)
        XCTAssertNil(access.activity.synchronizationStarted)
    }

    func testStorageStatusDistinguishesActivePendingFailedAndCompletedSync() {
        let start = Date(timeIntervalSince1970: 100)
        let outcome = CloudStoreActivity.Outcome(startDate: start, endDate: start.addingTimeInterval(1), state: .complete)
        var cloud = CloudStorageActivity(accessState: .complete,
            owned: CloudStoreActivity(importing: outcome), shared: CloudStoreActivity(importing: outcome),
            olderCloudFormatPresent: true)
        func status(_ cloud: CloudStorageActivity, saved: Date? = nil) -> StorageStatusPresentation {
            StorageStatusPresentation.resolve(
                activity: .init(lastLocalSave: saved, cloud: cloud),
                isRecovery: false, inventory: nil, startupStatus: nil, isPaused: false
            )
        }
        XCTAssertEqual(status(cloud).title, "Up to date")
        XCTAssertNil(status(cloud).retryTitle)
        XCTAssertEqual(status(cloud, saved: start.addingTimeInterval(2)).title, "Synchronization pending")
        XCTAssertNotNil(status(cloud, saved: start.addingTimeInterval(2)).retryTitle)

        cloud.synchronizationStarted = start
        XCTAssertEqual(status(cloud).title, "Synchronizing")
        XCTAssertNil(status(cloud).retryTitle)
        cloud.synchronizationStarted = nil
        var pending = CloudStorageActivity(accessState: .waiting, owned: nil, shared: nil)
        XCTAssertEqual(status(pending).title, "Synchronization pending")
        pending.accountVerificationDeferred = true
        XCTAssertEqual(status(pending).retryTitle, "Retry iCloud Connection")
        pending.synchronizationStarted = start
        XCTAssertEqual(status(pending).title, "Connecting to iCloud")
        XCTAssertNil(status(pending).retryTitle)

        let failure = CloudStoreActivity.Outcome(startDate: start, endDate: start, state: .failed, issue: .storageQuota)
        var failed = CloudStorageActivity(accessState: .failed, owned: CloudStoreActivity(importing: failure), shared: nil)
        XCTAssertEqual(status(failed).title, "iCloud storage full")
        XCTAssertEqual(status(failed).retryTitle, "Retry Synchronization")
        failed.synchronizationStarted = start.addingTimeInterval(1)
        XCTAssertEqual(status(failed).title, "Retrying synchronization")
        XCTAssertTrue(status(failed).requiresAttention)
        XCTAssertNil(status(failed).retryTitle)
        XCTAssertEqual(CloudStoreActivity.Issue.classify(NSError(domain: CKErrorDomain, code: CKError.Code.networkUnavailable.rawValue)), .network)
    }

    func testPastureWritesEnforceInputRulesAndPreserveExpectedState() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let repository = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let baseline = PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        let pasture = try repository.create(input: baseline)

        let invalid: [(PastureInput, PastureValidationError)] = [
            (.init(name: " \n ", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil), .emptyName),
            (.init(name: "East", acreage: 0, usableAcreage: nil, targetAcresPerHead: nil), .invalidAcreage),
            (.init(name: "East", acreage: .infinity, usableAcreage: nil, targetAcresPerHead: nil), .invalidAcreage),
            (.init(name: "East", acreage: 20, usableAcreage: .nan, targetAcresPerHead: nil), .invalidUsableAcreage),
            (.init(name: "East", acreage: 20, usableAcreage: 21, targetAcresPerHead: nil), .usableAcreageExceedsAcreage),
            (.init(name: "East", acreage: 20, usableAcreage: 10, targetAcresPerHead: -1), .invalidTargetAcresPerHead),
            (.init(name: "East", acreage: 20, usableAcreage: 10, targetAcresPerHead: .infinity), .invalidTargetAcresPerHead)
        ]
        for (input, expectedError) in invalid {
            XCTAssertThrowsError(try repository.create(input: input)) { error in
                XCTAssertEqual(error as? PastureValidationError, expectedError)
            }
            XCTAssertThrowsError(try repository.update(id: pasture.id, input: input, expected: baseline)) { error in
                XCTAssertEqual(error as? PastureValidationError, expectedError)
            }
        }
        XCTAssertEqual(try repository.fetchPastureDetail(id: pasture.id), pasture)
        XCTAssertEqual(try repository.fetchPastures().count, 1)
        XCTAssertThrowsError(try repository.create(input: .init(name: " west ", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))) { error in
            XCTAssertEqual(error as? PastureValidationError, .duplicateName("west"))
        }

        let east = try repository.create(input: .init(name: " East ", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        XCTAssertEqual(east.name, "East")
        var edited = baseline
        edited.name = " east "
        XCTAssertThrowsError(try repository.update(id: pasture.id, input: edited, expected: baseline)) { error in
            XCTAssertEqual(error as? PastureValidationError, .duplicateName("east"))
        }
        edited.name = " West 2 "
        let updated = try repository.update(id: pasture.id, input: edited, expected: baseline)
        XCTAssertEqual(updated.name, "West 2")
        XCTAssertThrowsError(try repository.update(id: pasture.id, input: baseline, expected: baseline)) { error in
            XCTAssertTrue(error is StalePastureEditError)
        }
        XCTAssertEqual(try repository.fetchPastureDetail(id: pasture.id), updated)
    }

    func testPastureGroupWritesEnforceInputRulesAndPreserveExpectedState() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let repository = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let baseline = PastureGroupInput(name: "North", grazeDays: 7, restDays: 21)
        let group = try repository.createGroup(input: baseline)

        let invalid: [(PastureGroupInput, PastureValidationError)] = [
            (.init(name: " \t ", grazeDays: 7, restDays: 21), .emptyName),
            (.init(name: "South", grazeDays: 0, restDays: 21), .invalidGrazeDays),
            (.init(name: "South", grazeDays: 31, restDays: 21), .invalidGrazeDays),
            (.init(name: "South", grazeDays: 7, restDays: 6), .invalidRestDays),
            (.init(name: "South", grazeDays: 7, restDays: 91), .invalidRestDays)
        ]
        for (input, expectedError) in invalid {
            XCTAssertThrowsError(try repository.createGroup(input: input)) { error in
                XCTAssertEqual(error as? PastureValidationError, expectedError)
            }
            XCTAssertThrowsError(try repository.updateGroup(id: group.id, input: input, expected: baseline)) { error in
                XCTAssertEqual(error as? PastureValidationError, expectedError)
            }
        }
        XCTAssertEqual(try repository.fetchPastureGroupDetail(id: group.id), group)
        XCTAssertEqual(try repository.fetchPastureGroups().count, 1)
        XCTAssertThrowsError(try repository.createGroup(input: .init(name: " north ", grazeDays: 7, restDays: 21))) { error in
            XCTAssertEqual(error as? PastureValidationError, .duplicateName("north"))
        }

        let south = try repository.createGroup(input: .init(name: " South ", grazeDays: 1, restDays: 90))
        XCTAssertEqual(south.name, "South")
        var edited = baseline
        edited.name = " south "
        XCTAssertThrowsError(try repository.updateGroup(id: group.id, input: edited, expected: baseline)) { error in
            XCTAssertEqual(error as? PastureValidationError, .duplicateName("south"))
        }
        edited.name = " North 2 "
        let updated = try repository.updateGroup(id: group.id, input: edited, expected: baseline)
        XCTAssertEqual(updated.name, "North 2")
        XCTAssertThrowsError(try repository.updateGroup(id: group.id, input: baseline, expected: baseline)) { error in
            XCTAssertTrue(error is StalePastureEditError)
        }
        XCTAssertEqual(try repository.fetchPastureGroupDetail(id: group.id), updated)
    }

    func testPastureReorderRejectsInvalidIDsAndPreservesRemainingOrder() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let repository = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let west = try repository.create(input: .init(name: "West", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        let east = try repository.create(input: .init(name: "East", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        let south = try repository.create(input: .init(name: "South", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        let before = try repository.fetchPastures()
        XCTAssertEqual(before.map(\.id), [west.id, east.id, south.id])

        XCTAssertThrowsError(try repository.reorder(ids: [east.id, east.id])) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .duplicatePastureIDs)
        }
        let missingID = UUID()
        XCTAssertThrowsError(try repository.reorder(ids: [south.id, missingID])) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .pastureIDsNotFound([missingID]))
        }
        try repository.reorder(ids: [])
        XCTAssertEqual(try repository.fetchPastures(), before)

        try repository.reorder(ids: [south.id])
        let after = try repository.fetchPastures()
        XCTAssertEqual(after.map(\.id), [south.id, west.id, east.id])
        XCTAssertEqual(after.map(\.sortOrder), [0, 1, 2])
    }

    func testPastureGroupCommandsValidateOwnershipAndPreservePasturesWhenDeletingGroups() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let firstHerd = try await herds.createOwnedHerd(named: "First")
        let secondHerd = try await herds.createOwnedHerd(named: "Second")
        let repository = CoreDataPastureRepository(selection: selection, assembly: assembly)
        try selection.selectAccessibleHerd(secondHerd.id, from: herds.fetchAccessibleHerds())
        let foreignPasture = try repository.create(input: .init(name: "Foreign", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        let foreignGroup = try repository.createGroup(input: .init(name: "Foreign", grazeDays: 7, restDays: 21))
        try repository.assignPasture(id: foreignPasture.id, toGroupID: foreignGroup.id)

        try selection.selectAccessibleHerd(firstHerd.id, from: herds.fetchAccessibleHerds())
        let pasture = try repository.create(input: .init(name: "West", acreage: nil, usableAcreage: nil, targetAcresPerHead: nil))
        let first = try repository.createGroup(input: .init(name: "North", grazeDays: 7, restDays: 21))
        let second = try repository.createGroup(input: .init(name: "South", grazeDays: 5, restDays: 15))
        try repository.assignPasture(id: pasture.id, toGroupID: first.id)

        XCTAssertThrowsError(try repository.assignPasture(id: pasture.id, toGroupID: foreignGroup.id)) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .pastureGroupIDsNotFound([foreignGroup.id]))
        }
        XCTAssertThrowsError(try repository.assignPasture(id: foreignPasture.id, toGroupID: first.id)) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .pastureIDsNotFound([foreignPasture.id]))
        }
        XCTAssertThrowsError(try repository.deleteGroups(ids: [first.id, first.id])) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .duplicatePastureGroupIDs)
        }
        XCTAssertThrowsError(try repository.deleteGroups(ids: [first.id, foreignGroup.id])) { error in
            XCTAssertEqual(error as? PastureRepositoryError, .pastureGroupIDsNotFound([foreignGroup.id]))
        }
        try repository.deleteGroups(ids: [])
        XCTAssertEqual(try repository.fetchPastureDetail(id: pasture.id)?.groupID, first.id)
        XCTAssertEqual(try repository.fetchPastureGroups().count, 2)

        try repository.assignPasture(id: pasture.id, toGroupID: second.id)
        XCTAssertEqual(try repository.fetchPastureDetail(id: pasture.id)?.groupID, second.id)
        try repository.assignPasture(id: pasture.id, toGroupID: nil)
        XCTAssertNil(try repository.fetchPastureDetail(id: pasture.id)?.groupID)
        try repository.assignPasture(id: pasture.id, toGroupID: second.id)
        try repository.deleteGroups(ids: [first.id, second.id])
        XCTAssertTrue(try repository.fetchPastureGroups().isEmpty)
        let retained = try XCTUnwrap(repository.fetchPastureDetail(id: pasture.id))
        XCTAssertNil(retained.groupID)
        XCTAssertEqual(retained.name, pasture.name)

        try selection.selectAccessibleHerd(secondHerd.id, from: herds.fetchAccessibleHerds())
        XCTAssertEqual(try repository.fetchPastureDetail(id: foreignPasture.id)?.groupID, foreignGroup.id)
        XCTAssertEqual(try repository.fetchPastureGroups().map(\.id), [foreignGroup.id])
    }

    func testPregnancyChecksPersistChronologicalHistoryAndSireLink() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let creator = CreateInlineAnimalUseCase(repository: animals)
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let cow = try creator.execute(
            name: "Cow", tagNumber: "", tagColorID: nil, sex: .female, birthDate: birth,
            pastureID: pasture.id, sireID: nil, damID: nil
        )
        let bull = try creator.execute(
            name: "Bull", tagNumber: "", tagColorID: nil, sex: .male, birthDate: birth,
            pastureID: pasture.id, sireID: nil, damID: nil
        )
        let model = PregnancyCheckAddViewModel()
        let checkDate = Date(timeIntervalSince1970: 1_710_000_000)
        let dueDate = Date(timeIntervalSince1970: 1_730_000_000)
        model.date = checkDate
        model.result = .pregnant
        model.technician = "Veterinarian"
        model.estimatedDaysText = "45"
        model.dueDate = dueDate
        model.selectedSire = try XCTUnwrap(animals.fetchParentOptions(excluding: cow.id).first { $0.id == bull.id })
        XCTAssertTrue(model.save(animalID: cow.id, using: animals))

        func summary() throws -> AnimalSummary {
            try XCTUnwrap(animals.fetchAnimals().first { $0.id == cow.id })
        }

        let pregnant = try summary()
        XCTAssertEqual(pregnant.lastPregnancyCheckDate, checkDate)
        XCTAssertEqual(pregnant.lastPregnancyStatus, .pregnant)
        XCTAssertEqual(pregnant.expectedCalvingDate, dueDate)
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try animals.addPregnancyCheck(animalID: cow.id, input: .init(
            date: older, result: .unknown, technician: nil, estimatedDaysPregnant: nil,
            dueDate: nil, sireAnimalID: nil
        ))
        XCTAssertEqual(try summary(), pregnant)

        let latest = Date(timeIntervalSince1970: 1_720_000_000)
        _ = try animals.addPregnancyCheck(animalID: cow.id, input: .init(
            date: latest, result: .open, technician: nil, estimatedDaysPregnant: nil,
            dueDate: nil, sireAnimalID: nil
        ))
        let open = try summary()
        XCTAssertEqual(open.lastPregnancyCheckDate, latest)
        XCTAssertEqual(open.lastPregnancyStatus, .open)
        XCTAssertNil(open.expectedCalvingDate)
        let events = try animals.fetchTimeline(id: cow.id).filter { $0.type == .pregnancy }
        XCTAssertEqual(events.map(\.date), [latest, checkDate, older])
        XCTAssertEqual(events.map(\.title), ["Pregnancy Check: Open", "Pregnancy Check: Pregnant", "Pregnancy Check: Unknown"])
        XCTAssertEqual(events.first { $0.date == checkDate }?.details, "Veterinarian")
        XCTAssertEqual(Set(events.map(\.id)).count, 3)

        let capture = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        let graph = try XCTUnwrap(capture).graph
        let checks = graph.records.filter { $0.identity.entity == "PregnancyCheck" }
        XCTAssertEqual(checks.count, 3)
        let record = try XCTUnwrap(checks.first { $0.attributes["date"] == .date(checkDate) })
        XCTAssertEqual(record.attributes["resultRawValue"], .string("pregnant"))
        XCTAssertEqual(record.attributes["estimatedDaysPregnant"], .integer(45))
        XCTAssertEqual(record.attributes["dueDate"], .date(dueDate))
        XCTAssertEqual(record.links["animal"], .record(.init(entity: "Animal", id: cow.id)))
        XCTAssertEqual(record.links["sire"], .record(.init(entity: "Animal", id: bull.id)))
        XCTAssertEqual(record.links["workingSession"], .null)

        let missingSire = UUID()
        XCTAssertThrowsError(try animals.addPregnancyCheck(animalID: cow.id, input: .init(
            date: latest.addingTimeInterval(86_400), result: .pregnant, technician: nil,
            estimatedDaysPregnant: nil, dueDate: nil, sireAnimalID: missingSire
        ))) { error in
            XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .parentNotFound(missingSire))
        }
        let after = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertEqual(after?.graph, graph)
        XCTAssertEqual(try animals.fetchTimeline(id: cow.id).filter { $0.type == .pregnancy }, events)
        XCTAssertEqual(try summary(), open)
    }

    func testOffspringCreationInfersOnlyEligibleSireAndRetainsParentage() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let creator = CreateInlineAnimalUseCase(repository: animals)
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        func createParent(_ name: String, sex: Sex) throws -> AnimalDetailSnapshot {
            try creator.execute(
                name: name, tagNumber: "", tagColorID: nil, sex: sex, birthDate: birth,
                pastureID: pasture.id, sireID: nil, damID: nil
            )
        }
        let dam = try createParent("Dam", sex: .female)
        let firstBull = try createParent("First bull", sex: .male)
        let calfBirth = Date(timeIntervalSince1970: 1_750_000_000)
        func createCalf(_ name: String, sire: UUID? = nil) throws -> AnimalDetailSnapshot {
            try creator.execute(
                name: name, tagNumber: "", tagColorID: nil, sex: .female, birthDate: calfBirth,
                pastureID: pasture.id, sireID: sire, damID: dam.id
            )
        }

        let draft = try XCTUnwrap(animals.fetchOffspringDraftSeed(forDamID: dam.id))
        XCTAssertEqual(draft.damID, dam.id)
        XCTAssertEqual(draft.pastureID, pasture.id)
        XCTAssertEqual(draft.inferredSireID, firstBull.id)
        let inferred = try createCalf("Inferred")
        XCTAssertEqual(inferred.damID, dam.id)
        XCTAssertEqual(inferred.sireID, firstBull.id)

        let secondBull = try createParent("Second bull", sex: .male)
        let ambiguousDraft = try XCTUnwrap(animals.fetchOffspringDraftSeed(forDamID: dam.id))
        XCTAssertNil(ambiguousDraft.inferredSireID)
        let ambiguous = try createCalf("Uncertain")
        XCTAssertNil(ambiguous.sireID)
        let explicit = try createCalf("Explicit", sire: secondBull.id)
        XCTAssertEqual(explicit.sireID, secondBull.id)

        _ = try animals.addHealthRecord(animalID: secondBull.id, input: .init(
            date: Date(timeIntervalSince1970: 1_740_000_000), treatment: "Castration", notes: nil
        ))
        XCTAssertEqual(try animals.fetchAnimalDetail(id: secondBull.id)?.animalType, .steer)
        let revisedDraft = try XCTUnwrap(animals.fetchOffspringDraftSeed(forDamID: dam.id))
        XCTAssertEqual(revisedDraft.inferredSireID, firstBull.id)
        let afterTreatment = try createCalf("After treatment")
        XCTAssertEqual(afterTreatment.sireID, firstBull.id)

        try animals.archive(ids: [firstBull.id])
        let noEligibleSire = try XCTUnwrap(animals.fetchOffspringDraftSeed(forDamID: dam.id))
        XCTAssertNil(noEligibleSire.inferredSireID)
        let savedDam = try XCTUnwrap(animals.fetchAnimalDetail(id: dam.id))
        XCTAssertEqual(savedDam.maternalOffspringCountIncludingArchived, 4)
        XCTAssertEqual(Set(savedDam.maternalOffspring.map(\.id)), [inferred.id, ambiguous.id, explicit.id, afterTreatment.id])
        XCTAssertEqual(try animals.fetchAnimalDetail(id: inferred.id)?.sireID, firstBull.id)
        XCTAssertEqual(try animals.fetchAnimalDetail(id: explicit.id)?.sireID, secondBull.id)
        XCTAssertNil(try animals.fetchAnimalDetail(id: ambiguous.id)?.sireID)
        XCTAssertEqual(try animals.fetchAnimalDetail(id: afterTreatment.id)?.sireID, firstBull.id)
    }

    func testHealthRecordCommandsRejectBlankTreatmentBeforePersisting() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        _ = try await animals.createAnimal(.init(
            animalID: id,
            attributes: attributes(name: "Cow", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                   pastureID: pasture.id),
            tags: []
        ))

        let model = HealthRecordAddViewModel()
        model.date = Date(timeIntervalSince1970: 1_710_000_000)
        for treatment in ["", " \t ", "\n", "\r\n"] {
            XCTAssertThrowsError(try animals.addHealthRecord(
                animalID: id, input: .init(date: model.date, treatment: treatment, notes: nil)
            )) { error in
                XCTAssertEqual(error.localizedDescription, "Treatment description is required.")
            }
            model.treatment = treatment
            XCTAssertFalse(model.save(animalID: id, using: animals))
        }
        XCTAssertTrue(try animals.fetchTimeline(id: id).filter { $0.type == .health }.isEmpty)

        model.treatment = "Vaccination"
        model.notes = " \n "
        XCTAssertTrue(model.save(animalID: id, using: animals))
        let events = try animals.fetchTimeline(id: id).filter { $0.type == .health }
        XCTAssertEqual(events.count, 1)
    }

    func testDeleteOwnedLocalHerdRemovesGraphAndPreservesOtherHerd() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let directory = HerdDirectoryController(repository: repository, selection: selection)
        let deleted = try await directory.createOwnedHerd(named: "Delete")
        let retained = try await directory.createOwnedHerd(named: "Retain")
        let target = try XCTUnwrap(directory.herds.first { $0.id == deleted.id })
        let other = try XCTUnwrap(directory.herds.first { $0.id == retained.id })
        try directory.selectHerd(id: deleted.id)
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let pasture = try pastures.create(input: .init(
            name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2
        ))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let damID = UUID()
        let calfID = UUID()
        _ = try await animals.createAnimal(.init(
            animalID: damID,
            attributes: attributes(name: "Dam", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                   pastureID: pasture.id), tags: []
        ))
        _ = try await animals.createAnimal(.init(
            animalID: calfID,
            attributes: attributes(name: "Calf", birthDate: Date(timeIntervalSince1970: 1_700_000_000),
                                   pastureID: pasture.id, damID: damID), tags: []
        ))
        _ = try animals.addHealthRecord(animalID: calfID, input: .init(
            date: Date(timeIntervalSince1970: 1_710_000_000), treatment: "Vaccination", notes: "Recorded history"
        ))
        let factory = assembly.contextFactory
        let beforeDeleted = try await factory.captureReplicationHerd(deleted.id, shared: false)
        let beforeRetained = try await factory.captureReplicationHerd(retained.id, shared: false)
        XCTAssertNotNil(beforeDeleted)
        XCTAssertNotNil(beforeRetained)
        do {
            try await repository.deleteOwnedHerd(id: deleted.id, expectedRoot: other.rootIdentity)
            XCTFail("A mismatched root must not authorize deletion.")
        } catch {
            XCTAssertEqual(error as? HerdRepositoryError, .deletionNotAuthorized)
        }
        let navigation = AppNavigationState()
        navigation.resetForHerdChange(to: deleted.id, rootIdentity: target.rootIdentity)
        navigation.selectedTab = .herd
        navigation.herdRouter.openAnimal(calfID)
        navigation.herdRouter.searchText = "old herd"
        navigation.herdRouter.searchPath = [.pasture(pasture.id)]
        navigation.present(.settings)
        navigation.isHerdDirectoryVisible = true

        let revision = selection.selectionRevision
        try await directory.deleteOwnedHerd(expectedRoot: target)
        XCTAssertEqual(directory.herds.map(\.id), [retained.id])
        XCTAssertEqual(selection.currentHerdID, retained.id)
        XCTAssertEqual(selection.selectedRootIdentity, other.rootIdentity)
        XCTAssertNotEqual(selection.selectionRevision, revision)
        XCTAssertEqual(directory.deletionSelectionRevision, selection.selectionRevision)
        navigation.resetForHerdChange(
            to: selection.currentHerdID, rootIdentity: selection.selectedRootIdentity,
            force: true, allowHerdDirectoryToRemainOpen: true
        )
        XCTAssertEqual(navigation.presentedSheet, .settings)
        XCTAssertEqual(navigation.selectedTab, .home)
        XCTAssertTrue(navigation.herdRouter.path.isEmpty)
        XCTAssertTrue(navigation.herdRouter.searchPath.isEmpty)
        XCTAssertTrue(navigation.herdRouter.searchText.isEmpty)
        let afterDeleted = try await factory.captureReplicationHerd(deleted.id, shared: false)
        let afterRetained = try await factory.captureReplicationHerd(retained.id, shared: false)
        XCTAssertNil(afterDeleted)
        XCTAssertEqual(afterRetained?.graph, beforeRetained?.graph)

        let context = try factory.makeReadContext()
        let counts = try await context.perform {
            let entities = context.persistentStoreCoordinator?.managedObjectModel.entities ?? []
            return try Dictionary(uniqueKeysWithValues: entities.compactMap { entity -> (String, Int)? in
                guard let name = entity.name, name == CDHerd.coreDataEntityName ||
                      entity.relationshipsByName["herd"] != nil else { return nil }
                return (name, try context.count(for: NSFetchRequest<NSFetchRequestResult>(entityName: name)))
            })
        }
        XCTAssertEqual(counts[CDHerd.coreDataEntityName], 1)
        XCTAssertEqual(counts[CDAnimal.coreDataEntityName], 0)
        XCTAssertEqual(counts[CDPasture.coreDataEntityName], 0)
        XCTAssertEqual(counts[CDHealthRecord.coreDataEntityName], 0)

        try await directory.deleteOwnedHerd(expectedRoot: other)
        XCTAssertTrue(directory.herds.isEmpty)
        XCTAssertNil(selection.currentHerdID)
        XCTAssertTrue(directory.canCreateHerd)
        XCTAssertEqual(directory.deletionSelectionRevision, selection.selectionRevision)
        navigation.resetForHerdChange(
            to: selection.currentHerdID, rootIdentity: selection.selectedRootIdentity,
            force: true, allowHerdDirectoryToRemainOpen: true
        )
        XCTAssertEqual(navigation.presentedSheet, .settings)
        XCTAssertTrue(try repository.fetchAccessibleHerds().isEmpty)
    }

    func testDeletionFallbackSkipsHerdThatFailsReadiness() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        var unreadyID: UUID?
        let directory = HerdDirectoryController(
            repository: repository, selection: selection,
            validateReadiness: { herd in
                if herd.id == unreadyID { throw HerdRepositoryError.missingHerd }
            }
        )
        let deleted = try await directory.createOwnedHerd(named: "Delete")
        _ = try await directory.createOwnedHerd(named: "First")
        _ = try await directory.createOwnedHerd(named: "Second")
        let target = try XCTUnwrap(directory.herds.first { $0.id == deleted.id })
        let remaining = directory.herds.filter { $0.id != deleted.id }
        XCTAssertEqual(remaining.count, 2)
        unreadyID = try XCTUnwrap(remaining.first).id
        let ready = try XCTUnwrap(remaining.last)
        try directory.selectHerd(id: deleted.id)

        try await directory.deleteOwnedHerd(expectedRoot: target)

        XCTAssertEqual(selection.currentHerdID, ready.id)
        XCTAssertEqual(selection.selectedRootIdentity, ready.rootIdentity)
        XCTAssertEqual(directory.herds, remaining)
    }

    func testHerdDirectoryPreservationDoesNotKeepOtherPresentations() {
        let navigation = AppNavigationState()
        navigation.present(.settings)
        navigation.isHerdDirectoryVisible = true
        // Ordinary selection changes, storage restarts and blocked accounts
        // do not request the deletion-specific presentation exception.
        navigation.resetForHerdChange(to: nil, force: true)
        XCTAssertNil(navigation.presentedSheet)

        navigation.isHerdDirectoryVisible = false
        navigation.present(.settings)
        navigation.resetForHerdChange(to: nil, force: true, allowHerdDirectoryToRemainOpen: true)
        XCTAssertNil(navigation.presentedSheet)

        navigation.present(.addAnimal)
        navigation.resetForHerdChange(to: nil, force: true, allowHerdDirectoryToRemainOpen: true)
        XCTAssertNil(navigation.presentedSheet)

        navigation.startWorkingSession()
        navigation.resetForHerdChange(to: nil, force: true, allowHerdDirectoryToRemainOpen: true)
        XCTAssertNil(navigation.fullScreenWorkflow)
        XCTAssertNil(navigation.workflowRouter.route)
    }

    func testDeletionRecoveryCannotRunWithoutVerifiedAccount() async throws {
        let assembly = try await makeAssembly(replication: true)
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await repository.createOwnedHerd(named: "Keep")
        let access = try XCTUnwrap(assembly.contextFactory.replicationAccess)
        XCTAssertFalse(access.isAuthorized(access.generation))
        do {
            try await assembly.contextFactory.deleteOwnedHerdRecords(
                id: herd.id, root: nil, access: access, generation: access.generation
            )
            XCTFail("Recovery must require account authorization.")
        } catch {
            XCTAssertEqual(error as? HerdRepositoryError, .accountUnavailable)
        }
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [herd.id])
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

    func testOwnedRecordsSurviveCloseAndReopenWithReplicationEnabled() async throws {
        let url = try makeStoreURL()
        let initial = try await CoreDataPersistenceAssembly.loadReplication(storeURL: url)
        registerTeardown(initial, storeURL: url, removeDirectory: false)
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: initial)
        let herd = try await repository.createOwnedHerd(named: "Before restart")
        try selection.selectAccessibleHerd(herd.id, from: repository.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: initial).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animalID = UUID()
        let animals = CoreDataAnimalRepository(selection: selection, assembly: initial)
        _ = try await animals.createAnimal(.init(
            animalID: animalID,
            attributes: attributes(name: "Cow", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                   pastureID: pasture.id),
            tags: []
        ))
        let before = try await initial.contextFactory.makeOwnedBackup()
        let initialArchive = try JSONDecoder().decode(HerdBackupArchive.self, from: before)
        initial.contextFactory.beginRuntimeReload()
        let closed = await initial.contextFactory.closeForRuntimeReload()
        guard closed else {
            XCTFail("The original store could not be retired.")
            return
        }
        XCTAssertThrowsError(try initial.contextFactory.makeWriteContext())

        let reopened = try await CoreDataPersistenceAssembly.loadReplication(storeURL: url)
        registerTeardown(reopened, storeURL: url)
        let after = try await reopened.contextFactory.makeOwnedBackup()
        XCTAssertEqual(try JSONDecoder().decode(HerdBackupArchive.self, from: after).herds, initialArchive.herds)
        let newSelection = AppCurrentHerdSelection()
        let newRepository = CoreDataHerdRepository(selection: newSelection, assembly: reopened)
        let available = try newRepository.fetchAccessibleHerds()
        XCTAssertEqual(available.map(\.id), [herd.id])
        try newSelection.selectAccessibleHerd(herd.id, from: available)
        let detail = try XCTUnwrap(
            CoreDataAnimalRepository(selection: newSelection, assembly: reopened).fetchAnimalDetail(id: animalID)
        )
        XCTAssertEqual(detail.pastureID, pasture.id)
        let access = try XCTUnwrap(reopened.contextFactory.replicationAccess)
        XCTAssertFalse(access.isAuthorized(access.generation))
        _ = try await newRepository.renameCurrentHerd(to: "After restart")
        XCTAssertEqual(try newRepository.fetchCurrentHerd().name, "After restart")
    }

    func testStaleReplicationGraphCannotOverwriteCommittedLocalEdit() async throws {
        let assembly = try await makeAssembly()
        let factory = assembly.contextFactory
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await repository.createOwnedHerd(named: "Original")
        try selection.selectAccessibleHerd(herd.id, from: repository.fetchAccessibleHerds())
        let originalCapture = try await factory.captureReplicationHerd(herd.id, shared: false)
        let baseline = try XCTUnwrap(originalCapture).graph
        let desired = HerdRecordGraph.canonical(herdID: herd.id, records: baseline.records.map { record in
            var attributes = record.attributes
            if record.identity == baseline.rootIdentity { attributes["name"] = .string("Remote") }
            return HerdRecord(identity: record.identity, attributes: attributes, links: record.links)
        })

        _ = try await repository.renameCurrentHerd(to: "New local edit")
        let updatedCapture = try await factory.captureReplicationHerd(herd.id, shared: false)
        let updated = try XCTUnwrap(updatedCapture).graph
        let context = try factory.makeWriteContext()
        // Exercise the real staging boundary independently of CloudKit authorization.
        try await context.perform {
            guard let root = try CoreDataLookup().herd(id: herd.id, in: context) else {
                throw HerdRecordError.invalidGraph
            }
            XCTAssertThrowsError(try CoreDataHerdRecords.stage(
                desired, replacing: baseline, root: root, in: context
            )) { error in
                XCTAssertEqual(error as? HerdRecordError, .staleLocalGraph)
            }
            XCTAssertFalse(context.hasChanges)
        }
        let after = try await factory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertEqual(after?.graph, updated)
        XCTAssertEqual(try repository.fetchCurrentHerd().name, "New local edit")
    }

    func testMalformedAccountBindingBlocksStorageAttachmentWithoutChangingFiles() async throws {
        let url = try makeStoreURL()
        let initial = try await CoreDataPersistenceAssembly.load(storeURL: url)
        registerTeardown(initial, storeURL: url)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: initial)
        _ = try await repository.createOwnedHerd(named: "Preserved")
        initial.contextFactory.beginRuntimeReload()
        let closed = await initial.contextFactory.closeForRuntimeReload()
        guard closed else {
            XCTFail("The original store could not be retired.")
            return
        }
        let bindingURL = url.deletingLastPathComponent().appendingPathComponent("yaHerd-cloud-account.v1")
        let storeBytes = try Data(contentsOf: url)
        let malformed = Data("invalid binding".utf8)
        try malformed.write(to: bindingURL)

        XCTAssertTrue(CloudKitStoreAccountBinding.hasAccountBinding(at: url))
        XCTAssertNil(CloudKitStoreAccountBinding.boundAccountDigest(at: url))
        XCTAssertThrowsError(try CloudKitStoreAccountBinding.validateOwnedLocalStore(at: url)) { error in
            XCTAssertEqual(error as? CloudKitStoreAccessError, .bindingUnavailable)
        }
        do {
            _ = try await CoreDataPersistenceAssembly.loadReplication(storeURL: url)
            XCTFail("Replication must not attach a malformed binding.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .bindingUnavailable)
        }
        do {
            _ = try await CoreDataPersistenceAssembly.loadPausedCloudKit(storeURL: url)
            XCTFail("Paused CloudKit must not attach a malformed binding.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .bindingUnavailable)
        }
        do {
            _ = try await CoreDataPersistenceAssembly.load(storeURL: url)
            XCTFail("Local-only mode must not bypass an existing binding.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .mirroredStoreRequiresCloudKit)
        }
        XCTAssertEqual(try Data(contentsOf: bindingURL), malformed)
        XCTAssertEqual(try Data(contentsOf: url), storeBytes)
    }

    func testUnboundSharedStoreArtifactPreventsLocalAndReplicationAttachment() async throws {
        let url = try makeStoreURL()
        let directory = url.deletingLastPathComponent()
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let sharedURL = directory.appendingPathComponent(CoreDataPersistentContainer.sharedStoreFileName)
        let artifact = URL(fileURLWithPath: sharedURL.path + "-wal")
        let bytes = Data("retained shared store artifact".utf8)
        try bytes.write(to: artifact)

        XCTAssertTrue(CloudKitStoreAccountBinding.hasStoreArtifacts(at: sharedURL))
        XCTAssertTrue(CloudKitStoreAccountBinding.mayContainCloudRecords(at: url))
        XCTAssertFalse(CloudKitStoreAccountBinding.hasAccountBinding(at: url))
        do {
            _ = try await CoreDataPersistenceAssembly.load(storeURL: url)
            XCTFail("Local-only mode must not open an unbound shared cache.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .mirroredStoreRequiresCloudKit)
        }
        do {
            _ = try await CoreDataPersistenceAssembly.loadReplication(storeURL: url)
            XCTFail("Replication must not adopt an unbound shared cache.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .unboundMirroredStore)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: artifact), bytes)
    }

    func testBoundStoreRejectsWrongEnvironmentAndPausedRestoreCreatesIndependentRoots() async throws {
        let url = try makeStoreURL()
        let initial = try await CoreDataPersistenceAssembly.load(storeURL: url)
        registerTeardown(initial, storeURL: url, removeDirectory: false)
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: initial)
        let existing = try await repository.createOwnedHerd(named: "Existing")
        let data = try await initial.contextFactory.makeOwnedBackup()
        let archive = try JSONDecoder().decode(HerdBackupArchive.self, from: data)
        let absent = try XCTUnwrap(archive.recoveryGraphs(existing: [], forceCopies: true).first)
        let importArchive = HerdBackupArchive(createdAt: .now, herds: [absent])
        initial.contextFactory.beginRuntimeReload()
        let closed = await initial.contextFactory.closeForRuntimeReload()
        guard closed else {
            XCTFail("The original store could not be retired.")
            return
        }

        // A serialized binding fixture exercises the local disk format only;
        // it does not prove a CloudKit identity or grant remote authorization.
        #if DEBUG
        let environment = "Development"
        let otherEnvironment = "Production"
        #else
        let environment = "Production"
        let otherEnvironment = "Development"
        #endif
        let bindingURL = url.deletingLastPathComponent().appendingPathComponent("yaHerd-cloud-account.v1")
        let digest = Data(repeating: 42, count: 32)
        let incorrect = try JSONSerialization.data(withJSONObject: [
            "accountDigest": digest.base64EncodedString(), "environment": otherEnvironment
        ])
        try incorrect.write(to: bindingURL)
        XCTAssertNil(CloudKitStoreAccountBinding.boundAccountDigest(at: url))
        XCTAssertThrowsError(try CloudKitStoreAccountBinding.validateOwnedLocalStore(at: url)) { error in
            XCTAssertEqual(error as? CloudKitStoreAccessError, .differentEnvironment)
        }
        do {
            _ = try await CoreDataPersistenceAssembly.loadReplication(storeURL: url)
            XCTFail("The wrong CloudKit environment must not attach this store.")
        } catch {
            XCTAssertEqual(error as? CloudKitStoreAccessError, .differentEnvironment)
        }
        XCTAssertEqual(try Data(contentsOf: bindingURL), incorrect)

        let valid = try JSONSerialization.data(withJSONObject: [
            "accountDigest": digest.base64EncodedString(), "environment": environment
        ])
        try valid.write(to: bindingURL)
        XCTAssertEqual(CloudKitStoreAccountBinding.boundAccountDigest(at: url), digest)
        let paused = try await CoreDataPersistenceAssembly.loadPausedCloudKit(storeURL: url)
        registerTeardown(paused, storeURL: url)
        let factory = paused.contextFactory
        XCTAssertNil(factory.replicationAccess)
        XCTAssertTrue(factory.canRestoreOwnedBackup)
        let pausedRepository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: paused)
        XCTAssertEqual(try pausedRepository.fetchAccessibleHerds().map(\.id), [existing.id])
        let result = try await factory.restoreOwnedBackup(importArchive)
        XCTAssertEqual(result.restoredCount, 1)
        XCTAssertEqual(result.recoveredCopyCount, 1)
        let herds = try pausedRepository.fetchAccessibleHerds()
        XCTAssertEqual(herds.count, 2)
        XCTAssertFalse(herds.contains { $0.id == absent.herdID })
        XCTAssertTrue(herds.contains { $0.id == existing.id })
        let after = try await factory.makeOwnedBackup()
        let afterArchive = try JSONDecoder().decode(HerdBackupArchive.self, from: after)
        XCTAssertEqual(afterArchive.herds.first { $0.herdID == existing.id }, archive.herds.first)
        XCTAssertEqual(try Data(contentsOf: bindingURL), valid)
    }

    // A finite wakeup stream runs the real consumer to completion, including
    // its bounded retry. No polling, notification timing or CloudKit login.
    private func consumeHistory(
        _ factory: CoreDataContextFactory,
        publish: @escaping @MainActor @Sendable (PersistentHistoryChanges) -> Bool
    ) async {
        let wakeups = CoreDataHistoryWakeups()
        wakeups.requestProcessing()
        wakeups.finish()
        await CoreDataPersistentHistoryConsumer(contextFactory: factory).run(
            wakeups: wakeups, refreshInventory: { true }, publish: publish
        )
    }

    func testHistoryCheckpointAdvancesOnlyAfterPublicationIsAccepted() async throws {
        let assembly = try await makeAssembly()
        let factory = assembly.contextFactory
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await repository.createOwnedHerd(named: "Before")
        try selection.selectAccessibleHerd(herd.id, from: repository.fetchAccessibleHerds())
        let store = try XCTUnwrap(factory.historyStores().first)
        var attempts = 0

        await consumeHistory(factory) { changes in
            attempts += 1
            XCTAssertEqual(changes.storeID, store.identifier)
            XCTAssertTrue(changes.requiresFullRefresh)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointURL.path),
                           "A rejected publication must not advance the durable cursor.")
            return attempts > 1
        }
        XCTAssertEqual(attempts, 2)
        let accepted = try Data(contentsOf: store.checkpointURL)

        await consumeHistory(factory) { _ in
            XCTFail("An accepted page must not be replayed after consumer restart.")
            return true
        }
        XCTAssertEqual(try Data(contentsOf: store.checkpointURL), accepted)

        _ = try await repository.renameCurrentHerd(to: "Local edit")
        await consumeHistory(factory) { _ in
            XCTFail("Already-published current-process local saves must be filtered.")
            return true
        }
        XCTAssertNotEqual(try Data(contentsOf: store.checkpointURL), accepted,
                          "Even a page containing only local saves must advance the cursor.")
        XCTAssertEqual(try repository.fetchCurrentHerd().name, "Local edit")
    }

    func testHistoryRecoversCorruptAndForeignStoreCheckpointsIndependently() async throws {
        let assembly = try await makeAssembly(replication: true)
        let factory = assembly.contextFactory
        let repository = CoreDataHerdRepository(selection: AppCurrentHerdSelection(), assembly: assembly)
        let herd = try await repository.createOwnedHerd(named: "Preserved")
        let ownedID = try factory.replicationStoreIdentity(shared: false)
        let sharedID = try factory.replicationStoreIdentity(shared: true)
        let stores = try factory.historyStores()
        let owned = try XCTUnwrap(stores.first { $0.identifier == ownedID })
        let shared = try XCTUnwrap(stores.first { $0.identifier == sharedID })
        var refreshed = Set<String>()

        await consumeHistory(factory) { changes in
            XCTAssertTrue(changes.requiresFullRefresh)
            refreshed.insert(changes.storeID)
            return true
        }
        XCTAssertEqual(refreshed, [ownedID, sharedID])
        let ownedCheckpoint = try Data(contentsOf: owned.checkpointURL)
        let sharedCheckpoint = try Data(contentsOf: shared.checkpointURL)
        XCTAssertNotEqual(ownedCheckpoint, sharedCheckpoint)

        // A valid token from another store must never become this store's cursor.
        try ownedCheckpoint.write(to: shared.checkpointURL, options: .atomic)
        refreshed.removeAll()
        await consumeHistory(factory) { changes in
            XCTAssertTrue(changes.requiresFullRefresh)
            refreshed.insert(changes.storeID)
            return true
        }
        XCTAssertEqual(refreshed, [sharedID])
        XCTAssertEqual(try Data(contentsOf: owned.checkpointURL), ownedCheckpoint)
        let repairedShared = try Data(contentsOf: shared.checkpointURL)
        XCTAssertNotEqual(repairedShared, ownedCheckpoint)

        try Data("invalid checkpoint".utf8).write(to: owned.checkpointURL, options: .atomic)
        refreshed.removeAll()
        await consumeHistory(factory) { changes in
            XCTAssertTrue(changes.requiresFullRefresh)
            refreshed.insert(changes.storeID)
            return true
        }
        XCTAssertEqual(refreshed, [ownedID])
        XCTAssertEqual(try Data(contentsOf: shared.checkpointURL), repairedShared)
        XCTAssertEqual(try repository.fetchAccessibleHerds().map(\.id), [herd.id])

        await consumeHistory(factory) { _ in
            XCTFail("Rebuilt cursors must be reusable without another full refresh.")
            return true
        }
    }

    func testHistoryPublishesImportedChildChangesWithoutReplayingLocalSaves() async throws {
        let assembly = try await makeAssembly()
        let factory = assembly.contextFactory
        let selection = AppCurrentHerdSelection()
        let repository = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await repository.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: repository.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let store = try XCTUnwrap(factory.historyStores().first)
        await consumeHistory(factory) { _ in true }
        let baseline = try Data(contentsOf: store.checkpointURL)

        let capture = try await factory.captureReplicationHerd(herd.id, shared: false)
        let original = try XCTUnwrap(capture).graph
        let pastureIdentity = HerdRecordIdentity(entity: "Pasture", id: pasture.id)
        let desired = HerdRecordGraph.canonical(herdID: herd.id, records: original.records.map { record in
            var attributes = record.attributes
            if record.identity == pastureIdentity { attributes["name"] = .string("Imported") }
            return HerdRecord(identity: record.identity, attributes: attributes, links: record.links)
        })
        // Reproduce a committed import using the production graph mapper
        // and import author, without simulating remote account authorization.
        let context = try factory.makeWriteContext()
        try await context.perform {
            guard let root = try CoreDataLookup().herd(id: herd.id, in: context) else {
                throw HerdRecordError.invalidGraph
            }
            context.transactionAuthor = "yaHerd.replication.import"
            try CoreDataHerdRecords.stage(desired, replacing: original, root: root, in: context)
            try context.save()
        }

        var publications: [PersistentHistoryChanges] = []
        await consumeHistory(factory) { changes in
            publications.append(changes)
            return true
        }
        XCTAssertEqual(publications.count, 1)
        let change = try XCTUnwrap(publications.first)
        XCTAssertEqual(change.storeID, store.identifier)
        XCTAssertEqual(change.reasons, [.pasture])
        XCTAssertFalse(change.requiresFullRefresh)
        XCTAssertNotEqual(try Data(contentsOf: store.checkpointURL), baseline)
        let updated = try await factory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertEqual(updated?.graph, desired)

        await consumeHistory(factory) { _ in
            XCTFail("A committed import must not be published again after checkpoint reload.")
            return true
        }
    }

    func testAggregateUpdateRotatesRevisionOnlyForChangedFieldsAndRejectsStaleEditor() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let original = attributes(name: "Cow", birthDate: birth, pastureID: pasture.id)
        let created = try await animals.createAnimal(.init(animalID: id, attributes: original, tags: []))
        let unchanged = try await animals.updateAnimal(.init(
            animalID: id, expectedRevision: created.revision, attributes: original, tags: []
        ))
        XCTAssertEqual(unchanged, created)

        let changed = try await animals.updateAnimal(.init(
            animalID: id, expectedRevision: created.revision,
            attributes: attributes(name: "Edited", birthDate: birth, pastureID: pasture.id), tags: []
        ))
        XCTAssertNotEqual(changed.revision, created.revision)
        XCTAssertEqual(changed.animal.name, "Edited")
        do {
            _ = try await animals.updateAnimal(.init(
                animalID: id, expectedRevision: created.revision,
                attributes: attributes(name: "Stale edit", birthDate: birth, pastureID: pasture.id), tags: []
            ))
            XCTFail("A stale editor must not overwrite a committed edit.")
        } catch {
            XCTAssertEqual(error as? AnimalAggregateTransactionError, .staleRevision(animalID: id))
        }
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: id), changed)
    }

    func testTagRetirementAndPromotionPreserveIdentityAndInvalidateEditor() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        let first = AnimalTagTransactionState(id: UUID(), number: "10", colorID: nil, isPrimary: true, isActive: true)
        let second = AnimalTagTransactionState(id: UUID(), number: "20", colorID: nil, isPrimary: false, isActive: true)
        let values = attributes(name: "Cow", birthDate: Date(timeIntervalSince1970: 1_600_000_000), pastureID: pasture.id)
        let created = try await animals.createAnimal(.init(animalID: id, attributes: values, tags: [first, second]))
        XCTAssertEqual(Set(created.animal.activeTags.map(\.id)), [first.id, second.id])

        let retired = try animals.retireTag(animalID: id, tagID: first.id)
        XCTAssertEqual(retired.activeTags.map(\.id), [second.id])
        XCTAssertTrue(try XCTUnwrap(retired.activeTags.first).isPrimary)
        let history = try XCTUnwrap(retired.inactiveTags.first)
        XCTAssertEqual(history.id, first.id)
        XCTAssertFalse(history.isPrimary)
        XCTAssertNotNil(history.removedAt)
        let current = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: id))
        XCTAssertNotEqual(current.revision, created.revision)
        do {
            _ = try await animals.updateAnimal(.init(
                animalID: id, expectedRevision: created.revision, attributes: values, tags: [first, second]
            ))
            XCTFail("The stale editor must not silently reactivate the retired tag.")
        } catch {
            XCTAssertEqual(error as? AnimalAggregateTransactionError, .staleRevision(animalID: id))
        }
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: id), current)

        let promoted = try animals.promoteTag(animalID: id, tagID: first.id)
        XCTAssertEqual(Set(promoted.activeTags.map(\.id)), [first.id, second.id])
        XCTAssertEqual(promoted.activeTags.filter(\.isPrimary).map(\.id), [first.id])
        XCTAssertTrue(promoted.inactiveTags.isEmpty)
        let reactivated = try XCTUnwrap(promoted.activeTags.first { $0.id == first.id })
        XCTAssertNil(reactivated.removedAt)
        XCTAssertEqual(reactivated.assignedAt, history.assignedAt)
        XCTAssertNotEqual(try animals.fetchAnimalAggregateForEditing(id: id)?.revision, current.revision)
    }

    func testPermanentDeletionRequiresArchiveAndInvalidatesSurvivingOffspringEditor() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: PastureInput(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let damID = UUID()
        let calfID = UUID()
        _ = try await animals.createAnimal(.init(
            animalID: damID, attributes: attributes(name: "Dam", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                                  pastureID: pasture.id), tags: []
        ))
        let calf = try await animals.createAnimal(.init(
            animalID: calfID, attributes: attributes(name: "Calf", birthDate: Date(timeIntervalSince1970: 1_700_000_000),
                                                   pastureID: pasture.id, damID: damID), tags: []
        ))
        XCTAssertThrowsError(try animals.delete(ids: [damID])) { error in
            XCTAssertEqual(error as? AnimalValidationError, .permanentDeleteRequiresArchive)
        }
        XCTAssertNotNil(try animals.fetchAnimalDetail(id: damID))
        XCTAssertEqual(try animals.fetchAnimalDetail(id: calfID)?.damID, damID)

        try animals.archive(ids: [damID])
        let reviewed = try XCTUnwrap(animals.fetchAnimalDetail(id: damID))
        XCTAssertTrue(reviewed.isArchived)
        try animals.restore(ids: [damID])
        XCTAssertThrowsError(try animals.deleteReviewedAnimal(reviewed)) { error in
            XCTAssertEqual(error as? AnimalAggregateTransactionError, .staleRevision(animalID: damID))
        }
        try animals.archive(ids: [damID])
        try animals.deleteReviewedAnimal(try XCTUnwrap(animals.fetchAnimalDetail(id: damID)))
        XCTAssertNil(try animals.fetchAnimalDetail(id: damID))
        let survivor = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: calfID))
        XCTAssertNil(survivor.animal.damID)
        XCTAssertEqual(survivor.animal.pastureID, pasture.id)
        XCTAssertNotEqual(survivor.revision, calf.revision)
        let capture = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertNotNil(capture)
        XCTAssertEqual(capture?.graph.records.filter { $0.identity.entity == "Animal" }.map(\.identity.id), [calfID])
    }

    func testFullAnimalCreationRollsBackAllTagsAndPublishesOnlyAfterCommit() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let center = ApplicationMutationCenter()
        let repository = MutationPublishingAnimalRepository(
            base: animals,
            mutationRecorder: ApplicationMutationPipeline(center: center),
            writePolicy: LocalDataWritePolicy(dataAccessMode: .readWrite)
        )
        let model = AddAnimalViewModel(initialDraft: .init(
            name: "Cow", sex: .female, birthDate: Date(timeIntervalSince1970: 1_600_000_000)
        ))
        let invalidColorID = UUID()
        let defaultColorID = TagColorDefaults.whiteID
        model.addPendingTag(number: " 10 ", colorID: nil, isPrimary: true, defaultTagColorID: defaultColorID)
        model.addPendingTag(number: "11", colorID: invalidColorID, isPrimary: false, defaultTagColorID: defaultColorID)
        let primaryID = try XCTUnwrap(model.pendingTags.first).id
        let secondaryID = try XCTUnwrap(model.pendingTags.last).id
        let original = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        let originalGraph = try XCTUnwrap(original).graph

        XCTAssertThrowsError(try model.save(
            defaultTagColorID: defaultColorID, using: repository,
            expectedHerdID: herd.id, expectedSelectionRevision: selection.selectionRevision,
            selection: selection
        )) { error in
            XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .tagColorNotFound(invalidColorID))
        }
        XCTAssertTrue(try animals.fetchAnimals().isEmpty)
        XCTAssertEqual(center.animalRevision, 0)
        let afterFailure = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertEqual(afterFailure?.graph, originalGraph)
        XCTAssertEqual(model.pendingTags.map(\.id), [primaryID, secondaryID])

        model.updatePendingTag(tagID: secondaryID, number: "11", colorID: nil,
                               isPrimary: false, defaultTagColorID: defaultColorID)
        let created = try model.save(
            defaultTagColorID: defaultColorID, using: repository,
            expectedHerdID: herd.id, expectedSelectionRevision: selection.selectionRevision,
            selection: selection
        )
        XCTAssertEqual(center.animalRevision, 1)
        XCTAssertEqual(try animals.fetchAnimals().map(\.id), [created.id])
        let persisted = try XCTUnwrap(animals.fetchAnimalDetail(id: created.id))
        XCTAssertEqual(Set(persisted.activeTags.map(\.id)), [primaryID, secondaryID])
        XCTAssertEqual(persisted.activeTags.filter(\.isPrimary).map(\.id), [primaryID])
        XCTAssertEqual(persisted.displayTagNumber, "10")
        XCTAssertEqual(Set(persisted.activeTags.map(\.number)), ["10", "11"])
        XCTAssertTrue(persisted.activeTags.allSatisfy { $0.colorID == defaultColorID })
    }

    func testNewAnimalTagDraftPreservesPrimaryFallbackAndSingleTagCreation() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let repository = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let birthDate = Date(timeIntervalSince1970: 1_600_000_000)
        let model = AddAnimalViewModel(initialDraft: .init(name: "Cow", sex: .female, birthDate: birthDate))
        model.addPendingTag(number: "20", colorID: nil, isPrimary: true, defaultTagColorID: nil)
        model.addPendingTag(number: "21", colorID: nil, isPrimary: false, defaultTagColorID: nil)
        let firstID = try XCTUnwrap(model.pendingTags.first).id
        model.updatePendingTag(tagID: firstID, number: "20", colorID: nil,
                               isPrimary: false, defaultTagColorID: nil)
        XCTAssertFalse(model.pendingTags.contains(where: \.isPrimary))
        let created = try model.save(
            defaultTagColorID: nil, using: repository,
            expectedHerdID: herd.id, expectedSelectionRevision: selection.selectionRevision,
            selection: selection
        )
        XCTAssertEqual(created.activeTags.count, 2)
        XCTAssertEqual(created.activeTags.filter(\.isPrimary).map(\.id), [firstID])

        let single = try CreateInlineAnimalUseCase(repository: repository).execute(
            name: "Inline", tagNumber: " 22 ", tagColorID: nil, sex: .female,
            birthDate: birthDate, pastureID: nil, sireID: nil, damID: nil
        )
        XCTAssertEqual(single.activeTags.count, 1)
        XCTAssertEqual(single.displayTagNumber, "22")
        XCTAssertTrue(try XCTUnwrap(single.activeTags.first).isPrimary)

        let untagged = try CreateInlineAnimalUseCase(repository: repository).execute(
            name: "Untagged", tagNumber: "", tagColorID: nil, sex: .female,
            birthDate: birthDate, pastureID: nil, sireID: nil, damID: nil
        )
        XCTAssertTrue(untagged.activeTags.isEmpty)
        XCTAssertEqual(try repository.fetchAnimals().count, 3)
    }

    func testBulkPermanentDeletionClearsOnlySelectedHerdParentLinksAcrossBatches() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        let otherHerd = try await herds.createOwnedHerd(named: "Other Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let repository = CoreDataAnimalRepository(selection: selection, assembly: assembly)

        let parentIDs = (0..<251).map { _ in UUID() }
        let sireID = parentIDs[0]
        let damID = parentIDs[250]
        let retainedDamID = UUID()
        let bothID = UUID()
        let sireOnlyID = UUID()
        let damOnlyID = UUID()
        let unrelatedID = UUID()
        let foreignChildID = UUID()
        let originalRevision = UUID()
        let context = try assembly.contextFactory.makeWriteContext()
        try await context.perform {
            let root = try XCTUnwrap(CoreDataLookup().herd(id: herd.id, in: context))
            let otherRoot = try XCTUnwrap(CoreDataLookup().herd(id: otherHerd.id, in: context))

            func animal(id: UUID, sex: Sex, archived: Bool = false, root: CDHerd) throws -> CDAnimal {
                let animal = CDAnimal(context: context)
                animal.id = id
                animal.editorRevision = originalRevision
                animal.name = "Animal"
                animal.birthDate = Date(timeIntervalSince1970: 1_600_000_000)
                animal.sexRawValue = sex.rawValue
                animal.statusRawValue = AnimalStatus.active.rawValue
                animal.isArchived = archived
                animal.archivedAt = archived ? .now : nil
                animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures([])
                animal.herd = root
                return animal
            }

            let sire = try animal(id: sireID, sex: .male, archived: true, root: root)
            let dam = try animal(id: damID, sex: .female, archived: true, root: root)
            for id in parentIDs.dropFirst().dropLast() {
                _ = try animal(id: id, sex: .female, archived: true, root: root)
            }
            let retainedDam = try animal(id: retainedDamID, sex: .female, root: root)
            let both = try animal(id: bothID, sex: .female, root: root)
            both.sire = sire
            both.dam = dam
            let sireOnly = try animal(id: sireOnlyID, sex: .female, root: root)
            sireOnly.sire = sire
            sireOnly.dam = retainedDam
            let damOnly = try animal(id: damOnlyID, sex: .female, root: root)
            damOnly.dam = dam
            let unrelated = try animal(id: unrelatedID, sex: .female, root: root)
            unrelated.dam = retainedDam

            // Identical application UUIDs in another Herd are not deletion targets.
            let foreignSire = try animal(id: sireID, sex: .male, root: otherRoot)
            let foreignChild = try animal(id: foreignChildID, sex: .female, root: otherRoot)
            foreignChild.sire = foreignSire
            try context.save()
        }

        try repository.delete(ids: parentIDs + [sireID, UUID()])
        let both = try XCTUnwrap(repository.fetchAnimalAggregateForEditing(id: bothID))
        XCTAssertNil(both.animal.sireID)
        XCTAssertNil(both.animal.damID)
        XCTAssertNotEqual(both.revision.value, originalRevision)
        let sireOnly = try XCTUnwrap(repository.fetchAnimalAggregateForEditing(id: sireOnlyID))
        XCTAssertNil(sireOnly.animal.sireID)
        XCTAssertEqual(sireOnly.animal.damID, retainedDamID)
        XCTAssertNotEqual(sireOnly.revision.value, originalRevision)
        let damOnly = try XCTUnwrap(repository.fetchAnimalAggregateForEditing(id: damOnlyID))
        XCTAssertNil(damOnly.animal.damID)
        XCTAssertNotEqual(damOnly.revision.value, originalRevision)
        let unrelated = try XCTUnwrap(repository.fetchAnimalAggregateForEditing(id: unrelatedID))
        XCTAssertEqual(unrelated.animal.damID, retainedDamID)
        XCTAssertEqual(unrelated.revision.value, originalRevision)
        XCTAssertEqual(Set(try repository.fetchAnimals().map(\.id)),
                       Set([retainedDamID, bothID, sireOnlyID, damOnlyID, unrelatedID]))

        try selection.selectAccessibleHerd(otherHerd.id, from: herds.fetchAccessibleHerds())
        let foreign = try XCTUnwrap(repository.fetchAnimalAggregateForEditing(id: foreignChildID))
        XCTAssertEqual(foreign.animal.sireID, sireID)
        XCTAssertEqual(foreign.revision.value, originalRevision)
        XCTAssertNotNil(try repository.fetchAnimalDetail(id: sireID))
    }

    func testHerdSwitchRejectsForeignParentAndPastureAndPreservesScopedAnimalIDs() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let north = try await herds.createOwnedHerd(named: "North")
        let south = try await herds.createOwnedHerd(named: "South")
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let reusedID = UUID()
        let northDam = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        try selection.selectAccessibleHerd(north.id, from: herds.fetchAccessibleHerds())
        let northPasture = try pastures.create(input: .init(name: "North pasture", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        _ = try await animals.createAnimal(.init(
            animalID: northDam, attributes: attributes(name: "North dam", birthDate: birth, pastureID: northPasture.id), tags: []
        ))
        let northAnimal = try await animals.createAnimal(.init(
            animalID: reusedID, attributes: attributes(name: "North cow", birthDate: birth, pastureID: northPasture.id), tags: []
        ))

        try selection.selectAccessibleHerd(south.id, from: herds.fetchAccessibleHerds())
        XCTAssertNil(try animals.fetchAnimalDetail(id: northDam))
        XCTAssertNil(try animals.fetchAnimalDetail(id: reusedID))
        let southPasture = try pastures.create(input: .init(name: "South pasture", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let southAnimal = try await animals.createAnimal(.init(
            animalID: reusedID, attributes: attributes(name: "South cow", birthDate: birth, pastureID: southPasture.id), tags: []
        ))
        do {
            _ = try await animals.updateAnimal(.init(
                animalID: reusedID, expectedRevision: southAnimal.revision,
                attributes: attributes(name: "Invalid parent", birthDate: birth, pastureID: southPasture.id, damID: northDam),
                tags: []
            ))
            XCTFail("A parent in another Herd must not be assigned.")
        } catch {
            XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .parentNotFound(northDam))
        }
        XCTAssertThrowsError(try animals.move(ids: [reusedID], toPastureID: northPasture.id)) { error in
            XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .pastureNotFound(northPasture.id))
        }
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: reusedID), southAnimal)

        try selection.selectAccessibleHerd(north.id, from: herds.fetchAccessibleHerds())
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: reusedID), northAnimal)
        XCTAssertNotNil(try animals.fetchAnimalDetail(id: northDam))
    }

    func testOmittingExistingTagRollsBackStagedAnimalAndMovementChanges() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let source = try pastures.create(input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let destination = try pastures.create(input: .init(name: "East", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let tag = AnimalTagTransactionState(id: UUID(), number: "10", colorID: nil, isPrimary: true, isActive: true)
        let created = try await animals.createAnimal(.init(
            animalID: id, attributes: attributes(name: "Cow", birthDate: birth, pastureID: source.id), tags: [tag]
        ))
        let before = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        let original = try XCTUnwrap(before).graph
        do {
            _ = try await animals.updateAnimal(.init(
                animalID: id, expectedRevision: created.revision,
                attributes: attributes(name: "Uncommitted edit", birthDate: birth, pastureID: destination.id),
                tags: []
            ))
            XCTFail("Omitting existing tag history must reject the entire aggregate update.")
        } catch {
            XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .existingTagOmitted(tag.id))
        }
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: id), created)
        let after = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        XCTAssertEqual(after?.graph, original)
    }

    func testDetailStatusChangesPersistFieldsAndPreserveTimeline() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let pasture = try pastures.create(input: .init(
            name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2
        ))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let sale = Date(timeIntervalSince1970: 1_700_000_000)
        let death = Date(timeIntervalSince1970: 1_710_000_000)
        let created = try await animals.createAnimal(.init(
            animalID: id, attributes: attributes(name: "Cow", birthDate: birth, pastureID: pasture.id), tags: []
        ))
        let command = UpdateAnimalWithTagsUseCase(repository: animals)

        func input(
            _ status: AnimalStatus, salePrice: Double = 1250
        ) -> AnimalInput {
            // Include both sets of lifecycle fields to exercise normalization at the write boundary.
            AnimalInput(
                name: "Cow", tagNumber: "", tagColorID: nil, sex: .female, birthDate: birth,
                status: status, pastureID: pasture.id, sireID: nil, damID: nil,
                distinguishingFeatures: [], saleDate: sale, salePrice: salePrice, reasonSold: "Sale",
                deathDate: death, causeOfDeath: "Illness", statusReferenceID: nil
            )
        }

        let sold = try command.execute(
            animalID: id, input: input(.sold), desiredTags: [], defaultTagColorID: nil,
            expected: created.animal
        )
        XCTAssertEqual(sold.status, .sold)
        XCTAssertEqual(sold.saleDate, sale)
        XCTAssertEqual(sold.salePrice, 1250)
        XCTAssertEqual(sold.reasonSold, "Sale")
        XCTAssertNil(sold.deathDate)
        XCTAssertNil(sold.causeOfDeath)
        XCTAssertFalse(sold.isArchived)
        XCTAssertEqual(sold.pastureID, pasture.id)
        XCTAssertEqual(try animals.fetchAnimalDetail(id: id), sold)
        XCTAssertTrue(try pastures.fetchResidentAnimals(pastureID: pasture.id).isEmpty)
        let saleEvents = try animals.fetchTimeline(id: id).filter { $0.type == .status }
        XCTAssertEqual(saleEvents.map(\.details), ["Active → Sold"])

        let corrected = try command.execute(
            animalID: id, input: input(.sold, salePrice: 1400), desiredTags: [], defaultTagColorID: nil,
            expected: sold
        )
        XCTAssertEqual(corrected.salePrice, 1400)
        XCTAssertEqual(try animals.fetchTimeline(id: id).filter { $0.type == .status }, saleEvents)
        let correctedAggregate = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: id))
        XCTAssertNotEqual(correctedAggregate.revision, created.revision)
        XCTAssertThrowsError(try command.execute(
            animalID: id, input: input(.active), desiredTags: [], defaultTagColorID: nil,
            expected: sold
        )) { error in
            XCTAssertEqual(error as? AnimalAggregateTransactionError, .staleRevision(animalID: id))
        }
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: id), correctedAggregate)
        XCTAssertEqual(try animals.fetchTimeline(id: id).filter { $0.type == .status }, saleEvents)

        let deceased = try command.execute(
            animalID: id, input: input(.dead), desiredTags: [], defaultTagColorID: nil,
            expected: corrected
        )
        XCTAssertEqual(deceased.status, .dead)
        XCTAssertEqual(deceased.deathDate, death)
        XCTAssertEqual(deceased.causeOfDeath, "Illness")
        XCTAssertNil(deceased.saleDate)
        XCTAssertNil(deceased.salePrice)
        XCTAssertNil(deceased.reasonSold)
        XCTAssertFalse(deceased.isArchived)
        XCTAssertEqual(try animals.fetchAnimalDetail(id: id), deceased)
        XCTAssertTrue(try pastures.fetchResidentAnimals(pastureID: pasture.id).isEmpty)

        let active = try command.execute(
            animalID: id, input: input(.active), desiredTags: [], defaultTagColorID: nil,
            expected: deceased
        )
        XCTAssertEqual(active.status, .active)
        XCTAssertEqual(active.pastureID, pasture.id)
        XCTAssertFalse(active.isArchived)
        XCTAssertNil(active.saleDate)
        XCTAssertNil(active.salePrice)
        XCTAssertNil(active.reasonSold)
        XCTAssertNil(active.deathDate)
        XCTAssertNil(active.causeOfDeath)
        XCTAssertEqual(try animals.fetchAnimalDetail(id: id), active)
        XCTAssertEqual(try pastures.fetchResidentAnimals(pastureID: pasture.id).map(\.id), [id])
        let timeline = try animals.fetchTimeline(id: id)
        let statusEvents = timeline.filter { $0.type == .status }
        XCTAssertEqual(statusEvents.count, 3)
        XCTAssertEqual(Set(statusEvents.map(\.details)), ["Active → Sold", "Sold → Dead", "Dead → Active"])
        XCTAssertEqual(Set(statusEvents.map(\.id)).count, 3)
        XCTAssertTrue(Set(saleEvents).isSubset(of: Set(statusEvents)))
        XCTAssertTrue(timeline.filter { $0.type == .movement }.isEmpty)
    }

    func testInvalidStatusDatesLeavePersistedAggregateAndHistoryUnchanged() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let id = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let created = try await animals.createAnimal(.init(
            animalID: id, attributes: attributes(name: "Cow", birthDate: birth, pastureID: pasture.id), tags: []
        ))
        let before = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        let graph = try XCTUnwrap(before).graph
        let invalidDates: [(Date?, AnimalValidationError)] = [
            (nil, .missingStatusDate), (birth.addingTimeInterval(-86_400), .invalidStatusDate)
        ]

        for status in [AnimalStatus.sold, .dead] {
            for (date, expectedError) in invalidDates {
                let values = AnimalAggregateAttributes(
                    name: "Uncommitted edit", sex: .female, birthDate: birth, status: status,
                    pastureID: nil, sireID: nil, damID: nil, distinguishingFeatures: [],
                    saleDate: status == .sold ? date : nil, salePrice: nil, reasonSold: nil,
                    deathDate: status == .dead ? date : nil, causeOfDeath: nil, statusReferenceID: nil
                )
                do {
                    _ = try await animals.updateAnimal(.init(
                        animalID: id, expectedRevision: created.revision, attributes: values, tags: []
                    ))
                    XCTFail("Invalid lifecycle dates must reject the entire aggregate edit.")
                } catch {
                    XCTAssertEqual(error as? AnimalValidationError, expectedError)
                }

                let input = AnimalInput(
                    name: "Uncommitted edit", tagNumber: "", tagColorID: nil, sex: .female,
                    birthDate: birth, status: status, pastureID: nil, sireID: nil, damID: nil,
                    distinguishingFeatures: [], saleDate: status == .sold ? date : nil,
                    salePrice: nil, reasonSold: nil, deathDate: status == .dead ? date : nil,
                    causeOfDeath: nil, statusReferenceID: nil
                )
                XCTAssertThrowsError(try animals.updateWithTags(
                    id: id, input: input, tags: [], expected: created.animal
                )) { error in
                    XCTAssertEqual(error as? AnimalValidationError, expectedError)
                }
                XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: id), created)
                let after = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
                XCTAssertEqual(after?.graph, graph)
            }
        }
        let timeline = try animals.fetchTimeline(id: id)
        XCTAssertTrue(timeline.filter { $0.type == .movement || $0.type == .status }.isEmpty)
    }

    func testBatchMovementIsIdempotentAndRetainsHistoricalPastureSnapshots() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pastures = CoreDataPastureRepository(selection: selection, assembly: assembly)
        let west = try pastures.create(input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let east = try pastures.create(input: .init(name: "East", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2))
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let firstID = UUID()
        let secondID = UUID()
        let birth = Date(timeIntervalSince1970: 1_600_000_000)
        let first = try await animals.createAnimal(.init(
            animalID: firstID, attributes: attributes(name: "First", birthDate: birth, pastureID: west.id), tags: []
        ))
        let second = try await animals.createAnimal(.init(
            animalID: secondID, attributes: attributes(name: "Second", birthDate: birth, pastureID: west.id), tags: []
        ))
        try animals.move(ids: [firstID, secondID, firstID], toPastureID: east.id)
        let movedFirst = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: firstID))
        let movedSecond = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: secondID))
        XCTAssertNotEqual(movedFirst.revision, first.revision)
        XCTAssertNotEqual(movedSecond.revision, second.revision)
        XCTAssertEqual(movedFirst.animal.pastureID, east.id)
        XCTAssertEqual(movedSecond.animal.pastureID, east.id)
        XCTAssertTrue(try pastures.fetchResidentAnimals(pastureID: west.id).isEmpty)
        XCTAssertEqual(Set(try pastures.fetchResidentAnimals(pastureID: east.id).map(\.id)), [firstID, secondID])
        let firstEvents = try animals.fetchTimeline(id: firstID).filter { $0.type == .movement }
        let secondEvents = try animals.fetchTimeline(id: secondID).filter { $0.type == .movement }
        XCTAssertEqual(firstEvents.map(\.details), ["West → East"])
        XCTAssertEqual(secondEvents.map(\.details), ["West → East"])

        try animals.move(ids: [firstID, secondID], toPastureID: east.id)
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: firstID), movedFirst)
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: secondID), movedSecond)
        XCTAssertEqual(try animals.fetchTimeline(id: firstID).filter { $0.type == .movement }, firstEvents)
        XCTAssertEqual(try animals.fetchTimeline(id: secondID).filter { $0.type == .movement }, secondEvents)

        _ = try pastures.update(id: west.id, input: .init(
            name: "Renamed West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2
        ))
        _ = try pastures.update(id: east.id, input: .init(
            name: "Renamed East", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2
        ))
        try animals.move(ids: [firstID], toPastureID: nil)
        let unassigned = try XCTUnwrap(animals.fetchAnimalAggregateForEditing(id: firstID))
        XCTAssertNil(unassigned.animal.pastureID)
        XCTAssertNotEqual(unassigned.revision, movedFirst.revision)
        XCTAssertEqual(try pastures.fetchResidentAnimals(pastureID: east.id).map(\.id), [secondID])
        XCTAssertEqual(try animals.fetchAnimalDetail(id: secondID)?.pastureName, "Renamed East")
        let finalFirstEvents = try animals.fetchTimeline(id: firstID).filter { $0.type == .movement }
        XCTAssertEqual(finalFirstEvents.count, 2)
        XCTAssertEqual(Set(finalFirstEvents.map(\.details)), ["West → East", "Renamed East → —"])
        XCTAssertTrue(Set(firstEvents).isSubset(of: Set(finalFirstEvents)))
        XCTAssertEqual(try animals.fetchTimeline(id: secondID).filter { $0.type == .movement }, secondEvents)

        try animals.move(ids: [firstID], toPastureID: nil)
        XCTAssertEqual(try animals.fetchAnimalAggregateForEditing(id: firstID), unassigned)
        XCTAssertEqual(try animals.fetchTimeline(id: firstID).filter { $0.type == .movement }, finalFirstEvents)

        let capture = try await assembly.contextFactory.captureReplicationHerd(herd.id, shared: false)
        let movements = try XCTUnwrap(capture).graph.records.filter { $0.identity.entity == "MovementRecord" }
        XCTAssertEqual(movements.count, 3)
        let transfers = movements.filter { $0.attributes["fromPastureIDSnapshot"] == .uuid(west.id) }
        XCTAssertEqual(transfers.count, 2)
        for transfer in transfers {
            XCTAssertEqual(transfer.attributes["toPastureIDSnapshot"], .uuid(east.id))
            XCTAssertEqual(transfer.attributes["fromPastureNameSnapshot"], .string("West"))
            XCTAssertEqual(transfer.attributes["toPastureNameSnapshot"], .string("East"))
        }
        let removal = try XCTUnwrap(movements.first { $0.attributes["toPastureIDSnapshot"] == .null })
        XCTAssertEqual(removal.attributes["fromPastureIDSnapshot"], .uuid(east.id))
        XCTAssertEqual(removal.attributes["fromPastureNameSnapshot"], .string("Renamed East"))
        XCTAssertEqual(removal.attributes["toPastureNameSnapshot"], .null)
        XCTAssertEqual(removal.links["animal"], .record(.init(entity: "Animal", id: firstID)))
    }

    func testFieldCheckCompletionRejectsStaleReviewAndLocksPersistedRoster() async throws {
        let assembly = try await makeAssembly()
        let selection = AppCurrentHerdSelection()
        let herds = CoreDataHerdRepository(selection: selection, assembly: assembly)
        let herd = try await herds.createOwnedHerd(named: "Herd")
        try selection.selectAccessibleHerd(herd.id, from: herds.fetchAccessibleHerds())
        let pasture = try CoreDataPastureRepository(selection: selection, assembly: assembly).create(
            input: .init(name: "West", acreage: 20, usableAcreage: 12, targetAcresPerHead: 2)
        )
        let animals = CoreDataAnimalRepository(selection: selection, assembly: assembly)
        let animalID = UUID()
        _ = try await animals.createAnimal(.init(
            animalID: animalID,
            attributes: attributes(name: "Cow", birthDate: Date(timeIntervalSince1970: 1_600_000_000),
                                   pastureID: pasture.id), tags: []
        ))
        let checks = CoreDataFieldCheckRepository(selection: selection, assembly: assembly)
        let id = try await checks.createSession(input: .init(pastureID: pasture.id, startedAt: .now, notes: "Initial"))
        let initial = try XCTUnwrap(checks.fetchSessionDetail(id: id))
        XCTAssertEqual(initial.expectedHeadCountSnapshot, 1)
        let entry = try XCTUnwrap(initial.animalChecks.first)
        XCTAssertEqual(entry.animalID, animalID)
        XCTAssertTrue(entry.wasExpectedAtStart)
        XCTAssertEqual(initial.totalSeen, 0)
        try await checks.updateQuickAnimalTypeCounts(sessionID: id, counts: [entry.animalType: 1])
        XCTAssertEqual(try checks.fetchSessionDetail(id: id)?.totalSeen, 1)
        try await checks.setAnimalCheckCounted(sessionID: id, animalCheckID: entry.id, isCounted: true)
        let counted = try XCTUnwrap(checks.fetchSessionDetail(id: id))
        XCTAssertEqual(counted.totalSeen, 1)
        XCTAssertEqual(counted.individuallyVerifiedCount, 1)
        let stale = FieldCheckCompletionReview(detail: counted, quickCounts: counted.quickAnimalTypeCounts, notes: counted.notes)
        try await checks.setAnimalCheckMissing(sessionID: id, animalCheckID: entry.id, isMissing: true)
        let missing = try XCTUnwrap(checks.fetchSessionDetail(id: id))
        XCTAssertEqual(missing.missingAnimalCount, 1)
        XCTAssertEqual(missing.totalSeen, 0)
        do {
            try await checks.completeSession(id: id, review: stale)
            XCTFail("A stale review must not complete the session.")
        } catch {
            XCTAssertTrue(error is StaleFieldCheckSessionError)
        }
        XCTAssertEqual(try checks.fetchSessionDetail(id: id), missing)
        try await checks.completeSession(id: id, review: .init(
            detail: missing, quickCounts: missing.quickAnimalTypeCounts, notes: missing.notes
        ))
        let completed = try XCTUnwrap(checks.fetchSessionDetail(id: id))
        let completedAt = try XCTUnwrap(completed.completedAt)
        do {
            try await checks.setAnimalCheckCounted(sessionID: id, animalCheckID: entry.id, isCounted: true)
            XCTFail("Completed roster must be locked.")
        } catch FieldCheckRepositoryError.sessionCompleted {}
        XCTAssertEqual(try checks.fetchSessionDetail(id: id), completed)
        try await checks.reopenSession(id: id, expectedCompletedAt: completedAt)
        try await checks.setAnimalCheckCounted(sessionID: id, animalCheckID: entry.id, isCounted: true)
        let reopened = try XCTUnwrap(checks.fetchSessionDetail(id: id))
        XCTAssertNil(reopened.completedAt)
        XCTAssertEqual(reopened.missingAnimalCount, 0)
        XCTAssertEqual(reopened.totalSeen, 1)
        XCTAssertEqual(reopened.animalChecks.map(\.id), [entry.id])
    }
}
