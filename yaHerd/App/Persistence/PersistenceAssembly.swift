import Observation
import SwiftUI

@MainActor
protocol PersistenceAssembly {
    var storageActivity: StorageActivitySnapshot { get }
    var canRestoreOwnedBackup: Bool { get }
    func makeOwnedBackup() async throws -> Data
    func restoreOwnedBackup(_ archive: HerdBackupArchive) async throws -> HerdBackupRestoreResult
    func selectedHerdAuthorization(recordIdentity: URL?) -> HerdAuthorization

    func manageSelectedHerdSharing(
        expectedRoot: URL, action: HerdSharingAction
    ) async throws -> HerdSharingRoster

    func verifySelectedHerdGraph() async throws -> HerdGraphVerification
    func stopSelectedHerdSharing(expectedRoot: URL) async throws
    func leaveSelectedHerd() async throws

    func makeDependencies(
        dataAccessMode: AppDataAccessMode
    ) -> AppDependencies
}

/// Local selected-Herd permissions for presentation. Persistence checks each commit separately.
@MainActor
@Observable
final class SelectedHerdAuthorizationController {
    private(set) var authorization: HerdAuthorization

    @ObservationIgnored private let assembly: any PersistenceAssembly
    @ObservationIgnored private let dataAccessMode: AppDataAccessMode

    init(assembly: any PersistenceAssembly, dataAccessMode: AppDataAccessMode) {
        self.assembly = assembly
        self.dataAccessMode = dataAccessMode
        authorization = dataAccessMode.allowsDataMutations
            ? assembly.selectedHerdAuthorization(recordIdentity: nil)
            : .denied()
    }

    var canInsert: Bool { dataAccessMode.allowsDataMutations && authorization.canInsert }
    var canUpdate: Bool { dataAccessMode.allowsDataMutations && authorization.canUpdate }
    var canDelete: Bool { dataAccessMode.allowsDataMutations && authorization.canDelete }
    var canMutate: Bool { canInsert || canUpdate || canDelete }

    var writeRestrictionMessage: String? {
        guard !canMutate else { return nil }
        if dataAccessMode.isRecoveryMode { return "Storage recovery mode is read-only." }
        switch authorization.role {
        case .revoked: return "Your access to this Herd was removed."
        case .unavailable: return "Write permission for this Herd is unavailable."
        case .owner, .participant: return "This Herd cannot currently be edited."
        }
    }

    func refresh() {
        let latest = dataAccessMode.allowsDataMutations
            ? assembly.selectedHerdAuthorization(recordIdentity: nil)
            : .denied()
        if authorization != latest {
            authorization = latest
        }
    }
}

/// A pending storage route is a nonblocking Home/Settings status, not a
/// substitute for a successfully opened account-bound database.
struct StorageStartupStatus: Equatable {
    let attemptedPreference: ICloudStoragePreference
    var title: String
    var message: String
    var isChecking: Bool
    let canCancelActivation: Bool
    let storeURL: URL?
    var showingLocalHerds = false
    var ownedStoreOffline = false
    var mirroringAuthorization: CloudMirroringAuthorization?
    var verifyOnAppearance = false

    var canResumeMirroring: Bool { mirroringAuthorization != nil }
    var canCheckConnection: Bool {
        ICloudStoragePreference.isSupportedByBuild &&
            showingLocalHerds && attemptedPreference.isEnabled && storeURL != nil
    }
}

/// One observable application service supplies storage status to Settings and
/// the Herd chooser. Its snapshot contains no repository or transport objects.
@MainActor
@Observable
final class StorageActivityController {
    private(set) var snapshot: StorageActivitySnapshot
    let activePreference: ICloudStoragePreference
    private(set) var restartRequested = false
    private(set) var isRetrying = false
    var startupStatus: StorageStartupStatus?

    @ObservationIgnored private let assembly: any PersistenceAssembly
    @ObservationIgnored private let retryStorage: @MainActor () async -> Void
    @ObservationIgnored private let mutationCenter: ApplicationMutationCenter

    init(
        assembly: any PersistenceAssembly, activePreference: ICloudStoragePreference,
        mutationCenter: ApplicationMutationCenter,
        startupStatus: StorageStartupStatus? = nil, retryStorage: @escaping @MainActor () async -> Void = {}
    ) {
        self.assembly = assembly
        self.activePreference = activePreference
        self.mutationCenter = mutationCenter
        self.startupStatus = startupStatus
        self.retryStorage = retryStorage
        snapshot = assembly.storageActivity
    }

    var canRestoreOwnedBackup: Bool {
        !activePreference.isEnabled && startupStatus == nil && assembly.canRestoreOwnedBackup
    }

    func makeOwnedBackup() async throws -> Data {
        try await assembly.makeOwnedBackup()
    }

    func restoreOwnedBackup(_ archive: HerdBackupArchive) async throws -> HerdBackupRestoreResult {
        guard canRestoreOwnedBackup else { throw HerdBackupError.pauseSynchronization }
        let result = try await assembly.restoreOwnedBackup(archive)
        mutationCenter.recordSuccessfulMutation(reason: .herd)
        refresh()
        return result
    }

    func requiresRestart(for preference: ICloudStoragePreference) -> Bool {
        (startupStatus?.attemptedPreference ?? activePreference) != preference
    }

    func retryPendingStorage() {
        guard startupStatus?.isChecking != true, !isRetrying else { return }
        isRetrying = true
        Task { @MainActor in
            defer { isRetrying = false; refresh() }
            await retryStorage()
        }
    }

    /// The existing runtime owns storage changes; confirmation requests a
    /// restart only if the persisted choice differs from the current attempt.
    func requestRestartIfNeeded(for preference: ICloudStoragePreference) -> Bool {
        guard requiresRestart(for: preference) else { return false }
        restartRequested = true
        return true
    }

    func refresh() {
        let latest = assembly.storageActivity
        if latest != snapshot {
            snapshot = latest
        }
    }
}

/// One owner-only roster presentation per scene. Selection changes discard it.
@MainActor
@Observable
final class HerdSharingController {
    struct Presentation: Identifiable {
        let id: UUID
        let root: URL
        var roster: HerdSharingRoster
    }

    private(set) var graphVerification: HerdGraphVerification?
    private var verificationGeneration = UUID()
    private(set) var isStopping = false
    private(set) var isLeaving = false
    private(set) var isPreparing = false
    var presentation: Presentation?
    var errorMessage: String?
    @ObservationIgnored private let assembly: any PersistenceAssembly

    init(assembly: any PersistenceAssembly) {
        self.assembly = assembly
    }

    func verifyGraph(enabled: Bool) async {
        let generation = UUID()
        verificationGeneration = generation
        graphVerification = enabled ? .checking : nil
        guard enabled else { return }
        do {
            // Coalesce local-save, remote-history and storage-event bursts.
            try await Task.sleep(for: .milliseconds(300))
            let result = try await assembly.verifySelectedHerdGraph()
            try Task.checkCancellation()
            guard verificationGeneration == generation else { return }
            graphVerification = result
        } catch is CancellationError {
            return
        } catch {
            guard verificationGeneration == generation, !Task.isCancelled else { return }
            switch error as? CoreDataHerdSharingError {
            case .invalidGraph, .conflictingMembership: graphVerification = .inconsistent
            default: graphVerification = .unavailable
            }
        }
    }

    func stop(expectedRoot: URL, onChange: @escaping @MainActor () -> Void) async {
        guard !isStopping, !isLeaving, !isPreparing, presentation == nil else { return }
        isStopping = true
        defer { isStopping = false }
        do {
            try await assembly.stopSelectedHerdSharing(expectedRoot: expectedRoot)
        } catch {
            errorMessage = "Could not remove all participant access. Refresh sharing information before retrying. \(error.localizedDescription)"
        }
        onChange()
    }

    func leave(onChange: @escaping @MainActor () -> Void) async {
        guard !isLeaving, !isPreparing else { return }
        isLeaving = true
        defer { isLeaving = false }
        do {
            try await assembly.leaveSelectedHerd()
        } catch {
            errorMessage = error.localizedDescription
        }
        onChange()
    }

    func open(root: URL, onChange: @escaping @MainActor @Sendable () -> Void) async {
        guard !isPreparing, !isStopping, !isLeaving, presentation == nil else { return }
        isPreparing = true
        defer { isPreparing = false }
        do {
            let roster = try await assembly.manageSelectedHerdSharing(expectedRoot: root, action: .load)
            try Task.checkCancellation()
            presentation = Presentation(id: UUID(), root: root, roster: roster)
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        onChange()
    }

    @discardableResult
    func update(
        _ action: HerdSharingAction, waitForInvitationLink: Bool = false,
        onChange: @escaping @MainActor () -> Void
    ) async -> HerdSharingRoster? {
        guard let session = presentation, !isPreparing, !isStopping, !isLeaving else { return nil }
        isPreparing = true
        defer { isPreparing = false; onChange() }
        do {
            var roster = try await updateRoster(action, session: session)
            if waitForInvitationLink {
                // A participant is saved only once. Refresh the existing share
                // if the server has not supplied its URL yet.
                for _ in 0..<3 {
                    guard roster.invitationDelivery == .waitingForLink else { break }
                    try await Task.sleep(for: .milliseconds(500))
                    roster = try await updateRoster(.load, session: session)
                }
            }
            return roster
        } catch is CancellationError {
            return nil
        } catch {
            guard presentation?.id == session.id else { return nil }
            // A failed export can leave a changed server roster. Discard the
            // stale link and reload before allowing any further operations.
            presentation = nil
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func updateRoster(_ action: HerdSharingAction, session: Presentation) async throws -> HerdSharingRoster {
        try Task.checkCancellation()
        guard presentation?.id == session.id else { throw CancellationError() }
        let roster = try await assembly.manageSelectedHerdSharing(expectedRoot: session.root, action: action)
        guard presentation?.id == session.id else { throw CancellationError() }
        // Keep successful server changes visible even if delivery was cancelled.
        presentation?.roster = roster
        try Task.checkCancellation()
        return roster
    }
}
