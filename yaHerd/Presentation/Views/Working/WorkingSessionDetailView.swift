//
//  WorkingSessionDetailView.swift
//  yaHerd
//

import SwiftUI

struct WorkingSessionDetailView: View {
    @Environment(\.workingSessionFeatureDependencies) private var workingDependencies
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @EnvironmentObject private var tagColorLibrary: TagColorLibraryStore

    private var repository: any WorkingSessionDetailRepository {
        workingDependencies.sessionDetailRepository
    }

    @StateObject private var viewModel: WorkingSessionDetailViewModel
    @State private var animalFilter: WorkingSessionAnimalFilter = .remaining
    @State private var searchText = ""
    @State private var showingAddAnimals = false
    @State private var showingEditTreatments = false
    @State private var showingFinish = false
    @State private var showingReopenConfirmation = false
    @State private var reopenReview: WorkingSessionLifecycleReview?
    @State private var showingError = false
    @State private var isMutatingSession = false
    @State private var originatingHerdID: UUID?
    @State private var originatingHerdSelectionRevision: UInt64?

    init(sessionID: UUID) {
        _viewModel = StateObject(
            wrappedValue: WorkingSessionDetailViewModel(
                sessionID: sessionID,
                repository: EmptyWorkingRepository()
            )
        )
    }

    private var isViewingOriginatingHerd: Bool {
        guard let originatingHerdID, let originatingHerdSelectionRevision else {
            return false
        }
        return herdSelection.currentHerdID == originatingHerdID
            && herdSelection.selectionRevision == originatingHerdSelectionRevision
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredItems: [WorkingQueueItemSnapshot] {
        guard let session = viewModel.session else { return [] }

        let statusFiltered = session.queueItems.filter { item in
            animalFilter.includes(item.status)
        }
        return searchItems(statusFiltered.sorted(by: animalSortOrder))
    }

    private var completedReviewItems: [WorkingQueueItemSnapshot] {
        guard let session = viewModel.session else { return [] }
        return searchItems(session.queueItems.sorted(by: animalSortOrder))
    }

    var body: some View {
        Group {
            if originatingHerdSelectionRevision != nil && !isViewingOriginatingHerd {
                ContentUnavailableView(
                    "Working Session Unavailable",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("The selected Herd changed. Reopen the session to continue.")
                )
            } else if let session = viewModel.session {
                sessionContent(session)
            } else if let loadError = viewModel.errorMessage {
                ContentUnavailableView {
                    Label("Unable to Load Session", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Try Again") { reload() }
                }
            } else if viewModel.hasLoaded {
                ContentUnavailableView(
                    "Session Not Found",
                    systemImage: "wrench.and.screwdriver",
                    description: Text("This working session may have been deleted.")
                )
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(isViewingOriginatingHerd ? (viewModel.session?.sourcePastureName ?? "Working Session") : "Working Session")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isMutatingSession)
        .interactiveDismissDisabled(isMutatingSession)
        .navigationSubtitle(navigationSubtitle)
        .toolbar {
            if isViewingOriginatingHerd, let session = viewModel.session {
                sessionToolbar(session)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isViewingOriginatingHerd, viewModel.session?.status == .active {
                Color.clear
                    .frame(height: 104)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isViewingOriginatingHerd,
               let session = viewModel.session,
               session.status == .active,
               herdAuthorization.canMutate,
               !isMutatingSession {
                WorkingSessionFloatingActionMenu(
                    canAddAnimals: session.isSourcePastureAvailable && session.sourcePastureID != nil,
                    onAddAnimals: { showingAddAnimals = true },
                    onEditTreatments: { showingEditTreatments = true }
                )
                .padding(.trailing, 24)
                .padding(.bottom, 12)
            }
        }
        .task {
            if originatingHerdSelectionRevision == nil {
                originatingHerdID = herdSelection.currentHerdID
                originatingHerdSelectionRevision = herdSelection.selectionRevision
            }
            guard isViewingOriginatingHerd else { return }

            viewModel.configure(repository: repository)
            await viewModel.observe(
                mutationStream: workingDependencies.mutationStream,
                mayContinue: { isViewingOriginatingHerd },
                didLoad: resetFilterForCompletedSession
            )
        }
        .sheet(isPresented: $showingAddAnimals, onDismiss: reload) {
            if isViewingOriginatingHerd, let session = viewModel.session {
                WorkingCollectAnimalsView(sessionID: session.id)
            }
        }
        .sheet(isPresented: $showingEditTreatments, onDismiss: reload) {
            if isViewingOriginatingHerd, let session = viewModel.session {
                WorkingSessionTreatmentEditorView(session: session)
            }
        }
        .sheet(isPresented: $showingFinish, onDismiss: reload) {
            if isViewingOriginatingHerd,
               let session = viewModel.session,
               let originatingHerdID,
               let originatingHerdSelectionRevision {
                WorkingFinishSessionView(
                    sessionID: session.id,
                    originatingHerdID: originatingHerdID,
                    originatingSelectionRevision: originatingHerdSelectionRevision
                )
            }
        }
        .confirmationDialog(
            "Reopen Working Session?",
            isPresented: $showingReopenConfirmation,
            titleVisibility: .visible,
            presenting: reopenReview
        ) { review in
            Button("Reopen Session") {
                reopenSession(review)
            }
            .disabled(!herdAuthorization.canMutate || isMutatingSession || !isViewingOriginatingHerd)
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The session will become editable again. Animals remain in their current pastures and are not automatically returned to the working pen.")
        }
        .alert("Can’t Update Session", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "Unknown error")
        }
        .onChange(of: viewModel.errorMessage) { _, newValue in
            // Initial read failures have an inline retry. Mutation errors
            // and refresh failures with an existing snapshot retain the alert.
            if newValue != nil && isViewingOriginatingHerd && viewModel.session != nil {
                showingError = true
            }
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            guard !isViewingOriginatingHerd else { return }
            showingAddAnimals = false
            showingEditTreatments = false
            showingFinish = false
            showingReopenConfirmation = false
            reopenReview = nil
            showingError = false
            searchText = ""
        }
    }

    private var navigationSubtitle: String {
        guard isViewingOriginatingHerd,
              let session = viewModel.session else { return "" }
        let dateText = session.date.formatted(date: .abbreviated, time: .omitted)
        switch session.status {
        case .active:
            return dateText
        case .finished:
            return "Completed • \(dateText)"
        case .cancelled:
            return "Cancelled • \(dateText)"
        }
    }

    @ViewBuilder
    private func sessionContent(_ session: WorkingSessionDetailSnapshot) -> some View {
        if session.status == .active {
            activeSessionContent(session)
        } else {
            completedReviewContent(session)
        }
    }

    private func activeSessionContent(_ session: WorkingSessionDetailSnapshot) -> some View {
        List {
            Section {
                WorkingSessionProgressHeader(session: session)
            }

            Section {
                WorkingSessionAnimalFilterRow(
                    selectedFilter: $animalFilter,
                    visibleCount: filteredItems.count,
                    totalCount: session.queueItems.count,
                    hasSearchText: !trimmedSearchText.isEmpty,
                    onReset: resetAnimalFilters
                )

                if filteredItems.isEmpty {
                    emptyAnimalsView(session)
                } else {
                    ForEach(filteredItems) { item in
                        NavigationLink {
                            WorkingSessionAnimalWorkView(
                                sessionID: session.id,
                                queueItemID: item.id
                            )
                            .onDisappear {
                                reload()
                            }
                        } label: {
                            WorkingSessionAnimalRow(item: item)
                        }
                        .disabled(isMutatingSession)
                    }
                }
            } header: {
                Text(trimmedSearchText.isEmpty ? "Animals" : "Search Results")
            } footer: {
                if trimmedSearchText.isEmpty && !session.queueItems.isEmpty {
                    Text("Remaining animals are shown by default. Select an animal to record or edit its work.")
                }
            }
        }
        .refreshable {
            reload()
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Search session animals"
        )
    }

    private func completedReviewContent(_ session: WorkingSessionDetailSnapshot) -> some View {
        List {
            Section {
                WorkingSessionCompletedReviewHeader(session: session)
            }

            completedTreatmentSection(session)
            completedDestinationSection(session)

            Section {
                if completedReviewItems.isEmpty {
                    ContentUnavailableView(
                        trimmedSearchText.isEmpty ? "No Animals" : "No Matching Animals",
                        systemImage: trimmedSearchText.isEmpty ? "tag" : "magnifyingglass",
                        description: Text(
                            trimmedSearchText.isEmpty
                                ? "This session does not contain any animals."
                                : "No completed-session animals match the current search."
                        )
                    )
                } else {
                    ForEach(completedReviewItems) { item in
                        NavigationLink {
                            WorkingSessionAnimalWorkView(
                                sessionID: session.id,
                                queueItemID: item.id
                            )
                            .onDisappear {
                                reload()
                            }
                        } label: {
                            WorkingSessionAnimalRow(
                                item: item,
                                showsDestination: true
                            )
                        }
                        .disabled(isMutatingSession)
                    }
                }
            } header: {
                Text(trimmedSearchText.isEmpty ? "Animal Results" : "Search Results")
            } footer: {
                Text("Completed sessions are read-only. Reopen the session to change animal work, tags, or destinations.")
            }
        }
        .refreshable {
            reload()
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Search completed session"
        )
    }

    @ViewBuilder
    private func completedTreatmentSection(_ session: WorkingSessionDetailSnapshot) -> some View {
        Section {
            if session.plannedTreatments.isEmpty {
                Text("No planned treatments")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(session.plannedTreatments) { treatment in
                    LabeledContent(treatment.name) {
                        Text(
                            treatment.suggestedDose.isEmpty
                                ? "Variable"
                                : treatment.suggestedDose.formattedDescription
                        )
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Treatment Plan")
        }
    }

    private func completedDestinationSection(_ session: WorkingSessionDetailSnapshot) -> some View {
        let grouped = Dictionary(grouping: session.queueItems) { item in
            item.destinationPastureName
                ?? session.sourcePastureName
                ?? "No Pasture"
        }

        return Section {
            ForEach(grouped.keys.sorted(), id: \.self) { pastureName in
                LabeledContent(pastureName) {
                    Text("\(grouped[pastureName]?.count ?? 0)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Returned To")
        }
    }

    @ViewBuilder
    private func emptyAnimalsView(_ session: WorkingSessionDetailSnapshot) -> some View {
        if session.queueItems.isEmpty {
            ContentUnavailableView(
                "No Animals",
                systemImage: "tag",
                description: Text("Add animals to this working session to begin recording work.")
            )

            if herdAuthorization.canMutate {
                Button {
                    showingAddAnimals = true
                } label: {
                    Label("Add Animals", systemImage: "tag.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .buttonStyle(.bordered)
                .disabled(!session.isSourcePastureAvailable)
            }
        } else {
            ContentUnavailableView(
                emptyFilterTitle,
                systemImage: trimmedSearchText.isEmpty ? animalFilter.systemImage : "magnifyingglass",
                description: Text(emptyFilterDescription)
            )

            Button {
                resetAnimalFilters()
            } label: {
                Label("Show All Animals", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .buttonStyle(.bordered)
        }
    }

    private var emptyFilterTitle: String {
        if !trimmedSearchText.isEmpty { return "No Matching Animals" }
        switch animalFilter {
        case .remaining:
            return "No Remaining Animals"
        case .all:
            return "No Animals"
        case .completed:
            return "No Completed Animals"
        }
    }

    private var emptyFilterDescription: String {
        if !trimmedSearchText.isEmpty {
            return "No session animals match the current search and filter."
        }
        switch animalFilter {
        case .remaining:
            return "Every animal in this session has been worked."
        case .all:
            return "This session does not contain any animals."
        case .completed:
            return "No animals have been marked worked yet."
        }
    }

    @ToolbarContentBuilder
    private func sessionToolbar(_ session: WorkingSessionDetailSnapshot) -> some ToolbarContent {
        if session.status == .finished {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard isViewingOriginatingHerd, let originatingHerdID,
                          let review = viewModel.prepareReopen(expected: session, herdID: originatingHerdID) else { return }
                    reopenReview = review
                    showingReopenConfirmation = true
                } label: {
                    Label("Reopen Session", systemImage: "lock.open")
                }
                .disabled(!herdAuthorization.canMutate || isMutatingSession || !isViewingOriginatingHerd)
            }
        }

        if session.status == .active {
            ToolbarItem(placement: .confirmationAction) {
                ToolbarSaveButton(accessibilityLabel: "Review") {
                    showingFinish = true
                }
                .disabled(session.queueItems.isEmpty || isMutatingSession || !isViewingOriginatingHerd)
            }
        }
    }

    private func searchItems(
        _ items: [WorkingQueueItemSnapshot]
    ) -> [WorkingQueueItemSnapshot] {
        guard !trimmedSearchText.isEmpty else { return items }

        return items.filter { item in
            guard let tagNumber = item.animalDisplayTagNumber else { return false }
            let formattedTag = tagColorLibrary.formattedTag(
                tagNumber: tagNumber,
                colorID: item.animalDisplayTagColorID
            )
            return tagNumber.localizedCaseInsensitiveContains(trimmedSearchText)
                || formattedTag.localizedCaseInsensitiveContains(trimmedSearchText)
                || item.animalSex.label.localizedCaseInsensitiveContains(trimmedSearchText)
                || (item.destinationPastureName?.localizedCaseInsensitiveContains(trimmedSearchText) ?? false)
        }
    }

    private func animalSortOrder(
        _ left: WorkingQueueItemSnapshot,
        _ right: WorkingQueueItemSnapshot
    ) -> Bool {
        let leftTag = left.animalDisplayTagNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rightTag = right.animalDisplayTagNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if leftTag.isEmpty != rightTag.isEmpty {
            return !leftTag.isEmpty
        }

        let comparison = leftTag.localizedStandardCompare(rightTag)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }

        return left.id.uuidString < right.id.uuidString
    }

    private func resetAnimalFilters() {
        animalFilter = .all
        searchText = ""
    }

    private func reopenSession(_ review: WorkingSessionLifecycleReview) {
        guard !isMutatingSession,
              isViewingOriginatingHerd,
              let originatingHerdID,
              let originatingHerdSelectionRevision else { return }
        isMutatingSession = true

        Task { @MainActor in
            defer { isMutatingSession = false }
            let reopened = await viewModel.reopenSession(
                expected: review,
                originatingHerdID: originatingHerdID,
                currentHerdSelection: herdSelection,
                selectionIsUnchanged: { isViewingOriginatingHerd }
            )
            guard reopened,
                  !Task.isCancelled,
                  herdSelection.currentHerdID == originatingHerdID,
                  herdSelection.selectionRevision == originatingHerdSelectionRevision else { return }
            animalFilter = .all
            searchText = ""
        }
    }

    private func resetFilterForCompletedSession() {
        if viewModel.session?.status != .active {
            animalFilter = .all
        }
    }

    private func reload() {
        guard isViewingOriginatingHerd else { return }
        viewModel.load()
        resetFilterForCompletedSession()
    }
}

private struct WorkingSessionFloatingActionMenu: View {
    let canAddAnimals: Bool
    let onAddAnimals: () -> Void
    let onEditTreatments: () -> Void

    var body: some View {
        Menu {
            Button("Add Animals", image: ImageResource(name: "Cow", bundle: .main)) {
                onAddAnimals()
            }
            .disabled(!canAddAnimals)

            Button {
                onEditTreatments()
            } label: {
                Label("Edit Treatments", systemImage: "syringe")
            }
        } label: {
            FloatingAddButtonLabel()
        }
        .accessibilityLabel("Quick actions")
    }
}
