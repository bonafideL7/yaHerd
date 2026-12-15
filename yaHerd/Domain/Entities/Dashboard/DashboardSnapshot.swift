import Foundation

struct DashboardSnapshot: Equatable, Sendable {
    let analytics: DashboardAnalytics
    let activeAnimals: [DashboardAnimalItem]
    let pastures: [DashboardPastureItem]
}

struct DashboardAnalytics: Equatable, Sendable {
    let lifecycleMetrics: [DashboardLifecycleMetric]
    let seasonalCalvingCounts: [DashboardSeasonalCalvingCount]
    let offspringByDam: [DashboardOffspringDamMetric]
    let monthlyMedicalRecords: [DashboardMonthlyMedicalRecordCount]
    let pinkEyeCasesByYear: [DashboardYearCount]
    let statusOutcomesByYear: [DashboardStatusOutcomeYearCount]
}

struct DashboardLifecycleMetric: Identifiable, Hashable, Sendable {
    let label: String
    let value: Int
    let systemImage: String

    var id: String { label }
}

struct DashboardSeasonalCalvingCount: Identifiable, Hashable, Sendable {
    let seasonID: String
    let seasonLabel: String
    let year: Int
    let season: DashboardCalvingSeason
    let count: Int

    var id: String { seasonID }
}

enum DashboardCalvingSeason: String, CaseIterable, Hashable, Sendable {
    case spring
    case fall

    var label: String {
        switch self {
        case .spring: return "Spring"
        case .fall: return "Fall"
        }
    }
}

struct DashboardOffspringDamMetric: Identifiable, Hashable, Sendable {
    let damID: ApplicationEntityID
    let damDisplayTagNumber: String
    let offspringCount: Int

    var id: ApplicationEntityID { damID }
}

struct DashboardMonthlyMedicalRecordCount: Identifiable, Hashable, Sendable {
    let monthStart: Date
    let treatmentCategory: String
    let count: Int

    var id: String {
        "\(monthStart.timeIntervalSince1970)-\(treatmentCategory)"
    }
}

struct DashboardYearCount: Identifiable, Hashable, Sendable {
    let year: Int
    let count: Int

    var id: Int { year }
}

struct DashboardStatusOutcomeYearCount: Identifiable, Hashable, Sendable {
    let year: Int
    let outcome: AnimalStatus
    let count: Int

    var id: String {
        "\(year)-\(outcome.rawValue)"
    }
}

struct DashboardWorkingSessionSummary: Identifiable, Equatable, Sendable {
    let id: ApplicationEntityID
    let date: Date
    let sourcePastureName: String?
    let treatmentTemplateName: String
    let totalQueueItems: Int
    let completedQueueItems: Int
}

struct DashboardAnimalItem: Hashable, Sendable {
    let sex: Sex
    let animalType: AnimalType
    let pastureID: ApplicationEntityID?
    let location: AnimalLocation
}

struct DashboardPastureItem: Identifiable, Hashable, Sendable {
    let id: ApplicationEntityID
    let name: String
    let activeAnimalCount: Int
    let metrics: PastureMetrics
    let lastGrazedDate: Date?
    let restDays: Int?

    var acres: Double {
        metrics.acres
    }

    var capacityHead: Double? {
        metrics.capacityHead
    }

    var isUnderutilized: Bool {
        metrics.isUnderutilized
    }

    var isRestedForRotation: Bool {
        GrazingRotationService.isPastureRested(lastGrazedDate: lastGrazedDate, restDays: restDays)
    }

    var isRotationReady: Bool {
        PastureStockingPolicy.isRotationReady(
            isRestedForRotation: isRestedForRotation,
            isOverCapacity: metrics.isOverCapacity,
            utilizationPercent: metrics.utilizationPercent,
            activeAnimalCount: activeAnimalCount
        )
    }
}
