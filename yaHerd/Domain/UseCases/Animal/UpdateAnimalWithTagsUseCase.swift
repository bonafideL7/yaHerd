import Foundation

@MainActor
struct UpdateAnimalWithTagsUseCase {
    let repository: any AnimalDetailRepository

    @discardableResult
    func execute(
        animalID: UUID,
        input: AnimalInput,
        desiredTags: [AnimalTagSnapshot],
        defaultTagColorID: UUID?
    ) throws -> AnimalDetailSnapshot {
        guard let current = try repository.fetchAnimalDetail(id: animalID) else {
            throw AnimalAggregateTransactionError.aggregateNotFound(animalID: animalID)
        }
        let tags = desiredTags.map { tag in
            AnimalTagTransactionState(
                id: tag.id,
                number: tag.normalizedNumber,
                colorID: tag.normalizedNumber.isEmpty ? tag.colorID : (tag.colorID ?? defaultTagColorID),
                isPrimary: tag.isPrimary,
                isActive: tag.isActive
            )
        }
        return try repository.updateWithTags(id: animalID, input: input, tags: tags, expected: current)
    }
}
