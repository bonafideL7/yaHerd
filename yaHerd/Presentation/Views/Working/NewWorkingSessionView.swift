//
//  NewWorkingSessionView.swift
//  yaHerd
//

import SwiftUI

struct NewWorkingSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(\.workingSessionFeatureDependencies) private var workingDependencies
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @EnvironmentObject private var tagColorLibrary: TagColorLibraryStore

    private var repository: any NewWorkingSessionRepository { workingDependencies.newSessionRepository }
    private var pastureRepository: any PastureReferenceDataReader { workingDependencies.pastureReferenceReader }
    private var animalReferenceQueryReader: (any AnimalReferenceQueryReading)? {
        workingDependencies.animalReferenceQueryReader
    }

    @StateObject private var viewModel = NewWorkingSessionViewModel(
        pastureRepository: EmptyPastureRepository(),
        animalReferenceQueryReader: nil,
        workingRepository: EmptyWorkingRepository()
    )

    @State private var lastCandidatePastureID: UUID?
    @State private var originatingHerdID: UUID?
    @State private var originatingHerdSelectionRevision: UInt64?
    @State private var date: Date = .now
    @State private var selectedPastureID: UUID?
    @State private var selectedTemplateID: UUID?
    @State private var selectedTemplateName: String?
    @State private var plannedTreatments: [WorkingTreatmentPlanItem] = []
    @State private var specifiesAnimals = false
    @State private var selectedAnimalIDs: Set<UUID> = []
    @State private var showingAnimalPicker = false
    @State private var startedRoute: StartedWorkingSessionSetupRoute?
    @State private var isStarting = false

    private let suggestedPastureID: UUID?
    private let wrapsInNavigationStack: Bool
    private let onSessionCreated: ((UUID) -> Void)?

    init(
        suggestedPastureID: UUID? = nil,
        wrapsInNavigationStack: Bool = true,
        onSessionCreated: ((UUID) -> Void)? = nil
    ) {
        self.suggestedPastureID = suggestedPastureID
        self.wrapsInNavigationStack = wrapsInNavigationStack
        self.onSessionCreated = onSessionCreated
        _selectedPastureID = State(initialValue: suggestedPastureID)
    }

    private var isPresentingOriginatingHerd: Bool {
        guard let originatingHerdID, let originatingHerdSelectionRevision else { return false }
        return herdSelection.currentHerdID == originatingHerdID
            && herdSelection.selectionRevision == originatingHerdSelectionRevision
    }

    private var selectedPasture: PastureOption? {
        guard let selectedPastureID else { return nil }
        return viewModel.pastures.first { $0.id == selectedPastureID }
    }

    private var eligibleAnimals: [AnimalSummary] {
        guard viewModel.hasCurrentCandidates(
            pastureID: selectedPastureID, selection: herdSelection
        ) else { return [] }
        return viewModel.eligibleAnimals(pastureID: selectedPastureID)
    }

    private var includedAnimalCount: Int {
        specifiesAnimals ? selectedAnimalIDs.count : eligibleAnimals.count
    }

    private var canStart: Bool {
        isPresentingOriginatingHerd
            && !isStarting
            && viewModel.hasLoadedSetupSuccessfully
            && viewModel.hasCurrentCandidates(
                pastureID: selectedPastureID, selection: herdSelection
            )
            && !viewModel.isLoadingAnimals
            && herdAuthorization.canMutate
            && selectedPasture != nil
            && includedAnimalCount > 0
    }

    private var startStatusText: String? {
        if isStarting {
            return "Starting session…"
        }
        if herdSelection.currentHerdID == nil {
            return "Select a Herd to start a working session."
        }
        if let restriction = herdAuthorization.writeRestrictionMessage {
            return "\(restriction) New sessions cannot be saved."
        }
        if !viewModel.hasLoaded {
            return "Loading pastures and treatment templates…"
        }
        if !viewModel.hasLoadedSetupSuccessfully {
            return viewModel.setupLoadErrorMessage
                ?? "Working setup could not be loaded. Reopen to retry."
        }
        if viewModel.pastures.isEmpty {
            return "Add a pasture before starting a working session."
        }
        if selectedPasture == nil {
            return "Select a pasture to start."
        }
        if viewModel.isLoadingAnimals {
            return "Loading eligible animals…"
        }
        if !viewModel.hasCurrentCandidates(
            pastureID: selectedPastureID, selection: herdSelection
        ) {
            return viewModel.candidateLoadErrorMessage
                ?? "Eligible animals could not be loaded for the selected Herd. Reopen Working setup to retry."
        }
        if eligibleAnimals.isEmpty {
            return "The selected pasture has no active animals available to work."
        }
        if specifiesAnimals && selectedAnimalIDs.isEmpty {
            return "Select at least one animal."
        }
        return nil
    }

    var body: some View {
        if wrapsInNavigationStack {
            NavigationStack { content }
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            if originatingHerdSelectionRevision != nil && !isPresentingOriginatingHerd {
                ContentUnavailableView(
                    "Herd Changed",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("Reopen Working setup in the selected Herd.")
                )
            } else {
                Form {
                    sessionSection
                    animalsSection
                    treatmentsSection
                }
            }
        }
        .navigationTitle("Start Working Session")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isStarting && isPresentingOriginatingHerd)
        .interactiveDismissDisabled(isStarting && isPresentingOriginatingHerd)
        .task(id: WorkingSetupRefreshKey(
            pastureID: selectedPastureID,
            revision: workingDependencies.mutationStream.workingSessionRevision
        )) {
            if originatingHerdSelectionRevision == nil {
                originatingHerdID = herdSelection.currentHerdID
                originatingHerdSelectionRevision = herdSelection.selectionRevision
            }
            guard isPresentingOriginatingHerd else { return }
            viewModel.configure(
                pastureRepository: pastureRepository,
                animalReferenceQueryReader: animalReferenceQueryReader,
                workingRepository: repository
            )
            let isInitialLoad = !viewModel.hasLoaded
            viewModel.load()
            if isInitialLoad { seedSuggestedPastureIfNeeded() }
            // A failed Pasture/template setup is not a valid form. Do not
            // request independent candidates or allow a partial session.
            let preserveSelection = !isInitialLoad && lastCandidatePastureID == selectedPastureID
            lastCandidatePastureID = selectedPastureID
            await loadCandidatesForSelectedPasture(preserveSelection: preserveSelection)
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            guard originatingHerdSelectionRevision != nil,
                  !isPresentingOriginatingHerd else { return }
            viewModel.invalidateForHerdChange()
            selectedPastureID = nil
            selectedTemplateID = nil
            selectedTemplateName = nil
            plannedTreatments = []
            specifiesAnimals = false
            selectedAnimalIDs = []
            showingAnimalPicker = false
            startedRoute = nil
        }
        .onChange(of: selectedPastureID) { _, newPastureID in
            viewModel.clearCandidates(for: newPastureID)
            selectedAnimalIDs = []
        }
        .sheet(isPresented: $showingAnimalPicker) {
            WorkingSessionAnimalSelectionView(animals: eligibleAnimals, selection: $selectedAnimalIDs)
        }
        .navigationDestination(item: $startedRoute) { route in
            WorkingSessionDetailView(sessionID: route.id)
        }
        .safeAreaInset(edge: .bottom) {
            WorkingSessionStartBar(
                animalCount: includedAnimalCount,
                isEnabled: canStart,
                statusText: startStatusText,
                onStart: startSession
            )
        }
        .toolbar {
            if wrapsInNavigationStack {
                ToolbarItem(placement: .cancellationAction) {
                    ToolbarCancelButton { dismiss() }
                        .disabled(isStarting)
                }
            }
        }
        .alert("Can’t Start Session", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "Unknown error")
        }
    }

    private var sessionSection: some View {
        Section("Session") {
            if !viewModel.hasLoaded {
                HStack {
                    ProgressView()
                    Text("Loading pastures…").foregroundStyle(.secondary)
                }
            } else if !viewModel.hasLoadedSetupSuccessfully {
                ContentUnavailableView {
                    Label("Working Setup Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(viewModel.setupLoadErrorMessage ?? "Could not load pastures and treatment templates.")
                } actions: {
                    Button("Retry Loading Setup", action: retrySetup)
                }
            } else if viewModel.pastures.isEmpty {
                ContentUnavailableView(
                    "No Pastures",
                    systemImage: "map",
                    description: Text("Add a pasture before starting a working session.")
                )
            } else {
                LabeledContent("Pasture") {
                    Picker("Pasture", selection: $selectedPastureID) {
                        Text("Select").tag(Optional<UUID>.none)
                        ForEach(viewModel.pastures) { pasture in
                            Text(pasture.name).tag(Optional(pasture.id))
                        }
                    }
                    .labelsHidden()
                    .disabled(isStarting)
                }
            }

            LabeledContent("Date") {
                DatePicker("Date", selection: $date, displayedComponents: .date)
                    .labelsHidden()
            }
        }
    }

    private var animalsSection: some View {
        Section {
            LabeledContent("Included") {
                Text(specifiesAnimals ? "Selected animals" : "All animals")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Available") {
                Text("\(eligibleAnimals.count)").foregroundStyle(.secondary)
            }
            Toggle("Specify Animals", isOn: $specifiesAnimals)
                .onChange(of: specifiesAnimals) { _, enabled in
                    if enabled { selectedAnimalIDs = Set(eligibleAnimals.map(\.id)) }
                }
            if specifiesAnimals {
                Button { showingAnimalPicker = true } label: {
                    HStack {
                        Label("Choose Animals", systemImage: "checklist")
                        Spacer()
                        Text("\(selectedAnimalIDs.count) selected").foregroundStyle(.secondary)
                    }
                }
                .disabled(eligibleAnimals.isEmpty || isStarting)
            }
        } header: {
            Text("Animals")
        } footer: {
            Text("All active animals in the selected pasture are included automatically unless you choose a specific group.")
        }
    }

    private var treatmentsSection: some View {
        Section {
            Picker("Saved Vaccinations", selection: $selectedTemplateID) {
                Text("None").tag(Optional<UUID>.none)
                ForEach(viewModel.templates) { template in
                    Text(template.name).tag(Optional(template.id))
                }
            }
            .onChange(of: selectedTemplateID) { _, id in applyTemplate(id: id) }

            if plannedTreatments.isEmpty {
                Text("No vaccinations or treatments selected")
                    .foregroundStyle(.secondary)
            } else {
                ForEach($plannedTreatments) { $treatment in
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Vaccination, medication, or treatment", text: $treatment.name)
                        WorkingTreatmentDoseEditor(dose: $treatment.suggestedDose)
                    }
                }
                .onDelete { plannedTreatments.remove(atOffsets: $0) }
            }

            Button {
                plannedTreatments.append(WorkingTreatmentPlanItem(name: ""))
            } label: {
                Label("Add Vaccination or Treatment", systemImage: "plus")
            }
        } header: {
            Text("Vaccinations & Treatments")
        } footer: {
            Text("This setup is optional. You can add more vaccinations or treatments after the session starts, including one-off medications for a single animal.")
        }
    }

    private func retrySetup() {
        guard isPresentingOriginatingHerd else { return }

        viewModel.load()
        guard viewModel.hasLoadedSetupSuccessfully else { return }

        let previousPastureID = selectedPastureID
        seedSuggestedPastureIfNeeded()
        // Changing the pasture already restarts .task(id: selectedPastureID).
        guard previousPastureID == selectedPastureID else { return }
        Task { @MainActor in
            await loadCandidatesForSelectedPasture()
        }
    }

    private func loadCandidatesForSelectedPasture(preserveSelection: Bool = false) async {
        guard isPresentingOriginatingHerd,
              viewModel.hasLoadedSetupSuccessfully else { return }

        let pastureID = selectedPastureID
        await viewModel.loadEligibleAnimals(
            pastureID: pastureID, currentHerdSelection: herdSelection
        )
        if !Task.isCancelled,
           isPresentingOriginatingHerd,
           viewModel.hasCurrentCandidates(
               pastureID: pastureID, selection: herdSelection
           ) {
            if preserveSelection {
                selectedAnimalIDs.formIntersection(Set(eligibleAnimals.map(\.id)))
            } else {
                resetAnimalSelection()
            }
        }
    }

    private func seedSuggestedPastureIfNeeded() {
        guard let suggestedPastureID else { return }
        selectedPastureID = viewModel.pastures.contains(where: { $0.id == suggestedPastureID })
            ? suggestedPastureID : nil
    }

    private func resetAnimalSelection() {
        selectedAnimalIDs = specifiesAnimals ? Set(eligibleAnimals.map(\.id)) : []
    }

    private func applyTemplate(id: UUID?) {
        guard let id, let template = viewModel.templateDetail(id: id) else {
            selectedTemplateName = nil
            plannedTreatments = []
            return
        }
        selectedTemplateName = template.name
        plannedTreatments = template.plannedTreatments
    }

    private func startSession() {
        guard canStart,
              let pastureID = selectedPastureID,
              let originatingHerdID,
              let originatingSelectionRevision = originatingHerdSelectionRevision else {
            return
        }

        let cleanedTreatments = plannedTreatments
            .map {
                WorkingTreatmentPlanItem(
                    id: $0.id,
                    name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    suggestedDose: $0.suggestedDose
                )
            }
            .filter { !$0.name.isEmpty }

        // Capture one coherent setup snapshot before the async command begins.
        // Changes to form controls must not alter a submitted selection.
        let sessionDate = date
        let templateName = selectedTemplateName
        let submittedAnimalIDs = specifiesAnimals ? Array(selectedAnimalIDs) : nil
        isStarting = true
        Task { @MainActor in
            defer { isStarting = false }

            do {
                let sessionID = try await viewModel.startSession(
                    date: sessionDate,
                    pastureID: pastureID,
                    treatmentTemplateName: templateName,
                    plannedTreatments: cleanedTreatments,
                    animalIDs: submittedAnimalIDs,
                    originatingHerdID: originatingHerdID,
                    currentHerdSelection: herdSelection,
                    selectionIsUnchanged: {
                        herdSelection.selectionRevision == originatingSelectionRevision
                    }
                )
                guard let sessionID else { return }
                if let onSessionCreated {
                    onSessionCreated(sessionID)
                } else {
                    startedRoute = StartedWorkingSessionSetupRoute(id: sessionID)
                }
            } catch {
                guard !Task.isCancelled,
                      herdSelection.currentHerdID == originatingHerdID,
                      herdSelection.selectionRevision == originatingSelectionRevision else { return }
                viewModel.errorMessage = UserVisibleErrorMessage.make(error)
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )
    }
}

private struct WorkingSetupRefreshKey: Equatable {
    let pastureID: UUID?
    let revision: UInt64
}
