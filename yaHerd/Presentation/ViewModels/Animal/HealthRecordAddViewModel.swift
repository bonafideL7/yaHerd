import Foundation
import Observation

@MainActor
@Observable
final class HealthRecordAddViewModel {
    var date = Date()
    var treatment = ""
    var notes = ""
    var errorMessage: String?

    var isSaveDisabled: Bool {
        !ValidationService.hasRequiredTreatment(treatment)
    }

    func save(animalID: UUID, using repository: any AnimalHealthRecordAdding) -> Bool {
        do {
            _ = try repository.addHealthRecord(
                animalID: animalID,
                input: HealthRecordInput(
                    date: date,
                    treatment: treatment,
                    notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : notes
                )
            )
            return true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            return false
        }
    }
}
