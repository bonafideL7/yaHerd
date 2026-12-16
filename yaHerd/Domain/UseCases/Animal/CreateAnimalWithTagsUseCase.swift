import Foundation

@MainActor
struct CreateAnimalWithTagsUseCase {
    let repository: any AnimalEditorRepository

    @discardableResult
    func execute(
        input: AnimalInput,
        tags desiredTags: [AnimalTagSnapshot],
        defaultTagColorID: UUID?
    ) throws -> AnimalDetailSnapshot {
        let activeTags = desiredTags.filter { $0.isActive && !$0.normalizedNumber.isEmpty }
        guard !activeTags.isEmpty else {
            return try repository.create(input: input)
        }

        // A new draft may have no primary after an explicit demotion.
        // Preserve the existing first-active-tag fallback without saving in stages.
        let fallbackPrimaryID = activeTags.contains(where: \.isPrimary) ? nil : activeTags.first?.id
        let tags = activeTags.map { tag in
            AnimalTagTransactionState(
                id: tag.id,
                number: tag.normalizedNumber,
                colorID: tag.colorID ?? defaultTagColorID,
                isPrimary: tag.isPrimary || tag.id == fallbackPrimaryID,
                isActive: true
            )
        }
        return try repository.createWithTags(input: input, tags: tags)
    }
}
