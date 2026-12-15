@preconcurrency import CoreData
import Foundation
import XCTest
@testable import yaHerd

@MainActor
final class AnimalClinicalProjectionTests: XCTestCase {
    func testSummaryUsesLatestClinicalDatesAndStablePregnancyTieBreak() async throws {
        let assembly = try await CoreDataPersistenceAssembly.inMemory()
        let context = try assembly.contextFactory.makeWriteContext()

        let result = try await context.perform {
            let animal = try Self.makeAnimal(in: context)
            let birthDate = Date(timeIntervalSince1970: 1_500_000_000)
            let oldDate = Date(timeIntervalSince1970: 1_600_000_000)
            let latestDate = Date(timeIntervalSince1970: 1_700_000_000)
            let dueDate = Date(timeIntervalSince1970: 1_720_000_000)

            _ = Self.health(" Banded ", date: oldDate, animal: animal, context: context)
            _ = Self.health("Vaccination", date: latestDate, animal: animal, context: context)
            _ = Self.pregnancy(.open, id: UUID(), date: oldDate, animal: animal, context: context)
            _ = Self.pregnancy(
                .open, id: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!,
                date: latestDate, animal: animal, context: context
            )
            let chosen = Self.pregnancy(
                .pregnant, id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                date: latestDate, animal: animal, context: context
            )
            chosen.dueDate = dueDate

            animal.sexRawValue = Sex.male.rawValue
            let male = try CoreDataAnimalProjection.summary(animal, now: latestDate)
            animal.sexRawValue = Sex.female.rawValue
            let female = try CoreDataAnimalProjection.summary(animal, now: latestDate)
            XCTAssertEqual(male.birthDate, birthDate)
            XCTAssertEqual(male.animalType, .steer)
            XCTAssertEqual(female.animalType, .heifer)
            return female
        }

        XCTAssertEqual(result.lastTreatmentDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(result.lastPregnancyCheckDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(result.lastPregnancyStatus, .pregnant)
        XCTAssertEqual(result.expectedCalvingDate, Date(timeIntervalSince1970: 1_720_000_000))
    }

    func testSummaryStillRejectsInvalidHistoryOutsideDisplayedResult() async throws {
        let assembly = try await CoreDataPersistenceAssembly.inMemory()
        let context = try assembly.contextFactory.makeWriteContext()

        try await context.perform {
            let animal = try Self.makeAnimal(in: context)
            let oldDate = Date(timeIntervalSince1970: 1_600_000_000)
            let latestDate = Date(timeIntervalSince1970: 1_700_000_000)
            _ = Self.health("Castration", date: latestDate, animal: animal, context: context)
            let older = Self.health("Vaccination", date: oldDate, animal: animal, context: context)
            let olderID = try older.requiredID()

            older.treatment = nil
            XCTAssertThrowsError(try CoreDataAnimalProjection.summary(animal)) { error in
                XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .corruptHealthTreatment(recordID: olderID))
            }
            older.treatment = "Vaccination"
            older.date = nil
            XCTAssertThrowsError(try CoreDataAnimalProjection.summary(animal)) { error in
                XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .missingHealthDate(recordID: olderID))
            }
            older.date = oldDate

            _ = Self.pregnancy(.pregnant, id: UUID(), date: latestDate, animal: animal, context: context)
            let undatedID = UUID()
            let undated = Self.pregnancy(.open, id: undatedID, date: oldDate, animal: animal, context: context)
            undated.date = nil
            XCTAssertThrowsError(try CoreDataAnimalProjection.summary(animal)) { error in
                XCTAssertEqual(error as? CoreDataAnimalRepositoryError, .missingPregnancyDate(recordID: undatedID))
            }
        }
    }

    private nonisolated static func makeAnimal(in context: NSManagedObjectContext) throws -> CDAnimal {
        let herd = CDHerd(context: context)
        herd.id = UUID()
        let animal = CDAnimal(context: context)
        animal.id = UUID()
        animal.editorRevision = UUID()
        animal.name = "Animal"
        animal.birthDate = Date(timeIntervalSince1970: 1_500_000_000)
        animal.sexRawValue = Sex.male.rawValue
        animal.statusRawValue = AnimalStatus.active.rawValue
        animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures([])
        animal.herd = herd
        return animal
    }

    private nonisolated static func health(
        _ treatment: String, date: Date, animal: CDAnimal, context: NSManagedObjectContext
    ) -> CDHealthRecord {
        let record = CDHealthRecord(context: context)
        record.id = UUID()
        record.treatment = treatment
        record.date = date
        record.animal = animal
        record.herd = animal.herd
        return record
    }

    private nonisolated static func pregnancy(
        _ result: PregnancyResult, id: UUID, date: Date, animal: CDAnimal, context: NSManagedObjectContext
    ) -> CDPregnancyCheck {
        let check = CDPregnancyCheck(context: context)
        check.id = id
        check.resultRawValue = result.rawValue
        check.date = date
        check.animal = animal
        check.herd = animal.herd
        return check
    }
}
