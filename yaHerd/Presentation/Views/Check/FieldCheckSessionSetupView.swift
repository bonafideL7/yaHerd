import SwiftUI

struct FieldCheckSessionSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(\.fieldCheckFeatureDependencies) private var fieldCheckDependencies
    private var setupRepository: any FieldCheckSessionSetupRepository { fieldCheckDependencies.sessionSetupRepository }
    private var pastureReferenceDataReader: any PastureReferenceDataReader { fieldCheckDependencies.pastureReferenceReader }
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController

    @State private var model = FieldCheckSessionSetupViewModel()
    @State private var selectedPastureID: UUID?
    @State private var startedAt: Date = .now
    @State private var notes = ""
    @State private var startedRoute: StartedFieldCheckRoute?
    @State private var isStartingSession = false
    @State private var hasAppliedSuggestedPasture = false

    private let suggestedPastureID: UUID?
    private let onSessionStarted: ((UUID) -> Void)?

    init(suggestedPastureID: UUID? = nil, onSessionStarted: ((UUID) -> Void)? = nil) {
        self.suggestedPastureID = suggestedPastureID
        self.onSessionStarted = onSessionStarted
        _selectedPastureID = State(initialValue: suggestedPastureID)
    }

    private var selectedPasture: PastureOption? {
        guard model.hasCurrentHerdData, let selectedPastureID else { return nil }
        return model.pastures.first { $0.id == selectedPastureID }
    }

    private var canStart: Bool {
        herdAuthorization.canMutate && selectedPasture != nil && !isStartingSession
    }

    private var startStatusText: String? {
        if isStartingSession {
            return "Starting check…"
        }

        if herdSelection.currentHerdID == nil {
            return "Select a Herd to start a check."
        }

        if let restriction = herdAuthorization.writeRestrictionMessage {
            return "\(restriction) New checks cannot be saved."
        }

        if model.pastureLoadErrorMessage != nil {
            return "Pastures couldn’t be loaded. Retry to continue."
        }

        if !model.hasCurrentHerdData {
            return "Loading pastures…"
        }

        if model.pastures.isEmpty {
            return "Add a pasture before starting a check."
        }

        if selectedPasture == nil {
            return "Select a pasture to start."
        }

        return nil
    }

    var body: some View {
        Form {
            startDetailsSection
            workflowPreviewSection
        }
        .disabled(isStartingSession)
        .navigationTitle("Start Pasture Check")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isStartingSession)
        .interactiveDismissDisabled(isStartingSession)
        .task(id: herdSelection.selectionRevision) {
            model.configure(selection: herdSelection)
            if !model.hasLoaded {
                loadPastures()
            }
        }
        .onChange(of: fieldCheckDependencies.mutationStream.fieldCheckRevision) { _, _ in
            loadPastures()
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            // The previous Herd's form state cannot become the new Herd's draft.
            model.configure(selection: herdSelection)
            selectedPastureID = nil
            notes = ""
            startedAt = .now
            startedRoute = nil
            // A suggested pasture belongs to the view's originating Herd.
            hasAppliedSuggestedPasture = true
        }
        .navigationDestination(item: $startedRoute) { route in
            FieldCheckSessionDetailView(sessionID: route.id)
        }
        .safeAreaInset(edge: .bottom) {
            FieldCheckStartBar(
                isEnabled: canStart,
                statusText: startStatusText,
                onStart: startSession
            )
        }
        .alert("Can’t Start Check", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "Unknown error")
        }
    }

    private var startDetailsSection: some View {
        Section {
            if herdSelection.currentHerdID == nil {
                ContentUnavailableView(
                    "Select a Herd",
                    systemImage: "square.stack.3d.up",
                    description: Text("Choose a Herd to start a pasture check.")
                )
            } else if let loadErrorMessage = model.pastureLoadErrorMessage {
                ContentUnavailableView(
                    "Pastures Unavailable",
                    systemImage: "arrow.clockwise",
                    description: Text(loadErrorMessage)
                )

                Button {
                    loadPastures()
                } label: {
                    Label("Retry Loading Pastures", systemImage: "arrow.clockwise")
                }
            } else if !model.hasCurrentHerdData {
                HStack {
                    ProgressView()
                    Text("Loading pastures…")
                        .foregroundStyle(.secondary)
                }
            } else if model.pastures.isEmpty {
                ContentUnavailableView(
                    "No Pastures",
                    systemImage: "map",
                    description: Text("Add a pasture before starting a pasture check.")
                )
            } else {
                LabeledContent("Pasture") {
                    Picker("Pasture", selection: $selectedPastureID) {
                        Text("Select").tag(Optional<UUID>.none)
                        ForEach(model.pastures) { pasture in
                            Text(pasture.name).tag(Optional(pasture.id))
                        }
                    }
                    .labelsHidden()
                }
            }

            LabeledContent("Started") {
                DatePicker(
                    "Started",
                    selection: $startedAt,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
            }

            TextField(
                "Opening notes",
                text: $notes,
                prompt: Text("Opening notes").foregroundColor(Color(.secondaryLabel)),
                axis: .vertical
            )
                .lineLimit(3...5)
        } header: {
            Text("Check Details")
        } footer: {
            Text("Start the check here, then verify the roster, count animals, record findings, and add notes in the check workflow.")
        }
    }

    private var workflowPreviewSection: some View {
        Section {
            FieldCheckSetupWorkflowRow(title: "Roster", value: "Verify animals by tag", systemImage: "tag")
            FieldCheckSetupWorkflowRow(title: "Count", value: "Use a fast count by type", systemImage: "plus.forwardslash.minus")
            FieldCheckSetupWorkflowRow(title: "Findings", value: "Record issues or missing animals", systemImage: "exclamationmark.bubble")
            FieldCheckSetupWorkflowRow(title: "Notes", value: "Add session notes", systemImage: "note.text")
        } header: {
            Text("After Start")
        } footer: {
            Text("The check opens directly into field-work mode after it is created.")
        }
    }

    private func loadPastures() {
        guard !isStartingSession,
              herdSelection.currentHerdID != nil,
              model.load(using: pastureReferenceDataReader),
              !hasAppliedSuggestedPasture else {
            return
        }

        hasAppliedSuggestedPasture = true
        if let suggestedPastureID,
           model.pastures.contains(where: { $0.id == suggestedPastureID }) {
            selectedPastureID = suggestedPastureID
        } else {
            selectedPastureID = nil
        }
    }

    private func startSession() {
        guard herdAuthorization.canMutate,
              !isStartingSession,
              let pastureID = selectedPasture?.id,
              let originatingHerdID = herdSelection.currentHerdID else {
            return
        }

        isStartingSession = true
        let sessionStartedAt = startedAt
        let openingNotes = notes
        let originatingSelectionRevision = herdSelection.selectionRevision

        Task { @MainActor in
            defer { isStartingSession = false }

            do {
                let sessionID = try await model.createSession(
                    pastureID: pastureID,
                    startedAt: sessionStartedAt,
                    notes: openingNotes,
                    originatingHerdID: originatingHerdID,
                    currentHerdSelection: herdSelection,
                    selectionIsUnchanged: {
                        herdSelection.selectionRevision == originatingSelectionRevision
                    },
                    using: setupRepository
                )
                guard let sessionID else { return }
                if let onSessionStarted {
                    dismiss()
                    onSessionStarted(sessionID)
                } else {
                    startedRoute = StartedFieldCheckRoute(id: sessionID)
                }
            } catch {
                guard !Task.isCancelled,
                      herdSelection.currentHerdID == originatingHerdID,
                      herdSelection.selectionRevision == originatingSelectionRevision else { return }
                model.errorMessage = UserVisibleErrorMessage.make(error)
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { newValue in
                if !newValue {
                    model.errorMessage = nil
                }
            }
        )
    }
}

private struct FieldCheckSetupWorkflowRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 24)

            Text(title)

            Spacer(minLength: 12)

            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct FieldCheckStartBar: View {
    let isEnabled: Bool
    let statusText: String?
    let onStart: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let statusText {
                Text(statusText)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Button(action: onStart) {
                Label("Start Check", systemImage: "checkmark.circle.fill")
                    .readableAccentForeground()
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!isEnabled)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(.bar)
    }
}

private struct StartedFieldCheckRoute: Identifiable, Hashable {
    let id: UUID
}
