@preconcurrency import CoreData
import Foundation

enum CoreDataWorkingRepositoryError: Error, Equatable {
    case missingTreatmentSession(recordID: UUID)
    case missingQueueSession(queueItemID: UUID)
    case invalidHerdOwnership(
        relationship: String,
        expectedHerdID: UUID,
        actualHerdID: UUID?
    )
    case invalidSessionRelationship(
        relationship: String,
        expectedSessionID: UUID,
        actualSessionID: UUID?
    )
    case invalidSnapshotRelationship(
        relationship: String,
        expectedID: UUID?,
        actualID: UUID?
    )
}

@MainActor
final class CoreDataWorkingRepository:
    WorkingSessionListReader,
    WorkingSessionDetailReader,
    WorkingQueueItemEditorReader
{
    private let selection: any CurrentHerdSelectionReading
    private let contextFactory: CoreDataContextFactory
    private let transactionExecutor: CoreDataTransactionExecutor
    private let animalWriteBoundary: CoreDataAnimalWriteBoundary
    private let workingWriteGate: CoreDataAsyncSerialGate
    private let pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator
    private let coordinationID: UUID
    private let dateProvider: any DateProviding
    private nonisolated let lookup: CoreDataLookup

    init(
        selection: any CurrentHerdSelectionReading,
        contextFactory: CoreDataContextFactory,
        transactionExecutor: CoreDataTransactionExecutor,
        animalWriteBoundary: CoreDataAnimalWriteBoundary,
        workingWriteGate: CoreDataAsyncSerialGate,
        pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator,
        coordinationID: UUID,
        lookup: CoreDataLookup,
        dateProvider: any DateProviding = SystemDateProvider()
    ) {
        self.selection = selection
        self.contextFactory = contextFactory
        self.transactionExecutor = transactionExecutor
        self.animalWriteBoundary = animalWriteBoundary
        self.workingWriteGate = workingWriteGate
        self.pastureResidentWriteCoordinator = pastureResidentWriteCoordinator
        self.coordinationID = coordinationID
        self.lookup = lookup
        self.dateProvider = dateProvider
    }

    convenience init(
        selection: any CurrentHerdSelectionReading,
        assembly: CoreDataPersistenceAssembly,
        dateProvider: any DateProviding = SystemDateProvider()
    ) {
        self.init(
            selection: selection,
            contextFactory: assembly.contextFactory,
            transactionExecutor: assembly.transactionExecutor,
            animalWriteBoundary: assembly.animalWriteBoundary,
            workingWriteGate: assembly.workingWriteGate,
            pastureResidentWriteCoordinator: assembly.pastureResidentWriteCoordinator,
            coordinationID: assembly.coordinationID,
            lookup: assembly.lookup,
            dateProvider: dateProvider
        )
    }

    func fetchSessions() throws -> [WorkingSessionSummary] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }

            let request = NSFetchRequest<CDWorkingSession>(
                entityName: CDWorkingSession.coreDataEntityName
            )
            try CoreDataLookup().scope(request, toHerd: herd, in: context)
            request.predicate = NSPredicate(format: "herd == %@", herd)
            let sessions = try context.fetch(request)
            try CoreDataAnimalMutation.validateUniqueApplicationIDs(
                sessions,
                herdID: herdID
            )
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)

            return try sessions
                .map { session in
                    try Self.validateSessionGraph(session, herdID: herdID)
                    return try WorkingMapper.makeSessionSummary(from: session)
                }
                .sorted {
                    if $0.date != $1.date {
                        return $0.date > $1.date
                    }
                    return $0.id.uuidString < $1.id.uuidString
                }
        }
    }

    func fetchSessionDetail(id: UUID) throws -> WorkingSessionDetailSnapshot? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: id,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            try Self.validateSessionGraph(session, herdID: herdID)
            return try WorkingMapper.makeSessionDetail(from: session)
        }
    }

    func fetchSessionLifecycleReview(id: UUID) throws -> WorkingSessionLifecycleReview? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self, id: id, herdID: herdID, in: context
            ) else { return nil }
            try Self.validateSessionGraph(session, herdID: herdID)
            return try Self.makeLifecycleReview(session, herdID: herdID)
        }
    }

    private nonisolated static func makeLifecycleReview(
        _ session: CDWorkingSession, herdID: UUID
    ) throws -> WorkingSessionLifecycleReview {
        var records = Set<WorkingSessionOwnedRecord>()
        for item in (session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? [] {
            records.insert(.queueLinks(
                id: try item.requiredID(), animalID: item.animal?.id,
                collectedFromID: item.collectedFromPasture?.id,
                destinationID: item.destinationPasture?.id
            ))
        }
        for record in (session.treatmentRecords?.allObjects as? [CDWorkingTreatmentRecord]) ?? [] {
            records.insert(.treatment(
                id: try record.requiredID(), date: record.date, itemID: record.treatmentItemID,
                name: record.itemNameSnapshot, given: record.given, amount: record.doseAmount?.doubleValue,
                unit: record.doseUnitRawValue, route: record.administrationRouteRawValue,
                animalSnapshotID: record.animalIDSnapshot, animalID: record.animal?.id
            ))
        }
        for record in (session.healthRecords?.allObjects as? [CDHealthRecord]) ?? [] {
            records.insert(.health(
                id: try record.requiredID(), date: record.date, treatment: record.treatment,
                notes: record.notes, animalID: record.animal?.id
            ))
        }
        for record in (session.pregnancyChecks?.allObjects as? [CDPregnancyCheck]) ?? [] {
            records.insert(.pregnancy(
                id: try record.requiredID(), date: record.date, result: record.resultRawValue,
                technician: record.technician, estimatedDays: record.estimatedDaysPregnant?.intValue,
                dueDate: record.dueDate, animalID: record.animal?.id, sireID: record.sire?.id
            ))
        }
        let activeAnimals = (session.activeAnimals?.allObjects as? [CDAnimal]) ?? []
        return WorkingSessionLifecycleReview(
            herdID: herdID,
            summary: try WorkingMapper.makeSessionSummary(from: session),
            detail: try WorkingMapper.makeSessionDetail(from: session),
            records: records,
            activeAnimalIDs: Set(try activeAnimals.map { try $0.requiredID() })
        )
    }

    func fetchQueueItemEditor(
        sessionID: UUID,
        queueItemID: UUID
    ) throws -> WorkingQueueItemEditorSnapshot? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            // Validate before Herd-qualified session or queue lookups can
            // hide records still awaiting their own Herd relationship.
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: sessionID,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            guard let queueItem = try lookup.herdOwned(
                CDWorkingQueueItem.self,
                id: queueItemID,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            try Self.validateQueueSessionRelationship(
                queueItem,
                session: session,
                herdID: herdID
            )
            guard let animal = queueItem.animal else {
                return nil
            }

            try Self.validateSessionGraph(session, herdID: herdID)
            return try WorkingMapper.makeQueueItemEditorSnapshot(
                session: session,
                queueItem: queueItem,
                animal: animal
            )
        }
    }

    // MARK: - Queue work data

    func complete(
        queueItemID: UUID,
        inSessionID sessionID: UUID,
        treatmentEntries: [WorkingTreatmentEntryInput],
        pregnancyCheck: WorkingPregnancyCheckInput?,
        markCastrated: Bool,
        observationNotes: String,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        try WorkingTreatmentPlanRules.validate(treatmentEntries)
        let completedAt = dateProvider.now
        let input = WorkingQueueItemWorkDataInput(
            treatmentEntries: treatmentEntries,
            pregnancyCheck: pregnancyCheck,
            castrationPerformed: markCastrated,
            observationNotes: observationNotes
        )
        let lookup = self.lookup

        try await performWrite(beforeSave: beforeSave) { context, herd in
            let resolved = try Self.activeQueueTarget(
                sessionID: sessionID,
                queueItemID: queueItemID,
                herd: herd,
                lookup: lookup,
                in: context
            )
            guard let animal = resolved.animal else {
                return
            }

            _ = try CoreDataWorkingWorkDataMutation.validateReferences(
                input: input,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )

            resolved.queueItem.statusRawValue = WorkingQueueStatus.done.rawValue
            resolved.queueItem.completedAt = completedAt

            try CoreDataWorkingWorkDataMutation.replace(
                session: resolved.session,
                animal: animal,
                input: input,
                recordDate: completedAt,
                herd: herd,
                lookup: lookup,
                in: context
            )
        }
    }

    func saveEdits(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        input: WorkingSessionAnimalEditInput,
        expected: WorkingQueueItemEditorSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        try WorkingTreatmentPlanRules.validate(input.treatmentEntries)
        let now = dateProvider.now
        let completedAt = input.status == .done ? (input.completedAt ?? now) : nil
        let destinationPastureID = input.destinationPastureID
        let workData = input.workData
        let statusRawValue = input.status.rawValue
        let lookup = self.lookup

        try await performWrite(beforeSave: beforeSave) { context, herd in
            let resolved = try Self.activeQueueTarget(
                sessionID: sessionID,
                queueItemID: queueItemID,
                herd: herd,
                lookup: lookup,
                in: context
            )
            guard let animal = resolved.animal else {
                if expected != nil { throw StaleWorkingEditorError() }
                return
            }
            if let expected {
                try Self.validateSessionGraph(resolved.session, herdID: herd.requiredID())
                let current = try WorkingMapper.makeQueueItemEditorSnapshot(
                    session: resolved.session, queueItem: resolved.queueItem, animal: animal
                )
                guard current == expected else { throw StaleWorkingEditorError() }
            }

            let destination: CDPasture?
            if let destinationPastureID {
                guard let persisted = try lookup.herdOwned(
                    CDPasture.self,
                    id: destinationPastureID,
                    herdID: (try herd.requiredID()),
                    in: context
                ) else {
                    throw WorkingRepositoryError.pastureNotFound
                }
                destination = persisted
            } else {
                destination = nil
            }

            _ = try CoreDataWorkingWorkDataMutation.validateReferences(
                input: workData,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )

            let destinationName = try destination.map { try $0.validatedName() }

            resolved.queueItem.statusRawValue = statusRawValue
            resolved.queueItem.completedAt = completedAt
            resolved.queueItem.destinationPasture = destination
            resolved.queueItem.destinationPastureIDSnapshot = (try destination.map { try $0.requiredID() })
            resolved.queueItem.destinationPastureNameSnapshot = destinationName

            try CoreDataWorkingWorkDataMutation.replace(
                session: resolved.session,
                animal: animal,
                input: workData,
                recordDate: completedAt ?? now,
                herd: herd,
                lookup: lookup,
                in: context
            )
        }
    }

    func deleteWorkData(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        expected: WorkingQueueItemEditorSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let resolved = try Self.activeQueueTarget(
                sessionID: sessionID,
                queueItemID: queueItemID,
                herd: herd,
                lookup: lookup,
                in: context
            )
            guard let animal = resolved.animal else {
                if expected != nil { throw StaleWorkingEditorError() }
                return
            }
            if let expected {
                try Self.validateSessionGraph(resolved.session, herdID: herd.requiredID())
                let current = try WorkingMapper.makeQueueItemEditorSnapshot(
                    session: resolved.session, queueItem: resolved.queueItem, animal: animal
                )
                guard current == expected else { throw StaleWorkingEditorError() }
            }

            try CoreDataWorkingWorkDataMutation.deleteAll(
                session: resolved.session,
                animal: animal,
                in: context
            )
            resolved.queueItem.statusRawValue = WorkingQueueStatus.queued.rawValue
            resolved.queueItem.completedAt = nil
        }
    }

    // MARK: - Session lifecycle

    func completeSession(
        id: UUID,
        assignments: [WorkingQueueDestinationAssignment],
        expected: WorkingSessionDetailSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        let completionDate = dateProvider.now
        let lookup = self.lookup

        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.sessionNotFound
            }
            if let expected {
                try Self.validateSessionGraph(session, herdID: herd.requiredID())
                guard try WorkingMapper.makeSessionDetail(from: session) == expected else {
                    throw StaleWorkingSessionError()
                }
            }
            _ = try WorkingMapper.sessionDate(session)
            guard let rawValue = session.statusRawValue,
                  let status = WorkingSessionStatus(rawValue: rawValue) else {
                throw CoreDataWorkingMappingError.invalidSessionStatus(
                    sessionID: (try session.requiredID()),
                    value: session.statusRawValue
                )
            }
            guard status == .active else {
                throw WorkingRepositoryError.sessionAlreadyFinished
            }

            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            try Self.validateSessionGraph(session, herdID: herd.requiredID())
            let plan = try CoreDataWorkingLifecycleMutation.completionPlan(
                session: session,
                assignments: assignments,
                herd: herd,
                lookup: lookup,
                in: context
            )
            try CoreDataWorkingLifecycleMutation.applyCompletion(
                plan,
                session: session,
                herd: herd,
                lookup: lookup,
                in: context,
                at: completionDate
            )
        }
    }

    func reopenSession(
        id: UUID,
        expected: WorkingSessionLifecycleReview? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.sessionNotFound
            }
            _ = try WorkingMapper.sessionDate(session)
            guard let rawValue = session.statusRawValue,
                  let status = WorkingSessionStatus(rawValue: rawValue) else {
                throw CoreDataWorkingMappingError.invalidSessionStatus(
                    sessionID: (try session.requiredID()),
                    value: session.statusRawValue
                )
            }

            let herdID = try herd.requiredID()
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            try Self.validateSessionGraph(session, herdID: herdID)
            if let expected, try Self.makeLifecycleReview(session, herdID: herdID) != expected {
                throw StaleWorkingSessionError()
            }

            switch status {
            case .finished:
                session.statusRawValue = WorkingSessionStatus.active.rawValue
            case .active:
                throw WorkingRepositoryError.sessionAlreadyActive
            case .cancelled:
                throw WorkingRepositoryError.sessionCannotBeReopened
            }
        }
    }

    func deleteSession(
        id: UUID,
        expected: WorkingSessionLifecycleReview? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.sessionNotFound
            }

            // An imported queue row can temporarily lack its session link and
            // therefore disappear from session.queueItems. Reject deletion
            // before restoring animals or deleting session-owned history.
            try Self.validateSelectedHerdWorkingRecordIdentity(herd: herd, in: context)
            try Self.validateSessionGraph(
                session,
                herdID: (try herd.requiredID())
            )

            if let expected, try Self.makeLifecycleReview(session, herdID: herd.requiredID()) != expected {
                throw StaleWorkingSessionError()
            }

            // Finished sessions may have no animals left in their working pen.
            // Deleting the session still removes its linked treatment, health,
            // and pregnancy history, so validate every affected live Animal.
            let queueAnimals = ((session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? [])
                .compactMap(\.animal)
            let treatmentAnimals = ((session.treatmentRecords?.allObjects as? [CDWorkingTreatmentRecord]) ?? [])
                .compactMap(\.animal)
            let healthAnimals = ((session.healthRecords?.allObjects as? [CDHealthRecord]) ?? [])
                .compactMap(\.animal)
            let pregnancyAnimals = ((session.pregnancyChecks?.allObjects as? [CDPregnancyCheck]) ?? [])
                .compactMap(\.animal)
            let activeAnimals = (session.activeAnimals?.allObjects as? [CDAnimal]) ?? []
            for animal in queueAnimals + treatmentAnimals + healthAnimals + pregnancyAnimals + activeAnimals {
                _ = try CoreDataAnimalMutation.aggregateTagStates(animal)
                _ = try CoreDataAnimalProjection.birthDate(animal)
            }

            try CoreDataWorkingLifecycleMutation.restoreOwnedAnimalsBeforeDeleting(
                session: session,
                herd: herd
            )
            context.delete(session)
        }
    }

    // MARK: - Session plan and tag replacement

    func updateSessionTreatments(
        id: UUID,
        plannedTreatments: [WorkingTreatmentPlanItem],
        expectedTreatments: [WorkingTreatmentPlanItem]? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        try WorkingTreatmentPlanRules.validate(plannedTreatments)
        let encodedTreatments = try JSONEncoder().encode(plannedTreatments)
        let lookup = self.lookup

        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.sessionNotFound
            }
            _ = try WorkingMapper.sessionDate(session)
            guard let rawValue = session.statusRawValue,
                  let status = WorkingSessionStatus(rawValue: rawValue) else {
                throw CoreDataWorkingMappingError.invalidSessionStatus(
                    sessionID: (try session.requiredID()),
                    value: session.statusRawValue
                )
            }
            guard status == .active else {
                throw WorkingRepositoryError.sessionAlreadyFinished
            }

            if let expectedTreatments, try WorkingMapper.plannedTreatments(session) != expectedTreatments {
                throw StaleWorkingEditorError()
            }
            session.plannedTreatmentsData = encodedTreatments
        }
    }

    func replacePrimaryTag(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        input: WorkingTagReplacementInput,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws -> WorkingQueueItemEditorSnapshot {
        let normalizedNumber = input.number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedNumber.isEmpty else {
            throw WorkingRepositoryError.invalidTagNumber
        }

        let replacementDate = dateProvider.now
        let colorID = input.colorID
        let lookup = self.lookup

        return try await performWrite(
            materializingTagColorIDs: candidateBuiltInTagColorIDs([colorID]),
            beforeSave: beforeSave
        ) { context, herd in
            let resolved = try Self.activeQueueTarget(
                sessionID: sessionID,
                queueItemID: queueItemID,
                herd: herd,
                lookup: lookup,
                in: context
            )
            guard let animal = resolved.animal else {
                throw WorkingRepositoryError.animalNotFound
            }

            try CoreDataAnimalMutation.validateOwnedGraphIdentity(animal)
            let tags = CoreDataAnimalProjection.managedTags(animal)
            try Self.validateTagRelationships(
                tags,
                animal: animal,
                herd: herd
            )
            let states = try tags.map(CoreDataAnimalProjection.tagState)
            if let primaryState = AnimalTagService.primaryTag(in: states),
               let primaryTag = tags.first(where: { $0.id == primaryState.id }) {
                primaryTag.isActive = false
                primaryTag.isPrimary = false
                if primaryTag.removedAt == nil {
                    primaryTag.removedAt = replacementDate
                }
            }

            let replacementColor = try CoreDataAnimalMutation.resolveTagColor(
                id: colorID,
                herd: herd,
                lookup: lookup,
                in: context
            )
            let replacement = CDAnimalTag(context: context)
            replacement.id = try CoreDataAnimalMutation.uniqueID(
                for: CDAnimalTag.self,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            replacement.number = normalizedNumber
            replacement.isPrimary = true
            replacement.isActive = true
            replacement.assignedAt = replacementDate
            replacement.removedAt = nil
            replacement.color = replacementColor
            replacement.herd = herd
            replacement.animal = animal

            try CoreDataAnimalMutation.enforceActivePrimary(
                in: CoreDataAnimalProjection.managedTags(animal),
                preferredPrimaryID: (try replacement.requiredID())
            )

            resolved.queueItem.animalTagNumberSnapshot = normalizedNumber
            resolved.queueItem.animalTagColorIDSnapshot = (try replacementColor.map { try $0.requiredID() })
            try CoreDataAnimalMutation.rotateRevision(animal)

            try Self.validateSessionGraph(
                resolved.session,
                herdID: (try herd.requiredID())
            )
            return try WorkingMapper.makeQueueItemEditorSnapshot(
                session: resolved.session,
                queueItem: resolved.queueItem,
                animal: animal
            )
        }
    }

    // MARK: - Session start and collection

    @discardableResult
    func startSession(
        input: WorkingSessionStartInput,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws -> UUID {
        try WorkingTreatmentPlanRules.validate(input.plannedTreatments)

        let sourcePastureID = input.sourcePastureID
        let requestedAnimalIDs = input.animalIDs.map(Self.uniqueIDs)
        if let requestedAnimalIDs, requestedAnimalIDs.isEmpty {
            throw WorkingRepositoryError.noEligibleAnimals
        }

        let normalizedDate = Calendar.autoupdatingCurrent.startOfDay(for: input.date)
        let normalizedTemplateName = input.treatmentTemplateName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let templateName: String
        if let normalizedTemplateName, !normalizedTemplateName.isEmpty {
            templateName = normalizedTemplateName
        } else {
            templateName = "Working Session"
        }
        let plannedTreatmentsData = try JSONEncoder().encode(input.plannedTreatments)
        let lookup = self.lookup

        return try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let sourcePasture = try lookup.herdOwned(
                CDPasture.self,
                id: sourcePastureID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.pastureNotFound
            }

            let animals = try Self.animalsForSessionStart(
                requestedIDs: requestedAnimalIDs,
                sourcePasture: sourcePasture,
                herd: herd,
                in: context
            )
            try Self.validateStartAnimals(
                animals,
                sourcePasture: sourcePasture
            )

            let session = CDWorkingSession(context: context)
            session.id = try CoreDataAnimalMutation.uniqueID(
                for: CDWorkingSession.self,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            session.date = normalizedDate
            session.statusRawValue = WorkingSessionStatus.active.rawValue
            session.treatmentTemplateNameSnapshot = templateName
            session.plannedTreatmentsData = plannedTreatmentsData
            session.sourcePastureIDSnapshot = (try sourcePasture.requiredID())
            session.sourcePastureNameSnapshot = try sourcePasture.validatedName()
            session.herd = herd
            session.sourcePasture = sourcePasture

            for animal in try Self.sortedAnimalsByTag(animals) {
                try Self.collect(
                    animal,
                    into: session,
                    from: sourcePasture,
                    herd: herd,
                    lookup: lookup,
                    in: context
                )
            }

            return (try session.requiredID())
        }
    }

    func collectAnimals(
        sessionID: UUID,
        animalIDs: [UUID],
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil
    ) async throws {
        let animalIDs = Self.uniqueIDs(animalIDs)
        guard !animalIDs.isEmpty else {
            return
        }
        let lookup = self.lookup

        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDWorkingSession.self,
                id: sessionID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw WorkingRepositoryError.sessionNotFound
            }
            _ = try WorkingMapper.sessionDate(session)
            guard let rawValue = session.statusRawValue,
                  let status = WorkingSessionStatus(rawValue: rawValue) else {
                throw CoreDataWorkingMappingError.invalidSessionStatus(
                    sessionID: (try session.requiredID()),
                    value: session.statusRawValue
                )
            }
            guard status == .active else {
                throw WorkingRepositoryError.sessionAlreadyFinished
            }
            guard let sourcePasture = session.sourcePasture else {
                throw WorkingRepositoryError.pastureNotFound
            }
            guard sourcePasture.herd?.id == (try herd.requiredID()),
                  sourcePasture.id == session.sourcePastureIDSnapshot else {
                throw CoreDataWorkingRepositoryError.invalidSnapshotRelationship(
                    relationship: "WorkingSession.sourcePasture",
                    expectedID: session.sourcePastureIDSnapshot,
                    actualID: (try sourcePasture.requiredID())
                )
            }

            let animals = try CoreDataAnimalMutation.fetchAnimals(
                ids: animalIDs,
                herd: herd,
                in: context
            )
            guard animals.count == animalIDs.count else {
                throw WorkingRepositoryError.animalNotFound
            }

            let existingAnimalIDs = Set(
                try ((session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? [])
                    .map { try WorkingMapper.queueAnimalID(from: $0) }
            )
            let candidates = try animals.map {
                WorkingCollectionCandidate(
                    animalID: try $0.requiredID(),
                    activeSessionID: $0.activeWorkingSession?.id
                )
            }
            try WorkingCollectionRules.validateCollection(
                existingAnimalIDs: existingAnimalIDs,
                candidates: candidates,
                sessionID: (try session.requiredID())
            )

            guard try animals.allSatisfy({
                try Self.isEligibleForCollection($0, sourcePasture: sourcePasture)
            }) else {
                throw WorkingRepositoryError.animalNotEligibleForCollection
            }

            for animal in try Self.sortedAnimalsByTag(animals) {
                try Self.collect(
                    animal,
                    into: session,
                    from: sourcePasture,
                    herd: herd,
                    lookup: lookup,
                    in: context
                )
            }
        }
    }

    private func performWrite<Result: Sendable>(
        materializingTagColorIDs: Set<UUID> = [],
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)? = nil,
        _ operation: @escaping @Sendable (
            NSManagedObjectContext,
            CDHerd
        ) throws -> Result
    ) async throws -> Result {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }

        let selectionRevision = selection.selectionRevision
        let gate = workingWriteGate
        await gate.acquire()
        await animalWriteBoundary.beginAnimalWrite()

        do {
            try Task.checkCancellation()
            guard selection.currentHerdID == herdID,
                  selection.selectionRevision == selectionRevision else {
                throw CancellationError()
            }
            try pastureResidentWriteCoordinator.beginWorkingWrite()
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
            reservedTagColorDefaultSlot = try materializationReservesDefaultSlot(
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
            pastureResidentWriteCoordinator.endWorkingWrite()
            animalWriteBoundary.endAnimalWrite()
            await gate.release()
            throw error
        }

        let lookup = self.lookup
        let animalWriteBoundary = self.animalWriteBoundary
        do {
            let result = try await transactionExecutor.performWrite(
                herdID: herdID, expectedHerdRoot: selection.selectedRootIdentity,
                beforeSave: beforeSave,
                afterTransaction: {
                    animalWriteBoundary.endAnimalWrite()
                }
            ) { context in
                guard let herd = try lookup.herd(id: herdID, in: context) else {
                    throw HerdRepositoryError.missingHerd
                }
                try CoreDataAnimalMutation.validateLinkedAnimalTags(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedMovementRecords(herd: herd, in: context)
                try CoreDataAnimalMutation.validateLinkedImportedHistoryHerdOwnership(herd: herd, in: context)
                return try operation(context, herd)
            }
            CoreDataTagColorMaterializationCoordinator.shared.release(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: reservedTagColorIDs,
                releasesDefaultSlot: reservedTagColorDefaultSlot
            )
            pastureResidentWriteCoordinator.endWorkingWrite()
            await gate.release()
            return result
        } catch {
            CoreDataTagColorMaterializationCoordinator.shared.release(
                coordinationID: coordinationID,
                herdID: herdID,
                colorIDs: reservedTagColorIDs,
                releasesDefaultSlot: reservedTagColorDefaultSlot
            )
            pastureResidentWriteCoordinator.endWorkingWrite()
            await gate.release()
            throw error
        }
    }

    private func candidateBuiltInTagColorIDs(
        _ ids: [UUID?]
    ) -> Set<UUID> {
        Set(ids.compactMap { $0 })
            .intersection(TagColorDefaults.defaultColorIDs)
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

    private func materializationReservesDefaultSlot(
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
            try CoreDataLookup().scope(request, toHerd: herd, in: context)
            request.predicate = NSPredicate(
                format: "herd == %@ AND isHidden == NO AND isDefault == YES",
                herd
            )
            request.fetchLimit = 1
            return try context.count(for: request) == 0
        }
    }

    private func makeReadScope() throws -> (NSManagedObjectContext, UUID) {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        return (try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity), herdID)
    }

    // Per-session graph checks cannot detect an application ID reused
    // across sessions or between Working and standalone Animal history.
    // Validate every relevant complete selected-Herd record cohort once per
    // direct read, before projecting session or editor data.
    private nonisolated static func validateSelectedHerdWorkingRecordIdentity(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        try CoreDataAnimalMutation.validateLinkedImportedHistoryHerdOwnership(herd: herd, in: context)
        let queueRequest = NSFetchRequest<CDWorkingQueueItem>(
            entityName: CDWorkingQueueItem.coreDataEntityName
        )
        try CoreDataLookup().scope(queueRequest, toHerd: herd, in: context)
        queueRequest.predicate = NSPredicate(format: "herd == %@", herd)
        let queueItems = try context.fetch(queueRequest)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            queueItems,
            herdID: (try herd.requiredID())
        )
        for item in queueItems where item.session == nil {
            throw CoreDataWorkingRepositoryError.missingQueueSession(queueItemID: (try item.requiredID()))
        }

        let treatmentRequest = NSFetchRequest<CDWorkingTreatmentRecord>(
            entityName: CDWorkingTreatmentRecord.coreDataEntityName
        )
        try CoreDataLookup().scope(treatmentRequest, toHerd: herd, in: context)
        treatmentRequest.predicate = NSPredicate(format: "herd == %@", herd)
        let treatmentRecords = try context.fetch(treatmentRequest)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            treatmentRecords,
            herdID: (try herd.requiredID())
        )
        for record in treatmentRecords where record.session == nil {
            throw CoreDataWorkingRepositoryError.missingTreatmentSession(recordID: (try record.requiredID()))
        }

        // Health and pregnancy checks also belong to the Animal aggregate.
        // Validate their complete Herd scope, including standalone records,
        // so a Working read never accepts colliding source-record identities.
        let healthRequest = NSFetchRequest<CDHealthRecord>(
            entityName: CDHealthRecord.coreDataEntityName
        )
        try CoreDataLookup().scope(healthRequest, toHerd: herd, in: context)
        healthRequest.predicate = NSPredicate(format: "herd == %@", herd)
        let healthRecords = try context.fetch(healthRequest)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            healthRecords,
            herdID: (try herd.requiredID())
        )
        for record in healthRecords where record.workingSession != nil && record.animal == nil {
            throw CoreDataAnimalRepositoryError.missingHealthAnimalRelationship(
                recordID: (try record.requiredID())
            )
        }

        let pregnancyRequest = NSFetchRequest<CDPregnancyCheck>(
            entityName: CDPregnancyCheck.coreDataEntityName
        )
        try CoreDataLookup().scope(pregnancyRequest, toHerd: herd, in: context)
        pregnancyRequest.predicate = NSPredicate(format: "herd == %@", herd)
        let pregnancyChecks = try context.fetch(pregnancyRequest)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            pregnancyChecks,
            herdID: (try herd.requiredID())
        )
        for check in pregnancyChecks where check.workingSession != nil && check.animal == nil {
            throw CoreDataAnimalRepositoryError.missingPregnancyAnimalRelationship(
                recordID: (try check.requiredID())
            )
        }
    }

    nonisolated static func validateSessionGraph(
        _ session: CDWorkingSession,
        herdID: UUID
    ) throws {
        _ = try WorkingMapper.sessionDate(session)
        try validateHerdOwnership(
            relationship: "WorkingSession.herd",
            expectedHerdID: herdID,
            actualHerdID: session.herd?.id
        )

        if let sourcePasture = session.sourcePasture {
            try validateHerdOwnership(
                relationship: "WorkingSession.sourcePasture",
                expectedHerdID: herdID,
                actualHerdID: sourcePasture.herd?.id
            )
            try validateSnapshotRelationship(
                relationship: "WorkingSession.sourcePasture",
                expectedID: session.sourcePastureIDSnapshot,
                actualID: (try sourcePasture.requiredID())
            )
        }

        let queueItems = (session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? []
        let treatmentRecords = (session.treatmentRecords?.allObjects as? [CDWorkingTreatmentRecord]) ?? []
        let healthRecords = (session.healthRecords?.allObjects as? [CDHealthRecord]) ?? []
        let pregnancyChecks = (session.pregnancyChecks?.allObjects as? [CDPregnancyCheck]) ?? []
        let activeAnimals = (session.activeAnimals?.allObjects as? [CDAnimal]) ?? []

        try CoreDataAnimalMutation.validateUniqueApplicationIDs(queueItems, herdID: herdID)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(treatmentRecords, herdID: herdID)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(healthRecords, herdID: herdID)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(pregnancyChecks, herdID: herdID)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(activeAnimals, herdID: herdID)

        for item in queueItems {
            try validateHerdOwnership(
                relationship: "WorkingSession.queueItems",
                expectedHerdID: herdID,
                actualHerdID: item.herd?.id
            )
            try Self.validateQueueSessionRelationship(
                item,
                session: session,
                herdID: herdID
            )

            if let animal = item.animal {
                try validateHerdOwnership(
                    relationship: "WorkingQueueItem.animal",
                    expectedHerdID: herdID,
                    actualHerdID: animal.herd?.id
                )
                try validateSnapshotRelationship(
                    relationship: "WorkingQueueItem.animal",
                    expectedID: item.animalIDSnapshot,
                    actualID: (try animal.requiredID())
                )
            }
            if let collectedFromPasture = item.collectedFromPasture {
                try validateHerdOwnership(
                    relationship: "WorkingQueueItem.collectedFromPasture",
                    expectedHerdID: herdID,
                    actualHerdID: collectedFromPasture.herd?.id
                )
                try validateSnapshotRelationship(
                    relationship: "WorkingQueueItem.collectedFromPasture",
                    expectedID: item.collectedFromPastureIDSnapshot,
                    actualID: (try collectedFromPasture.requiredID())
                )
            }
            if let destinationPasture = item.destinationPasture {
                try validateHerdOwnership(
                    relationship: "WorkingQueueItem.destinationPasture",
                    expectedHerdID: herdID,
                    actualHerdID: destinationPasture.herd?.id
                )
                try validateSnapshotRelationship(
                    relationship: "WorkingQueueItem.destinationPasture",
                    expectedID: item.destinationPastureIDSnapshot,
                    actualID: (try destinationPasture.requiredID())
                )
            }
        }

        for record in treatmentRecords {
            guard record.treatmentItemID != nil,
                  record.animalIDSnapshot != nil else {
                throw CoreDataWorkingMappingError.corruptTreatmentRecord(recordID: (try record.requiredID()))
            }
            _ = try WorkingMapper.treatmentDate(record)
            try validateHerdOwnership(
                relationship: "WorkingSession.treatmentRecords",
                expectedHerdID: herdID,
                actualHerdID: record.herd?.id
            )
            guard let owningSession = record.session else {
                throw CoreDataWorkingRepositoryError.missingTreatmentSession(recordID: (try record.requiredID()))
            }
            guard owningSession.herd?.id == herdID else {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "WorkingTreatmentRecord.session",
                    expectedHerdID: herdID,
                    actualHerdID: owningSession.herd?.id
                )
            }
            guard owningSession.objectID == session.objectID else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "WorkingTreatmentRecord.session",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: (try owningSession.requiredID())
                )
            }
            if let animal = record.animal {
                try validateHerdOwnership(
                    relationship: "WorkingTreatmentRecord.animal",
                    expectedHerdID: herdID,
                    actualHerdID: animal.herd?.id
                )
                try validateSnapshotRelationship(
                    relationship: "WorkingTreatmentRecord.animal",
                    expectedID: record.animalIDSnapshot,
                    actualID: (try animal.requiredID())
                )
            }
        }

        for record in healthRecords {
            try validateHerdOwnership(
                relationship: "WorkingSession.healthRecords",
                expectedHerdID: herdID,
                actualHerdID: record.herd?.id
            )
            guard let workingSession = record.workingSession else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "HealthRecord.workingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: nil
                )
            }
            guard workingSession.herd?.id == herdID else {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "HealthRecord.workingSession",
                    expectedHerdID: herdID,
                    actualHerdID: workingSession.herd?.id
                )
            }
            guard workingSession.objectID == session.objectID else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "HealthRecord.workingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: (try workingSession.requiredID())
                )
            }
            guard let animal = record.animal else {
                throw CoreDataAnimalRepositoryError.missingHealthAnimalRelationship(
                    recordID: (try record.requiredID())
                )
            }
            try validateHerdOwnership(
                relationship: "HealthRecord.animal",
                expectedHerdID: herdID,
                actualHerdID: animal.herd?.id
            )
        }

        for check in pregnancyChecks {
            try validateHerdOwnership(
                relationship: "WorkingSession.pregnancyChecks",
                expectedHerdID: herdID,
                actualHerdID: check.herd?.id
            )
            guard let workingSession = check.workingSession else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "PregnancyCheck.workingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: nil
                )
            }
            guard workingSession.herd?.id == herdID else {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "PregnancyCheck.workingSession",
                    expectedHerdID: herdID,
                    actualHerdID: workingSession.herd?.id
                )
            }
            guard workingSession.objectID == session.objectID else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "PregnancyCheck.workingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: (try workingSession.requiredID())
                )
            }
            guard let animal = check.animal else {
                throw CoreDataAnimalRepositoryError.missingPregnancyAnimalRelationship(
                    recordID: (try check.requiredID())
                )
            }
            try validateHerdOwnership(
                relationship: "PregnancyCheck.animal",
                expectedHerdID: herdID,
                actualHerdID: animal.herd?.id
            )
            if let sire = check.sire {
                try validateHerdOwnership(
                    relationship: "PregnancyCheck.sire",
                    expectedHerdID: herdID,
                    actualHerdID: sire.herd?.id
                )
            }
        }

        for animal in activeAnimals {
            try validateHerdOwnership(
                relationship: "WorkingSession.activeAnimals",
                expectedHerdID: herdID,
                actualHerdID: animal.herd?.id
            )
            guard let activeSession = animal.activeWorkingSession else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "Animal.activeWorkingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: nil
                )
            }
            guard activeSession.herd?.id == herdID else {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "Animal.activeWorkingSession",
                    expectedHerdID: herdID,
                    actualHerdID: activeSession.herd?.id
                )
            }
            guard activeSession.objectID == session.objectID else {
                throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                    relationship: "Animal.activeWorkingSession",
                    expectedSessionID: (try session.requiredID()),
                    actualSessionID: (try activeSession.requiredID())
                )
            }
        }
    }

    private nonisolated static func validateHerdOwnership(
        relationship: String,
        expectedHerdID: UUID,
        actualHerdID: UUID?
    ) throws {
        guard actualHerdID == expectedHerdID else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: relationship,
                expectedHerdID: expectedHerdID,
                actualHerdID: actualHerdID
            )
        }
    }

    private nonisolated static func validateSessionRelationship(
        relationship: String,
        expectedSessionID: UUID,
        actualSessionID: UUID?
    ) throws {
        guard actualSessionID == expectedSessionID else {
            throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                relationship: relationship,
                expectedSessionID: expectedSessionID,
                actualSessionID: actualSessionID
            )
        }
    }

    private nonisolated static func validateSnapshotRelationship(
        relationship: String,
        expectedID: UUID?,
        actualID: UUID?
    ) throws {
        guard actualID == expectedID else {
            throw CoreDataWorkingRepositoryError.invalidSnapshotRelationship(
                relationship: relationship,
                expectedID: expectedID,
                actualID: actualID
            )
        }
    }
}

private extension CoreDataWorkingRepository {
    nonisolated static func validateTagRelationships(
        _ tags: [CDAnimalTag],
        animal: CDAnimal,
        herd: CDHerd
    ) throws {
        for tag in tags {
            guard tag.herd?.id == (try herd.requiredID()) else {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "Animal.tags",
                    expectedHerdID: (try herd.requiredID()),
                    actualHerdID: tag.herd?.id
                )
            }
            guard tag.animal?.objectID == animal.objectID else {
                throw CoreDataWorkingRepositoryError.invalidSnapshotRelationship(
                    relationship: "AnimalTag.animal",
                    expectedID: (try animal.requiredID()),
                    actualID: tag.animal?.id
                )
            }
            if let color = tag.color,
               color.herd?.id != (try herd.requiredID()) {
                throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                    relationship: "AnimalTag.color",
                    expectedHerdID: (try herd.requiredID()),
                    actualHerdID: color.herd?.id
                )
            }
        }
    }

    nonisolated static func validateQueueSessionRelationship(
        _ queueItem: CDWorkingQueueItem,
        session: CDWorkingSession,
        herdID: UUID
    ) throws {
        _ = try WorkingMapper.queueAnimalID(from: queueItem)
        guard let owningSession = queueItem.session else {
            throw CoreDataWorkingRepositoryError.missingQueueSession(queueItemID: (try queueItem.requiredID()))
        }
        guard owningSession.herd?.id == herdID else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.session",
                expectedHerdID: herdID,
                actualHerdID: owningSession.herd?.id
            )
        }
        guard owningSession.objectID == session.objectID else {
            throw CoreDataWorkingRepositoryError.invalidSessionRelationship(
                relationship: "WorkingQueueItem.session",
                expectedSessionID: (try session.requiredID()),
                actualSessionID: (try owningSession.requiredID())
            )
        }
    }

    nonisolated static func activeQueueTarget(
        sessionID: UUID,
        queueItemID: UUID,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> (
        session: CDWorkingSession,
        queueItem: CDWorkingQueueItem,
        animal: CDAnimal?
    ) {
        guard let session = try lookup.herdOwned(
            CDWorkingSession.self,
            id: sessionID,
            herdID: (try herd.requiredID()),
            in: context
        ) else {
            throw WorkingRepositoryError.sessionNotFound
        }
        _ = try WorkingMapper.sessionDate(session)
        guard let rawValue = session.statusRawValue,
                  let status = WorkingSessionStatus(rawValue: rawValue) else {
            throw CoreDataWorkingMappingError.invalidSessionStatus(
                sessionID: (try session.requiredID()),
                value: session.statusRawValue
            )
        }
        guard status == .active else {
            throw WorkingRepositoryError.sessionAlreadyFinished
        }

        guard let queueItem = try lookup.herdOwned(
            CDWorkingQueueItem.self,
            id: queueItemID,
            herdID: (try herd.requiredID()),
            in: context
        ) else {
            throw WorkingRepositoryError.queueItemNotFound
        }
        try validateQueueSessionRelationship(
            queueItem,
            session: session,
            herdID: (try herd.requiredID())
        )

        _ = try CoreDataWorkingLifecycleMutation.validatedQueueItems(session, herd: herd)

        guard (try queueItem.animal.map { try $0.requiredID() }) == queueItem.animalIDSnapshot || queueItem.animal == nil else {
            throw CoreDataWorkingRepositoryError.invalidSnapshotRelationship(
                relationship: "WorkingQueueItem.animal",
                expectedID: queueItem.animalIDSnapshot,
                actualID: queueItem.animal?.id
            )
        }

        if let animal = queueItem.animal, animal.herd?.id != (try herd.requiredID()) {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.animal",
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: animal.herd?.id
            )
        }

        return (session, queueItem, queueItem.animal)
    }

    nonisolated static func uniqueIDs(_ ids: [UUID]) -> [UUID] {
        ids.reduce(into: [UUID]()) { result, id in
            guard !result.contains(id) else { return }
            result.append(id)
        }
    }

    nonisolated static func animalsForSessionStart(
        requestedIDs: [UUID]?,
        sourcePasture: CDPasture,
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDAnimal] {
        if let requestedIDs {
            let animals = try CoreDataAnimalMutation.fetchAnimals(
                ids: requestedIDs,
                herd: herd,
                in: context
            )
            guard animals.count == requestedIDs.count else {
                throw WorkingRepositoryError.animalNotFound
            }
            return animals
        }

        let animals = try CoreDataAnimalMutation.fetchAnimals(
            herd: herd,
            in: context
        )
        let eligible = try animals.filter {
            try isEligibleForCollection($0, sourcePasture: sourcePasture)
        }
        guard !eligible.isEmpty else {
            throw WorkingRepositoryError.noEligibleAnimals
        }
        return eligible
    }

    nonisolated static func validateStartAnimals(
        _ animals: [CDAnimal],
        sourcePasture: CDPasture
    ) throws {
        if animals.contains(where: { $0.activeWorkingSession != nil }) {
            throw WorkingRepositoryError.animalAlreadyInAnotherSession
        }

        guard try animals.allSatisfy({
            try isEligibleForCollection($0, sourcePasture: sourcePasture)
        }) else {
            throw WorkingRepositoryError.animalNotEligibleForCollection
        }
    }

    nonisolated static func isEligibleForCollection(
        _ animal: CDAnimal,
        sourcePasture: CDPasture
    ) throws -> Bool {
        guard let currentPasture = animal.currentPasture else {
            return false
        }
        guard let animalHerdID = animal.herd?.id else {
            throw CoreDataAnimalRepositoryError.missingAnimalHerdRelationship(animalID: (try animal.requiredID()))
        }
        guard let sourceHerdID = sourcePasture.herd?.id else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingSession.sourcePasture",
                expectedHerdID: animalHerdID,
                actualHerdID: nil
            )
        }
        guard currentPasture.herd?.id == sourceHerdID else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "Animal.currentPasture",
                expectedHerdID: sourceHerdID,
                actualHerdID: currentPasture.herd?.id
            )
        }

        return try CoreDataAnimalProjection.status(animal) == .active
            && !animal.isArchived
            && currentPasture.id == (try sourcePasture.requiredID())
            && animal.activeWorkingSession == nil
    }

    nonisolated static func collect(
        _ animal: CDAnimal,
        into session: CDWorkingSession,
        from sourcePasture: CDPasture,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws {
        guard animal.herd?.id == (try herd.requiredID()) else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.animal",
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: animal.herd?.id
            )
        }
        guard sourcePasture.herd?.id == (try herd.requiredID()) else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.collectedFromPasture",
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: sourcePasture.herd?.id
            )
        }
        guard session.herd?.id == (try herd.requiredID()) else {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.session",
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: session.herd?.id
            )
        }

        let primary = try CoreDataAnimalProjection.primaryTagFields(
            CoreDataAnimalProjection.managedTags(animal)
        )
        let damPrimary = try animal.dam.map {
            try CoreDataAnimalProjection.primaryTagFields(
                CoreDataAnimalProjection.managedTags($0)
            )
        }
        let damDisplayTagNumber = animal.dam.map { _ in
            AnimalDisplayTagFormatter.displayTagNumber(
                from: damPrimary?.number ?? ""
            )
        }
        if let dam = animal.dam, dam.herd?.id != (try herd.requiredID()) {
            throw CoreDataWorkingRepositoryError.invalidHerdOwnership(
                relationship: "WorkingQueueItem.animal.dam",
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: dam.herd?.id
            )
        }

        let item = CDWorkingQueueItem(context: context)
        item.id = try CoreDataAnimalMutation.uniqueID(
            for: CDWorkingQueueItem.self,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )
        item.statusRawValue = WorkingQueueStatus.queued.rawValue
        item.completedAt = nil
        item.animalIDSnapshot = (try animal.requiredID())
        item.animalTagNumberSnapshot = primary.number
        item.animalTagColorIDSnapshot = primary.colorID
        item.animalNameSnapshot = animal.name
        item.animalSexRawValueSnapshot = try CoreDataAnimalProjection.sex(animal).rawValue
        item.animalDamDisplayTagNumberSnapshot = damDisplayTagNumber
        item.animalDamDisplayTagColorIDSnapshot = damPrimary?.colorID
        item.collectedFromPastureIDSnapshot = (try sourcePasture.requiredID())
        item.collectedFromPastureNameSnapshot = try sourcePasture.validatedName()
        item.destinationPastureIDSnapshot = nil
        item.destinationPastureNameSnapshot = nil
        item.herd = herd
        item.session = session
        item.animal = animal
        item.collectedFromPasture = sourcePasture
        item.destinationPasture = nil

        animal.currentPasture = nil
        animal.activeWorkingSession = session
        try CoreDataAnimalMutation.rotateRevision(animal)
    }

    nonisolated static func sortedAnimalsByTag(
        _ animals: [CDAnimal]
    ) throws -> [CDAnimal] {
        let keyed = try animals.map { animal in
            (
                animal: animal,
                tag: try CoreDataAnimalProjection.primaryTagFields(
                    CoreDataAnimalProjection.managedTags(animal)
                ).number
            )
        }
        return try keyed.sorted { lhs, rhs in
            let comparison = lhs.tag.localizedStandardCompare(rhs.tag)
            if comparison != .orderedSame {
                return comparison == .orderedAscending
            }
            return (try lhs.animal.requiredID()).uuidString < (try rhs.animal.requiredID()).uuidString
        }.map(\.animal)
    }
}

