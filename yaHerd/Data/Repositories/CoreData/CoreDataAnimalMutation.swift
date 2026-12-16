@preconcurrency import CoreData
import Foundation

enum CoreDataAnimalRepositoryError: LocalizedError, Equatable, Sendable {
    case pastureNotFound(UUID)
    case parentNotFound(UUID)
    case statusReferenceNotFound(UUID)
    case tagColorNotFound(UUID)
    case existingTagOmitted(UUID)
    case corruptDistinguishingFeatures(animalID: UUID)
    case corruptHealthTreatment(recordID: UUID)
    case missingHealthDate(recordID: UUID)
    case missingHealthAnimalRelationship(recordID: UUID)
    case missingPregnancyAnimalRelationship(recordID: UUID)
    case missingTagAssignmentDate(tagID: UUID)
    case missingAnimalTagNumber(tagID: UUID)
    case missingAnimalEditorRevision(animalID: UUID)
    case missingAnimalHerdRelationship(animalID: UUID)
    case missingAnimalBirthDate(animalID: UUID)
    case missingPregnancyDate(recordID: UUID)
    case missingMovementDate(recordID: UUID)
    case missingMovementAnimalRelationship(recordID: UUID)
    case missingStatusHistoryDate(recordID: UUID)
    case missingStatusHistoryAnimalRelationship(recordID: UUID)
    case invalidAnimalSexRawValue(animalID: UUID, value: String)
    case invalidAnimalStatusRawValue(animalID: UUID, value: String?)
    case invalidPregnancyResultRawValue(checkID: UUID, value: String)
    case invalidStatusHistoryRawValue(recordID: UUID, value: String?)

    var errorDescription: String? {
        switch self {
        case .pastureNotFound:
            return "The selected pasture could not be found."
        case .parentNotFound:
            return "The selected parent animal could not be found."
        case .statusReferenceNotFound:
            return "The selected status reference could not be found."
        case .tagColorNotFound:
            return "The selected tag color could not be found."
        case .existingTagOmitted:
            return "An existing tag is missing from the complete aggregate tag state."
        case .corruptDistinguishingFeatures:
            return "The animal's distinguishing-feature data is corrupt."
        case .corruptHealthTreatment:
            return "A health record has no treatment name."
        case .missingHealthDate:
            return "A health history record has no date."
        case .missingHealthAnimalRelationship:
            return "An imported health record has no animal relationship."
        case .missingPregnancyAnimalRelationship:
            return "An imported pregnancy check has no animal relationship."
        case .missingTagAssignmentDate:
            return "An animal tag has no assignment date."
        case .missingAnimalTagNumber:
            return "An imported animal tag has no number."
        case .missingAnimalEditorRevision:
            return "An animal has no editor revision."
        case .missingAnimalHerdRelationship:
            return "An imported animal has no Herd relationship."
        case .missingAnimalBirthDate:
            return "An imported animal has no birth date."
        case .missingPregnancyDate:
            return "A pregnancy check has no date."
        case .missingMovementDate:
            return "A movement history record has no date."
        case .missingMovementAnimalRelationship:
            return "An imported movement history record has no animal relationship."
        case .missingStatusHistoryDate:
            return "A status history record has no date."
        case .missingStatusHistoryAnimalRelationship:
            return "An imported status history record has no animal relationship."
        case .invalidAnimalSexRawValue:
            return "The animal contains an invalid persisted sex value."
        case .invalidAnimalStatusRawValue:
            return "The animal contains an invalid persisted status value."
        case .invalidPregnancyResultRawValue:
            return "The pregnancy check contains an invalid persisted result value."
        case .invalidStatusHistoryRawValue:
            return "The animal status history contains an invalid persisted status value."
        }
    }
}

enum CoreDataAnimalMutation {
    static func fetchAnimals(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDAnimal] {
        let request = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(format: "herd == %@", herd)
        try validateUnownedImportedAnimals(herd: herd, in: context)
        var animals = Set(try context.fetch(request))
        // Store-qualified fetches can omit newly inserted, not-yet-assigned objects.
        // Include pending animals belonging to this exact Herd root.
        for case let animal as CDAnimal in context.insertedObjects
        where animal.herd === herd && !animal.isDeleted {
            animals.insert(animal)
        }
        let result = Array(animals)
        try validateUniqueApplicationIDs(result, herdID: (try herd.requiredID()))
        return result
    }

    static func fetchAnimals(
        ids: [UUID],
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDAnimal] {
        let uniqueIDs = unique(ids)
        guard !uniqueIDs.isEmpty else {
            return []
        }
        let request = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
        try CoreDataLookup().scope(request, toHerd: herd, in: context)

        let animals: [CDAnimal]
        if !context.hasChanges,
           request.affectedStores?.first?.type == NSSQLiteStoreType,
           !context.registeredObjects.contains(where: { $0 is CDAnimal }) {
            animals = try fetchPersistedAnimals(
                ids: uniqueIDs, request: request, herd: herd, in: context
            )
        } else {
            // Dictionary results do not include pending changes or registered
            // objects' in-memory values. Preserve the managed-object path.
            animals = try fetchAnimals(herd: herd, in: context)
        }

        let byID = Dictionary(uniqueKeysWithValues: try animals.map { (try $0.requiredID(), $0) })
        return uniqueIDs.compactMap { byID[$0] }
    }

    private static func fetchPersistedAnimals(
        ids: [UUID],
        request: NSFetchRequest<CDAnimal>,
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDAnimal] {
        try validateUnownedImportedAnimals(herd: herd, in: context)
        let herdID = try herd.requiredID()

        // Preserve the whole-Herd identity check without materializing every
        // Animal's attributes (including its distinguishing-feature payload).
        let identityRequest = NSFetchRequest<NSDictionary>(entityName: CDAnimal.coreDataEntityName)
        identityRequest.affectedStores = request.affectedStores
        identityRequest.predicate = NSPredicate(format: "herd == %@", herd)
        identityRequest.resultType = .dictionaryResultType
        identityRequest.propertiesToFetch = ["id"]
        identityRequest.includesPendingChanges = false

        var seen = Set<UUID>()
        var duplicate: UUID?
        for row in try context.fetch(identityRequest) {
            guard let id = (row["id"] as? UUID) ?? (row["id"] as? NSUUID).map({ $0 as UUID }) else {
                throw CoreDataPersistenceError.missingApplicationID(entity: CDAnimal.coreDataEntityName)
            }
            if !seen.insert(id).inserted {
                duplicate = id
            }
        }
        if let duplicate {
            throw CoreDataPersistenceError.duplicateApplicationID(
                entity: CDAnimal.coreDataEntityName, id: duplicate, herdID: herdID
            )
        }

        let existingIDs = ids.filter { seen.contains($0) }
        var animals: [CDAnimal] = []
        let batchSize = 250
        for offset in stride(from: 0, to: existingIDs.count, by: batchSize) {
            let batch = existingIDs[offset..<min(offset + batchSize, existingIDs.count)]
            request.predicate = NSPredicate(
                format: "herd == %@ AND id IN %@", herd, batch.map { $0 as NSUUID }
            )
            animals.append(contentsOf: try context.fetch(request))
        }
        try validateUniqueApplicationIDs(animals, herdID: herdID)

        // If a concurrent store change altered the targets between the
        // identity scan and the object fetches, resolve against one full fetch.
        guard Set(try animals.map { try $0.requiredID() }) == Set(existingIDs) else {
            return try fetchAnimals(herd: herd, in: context)
        }
        return animals
    }

    static func validateUniqueApplicationIDs<Object>(
        _ objects: [Object],
        herdID: UUID
    ) throws
    where Object: NSManagedObject & CoreDataHerdOwnedManagedObject {
        var grouped: [UUID: [Object]] = [:]
        for object in objects {
            let id = try object.requiredID()
            guard object.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: Object.coreDataEntityName,
                    id: id,
                    expectedHerdID: herdID,
                    actualHerdID: object.herd?.id
                )
            }
            grouped[id, default: []].append(object)
        }
        if let duplicate = grouped.first(where: { $0.value.count > 1 }) {
            throw CoreDataPersistenceError.duplicateApplicationID(
                entity: Object.coreDataEntityName,
                id: duplicate.key,
                herdID: herdID
            )
        }
    }

    // CloudKit may import clinical history before its Animal link.
    // Reject incomplete inverses rather than displaying or mutating partial history.
    static func validateLinkedClinicalHistory(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        try validateLinkedImportedHistoryHerdOwnership(herd: herd, in: context)
        let healthRequest = NSFetchRequest<CDHealthRecord>(
            entityName: CDHealthRecord.coreDataEntityName
        )
        try CoreDataLookup().scope(healthRequest, toHerd: herd, in: context)
        healthRequest.predicate = NSPredicate(format: "herd == %@ AND animal == nil", herd)
        healthRequest.fetchLimit = 1
        if let record = try context.fetch(healthRequest).first {
            throw CoreDataAnimalRepositoryError.missingHealthAnimalRelationship(
                recordID: (try record.requiredID())
            )
        }

        let pregnancyRequest = NSFetchRequest<CDPregnancyCheck>(
            entityName: CDPregnancyCheck.coreDataEntityName
        )
        try CoreDataLookup().scope(pregnancyRequest, toHerd: herd, in: context)
        pregnancyRequest.predicate = NSPredicate(format: "herd == %@ AND animal == nil", herd)
        pregnancyRequest.fetchLimit = 1
        if let check = try context.fetch(pregnancyRequest).first {
            throw CoreDataAnimalRepositoryError.missingPregnancyAnimalRelationship(
                recordID: (try check.requiredID())
            )
        }
    }

    private static func validationStore(
        for herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> NSPersistentStore? {
        if herd.isInserted {
            // A temporary Herd has no authoritative CloudKit store. Match
            // CoreDataLookup.scope: permit local single-store validation, but
            // never let nil affectedStores scan private and shared stores.
            guard let stores = context.persistentStoreCoordinator?.persistentStores,
                  stores.count == 1,
                  let store = stores.first else {
                throw CoreDataPersistenceError.unresolvedHerdStore(
                    id: try herd.requiredID()
                )
            }
            return store
        }
        guard let store = try CoreDataLookup().store(
            forHerdID: (try herd.requiredID()),
            in: context
        ) else {
            throw HerdRepositoryError.missingHerd
        }
        return store
    }

    // A record may import through its Animal or Working Session before the Herd link.
    // Reject incomplete scoped projections and writes until ownership arrives.
    static func validateUnownedImportedAnimals(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        // An Animal may import before its Herd link; never silently hide or mutate it.
        let request = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
        request.predicate = NSPredicate(format: "herd == nil")
        request.fetchLimit = 1
        request.affectedStores = try validationStore(for: herd, in: context).map { [$0] }
        if let animal = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDAnimal.coreDataEntityName,
                id: (try animal.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }
    }

    static func validateUnownedImportedPastures(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        // A Pasture may arrive before its Herd link. Block Herd-scoped reads
        // and writes until the ownership relationship is restored.
        let request = NSFetchRequest<CDPasture>(
            entityName: CDPasture.coreDataEntityName
        )
        request.predicate = NSPredicate(format: "herd == nil")
        request.fetchLimit = 1
        request.affectedStores = try validationStore(for: herd, in: context).map { [$0] }
        if let pasture = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDPasture.coreDataEntityName,
                id: (try pasture.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }
    }

    static func validateLinkedImportedHistoryHerdOwnership(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        try validateUnownedImportedPastures(herd: herd, in: context)
        try validateUnownedImportedAnimals(herd: herd, in: context)
        let store = try validationStore(for: herd, in: context)
        // CloudKit can import a Working session through a Pasture, Animal or
        // historical child before its direct Herd relationship. Never hide it
        // behind Herd-qualified queries or permit destructive edits.
        let sessionRequest = NSFetchRequest<CDWorkingSession>(
            entityName: CDWorkingSession.coreDataEntityName
        )
        sessionRequest.affectedStores = store.map { [$0] }
        sessionRequest.predicate = NSPredicate(
            format: """
            herd == nil AND (
                sourcePasture.herd == %@ OR
                SUBQUERY(activeAnimals, $animal, $animal.herd == %@).@count > 0 OR
                SUBQUERY(queueItems, $item, $item.herd == %@).@count > 0 OR
                SUBQUERY(treatmentRecords, $record, $record.herd == %@).@count > 0 OR
                SUBQUERY(healthRecords, $record, $record.herd == %@).@count > 0 OR
                SUBQUERY(pregnancyChecks, $check, $check.herd == %@).@count > 0
            )
            """,
            herd, herd, herd, herd, herd, herd
        )
        sessionRequest.fetchLimit = 1
        if let session = try context.fetch(sessionRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingSession.coreDataEntityName,
                id: (try session.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        // A session without direct Herd, Pasture or Animal ownership must not
        // become visible merely because another ownerless child imported first.
        // Only child links to an owned Herd, Animal or Pasture establish a scope.
        sessionRequest.predicate = NSPredicate(format: "herd == nil AND sourcePasture == nil")
        sessionRequest.fetchLimit = 0
        for session in try context.fetch(sessionRequest)
        where (session.activeAnimals?.count ?? 0) == 0 {
            let linkedChildren =
                (session.queueItems?.count ?? 0) +
                (session.treatmentRecords?.count ?? 0) +
                (session.healthRecords?.count ?? 0) +
                (session.pregnancyChecks?.count ?? 0)
            let hasOwnerlessChild =
                ((session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? []).contains {
                    $0.herd == nil && $0.animal == nil &&
                    $0.collectedFromPasture == nil && $0.destinationPasture == nil
                } ||
                ((session.treatmentRecords?.allObjects as? [CDWorkingTreatmentRecord]) ?? [])
                    .contains { $0.herd == nil && $0.animal == nil } ||
                ((session.healthRecords?.allObjects as? [CDHealthRecord]) ?? [])
                    .contains { $0.herd == nil && $0.animal == nil } ||
                ((session.pregnancyChecks?.allObjects as? [CDPregnancyCheck]) ?? [])
                    .contains { $0.herd == nil && $0.animal == nil && $0.sire == nil }
            if linkedChildren == 0 || hasOwnerlessChild {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDWorkingSession.coreDataEntityName,
                    id: (try session.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
                )
            }
        }
        let statusRequest = NSFetchRequest<CDStatusRecord>(
            entityName: CDStatusRecord.coreDataEntityName
        )
        statusRequest.affectedStores = store.map { [$0] }
        statusRequest.predicate = NSPredicate(
            format: "herd == nil AND animal.herd == %@", herd
        )
        statusRequest.fetchLimit = 1
        if let record = try context.fetch(statusRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDStatusRecord.coreDataEntityName,
                id: (try record.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        let healthRequest = NSFetchRequest<CDHealthRecord>(
            entityName: CDHealthRecord.coreDataEntityName
        )
        healthRequest.affectedStores = store.map { [$0] }
        healthRequest.predicate = NSPredicate(
            format: "herd == nil AND (animal.herd == %@ OR workingSession.herd == %@)",
            herd, herd
        )
        healthRequest.fetchLimit = 1
        if let record = try context.fetch(healthRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDHealthRecord.coreDataEntityName,
                id: (try record.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        let pregnancyRequest = NSFetchRequest<CDPregnancyCheck>(
            entityName: CDPregnancyCheck.coreDataEntityName
        )
        pregnancyRequest.affectedStores = store.map { [$0] }
        pregnancyRequest.predicate = NSPredicate(
            format: "herd == nil AND (animal.herd == %@ OR workingSession.herd == %@ OR sire.herd == %@)",
            herd, herd, herd
        )
        pregnancyRequest.fetchLimit = 1
        if let check = try context.fetch(pregnancyRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDPregnancyCheck.coreDataEntityName,
                id: (try check.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }
        // CloudKit can import a treatment before its direct Herd relationship.
        // Follow its session or animal link so scoped history and edits cannot
        // silently omit the linked treatment while ownership is incomplete.
        let treatmentRequest = NSFetchRequest<CDWorkingTreatmentRecord>(
            entityName: CDWorkingTreatmentRecord.coreDataEntityName
        )
        treatmentRequest.affectedStores = store.map { [$0] }
        treatmentRequest.predicate = NSPredicate(
            format: "herd == nil AND (animal.herd == %@ OR session.herd == %@)",
            herd, herd
        )
        treatmentRequest.fetchLimit = 1
        if let record = try context.fetch(treatmentRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingTreatmentRecord.coreDataEntityName,
                id: (try record.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        // A treatment with none of its three ownership links cannot be scoped
        // to any Herd. Conservatively reject reads and writes until one arrives
        // instead of permitting unrelated data mutations to conceal it.
        treatmentRequest.predicate = NSPredicate(
            format: "herd == nil AND animal == nil AND session == nil"
        )
        if let record = try context.fetch(treatmentRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingTreatmentRecord.coreDataEntityName,
                id: (try record.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        // A Working queue item may import via its session, animal or pasture
        // before its direct Herd relationship. Do not silently omit it from
        // Herd-qualified reads or permit session deletion while it is unlinked.
        let queueRequest = NSFetchRequest<CDWorkingQueueItem>(
            entityName: CDWorkingQueueItem.coreDataEntityName
        )
        queueRequest.affectedStores = store.map { [$0] }
        queueRequest.predicate = NSPredicate(
            format: """
            herd == nil AND (
                session.herd == %@ OR animal.herd == %@ OR
                collectedFromPasture.herd == %@ OR destinationPasture.herd == %@
            )
            """,
            herd, herd, herd, herd
        )
        queueRequest.fetchLimit = 1
        if let item = try context.fetch(queueRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingQueueItem.coreDataEntityName,
                id: (try item.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }

        // With none of its links imported, ownership is unknowable. Block
        // dependent reads/writes rather than mistake a pending import for
        // empty Working data or allow sample data to overwrite its place.
        queueRequest.predicate = NSPredicate(
            format: """
            herd == nil AND session == nil AND animal == nil AND
            collectedFromPasture == nil AND destinationPasture == nil
            """
        )
        if let item = try context.fetch(queueRequest).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingQueueItem.coreDataEntityName,
                id: (try item.requiredID()), expectedHerdID: (try herd.requiredID()), actualHerdID: nil
            )
        }
    }

    // An imported reference can be linked to a Herd's animal before its Herd link arrives.
    // Do not allow a write to erase that relationship or silently omit the reference.
    static func validateLinkedStatusReferences(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: "herd == %@ AND statusReference != nil AND statusReference.herd == nil",
            herd
        )
        request.fetchLimit = 1
        if let animal = try context.fetch(request).first,
           let reference = animal.statusReference {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDAnimalStatusReference.coreDataEntityName,
                id: (try reference.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }
    }

    // A movement can arrive through its Animal before the Herd relationship imports.
    // Prevent writes that would mutate or delete history while ownership is incomplete.
    static func validateLinkedMovementRecords(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<CDMovementRecord>(
            entityName: CDMovementRecord.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: "herd == nil AND animal.herd == %@",
            herd
        )
        request.fetchLimit = 1
        if let record = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDMovementRecord.coreDataEntityName,
                id: (try record.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }
    }

    // A tag can arrive with a linked Animal or Color before its Herd link.
    // Refuse writes that would omit, remap, or delete this incomplete record.
    static func validateLinkedAnimalTags(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<CDAnimalTag>(entityName: CDAnimalTag.coreDataEntityName)
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: "herd == nil AND (animal.herd == %@ OR color.herd == %@)",
            herd,
            herd
        )
        request.fetchLimit = 1
        if let tag = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDAnimalTag.coreDataEntityName,
                id: (try tag.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }

        // A Color may arrive before its Herd link. A Tag already owned by this
        // Herd is evidence of that incomplete graph even when the Color itself
        // is absent from all Herd-scoped color queries.
        let colorRequest = NSFetchRequest<CDAnimalTag>(entityName: CDAnimalTag.coreDataEntityName)
        try CoreDataLookup().scope(colorRequest, toHerd: herd, in: context)
        colorRequest.predicate = NSPredicate(
            format: "color != nil AND color.herd == nil AND (herd == %@ OR animal.herd == %@)",
            herd,
            herd
        )
        colorRequest.fetchLimit = 1
        if let tag = try context.fetch(colorRequest).first,
           let color = tag.color {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDTagColorDefinition.coreDataEntityName,
                id: (try color.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }
    }

    static func requiredEditorRevision(_ animal: CDAnimal) throws -> UUID {
        guard let revision = animal.editorRevision else {
            throw CoreDataAnimalRepositoryError.missingAnimalEditorRevision(animalID: (try animal.requiredID()))
        }
        return revision
    }

    static func validateOwnedGraphIdentity(_ animal: CDAnimal) throws {
        _ = try requiredEditorRevision(animal)
        _ = try CoreDataAnimalProjection.birthDate(animal)
        _ = try CoreDataAnimalProjection.status(animal)
        guard let herdID = animal.herd?.id else {
            throw CoreDataAnimalRepositoryError.missingAnimalHerdRelationship(animalID: (try animal.requiredID()))
        }
        let tags = CoreDataAnimalProjection.managedTags(animal)
        try validateUniqueApplicationIDs(tags, herdID: herdID)
        for tag in tags {
            _ = try CoreDataAnimalProjection.tagNumber(tag)
            _ = try CoreDataAnimalProjection.tagAssignmentDate(tag)
        }
        try validateUniqueApplicationIDs(
            CoreDataAnimalProjection.managedMovementRecords(animal),
            herdID: herdID
        )
        try validateUniqueApplicationIDs(
            CoreDataAnimalProjection.managedStatusRecords(animal),
            herdID: herdID
        )
        try validateUniqueApplicationIDs(
            CoreDataAnimalProjection.managedHealthRecords(animal),
            herdID: herdID
        )
        try validateUniqueApplicationIDs(
            CoreDataAnimalProjection.managedPregnancyChecks(animal),
            herdID: herdID
        )
        try validateUniqueApplicationIDs(
            CoreDataAnimalProjection.managedMaternalOffspring(animal),
            herdID: herdID
        )
    }

    static func resolvePasture(
        id: UUID?,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDPasture? {
        guard let id else {
            return nil
        }
        guard let pasture = try lookup.herdOwned(
            CDPasture.self,
            id: id,
            herdID: herdID,
            in: context
        ) else {
            throw CoreDataAnimalRepositoryError.pastureNotFound(id)
        }
        return pasture
    }

    static func resolveAnimal(
        id: UUID?,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDAnimal? {
        guard let id else {
            return nil
        }
        guard let animal = try lookup.herdOwned(
            CDAnimal.self,
            id: id,
            herdID: herdID,
            in: context
        ) else {
            throw CoreDataAnimalRepositoryError.parentNotFound(id)
        }
        return animal
    }

    static func resolveStatusReference(
        id: UUID?,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDAnimalStatusReference? {
        guard let id else {
            return nil
        }
        guard let reference = try lookup.herdOwned(
            CDAnimalStatusReference.self,
            id: id,
            herdID: herdID,
            in: context
        ) else {
            throw CoreDataAnimalRepositoryError.statusReferenceNotFound(id)
        }
        guard let value = reference.baseStatusRawValue,
              AnimalStatus(rawValue: value) != nil else {
            throw CoreDataAnimalStatusReferenceRepositoryError.invalidBaseStatus(
                referenceID: (try reference.requiredID()),
                value: reference.baseStatusRawValue
            )
        }
        _ = try CoreDataAnimalProjection.statusReferenceName(reference)
        return reference
    }

    static func resolveTagColor(
        id: UUID?,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDTagColorDefinition? {
        guard let id else {
            return nil
        }
        if let persisted = try lookup.herdOwned(
            CDTagColorDefinition.self,
            id: id,
            herdID: (try herd.requiredID()),
            in: context
        ) {
            return persisted
        }

        guard var builtIn = stableBuiltIns().first(where: { $0.id == id }) else {
            throw CoreDataAnimalRepositoryError.tagColorNotFound(id)
        }

        let colorRequest = NSFetchRequest<CDTagColorDefinition>(
            entityName: CDTagColorDefinition.coreDataEntityName
        )
        try CoreDataLookup().scope(colorRequest, toHerd: herd, in: context)
        colorRequest.predicate = NSPredicate(format: "herd == %@", herd)
        let persistedColors = try context.fetch(colorRequest)
        if persistedColors.contains(where: { !$0.isHidden && $0.isDefault }) {
            builtIn.isDefault = false
        }

        let color = CDTagColorDefinition(context: context)
        color.id = builtIn.id
        color.name = builtIn.name
        color.prefix = builtIn.prefix
        color.red = builtIn.rgba.r
        color.green = builtIn.rgba.g
        color.blue = builtIn.rgba.b
        color.alpha = builtIn.rgba.a
        color.sortOrder = Int64(builtIn.sortOrder)
        color.isHidden = false
        color.isDefault = builtIn.isDefault
        color.createdAt = builtIn.createdAt
        color.updatedAt = builtIn.updatedAt
        color.herd = herd
        return color
    }

    static func validateAnimal(
        birthDate: Date,
        status: AnimalStatus,
        saleDate: Date?,
        deathDate: Date?,
        animalID: UUID?,
        sire: CDAnimal?,
        dam: CDAnimal?
    ) throws {
        try ValidationService.validateAnimal(
            ValidationService.AnimalValidationRules(
                birthDate: birthDate,
                status: status,
                saleDate: saleDate,
                deathDate: deathDate,
                animalID: animalID,
                sireID: sire?.id,
                sireSex: try sire.map { try CoreDataAnimalProjection.sex($0) },
                damID: dam?.id,
                damSex: try dam.map { try CoreDataAnimalProjection.sex($0) }
            )
        )
    }

    static func validateTagState(_ tags: [AnimalTagTransactionState]) throws {
        guard Set(tags.map(\.id)).count == tags.count else {
            throw AnimalAggregateTransactionError.duplicateTagApplicationIDs
        }

        let activeTags = tags.filter(\.isActive)
        let activePrimaryCount = activeTags.filter(\.isPrimary).count

        if tags.contains(where: { !$0.isActive && $0.isPrimary }) {
            throw AnimalAggregateTransactionError.inactiveTagCannotBePrimary
        }
        if !activeTags.isEmpty && activePrimaryCount == 0 {
            throw AnimalAggregateTransactionError.activeTagsRequirePrimary
        }
        if activePrimaryCount > 1 {
            throw AnimalAggregateTransactionError.multipleActivePrimaryTags
        }
    }

    static func aggregateAttributes(_ animal: CDAnimal) throws -> AnimalAggregateAttributes {
        AnimalAggregateAttributes(
            name: animal.name,
            sex: try CoreDataAnimalProjection.sex(animal),
            birthDate: try CoreDataAnimalProjection.birthDate(animal),
            status: try CoreDataAnimalProjection.status(animal),
            pastureID: animal.currentPasture?.id,
            sireID: animal.sire?.id,
            damID: animal.dam?.id,
            distinguishingFeatures: try CoreDataAnimalProjection.distinguishingFeatures(animal)
                .normalizedDistinguishingFeatureOrder,
            saleDate: animal.saleDate,
            salePrice: animal.salePrice?.doubleValue,
            reasonSold: animal.reasonSold,
            deathDate: animal.deathDate,
            causeOfDeath: animal.causeOfDeath,
            statusReferenceID: animal.statusReference?.id
        )
    }

    static func aggregateTagStates(_ animal: CDAnimal) throws -> [AnimalTagTransactionState] {
        try CoreDataAnimalProjection.managedTags(animal)
            .map { tag in
                AnimalTagTransactionState(
                    id: (try tag.requiredID()),
                    number: try CoreDataAnimalProjection.tagNumber(tag),
                    colorID: tag.color?.id,
                    isPrimary: tag.isPrimary,
                    isActive: tag.isActive
                )
            }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    static func applyAggregateAttributes(
        _ attributes: AnimalAggregateAttributes,
        to animal: CDAnimal,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext,
        mutationDate: Date
    ) throws -> Bool {
        let oldAttributes = try aggregateAttributes(animal)
        let oldStatus = try CoreDataAnimalProjection.status(animal)
        let oldPasture = animal.currentPasture

        let pasture = try resolvePasture(
            id: attributes.pastureID,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )
        let sire = try resolveAnimal(
            id: attributes.sireID,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )
        let dam = try resolveAnimal(
            id: attributes.damID,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )
        let statusReference = try resolveStatusReference(
            id: attributes.statusReferenceID,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )

        try validateAnimal(
            birthDate: attributes.birthDate,
            status: attributes.status,
            saleDate: attributes.saleDate,
            deathDate: attributes.deathDate,
            animalID: (try animal.requiredID()),
            sire: sire,
            dam: dam
        )

        animal.name = attributes.name
        animal.sexRawValue = attributes.sex.rawValue
        animal.birthDate = attributes.birthDate
        animal.sire = sire
        animal.dam = dam
        animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures(
            attributes.distinguishingFeatures
        )
        animal.statusReference = statusReference

        let normalizedStatus = AnimalStatusTransitionService.normalizedState(
            status: attributes.status,
            saleDate: attributes.saleDate,
            salePrice: attributes.salePrice,
            reasonSold: attributes.reasonSold,
            deathDate: attributes.deathDate,
            causeOfDeath: attributes.causeOfDeath,
            statusReferenceID: attributes.statusReferenceID,
            effectiveDate: AnimalStatusTransitionService.effectiveDate(
                for: attributes.status,
                saleDate: attributes.saleDate,
                deathDate: attributes.deathDate,
                now: mutationDate
            )
        )
        applyStatusState(normalizedStatus, reference: statusReference, to: animal)

        if oldPasture?.id != pasture?.id {
            try move(
                animal,
                to: pasture,
                herd: herd,
                in: context,
                at: mutationDate
            )
        }

        if oldStatus != attributes.status {
            try appendStatusRecord(
                animal: animal,
                oldStatus: oldStatus,
                newStatus: attributes.status,
                herd: herd,
                in: context,
                at: mutationDate
            )
        }

        return oldAttributes != (try aggregateAttributes(animal))
    }

    static func reconcileAggregateTags(
        _ desired: [AnimalTagTransactionState],
        for animal: CDAnimal,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext,
        mutationDate: Date
    ) throws -> Bool {
        try validateTagState(desired)

        let existing = CoreDataAnimalProjection.managedTags(animal)
        let desiredIDs = Set(desired.map(\.id))
        for tag in existing where !desiredIDs.contains(try tag.requiredID()) {
            throw CoreDataAnimalRepositoryError.existingTagOmitted((try tag.requiredID()))
        }

        let before = try aggregateTagStates(animal)
        var existingGroups: [UUID: [CDAnimalTag]] = [:]
        for tag in existing {
            existingGroups[try tag.requiredID(), default: []].append(tag)
        }
        if let duplicate = existingGroups.first(where: { $0.value.count > 1 }) {
            throw CoreDataPersistenceError.duplicateApplicationID(
                entity: CDAnimalTag.coreDataEntityName,
                id: duplicate.key,
                herdID: (try herd.requiredID())
            )
        }
        let existingByID = existingGroups.compactMapValues(\.first)

        for state in desired {
            let color = try resolveTagColor(
                id: state.colorID,
                herd: herd,
                lookup: lookup,
                in: context
            )

            if let tag = existingByID[state.id] {
                let wasActive = tag.isActive
                tag.number = state.number
                tag.color = color
                tag.isPrimary = state.isPrimary
                tag.isActive = state.isActive

                if state.isActive {
                    tag.removedAt = nil
                } else if wasActive {
                    tag.removedAt = mutationDate
                } else if tag.removedAt == nil {
                    tag.removedAt = mutationDate
                }
            } else {
                if try lookup.herdOwned(
                    CDAnimalTag.self,
                    id: state.id,
                    herdID: (try herd.requiredID()),
                    in: context
                ) != nil {
                    throw CoreDataPersistenceError.duplicateApplicationID(
                        entity: CDAnimalTag.coreDataEntityName,
                        id: state.id,
                        herdID: (try herd.requiredID())
                    )
                }

                let tag = CDAnimalTag(context: context)
                tag.id = state.id
                tag.number = state.number
                tag.isPrimary = state.isPrimary
                tag.isActive = state.isActive
                tag.assignedAt = mutationDate
                tag.removedAt = state.isActive ? nil : mutationDate
                tag.color = color
                tag.animal = animal
                tag.herd = herd
            }
        }

        return before != (try aggregateTagStates(animal))
    }

    static func move(
        _ animal: CDAnimal,
        to pasture: CDPasture?,
        herd: CDHerd,
        in context: NSManagedObjectContext,
        at date: Date
    ) throws {
        let source = animal.currentPasture
        let sourceID = try source.map { try $0.requiredID() }
        let destinationID = try pasture.map { try $0.requiredID() }
        guard sourceID != destinationID else {
            return
        }
        let sourceName = try source.map { try $0.validatedName() }
        let destinationName = try pasture.map { try $0.validatedName() }

        let movement = CDMovementRecord(context: context)
        movement.id = try uniqueID(
            for: CDMovementRecord.self,
            herdID: (try herd.requiredID()),
            lookup: CoreDataLookup(),
            in: context
        )
        movement.date = date
        movement.fromPastureIDSnapshot = sourceID
        movement.fromPastureNameSnapshot = sourceName
        movement.toPastureIDSnapshot = destinationID
        movement.toPastureNameSnapshot = destinationName
        movement.herd = herd
        movement.animal = animal

        animal.currentPasture = pasture
        animal.activeWorkingSession = nil
    }

    static func appendStatusRecord(
        animal: CDAnimal,
        oldStatus: AnimalStatus,
        newStatus: AnimalStatus,
        herd: CDHerd,
        in context: NSManagedObjectContext,
        at date: Date
    ) throws {
        guard oldStatus != newStatus else {
            return
        }

        let record = CDStatusRecord(context: context)
        record.id = try uniqueID(
            for: CDStatusRecord.self,
            herdID: (try herd.requiredID()),
            lookup: CoreDataLookup(),
            in: context
        )
        record.date = date
        record.oldStatusRawValue = oldStatus.rawValue
        record.newStatusRawValue = newStatus.rawValue
        record.herd = herd
        record.animal = animal
    }

    static func applyStatusState(
        _ state: AnimalStatusState,
        reference: CDAnimalStatusReference?,
        to animal: CDAnimal
    ) {
        animal.statusRawValue = state.status.rawValue
        animal.saleDate = state.saleDate
        animal.salePrice = state.salePrice.map(NSNumber.init(value:))
        animal.reasonSold = state.reasonSold
        animal.deathDate = state.deathDate
        animal.causeOfDeath = state.causeOfDeath
        animal.statusReference = reference
    }

    static func applyArchiveState(
        _ state: AnimalArchiveState,
        to animal: CDAnimal
    ) -> Bool {
        let changed = animal.isArchived != state.isArchived
            || animal.archivedAt != state.archivedAt
            || animal.archiveReason != state.reason

        animal.isArchived = state.isArchived
        animal.archivedAt = state.archivedAt
        animal.archiveReason = state.reason
        return changed
    }

    static func enforceActivePrimary(
        in tags: [CDAnimalTag],
        preferredPrimaryID: UUID? = nil,
        excludedFallbackID: UUID? = nil
    ) throws {
        let active = tags.filter(\.isActive)
        guard !active.isEmpty else {
            for tag in tags {
                tag.isPrimary = false
            }
            return
        }

        if let preferredPrimaryID,
           (try active.contains(where: { try $0.requiredID() == preferredPrimaryID })) {
            for tag in tags {
                tag.isPrimary = tag.isActive && tag.id == preferredPrimaryID
            }
            return
        }

        let actualPrimaries = active.filter(\.isPrimary)
        if actualPrimaries.count == 1 {
            for tag in tags where !tag.isActive {
                tag.isPrimary = false
            }
            return
        }

        let fallbackPool: [CDAnimalTag]
        let excludingRequested = try active.filter { try $0.requiredID() != excludedFallbackID }
        fallbackPool = excludingRequested.isEmpty ? active : excludingRequested

        let orderedIDs = AnimalTagService.activeTags(
            try fallbackPool.map(CoreDataAnimalProjection.tagState)
        ).map(\.id)
        let selectedID = orderedIDs.first

        for tag in tags {
            tag.isPrimary = tag.isActive && tag.id == selectedID
        }
    }

    static func rotateRevision(_ animal: CDAnimal) throws {
        _ = try requiredEditorRevision(animal)
        _ = try CoreDataAnimalProjection.birthDate(animal)
        _ = try CoreDataAnimalProjection.status(animal)
        _ = try aggregateTagStates(animal)
        animal.editorRevision = UUID()
    }

    static func uniqueID<Object>(
        for type: Object.Type,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> UUID
    where Object: NSManagedObject & CoreDataHerdOwnedManagedObject {
        while true {
            let id = UUID()
            if try lookup.herdOwned(
                type,
                id: id,
                herdID: herdID,
                in: context
            ) == nil {
                return id
            }
        }
    }

    static func inferSingleSire(
        pastureID: UUID?,
        excluding excludedAnimalID: UUID?,
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> CDAnimal? {
        guard let pastureID else {
            return nil
        }
        // Inferred sires are persisted. A missing castration relationship must
        // not turn an imported steer into a presumed bull.
        try validateLinkedClinicalHistory(herd: herd, in: context)

        let animals = try fetchAnimals(herd: herd, in: context)
        let candidates = try animals.map {
            AnimalSireCandidate(
                id: try $0.requiredID(),
                pastureID: $0.currentPasture?.id,
                sex: try CoreDataAnimalProjection.sex($0),
                birthDate: try CoreDataAnimalProjection.birthDate($0),
                status: try CoreDataAnimalProjection.status($0),
                isArchived: $0.isArchived,
                animalType: try CoreDataAnimalProjection.animalType($0)
            )
        }

        guard let inferredID = AnimalSireInferencePolicy().inferSireID(
            from: candidates,
            pastureID: pastureID,
            excluding: excludedAnimalID
        ) else {
            return nil
        }
        return try animals.first { try $0.requiredID() == inferredID }
    }

    static func stableBuiltIns() -> [TagColorSnapshot] {
        let stableTimestamp = Date(timeIntervalSince1970: 0)
        return TagColorDefaults.seedDefaultColors().map {
            var snapshot = $0
            snapshot.createdAt = stableTimestamp
            snapshot.updatedAt = stableTimestamp
            return snapshot
        }
    }

    static func unique(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}
