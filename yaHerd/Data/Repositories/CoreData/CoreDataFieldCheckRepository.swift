@preconcurrency import CoreData
import Foundation

enum CoreDataFieldCheckFindingMutationOperation: Sendable {
    case add
    case update
    case updateStatus
    case delete
}

enum CoreDataFieldCheckFindingMutationCheckpoint: Sendable {
    case findingMutationStaged(
        operation: CoreDataFieldCheckFindingMutationOperation,
        sessionID: UUID,
        findingID: UUID
    )
    case missingSynchronizationStaged(
        operation: CoreDataFieldCheckFindingMutationOperation,
        sessionID: UUID,
        findingID: UUID
    )
}

@MainActor
final class CoreDataFieldCheckRepository: FieldCheckRepository {
    private let selection: any CurrentHerdSelectionReading
    private let contextFactory: CoreDataContextFactory
    private let transactionExecutor: CoreDataTransactionExecutor
    private let animalWriteBoundary: CoreDataAnimalWriteBoundary
    private let fieldCheckWriteGate: CoreDataAsyncSerialGate
    private let pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator
    private nonisolated let lookup: CoreDataLookup
    private let findingMutationCheckpoint: (@Sendable (
        CoreDataFieldCheckFindingMutationCheckpoint,
        NSManagedObjectContext
    ) throws -> Void)?

    init(
        selection: any CurrentHerdSelectionReading,
        contextFactory: CoreDataContextFactory,
        transactionExecutor: CoreDataTransactionExecutor,
        animalWriteBoundary: CoreDataAnimalWriteBoundary,
        fieldCheckWriteGate: CoreDataAsyncSerialGate,
        pastureResidentWriteCoordinator: CoreDataPastureResidentWriteCoordinator,
        lookup: CoreDataLookup,
        findingMutationCheckpoint: (@Sendable (
            CoreDataFieldCheckFindingMutationCheckpoint,
            NSManagedObjectContext
        ) throws -> Void)? = nil
    ) {
        self.selection = selection
        self.contextFactory = contextFactory
        self.transactionExecutor = transactionExecutor
        self.animalWriteBoundary = animalWriteBoundary
        self.fieldCheckWriteGate = fieldCheckWriteGate
        self.pastureResidentWriteCoordinator = pastureResidentWriteCoordinator
        self.lookup = lookup
        self.findingMutationCheckpoint = findingMutationCheckpoint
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
            fieldCheckWriteGate: assembly.fieldCheckWriteGate,
            pastureResidentWriteCoordinator: assembly.pastureResidentWriteCoordinator,
            lookup: assembly.lookup
        )
    }

    convenience init(
        selection: any CurrentHerdSelectionReading,
        assembly: CoreDataPersistenceAssembly,
        findingMutationCheckpoint: @escaping @Sendable (
            CoreDataFieldCheckFindingMutationCheckpoint,
            NSManagedObjectContext
        ) throws -> Void
    ) {
        self.init(
            selection: selection,
            contextFactory: assembly.contextFactory,
            transactionExecutor: assembly.transactionExecutor,
            animalWriteBoundary: assembly.animalWriteBoundary,
            fieldCheckWriteGate: assembly.fieldCheckWriteGate,
            pastureResidentWriteCoordinator: assembly.pastureResidentWriteCoordinator,
            lookup: assembly.lookup,
            findingMutationCheckpoint: findingMutationCheckpoint
        )
    }

    // MARK: - Reads

    func fetchSessions() throws -> [FieldCheckSessionSummary] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            let sessions = try Self.fetchSessions(herd: herd, in: context)
            try Self.validateFieldCheckIdentity(herd: herd, in: context)
            // Validate dates for the requested chronological list, not for
            // unrelated sessions used only by identity/relationship checks.
            let summaries = try sessions.map {
                try FieldCheckMapper.makeSessionSummary(from: $0)
            }
            return summaries.sorted {
                if $0.startedAt != $1.startedAt {
                    return $0.startedAt > $1.startedAt
                }
                return $0.id.uuidString < $1.id.uuidString
            }
        }
    }

    func fetchSessionDetail(id: UUID) throws -> FieldCheckSessionDetailSnapshot? {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try Self.validateLinkedImportedFieldCheckHerdOwnership(herd: herd, in: context)
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: id,
                herdID: herdID,
                in: context
            ) else {
                return nil
            }
            try Self.validateFieldCheckIdentity(herd: herd, in: context)
            return try FieldCheckMapper.makeSessionDetail(from: session)
        }
    }

    func fetchOpenFindings(limit: Int) throws -> [FieldCheckFindingSnapshot] {
        let (context, herdID) = try makeReadScope()
        return try context.performAndWait {
            guard let herd = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            try Self.validateLinkedImportedFieldCheckHerdOwnership(herd: herd, in: context)
            let findings = try Self.fetchFindings(herd: herd, in: context)
            try CoreDataAnimalMutation.validateUniqueApplicationIDs(
                findings,
                herdID: (try herd.requiredID())
            )
            for finding in findings {
                try Self.validateFindingReadRelationship(
                    finding,
                    selectedHerd: herd
                )
            }
            let dated = try findings.map { finding in
                (finding: finding, date: try FieldCheckMapper.recordedAt(from: finding))
            }
            let open = try dated
                .filter { try Self.findingStatus($0.finding) != .resolved }
                .sorted {
                    if $0.date != $1.date {
                        return $0.date > $1.date
                    }
                    return (try $0.finding.requiredID()).uuidString < (try $1.finding.requiredID()).uuidString
                }
            let selected = limit > 0 ? Array(open.prefix(limit)) : open
            return try selected.map {
                try FieldCheckMapper.makeFindingSnapshot(from: $0.finding)
            }
        }
    }

    // MARK: - Session creation and lifecycle

    func createSession(input: FieldCheckSessionStartInput) async throws -> UUID {
        try await createSession(input: input, beforeSave: nil)
    }

    func createSession(
        input: FieldCheckSessionStartInput,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws -> UUID {
        let lookup = self.lookup
        return try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let pasture = try lookup.herdOwned(
                CDPasture.self,
                id: input.pastureID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.pastureNotFound
            }

            // Validate once per roster, before persisting any Animal type snapshots.
            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            let rosterAnimals = try Self.sortedRoster(
                Self.fetchActiveAnimals(pasture: pasture, herd: herd, in: context)
            )

            let session = CDFieldCheckSession(context: context)
            session.id = try CoreDataAnimalMutation.uniqueID(
                for: CDFieldCheckSession.self,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            session.startedAt = input.startedAt
            session.completedAt = nil
            session.notes = input.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            session.expectedHeadCountSnapshot = Int64(rosterAnimals.count)
            session.quickCowCount = 0
            session.quickHeiferCount = 0
            session.quickCalfCount = 0
            session.quickBullCount = 0
            session.quickSteerCount = 0
            session.pastureIDSnapshot = (try pasture.requiredID())
            session.pastureNameSnapshot = try pasture.validatedName().trimmingCharacters(in: .whitespacesAndNewlines)
            session.pastureArchivedAt = nil
            session.herd = herd
            session.pasture = pasture

            for animal in rosterAnimals {
                _ = try Self.insertAnimalCheck(
                    for: animal,
                    in: session,
                    wasExpectedAtStart: true,
                    countedAt: nil,
                    herd: herd,
                    lookup: lookup,
                    in: context
                )
            }

            return (try session.requiredID())
        }
    }

    func completeSession(id: UUID) async throws {
        try await completeSession(id: id, beforeSave: nil)
    }

    func completeSession(id: UUID, review: FieldCheckCompletionReview) async throws {
        try await completeSession(id: id, review: review, beforeSave: nil)
    }

    func completeSession(
        id: UUID,
        review: FieldCheckCompletionReview? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            _ = try FieldCheckMapper.startedAt(from: session)
            if let review {
                try Self.validateFieldCheckIdentity(herd: herd, in: context)
                let current = try FieldCheckMapper.makeSessionDetail(from: session)
                guard review.matches(current) else { throw StaleFieldCheckSessionError() }
            }
            guard FieldCheckSessionLockRules.canEditSessionData(
                completedAt: session.completedAt
            ) else {
                return
            }

            try Self.normalizeQuickAnimalTypeCounts(for: session)
            session.completedAt = .now
        }
    }

    func reopenSession(id: UUID) async throws {
        try await reopenSession(id: id, beforeSave: nil)
    }

    func reopenSession(id: UUID, expectedCompletedAt: Date) async throws {
        try await reopenSession(id: id, expectedCompletedAt: expectedCompletedAt, beforeSave: nil)
    }

    func reopenSession(
        id: UUID,
        expectedCompletedAt: Date? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: id,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            _ = try FieldCheckMapper.startedAt(from: session)
            if let expectedCompletedAt {
                guard session.completedAt == expectedCompletedAt,
                      session.pastureArchivedAt == nil, session.pasture != nil else {
                    throw StaleFieldCheckSessionError()
                }
            }
            session.completedAt = nil
        }
    }

    // MARK: - Session state

    func updateQuickAnimalTypeCounts(
        sessionID: UUID,
        counts: [AnimalType: Int]
    ) async throws {
        try await updateQuickAnimalTypeCounts(
            sessionID: sessionID,
            counts: counts,
            beforeSave: nil
        )
    }

    func updateQuickAnimalTypeCounts(
        sessionID: UUID,
        counts: [AnimalType: Int],
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        _ = try await persistQuickAnimalTypeCounts(sessionID: sessionID, counts: counts, expectedCounts: nil, beforeSave: beforeSave)
    }

    func updateQuickAnimalTypeCounts(sessionID: UUID, counts: [AnimalType: Int], expectedCounts: [AnimalType: Int]) async throws -> [AnimalType: Int] {
        try await persistQuickAnimalTypeCounts(sessionID: sessionID, counts: counts, expectedCounts: expectedCounts, beforeSave: nil)
    }

    private func persistQuickAnimalTypeCounts(
        sessionID: UUID,
        counts: [AnimalType: Int],
        expectedCounts: [AnimalType: Int]?,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws -> [AnimalType: Int] {
        let lookup = self.lookup
        return try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: sessionID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            try Self.ensureSessionIsEditable(session)
            if let expectedCounts,
               try Self.normalizedQuickAnimalTypeCounts(Self.currentQuickAnimalTypeCounts(for: session), for: session) != expectedCounts {
                throw StaleFieldCheckCountsError()
            }
            let saved = try Self.normalizedQuickAnimalTypeCounts(counts, for: session)
            try Self.applyQuickAnimalTypeCounts(saved, to: session)
            return saved
        }
    }

    func updateNotes(sessionID: UUID, notes: String) async throws {
        try await updateNotes(sessionID: sessionID, notes: notes, beforeSave: nil)
    }

    func updateNotes(sessionID: UUID, notes: String, expectedNotes: String) async throws {
        try await updateNotes(sessionID: sessionID, notes: notes, expectedNotes: expectedNotes, beforeSave: nil)
    }

    func updateNotes(
        sessionID: UUID,
        notes: String,
        expectedNotes: String? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: sessionID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            try Self.ensureSessionIsEditable(session)
            if let expectedNotes,
               session.notes.trimmingCharacters(in: .whitespacesAndNewlines) != expectedNotes.trimmingCharacters(in: .whitespacesAndNewlines) {
                throw StaleFieldCheckNotesError()
            }
            session.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func setAnimalCheckCounted(
        sessionID: UUID,
        animalCheckID: UUID,
        isCounted: Bool
    ) async throws {
        try await setAnimalCheckCounted(
            sessionID: sessionID,
            animalCheckID: animalCheckID,
            isCounted: isCounted,
            beforeSave: nil
        )
    }

    func setAnimalCheckCounted(
        sessionID: UUID,
        animalCheckID: UUID,
        isCounted: Bool,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let check = try Self.requiredAnimalCheck(
                id: animalCheckID,
                sessionID: sessionID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            guard let session = check.session else {
                throw CoreDataFieldCheckMappingError.missingAnimalCheckSession(checkID: (try check.requiredID()))
            }
            try Self.ensureSessionIsEditable(session)

            if isCounted {
                check.countedAt = .now
                check.missingConfirmedAt = nil
            } else {
                check.countedAt = nil
            }
            try Self.normalizeQuickAnimalTypeCounts(for: session)
        }
    }

    func setAnimalCheckMissing(
        sessionID: UUID,
        animalCheckID: UUID,
        isMissing: Bool
    ) async throws {
        try await setAnimalCheckMissing(
            sessionID: sessionID,
            animalCheckID: animalCheckID,
            isMissing: isMissing,
            beforeSave: nil
        )
    }

    func setAnimalCheckMissing(
        sessionID: UUID,
        animalCheckID: UUID,
        isMissing: Bool,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let check = try Self.requiredAnimalCheck(
                id: animalCheckID,
                sessionID: sessionID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            guard let session = check.session else {
                throw CoreDataFieldCheckMappingError.missingAnimalCheckSession(checkID: (try check.requiredID()))
            }
            try Self.ensureSessionIsEditable(session)

            if isMissing {
                check.missingConfirmedAt = .now
                check.countedAt = nil
            } else {
                check.missingConfirmedAt = nil
            }
            try Self.normalizeQuickAnimalTypeCounts(for: session)
        }
    }

    // MARK: - Tracked animals

    func addTrackedAnimalToSession(
        sessionID: UUID,
        animalID: UUID,
        checkedAt: Date
    ) async throws {
        try await addTrackedAnimalToSession(
            sessionID: sessionID,
            animalID: animalID,
            checkedAt: checkedAt,
            beforeSave: nil
        )
    }

    func addTrackedAnimalToSession(
        sessionID: UUID,
        animalID: UUID,
        checkedAt: Date,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: sessionID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            try Self.ensureSessionIsEditable(session)

            guard let animal = try lookup.herdOwned(
                CDAnimal.self,
                id: animalID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.animalNotFound
            }
            _ = try CoreDataAnimalProjection.birthDate(animal)
            guard !animal.isArchived,
                  try CoreDataAnimalProjection.status(animal) == .active else {
                throw FieldCheckRepositoryError.animalNotActive
            }
            _ = try CoreDataAnimalMutation.aggregateTagStates(animal)

            guard let destinationPasture = try Self.sessionPasture(
                for: session,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            ) else {
                throw FieldCheckRepositoryError.pastureNotFound
            }

            if let existing = try Self.animalCheck(for: animalID, in: session) {
                existing.countedAt = checkedAt
                existing.missingConfirmedAt = nil
                if animal.currentPasture?.id != (try destinationPasture.requiredID()) {
                    try CoreDataAnimalMutation.move(
                        animal,
                        to: destinationPasture,
                        herd: herd,
                        in: context,
                        at: checkedAt
                    )
                    try CoreDataAnimalMutation.rotateRevision(animal)
                }
                try Self.normalizeQuickAnimalTypeCounts(for: session)
                return
            }

            try CoreDataAnimalMutation.validateLinkedClinicalHistory(herd: herd, in: context)
            if animal.currentPasture?.id != (try destinationPasture.requiredID()) {
                try CoreDataAnimalMutation.move(
                    animal,
                    to: destinationPasture,
                    herd: herd,
                    in: context,
                    at: checkedAt
                )
                try CoreDataAnimalMutation.rotateRevision(animal)
            }

            _ = try Self.insertAnimalCheck(
                for: animal,
                in: session,
                wasExpectedAtStart: false,
                countedAt: checkedAt,
                herd: herd,
                lookup: lookup,
                in: context
            )
            session.expectedHeadCountSnapshot += 1
            try Self.normalizeQuickAnimalTypeCounts(for: session)
        }
    }

    // MARK: - Findings

    func addFinding(
        sessionID: UUID,
        input: FieldCheckFindingInput
    ) async throws {
        try await addFinding(sessionID: sessionID, input: input, beforeSave: nil)
    }

    func addFinding(
        sessionID: UUID,
        input: FieldCheckFindingInput,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        let findingMutationCheckpoint = self.findingMutationCheckpoint
        try await performWrite(beforeSave: beforeSave) { context, herd in
            guard let session = try lookup.herdOwned(
                CDFieldCheckSession.self,
                id: sessionID,
                herdID: (try herd.requiredID()),
                in: context
            ) else {
                throw FieldCheckRepositoryError.sessionNotFound
            }
            try Self.ensureSessionIsEditable(session)

            let animal = try Self.optionalAnimal(
                id: input.animalID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            let linkedAnimalID = try input.animalID ?? animal.map { try $0.requiredID() }
            let check = try linkedAnimalID.flatMap {
                try Self.animalCheck(for: $0, in: session)
            }

            // Preserve the recorded roster snapshot. Consult the live tag only
            // when no roster check exists, and reject incomplete imported dates.
            let livePrimary: AnimalPrimaryTagFields?
            if check == nil {
                livePrimary = try animal.map(Self.primaryTagFields)
            } else {
                livePrimary = nil
            }

            let finding = CDFieldCheckFinding(context: context)
            finding.id = try CoreDataAnimalMutation.uniqueID(
                for: CDFieldCheckFinding.self,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            finding.recordedAt = input.recordedAt
            finding.typeRawValue = input.type.rawValue
            finding.severityRawValue = input.severity.rawValue
            finding.statusRawValue = input.status.rawValue
            finding.note = input.note.trimmingCharacters(in: .whitespacesAndNewlines)
            finding.animalIDSnapshot = linkedAnimalID
            finding.animalDisplayTagNumberSnapshot = check?.rosterTagNumberSnapshot
                ?? livePrimary?.number
            // A roster check captures the original color, including a nil
            // color for animals that were untagged when the check began.
            // Only findings without a roster check use the live animal.
            finding.animalDisplayTagColorIDSnapshot = check != nil
                ? check?.rosterTagColorIDSnapshot
                : livePrimary?.colorID
            finding.animalNameSnapshot = check?.animalNameSnapshot ?? animal?.name
            finding.pastureNameSnapshot = session.pastureNameSnapshot
            finding.herd = herd
            finding.session = session
            finding.animal = animal

            try findingMutationCheckpoint?(
                .findingMutationStaged(
                    operation: .add,
                    sessionID: sessionID,
                    findingID: (try finding.requiredID())
                ),
                context
            )

            try Self.applyFindingSideEffects(
                input: input,
                linkedAnimalID: linkedAnimalID,
                session: session
            )
        }
    }

    func updateFinding(
        sessionID: UUID,
        findingID: UUID,
        input: FieldCheckFindingInput
    ) async throws {
        try await updateFinding(
            sessionID: sessionID,
            findingID: findingID,
            input: input,
            beforeSave: nil
        )
    }

    func updateFinding(sessionID: UUID, findingID: UUID, input: FieldCheckFindingInput, expected: FieldCheckFindingSnapshot) async throws {
        try await updateFinding(sessionID: sessionID, findingID: findingID, input: input, expected: expected, beforeSave: nil)
    }

    func updateFinding(
        sessionID: UUID,
        findingID: UUID,
        input: FieldCheckFindingInput,
        expected: FieldCheckFindingSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        let findingMutationCheckpoint = self.findingMutationCheckpoint
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let finding = try Self.requiredFinding(
                id: findingID,
                sessionID: sessionID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            guard let session = finding.session else {
                throw CoreDataFieldCheckMappingError.missingFindingSession(findingID: (try finding.requiredID()))
            }
            try Self.ensureSessionIsEditable(session)
            if let expected, try FieldCheckMapper.makeFindingSnapshot(from: finding) != expected {
                throw StaleFieldCheckFindingError()
            }

            let oldLinkedAnimalID = finding.animalIDSnapshot
            let oldShouldSyncMissing =
                try Self.findingType(finding) == .missingAnimal
                && Self.findingStatus(finding) != .resolved

            let animal = try Self.optionalAnimal(
                id: input.animalID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            let linkedAnimalID = try input.animalID ?? animal.map { try $0.requiredID() }
            let check = try linkedAnimalID.flatMap {
                try Self.animalCheck(for: $0, in: session)
            }

            // Preserve the recorded roster snapshot. Consult the live tag only
            // when no roster check exists, and reject incomplete imported dates.
            let livePrimary: AnimalPrimaryTagFields?
            if check == nil {
                livePrimary = try animal.map(Self.primaryTagFields)
            } else {
                livePrimary = nil
            }

            finding.recordedAt = input.recordedAt
            finding.typeRawValue = input.type.rawValue
            finding.severityRawValue = input.severity.rawValue
            finding.statusRawValue = input.status.rawValue
            finding.note = input.note.trimmingCharacters(in: .whitespacesAndNewlines)
            finding.animalIDSnapshot = linkedAnimalID
            finding.animalDisplayTagNumberSnapshot = check?.rosterTagNumberSnapshot
                ?? livePrimary?.number
            // A roster check captures the original color, including a nil
            // color for animals that were untagged when the check began.
            // Only findings without a roster check use the live animal.
            finding.animalDisplayTagColorIDSnapshot = check != nil
                ? check?.rosterTagColorIDSnapshot
                : livePrimary?.colorID
            finding.animalNameSnapshot = check?.animalNameSnapshot ?? animal?.name
            finding.pastureNameSnapshot = session.pastureNameSnapshot
            finding.animal = animal

            try findingMutationCheckpoint?(
                .findingMutationStaged(
                    operation: .update,
                    sessionID: sessionID,
                    findingID: findingID
                ),
                context
            )

            let newShouldSyncMissing =
                input.type == .missingAnimal
                && input.status != .resolved

            var affectedAnimalIDs = Set<UUID>()
            if oldShouldSyncMissing, let oldLinkedAnimalID {
                affectedAnimalIDs.insert(oldLinkedAnimalID)
            }
            if newShouldSyncMissing, let linkedAnimalID {
                affectedAnimalIDs.insert(linkedAnimalID)
            }

            for affectedAnimalID in affectedAnimalIDs {
                try Self.syncMissingStatus(
                    forAnimalID: affectedAnimalID,
                    in: session
                )
            }
        }
    }

    func updateFindingStatus(
        sessionID: UUID,
        findingID: UUID,
        status: FieldCheckFindingStatus
    ) async throws {
        try await updateFindingStatus(
            sessionID: sessionID,
            findingID: findingID,
            status: status,
            beforeSave: nil
        )
    }

    func updateFindingStatus(sessionID: UUID, findingID: UUID, status: FieldCheckFindingStatus, expected: FieldCheckFindingSnapshot) async throws {
        try await updateFindingStatus(sessionID: sessionID, findingID: findingID, status: status, expected: expected, beforeSave: nil)
    }

    func updateFindingStatus(
        sessionID: UUID,
        findingID: UUID,
        status: FieldCheckFindingStatus,
        expected: FieldCheckFindingSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        let findingMutationCheckpoint = self.findingMutationCheckpoint
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let finding = try Self.requiredFinding(
                id: findingID,
                sessionID: sessionID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            guard let session = finding.session else {
                throw CoreDataFieldCheckMappingError.missingFindingSession(findingID: (try finding.requiredID()))
            }
            try Self.ensureSessionCanUpdateFindingStatus(session)
            if let expected, try FieldCheckMapper.makeFindingSnapshot(from: finding) != expected {
                throw StaleFieldCheckFindingError()
            }

            let linkedAnimalID = finding.animalIDSnapshot
            finding.statusRawValue = status.rawValue
            try findingMutationCheckpoint?(
                .findingMutationStaged(
                    operation: .updateStatus,
                    sessionID: sessionID,
                    findingID: findingID
                ),
                context
            )
            if try Self.findingType(finding) == .missingAnimal {
                try Self.syncMissingStatus(
                    forAnimalID: linkedAnimalID,
                    in: session
                )
            }
        }
    }

    func deleteFinding(
        sessionID: UUID,
        findingID: UUID
    ) async throws {
        try await deleteFinding(
            sessionID: sessionID,
            findingID: findingID,
            beforeSave: nil
        )
    }

    func deleteFinding(sessionID: UUID, findingID: UUID, expected: FieldCheckFindingSnapshot) async throws {
        try await deleteFinding(sessionID: sessionID, findingID: findingID, expected: expected, beforeSave: nil)
    }

    func deleteFinding(
        sessionID: UUID,
        findingID: UUID,
        expected: FieldCheckFindingSnapshot? = nil,
        beforeSave: (@Sendable (NSManagedObjectContext) throws -> Void)?
    ) async throws {
        let lookup = self.lookup
        let findingMutationCheckpoint = self.findingMutationCheckpoint
        try await performWrite(beforeSave: beforeSave) { context, herd in
            let finding = try Self.requiredFinding(
                id: findingID,
                sessionID: sessionID,
                herdID: (try herd.requiredID()),
                lookup: lookup,
                in: context
            )
            guard let session = finding.session else {
                throw CoreDataFieldCheckMappingError.missingFindingSession(findingID: (try finding.requiredID()))
            }
            try Self.ensureSessionIsEditable(session)
            if let expected, try FieldCheckMapper.makeFindingSnapshot(from: finding) != expected {
                throw StaleFieldCheckFindingError()
            }

            let linkedAnimalID = finding.animalIDSnapshot
            if try Self.findingType(finding) == .missingAnimal {
                try Self.syncMissingStatus(
                    forAnimalID: linkedAnimalID,
                    in: session,
                    excludingFindingID: (try finding.requiredID())
                )
            }
            try findingMutationCheckpoint?(
                .missingSynchronizationStaged(
                    operation: .delete,
                    sessionID: sessionID,
                    findingID: findingID
                ),
                context
            )
            context.delete(finding)
        }
    }

    // MARK: - Pasture history

    func archiveSessionsForDeletedPastures(
        _ ids: [UUID],
        archivedAt: Date
    ) async throws {
        guard !ids.isEmpty else {
            return
        }
        let targetIDs = Set(ids)
        try await performWrite { context, herd in
            let sessions = try Self.fetchSessions(herd: herd, in: context)
            for session in sessions {
                guard let pastureIDSnapshot = session.pastureIDSnapshot,
                      targetIDs.contains(pastureIDSnapshot) else {
                    continue
                }
                session.pastureArchivedAt = archivedAt
            }
        }
    }

    // MARK: - Transaction boundary

    private func makeReadScope() throws -> (NSManagedObjectContext, UUID) {
        guard let herdID = selection.currentHerdID else {
            throw HerdRepositoryError.missingHerd
        }
        try contextFactory.validateSelectedHerdAccess(rootIdentity: selection.selectedRootIdentity)
        return (try contextFactory.makeReadContext(expectedHerdRoot: selection.selectedRootIdentity), herdID)
    }

    private func performWrite<Result: Sendable>(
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
        let gate = fieldCheckWriteGate
        await gate.acquire()
        await animalWriteBoundary.acquireFieldCheck()

        do {
            // Do not admit a request whose Herd changed while it was queued.
            try Task.checkCancellation()
            guard selection.currentHerdID == herdID,
                  selection.selectionRevision == selectionRevision else {
                throw CancellationError()
            }
            try pastureResidentWriteCoordinator.beginFieldCheckWrite()
        } catch {
            animalWriteBoundary.releaseFieldCheck()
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
                    animalWriteBoundary.releaseFieldCheck()
                }
            ) { context in
                guard let herd = try lookup.herd(id: herdID, in: context) else {
                    throw HerdRepositoryError.missingHerd
                }
                try Self.validateLinkedImportedFieldCheckHerdOwnership(herd: herd, in: context)
                return try operation(context, herd)
            }
            pastureResidentWriteCoordinator.endFieldCheckWrite()
            await gate.release()
            return result
        } catch {
            pastureResidentWriteCoordinator.endFieldCheckWrite()
            await gate.release()
            throw error
        }
    }
}

// An imported session can arrive through a Pasture or a child before its Herd.
// Guard selected-Herd projections and mutations instead of hiding this history.
extension CoreDataFieldCheckRepository {
    nonisolated static func validateLinkedImportedFieldCheckHerdOwnership(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        try CoreDataAnimalMutation.validateUnownedImportedPastures(herd: herd, in: context)
        try CoreDataAnimalMutation.validateUnownedImportedAnimals(herd: herd, in: context)
        let request = NSFetchRequest<CDFieldCheckSession>(
            entityName: CDFieldCheckSession.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: """
            herd == nil AND (
                pasture.herd == %@ OR
                SUBQUERY(animalChecks, $check, $check.herd == %@).@count > 0 OR
                SUBQUERY(findings, $finding, $finding.herd == %@).@count > 0
            )
            """,
            herd, herd, herd
        )
        request.fetchLimit = 1
        if let session = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDFieldCheckSession.coreDataEntityName,
                id: (try session.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }
        try validateLinkedImportedChildHerdOwnership(
            CDFieldCheckAnimalCheck.self, herd: herd, in: context
        )
        try validateLinkedImportedChildHerdOwnership(
            CDFieldCheckFinding.self, herd: herd, in: context
        )
    }

    private nonisolated static func validateLinkedImportedChildHerdOwnership<Object>(
        _ type: Object.Type,
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws where Object: NSManagedObject & CoreDataHerdOwnedManagedObject {
        // Child records may arrive with their owning session or animal before
        // the independent Herd link. They still belong to this Herd's history.
        let request = NSFetchRequest<Object>(entityName: Object.coreDataEntityName)
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: "herd == nil AND (session.herd == %@ OR animal.herd == %@)",
            herd, herd
        )
        request.fetchLimit = 1
        if let child = try context.fetch(request).first {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: Object.coreDataEntityName,
                id: (try child.requiredID()),
                expectedHerdID: (try herd.requiredID()),
                actualHerdID: nil
            )
        }
    }
}

// MARK: - Core Data helpers

private extension CoreDataFieldCheckRepository {
    nonisolated static func fetchSessions(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDFieldCheckSession] {
        let request = NSFetchRequest<CDFieldCheckSession>(
            entityName: CDFieldCheckSession.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(format: "herd == %@", herd)
        let sessions = try context.fetch(request)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            sessions,
            herdID: (try herd.requiredID())
        )
        // This is also used by herd-wide identity scans and pasture archiving.
        // Neither operation should require unrelated sessions to have dates.
        return sessions
    }

    nonisolated static func fetchFindings(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDFieldCheckFinding] {
        let request = NSFetchRequest<CDFieldCheckFinding>(
            entityName: CDFieldCheckFinding.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(format: "herd == %@", herd)
        return try context.fetch(request)
    }

    nonisolated static func fetchAnimalChecks(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDFieldCheckAnimalCheck] {
        let request = NSFetchRequest<CDFieldCheckAnimalCheck>(
            entityName: CDFieldCheckAnimalCheck.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(format: "herd == %@", herd)
        return try context.fetch(request)
    }

    nonisolated static func fetchActiveAnimals(
        pasture: CDPasture,
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws -> [CDAnimal] {
        let request = NSFetchRequest<CDAnimal>(
            entityName: CDAnimal.coreDataEntityName
        )
        try CoreDataLookup().scope(request, toHerd: herd, in: context)
        request.predicate = NSPredicate(
            format: "herd == %@ AND currentPasture == %@",
            herd,
            pasture
        )
        let candidates = try context.fetch(request)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            candidates,
            herdID: (try herd.requiredID())
        )
        return try candidates.filter { animal in
            _ = try CoreDataAnimalProjection.birthDate(animal)
            let status = try CoreDataAnimalProjection.status(animal)
            return !animal.isArchived && status == .active
        }
    }

    nonisolated static func validateFieldCheckIdentity(
        herd: CDHerd,
        in context: NSManagedObjectContext
    ) throws {
        try validateLinkedImportedFieldCheckHerdOwnership(herd: herd, in: context)
        let sessions = try fetchSessions(herd: herd, in: context)
        let checks = try fetchAnimalChecks(herd: herd, in: context)
        let findings = try fetchFindings(herd: herd, in: context)
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            sessions,
            herdID: (try herd.requiredID())
        )
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            checks,
            herdID: (try herd.requiredID())
        )
        try CoreDataAnimalMutation.validateUniqueApplicationIDs(
            findings,
            herdID: (try herd.requiredID())
        )

        // A selected session can retain an inverse child whose Herd relationship
        // was corrupted to another root, so scanning only herd-filtered children
        // would miss it. Check both directions before building Domain snapshots.
        for session in sessions {
            for check in (session.animalChecks?.allObjects as? [CDFieldCheckAnimalCheck]) ?? [] {
                try validateAnimalCheckReadRelationship(
                    check,
                    selectedHerd: herd,
                    expectedSession: session
                )
            }
            for finding in (session.findings?.allObjects as? [CDFieldCheckFinding]) ?? [] {
                try validateFindingReadRelationship(
                    finding,
                    selectedHerd: herd,
                    expectedSession: session
                )
            }
        }

        // The reverse corruption (selected-Herd child attached to a foreign
        // session) will not appear in a selected session's inverse collection.
        for check in checks {
            try validateAnimalCheckReadRelationship(
                check,
                selectedHerd: herd
            )
        }
        for finding in findings {
            try validateFindingReadRelationship(
                finding,
                selectedHerd: herd
            )
        }
    }

    nonisolated static func validateAnimalCheckReadRelationship(
        _ check: CDFieldCheckAnimalCheck,
        selectedHerd: CDHerd,
        expectedSession: CDFieldCheckSession? = nil
    ) throws {
        guard let session = check.session else {
            throw CoreDataFieldCheckMappingError.missingAnimalCheckSession(checkID: (try check.requiredID()))
        }
        _ = try FieldCheckMapper.animalID(from: check)
        try validateReadChildRelationship(
            entity: CDFieldCheckAnimalCheck.coreDataEntityName,
            id: (try check.requiredID()),
            childHerd: check.herd,
            session: session,
            selectedHerd: selectedHerd,
            expectedSession: expectedSession
        )
    }

    nonisolated static func validateFindingReadRelationship(
        _ finding: CDFieldCheckFinding,
        selectedHerd: CDHerd,
        expectedSession: CDFieldCheckSession? = nil
    ) throws {
        guard let session = finding.session else {
            throw CoreDataFieldCheckMappingError.missingFindingSession(findingID: (try finding.requiredID()))
        }
        _ = try FieldCheckMapper.recordedAt(from: finding)
        try validateReadChildRelationship(
            entity: CDFieldCheckFinding.coreDataEntityName,
            id: (try finding.requiredID()),
            childHerd: finding.herd,
            session: session,
            selectedHerd: selectedHerd,
            expectedSession: expectedSession
        )
    }

    nonisolated static func validateReadChildRelationship(
        entity: String,
        id: UUID,
        childHerd: CDHerd?,
        session: CDFieldCheckSession,
        selectedHerd: CDHerd,
        expectedSession: CDFieldCheckSession? = nil
    ) throws {
        let selectedHerdID = try selectedHerd.requiredID()
        guard childHerd?.objectID == selectedHerd.objectID else {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: entity,
                id: id,
                expectedHerdID: selectedHerdID,
                actualHerdID: childHerd?.id
            )
        }
        guard session.herd?.objectID == selectedHerd.objectID else {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDFieldCheckSession.coreDataEntityName,
                id: (try session.requiredID()),
                expectedHerdID: selectedHerdID,
                actualHerdID: session.herd?.id
            )
        }
        if let expectedSession,
           session.objectID != expectedSession.objectID {
            throw CoreDataReadModelError.invalidSessionRelationship(
                entity: entity,
                id: id,
                expectedSessionID: (try expectedSession.requiredID()),
                actualSessionID: (try session.requiredID())
            )
        }
    }

    nonisolated static func requiredAnimalCheck(
        id: UUID,
        sessionID: UUID,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDFieldCheckAnimalCheck {
        guard let check = try lookup.herdOwned(
            CDFieldCheckAnimalCheck.self,
            id: id,
            herdID: herdID,
            in: context
        ), check.session?.id == sessionID else {
            throw FieldCheckRepositoryError.animalCheckNotFound
        }
        _ = try FieldCheckMapper.animalID(from: check)
        return check
    }

    nonisolated static func requiredFinding(
        id: UUID,
        sessionID: UUID,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDFieldCheckFinding {
        guard let finding = try lookup.herdOwned(
            CDFieldCheckFinding.self,
            id: id,
            herdID: herdID,
            in: context
        ), finding.session?.id == sessionID else {
            throw FieldCheckRepositoryError.findingNotFound
        }
        _ = try FieldCheckMapper.recordedAt(from: finding)
        return finding
    }

    nonisolated static func optionalAnimal(
        id: UUID?,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDAnimal? {
        guard let id else {
            return nil
        }
        return try lookup.herdOwned(
            CDAnimal.self,
            id: id,
            herdID: herdID,
            in: context
        )
    }

    nonisolated static func sessionPasture(
        for session: CDFieldCheckSession,
        herdID: UUID,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDPasture? {
        if let pasture = session.pasture {
            return pasture
        }
        guard let pastureID = session.pastureIDSnapshot else { return nil }
        return try lookup.herdOwned(
            CDPasture.self,
            id: pastureID,
            herdID: herdID,
            in: context
        )
    }

    nonisolated static func insertAnimalCheck(
        for animal: CDAnimal,
        in session: CDFieldCheckSession,
        wasExpectedAtStart: Bool,
        countedAt: Date?,
        herd: CDHerd,
        lookup: CoreDataLookup,
        in context: NSManagedObjectContext
    ) throws -> CDFieldCheckAnimalCheck {
        let primary = try primaryTagFields(animal)
        let damPrimary = try animal.dam.map { try primaryTagFields($0) }

        let check = CDFieldCheckAnimalCheck(context: context)
        check.id = try CoreDataAnimalMutation.uniqueID(
            for: CDFieldCheckAnimalCheck.self,
            herdID: (try herd.requiredID()),
            lookup: lookup,
            in: context
        )
        check.animalIDSnapshot = (try animal.requiredID())
        check.rosterTagNumberSnapshot = primary.number
        check.rosterTagColorIDSnapshot = primary.colorID
        if animal.dam != nil {
            let damNumber = damPrimary?.number
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            check.damRosterTagNumberSnapshot = damNumber.isEmpty
                ? AnimalDisplayTagFormatter.untaggedPlaceholder
                : damPrimary?.number
            check.damRosterTagColorIDSnapshot = damPrimary?.colorID
        } else {
            check.damRosterTagNumberSnapshot = nil
            check.damRosterTagColorIDSnapshot = nil
        }
        check.animalNameSnapshot = animal.name
        check.animalSexRawValueSnapshot = try CoreDataAnimalProjection.sex(animal).rawValue
        check.animalTypeRawValueSnapshot = try CoreDataAnimalProjection.animalType(animal).rawValue
        check.wasExpectedAtStart = wasExpectedAtStart
        check.countedAt = countedAt
        check.missingConfirmedAt = nil
        check.herd = herd
        check.session = session
        check.animal = animal
        return check
    }

    nonisolated static func ensureSessionIsEditable(
        _ session: CDFieldCheckSession?
    ) throws {
        guard let session else {
            throw FieldCheckRepositoryError.sessionNotFound
        }
        _ = try FieldCheckMapper.startedAt(from: session)
        guard FieldCheckSessionLockRules.canEditSessionData(
            completedAt: session.completedAt
        ) else {
            throw FieldCheckRepositoryError.sessionCompleted
        }
    }

    nonisolated static func ensureSessionCanUpdateFindingStatus(
        _ session: CDFieldCheckSession?
    ) throws {
        guard let session else {
            throw FieldCheckRepositoryError.sessionNotFound
        }
        _ = try FieldCheckMapper.startedAt(from: session)
        guard FieldCheckSessionLockRules.canUpdateFindingStatus(
            completedAt: session.completedAt
        ) else {
            throw FieldCheckRepositoryError.sessionCompleted
        }
    }

    nonisolated static func applyFindingSideEffects(
        input: FieldCheckFindingInput,
        linkedAnimalID: UUID?,
        session: CDFieldCheckSession
    ) throws {
        guard FieldCheckFindingRules.shouldMarkAnimalMissing(for: input.type),
              input.status != .resolved,
              let linkedAnimalID,
              let check = try animalCheck(for: linkedAnimalID, in: session) else {
            return
        }

        check.missingConfirmedAt = input.recordedAt
        check.countedAt = nil
        try normalizeQuickAnimalTypeCounts(for: session)
    }

    nonisolated static func syncMissingStatus(
        forAnimalID animalID: UUID?,
        in session: CDFieldCheckSession?,
        excludingFindingID: UUID? = nil
    ) throws {
        guard let animalID,
              let session,
              let check = try animalCheck(for: animalID, in: session) else {
            return
        }

        let unresolved = try latestUnresolvedMissingFinding(
            for: animalID,
            in: session,
            excludingFindingID: excludingFindingID
        )
        check.missingConfirmedAt = unresolved?.recordedAt
        if unresolved != nil {
            check.countedAt = nil
        }
        try normalizeQuickAnimalTypeCounts(for: session)
    }

    nonisolated static func latestUnresolvedMissingFinding(
        for animalID: UUID,
        in session: CDFieldCheckSession,
        excludingFindingID: UUID?
    ) throws -> CDFieldCheckFinding? {
        let candidates = try managedFindings(session).filter { finding in
            guard (try finding.requiredID()) != excludingFindingID,
                  finding.animalIDSnapshot == animalID,
                  try findingType(finding) == .missingAnimal else {
                return false
            }
            return try findingStatus(finding) != .resolved
        }
        let dated = try candidates.map { finding in
            (finding: finding, date: try FieldCheckMapper.recordedAt(from: finding))
        }
        return dated.max { $0.date < $1.date }?.finding
    }

    nonisolated static func animalCheck(
        for animalID: UUID,
        in session: CDFieldCheckSession
    ) throws -> CDFieldCheckAnimalCheck? {
        var matchedCheck: CDFieldCheckAnimalCheck?
        for check in managedChecks(session) {
            let storedAnimalID = try FieldCheckMapper.animalID(from: check)
            if storedAnimalID == animalID && matchedCheck == nil {
                matchedCheck = check
            }
        }
        return matchedCheck
    }

    nonisolated static func currentQuickAnimalTypeCounts(
        for session: CDFieldCheckSession
    ) -> [AnimalType: Int] {
        [
            .cow: max(Int(session.quickCowCount), 0),
            .heifer: max(Int(session.quickHeiferCount), 0),
            .calf: max(Int(session.quickCalfCount), 0),
            .bull: max(Int(session.quickBullCount), 0),
            .steer: max(Int(session.quickSteerCount), 0)
        ]
    }

    nonisolated static func normalizedQuickAnimalTypeCounts(
        _ counts: [AnimalType: Int],
        for session: CDFieldCheckSession
    ) throws -> [AnimalType: Int] {
        FieldCheckQuickCountRules.normalizedCounts(
            counts,
            rosterEntries: try quickCountRosterEntries(for: session)
        )
    }

    nonisolated static func normalizeQuickAnimalTypeCounts(
        for session: CDFieldCheckSession
    ) throws {
        try applyQuickAnimalTypeCounts(
            normalizedQuickAnimalTypeCounts(
                currentQuickAnimalTypeCounts(for: session),
                for: session
            ),
            to: session
        )
    }

    nonisolated static func applyQuickAnimalTypeCounts(
        _ counts: [AnimalType: Int],
        to session: CDFieldCheckSession
    ) throws {
        session.quickCowCount = Int64(max(counts[.cow, default: 0], 0))
        session.quickHeiferCount = Int64(max(counts[.heifer, default: 0], 0))
        session.quickCalfCount = Int64(max(counts[.calf, default: 0], 0))
        session.quickBullCount = Int64(max(counts[.bull, default: 0], 0))
        session.quickSteerCount = Int64(max(counts[.steer, default: 0], 0))
    }

    nonisolated static func quickCountRosterEntries(
        for session: CDFieldCheckSession
    ) throws -> [FieldCheckQuickCountRosterEntry] {
        try managedChecks(session).map { check in
            _ = try FieldCheckMapper.animalID(from: check)
            let animalType = try FieldCheckMapper.animalType(from: check)
            return FieldCheckQuickCountRosterEntry(
                animalType: animalType,
                wasExpectedAtStart: check.wasExpectedAtStart,
                wasCounted: check.countedAt != nil,
                isMissing: check.missingConfirmedAt != nil
            )
        }
    }

    nonisolated static func findingType(
        _ finding: CDFieldCheckFinding
    ) throws -> FieldCheckFindingType {
        guard let result = finding.typeRawValue.flatMap(FieldCheckFindingType.init(rawValue:)) else {
            throw CoreDataFieldCheckMappingError.invalidFindingType(
                findingID: (try finding.requiredID()),
                value: finding.typeRawValue
            )
        }
        return result
    }

    nonisolated static func findingStatus(
        _ finding: CDFieldCheckFinding
    ) throws -> FieldCheckFindingStatus {
        guard let result = finding.statusRawValue.flatMap(FieldCheckFindingStatus.init(rawValue:)) else {
            throw CoreDataFieldCheckMappingError.invalidFindingStatus(
                findingID: (try finding.requiredID()),
                value: finding.statusRawValue
            )
        }
        return result
    }

    nonisolated static func primaryTagFields(
        _ animal: CDAnimal
    ) throws -> AnimalPrimaryTagFields {
        try CoreDataAnimalProjection.primaryTagFields(
            CoreDataAnimalProjection.managedTags(animal)
        )
    }

    nonisolated static func sortedRoster(_ animals: [CDAnimal]) throws -> [CDAnimal] {
        let keyed = try animals.map { animal in
            (animal: animal, primary: try primaryTagFields(animal).number
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try keyed.sorted { left, right in
            let lhs = left.primary.isEmpty ? left.animal.name : left.primary
            let rhs = right.primary.isEmpty ? right.animal.name : right.primary
            let comparison = lhs.localizedStandardCompare(rhs)
            if comparison != .orderedSame {
                return comparison == .orderedAscending
            }
            return (try left.animal.requiredID()).uuidString < (try right.animal.requiredID()).uuidString
        }.map(\.animal)
    }

    nonisolated static func managedChecks(
        _ session: CDFieldCheckSession
    ) -> [CDFieldCheckAnimalCheck] {
        (session.animalChecks?.allObjects as? [CDFieldCheckAnimalCheck]) ?? []
    }

    nonisolated static func managedFindings(
        _ session: CDFieldCheckSession
    ) -> [CDFieldCheckFinding] {
        (session.findings?.allObjects as? [CDFieldCheckFinding]) ?? []
    }
}
