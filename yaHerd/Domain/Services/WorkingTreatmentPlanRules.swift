import Foundation

enum WorkingTreatmentPlanRules {
    static func validate(_ items: [WorkingTreatmentPlanItem]) throws {
        try validate(
            ids: items.map(\.id),
            amounts: items.map(\.suggestedDose.amount)
        )
    }

    static func validate(_ entries: [WorkingTreatmentEntryInput]) throws {
        try validate(
            ids: entries.map(\.treatmentItemID),
            amounts: entries.map(\.dose.amount)
        )
    }

    private static func validate(ids: [UUID], amounts: [Double?]) throws {
        guard Set(ids).count == ids.count else {
            throw WorkingRepositoryError.duplicateTreatmentItemIdentifiers
        }

        guard amounts.allSatisfy({ amount in
            guard let amount else { return true }
            return amount >= 0
        }) else {
            throw WorkingRepositoryError.invalidTreatmentDose
        }
    }

    /// Session plans are defaults, not a closed list. An animal may receive a
    /// one-off vaccination or treatment that was not known when the session began.
    static func validate(
        _ entries: [WorkingTreatmentEntryInput],
        against plannedTreatments: [WorkingTreatmentPlanItem]
    ) throws {
        _ = plannedTreatments
        try validate(entries)
    }
}
