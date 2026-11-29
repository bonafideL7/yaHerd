import Foundation

struct AnimalDetailSnapshot: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let displayTagNumber: String
    let displayTagColorID: UUID?
    let sex: Sex
    let animalType: AnimalType
    let birthDate: Date
    let status: AnimalStatus
    let pastureID: UUID?
    let pastureName: String?
    let sireID: UUID?
    let sire: String?
    let damID: UUID?
    let dam: String?
    let distinguishingFeatures: [DistinguishingFeature]
    let saleDate: Date?
    let salePrice: Double?
    let reasonSold: String?
    let deathDate: Date?
    let causeOfDeath: String?
    let statusReferenceID: UUID?
    let statusReferenceName: String?
    let isArchived: Bool
    let archivedAt: Date?
    let archiveReason: String?
    let activeTags: [AnimalTagSnapshot]
    let inactiveTags: [AnimalTagSnapshot]
    let location: AnimalLocation
    let maternalOffspringCountIncludingArchived: Int
    let maternalOffspring: [AnimalSummary]

    var hasPrimaryTagConflict: Bool {
        (!activeTags.isEmpty && activeTags.filter(\.isPrimary).count != 1) ||
            inactiveTags.contains(where: \.isPrimary)
    }

    var age: String {
        AnimalAgeFormatter.string(from: birthDate, style: .compact)
    }
}
