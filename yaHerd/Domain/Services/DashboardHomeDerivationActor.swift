import Foundation

protocol DashboardHomeDeriving: Actor {
    func makeDashboardSnapshot(
        records: DashboardRecords,
        now: Date
    ) -> DashboardSnapshot

    func makeHomeSnapshot(
        dashboardRecords: DashboardRecords,
        fieldCheckRecords: HomeFieldCheckRecords,
        treatmentTemplates: [WorkingTreatmentTemplateSummary]
    ) -> HomeSnapshot
}

actor DashboardHomeDerivationActor: DashboardHomeDeriving {
    private let dashboardService = DashboardService()
    private let homeService = HomeService()

    func makeDashboardSnapshot(
        records: DashboardRecords,
        now: Date
    ) -> DashboardSnapshot {
        dashboardService.makeSnapshot(
            records: records,
            now: now
        )
    }

    func makeHomeSnapshot(
        dashboardRecords: DashboardRecords,
        fieldCheckRecords: HomeFieldCheckRecords,
        treatmentTemplates: [WorkingTreatmentTemplateSummary]
    ) -> HomeSnapshot {
        homeService.makeSnapshot(
            dashboardRecords: dashboardRecords,
            fieldCheckSessions: fieldCheckRecords.sessions,
            openFindings: fieldCheckRecords.openFindings,
            treatmentTemplates: treatmentTemplates,
            openFindingCount: fieldCheckRecords.openFindingCount,
            hasFieldCheckHistory: fieldCheckRecords.hasHistory
        )
    }
}
