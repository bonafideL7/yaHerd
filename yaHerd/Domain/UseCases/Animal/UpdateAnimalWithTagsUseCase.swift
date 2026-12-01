import Foundation

@MainActor
struct UpdateAnimalWithTagsUseCase {
    let repository: any AnimalDetailRepository

    @discardableResult
    func execute(
        animalID: UUID,
        input: AnimalInput,
        desiredTags: [AnimalTagSnapshot],
        defaultTagColorID: UUID?,
        expected: AnimalDetailSnapshot
    ) throws -> AnimalDetailSnapshot {
        let tags = desiredTags.map { tag in
            AnimalTagTransactionState(
                id: tag.id,
                number: tag.normalizedNumber,
                colorID: tag.normalizedNumber.isEmpty ? tag.colorID : (tag.colorID ?? defaultTagColorID),
                isPrimary: tag.isPrimary,
                isActive: tag.isActive
            )
        }
        return try repository.updateWithTags(id: animalID, input: input, tags: tags, expected: expected)
    }
}
