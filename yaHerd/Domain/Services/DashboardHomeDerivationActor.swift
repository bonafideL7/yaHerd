import Foundation

protocol DashboardHomeDeriving: Actor {
    func makeDashboardSnapshot(
        records: DashboardRecords,
        configuration: DashboardConfiguration,
        now: Date
    ) -> DashboardSnapshot

    func makeHomeSnapshot(
        dashboardRecords: DashboardRecords,
        fieldCheckRecords: HomeFieldCheckRecords,
        treatmentTemplates: [WorkingTreatmentTemplateSummary],
        configuration: DashboardConfiguration,
        now: Date
    ) -> HomeSnapshot
}

actor DashboardHomeDerivationActor: DashboardHomeDeriving {
    private let dashboardService = DashboardService()
    private let homeService = HomeService()

    func makeDashboardSnapshot(
        records: DashboardRecords,
        configuration: DashboardConfiguration,
        now: Date
    ) -> DashboardSnapshot {
        dashboardService.makeSnapshot(
            records: records,
            configuration: configuration,
            now: now
        )
    }

    func makeHomeSnapshot(
        dashboardRecords: DashboardRecords,
        fieldCheckRecords: HomeFieldCheckRecords,
        treatmentTemplates: [WorkingTreatmentTemplateSummary],
        configuration: DashboardConfiguration,
        now: Date
    ) -> HomeSnapshot {
        homeService.makeSnapshot(
            dashboardRecords: dashboardRecords,
            fieldCheckSessions: fieldCheckRecords.sessions,
            openFindings: fieldCheckRecords.openFindings,
            treatmentTemplates: treatmentTemplates,
            openFindingCount: fieldCheckRecords.openFindingCount,
            hasFieldCheckHistory: fieldCheckRecords.hasHistory,
            configuration: configuration,
            now: now
        )
    }
}
