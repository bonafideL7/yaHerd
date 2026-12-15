import Foundation

@MainActor
struct LoadHomeUseCase {
    let dashboardRepository: any DashboardQueryReading
    let fieldCheckRepository: any HomeFieldCheckQueryReading
    let workingRepository: any HomeWorkingQueryReading
    let deriver: any DashboardHomeDeriving

    init(
        dashboardRepository: any DashboardQueryReading,
        fieldCheckRepository: any HomeFieldCheckQueryReading,
        workingRepository: any HomeWorkingQueryReading,
        deriver: any DashboardHomeDeriving = DashboardHomeDerivationActor()
    ) {
        self.dashboardRepository = dashboardRepository
        self.fieldCheckRepository = fieldCheckRepository
        self.workingRepository = workingRepository
        self.deriver = deriver
    }

    func execute() async throws -> HomeSnapshot {
        try await PerformanceLog.measureAsync("Home.load") {
            let records = try await fetchRecords()
            return await deriver.makeHomeSnapshot(
                dashboardRecords: records.dashboard,
                fieldCheckRecords: records.fieldChecks,
                treatmentTemplates: records.templates
            )
        }
    }

    /// Readiness requires the same validated reads as Home, but does not
    /// consume the derived presentation snapshot.
    func validateReadiness() async throws {
        try await PerformanceLog.measureAsync("Home.readiness") {
            _ = try await fetchRecords()
            try Task.checkCancellation()
        }
    }

    private func fetchRecords() async throws -> (
        dashboard: DashboardRecords,
        fieldChecks: HomeFieldCheckRecords,
        templates: [WorkingTreatmentTemplateSummary]
    ) {
        async let dashboard = dashboardRepository.fetchDashboardRecords()
        async let fieldChecks = fieldCheckRepository.fetchHomeFieldCheckRecords()
        async let templates = workingRepository.fetchHomeTreatmentTemplates(limit: 250)

        return try await (dashboard, fieldChecks, templates)
    }
}
