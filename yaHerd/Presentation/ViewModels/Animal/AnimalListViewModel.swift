import Foundation
import Observation

@MainActor
@Observable
final class AnimalListViewModel {
    private(set) var items: [AnimalSummary] = []
    private(set) var pastureOptions: [PastureOption] = []
    private(set) var hasLoaded = false
    private(set) var hasInitialDerivedState = false
    private(set) var hasInitialLoadFailure = false
    private(set) var filteredAndSortedAnimals: [AnimalSummary] = []
    private(set) var groupedAnimals: [AnimalSection] = []
    private(set) var shouldUseSections = false
    private(set) var currentSectionIDs: Set<String> = []
    private(set) var emptyStateConfiguration = AnimalListEmptyStateConfiguration(
        title: "No Animals Yet",
        description: "Add your first animal to start building the herd.",
        systemImage: "Cow"
    )
    private(set) var hasHiddenOffHerdAnimals = false
    private(set) var hasHiddenArchivedRecords = false
    var errorMessage: String?

    private static let pageSize = ReadPageRequest.defaultLimit

    private var isLoading = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var lastLoadedRevision: UInt64 = 0
    private var derivedStateTask: Task<Void, Never>?
    private var derivedStateGeneration = 0
    private var lastDerivedStateRequest: DerivedStateRequest?
    private let derivationActor = AnimalListDerivationActor()
    @ObservationIgnored private var herdSelection: (any CurrentHerdSelectionReading)?
    private var selectedHerdID: UUID?
    private var selectedSelectionRevision: UInt64 = 0
    private var hasConfiguredHerdSelection = false

    /// Identity of the rows currently held by this model, not the selection
    /// that may have changed before SwiftUI has discarded an old row.
    var loadedSelectionIdentity: (herdID: UUID, revision: UInt64)? {
        guard hasLoaded, hasConfiguredHerdSelection, let selectedHerdID else { return nil }
        return (selectedHerdID, selectedSelectionRevision)
    }

    /// Bind this model to the application selection before loading. A load that
    /// originated under another Herd cannot publish its result after a switch.
    func configure(selection: any CurrentHerdSelectionReading) {
        herdSelection = selection
        let herdID = selection.currentHerdID
        let revision = selection.selectionRevision
        guard !hasConfiguredHerdSelection ||
              selectedHerdID != herdID ||
              selectedSelectionRevision != revision else { return }
        hasConfiguredHerdSelection = true
        selectedHerdID = herdID
        selectedSelectionRevision = revision
        resetForHerdChange()
    }

    func observe(
        using repository: any AnimalListRepository,
        pastureRepository: any PastureReferenceDataReader,
        mutationStream: any ApplicationMutationStreaming,
        snapshotReader: (any AnimalListSnapshotReading)? = nil
    ) async {
        let startingRevision = mutationStream.animalRevision
        if !hasLoaded || lastLoadedRevision < startingRevision {
            if await reloadAndWait(
                using: repository,
                pastureRepository: pastureRepository,
                snapshotReader: snapshotReader
            ) {
                lastLoadedRevision = startingRevision
            }
        }

        for await revision in mutationStream.revisions(
            for: .animals,
            after: lastLoadedRevision
        ) {
            guard !Task.isCancelled else { return }
            if await reloadAndWait(
                using: repository,
                pastureRepository: pastureRepository,
                snapshotReader: snapshotReader
            ) {
                lastLoadedRevision = revision
            }
        }
    }

    func loadIfNeeded(
        using repository: any AnimalListRepository,
        pastureRepository: any PastureReferenceDataReader,
        snapshotReader: (any AnimalListSnapshotReading)? = nil
    ) {
        refreshHerdSelection()
        guard !hasLoaded, !isLoading else { return }
        load(using: repository, pastureRepository: pastureRepository, snapshotReader: snapshotReader)
    }

    func load(
        using repository: any AnimalListRepository,
        pastureRepository: any PastureReferenceDataReader,
        snapshotReader: (any AnimalListSnapshotReading)? = nil
    ) {
        refreshHerdSelection()
        loadGeneration += 1
        if !hasLoaded { hasInitialLoadFailure = false }
        let generation = loadGeneration
        let originatingHerdID = selectedHerdID
        let originatingSelectionRevision = selectedSelectionRevision
        loadTask?.cancel()
        loadTask = nil

        guard let queryReader = repository as? any AnimalListQueryReading else {
            loadSynchronously(
                using: repository,
                pastureRepository: pastureRepository,
                generation: generation
            )
            return
        }

        isLoading = true
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadUsingReadModel(
                queryReader,
                snapshotReader: snapshotReader,
                generation: generation,
                originatingHerdID: originatingHerdID,
                originatingSelectionRevision: originatingSelectionRevision
            )
        }
    }

    func updateDerivedState(
        searchText: String,
        sortOrder: AnimalSortOrder,
        filter: AnimalFilter,
        showRemovedStatuses: Bool,
        showArchivedRecords: Bool,
        debounced: Bool = false,
        formatTag: @escaping (String, UUID?) -> String
    ) {
        let request = DerivedStateRequest(
            searchText: searchText,
            sortOrder: sortOrder,
            filter: filter,
            showRemovedStatuses: showRemovedStatuses,
            showArchivedRecords: showArchivedRecords,
            formatTag: formatTag
        )
        lastDerivedStateRequest = request
        scheduleDerivedState(request, debounced: debounced)
    }

    func performPrimarySwipeAction(
        animalID: UUID,
        hardDelete: Bool,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64,
        using repository: any AnimalListRepository,
        pastureRepository _: any PastureReferenceDataReader
    ) {
        guard isCurrentActionSelection(
            herdID: originatingHerdID,
            revision: originatingSelectionRevision
        ) else { return }
        do {
            guard !hardDelete else {
                throw AnimalValidationError.permanentDeleteRequiresArchive
            }
            try repository.archive(ids: [animalID])
            invalidateCurrentLoad()
            updateArchiveState(ids: [animalID], isArchived: true)
            errorMessage = nil
            hasLoaded = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    func restore(
        animalID: UUID,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64,
        using repository: any AnimalListRepository,
        pastureRepository _: any PastureReferenceDataReader
    ) {
        guard isCurrentActionSelection(
            herdID: originatingHerdID,
            revision: originatingSelectionRevision
        ) else { return }
        do {
            try repository.restore(ids: [animalID])
            invalidateCurrentLoad()
            updateArchiveState(ids: [animalID], isArchived: false)
            errorMessage = nil
            hasLoaded = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    func move(
        ids: [UUID],
        toPastureID pastureID: UUID?,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64,
        using repository: any AnimalListRepository,
        pastureRepository _: any PastureReferenceDataReader
    ) {
        // A retained pasture picker must not mutate the Herd that is currently
        // selected after its originating Animal list has been superseded.
        guard isCurrentActionSelection(
            herdID: originatingHerdID,
            revision: originatingSelectionRevision
        ) else { return }
        do {
            try repository.move(ids: ids, toPastureID: pastureID)
            invalidateCurrentLoad()
            moveItems(ids: ids, toPastureID: pastureID)
            errorMessage = nil
            hasLoaded = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    /// Both the rendered-row origin and the live selection must still agree.
    /// The revision prevents stale actions after an A → B → A round trip.
    private func isCurrentActionSelection(herdID: UUID, revision: UInt64) -> Bool {
        guard let herdSelection, hasConfiguredHerdSelection else { return false }
        return selectedHerdID == herdID
            && selectedSelectionRevision == revision
            && herdSelection.currentHerdID == herdID
            && herdSelection.selectionRevision == revision
    }

    func pastureName(for id: UUID?) -> String? {
        guard let id else { return nil }
        return pastureOptions.first(where: { $0.id == id })?.name
    }

    private func reloadAndWait(
        using repository: any AnimalListRepository,
        pastureRepository: any PastureReferenceDataReader,
        snapshotReader: (any AnimalListSnapshotReading)?
    ) async -> Bool {
        load(using: repository, pastureRepository: pastureRepository, snapshotReader: snapshotReader)
        let currentLoadTask = loadTask
        await currentLoadTask?.value
        return hasLoaded && errorMessage == nil
    }

    private func loadUsingReadModel(
        _ reader: any AnimalListQueryReading,
        snapshotReader: (any AnimalListSnapshotReading)?,
        generation: Int,
        originatingHerdID: UUID?,
        originatingSelectionRevision: UInt64
    ) async {
        defer {
            if generation == loadGeneration {
                isLoading = false
                loadTask = nil
            }
        }

        do {
            let loaded = try await PerformanceLog.measureAsync("AnimalList.load") {
                async let pastureOptions = reader.fetchAnimalPastureOptions(limit: 500)
                let animals: [AnimalSummary]
                if let snapshotReader {
                    // A full-list reload must not concatenate page snapshots
                    // from different committed Core Data generations.
                    animals = try await snapshotReader.fetchAnimalSummarySnapshot()
                } else {
                    // Pre-cutover repositories and isolated test readers retain
                    // their existing paging behavior without touching SwiftData.
                    animals = try await fetchAllAnimalPages(using: reader)
                }
                return (animals, try await pastureOptions)
            }

            guard !Task.isCancelled else { return }
            refreshHerdSelection()
            guard isCurrentLoad(
                generation: generation,
                originatingHerdID: originatingHerdID,
                originatingSelectionRevision: originatingSelectionRevision
            ) else {
                return
            }
            if !hasLoaded { hasInitialDerivedState = false }
            items = loaded.0
            pastureOptions = loaded.1
            errorMessage = nil
            hasInitialLoadFailure = false
            hasLoaded = true
            refreshLastDerivedState()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            refreshHerdSelection()
            guard isCurrentLoad(
                generation: generation,
                originatingHerdID: originatingHerdID,
                originatingSelectionRevision: originatingSelectionRevision
            ) else {
                return
            }
            if !hasLoaded { hasInitialLoadFailure = true }
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func loadSynchronously(
        using repository: any AnimalListRepository,
        pastureRepository: any PastureReferenceDataReader,
        generation: Int
    ) {
        isLoading = true
        defer {
            if generation == loadGeneration {
                isLoading = false
            }
        }

        do {
            let loadedItems = try repository.fetchAnimals()
            let loadedPastures = try pastureRepository.fetchPastureOptions()
            guard generation == loadGeneration else { return }
            if !hasLoaded { hasInitialDerivedState = false }
            items = loadedItems
            pastureOptions = loadedPastures
            errorMessage = nil
            hasInitialLoadFailure = false
            hasLoaded = true
            refreshLastDerivedState()
        } catch {
            guard generation == loadGeneration else { return }
            if !hasLoaded { hasInitialLoadFailure = true }
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func fetchAllAnimalPages(
        using reader: any AnimalListQueryReading
    ) async throws -> [AnimalSummary] {
        var offset = 0
        var animals: [AnimalSummary] = []

        while true {
            try Task.checkCancellation()
            let page = try await reader.fetchAnimalSummaryPage(
                ReadPageRequest(offset: offset, limit: Self.pageSize)
            )
            animals.append(contentsOf: page.animals)

            guard page.hasMore else { return animals }
            guard !page.animals.isEmpty else { return animals }
            offset += page.animals.count
        }
    }

    private func refreshHerdSelection() {
        guard let herdSelection,
              herdSelection.currentHerdID != selectedHerdID ||
              herdSelection.selectionRevision != selectedSelectionRevision else { return }
        configure(selection: herdSelection)
    }

    private func isCurrentLoad(
        generation: Int,
        originatingHerdID: UUID?,
        originatingSelectionRevision: UInt64
    ) -> Bool {
        guard generation == loadGeneration else { return false }
        guard let herdSelection else { return true }
        return selectedHerdID == originatingHerdID
            && selectedSelectionRevision == originatingSelectionRevision
            && herdSelection.currentHerdID == originatingHerdID
            && herdSelection.selectionRevision == originatingSelectionRevision
    }

    private func resetForHerdChange() {
        invalidateCurrentLoad()
        derivedStateTask?.cancel()
        derivedStateTask = nil
        derivedStateGeneration += 1
        lastLoadedRevision = 0
        items = []
        pastureOptions = []
        hasLoaded = false
        hasInitialDerivedState = false
        hasInitialLoadFailure = false
        filteredAndSortedAnimals = []
        groupedAnimals = []
        shouldUseSections = false
        currentSectionIDs = []
        emptyStateConfiguration = AnimalListEmptyStateConfiguration(
            title: "No Animals Yet",
            description: "Add your first animal to start building the herd.",
            systemImage: "Cow"
        )
        hasHiddenOffHerdAnimals = false
        hasHiddenArchivedRecords = false
        errorMessage = nil
    }

    private func invalidateCurrentLoad() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    private func refreshLastDerivedState() {
        guard let lastDerivedStateRequest else { return }
        scheduleDerivedState(lastDerivedStateRequest, debounced: false)
    }

    private func scheduleDerivedState(
        _ request: DerivedStateRequest,
        debounced: Bool
    ) {
        derivedStateTask?.cancel()
        derivedStateGeneration += 1
        let generation = derivedStateGeneration
        let itemsSnapshot = items
        let derivationActor = derivationActor

        derivedStateTask = Task { @MainActor [weak self] in
            if debounced {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }

            self?.refreshHerdSelection()
            guard !Task.isCancelled, self?.derivedStateGeneration == generation else { return }

            // Only text search consumes formatted tags. Resolve them after the
            // debounce so canceled keystrokes do not traverse the whole herd.
            var formattedTags: [AnimalFormattedTagKey: String] = [:]
            if !request.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                formattedTags.reserveCapacity(itemsSnapshot.count)
                for animal in itemsSnapshot {
                    let key = AnimalFormattedTagKey(
                        number: animal.displayTagNumber,
                        colorID: animal.displayTagColorID
                    )
                    formattedTags[key] = request.formatTag(key.number, key.colorID)
                }
            }

            let snapshot = await derivationActor.makeSnapshot(
                items: itemsSnapshot,
                searchText: request.searchText,
                sortOrder: request.sortOrder,
                filter: request.filter,
                showRemovedStatuses: request.showRemovedStatuses,
                showArchivedRecords: request.showArchivedRecords,
                formattedTags: formattedTags
            )
            self?.refreshHerdSelection()
            guard !Task.isCancelled else { return }
            guard let self, generation == self.derivedStateGeneration else { return }
            self.applyDerivedState(snapshot)
        }
    }

    private func applyDerivedState(_ snapshot: AnimalListDerivedStateSnapshot) {
        // Before the first fetch, a derivation of an empty input is not a loaded empty herd.
        guard hasLoaded else { return }
        filteredAndSortedAnimals = snapshot.filteredAndSortedAnimals
        groupedAnimals = snapshot.groupedAnimals
        shouldUseSections = snapshot.shouldUseSections
        currentSectionIDs = snapshot.currentSectionIDs
        emptyStateConfiguration = snapshot.emptyStateConfiguration
        hasHiddenOffHerdAnimals = snapshot.hasHiddenOffHerdAnimals
        hasHiddenArchivedRecords = snapshot.hasHiddenArchivedRecords
        hasInitialDerivedState = true
    }

    private func removeItems(ids: [UUID]) {
        let idsToRemove = Set(ids)
        items.removeAll { idsToRemove.contains($0.id) }
        refreshLastDerivedState()
    }

    private func updateArchiveState(ids: [UUID], isArchived: Bool) {
        let idsToUpdate = Set(ids)
        items = items.map { animal in
            guard idsToUpdate.contains(animal.id) else { return animal }
            return animal.replacingArchiveState(isArchived)
        }
        refreshLastDerivedState()
    }

    private func moveItems(ids: [UUID], toPastureID pastureID: UUID?) {
        let idsToUpdate = Set(ids)
        let destinationName = pastureName(for: pastureID)
        items = items.map { animal in
            guard idsToUpdate.contains(animal.id) else { return animal }
            return animal.replacingPasture(
                pastureID: pastureID,
                pastureName: destinationName
            )
        }
        refreshLastDerivedState()
    }
}

private struct DerivedStateRequest {
    let searchText: String
    let sortOrder: AnimalSortOrder
    let filter: AnimalFilter
    let showRemovedStatuses: Bool
    let showArchivedRecords: Bool
    let formatTag: (String, UUID?) -> String
}

private extension AnimalSummary {
    func replacingArchiveState(_ isArchived: Bool) -> AnimalSummary {
        AnimalSummary(
            id: id,
            name: name,
            displayTagNumber: displayTagNumber,
            displayTagColorID: displayTagColorID,
            damDisplayTagNumber: damDisplayTagNumber,
            damDisplayTagColorID: damDisplayTagColorID,
            sex: sex,
            animalType: animalType,
            firstDistinguishingFeature: firstDistinguishingFeature,
            birthDate: birthDate,
            status: status,
            isArchived: isArchived,
            pastureID: pastureID,
            pastureName: pastureName,
            location: location,
            lastPregnancyCheckDate: lastPregnancyCheckDate,
            lastPregnancyStatus: lastPregnancyStatus,
            expectedCalvingDate: expectedCalvingDate,
            lastTreatmentDate: lastTreatmentDate
        )
    }

    func replacingPasture(pastureID: UUID?, pastureName: String?) -> AnimalSummary {
        AnimalSummary(
            id: id,
            name: name,
            displayTagNumber: displayTagNumber,
            displayTagColorID: displayTagColorID,
            damDisplayTagNumber: damDisplayTagNumber,
            damDisplayTagColorID: damDisplayTagColorID,
            sex: sex,
            animalType: animalType,
            firstDistinguishingFeature: firstDistinguishingFeature,
            birthDate: birthDate,
            status: status,
            isArchived: isArchived,
            pastureID: pastureID,
            pastureName: pastureName,
            location: .pasture,
            lastPregnancyCheckDate: lastPregnancyCheckDate,
            lastPregnancyStatus: lastPregnancyStatus,
            expectedCalvingDate: expectedCalvingDate,
            lastTreatmentDate: lastTreatmentDate
        )
    }
}
