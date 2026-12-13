import Foundation

@MainActor
struct UpdatePastureUseCase {
    let repository: any PastureUpdateRepository

    func execute(id: UUID, input: PastureInput, expected: PastureInput? = nil) throws -> PastureDetailSnapshot {
        let normalized = try PastureInputValidator(repository: repository).validate(
            input: input,
            excluding: id
        )
        if let expected { return try repository.update(id: id, input: normalized, expected: expected) }
        return try repository.update(id: id, input: normalized)
    }
}
