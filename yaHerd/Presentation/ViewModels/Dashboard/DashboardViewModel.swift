import Foundation
import Observation

@MainActor
@Observable
final class DashboardViewModel {
    private(set) var snapshot: DashboardSnapshot?
    private(set) var hasLoaded = false
    private var isLoading = false
    private var loadCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastLoadedRevision: UInt64 = 0
    private var loadedHerdID: UUID?
    private var loadedSelectionRevision: UInt64?
    var errorMessage: String?
    var selectedPastureName: String?

    func observe(
        configuration: DashboardConfiguration,
        using repository: any DashboardQueryReading,
        mutationStream: any ApplicationMutationStreaming,
        selection: AppCurrentHerdSelection
    ) async {
        resetIfSelectionChanged(selection)
        guard let originatingHerdID = selection.currentHerdID else { return }
        let originatingSelectionRevision = selection.selectionRevision

        let startingRevision = mutationStream.homeRevision
        if !hasLoaded || lastLoadedRevision < startingRevision {
            if await loadForRevision(
                configuration: configuration,
                using: repository,
                selection: selection,
                originatingHerdID: originatingHerdID,
                originatingSelectionRevision: originatingSelectionRevision
            ) {
                lastLoadedRevision = startingRevision
            }
        }

        for await revision in mutationStream.revisions(
            for: .home,
            after: lastLoadedRevision
        ) {
            guard !Task.isCancelled,
                  isCurrentSelection(
                    selection,
                    herdID: originatingHerdID,
                    revision: originatingSelectionRevision
                  ) else { return }
            if await loadForRevision(
                configuration: configuration,
                using: repository,
                selection: selection,
                originatingHerdID: originatingHerdID,
                originatingSelectionRevision: originatingSelectionRevision
            ) {
                lastLoadedRevision = revision
            }
        }
    }

    @discardableResult
    func load(
        configuration: DashboardConfiguration,
        using repository: any DashboardQueryReading,
        selection: AppCurrentHerdSelection
    ) async -> Bool {
        resetIfSelectionChanged(selection)
        guard let originatingHerdID = selection.currentHerdID,
              !isLoading, !Task.isCancelled else { return false }
        let originatingSelectionRevision = selection.selectionRevision

        isLoading = true
        defer {
            isLoading = false
            let waiters = loadCompletionWaiters
            loadCompletionWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        do {
            let loadedSnapshot = try await LoadDashboardUseCase(repository: repository)
                .execute(configuration: configuration)
            try Task.checkCancellation()
            guard isCurrentSelection(
                selection,
                herdID: originatingHerdID,
                revision: originatingSelectionRevision
            ) else { return false }
            snapshot = loadedSnapshot
            errorMessage = nil
            hasLoaded = true
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled,
                  isCurrentSelection(
                    selection,
                    herdID: originatingHerdID,
                    revision: originatingSelectionRevision
                  ) else { return false }
            errorMessage = UserVisibleErrorMessage.make(error)
            return false
        }
    }

    /// A retained Dashboard may be rendered before its selection-change
    /// observer starts. Never present a snapshot from another Herd generation.
    func presentationSnapshot(for selection: AppCurrentHerdSelection) -> DashboardSnapshot? {
        guard let loadedHerdID,
              loadedHerdID == selection.currentHerdID,
              loadedSelectionRevision == selection.selectionRevision else {
            return nil
        }
        return snapshot
    }

    private func loadForRevision(
        configuration: DashboardConfiguration,
        using repository: any DashboardQueryReading,
        selection: AppCurrentHerdSelection,
        originatingHerdID: UUID,
        originatingSelectionRevision: UInt64
    ) async -> Bool {
        while isLoading {
            await waitForCurrentLoad()
            guard !Task.isCancelled,
                  isCurrentSelection(
                    selection,
                    herdID: originatingHerdID,
                    revision: originatingSelectionRevision
                  ) else { return false }
        }

        guard isCurrentSelection(
            selection,
            herdID: originatingHerdID,
            revision: originatingSelectionRevision
        ) else { return false }
        return await load(configuration: configuration, using: repository, selection: selection)
    }

    private func resetIfSelectionChanged(_ selection: AppCurrentHerdSelection) {
        guard loadedHerdID != selection.currentHerdID ||
              loadedSelectionRevision != selection.selectionRevision else { return }
        loadedHerdID = selection.currentHerdID
        loadedSelectionRevision = selection.selectionRevision
        selectedPastureName = nil
        snapshot = nil
        hasLoaded = false
        lastLoadedRevision = 0
        errorMessage = nil
    }

    private func isCurrentSelection(
        _ selection: AppCurrentHerdSelection,
        herdID: UUID,
        revision: UInt64
    ) -> Bool {
        selection.currentHerdID == herdID &&
            selection.selectionRevision == revision
    }

    private func waitForCurrentLoad() async {
        guard isLoading else { return }

        await withCheckedContinuation { continuation in
            if isLoading {
                loadCompletionWaiters.append(continuation)
            } else {
                continuation.resume()
            }
        }
    }
}
