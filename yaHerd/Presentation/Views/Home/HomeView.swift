import SwiftUI

struct HomeView: View {
    @Environment(\.homeFeatureDependencies) private var homeDependencies
    private var dashboardQueryReader: any DashboardQueryReading { homeDependencies.dashboardQueryReader }
    private var homeFieldCheckQueryReader: any HomeFieldCheckQueryReading { homeDependencies.homeFieldCheckQueryReader }
    private var homeWorkingQueryReader: any HomeWorkingQueryReading { homeDependencies.homeWorkingQueryReader }
    @EnvironmentObject var tagColorLibrary: TagColorLibraryStore
    @Environment(ApplicationSettings.self) var applicationSettings
    @Environment(AppNavigationState.self) private var navigation
    @Environment(AppCurrentHerdSelection.self) var herdSelection
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController?

    @State var viewModel = HomeViewModel()

    let openAnimalList: (AnimalListLaunchConfiguration) -> Void
    let openPastureList: (PastureListLaunchConfiguration) -> Void
    let openFieldCheckArea: (FieldCheckAreaLaunchConfiguration) -> Void
    let openWorkArea: (WorkAreaLaunchConfiguration) -> Void

    init(
        openAnimalList: @escaping (AnimalListLaunchConfiguration) -> Void = { _ in },
        openPastureList: @escaping (PastureListLaunchConfiguration) -> Void = { _ in },
        openFieldCheckArea: @escaping (FieldCheckAreaLaunchConfiguration) -> Void = { _ in },
        openWorkArea: @escaping (WorkAreaLaunchConfiguration) -> Void = { _ in }
    ) {
        self.openAnimalList = openAnimalList
        self.openPastureList = openPastureList
        self.openFieldCheckArea = openFieldCheckArea
        self.openWorkArea = openWorkArea
    }

    let configuration = DashboardConfiguration()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let restriction = herdAuthorization?.writeRestrictionMessage {
                    Label(restriction, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
                setupSuggestionsSection
                homeSummaryCardsSection
                alertsSection
                fieldWorkSection
                workPenSection
                pastureOperationsSection
                recordsCleanupSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .overlay(alignment: .bottomTrailing) {
            addMenu
                .padding(.trailing, 24)
                .padding(.bottom, 12)
        }
        .task {
            await viewModel.observe(
                configuration: configuration,
                useCase: makeLoadHomeUseCase(),
                mutationStream: homeDependencies.mutationStream,
                selection: herdSelection
            )
        }
        .alert("Home Error", isPresented: errorBinding) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(homeErrorMessage ?? "Unknown error")
        }
        .profileBodyRecomputation("HomeView")
    }

    var addMenu: some View {
        Menu {
            Button {
                navigation.present(.addAnimal)
            } label: {
                Label("Add Animal", systemImage: "tag")
            }

            Button {
                navigation.present(.addPasture)
            } label: {
                Label("Add Pasture", systemImage: "leaf")
            }

            Button {
                presentWorkingSessionStart()
            } label: {
                Label("New Working Session", systemImage: "wrench.and.screwdriver")
            }

            Button {
                presentFieldCheckStart()
            } label: {
                Label("Start Pasture Check", systemImage: "checklist")
            }
        } label: {
            FloatingAddButtonLabel()
        }
        .accessibilityLabel("Add")
        .disabledWhenDataReadOnly()
    }

    var homeErrorMessage: String? {
        viewModel.errorMessage
    }

    var errorBinding: Binding<Bool> {
        Binding(
            get: { homeErrorMessage != nil },
            set: { newValue in
                if !newValue {
                    viewModel.errorMessage = nil
                }
            }
        )
    }

    func openFieldChecks(_ mode: FieldChecksViewMode) {
        navigation.openFieldChecks(mode)
    }

    func openWorkingSessionHistory() {
        navigation.openWorkingSessions()
    }

    func presentAddAnimal() {
        navigation.present(.addAnimal)
    }

    func presentAddPasture() {
        navigation.present(.addPasture)
    }

    func presentFieldCheckStart() {
        navigation.startFieldCheck()
    }

    func presentWorkingSessionStart() {
        navigation.startWorkingSession()
    }

    private func makeLoadHomeUseCase() -> LoadHomeUseCase {
        LoadHomeUseCase(
            dashboardRepository: dashboardQueryReader,
            fieldCheckRepository: homeFieldCheckQueryReader,
            workingRepository: homeWorkingQueryReader
        )
    }

    func dismissSetupSuggestion(_ id: HomeSetupSuggestionID) {
        guard let herdID = herdSelection.currentHerdID else { return }
        var ids = applicationSettings.dismissedHomeSetupSuggestionIDs(for: herdID)
        ids.insert(id.rawValue)
        applicationSettings.setDismissedHomeSetupSuggestionIDs(ids, for: herdID)
    }

}
