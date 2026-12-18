import Foundation
import Observation

enum HerdDirectoryError: LocalizedError, Equatable {
    case creationInProgress
    case deletionInProgress
    case pendingHerdUnavailable

    var errorDescription: String? {
        switch self {
        case .creationInProgress:
            return "A Herd is already being created. Finish that request before creating another."
        case .deletionInProgress:
            return "A Herd deletion is already in progress."
        case .pendingHerdUnavailable:
            return "This Herd is no longer available. Refresh the list to check for it or choose another Herd."
        }
    }
}

enum HerdInventoryState: Equatable {
    case loading
    case available
    case incomplete
    case unavailable
    case waitingForImport
    case importUnavailable
    case accountUnavailable
    case accountChanged
    case ambiguous
}

/// Coordinates the Herd list with the authoritative, persisted app selection.
/// No item is selected from a cached list without refreshing store access first.
@MainActor
@Observable
final class HerdDirectoryController {
    @ObservationIgnored private let repository: any HerdRepository
    @ObservationIgnored private let selection: AppCurrentHerdSelection
    @ObservationIgnored private let validateReadiness: (@MainActor (AccessibleHerd) async throws -> Void)?
    @ObservationIgnored private let readImportState: @MainActor () -> HerdImportState
    @ObservationIgnored private let rememberAutomaticChoice: Bool
    @ObservationIgnored private var selectionGeneration: UInt64 = 0
    @ObservationIgnored private var isCreatingHerd = false
    private var initialRestorationPending: Bool
    @ObservationIgnored private var accountRecoverySelection: HerdSelectionSnapshot?
    @ObservationIgnored private var isRestoring = false
    private var hasIncompleteOwnedRoots = false

    private(set) var herds: [AccessibleHerd] = []
    private(set) var inventoryState: HerdInventoryState = .loading
    private(set) var hasUnresolvedSharingMetadata = false
    private(set) var errorMessage: String?
    private(set) var isDeletingHerd = false
    private(set) var deletionSelectionRevision: UInt64?
    
    private var importedIntegrity: [String: ImportedIntegritySummary] = [:]
    @ObservationIgnored private var requestInspection: (() -> UInt64)?
    private var pendingInspectionRevision: UInt64?
    private(set) var integrityInspectionFailed = false

    var canInspectIntegrity: Bool {
        requestInspection != nil && !readImportState().blocksHerdAccess
    }

    var isCheckingIntegrity: Bool { pendingInspectionRevision != nil }

    var observedIntegritySummary: ImportedIntegritySummary? {
        guard !readImportState().blocksHerdAccess, !importedIntegrity.isEmpty else { return nil }
        let values = importedIntegrity.values
        return ImportedIntegritySummary(
            incomplete: values.reduce(0) { $0 + $1.incomplete },
            duplicateIDs: values.reduce(0) { $0 + $1.duplicateIDs },
            foreignLinks: values.reduce(0) { $0 + $1.foreignLinks },
            primaryConflicts: values.reduce(0) { $0 + $1.primaryConflicts },
            sessionConflicts: values.reduce(0) { $0 + $1.sessionConflicts },
            logicalDuplicates: values.reduce(0) { $0 + $1.logicalDuplicates },
            potentialPastureConflicts: values.reduce(0) { $0 + $1.potentialPastureConflicts }
        )
    }

    func configureIntegrityInspection(_ request: @escaping () -> UInt64) {
        requestInspection = request
    }

    func recheckIntegrity() {
        guard canInspectIntegrity, !isCheckingIntegrity, let requestInspection else { return }
        integrityInspectionFailed = false
        pendingInspectionRevision = requestInspection()
    }

    func recordCompletedIntegrityInspection(
        revision: UInt64,
        summaries: [String: ImportedIntegritySummary]?
    ) {
        guard pendingInspectionRevision == revision else { return }
        pendingInspectionRevision = nil
        guard !readImportState().blocksHerdAccess else {
            importedIntegrity.removeAll()
            integrityInspectionFailed = false
            return
        }
        if let summaries {
            importedIntegrity = summaries
        } else {
            integrityInspectionFailed = true
        }
    }

    var observedIntegrityConflicts: Int {
        guard !readImportState().blocksHerdAccess else { return 0 }
        return importedIntegrity.values.reduce(0) { $0 + $1.conflictCount }
    }

    var observedIncompleteRecords: Int {
        guard !readImportState().blocksHerdAccess else { return 0 }
        return importedIntegrity.values.reduce(0) { $0 + $1.incomplete }
    }

    var hasObservedIntegrity: Bool { !importedIntegrity.isEmpty }

    var selectedHerdID: UUID? { selection.currentHerdID }

    var blocksHerdAccess: Bool { readImportState().blocksHerdAccess }

    /// Use the store-qualified root, not a name or an application UUID alone.
    var selectedHerd: AccessibleHerd? {
        guard !readImportState().blocksHerdAccess,
              let id = selection.currentHerdID,
              let root = selection.selectedRootIdentity else { return nil }
        return herds.first { $0.id == id && $0.rootIdentity == root }
    }

    var canCreateHerd: Bool {
        guard !hasIncompleteOwnedRoots, !isDeletingHerd else { return false }
        switch inventoryState {
        case .available, .incomplete, .waitingForImport, .importUnavailable: return true
        case .loading, .unavailable, .accountUnavailable, .accountChanged, .ambiguous: return false
        }
    }

    init(
        repository: any HerdRepository,
        selection: AppCurrentHerdSelection,
        validateReadiness: (@MainActor (AccessibleHerd) async throws -> Void)? = nil,
        readImportState: @escaping @MainActor () -> HerdImportState = { .localOnly },
        rememberAutomaticChoice: Bool = true
    ) {
        self.repository = repository
        self.selection = selection
        self.validateReadiness = validateReadiness
        self.readImportState = readImportState
        self.rememberAutomaticChoice = rememberAutomaticChoice
        self.initialRestorationPending = selection.currentHerdID == nil
    }

    @discardableResult
    func refresh(reportErrors: Bool = true) -> Bool {
        do {
            let accessible = try readAccessibleHerds()
            let previouslySelectedHerdID = selection.currentHerdID
            selection.revalidateActiveHerd(from: accessible)
            if selection.currentHerdID != previouslySelectedHerdID {
                selectionGeneration &+= 1
                initialRestorationPending = false
            }
            herds = accessible
            if reportErrors {
                errorMessage = nil
            }
            return true
        } catch {
            // Background import refresh must not repeatedly present error
            // dialogs; manual refresh still reports actionable failures.
            // Preserve the last good list and selection on transient errors.
            if reportErrors {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    /// A missing root after a successful inventory refresh is no longer an
    /// import-readiness retry candidate. Inventory failures are inconclusive:
    /// keep waiting rather than treating a temporary store error as revocation.
    func shouldContinueWaitingForHerd(id: UUID) -> Bool {
        refresh(reportErrors: false)
        switch inventoryState {
        case .loading, .unavailable, .incomplete, .waitingForImport, .importUnavailable:
            // A pending or failed import is not proof of removal.
            return true
        case .accountUnavailable, .accountChanged:
            return false
        case .available, .ambiguous:
            return herds.contains { $0.id == id }
        }
    }

    func selectHerd(id: UUID) throws {
        guard !isDeletingHerd else { throw HerdDirectoryError.deletionInProgress }
        accountRecoverySelection = nil
        initialRestorationPending = false
        let accessible = try readAccessibleHerds()
        try selection.selectAccessibleHerd(id, from: accessible)
        selectionGeneration &+= 1
        herds = accessible
        errorMessage = nil
    }

    /// Do not publish a partially imported Herd into the active repository graph.
    func selectHerdWhenReady(
        id: UUID,
        expectedRoot: AccessibleHerd? = nil,
        restoring: Bool = false
    ) async throws {
        guard !isDeletingHerd else { throw HerdDirectoryError.deletionInProgress }
        try await activateHerdWhenReady(id: id, expectedRoot: expectedRoot, restoring: restoring)
    }

    private func activateHerdWhenReady(
        id: UUID,
        expectedRoot: AccessibleHerd?,
        restoring: Bool
    ) async throws {
        if !restoring {
            accountRecoverySelection = nil
            initialRestorationPending = false
            selectionGeneration &+= 1
        }
        let accessible = try readAccessibleHerds()
        let matching = accessible.filter { $0.id == id }
        guard matching.count == 1, let originalHerd = matching.first else {
            throw HerdRepositoryError.missingHerd
        }
        // A pending import retry must continue opening the root the user tapped,
        // not a replacement from another store (or another root in that store)
        // that happens to reuse its UUID.
        if let expectedRoot,
           (expectedRoot.id != originalHerd.id ||
            expectedRoot.category != originalHerd.category ||
            expectedRoot.rootIdentity != originalHerd.rootIdentity) {
            throw HerdDirectoryError.pendingHerdUnavailable
        }
        let previousSelection = selection.currentHerdID
        let originatingSelectionRevision = selection.selectionRevision
        let originatingGeneration = selectionGeneration
        do {
            try await validateReadiness?(originalHerd)
        } catch {
            // Cancellation may race with an import-readiness failure. Report
            // cancellation rather than letting the chooser schedule a retry.
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard selection.currentHerdID == previousSelection,
              selection.selectionRevision == originatingSelectionRevision,
              selectionGeneration == originatingGeneration else {
            throw CancellationError()
        }
        // A replaced root is not authorized by the previous root's readiness
        // result, even when it reuses the same UUID and store category. A
        // normal rename does not change the original creation timestamp.
        let current = try readAccessibleHerds()
        let currentMatching = current.filter { $0.id == id }
        guard currentMatching.count == 1,
              currentMatching[0].category == originalHerd.category,
              currentMatching[0].rootIdentity == originalHerd.rootIdentity else {
            throw HerdDirectoryError.pendingHerdUnavailable
        }
        try selection.selectAccessibleHerd(
            id, from: current, remember: !restoring || rememberAutomaticChoice
        )
        accountRecoverySelection = nil
        initialRestorationPending = false
        selectionGeneration &+= 1
        herds = current
        errorMessage = nil
    }

    var hasPendingStartupRestoration: Bool {
        initialRestorationPending && selection.currentHerdID == nil
    }

    /// Retry startup when imports deliver a usable Herd. Explicit selection or
    /// creation takes precedence, and a live selection is never replaced here.
    func restoreStartupHerdIfReady() async {
        guard initialRestorationPending, !isRestoring,
              selection.currentHerdID == nil else { return }
        isRestoring = true
        defer { isRestoring = false }
        do {
            let accessible = try readAccessibleHerds()
            herds = accessible
            let allowAutomaticChoice: Bool
            switch inventoryState {
            case .available, .waitingForImport, .importUnavailable, .incomplete:
                allowAutomaticChoice = true
            default:
                allowAutomaticChoice = false
            }
            let candidate: AccessibleHerd?
            if let suspended = accountRecoverySelection {
                // Account recovery must never substitute a different root,
                // including when only one other Herd remains accessible.
                candidate = accessible.first {
                    $0.id == suspended.id && $0.rootIdentity == suspended.rootIdentity
                }
            } else {
                candidate = selection.startupCandidate(
                    from: accessible, allowAutomaticChoice: allowAutomaticChoice
                )
            }
            guard let herd = candidate else { return }
            try await selectHerdWhenReady(id: herd.id, expectedRoot: herd, restoring: true)
        } catch {
            // Keep the stores and preference intact; later inventory refreshes
            // can retry without creating a replacement Herd.
        }
    }

    @discardableResult
    func createOwnedHerd(named name: String) async throws -> HerdSummary {
        guard !isDeletingHerd else { throw HerdDirectoryError.deletionInProgress }
        guard !isCreatingHerd else { throw HerdDirectoryError.creationInProgress }
        accountRecoverySelection = nil
        initialRestorationPending = false
        selectionGeneration &+= 1
        isCreatingHerd = true
        defer { isCreatingHerd = false }

        try Task.checkCancellation()
        // A failed first inventory read is not proof that the cloud or local
        // database contains no Herds. Never create a new root in that state.
        _ = try readAccessibleHerds()
        guard canCreateHerd else { throw HerdRepositoryError.incompleteOwnedHerdImport }
        let created = try await repository.createOwnedHerd(named: name)

        // Creating a root is not selecting it. Settings owns a draft selection
        // and commits it only through the confirmation action. A refresh failure
        // after creation must not be reported as failed creation.
        if !refresh(reportErrors: false), !Task.isCancelled {
            errorMessage = "\"\(created.name)\" was created, but the Herd list could not be reloaded. " +
                "Retry loading Herds before selecting it."
        }
        return created
    }

    /// Rename the active root without changing the draft or live selection.
    func renameCurrentHerd(to name: String, expectedRoot: AccessibleHerd) async throws {
        guard !isDeletingHerd else { throw HerdDirectoryError.deletionInProgress }
        try Task.checkCancellation()
        let accessible = try readAccessibleHerds()
        guard selection.currentHerdID == expectedRoot.id,
              selection.selectedRootIdentity == expectedRoot.rootIdentity,
              accessible.contains(where: {
                  $0.id == expectedRoot.id && $0.rootIdentity == expectedRoot.rootIdentity
              }) else {
            throw HerdDirectoryError.pendingHerdUnavailable
        }
        let renamed = try await repository.renameCurrentHerd(to: name)
        if !refresh(reportErrors: false), !Task.isCancelled {
            errorMessage = "The Herd was renamed to \"\(renamed.name)\", but the list could not be reloaded. Retry loading Herds."
        }
    }

    func deleteOwnedHerd(expectedRoot: AccessibleHerd) async throws {
        guard !isDeletingHerd else { throw HerdDirectoryError.deletionInProgress }
        guard !isCreatingHerd else { throw HerdDirectoryError.creationInProgress }

        isDeletingHerd = true
        deletionSelectionRevision = nil
        defer { isDeletingHerd = false }
        
        try Task.checkCancellation()
        
        let accessible = try readAccessibleHerds()
        
        guard accessible.contains(where: {
            $0.id == expectedRoot.id &&
            $0.rootIdentity == expectedRoot.rootIdentity &&
            $0.category == .owned
        }) else {
            throw HerdRepositoryError.deletionNotAuthorized
        }
        
        let deletedSelection = selection.snapshot
        let wasSelected = deletedSelection.id == expectedRoot.id &&
            deletedSelection.rootIdentity == expectedRoot.rootIdentity
        selectionGeneration &+= 1
        accountRecoverySelection = nil
        initialRestorationPending = false
        
        do {
            try await repository.deleteOwnedHerd(
                id: expectedRoot.id,
                expectedRoot: expectedRoot.rootIdentity
            )
        } catch {
            refresh(reportErrors: false)
            throw error
        }
        
        herds.removeAll {
            $0.id == expectedRoot.id &&
            $0.rootIdentity == expectedRoot.rootIdentity
        }
        
        selection.forgetDeletedHerd(expectedRoot)

        // Keep the directory open across the cleared selection and a possible
        // replacement. Record the final revision before ending the operation.
        defer {
            if wasSelected && selection.selectionRevision != deletedSelection.revision {
                deletionSelectionRevision = selection.selectionRevision
            }
        }
        guard refresh(reportErrors: false) else {
            errorMessage = "The Herd was deleted, but the Herd list could not be reloaded."
            return
        }
        guard wasSelected, selection.currentHerdID == nil,
              selection.selectionRevision == deletedSelection.revision &+ 1,
              !blocksHerdAccess, !initialRestorationPending else { return }

        // Inventory order is oldest first, with UUID as the tie-breaker.
        // Use the same readiness and store-qualified authorization checks as
        // manual selection; if a root cannot open, try the next accessible one.
        for candidate in herds where candidate.id != expectedRoot.id {
            do {
                try await activateHerdWhenReady(
                    id: candidate.id, expectedRoot: candidate, restoring: false
                )
                return
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !blocksHerdAccess,
                      selection.currentHerdID == nil,
                      selection.selectionRevision == deletedSelection.revision &+ 1,
                      !initialRestorationPending else { return }
            }
        }
    }
    
    private func readAccessibleHerds() throws -> [AccessibleHerd] {
        do {
            let importState = readImportState()
            if importState.blocksHerdAccess {
                throw HerdRepositoryError.accountUnavailable
            }
            let inventory = try repository.fetchHerdInventory()
            hasIncompleteOwnedRoots = inventory.hasIncompleteOwnedRoots
            hasUnresolvedSharingMetadata = inventory.hasUnresolvedSharingMetadata ||
                inventory.herds.contains { $0.sharingMetadata == .unavailable }
            if !inventory.ambiguousHerdIDs.isEmpty {
                inventoryState = .ambiguous
            } else if inventory.hasIncompleteRoots {
                inventoryState = importState == .localOnly ? .unavailable : .incomplete
            } else {
                switch importState {
                case .localOnly, .complete: inventoryState = .available
                case .waiting: inventoryState = .waitingForImport
                case .failed: inventoryState = .importUnavailable
                case .accountUnavailable, .accountChanged: break
                }
            }
            return inventory.herds
        } catch {
            if (error as? HerdRepositoryError) == .accountUnavailable {
                let state = readImportState()
                inventoryState = state == .accountChanged ? .accountChanged : .accountUnavailable
                if state == .accountChanged {
                    accountRecoverySelection = nil
                    initialRestorationPending = false
                } else if selection.currentHerdID != nil {
                    // Restore the exact suspended root after reauthorization.
                    accountRecoverySelection = selection.snapshot
                    initialRestorationPending = true
                }
                selection.deferCurrentHerdUntilImportReady()
                selectionGeneration &+= 1
                herds = []
                hasUnresolvedSharingMetadata = false
                importedIntegrity.removeAll()
                pendingInspectionRevision = nil
                integrityInspectionFailed = false
                throw error
            }
            inventoryState = .unavailable
            // Every inventory caller must fail closed when the currently
            // selected root no longer identifies exactly one owning store.
            // Preserve its remembered UUID for an explicit later reopening.
            if let activeID = selection.currentHerdID,
               let persistenceError = error as? CoreDataPersistenceError {
                switch persistenceError {
                case .duplicateApplicationID(let entity, let id, _)
                    where entity == CDHerd.coreDataEntityName && id == activeID:
                    selection.deferCurrentHerdUntilImportReady()
                    selectionGeneration &+= 1
                    herds = []
                case .unresolvedHerdStore(let id) where id == activeID:
                    selection.deferCurrentHerdUntilImportReady()
                    selectionGeneration &+= 1
                    herds = []
                default:
                    break
                }
            }
            throw error
        }
    }

    func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    func dismissError() {
        errorMessage = nil
    }
}
