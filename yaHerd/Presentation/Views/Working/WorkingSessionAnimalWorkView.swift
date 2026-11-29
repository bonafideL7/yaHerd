import SwiftUI

struct WorkingSessionAnimalWorkView: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.workingSessionFeatureDependencies) var workingDependencies
    @Environment(SelectedHerdAuthorizationController.self) var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @EnvironmentObject var tagColorLibrary: TagColorLibraryStore

    var repository: any WorkingQueueItemEditingRepository {
        workingDependencies.queueItemEditingRepository
    }

    var pastureRepository: any PastureReferenceDataReader {
        workingDependencies.pastureReferenceReader
    }

    var animalReferenceQueryReader: (any AnimalReferenceQueryReading)? {
        workingDependencies.animalReferenceQueryReader
    }

    var vaccinationRepository: any WorkingTreatmentTemplateCreating {
        workingDependencies.treatmentTemplateCreator
    }

    @StateObject var viewModel: WorkingQueueItemEditorViewModel
    @State var treatmentEntries: [WorkingAnimalTreatmentEntry] = []
    @State var availablePastures: [PastureOption] = []
    @State var pastureReferencesLoaded = false
    @State var selectedDestinationPastureID: UUID?
    @State var sourcePastureReference: WorkingQueueEditorSourcePastureReference?
    @State var destinationSelectionRequiresReview = false
    @State var recordPregnancyCheck = false
    @State var pregnancyResult: PregnancyResult = .unknown
    @State var estimatedDaysText = ""
    @State var dueDate: Date = .now
    @State var automaticallyCalculatedDueDate: Date?
    @State var selectedSire: AnimalParentOption?
    @State var castrationPerformed = false
    @State var observationNotes = ""
    @State var seededSnapshotID: UUID?
    @State var showingSirePicker = false
    @State var showingTagReplacement = false
    @State var showingDeleteConfirmation = false
    @State var showingSaveSessionVaccination = false
    @State var sessionVaccinationName = ""
    @State var savedVaccinationName: String?
    @State var errorMessage: String?
    @State var showingError = false
    @State var isMutatingWork = false
    @State private var remoteDraftChanged = false
    @State private var remoteReadFailed = false
    @State var editorHerdIdentity: WorkingQueueEditorHerdIdentity?

    init(sessionID: UUID, queueItemID: UUID) {
        _viewModel = StateObject(
            wrappedValue: WorkingQueueItemEditorViewModel(
                sessionID: sessionID,
                queueItemID: queueItemID,
                repository: EmptyWorkingRepository()
            )
        )
    }

    var snapshot: WorkingQueueItemEditorSnapshot? {
        viewModel.snapshot
    }

    var sessionSourcePastureDisplayName: String {
        if let sourcePastureReference {
            return sourcePastureReference.name ?? "Source Pasture"
        }
        return snapshot?.sessionSourcePastureName ?? "Source Pasture"
    }

    var isExistingWork: Bool {
        snapshot?.status == .done
    }

    var isSessionLocked: Bool {
        snapshot?.sessionStatus != .active
    }

    var isPresentingCurrentHerd: Bool {
        editorHerdIdentity?.isCurrent(in: herdSelection) == true
    }

    var allowsEditing: Bool {
        isPresentingCurrentHerd
            && herdAuthorization.canMutate
            && !isSessionLocked
            && !isMutatingWork
            && !remoteDraftChanged
            && !remoteReadFailed
    }

    var isFemale: Bool {
        snapshot?.animalSex == .female
    }

    var isMale: Bool {
        snapshot?.animalSex == .male
    }

    var showsPregnancySection: Bool {
        guard let snapshot else { return false }
        return isFemale && snapshot.animalAgeInMonths >= WorkingConstants.pregCheckEligibleMonths
    }

    var hasCurrentTag: Bool {
        guard let number = snapshot?.animalDisplayTagNumber else { return false }
        return !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasWorkData: Bool {
        guard let snapshot else { return false }
        return snapshot.status == .done
            || !snapshot.treatmentRecords.isEmpty
            || snapshot.pregnancyCheck != nil
            || snapshot.castrationPerformedInSession
            || !snapshot.observationNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            if editorHerdIdentity != nil && !isPresentingCurrentHerd {
                ContentUnavailableView(
                    "Animal Work Unavailable",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("The selected Herd changed. Reopen the animal work editor to continue.")
                )
            } else if !isPresentingCurrentHerd {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot {
                workForm(snapshot)
            } else if viewModel.errorMessage == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Animal Not Available",
                    systemImage: "tag.slash",
                    description: Text("This animal may no longer be part of the working session.")
                )
            }
        }
        .navigationTitle(isPresentingCurrentHerd ? navigationTitle : "Animal Work")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isMutatingWork && isPresentingCurrentHerd)
        .interactiveDismissDisabled(isMutatingWork && isPresentingCurrentHerd)
        .toolbar {
            if isPresentingCurrentHerd, remoteReadFailed, !remoteDraftChanged, !isMutatingWork {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        retryWorkValidation()
                    } label: {
                        Label("Retry Work Validation", systemImage: "arrow.clockwise")
                    }
                }
            }
            if isPresentingCurrentHerd, snapshot != nil && !isSessionLocked {
                workToolbar
            }
        }
        .task {
            if editorHerdIdentity == nil {
                editorHerdIdentity = WorkingQueueEditorHerdIdentity(selection: herdSelection)
            }
            guard isPresentingCurrentHerd else { return }
            let mutationStream = workingDependencies.mutationStream
            let startingSequence = mutationStream.currentSequence

            viewModel.configure(repository: repository, herdSelection: herdSelection)
            _ = revalidateWorkSnapshot()
            loadPastures()
            seedStateIfNeeded()
            seedSessionSourcePastureReferenceIfNeeded()

            await observeReferenceDataMutations(
                mutationStream: mutationStream,
                after: startingSequence
            )
        }
        .onChange(of: viewModel.snapshot?.id) { _, _ in
            seedStateIfNeeded()
            seedSessionSourcePastureReferenceIfNeeded()
        }
        .sheet(isPresented: $showingTagReplacement) {
            if isPresentingCurrentHerd {
                tagReplacementSheet
            }
        }
        .sheet(isPresented: $showingSirePicker) {
            if isPresentingCurrentHerd {
                sirePickerSheet
            }
        }
        .alert("Save Session Vaccinations", isPresented: $showingSaveSessionVaccination) {
            TextField("Vaccination name", text: $sessionVaccinationName)
            Button("Save") {
                saveSessionVaccinations()
            }
            .disabled(sessionVaccinationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save the vaccinations and treatments currently available in this session for reuse later.")
        }
        .alert("Saved to Vaccinations", isPresented: savedVaccinationBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(savedVaccinationName.map { "\($0) is now available under Vaccinations." } ?? "Saved.")
        }
        .alert("Delete Work Data?", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                deleteWorkData()
            }
            .disabled(!allowsEditing)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Treatments, pregnancy checks, procedures, and observations recorded for this animal in this session will be deleted. The animal remains in the session.")
        }
        .alert("Can’t Save", isPresented: $showingError) {
            if remoteReadFailed && !remoteDraftChanged {
                Button("Retry Validation") {
                    retryWorkValidation()
                }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? viewModel.errorMessage ?? "Unknown error")
        }
        .onChange(of: viewModel.errorMessage) { _, newValue in
            if newValue != nil && isPresentingCurrentHerd {
                showingError = true
            }
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            invalidateForHerdChange()
        }
    }

    private func invalidateForHerdChange() {
        guard editorHerdIdentity != nil, !isPresentingCurrentHerd else { return }
        viewModel.invalidateForHerdChange()
        treatmentEntries = []
        availablePastures = []
        pastureReferencesLoaded = false
        selectedDestinationPastureID = nil
        sourcePastureReference = nil
        destinationSelectionRequiresReview = false
        recordPregnancyCheck = false
        pregnancyResult = .unknown
        estimatedDaysText = ""
        dueDate = .now
        automaticallyCalculatedDueDate = nil
        selectedSire = nil
        castrationPerformed = false
        observationNotes = ""
        seededSnapshotID = nil
        remoteReadFailed = false
        remoteDraftChanged = false
        showingSirePicker = false
        showingTagReplacement = false
        showingDeleteConfirmation = false
        showingSaveSessionVaccination = false
        sessionVaccinationName = ""
        savedVaccinationName = nil
        errorMessage = nil
        showingError = false
    }

    private var navigationTitle: String {
        if isSessionLocked {
            return "Animal Work Review"
        }
        return isExistingWork ? "Edit Animal Work" : "Work Animal"
    }

    private var savedVaccinationBinding: Binding<Bool> {
        Binding(
            get: { savedVaccinationName != nil },
            set: { if !$0 { savedVaccinationName = nil } }
        )
    }

    @MainActor
    private func observeReferenceDataMutations(
        mutationStream: any ApplicationMutationStreaming,
        after startingSequence: UInt64
    ) async {
        for await event in mutationStream.events(after: startingSequence) {
            guard !Task.isCancelled, isPresentingCurrentHerd else { return }

            switch event.source {
            case .local(.pasture):
                refreshDestinationPasturesAfterMutation()
                guard !refreshSessionSourcePastureAfterMutation() else { return }
            case .local(.animal):
                await revalidateSelectedSireAfterMutation()
            case .remote(_, let reasons, let fullRefresh):
                if fullRefresh || reasons.contains(.working) || reasons.contains(.animal) ||
                    reasons.contains(.tagColor) {
                    _ = revalidateWorkSnapshot()
                }
                // Mixed batches can affect both reference sets. A Working
                // change can also alter the session's source/destination.
                if fullRefresh || reasons.contains(.pasture) || reasons.contains(.working) {
                    refreshDestinationPasturesAfterMutation()
                    guard !refreshSessionSourcePastureAfterMutation() else { return }
                }
                if fullRefresh || reasons.contains(.animal) || reasons.contains(.working) ||
                    reasons.contains(.tagColor) {
                    await revalidateSelectedSireAfterMutation()
                }
            case .local:
                break
            }
        }
    }

    /// Re-read before a mutation as well as after a remote event. A failed
    /// read is retryable, whereas an actual change invalidates the draft.
    @discardableResult
    func revalidateWorkSnapshot() -> Bool {
        guard isPresentingCurrentHerd, !remoteDraftChanged else { return false }
        let previous = snapshot
        let previousReadError = viewModel.errorMessage
        let wasReadFailed = remoteReadFailed
        viewModel.load()
        // A thrown read retains the prior snapshot; a successful read returning
        // nil means the record was removed and cannot authorize an old draft.
        if let previous, previous != snapshot {
            remoteReadFailed = false
            remoteDraftChanged = true
            errorMessage = "This animal or working session changed. Your draft is retained; reopen the editor before saving."
            showingError = true
            return false
        }
        if let readError = viewModel.errorMessage {
            remoteReadFailed = true
            errorMessage = readError
            showingError = true
            return false
        }
        remoteReadFailed = false
        if wasReadFailed, errorMessage == previousReadError {
            errorMessage = nil
        }
        return snapshot != nil
    }

    private func retryWorkValidation() {
        guard isPresentingCurrentHerd, !isMutatingWork,
              remoteReadFailed, !remoteDraftChanged else { return }
        guard revalidateWorkSnapshot() else { return }
        // Only seed if initial loading failed. Existing drafts remain untouched.
        seedStateIfNeeded()
        seedSessionSourcePastureReferenceIfNeeded()
    }

    @MainActor
    private func seedSessionSourcePastureReferenceIfNeeded() {
        guard sourcePastureReference == nil, let snapshot else { return }

        do {
            guard let session = try workingDependencies.sessionDetailRepository.fetchSessionDetail(
                id: snapshot.sessionID
            ) else {
                return
            }
            let sourceReference = WorkingQueueEditorSourcePastureReference(
                session: session,
                livePastures: pastureReferencesLoaded ? availablePastures : nil
            )
            sourcePastureReference = sourceReference

            let destinationState = WorkingQueueEditorIdentity.validatedDestinationPastureSelection(
                persistedDestinationPastureID: snapshot.destinationPastureID,
                sourcePasture: sourceReference,
                historicalSourcePastureID: session.sourcePastureID,
                availablePastureIDs: pastureReferencesLoaded
                    ? Set(availablePastures.map(\.id))
                    : nil
            )
            selectedDestinationPastureID = destinationState.selection
            destinationSelectionRequiresReview = destinationState.requiresReview

            if destinationState.requiresReview {
                errorMessage = WorkingQueueEditorIdentity.canUseSourcePasture(sourceReference)
                    ? "The saved destination pasture is no longer available. Choose another pasture or confirm the source pasture before saving."
                    : "The source pasture is no longer available. Choose another pasture before saving."
                showingError = true
            }
        } catch {
            // The editor snapshot still provides the source-pasture label. If a later mutation
            // arrives without a durable baseline, source selection is conservatively re-reviewed.
        }
    }

    @MainActor
    private func refreshSessionSourcePastureAfterMutation() -> Bool {
        guard let snapshot else { return false }

        do {
            guard let session = try workingDependencies.sessionDetailRepository.fetchSessionDetail(
                id: snapshot.sessionID
            ) else {
                dismiss()
                return true
            }

            let refreshedReference = WorkingQueueEditorSourcePastureReference(
                session: session,
                livePastures: availablePastures
            )
            let requiresReview = WorkingQueueEditorIdentity.sourcePastureChangeRequiresReview(
                presented: sourcePastureReference,
                refreshed: refreshedReference,
                selectedDestinationPastureID: selectedDestinationPastureID
            )
            sourcePastureReference = refreshedReference

            guard requiresReview else { return false }

            destinationSelectionRequiresReview = true
            errorMessage = "The source pasture changed while you were editing. Confirm the current source pasture or choose another pasture before saving."
            showingError = true
            return false
        } catch {
            // Preserve the current draft when the session cannot be refreshed transiently. The
            // next mutation gets another chance to validate the source-pasture reference.
            return false
        }
    }

    @MainActor
    private func refreshDestinationPasturesAfterMutation() {
        do {
            let refreshedPastures = try pastureRepository.fetchPastureOptions()
            availablePastures = refreshedPastures

            guard let selectedDestinationPastureID,
                  !refreshedPastures.contains(where: { $0.id == selectedDestinationPastureID })
            else {
                return
            }

            self.selectedDestinationPastureID = nil
            destinationSelectionRequiresReview = true
            errorMessage = "The selected destination pasture is no longer available. Choose another pasture or confirm the source pasture before saving."
            showingError = true
        } catch {
            // Preserve the in-progress draft and current selection when reference data cannot be
            // refreshed. The repository still rejects a missing explicit pasture ID at save time.
        }
    }

    @MainActor
    private func revalidateSelectedSireAfterMutation() async {
        guard let checkedSireID = selectedSire?.id,
              let animalReferenceQueryReader else { return }

        do {
            // M9 checks this one application UUID in a fresh selected-Herd
            // context; it intentionally includes archived Animals, matching
            // the prior whole-Herd existence check.
            let stillExists = try await animalReferenceQueryReader.containsAnimal(
                id: checkedSireID
            )
            guard !Task.isCancelled,
                  isPresentingCurrentHerd,
                  WorkingQueueEditorIdentity.shouldClearSelectedSire(
                    checkedSireID: checkedSireID,
                    currentSireID: selectedSire?.id,
                    stillExists: stillExists
                  ) else { return }

            // A different sire may have been selected during the suspension.
            // Clear only the ID that was actually checked and found missing.
            selectedSire = nil
            errorMessage = "The selected sire is no longer available. Choose another sire if you want to record one before saving."
            showingError = true
        } catch {
            // Preserve the in-progress sire draft if this read fails. M8
            // validates the actual sire UUID in the persisted save transaction.
        }
    }
}
