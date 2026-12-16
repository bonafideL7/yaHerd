@preconcurrency import CoreData
import Foundation

@MainActor
final class CoreDataAnimalRepository:
    AnimalRepository,
    AnimalAggregateEditReading,
    AnimalAggregateTransactionWriting
{
    private let selection: any CurrentHerdSelectionReading
    private let contextFactory: CoreDataContextFactory
    private let transactionExecutor: CoreDataTransactionExecutor
    private let animalWriteBoundary: CoreDataAnimalWriteBoundary
    private let aggregateWriteGate: CoreDataAsyncSerialGate
    private let pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator
    private let coordinationID: UUID
    private let statusReferenceRepository: CoreDataAnimalStatusReferenceRepository
    private nonisolated let lookup: CoreDataLookup

    init(
        selection: any CurrentHerdSelectionReading,
        contextFactory: CoreDataContextFactory,
        transactionExecutor: CoreDataTransactionExecutor,
        animalWriteBoundary: CoreDataAnimalWriteBoundary,
        aggregateWriteGate: CoreDataAsyncSerialGate,
        pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator,
        coordinationID: UUID,
        lookup: CoreDataLookup
    ) {
        self.selection = selection
        self.contextFactory = contextFactory
        self.transactionExecutor = transactionExecutor
        self.animalWriteBoundary = animalWriteBoundary
        self.aggregateWriteGate = aggregateWriteGate
        self.pastureResidentWriteCoordinator = pastureResidentWriteCoordinator
        self.coordinationID = coordinationID
        self.statusReferenceRepository = CoreDataAnimalStatusReferenceRepository(
            selection: selection,
            contextFactory: contextFactory,
            lookup: lookup
        )
        self.lookup = lookup
    }

    convenience init(
        selection: any CurrentHerdSelectionReading,
        assembly: CoreDataPersistenceAssembly
    ) {
        self.init(
            selection: selection,
            contextFactory: assembly.contextFactory,
            transactionExecutor: assembly.transactionExecutor,
            animalWriteBoundary: assembly.animalWriteBoundary,
            aggregateWriteGate: assembly.animalAggregateWriteGate,
            pastureResidentWriteCoordinator: assembly.pastureResidentWriteCoordinator,
            coordinationID: assembly.coordinationID,
            lookup: assembly.lookup
        )
    }

    // MARK: - Reads

    func fetchAnimals() throws -> [AnimalSummary] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            return try CoreDataAnimalMutation.fetchAnimals(herd: herd, in: context)
                .map { animal in
                    try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                        animal, herdID: herdID
                    )
                    return try CoreDataAnimalProjection.summary(animal)
                }
        }
    }

    func fetchAnimalDetail(id: UUID) throws -> AnimalDetailSnapshot? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try CoreDataAnimalMutation.validateUnownedImportedAnimals(herd: herd, in: context)
            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: id,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                animal, herdID: herdID, validateOffspringSummaries: true
            )
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func fetchTimeline(id: UUID) throws -> [AnimalTimelineEvent] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try CoreDataAnimalMutation.validateUnownedImportedAnimals(herd: herd, in: context)
            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: id,
                herdID: herdID,
                in: context
            ) else {
                return []
            }
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            // Until its animal relationship imports, a movement cannot be attributed to
            // a timeline. Report an incomplete Herd history instead of omitting it.
            let unlinkedMovements = NSFetchRequest<CDMovementRecord>(
                entityName: CDMovementRecord.coreDataEntityName
            )
            try lookup.scope(unlinkedMovements, toHerd: herd, in: context)
            unlinkedMovements.predicate = NSPredicate(
                format: "herd == %@ AND animal == nil",
                herd
            )
            unlinkedMovements.fetchLimit = 1
            if let record = try context.fetch(unlinkedMovements).first {
                throw CoreDataAnimalRepositoryError.missingMovementAnimalRelationship(
                    recordID: (try record.requiredID())
                )
            }
            // An imported status transition may precede its animal relationship.
            // Reject incomplete Herd history instead of displaying a partial timeline.
            let unlinkedStatuses = NSFetchRequest<CDStatusRecord>(
                entityName: CDStatusRecord.coreDataEntityName
            )
            try lookup.scope(unlinkedStatuses, toHerd: herd, in: context)
            unlinkedStatuses.predicate = NSPredicate(
                format: "herd == %@ AND animal == nil",
                herd
            )
            unlinkedStatuses.fetchLimit = 1
            if let record = try context.fetch(unlinkedStatuses).first {
                throw CoreDataAnimalRepositoryError.missingStatusHistoryAnimalRelationship(
                    recordID: (try record.requiredID())
                )
            }
            try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                animal, herdID: herdID, validateOffspringSummaries: true
            )
            return try CoreDataAnimalProjection.timeline(animal)
        }
    }

    func fetchStatusReferenceOptions() throws -> [AnimalStatusReferenceOption] {
        try statusReferenceRepository.fetchStatusReferenceOptions()
    }

    func fetchParentOptions(
        excluding excludedAnimalID: UUID?
    ) throws -> [AnimalParentOption] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            return try CoreDataAnimalMutation.fetchAnimals(herd: herd, in: context)
                .filter { !$0.isArchived && $0.id != excludedAnimalID }
                .map { animal in
                    try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                        animal, herdID: herdID
                    )
                    return try CoreDataAnimalProjection.parentOption(animal)
                }
                .sorted { left, right in
                    let order = left.displayName.localizedStandardCompare(right.displayName)
                    if order != .orderedSame {
                        return order == .orderedAscending
                    }
                    return left.id.uuidString < right.id.uuidString
                }
        }
    }

    func fetchOffspringDraftSeed(
        forDamID damID: UUID
    ) throws -> OffspringDraftSeed? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try CoreDataAnimalMutation.validateUnownedImportedAnimals(herd: herd, in: context)
            guard let dam = try lookup.herdOwned(
                CDAnimal.self,
                id: damID,
                herdID: herdID,
                in: context
            ), !dam.isArchived else {
                return nil
            }

            try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                dam, herdID: herdID
            )
            let inferredSire = try CoreDataAnimalMutation.inferSingleSire(
                pastureID: dam.currentPasture?.id,
                excluding: (try dam.requiredID()),
                herd: herd,
                in: context
            )
            if let inferredSire {
                try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                    inferredSire, herdID: herdID
                )
            }
            return OffspringDraftSeed(
                damID: (try dam.requiredID()),
                damDisplayName: try CoreDataAnimalProjection.parentOption(dam).displayName,
                pastureID: dam.currentPasture?.id,
                pastureName: try dam.currentPasture.map { try $0.validatedName() },
                inferredSireID: inferredSire?.id,
                inferredSireDisplayName: try inferredSire.map {
                    try CoreDataAnimalProjection.parentOption($0).displayName
                },
                defaultBirthDate: Calendar.current.startOfDay(for: .now)
            )
        }
    }

    func fetchAnimalAggregateForEditing(
        id: UUID
    ) throws -> AnimalAggregateEditSnapshot? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try CoreDataAnimalMutation.validateUnownedImportedAnimals(herd: herd, in: context)
            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: id,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            try CoreDataAnimalReadGraphValidator.validateAnimalReadRelationships(
                animal, herdID: herdID, validateOffspringSummaries: true
            )
            return AnimalAggregateEditSnapshot(
                animal: try CoreDataAnimalProjection.detail(animal),
                revision: AnimalAggregateRevision(value: try CoreDataAnimalMutation.requiredEditorRevision(animal))
            )
        }
    }

    // MARK: - Legacy Animal repository writes

    func create(input: AnimalInput) throws -> AnimalDetailSnapshot {
        let number = input.tagNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags: [AnimalTagTransactionState] = number.isEmpty ? [] : [
            AnimalTagTransactionState(
                id: UUID(), number: number, colorID: input.tagColorID,
                isPrimary: true, isActive: true
            )
        ]
        return try createWithTags(input: input, tags: tags)
    }

    func createWithTags(input: AnimalInput, tags: [AnimalTagTransactionState]) throws -> AnimalDetailSnapshot {
        try CoreDataAnimalMutation.validateTagState(tags)
        return try performWrite(
            materializingTagColorIDs: candidateBuiltInTagColorIDs(tags.map(\.colorID))
        ) { context, herd in
            let pasture = try CoreDataAnimalMutation.resolvePasture(
                id: input.pastureID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let dam = try CoreDataAnimalMutation.resolveAnimal(
                id: input.damID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let explicitSire = try CoreDataAnimalMutation.resolveAnimal(
                id: input.sireID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let sire: CDAnimal?
            if let explicitSire {
                sire = explicitSire
            } else if dam != nil {
                sire = try CoreDataAnimalMutation.inferSingleSire(
                    pastureID: pasture?.id ?? dam?.currentPasture?.id,
                    excluding: input.damID,
                    herd: herd,
                    in: context
                )
            } else {
                sire = nil
            }
            let statusReference = try CoreDataAnimalMutation.resolveStatusReference(
                id: input.statusReferenceID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )

            try CoreDataAnimalMutation.validateAnimal(
                birthDate: input.birthDate,
                status: input.status,
                saleDate: input.saleDate,
                deathDate: input.deathDate,
                animalID: nil,
                sire: sire,
                dam: dam
            )

            let animal = CDAnimal(context: context)
            animal.id = try CoreDataAnimalMutation.uniqueID(
                for: CDAnimal.self,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            animal.editorRevision = UUID()
            animal.name = input.name
            animal.sexRawValue = input.sex.rawValue
            animal.birthDate = input.birthDate
            animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures(
                input.distinguishingFeatures
            )
            animal.isArchived = false
            animal.archivedAt = nil
            animal.archiveReason = nil
            animal.herd = herd
            animal.currentPasture = pasture
            animal.sire = sire
            animal.dam = dam
            animal.activeWorkingSession = nil

            let normalizedStatus = AnimalStatusTransitionService.normalizedState(
                status: input.status,
                saleDate: input.saleDate,
                salePrice: input.salePrice,
                reasonSold: input.reasonSold,
                deathDate: input.deathDate,
                causeOfDeath: input.causeOfDeath,
                statusReferenceID: input.statusReferenceID,
                effectiveDate: AnimalStatusTransitionService.effectiveDate(
                    for: input.status,
                    saleDate: input.saleDate,
                    deathDate: input.deathDate
                )
            )
            CoreDataAnimalMutation.applyStatusState(
                normalizedStatus,
                reference: statusReference,
                to: animal
            )

            _ = try CoreDataAnimalMutation.reconcileAggregateTags(
                tags, for: animal, herd: herd, lookup: self.lookup,
                in: context, mutationDate: .now
            )

            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func update(
        id: UUID,
        input: AnimalInput
    ) throws -> AnimalDetailSnapshot {
        try updateAnimalFields(id: id, input: input, tags: nil, expected: nil)
    }

    func updateWithTags(
        id: UUID, input: AnimalInput, tags: [AnimalTagTransactionState], expected: AnimalDetailSnapshot
    ) throws -> AnimalDetailSnapshot {
        try CoreDataAnimalMutation.validateTagState(tags)
        return try updateAnimalFields(id: id, input: input, tags: tags, expected: expected)
    }

    private func updateAnimalFields(
        id: UUID, input: AnimalInput, tags: [AnimalTagTransactionState]?, expected: AnimalDetailSnapshot?
    ) throws -> AnimalDetailSnapshot {
        try performWrite(
            materializingTagColorIDs: tags.map { candidateBuiltInTagColorIDs($0.map(\.colorID)) }
                ?? legacyTagColorCandidate(number: input.tagNumber, colorID: input.tagColorID)
        ) { context, herd in
            guard let animal = try self.lookup.herdOwned(
                CDAnimal.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw AnimalValidationError.animalNotFound
            }

            if let expected, try CoreDataAnimalProjection.detail(animal) != expected {
                throw AnimalAggregateTransactionError.staleRevision(animalID: id)
            }
            let beforeAttributes = try CoreDataAnimalMutation.aggregateAttributes(animal)
            let beforeTags = try CoreDataAnimalMutation.aggregateTagStates(animal)
            let oldStatus = try CoreDataAnimalProjection.status(animal)
            let oldPasture = animal.currentPasture

            let pasture = try CoreDataAnimalMutation.resolvePasture(
                id: input.pastureID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let dam = try CoreDataAnimalMutation.resolveAnimal(
                id: input.damID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let explicitSire = try CoreDataAnimalMutation.resolveAnimal(
                id: input.sireID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let sire: CDAnimal?
            if let explicitSire {
                sire = explicitSire
            } else if dam != nil {
                sire = try CoreDataAnimalMutation.inferSingleSire(
                    pastureID: pasture?.id ?? dam?.currentPasture?.id,
                    excluding: id,
                    herd: herd,
                    in: context
                )
            } else {
                sire = nil
            }
            let statusReference = try CoreDataAnimalMutation.resolveStatusReference(
                id: input.statusReferenceID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )

            try CoreDataAnimalMutation.validateAnimal(
                birthDate: input.birthDate,
                status: input.status,
                saleDate: input.saleDate,
                deathDate: input.deathDate,
                animalID: id,
                sire: sire,
                dam: dam
            )

            animal.name = input.name
            animal.sexRawValue = input.sex.rawValue
            animal.birthDate = input.birthDate
            animal.sire = sire
            animal.dam = dam
            animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures(
                input.distinguishingFeatures
            )

            let normalizedStatus = AnimalStatusTransitionService.normalizedState(
                status: input.status,
                saleDate: input.saleDate,
                salePrice: input.salePrice,
                reasonSold: input.reasonSold,
                deathDate: input.deathDate,
                causeOfDeath: input.causeOfDeath,
                statusReferenceID: input.statusReferenceID,
                effectiveDate: AnimalStatusTransitionService.effectiveDate(
                    for: input.status,
                    saleDate: input.saleDate,
                    deathDate: input.deathDate
                )
            )
            CoreDataAnimalMutation.applyStatusState(
                normalizedStatus,
                reference: statusReference,
                to: animal
            )

            let mutationDate = Date()
            if oldPasture?.id != pasture?.id {
                try CoreDataAnimalMutation.move(
                    animal,
                    to: pasture,
                    herd: herd,
                    in: context,
                    at: mutationDate
                )
            }
            if oldStatus != input.status {
                try CoreDataAnimalMutation.appendStatusRecord(
                    animal: animal,
                    oldStatus: oldStatus,
                    newStatus: input.status,
                    herd: herd,
                    in: context,
                    at: mutationDate
                )
            }

            if let tags {
                _ = try CoreDataAnimalMutation.reconcileAggregateTags(
                    tags, for: animal, herd: herd, lookup: self.lookup,
                    in: context, mutationDate: mutationDate
                )
            } else {
                try self.reconcileLegacyPrimaryTag(
                    animal: animal,
                    number: input.tagNumber,
                    colorID: input.tagColorID,
                    herd: herd,
                    context: context,
                    at: mutationDate
                )
            }

            let afterAttributes = try CoreDataAnimalMutation.aggregateAttributes(animal)
            let afterTags = try CoreDataAnimalMutation.aggregateTagStates(animal)
            if beforeAttributes != afterAttributes || beforeTags != afterTags {
                try CoreDataAnimalMutation.rotateRevision(animal)
            }

            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func delete(ids: [UUID]) throws {
        try deleteAnimals(ids: ids, expected: nil)
    }

    func deleteReviewedAnimal(_ expected: AnimalDetailSnapshot) throws {
        try deleteAnimals(ids: [expected.id], expected: expected)
    }

    private func deleteAnimals(ids: [UUID], expected: AnimalDetailSnapshot?) throws {
        let ids = CoreDataAnimalMutation.unique(ids)
        guard !ids.isEmpty else {
            return
        }

        try performWrite { context, herd in
            let targets = try CoreDataAnimalMutation.fetchAnimals(
                ids: ids,
                herd: herd,
                in: context
            )
            let resolvedIDs = try targets.map { try $0.requiredID() }
            let targetIDs = Set(resolvedIDs)
            if let expected {
                guard targets.count == 1, let target = targets.first,
                      try CoreDataAnimalProjection.detail(target) == expected else {
                    throw AnimalAggregateTransactionError.staleRevision(animalID: expected.id)
                }
            }
            guard !targetIDs.isEmpty else {
                return
            }
            guard targets.allSatisfy(\.isArchived) else {
                throw AnimalValidationError.permanentDeleteRequiresArchive
            }
            // An imported HealthRecord without its Animal link may belong to
            // one of these targets. Deleting now would make recovery impossible.
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            for animal in targets {
                _ = try CoreDataAnimalProjection.birthDate(animal)
                _ = try CoreDataAnimalProjection.status(animal)
                _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
            }

            // Target resolution already validates every Animal's identity.
            // Only surviving offspring can need parent-link or revision updates.
            let survivorRequest = NSFetchRequest<CDAnimal>(entityName: CDAnimal.coreDataEntityName)
            try self.lookup.scope(survivorRequest, toHerd: herd, in: context)
            let parentIDs = resolvedIDs.map { $0 as NSUUID }
            var linkedAnimals = Set<CDAnimal>()
            let batchSize = 250
            for offset in stride(from: 0, to: parentIDs.count, by: batchSize) {
                let batch = Array(parentIDs[offset..<min(offset + batchSize, parentIDs.count)])
                survivorRequest.predicate = NSPredicate(
                    format: "herd == %@ AND (sire.id IN %@ OR dam.id IN %@)",
                    herd, batch, batch
                )
                linkedAnimals.formUnion(try context.fetch(survivorRequest))
            }
            try CoreDataAnimalMutation.validateUniqueApplicationIDs(
                Array(linkedAnimals), herdID: (try herd.requiredID())
            )

            for animal in linkedAnimals where !targetIDs.contains(try animal.requiredID()) {
                var changed = false
                if let sireID = animal.sire?.id, targetIDs.contains(sireID) {
                    animal.sire = nil
                    changed = true
                }
                if let damID = animal.dam?.id, targetIDs.contains(damID) {
                    animal.dam = nil
                    changed = true
                }
                if changed {
                    _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
                    try CoreDataAnimalMutation.rotateRevision(animal)
                }
            }
            for target in targets {
                context.delete(target)
            }
        }
    }

    func archive(ids: [UUID]) throws {
        let ids = CoreDataAnimalMutation.unique(ids)
        guard !ids.isEmpty else {
            return
        }
        let date = Date()
        try performWrite { context, herd in
            for animal in try CoreDataAnimalMutation.fetchAnimals(ids: ids, herd: herd, in: context) {
                _ = try CoreDataAnimalProjection.birthDate(animal)
                _ = try CoreDataAnimalProjection.status(animal)
                _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
                _ = CoreDataAnimalMutation.applyArchiveState(
                    AnimalArchiveService.archived(reason: nil, at: date),
                    to: animal
                )
            }
        }
    }

    func restore(ids: [UUID]) throws {
        let ids = CoreDataAnimalMutation.unique(ids)
        guard !ids.isEmpty else {
            return
        }
        try performWrite { context, herd in
            for animal in try CoreDataAnimalMutation.fetchAnimals(ids: ids, herd: herd, in: context) {
                _ = try CoreDataAnimalProjection.birthDate(animal)
                _ = try CoreDataAnimalProjection.status(animal)
                _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
                _ = CoreDataAnimalMutation.applyArchiveState(
                    AnimalArchiveService.restored(),
                    to: animal
                )
            }
        }
    }

    func move(
        ids: [UUID],
        toPastureID: UUID?
    ) throws {
        let ids = CoreDataAnimalMutation.unique(ids)
        guard !ids.isEmpty else {
            return
        }
        let date = Date()
        try performWrite { context, herd in
            let pasture = try CoreDataAnimalMutation.resolvePasture(
                id: toPastureID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            for animal in try CoreDataAnimalMutation.fetchAnimals(ids: ids, herd: herd, in: context) {
                _ = try CoreDataAnimalProjection.birthDate(animal)
                _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
                let sourceID = try animal.currentPasture.map { try $0.requiredID() }
                let destinationID = try pasture.map { try $0.requiredID() }
                guard sourceID != destinationID else {
                    continue
                }
                try CoreDataAnimalMutation.move(
                    animal,
                    to: pasture,
                    herd: herd,
                    in: context,
                    at: date
                )
                try CoreDataAnimalMutation.rotateRevision(animal)
            }
        }
    }

    func addTag(
        animalID: UUID,
        input: AnimalTagInput
    ) throws -> AnimalDetailSnapshot {
        try performWrite(
            materializingTagColorIDs: candidateBuiltInTagColorIDs([input.colorID])
        ) { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            let tags = CoreDataAnimalProjection.managedTags(animal)
            let shouldBePrimary = AnimalTagService.shouldMakeAddedTagPrimary(
                isPrimary: input.isPrimary,
                existingTags: try tags.map(CoreDataAnimalProjection.tagState)
            )
            let tag = CDAnimalTag(context: context)
            tag.id = try CoreDataAnimalMutation.uniqueID(
                for: CDAnimalTag.self,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            tag.number = input.number.trimmingCharacters(in: .whitespacesAndNewlines)
            tag.isPrimary = shouldBePrimary
            tag.isActive = true
            tag.assignedAt = .now
            tag.removedAt = nil
            tag.color = try CoreDataAnimalMutation.resolveTagColor(
                id: input.colorID,
                herd: herd,
                lookup: self.lookup,
                in: context
            )
            tag.herd = herd
            tag.animal = animal
            try CoreDataAnimalMutation.enforceActivePrimary(
                in: CoreDataAnimalProjection.managedTags(animal),
                preferredPrimaryID: shouldBePrimary ? (try tag.requiredID()) : nil
            )
            try CoreDataAnimalMutation.rotateRevision(animal)
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func updateTag(
        animalID: UUID,
        tagID: UUID,
        input: AnimalTagInput
    ) throws -> AnimalDetailSnapshot {
        try performWrite(
            materializingTagColorIDs: candidateBuiltInTagColorIDs([input.colorID])
        ) { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            guard let tag = CoreDataAnimalProjection.managedTags(animal)
                .first(where: { $0.id == tagID }) else {
                throw AnimalValidationError.animalTagNotFound
            }

            let before = try CoreDataAnimalMutation.aggregateTagStates(animal)
            tag.number = input.number.trimmingCharacters(in: .whitespacesAndNewlines)
            tag.color = try CoreDataAnimalMutation.resolveTagColor(
                id: input.colorID,
                herd: herd,
                lookup: self.lookup,
                in: context
            )

            let tags = CoreDataAnimalProjection.managedTags(animal)
            if tag.isActive {
                if input.isPrimary {
                    try CoreDataAnimalMutation.enforceActivePrimary(
                        in: tags,
                        preferredPrimaryID: (try tag.requiredID())
                    )
                } else {
                    tag.isPrimary = false
                    try CoreDataAnimalMutation.enforceActivePrimary(
                        in: tags,
                        excludedFallbackID: (try tag.requiredID())
                    )
                }
            } else {
                tag.isPrimary = false
                try CoreDataAnimalMutation.enforceActivePrimary(in: tags)
            }

            if before != (try CoreDataAnimalMutation.aggregateTagStates(animal)) {
                try CoreDataAnimalMutation.rotateRevision(animal)
            }
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func resolvePrimaryTagConflict(
        expected: AnimalDetailSnapshot,
        primaryTagID: UUID?
    ) throws -> AnimalDetailSnapshot {
        try performWrite { context, herd in
            let animal = try self.requiredAnimal(
                id: expected.id,
                herdID: herd.requiredID(),
                context: context
            )
            let current = try CoreDataAnimalProjection.detail(animal)
            guard current == expected, current.hasPrimaryTagConflict else {
                throw AnimalAggregateTransactionError.staleRevision(animalID: expected.id)
            }
            let tags = CoreDataAnimalProjection.managedTags(animal)
            let active = tags.filter(\.isActive)
            if let primaryTagID {
                guard active.contains(where: { $0.id == primaryTagID }) else {
                    throw AnimalAggregateTransactionError.staleRevision(animalID: expected.id)
                }
            } else {
                guard active.isEmpty else {
                    throw AnimalAggregateTransactionError.staleRevision(animalID: expected.id)
                }
            }
            // Explicit user choice only. Do not reactivate or replace any tag.
            try CoreDataAnimalMutation.enforceActivePrimary(in: tags, preferredPrimaryID: primaryTagID)
            try CoreDataAnimalMutation.validateTagState(CoreDataAnimalMutation.aggregateTagStates(animal))
            try CoreDataAnimalMutation.rotateRevision(animal)
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func promoteTag(
        animalID: UUID,
        tagID: UUID
    ) throws -> AnimalDetailSnapshot {
        try performWrite { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            guard let tag = CoreDataAnimalProjection.managedTags(animal)
                .first(where: { $0.id == tagID }) else {
                throw AnimalValidationError.animalTagNotFound
            }

            let before = try CoreDataAnimalMutation.aggregateTagStates(animal)
            tag.isActive = true
            tag.removedAt = nil
            try CoreDataAnimalMutation.enforceActivePrimary(
                in: CoreDataAnimalProjection.managedTags(animal),
                preferredPrimaryID: (try tag.requiredID())
            )

            if before != (try CoreDataAnimalMutation.aggregateTagStates(animal)) {
                try CoreDataAnimalMutation.rotateRevision(animal)
            }
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func retireTag(
        animalID: UUID,
        tagID: UUID
    ) throws -> AnimalDetailSnapshot {
        try performWrite { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            let tags = CoreDataAnimalProjection.managedTags(animal)
            guard let tag = tags.first(where: { $0.id == tagID }) else {
                throw AnimalValidationError.animalTagNotFound
            }

            let before = try CoreDataAnimalMutation.aggregateTagStates(animal)
            let replacementID = AnimalTagService.replacementPrimaryTagID(
                afterRetiring: (try tag.requiredID()),
                from: try tags.map(CoreDataAnimalProjection.tagState)
            )
            tag.isActive = false
            tag.isPrimary = false
            if tag.removedAt == nil {
                tag.removedAt = .now
            }

            if let replacementID,
               let replacement = tags.first(where: { $0.id == replacementID }) {
                replacement.isActive = true
                replacement.removedAt = nil
            }
            try CoreDataAnimalMutation.enforceActivePrimary(
                in: tags,
                preferredPrimaryID: replacementID
            )

            if before != (try CoreDataAnimalMutation.aggregateTagStates(animal)) {
                try CoreDataAnimalMutation.rotateRevision(animal)
            }
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func addHealthRecord(
        animalID: UUID,
        input: HealthRecordInput
    ) throws -> AnimalDetailSnapshot {
        try ValidationService.validateHealthRecord(treatment: input.treatment)
        return try performWrite { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            let record = CDHealthRecord(context: context)
            record.id = try CoreDataAnimalMutation.uniqueID(
                for: CDHealthRecord.self,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            record.date = input.date
            record.treatment = input.treatment
            record.notes = input.notes
            record.herd = herd
            record.animal = animal
            record.workingSession = nil
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    func addPregnancyCheck(
        animalID: UUID,
        input: PregnancyCheckInput
    ) throws -> AnimalDetailSnapshot {
        return try performWrite { context, herd in
            let animal = try self.requiredAnimal(
                id: animalID,
                herdID: (try herd.requiredID()),
                context: context
            )
            let sire = try CoreDataAnimalMutation.resolveAnimal(
                id: input.sireAnimalID,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            let check = CDPregnancyCheck(context: context)
            check.id = try CoreDataAnimalMutation.uniqueID(
                for: CDPregnancyCheck.self,
                herdID: (try herd.requiredID()),
                lookup: self.lookup,
                in: context
            )
            check.date = input.date
            check.resultRawValue = input.result.rawValue
            check.technician = input.technician
            check.estimatedDaysPregnant = input.estimatedDaysPregnant.map(NSNumber.init(value:))
            check.dueDate = input.dueDate
            check.herd = herd
            check.animal = animal
            check.sire = sire
            check.workingSession = nil
            return try CoreDataAnimalProjection.detail(animal)
        }
    }

    // MARK: - Atomic aggregate transaction boundary

    func createAnimal(
        _ transaction: CreateAnimalAggregateTransaction
    ) async throws -> AnimalAggregateEditSnapshot {
        try await createAnimal(transaction, beforeSave: nil)
    }

    func createAnimal(
        _ transaction: CreateAnimalAggregateTransaction,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws -> AnimalAggregateEditSnapshot {
        try CoreDataAnimalMutation.validateTagState(transaction.tags)
        let mutationDate = Date()
        let lookup = self.lookup

        return try await performAggregateWrite(
            beforeSave: beforeSave,
            materializingTagColorIDs: candidateBuiltInTagColorIDs(
                transaction.tags.map(\.colorID)
            )
        ) { context, herd in
            if try lookup.herdOwned(
                CDAnimal.self,
                id: transaction.animalID,
                herdID: (try herd.requiredID()),
                in: context
            ) != nil {
                throw CoreDataPersistenceError.duplicateApplicationID(
                    entity: CDAnimal.coreDataEntityName,
                    id: transaction.animalID,
                    herdID: (try herd.requiredID())
                )
            }

            let attributes = transaction.attributes
            let pasture = try CoreDataAnimalMutation.resolvePasture(
                id: attributes.pastureID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            let sire = try CoreDataAnimalMutation.resolveAnimal(
                id: attributes.sireID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            let dam = try CoreDataAnimalMutation.resolveAnimal(
                id: attributes.damID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            let statusReference = try CoreDataAnimalMutation.resolveStatusReference(
                id: attributes.statusReferenceID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            try CoreDataAnimalMutation.validateAnimal(
                birthDate: attributes.birthDate,
                status: attributes.status,
                saleDate: attributes.saleDate,
                deathDate: attributes.deathDate,
                animalID: transaction.animalID,
                sire: sire,
                dam: dam
            )

            let animal = CDAnimal(context: context)
            animal.id = transaction.animalID
            animal.editorRevision = UUID()
            animal.name = attributes.name
            animal.sexRawValue = attributes.sex.rawValue
            animal.birthDate = attributes.birthDate
            animal.distinguishingFeaturesData = try CoreDataAnimalPayloadCodec.encodeDistinguishingFeatures(
                attributes.distinguishingFeatures
            )
            animal.isArchived = false
            animal.archivedAt = nil
            animal.archiveReason = nil
            animal.herd = herd
            animal.currentPasture = pasture
            animal.sire = sire
            animal.dam = dam
            animal.activeWorkingSession = nil

            let status = AnimalStatusTransitionService.normalizedState(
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
            CoreDataAnimalMutation.applyStatusState(
                status,
                reference: statusReference,
                to: animal
            )

            _ = try CoreDataAnimalMutation.reconcileAggregateTags(
                transaction.tags,
                for: animal,
                herd: herd,
                lookup: lookup,
                in: context,
                mutationDate: mutationDate
            )

            return AnimalAggregateEditSnapshot(
                animal: try CoreDataAnimalProjection.detail(animal),
                revision: AnimalAggregateRevision(value: try CoreDataAnimalMutation.requiredEditorRevision(animal))
            )
        }
    }

    func updateAnimal(
        _ transaction: UpdateAnimalAggregateTransaction
    ) async throws -> AnimalAggregateEditSnapshot {
        try await updateAnimal(
            transaction,
            beforeSave: nil,
            beforeSuccessfulRevalidation: nil
        )
    }

    func updateAnimal(
        _ transaction: UpdateAnimalAggregateTransaction,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?,
        beforeSuccessfulRevalidation: (@Sendable () async -> Void)? = nil
    ) async throws -> AnimalAggregateEditSnapshot {
        try CoreDataAnimalMutation.validateTagState(transaction.tags)
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        let mutationDate = Date()
        let lookup = self.lookup

        let commitPrecondition = AggregateCommitPrecondition(
            animalID: transaction.animalID,
            expectedRevision: transaction.expectedRevision,
            herdID: herdID
        )
        let result = try await performAggregateWrite(
            beforeSave: beforeSave,
            commitPrecondition: commitPrecondition,
            beforeSuccessfulRevalidation: beforeSuccessfulRevalidation,
            successfulResultPrecondition: { result in
                result.didStageChanges ? nil : commitPrecondition
            },
            materializingTagColorIDs: candidateBuiltInTagColorIDs(
                transaction.tags.map(\.colorID)
            )
        ) { context, herd in
            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: transaction.animalID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw AnimalAggregateTransactionError.aggregateNotFound(
                    animalID: transaction.animalID
                )
            }
            guard try CoreDataAnimalMutation.requiredEditorRevision(animal) == transaction.expectedRevision.value else {
                throw AnimalAggregateTransactionError.staleRevision(
                    animalID: transaction.animalID
                )
            }

            let attributesChanged = try CoreDataAnimalMutation.applyAggregateAttributes(
                transaction.attributes,
                to: animal,
                herd: herd,
                lookup: lookup,
                in: context,
                mutationDate: mutationDate
            )
            let tagsChanged = try CoreDataAnimalMutation.reconcileAggregateTags(
                transaction.tags,
                for: animal,
                herd: herd,
                lookup: lookup,
                in: context,
                mutationDate: mutationDate
            )
            let didStageChanges = attributesChanged || tagsChanged
            if didStageChanges {
                try CoreDataAnimalMutation.rotateRevision(animal)
            }

            return AggregateUpdateWriteResult(
                snapshot: AnimalAggregateEditSnapshot(
                    animal: try CoreDataAnimalProjection.detail(animal),
                    revision: AnimalAggregateRevision(value: try CoreDataAnimalMutation.requiredEditorRevision(animal))
                ),
                didStageChanges: didStageChanges
            )
        }
        return result.snapshot
    }

    // MARK: - Private

    private nonisolated func reconcileLegacyPrimaryTag(
        animal: CDAnimal,
        number: String,
        colorID: UUID?,
        herd: CDHerd,
        context: NSManagedObjectContext,
        at date: Date
    ) throws {
        let normalizedNumber = number.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = CoreDataAnimalProjection.managedTags(animal)
        let states = try tags.map(CoreDataAnimalProjection.tagState)
        // A display conflict label is not a tag number. Leave conflicted
        // primary state untouched here; explicit tag operations resolve it.
        let active = states.filter(\.isActive)
        if (!active.isEmpty && active.filter(\.isPrimary).count != 1) ||
            states.contains(where: { !$0.isActive && $0.isPrimary }) {
            throw AnimalAggregateTransactionError.multipleActivePrimaryTags
        }
        let primaryID = AnimalTagService.primaryTag(in: states)?.id
        let primary = try primaryID.flatMap { id in try tags.first { try $0.requiredID() == id } }

        if normalizedNumber.isEmpty {
            guard let primary else {
                return
            }
            primary.isActive = false
            primary.isPrimary = false
            if primary.removedAt == nil {
                primary.removedAt = date
            }
            try CoreDataAnimalMutation.enforceActivePrimary(
                in: tags,
                excludedFallbackID: (try primary.requiredID())
            )
            return
        }

        let target: CDAnimalTag
        if let primary {
            target = primary
        } else {
            target = CDAnimalTag(context: context)
            target.id = try CoreDataAnimalMutation.uniqueID(
                for: CDAnimalTag.self,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            target.assignedAt = date
            target.animal = animal
            target.herd = herd
        }

        target.number = normalizedNumber
        target.color = try CoreDataAnimalMutation.resolveTagColor(
            id: colorID,
            herd: herd,
            lookup: lookup,
            in: context
        )
        target.isActive = true
        target.isPrimary = true
        target.removedAt = nil

        for tag in CoreDataAnimalProjection.managedTags(animal)
            where (try tag.requiredID()) != (try target.requiredID()) && tag.isActive {
            tag.isPrimary = false
        }
    }

    private nonisolated func requiredAnimal(
        id: UUID,
        herdID: UUID,
        context: NSManagedObjectContext
    ) throws -> CDAnimal {
        guard let animal = try lookup.herdOwned(
            CDAnimal.self,
            id: id,
            herdID: herdID,
            in: context
        ) else {
            throw AnimalValidationError.animalNotFound
        }
        for tag in CoreDataAnimalProjection.managedTags(animal) {
            _ = try CoreDataAnimalProjection.tagNumber(tag)
            _ = try CoreDataAnimalProjection.tagAssignmentDate(tag)
        }
        return animal
    }

    private struct AggregateCommitPrecondition: Sendable {
        let animalID: UUID
        let expectedRevision: AnimalAggregateRevision
        let herdID: UUID
    }

    private struct AggregateUpdateWriteResult: Sendable {
        let snapshot: AnimalAggregateEditSnapshot
        let didStageChanges: Bool
    }

    private func candidateBuiltInTagColorIDs(
        _ ids: [UUID?]
    ) -> Set<UUID> {
        Set(ids.compactMap { $0 })
            .intersection(TagColorDefaults.defaultColorIDs)
    }

    private func legacyTagColorCandidate(
        number: String,
        colorID: UUID?
    ) -> Set<UUID> {
        guard !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return candidateBuiltInTagColorIDs([colorID])
    }

    private func unmaterializedBuiltInTagColorIDs(
        _ ids: Set<UUID>,
        herdID: UUID
    ) throws -> Set<UUID> {
        guard !ids.isEmpty else {
            return []
        }

        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        let context = try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity)
        return try context.performAndWait {
            guard try lookup.herd(id: herdID, in: context) != nil else {
                throw HerdRepositoryError.missingHerd
            }

            return Set(
                try ids.filter { id in
                    try lookup.herdOwned(
                        CDTagColorDefinition.self,
                        id: id,
                        herdID: herdID,
                        in: context
                    ) == nil
                }
            )
        }
    }

    private func assertDirectTagColorMaterializationAvailable(
        candidateIDs: Set<UUID>,
        herdID: UUID
    ) throws {
        let missing = try unmaterializedBuiltInTagColorIDs(
            candidateIDs,
            herdID: herdID
        )
        try CoreDataTagColorMaterializationCoordinator.shared.assertAvailable(
            coordinationID: coordinationID,
            herdID: herdID,
            colorIDs: missing
        )
    }

    private func aggregateMaterializationReservesDefaultSlot(
        missingColorIDs: Set<UUID>,
        herdID: UUID
    ) throws -> Bool {
        guard CoreDataAnimalMutation.stableBuiltIns().contains(where: {
            $0.isDefault && missingColorIDs.contains($0.id)
        }) else {
            return false
        }

        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        let context = try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity)
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            let request = NSFetchRequest<CDTagColorDefinition>(
                entityName: CDTagColorDefinition.coreDataEntityName
            )
            try lookup.scope(request, toHerd: herd, in: context)
            request.predicate = NSPredicate(
                format: "herd == %@ AND isHidden == NO AND isDefault == YES",
                herd
            )
            request.fetchLimit = 1
            return try context.count(for: request) == 0
        }
    }

    private func aggregateCommitConflict(
        animalID: UUID,
        expectedRevision: AnimalAggregateRevision,
        herdID: UUID
    ) throws -> AnimalAggregateTransactionError? {
        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        let context = try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity)
        return try context.performAndWait {
            guard try lookup.herd(id: herdID, in: context) != nil else {
                return nil
            }
            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: animalID,
                herdID: herdID,
                in: context
            ) else {
                return .aggregateNotFound(animalID: animalID)
            }
            guard try CoreDataAnimalMutation.requiredEditorRevision(animal) != expectedRevision.value else {
                return nil
            }
            return .staleRevision(animalID: animalID)
        }
    }

    private func performAggregateWrite<Result: Sendable>(
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?,
        commitPrecondition: AggregateCommitPrecondition? = nil,
        beforeSuccessfulRevalidation: (@Sendable () async -> Void)? = nil,
        successfulResultPrecondition: ((Result) -> AggregateCommitPrecondition?)? = nil,
        materializingTagColorIDs: Set<UUID> = [],
        _ operation: @escaping @Sendable (NSManagedObjectContext, CDHerd) throws -> Result
    ) async throws -> Result {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        let selectionRevision = selection.selectionRevision
        let lookup = self.lookup
        let gate = aggregateWriteGate

        await gate.acquire()
        await animalWriteBoundary.beginAnimalWrite()

        do {
            // The write may have waited behind another Herd's operation.
            // A return to the same UUID does not revive the old request.
            try Task.checkCancellation()
            guard selection.currentHerdID == herdID,
                  selection.selectionRevision == selectionRevision else {
                throw CancellationError()
            }
            try pastureResidentWriteCoordinator.beginAnimalWrite()
        } catch {
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            throw error
        }

        let reservedTagColorIDs: Set<UUID>
        let reservedTagColorDefaultSlot: Bool
        do {
            let missingTagColorIDs = try unmaterializedBuiltInTagColorIDs(
                materializingTagColorIDs,
                herdID: herdID
            )
            reservedTagColorDefaultSlot = try aggregateMaterializationReservesDefaultSlot(
                missingColorIDs: missingTagColorIDs,
                herdID: herdID
            )
            reservedTagColorIDs = try CoreDataTagColorMaterializationCoordinator.shared.reserve(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: missingTagColorIDs,
                reservesDefaultSlot: reservedTagColorDefaultSlot
            )
        } catch {
            pastureResidentWriteCoordinator.endAnimalWrite()
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            throw error
        }

        do {
            let result = try await transactionExecutor.performWrite(
                herdID: herdID, expectedHerdRoot: selection.selectedRootIdentity,
                beforeSave: beforeSave
            ) { context in
                guard let herd = try lookup.herd(id: herdID, in: context) else {
                    throw HerdRepositoryError.missingHerd
                }
                try CoreDataAnimalMutation.validateLinkedStatusReferences(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedAnimalTags(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedMovementRecords(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedImportedHistoryHerdOwnership(herd: herd, in: context)
                return try operation(context, herd)
            }

            if let successPrecondition = successfulResultPrecondition?(result) {
                await beforeSuccessfulRevalidation?()
                if let conflict = try aggregateCommitConflict(
                    animalID: successPrecondition.animalID,
                    expectedRevision: successPrecondition.expectedRevision,
                    herdID: successPrecondition.herdID
                ) {
                    throw conflict
                }
            }

            CoreDataTagColorMaterializationCoordinator.shared.release(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: reservedTagColorIDs,
                releasesDefaultSlot: reservedTagColorDefaultSlot
            )
            pastureResidentWriteCoordinator.endAnimalWrite()
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            return result
        } catch let persistenceError as CoreDataPersistenceError {
            var conflict: AnimalAggregateTransactionError?
            if case .saveFailed = persistenceError,
               let commitPrecondition {
                do {
                    conflict = try aggregateCommitConflict(
                        animalID: commitPrecondition.animalID,
                        expectedRevision: commitPrecondition.expectedRevision,
                        herdID: commitPrecondition.herdID
                    )
                } catch {
                    conflict = nil
                }
            }

            CoreDataTagColorMaterializationCoordinator.shared.release(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: reservedTagColorIDs,
                releasesDefaultSlot: reservedTagColorDefaultSlot
            )
            pastureResidentWriteCoordinator.endAnimalWrite()
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            if let conflict {
                throw conflict
            }
            throw persistenceError
        } catch {
            CoreDataTagColorMaterializationCoordinator.shared.release(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: reservedTagColorIDs,
                releasesDefaultSlot: reservedTagColorDefaultSlot
            )
            pastureResidentWriteCoordinator.endAnimalWrite()
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            throw error
        }
    }

    private func makeReadScope() throws -> (NSManagedObjectContext, UUID) {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        return (try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity), herdID)
    }

    private func performWrite<Result: Sendable>(
        materializingTagColorIDs: Set<UUID> = [],
        _ operation: @escaping @Sendable (NSManagedObjectContext, CDHerd) throws -> Result
    ) throws -> Result {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        try assertDirectTagColorMaterializationAvailable(
            candidateIDs: materializingTagColorIDs,
            herdID: herdID
        )

        try animalWriteBoundary.beginAnimalWriteSynchronously()
        defer { animalWriteBoundary.endAnimalWrite() }

        try pastureResidentWriteCoordinator.beginAnimalWrite()
        defer { pastureResidentWriteCoordinator.endAnimalWrite() }
        let context = try contextFactory.makeWriteContext(expectedHerdRoot: selection.selectedRootIdentity)
        return try context.performAndWait {
            do {
                guard let herd = try lookup.herd(id: herdID, in: context) else {
                    throw HerdRepositoryError.missingHerd
                }

                try CoreDataAnimalMutation.validateLinkedStatusReferences(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedAnimalTags(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedMovementRecords(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedImportedHistoryHerdOwnership(herd: herd, in: context)
                let result = try operation(context, herd)
                guard context.hasChanges else {
                    return result
                }
                return try contextFactory.withCommitGate {
                    try contextFactory.authorizeSave(in: context, herdID: herdID)
                    do {
                        try context.save()
                        return result
                    } catch {
                        context.rollback()
                        throw CoreDataPersistenceError.saveFailed(
                            description: error.localizedDescription
                        )
                    }
                }
            } catch {
                if context.hasChanges {
                    context.rollback()
                }
                throw error
            }
        }
    }
}
