import SwiftUI

extension WorkingSessionAnimalWorkView {
    @ToolbarContentBuilder
    var workToolbar: some ToolbarContent {
        if hasWorkData || treatmentEntries.contains(where: \.isPlanned) {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let snapshot, treatmentEntries.contains(where: \.isPlanned) {
                        Button {
                            sessionVaccinationName = defaultSessionVaccinationName(snapshot)
                            showingSaveSessionVaccination = true
                        } label: {
                            Label("Save Session to Vaccinations", systemImage: "square.and.arrow.down")
                        }
                    }

                    if hasWorkData {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            Label("Delete Work Data", systemImage: "trash")
                        }
                        .disabled(!allowsEditing)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Animal Work Actions")
                .disabled(isMutatingWork)
            }
        }

        ToolbarItem(placement: .confirmationAction) {
            if isExistingWork {
                ToolbarSaveButton {
                    saveWork()
                }
                .disabled(
                    snapshot?.animalID == nil
                        || !allowsEditing
                        || destinationSelectionRequiresReview
                )
            } else {
                ToolbarDoneButton {
                    saveWork()
                }
                .disabled(
                    snapshot?.animalID == nil
                        || !allowsEditing
                        || destinationSelectionRequiresReview
                )
            }
        }
    }

    var tagReplacementSheet: some View {
        AnimalTagEditView(
            initialNumber: "",
            initialColorID: snapshot?.animalDisplayTagColorID ?? tagColorLibrary.defaultColorID,
            title: hasCurrentTag ? "Replace Tag" : "Add Tag",
            saveButtonTitle: hasCurrentTag ? "Replace Tag" : "Add Tag",
            showsPrimaryToggle: false,
            requiresNumber: true
        ) { number, colorID, _ in
            guard allowsEditing, revalidateWorkSnapshot() else { return }
            isMutatingWork = true
            Task { @MainActor in
                defer { isMutatingWork = false }
                await viewModel.replacePrimaryTag(number: number, colorID: colorID)
                if viewModel.errorMessage != nil {
                    showingError = true
                }
            }
        }
    }

    var sirePickerSheet: some View {
        AnimalParentPickerView(
            title: "Select Sire",
            excludeAnimalID: snapshot?.animalID,
            suggestedSexes: [.male]
        ) { selected in
            guard allowsEditing else { return }
            selectedSire = selected
        }
    }

    func loadPastures() {
        pastureReferencesLoaded = false
        do {
            availablePastures = try pastureRepository.fetchPastureOptions()
            pastureReferencesLoaded = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
        }
    }

    func seedStateIfNeeded() {
        guard isPresentingCurrentHerd,
              let snapshot, seededSnapshotID != snapshot.id else { return }
        seededSnapshotID = snapshot.id

        let recordsByTreatmentID = Dictionary(
            grouping: snapshot.treatmentRecords,
            by: \.treatmentItemID
        )
        let plannedIDs = Set(snapshot.plannedTreatments.map(\.id))
        var seededEntries = snapshot.plannedTreatments.map { treatment in
            let existing = recordsByTreatmentID[treatment.id]?
                .sorted { $0.date > $1.date }
                .first
            let defaultsToGiven =
                snapshot.sessionStatus == .active
                    && snapshot.status != .done

            return WorkingAnimalTreatmentEntry(
                id: treatment.id,
                name: treatment.name,
                given: existing?.given ?? defaultsToGiven,
                dose: existing?.dose
                    ?? (defaultsToGiven ? treatment.suggestedDose : WorkingTreatmentDose()),
                isPlanned: true
            )
        }

        let oneOffRecords = snapshot.treatmentRecords
            .filter { !plannedIDs.contains($0.treatmentItemID) }
            .reduce(into: [UUID: WorkingTreatmentRecordSnapshot]()) { result, record in
                if let existing = result[record.treatmentItemID], existing.date >= record.date {
                    return
                }
                result[record.treatmentItemID] = record
            }
            .values
            .sorted { $0.date < $1.date }

        seededEntries.append(contentsOf: oneOffRecords.map { record in
            WorkingAnimalTreatmentEntry(
                id: record.treatmentItemID,
                name: record.itemName,
                given: record.given,
                dose: record.dose,
                isPlanned: false
            )
        })

        treatmentEntries = seededEntries
        selectedDestinationPastureID = snapshot.destinationPastureID
        destinationSelectionRequiresReview = false
        recordPregnancyCheck = snapshot.pregnancyCheck != nil
        pregnancyResult = snapshot.pregnancyCheck?.result ?? .unknown
        let pregnancyDueDateState = WorkingPregnancyDueDateFormState.seeded(
            estimatedDaysPregnant: snapshot.pregnancyCheck?.estimatedDaysPregnant,
            savedDueDate: snapshot.pregnancyCheck?.dueDate,
            fallbackDate: snapshot.sessionDate
        )
        estimatedDaysText = pregnancyDueDateState.estimatedDaysText
        dueDate = pregnancyDueDateState.dueDate
        automaticallyCalculatedDueDate = pregnancyDueDateState.automaticallyCalculatedDueDate
        selectedSire = snapshot.pregnancyCheck?.sire
        castrationPerformed = snapshot.castrationPerformedInSession
        observationNotes = snapshot.observationNotes
    }

    func addTreatmentToSession(at index: Int) {
        guard allowsEditing, revalidateWorkSnapshot(),
              let snapshot,
              treatmentEntries.indices.contains(index) else {
            return
        }

        let entry = treatmentEntries[index]
        let trimmedName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        let updatedItems = WorkingSessionTreatmentPlanBuilder.items(
            preserving: snapshot.plannedTreatments,
            from: treatmentEntries,
            including: entry.id
        )

        isMutatingWork = true
        Task { @MainActor in
            defer { isMutatingWork = false }
            guard isPresentingCurrentHerd else { return }

            do {
                try await repository.updateSessionTreatments(
                    id: snapshot.sessionID,
                    plannedTreatments: updatedItems,
                    expectedTreatments: snapshot.plannedTreatments
                )
                guard isPresentingCurrentHerd else { return }
                if treatmentEntries.indices.contains(index) {
                    treatmentEntries[index].name = trimmedName
                    treatmentEntries[index].isPlanned = true
                }
                viewModel.load()
            } catch {
                guard isPresentingCurrentHerd else { return }
                errorMessage = UserVisibleErrorMessage.make(error)
                showingError = true
            }
        }
    }

    func saveSessionVaccinations() {
        guard isPresentingCurrentHerd, let snapshot else { return }
        let name = sessionVaccinationName.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = snapshot.plannedTreatments
        guard !name.isEmpty, !items.isEmpty else { return }

        do {
            _ = try vaccinationRepository.createTemplate(
                name: name,
                items: items
            )
            savedVaccinationName = name
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
        }
    }

    func defaultSessionVaccinationName(_ snapshot: WorkingQueueItemEditorSnapshot) -> String {
        let date = snapshot.sessionDate.formatted(
            .dateTime.year().month(.abbreviated).day()
        )
        let sourceName = sourcePastureReference?.name
            ?? snapshot.sessionSourcePastureName
            ?? "Working Session"
        return "\(sourceName) \(date)"
    }

    var estimatedDaysBinding: Binding<String> {
        Binding(
            get: { estimatedDaysText },
            set: { newValue in
                estimatedDaysText = newValue
                recalculateDueDate(estimatedDaysText: newValue)
            }
        )
    }

    func recalculateDueDate(estimatedDaysText: String) {
        guard allowsEditing,
              pregnancyResult == .pregnant,
              let snapshot,
              let estimatedDays = Int(
                estimatedDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
              ) else {
            return
        }

        let workDate = WorkingAnimalWorkTimestamp.resolve(
            existingCompletedAt: snapshot.completedAt,
            now: .now
        )
        if let calculatedDate = WorkingPregnancyDueDateCalculator.calculate(
            estimatedDaysPregnant: estimatedDays,
            workDate: workDate
        ) {
            dueDate = calculatedDate
            automaticallyCalculatedDueDate = calculatedDate
        }
    }

    func saveWork() {
        guard allowsEditing, revalidateWorkSnapshot(),
              !destinationSelectionRequiresReview,
              let snapshot else {
            return
        }

        let destinationPastureIDForSave: UUID?
        if let selectedDestinationPastureID {
            destinationPastureIDForSave = selectedDestinationPastureID
        } else {
            guard ensureSourcePastureReferenceForSave(sessionID: snapshot.sessionID),
                  let sourcePastureReference,
                  WorkingQueueEditorIdentity.canUseSourcePasture(sourcePastureReference) else {
                return
            }
            destinationPastureIDForSave = WorkingQueueEditorIdentity.destinationPastureIDForSave(
                selectedDestinationPastureID: nil,
                sourcePasture: sourcePastureReference
            )
        }

        let workDate = WorkingAnimalWorkTimestamp.resolve(
            existingCompletedAt: snapshot.completedAt,
            now: .now
        )

        let estimatedDaysPregnant = Int(
            estimatedDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let pregnancyInput: WorkingPregnancyCheckInput?
        if showsPregnancySection,
           recordPregnancyCheck,
           pregnancyResult == .open || pregnancyResult == .pregnant {
            let savedDueDate: Date?
            if pregnancyResult == .pregnant {
                savedDueDate = WorkingPregnancyDueDateCalculator.resolveForSave(
                    displayedDueDate: dueDate,
                    automaticallyCalculatedDueDate: automaticallyCalculatedDueDate,
                    estimatedDaysPregnant: estimatedDaysPregnant,
                    workDate: workDate
                )
            } else {
                savedDueDate = nil
            }

            pregnancyInput = WorkingPregnancyCheckInput(
                date: workDate,
                result: pregnancyResult,
                estimatedDaysPregnant: estimatedDaysPregnant,
                dueDate: savedDueDate,
                sireAnimalID: selectedSire?.id
            )
        } else {
            pregnancyInput = nil
        }

        let treatmentInputs = treatmentEntries.compactMap { entry -> WorkingTreatmentEntryInput? in
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            guard entry.isPlanned || entry.given else { return nil }
            return WorkingTreatmentEntryInput(
                date: workDate,
                treatmentItemID: entry.id,
                itemName: name,
                given: entry.given,
                dose: entry.dose
            )
        }

        let input = WorkingSessionAnimalEditInput(
            status: .done,
            completedAt: workDate,
            destinationPastureID: destinationPastureIDForSave,
            treatmentEntries: treatmentInputs,
            pregnancyCheck: pregnancyInput,
            castrationPerformed: isMale
                ? castrationPerformed
                : snapshot.castrationPerformedInSession,
            observationNotes: observationNotes
        )

        isMutatingWork = true
        Task { @MainActor in
            defer { isMutatingWork = false }
            guard isPresentingCurrentHerd else { return }

            do {
                try await repository.saveEdits(
                    forQueueItemID: snapshot.id,
                    inSessionID: snapshot.sessionID,
                    input: input,
                    expected: snapshot
                )
                guard isPresentingCurrentHerd else { return }
                dismiss()
            } catch {
                guard isPresentingCurrentHerd else { return }
                errorMessage = UserVisibleErrorMessage.make(error)
                showingError = true
            }
        }
    }

    private func ensureSourcePastureReferenceForSave(sessionID: UUID) -> Bool {
        if let sourcePastureReference {
            guard WorkingQueueEditorIdentity.canUseSourcePasture(sourcePastureReference) else {
                requireExplicitDestinationAfterUnavailableSource()
                return false
            }
            return true
        }

        do {
            guard let session = try workingDependencies.sessionDetailRepository.fetchSessionDetail(
                id: sessionID
            ) else {
                errorMessage = "This working session is no longer available."
                showingError = true
                return false
            }

            let refreshedReference = WorkingQueueEditorSourcePastureReference(session: session)
            sourcePastureReference = refreshedReference
            destinationSelectionRequiresReview = true

            if WorkingQueueEditorIdentity.canUseSourcePasture(refreshedReference) {
                errorMessage = "The source pasture could not be verified when this editor opened. Confirm the current source pasture or choose another pasture before saving."
            } else {
                errorMessage = "The source pasture is no longer available. Choose another pasture before saving."
            }
            showingError = true
            return false
        } catch {
            errorMessage = "The source pasture could not be verified. Try saving again after the session refreshes."
            showingError = true
            return false
        }
    }

    private func requireExplicitDestinationAfterUnavailableSource() {
        selectedDestinationPastureID = nil
        destinationSelectionRequiresReview = true
        errorMessage = "The source pasture is no longer available. Choose another pasture before saving."
        showingError = true
    }

    func deleteWorkData() {
        guard allowsEditing, revalidateWorkSnapshot(), let snapshot else { return }

        isMutatingWork = true
        Task { @MainActor in
            defer { isMutatingWork = false }
            guard isPresentingCurrentHerd else { return }

            do {
                try await repository.deleteWorkData(
                    forQueueItemID: snapshot.id,
                    inSessionID: snapshot.sessionID,
                    expected: snapshot
                )
                guard isPresentingCurrentHerd else { return }
                dismiss()
            } catch {
                guard isPresentingCurrentHerd else { return }
                errorMessage = UserVisibleErrorMessage.make(error)
                showingError = true
            }
        }
    }
}

struct WorkingAnimalTreatmentEntry: Identifiable {
    let id: UUID
    var name: String
    var given: Bool
    var dose: WorkingTreatmentDose
    var isPlanned: Bool
}

enum WorkingSessionTreatmentPlanBuilder {
    static func items(
        preserving existingItems: [WorkingTreatmentPlanItem],
        from entries: [WorkingAnimalTreatmentEntry],
        including entryID: UUID
    ) -> [WorkingTreatmentPlanItem] {
        let existingIDs = Set(existingItems.map(\.id))
        let locallyPromotedItems = entries.compactMap { entry -> WorkingTreatmentPlanItem? in
            guard entry.isPlanned || entry.id == entryID else { return nil }
            guard !existingIDs.contains(entry.id) else { return nil }

            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }

            return WorkingTreatmentPlanItem(
                id: entry.id,
                name: name,
                suggestedDose: entry.dose
            )
        }

        return existingItems + locallyPromotedItems
    }
}

struct WorkingPregnancyDueDateFormState: Equatable {
    let estimatedDaysText: String
    let dueDate: Date
    let automaticallyCalculatedDueDate: Date?

    static func seeded(
        estimatedDaysPregnant: Int?,
        savedDueDate: Date?,
        fallbackDate: Date
    ) -> Self {
        Self(
            estimatedDaysText: estimatedDaysPregnant.map(String.init) ?? "",
            dueDate: savedDueDate ?? fallbackDate,
            automaticallyCalculatedDueDate: nil
        )
    }
}

enum WorkingPregnancyDueDateCalculator {
    static func calculate(
        estimatedDaysPregnant: Int,
        workDate: Date,
        calendar: Calendar = .current
    ) -> Date? {
        let remainingDays = max(
            0,
            WorkingConstants.gestationDays - estimatedDaysPregnant
        )
        return calendar.date(
            byAdding: .day,
            value: remainingDays,
            to: workDate
        )
    }

    static func resolveForSave(
        displayedDueDate: Date,
        automaticallyCalculatedDueDate: Date?,
        estimatedDaysPregnant: Int?,
        workDate: Date,
        calendar: Calendar = .current
    ) -> Date {
        guard
            let automaticallyCalculatedDueDate,
            displayedDueDate == automaticallyCalculatedDueDate,
            let estimatedDaysPregnant,
            let recalculatedDate = calculate(
                estimatedDaysPregnant: estimatedDaysPregnant,
                workDate: workDate,
                calendar: calendar
            )
        else {
            return displayedDueDate
        }

        return recalculatedDate
    }
}

enum WorkingAnimalWorkTimestamp {
    static func resolve(existingCompletedAt: Date?, now: Date) -> Date {
        existingCompletedAt ?? now
    }
}
