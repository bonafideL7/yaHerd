import Foundation

struct DashboardService {
    private let analyticsService: DashboardAnalyticsService

    init(analyticsService: DashboardAnalyticsService = DashboardAnalyticsService()) {
        self.analyticsService = analyticsService
    }

    func makeSnapshot(
        records: DashboardRecords,
        now: Date = .now
    ) -> DashboardSnapshot {
        DashboardSnapshot(
            analytics: analyticsService.makeAnalytics(in: records, now: now),
            activeAnimals: activeAnimals(in: records).map { animal in
                DashboardAnimalItem(
                    sex: animal.sex,
                    animalType: animal.animalType,
                    pastureID: animal.pastureID,
                    location: animal.location
                )
            },
            pastures: sortedPastureItems(from: records.pastures)
        )
    }

    private func activeAnimals(in records: DashboardRecords) -> [DashboardAnimalRecord] {
        records.animals.filter { $0.isActiveInHerd }
    }

    private func unassignedAnimals(in records: DashboardRecords) -> [DashboardAnimalRecord] {
        activeAnimals(in: records).filter { animal in
            animal.location == .pasture && animal.pastureID == nil
        }
    }

    func activeSession(in records: DashboardRecords) -> DashboardWorkingSessionSummary? {
        records.workingSessions
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .first(where: { $0.isActive })
            .map { session in
                DashboardWorkingSessionSummary(
                    id: session.id,
                    date: session.date,
                    sourcePastureName: session.sourcePastureName,
                    treatmentTemplateName: session.treatmentTemplateName,
                    totalQueueItems: session.totalQueueItems,
                    completedQueueItems: session.completedQueueItems
                )
            }
    }

    func sortedPastureItems(
        from pastures: [DashboardPastureRecord]
    ) -> [DashboardPastureItem] {
        pastures
            .map { pasture in
                DashboardPastureItem(
                    id: pasture.id,
                    name: pasture.name,
                    activeAnimalCount: pasture.activeAnimalCount,
                    metrics: PastureMetrics(
                        acreage: pasture.acreage,
                        usableAcreage: pasture.usableAcreage,
                        activeAnimals: pasture.activeAnimalCount,
                        targetAcresPerHead: pasture.targetAcresPerHead,
                        fallbackCapacityHead: nil
                    ),
                    lastGrazedDate: pasture.lastGrazedDate,
                    restDays: pasture.restDays
                )
            }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    func alerts(
        in records: DashboardRecords
    ) -> [DashboardAlert] {
        var alerts: [DashboardAlert] = []

        let unassigned = unassignedAnimals(in: records)
        if !unassigned.isEmpty {
            alerts.append(
                DashboardAlert(
                    id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)),
                    title: "\(unassigned.count) animals not assigned to a pasture",
                    message: "Assign them to avoid management issues.",
                    icon: "map-pin-off",
                    severity: .warning,
                    destination: .animalList(.unassigned)
                )
            )
        }

        return alerts.sorted { lhs, rhs in
            lhs.severityOrder > rhs.severityOrder
        }
    }
}
