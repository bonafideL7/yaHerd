//
//  MutationCoordinatingRepositories.swift
//  yaHerd
//

import Foundation

@MainActor
struct LocalDataWritePolicy {
    enum WriteError: LocalizedError {
        case readOnlyRecovery

        var errorDescription: String? {
            "Changes are disabled while yaHerd is running in recovery mode."
        }
    }

    let dataAccessMode: AppDataAccessMode

    var canWrite: Bool {
        dataAccessMode.allowsDataMutations
    }

    func validateCanWrite() throws {
        guard canWrite else {
            throw WriteError.readOnlyRecovery
        }
    }
}

@MainActor
struct MutationPublishingAnimalRepository: AnimalRepository {
    let base: any AnimalRepository
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func fetchAnimals() throws -> [AnimalSummary] { try base.fetchAnimals() }
    func fetchAnimalDetail(id: UUID) throws -> AnimalDetailSnapshot? {
        try base.fetchAnimalDetail(id: id)
    }
    func fetchTimeline(id: UUID) throws -> [AnimalTimelineEvent] { try base.fetchTimeline(id: id) }
    func fetchStatusReferenceOptions() throws -> [AnimalStatusReferenceOption] {
        try base.fetchStatusReferenceOptions()
    }
    func fetchParentOptions(excluding excludedAnimalID: UUID?) throws -> [AnimalParentOption] {
        try base.fetchParentOptions(excluding: excludedAnimalID)
    }
    func fetchOffspringDraftSeed(forDamID damID: UUID) throws -> OffspringDraftSeed? {
        try base.fetchOffspringDraftSeed(forDamID: damID)
    }

    func create(input: AnimalInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.create(input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func update(id: UUID, input: AnimalInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.update(id: id, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func updateWithTags(id: UUID, input: AnimalInput, tags: [AnimalTagTransactionState], expected: AnimalDetailSnapshot) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.updateWithTags(id: id, input: input, tags: tags, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func resolvePrimaryTagConflict(expected: AnimalDetailSnapshot, primaryTagID: UUID?) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.resolvePrimaryTagConflict(expected: expected, primaryTagID: primaryTagID)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func deleteReviewedAnimal(_ expected: AnimalDetailSnapshot) throws {
        try writePolicy.validateCanWrite()
        try base.deleteReviewedAnimal(expected)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
    }

    func delete(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.delete(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
    }

    func archive(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.archive(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
    }

    func restore(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.restore(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
    }

    func move(ids: [UUID], toPastureID: UUID?) throws {
        try writePolicy.validateCanWrite()
        try base.move(ids: ids, toPastureID: toPastureID)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
    }

    func addTag(animalID: UUID, input: AnimalTagInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.addTag(animalID: animalID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func updateTag(animalID: UUID, tagID: UUID, input: AnimalTagInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.updateTag(animalID: animalID, tagID: tagID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func promoteTag(animalID: UUID, tagID: UUID) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.promoteTag(animalID: animalID, tagID: tagID)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func retireTag(animalID: UUID, tagID: UUID) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.retireTag(animalID: animalID, tagID: tagID)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func addHealthRecord(animalID: UUID, input: HealthRecordInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.addHealthRecord(animalID: animalID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }

    func addPregnancyCheck(animalID: UUID, input: PregnancyCheckInput) throws -> AnimalDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.addPregnancyCheck(animalID: animalID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .animal)
        return result
    }
}

@MainActor
struct MutationPublishingPastureRepository: PastureRepository {
    let base: any PastureRepository
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func fetchPastures() throws -> [PastureSummary] { try base.fetchPastures() }
    func fetchPastureDetail(id: UUID) throws -> PastureDetailSnapshot? {
        try base.fetchPastureDetail(id: id)
    }
    func fetchResidentAnimals(pastureID: UUID) throws -> [AnimalSummary] {
        try base.fetchResidentAnimals(pastureID: pastureID)
    }
    func fetchPastureOptions() throws -> [PastureOption] { try base.fetchPastureOptions() }
    func validatePastureIDsExist(_ ids: [UUID]) throws { try base.validatePastureIDsExist(ids) }
    func nameExists(_ name: String, excluding id: UUID?) throws -> Bool {
        try base.nameExists(name, excluding: id)
    }
    func fetchPastureGroups() throws -> [PastureGroupSummary] { try base.fetchPastureGroups() }
    func fetchPastureGroupDetail(id: UUID) throws -> PastureGroupDetailSnapshot? {
        try base.fetchPastureGroupDetail(id: id)
    }
    func validatePastureGroupIDsExist(_ ids: [UUID]) throws {
        try base.validatePastureGroupIDsExist(ids)
    }
    func groupNameExists(_ name: String, excluding id: UUID?) throws -> Bool {
        try base.groupNameExists(name, excluding: id)
    }

    func create(input: PastureInput) throws -> PastureDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.create(input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func update(id: UUID, input: PastureInput, expected: PastureInput) throws -> PastureDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.update(id: id, input: input, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func update(id: UUID, input: PastureInput) throws -> PastureDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.update(id: id, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func reorder(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.reorder(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
    }

    func delete(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.delete(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
    }

    func createGroup(input: PastureGroupInput) throws -> PastureGroupDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.createGroup(input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func updateGroup(id: UUID, input: PastureGroupInput, expected: PastureGroupInput) throws -> PastureGroupDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.updateGroup(id: id, input: input, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func updateGroup(id: UUID, input: PastureGroupInput) throws -> PastureGroupDetailSnapshot {
        try writePolicy.validateCanWrite()
        let result = try base.updateGroup(id: id, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
        return result
    }

    func deleteGroups(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.deleteGroups(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
    }

    func assignPasture(id pastureID: UUID, toGroupID groupID: UUID?) throws {
        try writePolicy.validateCanWrite()
        try base.assignPasture(id: pastureID, toGroupID: groupID)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
    }
}

@MainActor
struct MutationPublishingPastureDeletionCommand: PastureDeletionPerforming {
    let base: any PastureDeletionPerforming
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func deletePastures(ids: [UUID], archivedAt: Date) async throws {
        guard !ids.isEmpty else { return }
        try writePolicy.validateCanWrite()
        try await base.deletePastures(ids: ids, archivedAt: archivedAt)
        mutationRecorder.recordSuccessfulMutation(reason: .pasture)
    }
}

@MainActor
struct MutationPublishingDashboardRepository: DashboardRepository {
    let base: any DashboardRepository
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func fetchDashboardRecords() throws -> DashboardRecords { try base.fetchDashboardRecords() }
    func fetchDashboardAnimalRecords(kind: DashboardAnimalListKind) throws -> [DashboardAnimalRecord] {
        try base.fetchDashboardAnimalRecords(kind: kind)
    }
    func fetchDashboardPastureRecords() throws -> [DashboardPastureRecord] {
        try base.fetchDashboardPastureRecords()
    }

    func markPastureGrazedToday(id: UUID, on date: Date) throws {
        try writePolicy.validateCanWrite()
        try base.markPastureGrazedToday(id: id, on: date)
        mutationRecorder.recordSuccessfulMutation(reason: .dashboard)
    }
}

@MainActor
struct MutationPublishingPastureGrazingMarker: PastureGrazingMarking {
    let base: any PastureGrazingMarking
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func markPastureGrazedToday(id: UUID, on date: Date) throws {
        try writePolicy.validateCanWrite()
        try base.markPastureGrazedToday(id: id, on: date)
        mutationRecorder.recordSuccessfulMutation(reason: .dashboard)
    }
}

@MainActor
struct MutationPublishingFieldCheckRepository: FieldCheckRepository {
    let base: any FieldCheckRepository
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func archiveSessionsForDeletedPastures(_ ids: [UUID], archivedAt: Date) async throws {
        try writePolicy.validateCanWrite()
        try await base.archiveSessionsForDeletedPastures(ids, archivedAt: archivedAt)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func fetchSessions() throws -> [FieldCheckSessionSummary] { try base.fetchSessions() }
    func fetchOpenFindings(limit: Int) throws -> [FieldCheckFindingSnapshot] {
        try base.fetchOpenFindings(limit: limit)
    }
    func fetchSessionDetail(id: UUID) throws -> FieldCheckSessionDetailSnapshot? {
        try base.fetchSessionDetail(id: id)
    }

    func createSession(input: FieldCheckSessionStartInput) async throws -> UUID {
        try writePolicy.validateCanWrite()
        let result = try await base.createSession(input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
        return result
    }

    func updateQuickAnimalTypeCounts(sessionID: UUID, counts: [AnimalType: Int]) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateQuickAnimalTypeCounts(sessionID: sessionID, counts: counts)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateQuickAnimalTypeCounts(sessionID: UUID, counts: [AnimalType: Int], expectedCounts: [AnimalType: Int]) async throws -> [AnimalType: Int] {
        try writePolicy.validateCanWrite()
        let saved = try await base.updateQuickAnimalTypeCounts(sessionID: sessionID, counts: counts, expectedCounts: expectedCounts)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
        return saved
    }

    func updateNotes(sessionID: UUID, notes: String) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateNotes(sessionID: sessionID, notes: notes)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateNotes(sessionID: UUID, notes: String, expectedNotes: String) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateNotes(sessionID: sessionID, notes: notes, expectedNotes: expectedNotes)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func setAnimalCheckCounted(sessionID: UUID, animalCheckID: UUID, isCounted: Bool) async throws {
        try writePolicy.validateCanWrite()
        try await base.setAnimalCheckCounted(
            sessionID: sessionID,
            animalCheckID: animalCheckID,
            isCounted: isCounted
        )
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func setAnimalCheckMissing(sessionID: UUID, animalCheckID: UUID, isMissing: Bool) async throws {
        try writePolicy.validateCanWrite()
        try await base.setAnimalCheckMissing(
            sessionID: sessionID,
            animalCheckID: animalCheckID,
            isMissing: isMissing
        )
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func addTrackedAnimalToSession(sessionID: UUID, animalID: UUID, checkedAt: Date) async throws {
        try writePolicy.validateCanWrite()
        try await base.addTrackedAnimalToSession(
            sessionID: sessionID,
            animalID: animalID,
            checkedAt: checkedAt
        )
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func addFinding(sessionID: UUID, input: FieldCheckFindingInput) async throws {
        try writePolicy.validateCanWrite()
        try await base.addFinding(sessionID: sessionID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateFinding(sessionID: UUID, findingID: UUID, input: FieldCheckFindingInput) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateFinding(sessionID: sessionID, findingID: findingID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateFindingStatus(
        sessionID: UUID,
        findingID: UUID,
        status: FieldCheckFindingStatus
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateFindingStatus(sessionID: sessionID, findingID: findingID, status: status)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateFinding(sessionID: UUID, findingID: UUID, input: FieldCheckFindingInput, expected: FieldCheckFindingSnapshot) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateFinding(sessionID: sessionID, findingID: findingID, input: input, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func updateFindingStatus(sessionID: UUID, findingID: UUID, status: FieldCheckFindingStatus, expected: FieldCheckFindingSnapshot) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateFindingStatus(sessionID: sessionID, findingID: findingID, status: status, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func deleteFinding(sessionID: UUID, findingID: UUID, expected: FieldCheckFindingSnapshot) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteFinding(sessionID: sessionID, findingID: findingID, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func deleteFinding(sessionID: UUID, findingID: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteFinding(sessionID: sessionID, findingID: findingID)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func completeSession(id: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.completeSession(id: id)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func completeSession(id: UUID, review: FieldCheckCompletionReview) async throws {
        try writePolicy.validateCanWrite()
        try await base.completeSession(id: id, review: review)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func reopenSession(id: UUID, expectedCompletedAt: Date) async throws {
        try writePolicy.validateCanWrite()
        try await base.reopenSession(id: id, expectedCompletedAt: expectedCompletedAt)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }

    func reopenSession(id: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.reopenSession(id: id)
        mutationRecorder.recordSuccessfulMutation(reason: .fieldCheck)
    }
}

@MainActor
final class MutationPublishingHerdRepository: HerdRepository {
    private let base: any HerdRepository
    private let mutationRecorder: any SuccessfulMutationRecording
    private let writePolicy: LocalDataWritePolicy

    init(
        base: any HerdRepository,
        mutationRecorder: any SuccessfulMutationRecording,
        writePolicy: LocalDataWritePolicy
    ) {
        self.base = base
        self.mutationRecorder = mutationRecorder
        self.writePolicy = writePolicy
    }

    func fetchCurrentHerd() throws -> HerdSummary { try base.fetchCurrentHerd() }

    func fetchAccessibleHerds() throws -> [AccessibleHerd] {
        try base.fetchAccessibleHerds()
    }

    func fetchHerdInventory() throws -> HerdInventory {
        try base.fetchHerdInventory()
    }

    func createOwnedHerd(named name: String) async throws -> HerdSummary {
        try writePolicy.validateCanWrite()
        let created = try await base.createOwnedHerd(named: name)
        mutationRecorder.recordSuccessfulMutation(reason: .herd)
        return created
    }

    func renameCurrentHerd(to name: String) async throws -> HerdSummary {
        try writePolicy.validateCanWrite()
        let result = try await base.renameCurrentHerd(to: name)
        mutationRecorder.recordSuccessfulMutation(reason: .herd)
        return result
    }
}

@MainActor
final class MutationPublishingTagColorRepository: TagColorRepository {
    private let base: any TagColorRepository
    private let mutationRecorder: any SuccessfulMutationRecording
    private let writePolicy: LocalDataWritePolicy

    init(
        base: any TagColorRepository,
        mutationRecorder: any SuccessfulMutationRecording,
        writePolicy: LocalDataWritePolicy
    ) {
        self.base = base
        self.mutationRecorder = mutationRecorder
        self.writePolicy = writePolicy
    }

    func fetchColors() throws -> [TagColorSnapshot] { try base.fetchColors() }
    func fetchColor(id: UUID) throws -> TagColorSnapshot? { try base.fetchColor(id: id) }

    func upsert(_ color: TagColorSnapshot) throws {
        try writePolicy.validateCanWrite()
        try base.upsert(color)
        mutationRecorder.recordSuccessfulMutation(reason: .tagColor)
    }

    func setDefaultColor(id: UUID) throws {
        try writePolicy.validateCanWrite()
        try base.setDefaultColor(id: id)
        mutationRecorder.recordSuccessfulMutation(reason: .tagColor)
    }

    func deleteColors(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.deleteColors(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .tagColor)
    }

    func reorder(colorIDs: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.reorder(colorIDs: colorIDs)
        mutationRecorder.recordSuccessfulMutation(reason: .tagColor)
    }

    func restoreDefaultColors() throws {
        try writePolicy.validateCanWrite()
        try base.restoreDefaultColors()
        mutationRecorder.recordSuccessfulMutation(reason: .tagColor)
    }
}

@MainActor
struct MutationPublishingWorkingRepository: WorkingRepository {
    let base: any WorkingRepository
    let mutationRecorder: any SuccessfulMutationRecording
    let writePolicy: LocalDataWritePolicy

    func fetchSessions() throws -> [WorkingSessionSummary] { try base.fetchSessions() }
    func fetchSessionDetail(id: UUID) throws -> WorkingSessionDetailSnapshot? {
        try base.fetchSessionDetail(id: id)
    }
    func fetchTemplates() throws -> [WorkingTreatmentTemplateSummary] { try base.fetchTemplates() }
    func fetchTemplateDetail(id: UUID) throws -> WorkingTreatmentTemplateDetailSnapshot? {
        try base.fetchTemplateDetail(id: id)
    }
    func fetchQueueItemEditor(sessionID: UUID, queueItemID: UUID) throws -> WorkingQueueItemEditorSnapshot? {
        try base.fetchQueueItemEditor(sessionID: sessionID, queueItemID: queueItemID)
    }

    func startSession(input: WorkingSessionStartInput) async throws -> UUID {
        try writePolicy.validateCanWrite()
        let sessionID = try await base.startSession(input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
        return sessionID
    }

    func reopenSession(id: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.reopenSession(id: id)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func updateSessionTreatments(id: UUID, plannedTreatments: [WorkingTreatmentPlanItem], expectedTreatments: [WorkingTreatmentPlanItem]) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateSessionTreatments(id: id, plannedTreatments: plannedTreatments, expectedTreatments: expectedTreatments)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func updateSessionTreatments(
        id: UUID,
        plannedTreatments: [WorkingTreatmentPlanItem]
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.updateSessionTreatments(id: id, plannedTreatments: plannedTreatments)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func replacePrimaryTag(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        input: WorkingTagReplacementInput
    ) async throws -> WorkingQueueItemEditorSnapshot {
        try writePolicy.validateCanWrite()
        let snapshot = try await base.replacePrimaryTag(
            forQueueItemID: queueItemID,
            inSessionID: sessionID,
            input: input
        )
        mutationRecorder.recordSuccessfulMutation(reason: .working)
        return snapshot
    }

    func collectAnimals(sessionID: UUID, animalIDs: [UUID]) async throws {
        try writePolicy.validateCanWrite()
        try await base.collectAnimals(sessionID: sessionID, animalIDs: animalIDs)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func complete(
        queueItemID: UUID,
        inSessionID sessionID: UUID,
        treatmentEntries: [WorkingTreatmentEntryInput],
        pregnancyCheck: WorkingPregnancyCheckInput?,
        markCastrated: Bool,
        observationNotes: String
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.complete(
            queueItemID: queueItemID,
            inSessionID: sessionID,
            treatmentEntries: treatmentEntries,
            pregnancyCheck: pregnancyCheck,
            markCastrated: markCastrated,
            observationNotes: observationNotes
        )
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func saveEdits(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        input: WorkingSessionAnimalEditInput
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.saveEdits(forQueueItemID: queueItemID, inSessionID: sessionID, input: input)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func saveEdits(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        input: WorkingSessionAnimalEditInput,
        expected: WorkingQueueItemEditorSnapshot
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.saveEdits(forQueueItemID: queueItemID, inSessionID: sessionID, input: input, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func deleteWorkData(
        forQueueItemID queueItemID: UUID,
        inSessionID sessionID: UUID,
        expected: WorkingQueueItemEditorSnapshot
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteWorkData(forQueueItemID: queueItemID, inSessionID: sessionID, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func deleteWorkData(forQueueItemID queueItemID: UUID, inSessionID sessionID: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteWorkData(forQueueItemID: queueItemID, inSessionID: sessionID)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func fetchSessionLifecycleReview(id: UUID) throws -> WorkingSessionLifecycleReview? {
        try base.fetchSessionLifecycleReview(id: id)
    }

    func deleteSession(id: UUID, expected: WorkingSessionLifecycleReview) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteSession(id: id, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func reopenSession(id: UUID, expected: WorkingSessionLifecycleReview) async throws {
        try writePolicy.validateCanWrite()
        try await base.reopenSession(id: id, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func deleteSession(id: UUID) async throws {
        try writePolicy.validateCanWrite()
        try await base.deleteSession(id: id)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func completeSession(id: UUID, assignments: [WorkingQueueDestinationAssignment], expected: WorkingSessionDetailSnapshot) async throws {
        try writePolicy.validateCanWrite()
        try await base.completeSession(id: id, assignments: assignments, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func completeSession(
        id: UUID,
        assignments: [WorkingQueueDestinationAssignment]
    ) async throws {
        try writePolicy.validateCanWrite()
        try await base.completeSession(id: id, assignments: assignments)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func createTemplate(name: String, items: [WorkingTreatmentPlanItem]) throws -> UUID {
        try writePolicy.validateCanWrite()
        let result = try base.createTemplate(name: name, items: items)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
        return result
    }

    func updateTemplate(id: UUID, name: String, items: [WorkingTreatmentPlanItem]) throws {
        try writePolicy.validateCanWrite()
        try base.updateTemplate(id: id, name: name, items: items)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func updateTemplate(id: UUID, name: String, items: [WorkingTreatmentPlanItem], expected: WorkingTreatmentTemplateDetailSnapshot) throws {
        try writePolicy.validateCanWrite()
        try base.updateTemplate(id: id, name: name, items: items, expected: expected)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }

    func deleteTemplates(ids: [UUID]) throws {
        try writePolicy.validateCanWrite()
        try base.deleteTemplates(ids: ids)
        mutationRecorder.recordSuccessfulMutation(reason: .working)
    }
}
