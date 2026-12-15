import Foundation

@MainActor
struct PastureInputValidator {
    static func validate(input: PastureInput) throws -> PastureInput {
        let normalized = input.normalized

        guard Self.hasRequiredName(normalized.name) else {
            throw PastureValidationError.emptyName
        }

        if let acreage = normalized.acreage, (!acreage.isFinite || acreage <= 0) {
            throw PastureValidationError.invalidAcreage
        }

        if let usableAcreage = normalized.usableAcreage, (!usableAcreage.isFinite || usableAcreage <= 0) {
            throw PastureValidationError.invalidUsableAcreage
        }

        if let targetAcresPerHead = normalized.targetAcresPerHead, (!targetAcresPerHead.isFinite || targetAcresPerHead <= 0) {
            throw PastureValidationError.invalidTargetAcresPerHead
        }

        if let acreage = normalized.acreage,
           let usableAcreage = normalized.usableAcreage,
           usableAcreage > acreage {
            throw PastureValidationError.usableAcreageExceedsAcreage
        }

        return normalized
    }

    static func hasRequiredName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
