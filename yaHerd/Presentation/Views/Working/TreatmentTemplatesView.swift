//
//  TreatmentTemplatesView.swift
//  yaHerd
//

import SwiftUI

struct TreatmentTemplatesView: View {
    @Environment(\.workingSessionFeatureDependencies) private var workingDependencies
    private var repository: any WorkingTreatmentTemplatesRepository {
        workingDependencies.treatmentTemplatesRepository
    }
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @StateObject private var viewModel = WorkingTreatmentTemplatesViewModel(
        repository: EmptyWorkingRepository()
    )

    @State private var showingAdd = false
    @State private var pendingAddHerdIdentity: WorkingQueueEditorHerdIdentity?
    @State private var herdIdentity: WorkingQueueEditorHerdIdentity?
    @State private var errorMessage: String?
    @State private var showingError = false

    private var visibleTemplates: [WorkingTreatmentTemplateSummary] {
        viewModel.visibleTemplates(identity: herdIdentity, selection: herdSelection)
    }

    var body: some View {
        List {
            if herdIdentity?.isCurrent(in: herdSelection) != true {
                ContentUnavailableView(
                    "Select a Herd",
                    systemImage: "square.stack.3d.up",
                    description: Text("Choose a Herd to see its treatment sets.")
                )
            } else if let readError = viewModel.errorMessage {
                ContentUnavailableView(
                    "Treatment Sets Unavailable",
                    systemImage: "arrow.clockwise",
                    description: Text(readError)
                )
                Button {
                    guard herdIdentity?.isCurrent(in: herdSelection) == true else { return }
                    viewModel.load()
                } label: {
                    Label("Retry Loading Treatment Sets", systemImage: "arrow.clockwise")
                }
            } else if !viewModel.hasLoaded {
                ProgressView("Loading treatment sets…")
            } else if visibleTemplates.isEmpty {
                ContentUnavailableView(
                    "No Treatments",
                    systemImage: "syringe",
                    description: Text("Save commonly used treatment sets for future working sessions.")
                )
            } else if let originatingHerdIdentity = herdIdentity,
                      originatingHerdIdentity.isCurrent(in: herdSelection) {
                ForEach(visibleTemplates) { template in
                    NavigationLink {
                        TreatmentTemplateDetailView(
                            templateID: template.id,
                            originatingHerdIdentity: originatingHerdIdentity
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(template.name)
                                .font(.headline)
                            Text(template.treatmentCount == 1 ? "1 item" : "\(template.treatmentCount) items")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .deleteDisabled(
                        !herdAuthorization.canDelete ||
                        herdIdentity?.isCurrent(in: herdSelection) != true
                    )
                }
                .onDelete(perform: delete)
            }
        }
        .navigationTitle("Treatments")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    guard herdAuthorization.canInsert,
                          let identity = herdIdentity, identity.isCurrent(in: herdSelection) else { return }
                    pendingAddHerdIdentity = identity
                    showingAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabledWhenDataReadOnly()
                .disabled(
                    herdIdentity?.isCurrent(in: herdSelection) != true
                    || !viewModel.hasLoaded
                    || viewModel.errorMessage != nil
                )
            }
        }
        .task(id: herdSelection.selectionRevision) {
            // The list may remain mounted while the selected Herd changes.
            // Never retain A's rows while loading B's template inventory.
            viewModel.clear()
            herdIdentity = WorkingQueueEditorHerdIdentity(selection: herdSelection)
            guard herdIdentity?.isCurrent(in: herdSelection) == true else { return }
            viewModel.configure(repository: repository)
            viewModel.load()
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            showingAdd = false
            pendingAddHerdIdentity = nil
            errorMessage = nil
            showingError = false
        }
        .onChange(of: workingDependencies.mutationStream.workingSessionRevision) { _, _ in
            guard herdIdentity?.isCurrent(in: herdSelection) == true else { return }
            viewModel.load()
        }
        .onChange(of: showingAdd) { _, isPresented in
            guard !isPresented else { return }
            pendingAddHerdIdentity = nil
            if herdIdentity?.isCurrent(in: herdSelection) == true {
                viewModel.load()
            }
        }
        .alert("Can’t Save", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(isPresented: $showingAdd) {
            TreatmentTemplateAddView(originatingHerdIdentity: pendingAddHerdIdentity)
        }
    }

    private func delete(at offsets: IndexSet) {
        guard herdAuthorization.canDelete,
              herdIdentity?.isCurrent(in: herdSelection) == true,
              viewModel.hasLoaded,
              viewModel.errorMessage == nil else { return }
        do {
            guard try WorkingTreatmentTemplateHerdAction.performIfCurrent(
                identity: herdIdentity,
                selection: herdSelection,
                { try repository.deleteTemplates(ids: offsets.map { visibleTemplates[$0].id }) }
            ) != nil else { return }
            viewModel.load()
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
        }
    }
}

private struct TreatmentTemplateAddView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(\.workingSessionFeatureDependencies) private var workingDependencies
    private var repository: any WorkingTreatmentTemplateCreating {
        workingDependencies.treatmentTemplateCreator
    }

    @State private var name = ""
    @State private var herdIdentity: WorkingQueueEditorHerdIdentity?
    @State private var plannedTreatments: [WorkingTreatmentPlanItem] = [
        WorkingTreatmentPlanItem(name: "")
    ]
    @State private var errorMessage: String?
    @State private var showingError = false

    init(originatingHerdIdentity: WorkingQueueEditorHerdIdentity?) {
        _herdIdentity = State(initialValue: originatingHerdIdentity)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Treatment set name", text: $name)
                }

                Section("Treatments") {
                    ForEach($plannedTreatments) { $treatment in
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("Vaccination, medication, or treatment", text: $treatment.name)
                            WorkingTreatmentDoseEditor(dose: $treatment.suggestedDose)
                        }
                    }
                    .onDelete { plannedTreatments.remove(atOffsets: $0) }

                    Button {
                        plannedTreatments.append(WorkingTreatmentPlanItem(name: ""))
                    } label: {
                        Label("Add Treatment", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("New Treatment Set")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    ToolbarSaveButton { save() }
                        .disabled(herdIdentity?.isCurrent(in: herdSelection) != true)
                }
                ToolbarItem(placement: .cancellationAction) {
                    ToolbarCancelButton { dismiss() }
                }
            }
            .alert("Can’t Save", isPresented: $showingError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            dismiss()
        }
    }

    private func save() {
        guard herdAuthorization.canInsert else {
            errorMessage = herdAuthorization.writeRestrictionMessage
            showingError = true
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let cleanedTreatments = plannedTreatments
            .map {
                WorkingTreatmentPlanItem(
                    id: $0.id,
                    name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    suggestedDose: $0.suggestedDose
                )
            }
            .filter { !$0.name.isEmpty }
        guard !cleanedTreatments.isEmpty else { return }

        do {
            guard try WorkingTreatmentTemplateHerdAction.performIfCurrent(
                identity: herdIdentity,
                selection: herdSelection,
                { try repository.createTemplate(name: trimmedName, items: cleanedTreatments) }
            ) != nil else { return }
            dismiss()
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
        }
    }
}

private struct TreatmentTemplateDetailView: View {
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(\.workingSessionFeatureDependencies) private var workingDependencies
    private var repository: any WorkingTreatmentTemplateEditorRepository {
        workingDependencies.treatmentTemplateEditorRepository
    }
    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: WorkingTreatmentTemplateDetailViewModel

    @State private var nameDraft = ""
    @State private var baseline: WorkingTreatmentTemplateDetailSnapshot?
    @State private var herdIdentity: WorkingQueueEditorHerdIdentity?
    @State private var plannedTreatments: [WorkingTreatmentPlanItem] = []
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var showingDiscardConfirmation = false

    init(templateID: UUID, originatingHerdIdentity: WorkingQueueEditorHerdIdentity) {
        _herdIdentity = State(initialValue: originatingHerdIdentity)
        _viewModel = StateObject(
            wrappedValue: WorkingTreatmentTemplateDetailViewModel(
                templateID: templateID,
                repository: EmptyWorkingRepository()
            )
        )
    }

    private var hasUnsavedChanges: Bool {
        guard let baseline else { return false }
        return nameDraft != baseline.name || plannedTreatments != baseline.plannedTreatments
    }

    var body: some View {
        Group {
            if herdIdentity?.isCurrent(in: herdSelection) != true {
                ContentUnavailableView(
                    "Herd Changed",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("Reopen this treatment set from the selected Herd.")
                )
            } else if let readError = viewModel.errorMessage {
                ContentUnavailableView(
                    "Treatment Set Unavailable",
                    systemImage: "arrow.clockwise",
                    description: Text(readError)
                )
                Button("Retry Loading Treatment Set") { refreshTemplate() }
            } else if !viewModel.hasLoaded {
                ProgressView("Loading treatment set…")
            } else if viewModel.visibleTemplate(identity: herdIdentity, selection: herdSelection) == nil {
                ContentUnavailableView(
                    "Treatment Set Not Found",
                    systemImage: "exclamationmark.triangle",
                    description: Text("This treatment set is no longer available in the selected Herd.")
                )
            } else {
                Form {
                    Section("Name") {
                        TextField("Treatment set name", text: $nameDraft)
                            .disabled(!herdAuthorization.canUpdate)
                    }

                    Section("Treatments") {
                        if plannedTreatments.isEmpty {
                            Text("No treatments")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach($plannedTreatments) { $treatment in
                                VStack(alignment: .leading, spacing: 10) {
                                    TextField("Vaccination, medication, or treatment", text: $treatment.name)
                                    WorkingTreatmentDoseEditor(dose: $treatment.suggestedDose)
                                }
                                .disabled(!herdAuthorization.canUpdate)
                            }
                            .onDelete { plannedTreatments.remove(atOffsets: $0) }
                            .deleteDisabled(!herdAuthorization.canUpdate)
                        }

                        if herdAuthorization.canUpdate {
                            Button {
                                plannedTreatments.append(WorkingTreatmentPlanItem(name: ""))
                            } label: {
                                Label("Add Treatment", systemImage: "plus")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(nameDraft.isEmpty ? "Treatment Set" : nameDraft)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(hasUnsavedChanges)
        .toolbar {
            if hasUnsavedChanges {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingDiscardConfirmation = true
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                ToolbarSaveButton { save() }
                    .disabled(
                        herdIdentity?.isCurrent(in: herdSelection) != true
                        || viewModel.visibleTemplate(identity: herdIdentity, selection: herdSelection) == nil
                    )
            }
        }
        .confirmationDialog(
            "Discard changes?",
            isPresented: $showingDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Changes to this treatment set have not been saved.")
        }
        .task {
            guard herdIdentity?.isCurrent(in: herdSelection) == true else { return }
            viewModel.configure(repository: repository)
            refreshTemplate()
        }
        .onChange(of: workingDependencies.mutationStream.workingSessionRevision) { _, _ in
            refreshTemplate()
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            viewModel.clear()
            baseline = nil
            nameDraft = ""
            plannedTreatments = []
            showingDiscardConfirmation = false
            dismiss()
        }
        .alert("Can’t Save", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func refreshTemplate() {
        guard herdIdentity?.isCurrent(in: herdSelection) == true else { return }
        let preserveDraft = hasUnsavedChanges
        viewModel.load()
        if let template = viewModel.visibleTemplate(
            identity: herdIdentity,
            selection: herdSelection
        ) {
            if preserveDraft {
                if let baseline, baseline != template {
                    errorMessage = "This treatment set changed on another device. Your draft is retained; reopen the editor before saving."
                    showingError = true
                }
            } else {
                baseline = template
                nameDraft = template.name
                plannedTreatments = template.plannedTreatments
            }
        } else if !preserveDraft {
            baseline = nil
            nameDraft = ""
            plannedTreatments = []
        }
    }

    private func save() {
        guard herdAuthorization.canUpdate else {
            errorMessage = herdAuthorization.writeRestrictionMessage
            showingError = true
            return
        }
        guard let template = viewModel.visibleTemplate(
            identity: herdIdentity,
            selection: herdSelection
        ) else { return }
        guard let baseline else { return }
        do {
            guard try repository.fetchTemplateDetail(id: template.id) == baseline else {
                errorMessage = "This treatment set changed or was removed. Your draft is retained; reopen it before saving."
                showingError = true
                return
            }
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
            return
        }
        let trimmedName = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let cleanedTreatments = plannedTreatments
            .map {
                WorkingTreatmentPlanItem(
                    id: $0.id,
                    name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    suggestedDose: $0.suggestedDose
                )
            }
            .filter { !$0.name.isEmpty }
        guard !cleanedTreatments.isEmpty else { return }

        do {
            guard try WorkingTreatmentTemplateHerdAction.performIfCurrent(
                identity: herdIdentity,
                selection: herdSelection,
                {
                    try repository.updateTemplate(
                        id: template.id,
                        name: trimmedName,
                        items: cleanedTreatments,
                        expected: baseline
                    )
                }
            ) != nil else { return }
            dismiss()
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
            showingError = true
        }
    }
}


/// A detached template editor must not write into whichever Herd is active later.
/// The synchronous repository call cannot be interrupted by an actor reentrancy.
@MainActor
enum WorkingTreatmentTemplateHerdAction {
    static func performIfCurrent<Result>(
        identity: WorkingQueueEditorHerdIdentity?,
        selection: AppCurrentHerdSelection,
        _ action: () throws -> Result
    ) rethrows -> Result? {
        guard identity?.isCurrent(in: selection) == true else { return nil }
        return try action()
    }
}
