import Foundation

enum PastureRepositoryError: LocalizedError, Equatable {
    case duplicatePastureIDs
    case duplicatePastureGroupIDs
    case pastureIDsNotFound([UUID])
    case pastureGroupIDsNotFound([UUID])

    var errorDescription: String? {
        switch self {
        case .duplicatePastureIDs:
            return "Pasture IDs must be unique."
        case .duplicatePastureGroupIDs:
            return "Pasture group IDs must be unique."
        case .pastureIDsNotFound(let ids):
            let identifierList = ids.map(\.uuidString).joined(separator: ", ")
            return "One or more pastures could not be found: \(identifierList)."
        case .pastureGroupIDsNotFound(let ids):
            let identifierList = ids.map(\.uuidString).joined(separator: ", ")
            return "One or more pasture groups could not be found: \(identifierList)."
        }
    }
}

@MainActor
protocol PastureListReader {
    func fetchPastures() throws -> [PastureSummary]
}

@MainActor
protocol PastureDetailReader {
    func fetchPastureDetail(id: UUID) throws -> PastureDetailSnapshot?
}

@MainActor
protocol PastureResidentAnimalReader {
    func fetchResidentAnimals(pastureID: UUID) throws -> [AnimalSummary]
}

@MainActor
protocol PastureExistenceChecking {
    func validatePastureIDsExist(_ ids: [UUID]) throws
}

@MainActor
protocol PastureReferenceDataReader {
    func fetchPastureOptions() throws -> [PastureOption]
}

@MainActor
protocol PastureCreating {
    @discardableResult
    func create(input: PastureInput) throws -> PastureDetailSnapshot
}

@MainActor
protocol PastureUpdating {
    @discardableResult
    func update(id: UUID, input: PastureInput) throws -> PastureDetailSnapshot
    func update(id: UUID, input: PastureInput, expected: PastureInput) throws -> PastureDetailSnapshot
}

@MainActor
protocol PastureOrdering {
    /// Reject duplicate or missing IDs before changing the persisted order.
    func reorder(ids: [UUID]) throws
}

@MainActor
protocol PastureGroupListReader {
    func fetchPastureGroups() throws -> [PastureGroupSummary]
}

@MainActor
protocol PastureGroupDetailReader {
    func fetchPastureGroupDetail(id: UUID) throws -> PastureGroupDetailSnapshot?
}

@MainActor
protocol PastureGroupCreating {
    @discardableResult
    func createGroup(input: PastureGroupInput) throws -> PastureGroupDetailSnapshot
}

@MainActor
protocol PastureGroupUpdating {
    @discardableResult
    func updateGroup(id: UUID, input: PastureGroupInput) throws -> PastureGroupDetailSnapshot
    func updateGroup(id: UUID, input: PastureGroupInput, expected: PastureGroupInput) throws -> PastureGroupDetailSnapshot
}

@MainActor
protocol PastureGroupDeleting {
    /// Reject duplicate or missing IDs before deleting any group.
    func deleteGroups(ids: [UUID]) throws
}

@MainActor
protocol PastureGroupAssignmentWriting {
    /// Resolve the pasture and destination group within the same selected-Herd write.
    func assignPasture(id pastureID: UUID, toGroupID groupID: UUID?) throws
}

@MainActor
protocol PastureDetailRepository: PastureDetailReader, PastureResidentAnimalReader {}

@MainActor
protocol PastureListManagingRepository: PastureListReader, PastureOrdering {}

@MainActor
protocol PastureDetailEditingRepository: PastureDetailRepository, PastureUpdating {}
@MainActor
protocol PastureGroupListRepository: PastureGroupListReader, PastureGroupDeleting {}
@MainActor
protocol PastureGroupDetailRepository: PastureGroupDetailReader, PastureListReader, PastureGroupAssignmentWriting {}
@MainActor
protocol PastureGroupEditorRepository: PastureGroupCreating, PastureGroupUpdating {}

@MainActor
protocol PastureRepository: PastureListManagingRepository,
                            PastureDetailEditingRepository,
                            PastureReferenceDataReader,
                            PastureExistenceChecking,
                            PastureCreating,
                            PastureGroupListRepository,
                            PastureGroupDetailRepository,
                            PastureGroupEditorRepository {}

struct StalePastureEditError: LocalizedError {
    var errorDescription: String? {
        "This record changed or was removed. Your draft is retained; reopen the editor before saving."
    }
}

extension PastureUpdating {
    func update(id: UUID, input: PastureInput, expected: PastureInput) throws -> PastureDetailSnapshot {
        throw StalePastureEditError()
    }
}

extension PastureGroupUpdating {
    func updateGroup(id: UUID, input: PastureGroupInput, expected: PastureGroupInput) throws -> PastureGroupDetailSnapshot {
        throw StalePastureEditError()
    }
}
