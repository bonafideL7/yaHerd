import Foundation

/// One session per local runtime. All share operations and synchronization
/// passes are serialized at this boundary, while local editing stays free.
actor HerdReplicationSession {
    private let contextFactory: CoreDataContextFactory
    private let access: HerdReplicationAccess
    private struct Active: Sendable {
        let generation: UInt64
        let owned: HerdRecordTransport
        let shared: HerdRecordTransport
    }
    private var active: Active?
    private var busy = false
    private var stopped = false

    init(contextFactory: CoreDataContextFactory, access: HerdReplicationAccess) {
        self.contextFactory = contextFactory
        self.access = access
    }

    private func prepare() async throws -> Active {
        guard !stopped else { throw HerdTransferError.unavailable }
        let generation = access.generation
        if let active, active.generation == generation, access.isAuthorized(generation),
           await active.owned.canReuse, await active.shared.canReuse {
            do {
                try await active.owned.verifySession()
            } catch HerdTransferError.stalled {
                // An undrained owned engine cannot authorize new owned
                // operations, but must not starve the independent shared scope.
                try await active.shared.verifySession()
            }
            return active
        }
        if let active {
            let ownedStopped = await active.owned.stop()
            let sharedStopped = await active.shared.stop()
            guard ownedStopped, sharedStopped else { throw HerdTransferError.stalled }
            self.active = nil
        }
        let authorization = try await CloudKitStoreAccountBinding.authorizeReplication(
            at: access.privateURL, expected: access.initialAuthorization
        )
        guard !stopped else { throw CancellationError() }
        try access.establish(authorization, generation: generation)
        let projection = access
        let isCurrent: @Sendable () -> Bool = {
            projection.isAuthorized(generation)
        }
        let invalidate: @Sendable () -> Void = {
            projection.invalidate(generation: generation)
        }
        let owned = try HerdRecordTransport(
            storeURL: access.privateURL, storeIdentity: access.ownedStoreID, authorization: authorization,
            shared: false, authorizationIsCurrent: isCurrent, accountInvalidated: invalidate
        )
        let shared = try HerdRecordTransport(
            storeURL: access.privateURL, storeIdentity: access.sharedStoreID, authorization: authorization,
            shared: true, authorizationIsCurrent: isCurrent, accountInvalidated: invalidate
        )
        let created = Active(generation: generation, owned: owned, shared: shared)
        active = created
        return created
    }

    func synchronize(userInitiated: Bool = false) async {
        if userInitiated {
            ReliabilityLog.replicationEvent("replication-manual-retry", detail: busy ? "waiting for active operation" : "starting")
            do { try await acquireInteractive() }
            catch {
                ReliabilityLog.replicationFailure("replication-manual-retry-aborted", error: error)
                return
            }
        } else {
            guard !busy, !stopped else { return }
            busy = true
        }
        defer { busy = false }
        let start = Date()
        let generation = access.generation
        access.beginSynchronization(start: start, generation: generation)
        defer { access.endSynchronization(generation: generation) }
        var ownedState: HerdImportState = .failed
        var sharedState: HerdImportState = .failed
        var ownedIssue: CloudStoreActivity.Issue?
        var sharedIssue: CloudStoreActivity.Issue?
        var verificationError: CloudKitStoreAccessError?
        do {
            ReliabilityLog.replicationEvent("replication-session-preparing")
            let session = try await prepare()
            ReliabilityLog.replicationEvent("replication-session-prepared")
            let owned = HerdReplicationPass(contextFactory: contextFactory, transport: session.owned, access: access, shared: false)
            let shared = HerdReplicationPass(contextFactory: contextFactory, transport: session.shared, access: access, shared: true)
            do {
                let result = try await owned.synchronize(generation: session.generation)
                ownedState = result.state
                ownedIssue = result.issue
            } catch is CancellationError { throw CancellationError() }
              catch {
                ownedIssue = .classify(error)
                ReliabilityLog.replicationFailure("owned-replication", error: error)
            }
            do {
                let result = try await shared.synchronize(generation: session.generation)
                sharedState = result.state
                sharedIssue = result.issue
            } catch is CancellationError { throw CancellationError() }
              catch {
                sharedIssue = .classify(error)
                ReliabilityLog.replicationFailure("shared-replication", error: error)
            }
        } catch is CancellationError {
            ReliabilityLog.replicationEvent("replication-session-cancelled")
            return
        } catch {
            verificationError = error as? CloudKitStoreAccessError
            ownedIssue = .classify(error)
            sharedIssue = ownedIssue
            if let account = verificationError,
               account == .differentAccount || account == .accountUnavailable {
                access.invalidate(generation: generation, verificationError: account)
            }
            ReliabilityLog.replicationFailure("replication-session", error: error)
        }
        let olderOwned = await active?.owned.olderCloudFormatPresent ?? false
        let olderShared = await active?.shared.olderCloudFormatPresent ?? false
        access.report(start: start, owned: ownedState, shared: sharedState,
                      olderCloudFormatPresent: olderOwned || olderShared, generation: generation,
                      verificationError: verificationError, ownedIssue: ownedIssue, sharedIssue: sharedIssue)
        contextFactory.historyWakeups?.requestProcessing()
    }

    private func acquireInteractive() async throws {
        while busy && !stopped {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard !stopped else { throw HerdTransferError.unavailable }
        try Task.checkCancellation()
        busy = true
    }

    func discover(root: URL) async throws -> HerdShareDiscovery {
        try await acquireInteractive()
        defer { busy = false }
        let session = try await prepare()
        let id = try await contextFactory.replicationOwnedHerdID(root: root)
        let zone = HerdTransferZone.owned(id)
        let metadata = try await session.owned.membership(zone)
        try access.remember(.init(zone: zone, metadata: metadata), root: root, generation: session.generation)
        return metadata.access == .owner ? .existing(membership: .complete) : .unshared
    }

    func prepare(root: URL) async throws -> HerdShareDiscovery {
        try await acquireInteractive()
        defer { busy = false }
        let session = try await prepare()
        let id = try await contextFactory.replicationOwnedHerdID(root: root)
        let zone = HerdTransferZone.owned(id)
        guard let capture = try await contextFactory.captureReplicationHerd(id, shared: false),
              capture.root == root else { throw HerdRepositoryError.missingHerd }
        let metadata = try await session.owned.prepareShare(zone, local: capture.graph)
        try access.remember(.init(zone: zone, metadata: metadata), root: root, generation: session.generation)
        return .existing(membership: .complete)
    }

    func manage(root: URL, action: HerdSharingAction) async throws -> HerdSharingRoster {
        try await acquireInteractive()
        defer { busy = false }
        let session = try await prepare()
        let id = try await contextFactory.replicationOwnedHerdID(root: root)
        let zone = HerdTransferZone.owned(id)
        let (roster, metadata) = try await session.owned.manageShare(zone, action: action)
        try access.remember(.init(zone: zone, metadata: metadata), root: root, generation: session.generation)
        return roster
    }

    func accept(_ invitation: HerdInvitation) async throws {
        try await acquireInteractive()
        defer { busy = false }
        let session = try await prepare()
        _ = try await session.shared.accept(invitation)
        guard access.isAuthorized(session.generation) else { throw HerdInvitationError.accountUnavailable }
    }
    
    func deleteOwnedHerd(id: UUID, root: URL) async throws {
        try await acquireInteractive()
        defer { busy = false }
        
        let session = try await prepare()
        
        let ownedID = try await contextFactory.replicationOwnedHerdID(
            root: root
        )
        
        guard ownedID == id else {
            throw HerdRepositoryError.deletionNotAuthorized
        }
        
        guard access.isAuthorized(session.generation) else {
            throw HerdRepositoryError.accountUnavailable
        }
        
        // Validate the exact graph before writing the irreversible marker.
        guard let capture = try await contextFactory.captureReplicationHerd(id, shared: false),
              capture.root == root else { throw HerdRepositoryError.deletionNotAuthorized }
        try await session.owned.deleteOwnedZone(.owned(id))
        
        do {
            try await contextFactory.deleteOwnedHerdRecords(
                id: id, root: root, access: access, generation: session.generation
            )
        } catch {
            ReliabilityLog.replicationFailure("herd-deletion-local-cleanup", error: error)
            throw HerdRepositoryError.deletionPending
        }
        do {
            try access.forgetDeletedOwnedZone(.owned(id), generation: session.generation)
        } catch {
            // The local and cloud records are gone. Retry metadata cleanup
            // during reconciliation rather than reporting a failed deletion.
            ReliabilityLog.replicationFailure("herd-deletion-metadata-cleanup", error: error)
        }
    }

    func leave(root: URL) async throws {
        try await acquireInteractive()
        defer { busy = false }
        let session = try await prepare()
        guard let member = access.member(root, generation: session.generation),
              member.metadata.access == .readOnly || member.metadata.access == .readWrite else {
            throw HerdInvitationError.invalid
        }
        try await session.shared.leave(member.zone)
        try access.removeAccess(to: member.zone, generation: session.generation)
    }

    func stop() async -> Bool {
        stopped = true
        if let active {
            let ownedStopped = await active.owned.stop()
            let sharedStopped = await active.shared.stop()
            guard ownedStopped, sharedStopped else { return false }
        }
        active = nil
        return true
    }
}
