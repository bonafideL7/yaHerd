//
//  AnimalListView.swift
//

import SwiftUI

#Preview {
    AnimalListView()
        .environment(AppNavigationState())
        .environment(AppCurrentHerdSelection())
        .preferredColorScheme(.dark)
}

struct AnimalListView: View {
    @EnvironmentObject private var tagColorLibrary: TagColorLibraryStore
    @Environment(\.animalFeatureDependencies) private var animalDependencies
    private var animalListRepository: any AnimalListRepository { animalDependencies.listRepository }
    private var pastureReferenceDataReader: any PastureReferenceDataReader { animalDependencies.pastureReferenceReader }
    private var sampleDataSeeder: (any SampleDataSeeding)? { animalDependencies.sampleDataSeeder }
    private var canOfferSampleData: Bool {
        herdAuthorization.canInsert && viewModel.hasLoaded && viewModel.items.isEmpty
            && viewModel.pastureOptions.isEmpty
            && eligibleSampleDataRevision == animalDependencies.mutationStream.animalRevision
    }

    // Include the mutation revision: standalone PastureGroup writes can leave
    // both visible arrays empty while changing the Herd's true eligibility.
    private var sampleDataAvailabilityKey: String {
        "\(viewModel.hasLoaded):\(viewModel.items.isEmpty):\(viewModel.pastureOptions.isEmpty):\(animalDependencies.mutationStream.animalRevision):\(herdAuthorization.canInsert)"
    }
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(ApplicationSettings.self) private var applicationSettings
    @Environment(AppNavigationState.self) private var navigation
    @Environment(AppCurrentHerdSelection.self) private var herdSelection

    private let viewModel: AnimalListViewModel
    @State private var isSeedingSampleData = false
    @State private var eligibleSampleDataRevision: UInt64?
    @State private var internalSearchText = ""
    @State private var sortOrder: AnimalSortOrder = .tagAscending
    @State private var showingFilters = false
    @State private var filter = AnimalFilter()
    @State private var showRemovedStatuses = false
    @State private var showArchivedRecords = false
    @State private var internalIsSearching = false
    @FocusState private var isSearchFieldFocused: Bool
    @State private var batchMode = false
    @State private var selectedAnimalIDs: Set<UUID> = []
    @State private var collapsedSectionIDs: Set<String> = []
    @State private var showingPasturePicker = false
    @State private var batchMoveOriginHerdID: UUID?
    @State private var batchMoveOriginRevision: UInt64?
    @State private var inlineEntry = AnimalInlineEntryViewModel()
    @State private var isShowingInlineBirthDatePicker = false
    @State private var activeInlineParentPicker: ParentPickerType?
    @State private var detailAnimalID: UUID?
    @State private var isShowingInlineDetail = false
    @State private var opensFullEditor = false
    private let externalSearchText: Binding<String>?
    private let externalIsSearching: Binding<Bool>?
    private let externalSortOrder: Binding<AnimalSortOrder>?
    private let externalFilter: Binding<AnimalFilter>?
    private let externalShowRemovedStatuses: Binding<Bool>?
    private let externalShowArchivedRecords: Binding<Bool>?
    private let externalShowingFilters: Binding<Bool>?
    private let showsSearchControls: Bool
    private let usesExternalSearchField: Bool
    private let hidesControlsUntilSearch: Bool
    private let usesShellBottomAccessory: Bool
    private let showsListActions: Bool
    private let onOpenAnimal: ((UUID) -> Void)?
    private let onEditAnimal: ((UUID) -> Void)?
    private let onOpenFieldChecks: () -> Void
    private let onOpenWorkSessions: () -> Void
    private let onOpenSettings: () -> Void

    init(
        viewModel: AnimalListViewModel = AnimalListViewModel(),
        searchText: Binding<String>? = nil,
        isSearching: Binding<Bool>? = nil,
        sortOrder: Binding<AnimalSortOrder>? = nil,
        filter: Binding<AnimalFilter>? = nil,
        showRemovedStatuses: Binding<Bool>? = nil,
        showArchivedRecords: Binding<Bool>? = nil,
        showingFilters: Binding<Bool>? = nil,
        usesExternalSearchField: Bool = false,
        hidesControlsUntilSearch: Bool = false,
        showsSearchControls: Bool = false,
        usesShellBottomAccessory: Bool = false,
        showsListActions: Bool = true,
        onOpenAnimal: ((UUID) -> Void)? = nil,
        onEditAnimal: ((UUID) -> Void)? = nil,
        onOpenFieldChecks: @escaping () -> Void = {},
        onOpenWorkSessions: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.externalSearchText = searchText
        self.externalIsSearching = isSearching
        self.externalSortOrder = sortOrder
        self.externalFilter = filter
        self.externalShowRemovedStatuses = showRemovedStatuses
        self.externalShowArchivedRecords = showArchivedRecords
        self.externalShowingFilters = showingFilters
        self.usesExternalSearchField = usesExternalSearchField
        self.hidesControlsUntilSearch = hidesControlsUntilSearch
        self.showsSearchControls = showsSearchControls
        self.usesShellBottomAccessory = usesShellBottomAccessory
        self.showsListActions = showsListActions
        self.onOpenAnimal = onOpenAnimal
        self.onEditAnimal = onEditAnimal
        self.onOpenFieldChecks = onOpenFieldChecks
        self.onOpenWorkSessions = onOpenWorkSessions
        self.onOpenSettings = onOpenSettings
    }

    private var searchTextBinding: Binding<String> {
        Binding {
            externalSearchText?.wrappedValue ?? internalSearchText
        } set: { newValue in
            if let externalSearchText {
                externalSearchText.wrappedValue = newValue
            } else {
                internalSearchText = newValue
            }
        }
    }

    private var isSearchingBinding: Binding<Bool> {
        Binding {
            externalIsSearching?.wrappedValue ?? internalIsSearching
        } set: { newValue in
            if let externalIsSearching {
                externalIsSearching.wrappedValue = newValue
            } else {
                internalIsSearching = newValue
            }
        }
    }

    private var sortOrderBinding: Binding<AnimalSortOrder> {
        Binding {
            externalSortOrder?.wrappedValue ?? sortOrder
        } set: { newValue in
            if let externalSortOrder {
                externalSortOrder.wrappedValue = newValue
            } else {
                sortOrder = newValue
            }
        }
    }

    private var filterBinding: Binding<AnimalFilter> {
        Binding {
            externalFilter?.wrappedValue ?? filter
        } set: { newValue in
            if let externalFilter {
                externalFilter.wrappedValue = newValue
            } else {
                filter = newValue
            }
        }
    }

    private var showRemovedStatusesBinding: Binding<Bool> {
        Binding {
            externalShowRemovedStatuses?.wrappedValue ?? showRemovedStatuses
        } set: { newValue in
            if let externalShowRemovedStatuses {
                externalShowRemovedStatuses.wrappedValue = newValue
            } else {
                showRemovedStatuses = newValue
            }
        }
    }

    private var showArchivedRecordsBinding: Binding<Bool> {
        Binding {
            externalShowArchivedRecords?.wrappedValue ?? showArchivedRecords
        } set: { newValue in
            if let externalShowArchivedRecords {
                externalShowArchivedRecords.wrappedValue = newValue
            } else {
                showArchivedRecords = newValue
            }
        }
    }

    private var showingFiltersBinding: Binding<Bool> {
        Binding {
            externalShowingFilters?.wrappedValue ?? showingFilters
        } set: { newValue in
            if let externalShowingFilters {
                externalShowingFilters.wrappedValue = newValue
            } else {
                showingFilters = newValue
            }
        }
    }

    private var searchTextValue: String {
        searchTextBinding.wrappedValue
    }

    private var isSearchModeActive: Bool {
        isSearchingBinding.wrappedValue
    }

    private var sortOrderValue: AnimalSortOrder {
        sortOrderBinding.wrappedValue
    }

    private var filterValue: AnimalFilter {
        filterBinding.wrappedValue
    }

    private var showRemovedStatusesValue: Bool {
        showRemovedStatusesBinding.wrappedValue
    }

    private var showArchivedRecordsValue: Bool {
        showArchivedRecordsBinding.wrappedValue
    }

    private var filtersAreActive: Bool {
        filterValue.isActive || showRemovedStatusesValue || showArchivedRecordsValue
    }

    private var repository: any AnimalListRepository { animalListRepository }

    private var filteredAndSortedAnimals: [AnimalSummary] {
        viewModel.filteredAndSortedAnimals
    }

    private var groupedAnimals: [AnimalSection] {
        viewModel.groupedAnimals
    }

    private var shouldUseSections: Bool {
        viewModel.shouldUseSections
    }

    private var currentSectionIDs: Set<String> {
        viewModel.currentSectionIDs
    }

    private var canCollapseSections: Bool {
        shouldUseSections && !groupedAnimals.isEmpty
    }

    private var emptyStateConfiguration: AnimalListEmptyStateConfiguration {
        viewModel.emptyStateConfiguration
    }

    private var hasHiddenOffHerdAnimals: Bool {
        viewModel.hasHiddenOffHerdAnimals
    }

    private var hasHiddenArchivedRecords: Bool {
        viewModel.hasHiddenArchivedRecords
    }

    private var inlineHelperText: String {
        "Enter a color prefix or name and number (W345 or White 345). Other text is saved as the animal name."
    }

    private var errorMessageIsPresented: Binding<Bool> {
        Binding {
            viewModel.errorMessage != nil
        } set: { isPresented in
            if !isPresented {
                viewModel.errorMessage = nil
            }
        }
    }

    var body: some View {
        Group {
            if !viewModel.hasLoaded || !viewModel.hasInitialDerivedState {
                initialContentView
            } else if filteredAndSortedAnimals.isEmpty && !inlineEntry.isActive {
                emptyStateView
            } else {
                herdList
            }
        }
        .navigationDestination(isPresented: $isShowingInlineDetail) {
            if let detailAnimalID {
                AnimalDetailView(animalID: detailAnimalID, initiallyEditing: opensFullEditor)
            }
        }
        .toolbar {
            if showsListActions {
                AnimalListToolbarContent(
                    sortOrder: sortOrderValue,
                    batchMode: batchMode,
                    canCollapseSections: canCollapseSections,
                    onReverseSortDirection: reverseSortDirection,
                    onCollapseAllSections: collapseAllSections,
                    onToggleBatchMode: toggleBatchMode,
                    onOpenFieldChecks: onOpenFieldChecks,
                    onOpenWorkSessions: onOpenWorkSessions,
                    onOpenSettings: onOpenSettings
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomOverlay }
        .overlay(alignment: .bottomTrailing) {
            if showsListActions && herdAuthorization.canInsert && !isSeedingSampleData && !batchMode && !inlineEntry.isActive {
                AnimalListFloatingAddButton(
                    bottomPadding: floatingAddButtonBottomPadding,
                    action: presentAddAnimal
                )
            }
        }
        .sheet(isPresented: showingFiltersBinding) {
            AnimalFilterView(
                filter: filterBinding,
                showRemovedStatuses: showRemovedStatusesBinding,
                showArchivedRecords: showArchivedRecordsBinding,
                pastureOptions: viewModel.pastureOptions
            )
        }
        .sheet(isPresented: $showingPasturePicker) {
            PastureTilePickerView { pasture in
                moveSelectedAnimals(toPastureID: pasture.id)
            }
        }
        .animalListInlineEntryDialogs(
            birthDate: $inlineEntry.birthDate,
            isShowingBirthDatePicker: $isShowingInlineBirthDatePicker,
            onRequestFocus: requestInlineEntryFocus
        )
        .animalParentPickerSheet(
            activePicker: $activeInlineParentPicker,
            sireID: $inlineEntry.sireID,
            sire: $inlineEntry.sire,
            damID: $inlineEntry.damID,
            dam: $inlineEntry.dam,
            excludeAnimalID: inlineEntry.editingAnimalID,
            onDismiss: requestInlineEntryFocus
        )
        .alert("Animal Not Saved", isPresented: errorMessageIsPresented) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .task(id: herdSelection.selectionRevision) {
            viewModel.configure(selection: herdSelection)
            refreshDerivedState()
            await viewModel.observe(
                using: repository,
                pastureRepository: pastureReferenceDataReader,
                mutationStream: animalDependencies.mutationStream,
                snapshotReader: animalDependencies.listSnapshotReader
            )
        }
        .onChange(of: herdAuthorization.authorization) { _, _ in
            if !herdAuthorization.canUpdate {
                selectedAnimalIDs.removeAll()
                batchMode = false
                showingPasturePicker = false
            }
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            inlineEntry.cancel()
            selectedAnimalIDs.removeAll()
            batchMode = false
            showingPasturePicker = false
            batchMoveOriginHerdID = nil
            batchMoveOriginRevision = nil
            viewModel.configure(selection: herdSelection)
            refreshDerivedState()
        }
        // Query precisely the same whole-Herd emptiness predicate as the writer,
        // only after Animal/pasture loading completes. A filtered empty list
        // or a pastures-only/historical-session Herd cannot offer the seed.
        .task(id: sampleDataAvailabilityKey) {
            eligibleSampleDataRevision = nil
            guard viewModel.hasLoaded, viewModel.items.isEmpty,
                  viewModel.pastureOptions.isEmpty, let sampleDataSeeder,
                  herdAuthorization.canInsert else { return }
            let revision = animalDependencies.mutationStream.animalRevision
            if (try? sampleDataSeeder.canSeedSampleData()) == true,
               !Task.isCancelled,
               revision == animalDependencies.mutationStream.animalRevision {
                eligibleSampleDataRevision = revision
            }
        }
        .onChange(of: searchTextValue) { _, _ in
            refreshDerivedState(debounced: true)
        }
        .onChange(of: sortOrderValue) { _, _ in
            refreshDerivedState()
        }
        .onChange(of: filterValue) { _, _ in
            refreshDerivedState()
        }
        .onChange(of: showRemovedStatusesValue) { _, _ in
            refreshDerivedState()
        }
        .onChange(of: showArchivedRecordsValue) { _, _ in
            refreshDerivedState()
        }
        .onChange(of: applicationSettings.inlineAnimalEditingEnabled) { _, enabled in
            guard !enabled, inlineEntry.isActive else { return }
            if inlineEntry.trimmedText.isEmpty {
                inlineEntry.cancel()
            } else {
                // Preserve a failed draft for correction instead of discarding user input.
                commitInlineEntry(startNewEntryAfterCreate: false)
            }
        }
        .onChange(of: navigation.presentedSheet) { oldValue, newValue in
            guard oldValue == .addAnimal, newValue == nil else { return }
            reload()
        }
        .onReceive(tagColorLibrary.$colors) { _ in
            refreshDerivedState()
        }
        .scrollDismissesKeyboard(.interactively)
        .animation(.snappy, value: batchMode)
        .animation(.snappy, value: selectedAnimalIDs.count)
        .animation(.snappy, value: currentFilterChips.count)
        .profileBodyRecomputation("AnimalListView")
    }

    @ViewBuilder
    private var initialContentView: some View {
        if viewModel.hasInitialLoadFailure {
            ContentUnavailableView {
                Label("Unable to Load Animals", systemImage: "exclamationmark.triangle")
            } description: {
                Text("The animal list could not be loaded.")
            } actions: {
                Button(action: reload) {
                    Text("Try Again")
                        .readableAccentForeground()
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ProgressView("Loading Animals")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var herdList: some View {
        // Capture the identity of the loaded rows when their swipe closures
        // are created; the live selection may change before invocation.
        let rowSelection = viewModel.loadedSelectionIdentity
        return AnimalListContentList(
            groupedAnimals: groupedAnimals,
            shouldUseSections: shouldUseSections,
            batchMode: batchMode,
            allowsInlineEditing: applicationSettings.inlineAnimalEditingEnabled,
            selectedAnimalIDs: $selectedAnimalIDs,
            collapsedSectionIDs: $collapsedSectionIDs,
            inlineEntryIsActive: inlineEntry.isActive,
            inlineEntryIdentity: inlineEntry.identity,
            editingAnimalID: inlineEntry.editingAnimalID,
            inlineText: $inlineEntry.text,
            inlineSex: $inlineEntry.sex,
            inlineBirthDate: $inlineEntry.birthDate,
            inlinePastureID: $inlineEntry.pastureID,
            inlineSireID: $inlineEntry.sireID,
            inlineSire: $inlineEntry.sire,
            inlineDamID: $inlineEntry.damID,
            inlineDam: $inlineEntry.dam,
            pastureOptions: viewModel.pastureOptions,
            inlineHelperText: inlineHelperText,
            inlineFocusRequestID: inlineEntry.focusRequestID,
            onStartNewInlineEntry: beginNewInlineEntry,
            onStartEditingAnimal: beginInlineEditing,
            onOpenAnimalEditor: openAnimalEditor,
            onSubmitInlineEntry: submitInlineEntry,
            onPrepareInlinePicker: { inlineEntry.prepareForPickerPresentation() },
            onShowInlineBirthDatePicker: { presentInlineEntryPicker { isShowingInlineBirthDatePicker = true } },
            onRequestInlineEntryFocus: requestInlineEntryFocus,
            onShowInlineDamPicker: { presentInlineEntryPicker { activeInlineParentPicker = .dam } },
            onShowInlineSirePicker: { presentInlineEntryPicker { activeInlineParentPicker = .sire } },
            onCommitInlineEntryFocusLoss: commitInlineEntryFromFocusLoss,
            onCancelInlineEntry: cancelInlineEntry,
            onOpenInlineDetails: openInlineDetails,
            usesHardDelete: applicationSettings.hardDeleteAnimals,
            onPrimarySwipeAction: { animal in
                guard let rowSelection else { return }
                performPrimarySwipeAction(
                    for: animal,
                    originatingHerdID: rowSelection.herdID,
                    originatingSelectionRevision: rowSelection.revision
                )
            },
            onRestoreArchivedRecord: { animal in
                guard let rowSelection else { return }
                restoreArchivedRecord(
                    animal,
                    originatingHerdID: rowSelection.herdID,
                    originatingSelectionRevision: rowSelection.revision
                )
            }
        )
    }

    private var floatingAddButtonBottomPadding: CGFloat {
        shouldShowFloatingControlBar ? 94 : 12
    }

    private var emptyStateView: some View {
        AnimalListEmptyStateContainer(
            configuration: emptyStateConfiguration,
            hasItems: !viewModel.items.isEmpty,
            filtersAreActive: filtersAreActive,
            hasHiddenOffHerdAnimals: hasHiddenOffHerdAnimals,
            hasHiddenArchivedRecords: hasHiddenArchivedRecords,
            showRemovedStatuses: showRemovedStatusesValue,
            showArchivedRecords: showArchivedRecordsValue,
            allowsInlineEditing: applicationSettings.inlineAnimalEditingEnabled,
            onStartInlineEntry: beginNewInlineEntry,
            onAddAnimal: presentAddAnimal,
            onAddSampleData: canOfferSampleData ? { seedSampleData(large: false) } : nil,
            onAddLargeSampleData: canOfferSampleData ? { seedSampleData(large: true) } : nil,
            isSeedingSampleData: isSeedingSampleData,
            onClearFilters: clearAllFilters,
            onShowInactive: { showRemovedStatusesBinding.wrappedValue = true },
            onShowArchivedRecords: { showArchivedRecordsBinding.wrappedValue = true }
        )
    }

    private var bottomOverlay: some View {
        AnimalListBottomOverlay(
            inlineEntryIsActive: inlineEntry.isActive,
            batchMode: batchMode,
            shouldShowFloatingControlBar: shouldShowFloatingControlBar,
            batchActionBar: { batchActionBar },
            floatingControlBar: { floatingControlBar }
        )
    }

    private var shouldShowFloatingControlBar: Bool {
        !usesShellBottomAccessory && (!hidesControlsUntilSearch || isSearchModeActive || hasAnyActiveCriteria)
    }

    private var floatingControlBar: some View {
        AnimalListFloatingControlBar(
            isSearching: isSearchingBinding,
            searchText: searchTextBinding,
            sortOrder: sortOrderBinding,
            filtersAreActive: filtersAreActive,
            filterChipCount: currentFilterChips.count,
            hasAnyActiveCriteria: hasAnyActiveCriteria,
            chips: currentFilterChips,
            showsSearchControl: showsSearchControls,
            usesExternalSearchField: usesExternalSearchField,
            onShowFilters: { showingFiltersBinding.wrappedValue = true },
            onClearAllCriteria: clearAllCriteria,
            isSearchFieldFocused: $isSearchFieldFocused
        )
    }

    private var batchActionBar: some View {
        AnimalListBatchActionBar(
            selectedCount: selectedAnimalIDs.count,
            allVisibleAnimalsSelected: allVisibleAnimalsSelected,
            onToggleSelectAllVisible: toggleSelectAllVisible,
            onMove: presentBatchMove
        )
    }

    private var allVisibleAnimalsSelected: Bool {
        !filteredAndSortedAnimals.isEmpty
        && selectedAnimalIDs.count == filteredAndSortedAnimals.count
        && Set(filteredAndSortedAnimals.map(\.id)).isSubset(of: selectedAnimalIDs)
    }

    private var currentFilterChips: [AnimalListFilterChip] {
        AnimalListFilterChipFactory.makeChips(
            filter: filterValue,
            showRemovedStatuses: showRemovedStatusesValue,
            showArchivedRecords: showArchivedRecordsValue,
            pastureName: viewModel.pastureName(for:),
            setFilter: { filterBinding.wrappedValue = $0 },
            setShowRemovedStatuses: { showRemovedStatusesBinding.wrappedValue = $0 },
            setShowArchivedRecords: { showArchivedRecordsBinding.wrappedValue = $0 }
        )
    }

    private var hasAnyActiveCriteria: Bool {
        !searchTextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || filterValue.isActive
        || showRemovedStatusesValue
        || showArchivedRecordsValue
    }

    private func presentBatchMove() {
        guard herdAuthorization.canUpdate,
              let herdID = herdSelection.currentHerdID,
              !selectedAnimalIDs.isEmpty else { return }
        batchMoveOriginHerdID = herdID
        batchMoveOriginRevision = herdSelection.selectionRevision
        showingPasturePicker = true
    }

    private func moveSelectedAnimals(toPastureID pastureID: UUID?) {
        guard herdAuthorization.canUpdate,
              let originHerdID = batchMoveOriginHerdID,
              let originRevision = batchMoveOriginRevision,
              herdSelection.currentHerdID == originHerdID,
              herdSelection.selectionRevision == originRevision else {
            showingPasturePicker = false
            return
        }

        viewModel.move(
            ids: Array(selectedAnimalIDs),
            toPastureID: pastureID,
            originatingHerdID: originHerdID,
            originatingSelectionRevision: originRevision,
            using: repository,
            pastureRepository: pastureReferenceDataReader
        )
        batchMoveOriginHerdID = nil
        batchMoveOriginRevision = nil
        refreshDerivedState()
        selectedAnimalIDs.removeAll()
        batchMode = false
    }

    private func seedSampleData(large: Bool) {
        guard !isSeedingSampleData, canOfferSampleData,
              herdAuthorization.canInsert, let sampleDataSeeder,
              let originatingHerdID = herdSelection.currentHerdID else { return }
        let originatingSelectionRevision = herdSelection.selectionRevision
        isSeedingSampleData = true
        Task { @MainActor in
            defer { isSeedingSampleData = false }
            guard herdSelection.currentHerdID == originatingHerdID,
                  herdSelection.selectionRevision == originatingSelectionRevision else { return }
            do {
                let inserted = try await (large
                    ? sampleDataSeeder.seedLargeSampleDataIfNeeded(
                        for: originatingHerdID,
                        selectionRevision: originatingSelectionRevision
                    )
                    : sampleDataSeeder.seedSampleDataIfNeeded(
                        for: originatingHerdID,
                        selectionRevision: originatingSelectionRevision
                    ))
                guard herdSelection.currentHerdID == originatingHerdID,
                  herdSelection.selectionRevision == originatingSelectionRevision else { return }
                if inserted {
                    eligibleSampleDataRevision = nil
                    reload()
                } else {
                    viewModel.errorMessage = "Sample data can only be added to an empty herd."
                }
            } catch {
                guard herdSelection.currentHerdID == originatingHerdID,
                  herdSelection.selectionRevision == originatingSelectionRevision else { return }
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private func reload() {
        viewModel.load(
            using: repository,
            pastureRepository: pastureReferenceDataReader,
            snapshotReader: animalDependencies.listSnapshotReader
        )
        refreshDerivedState()
    }

    private func refreshDerivedState(debounced: Bool = false) {
        viewModel.updateDerivedState(
            searchText: searchTextValue,
            sortOrder: sortOrderValue,
            filter: filterValue,
            showRemovedStatuses: showRemovedStatusesValue,
            showArchivedRecords: showArchivedRecordsValue,
            debounced: debounced
        ) { tagNumber, colorID in
            tagColorLibrary.formattedTag(tagNumber: tagNumber, colorID: colorID)
        }
    }

    private func toggleBatchMode() {
        if !batchMode && inlineEntry.isActive {
            // Finish the same draft that a normal focus loss would commit.
            // An unsuccessful write keeps editing open instead of hiding it in selection mode.
            if inlineEntry.trimmedText.isEmpty {
                inlineEntry.cancel()
            } else {
                commitInlineEntry(startNewEntryAfterCreate: false)
                guard !inlineEntry.isActive else { return }
            }
        }

        withAnimation(.snappy) {
            batchMode.toggle()
            if !batchMode {
                selectedAnimalIDs.removeAll()
            }
        }
    }

    private func reverseSortDirection() {
        withAnimation(.snappy) {
            sortOrderBinding.wrappedValue = sortOrderValue.reversedDirection
        }
    }

    private func collapseAllSections() {
        withAnimation(.snappy) {
            collapsedSectionIDs = currentSectionIDs
        }
    }

    private func toggleSelectAllVisible() {
        let visible = Set(filteredAndSortedAnimals.map(\.id))

        if visible.isSubset(of: selectedAnimalIDs) {
            selectedAnimalIDs.subtract(visible)
        } else {
            selectedAnimalIDs.formUnion(visible)
        }
    }

    private func clearAllCriteria() {
        searchTextBinding.wrappedValue = ""
        clearAllFilters()
    }

    private func clearAllFilters() {
        filterBinding.wrappedValue = AnimalFilter()
        showRemovedStatusesBinding.wrappedValue = false
        showArchivedRecordsBinding.wrappedValue = false
    }

    private func presentInlineEntryPicker(_ action: () -> Void) {
        inlineEntry.prepareForPickerPresentation()
        action()
    }

    private func requestInlineEntryFocus() {
        inlineEntry.requestFocus()
    }

    private func beginNewInlineEntry() {
        guard herdAuthorization.canInsert, applicationSettings.inlineAnimalEditingEnabled, !batchMode else { return }

        withAnimation(.snappy) {
            inlineEntry.beginNew(selection: herdSelection)
        }
    }

    private func presentAddAnimal() {
        guard herdAuthorization.canInsert, !batchMode else { return }
        navigation.present(.addAnimal)
    }

    private func beginInlineEditing(_ animal: AnimalSummary) {
        guard herdAuthorization.canUpdate, applicationSettings.inlineAnimalEditingEnabled, !batchMode else {
            openInlineDetails(animal.id)
            return
        }

        do {
            guard let detail = try repository.fetchAnimalDetail(id: animal.id) else {
                throw AnimalValidationError.animalNotFound
            }
            withAnimation(.snappy) {
                inlineEntry.beginEditing(
                    animal,
                    detail: detail,
                    tagColorLibrary: tagColorLibrary,
                    selection: herdSelection
                )
            }
        } catch {
            viewModel.errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func submitInlineEntry() {
        let trimmedText = inlineEntry.trimmedText

        if !trimmedText.isEmpty {
            inlineEntry.ignoresNextFocusLoss = true
        }

        commitInlineEntry(startNewEntryAfterCreate: applicationSettings.inlineAnimalEditingEnabled && !inlineEntry.isEditing)
    }

    private func commitInlineEntryFromFocusLoss() {
        guard inlineEntry.shouldCommitAfterFocusLoss() else { return }
        commitInlineEntry(startNewEntryAfterCreate: false)
    }

    private func cancelInlineEntry() {
        withAnimation(.snappy) {
            inlineEntry.cancel()
        }
    }

    private func commitInlineEntry(startNewEntryAfterCreate: Bool) {
        guard inlineEntry.isEditing ? herdAuthorization.canUpdate : herdAuthorization.canInsert else {
            viewModel.errorMessage = "This Herd is read-only. Your unsaved animal entry is still available."
            return
        }
        do {
            let didCommit = try inlineEntry.commit(
                startNewEntryAfterCreate: startNewEntryAfterCreate,
                colors: tagColorLibrary.colors,
                defaultTagColorID: tagColorLibrary.defaultColorID,
                using: repository,
                selection: herdSelection
            )

            if didCommit {
                reload()
            }
        } catch {
            viewModel.errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func finishInlineEntryBeforeNavigation() -> Bool {
        guard inlineEntry.isActive else { return true }
        if inlineEntry.trimmedText.isEmpty {
            inlineEntry.cancel()
        } else {
            commitInlineEntry(startNewEntryAfterCreate: false)
        }
        return !inlineEntry.isActive
    }

    private func openAnimalEditor(_ animalID: UUID) {
        guard herdAuthorization.canUpdate else {
            openInlineDetails(animalID)
            return
        }
        guard finishInlineEntryBeforeNavigation() else { return }
        if let onEditAnimal {
            onEditAnimal(animalID)
        } else {
            opensFullEditor = true
            detailAnimalID = animalID
            isShowingInlineDetail = true
        }
    }

    private func openInlineDetails(_ animalID: UUID) {
        guard finishInlineEntryBeforeNavigation() else { return }
        if let onOpenAnimal {
            onOpenAnimal(animalID)
        } else {
            opensFullEditor = false
            detailAnimalID = animalID
            isShowingInlineDetail = true
        }
    }

    private func performPrimarySwipeAction(
        for animal: AnimalSummary,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64
    ) {
        guard applicationSettings.hardDeleteAnimals ? herdAuthorization.canDelete : herdAuthorization.canUpdate else { return }
        viewModel.performPrimarySwipeAction(
            animalID: animal.id,
            hardDelete: applicationSettings.hardDeleteAnimals,
            originatingHerdID: originatingHerdID,
            originatingSelectionRevision: originatingSelectionRevision,
            using: repository,
            pastureRepository: pastureReferenceDataReader
        )
        refreshDerivedState()
    }

    private func restoreArchivedRecord(
        _ animal: AnimalSummary,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64
    ) {
        guard herdAuthorization.canUpdate else { return }
        viewModel.restore(
            animalID: animal.id,
            originatingHerdID: originatingHerdID,
            originatingSelectionRevision: originatingSelectionRevision,
            using: repository,
            pastureRepository: pastureReferenceDataReader
        )
        refreshDerivedState()
    }
}
