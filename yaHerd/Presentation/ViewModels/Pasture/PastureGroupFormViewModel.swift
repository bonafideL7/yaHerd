import Foundation
import Observation

@MainActor
@Observable
final class PastureGroupFormViewModel {
    var name = ""
    var grazeDays = 7
    var restDays = 21
    var errorMessage: String?

    var canSave: Bool {
        PastureGroupInputValidator.canAttemptSave(
            name: name,
            grazeDays: grazeDays,
            restDays: restDays
        )
    }

    func populate(from detail: PastureGroupDetailSnapshot) {
        name = detail.name
        grazeDays = detail.grazeDays
        restDays = detail.restDays
        errorMessage = nil
    }

    func create(
        using repository: any PastureGroupCreating,
        expectedHerdID: UUID,
        expectedSelectionRevision: UInt64,
        selection: AppCurrentHerdSelection
    ) throws {
        try validateSelection(
            expectedHerdID: expectedHerdID,
            expectedSelectionRevision: expectedSelectionRevision,
            selection: selection
        )
        _ = try repository.createGroup(input: PastureGroupInput(name: name, grazeDays: grazeDays, restDays: restDays))
    }

    func update(
        id: UUID,
        expected: PastureGroupInput? = nil,
        using repository: any PastureGroupUpdating,
        expectedHerdID: UUID,
        expectedSelectionRevision: UInt64,
        selection: AppCurrentHerdSelection
    ) throws {
        try validateSelection(
            expectedHerdID: expectedHerdID,
            expectedSelectionRevision: expectedSelectionRevision,
            selection: selection
        )
        let input = PastureGroupInput(name: name, grazeDays: grazeDays, restDays: restDays)
        if let expected {
            _ = try repository.updateGroup(id: id, input: input, expected: expected)
        } else {
            _ = try repository.updateGroup(id: id, input: input)
        }
    }

    private func validateSelection(
        expectedHerdID: UUID,
        expectedSelectionRevision: UInt64,
        selection: AppCurrentHerdSelection
    ) throws {
        guard selection.currentHerdID == expectedHerdID,
              selection.selectionRevision == expectedSelectionRevision else {
            throw CancellationError()
        }
    }
}
