import Foundation

/// A synchronization pass reconciles one database scope. The same record
/// mapper and transaction boundary are used for owned and participant data.
actor HerdReplicationPass {
    private let contextFactory: CoreDataContextFactory
    private let transport: HerdRecordTransport
    private let access: HerdReplicationAccess
    private let shared: Bool

    init(contextFactory: CoreDataContextFactory, transport: HerdRecordTransport, access: HerdReplicationAccess, shared: Bool) {
        self.contextFactory = contextFactory
        self.transport = transport
        self.access = access
        self.shared = shared
    }

    private func recoverOwnedDeletion(_ zone: HerdTransferZone, generation: UInt64) async throws -> Bool {
        guard !shared else { return false }
        guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
        guard try await transport.reconcileOwnedDeletion(zone) else { return false }
        try await contextFactory.deleteOwnedHerdRecords(
            id: zone.herdID, root: nil, access: access, generation: generation
        )
        try access.forgetDeletedOwnedZone(zone, generation: generation)
        return true
    }

    private func prepareOwnedZones(generation: UInt64) async throws -> CloudStoreActivity.Issue? {
        guard !shared else { return nil }
        var issue: CloudStoreActivity.Issue?
        let localIDs = try await contextFactory.replicationHerdIDs(shared: false)
        let known = Set(await transport.knownZones())
        for id in localIDs where !known.contains(.owned(id)) {
            try await transport.register(.owned(id), allowCreation: true)
        }
        // Resume known interrupted removals before fetching. Other zones
        // are checked after discovery and before any local import.
        for zone in known {
            guard await transport.isRemoved(zone) else { continue }
            do {
                _ = try await recoverOwnedDeletion(zone, generation: generation)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issue = .combining(issue, .classify(error))
                ReliabilityLog.replicationFailure("herd-deletion-recovery", error: error, scope: shared ? "shared" : "owned")
            }
        }
        return issue
    }

    func synchronize(generation: UInt64) async throws -> (state: HerdImportState, issue: CloudStoreActivity.Issue?) {
        guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
        ReliabilityLog.replicationEvent("replication-pass-started", detail: shared ? "shared" : "owned")
        var issue = try await prepareOwnedZones(generation: generation)
        guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
        try await transport.fetch()
        var pendingFailures = Set<UUID>()
        var writable = Set<HerdTransferZone>()
        for zone in await transport.knownZones() {
            try Task.checkCancellation()
            guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
            var localGraph: HerdRecordGraph?
            var remoteGraph: HerdRecordGraph?
            var phase = "membership"
            do {
                guard shared || zone == .owned(zone.herdID) else { throw HerdTransferError.invalidState }
                if try await recoverOwnedDeletion(zone, generation: generation) {
                    continue
                }
                if await transport.isRemoved(zone) {
                    if shared {
                        // Complete local permission revocation before treating the
                        // retained zone tombstone as terminal. Never reimport it.
                        try access.removeAccess(to: zone, generation: generation)
                        continue
                    }
                    throw HerdTransferError.remoteRemoved
                }

                let membership = try await transport.membership(zone)
                if shared, membership.access != .readOnly && membership.access != .readWrite {
                    try access.removeAccess(to: zone, generation: generation)
                    try await transport.recordSharedAccessRemoval(zone)
                    continue
                }
                phase = "local-capture"
                let capture = try await contextFactory.captureReplicationHerd(zone.herdID, shared: shared)
                let local = capture?.graph
                localGraph = local
                if shared, let root = capture?.root {
                    // A cached root must belong to this exact remote zone;
                    // a UUID collision must never grant another owner's data.
                    guard access.recordedZone(zone.herdID) == zone else { throw HerdRecordError.invalidIdentity }
                    if let member = access.recordedMember(root) {
                        guard member.zone == zone else { throw HerdRecordError.invalidIdentity }
                        try access.remember(.init(zone: zone, metadata: membership), root: root, generation: generation)
                    }
                }

                phase = "pending-publication"
                if !shared, try await transport.resumeInitialPublication(zone, local: local) {
                    access.recordConflict(nil, for: zone, shared: shared, generation: generation)
                    writable.insert(zone)
                    continue
                }
                if local != nil, (!shared || membership.access == .readWrite),
                   try await transport.resumeInterruptedUpdate(zone) {
                    writable.insert(zone)
                    continue
                }
                phase = "remote-snapshot"
                let snapshot = try await transport.snapshot(for: zone)
                remoteGraph = snapshot.remote
                guard !snapshot.removed, !snapshot.blocked else { throw HerdTransferError.remoteRemoved }
                guard snapshot.fetched else { throw HerdTransferError.incompleteRemoteGraph }
                phase = "merge"
                if local == nil, snapshot.remote == nil, snapshot.acknowledged == nil {
                    access.recordConflict(nil, for: zone, shared: shared, generation: generation)
                    if !shared, membership == .noCachedShare,
                       try await transport.reconcileUnpublishedOwnedZone(zone) {
                        continue
                    }
                }
                let desired = try snapshot.reconciledGraph(local: local, shared: shared)
                try await transport.verifySession()
                guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
                if shared {
                    try access.reserveSharedZone(zone, generation: generation)
                }
                phase = "local-apply"
                let root: URL
                if local != desired {
                    if try await recoverOwnedDeletion(zone, generation: generation) {
                        continue
                    }
                    root = try await contextFactory.applyReplicationHerd(
                        desired, replacing: local, shared: shared, access: access, generation: generation
                    )
                } else if let existing = capture?.root {
                    root = existing
                } else { throw HerdRecordError.invalidGraph }

                try access.remember(.init(zone: zone, metadata: membership), root: root, generation: generation)
                phase = "queue"
                try await transport.queue(local: desired, against: snapshot)
                access.recordConflict(nil, for: zone, shared: shared, generation: generation)
                if !shared || membership.access == .readWrite { writable.insert(zone) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                pendingFailures.insert(zone.herdID)
                if (error as? HerdTransferError) != .incompleteRemoteGraph,
                   (error as? HerdTransferError) != .staleVersion,
                   (error as? HerdRecordError) != .staleLocalGraph {
                    issue = .combining(issue, .classify(error))
                }
                if let recordError = error as? HerdRecordError,
                   case .conflict(let identity, let property) = recordError {
                    access.recordConflict(
                        HerdReconciliationConflict(
                            herdID: zone.herdID, record: identity, property: property,
                            local: localGraph, remote: remoteGraph
                        ), for: zone, shared: shared, generation: generation
                    )
                }
                try await transport.suspend(zone, reason: error.localizedDescription)
                ReliabilityLog.replicationFailure("herd-reconciliation-" + phase, error: error, scope: shared ? "shared" : "owned")
            }
        }
        guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
        try await transport.send(allowedZones: writable)
        if !shared {
            // The sender rechecks markers during upload. Finish deletions it
            // observed before reporting the scope's synchronization status.
            for zone in writable {
                guard await transport.isRemoved(zone) else { continue }
                do {
                    _ = try await recoverOwnedDeletion(zone, generation: generation)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    pendingFailures.insert(zone.herdID)
                    issue = .combining(issue, .classify(error))
                    ReliabilityLog.replicationFailure("herd-deletion-recovery", error: error, scope: shared ? "shared" : "owned")
                }
            }
        }
        let pending = Set(await transport.outstandingZones().map(\.herdID))
        issue = .combining(issue, await transport.transferIssue)
        let result: HerdImportState = issue != nil ? .failed :
            (pending.union(pendingFailures).isEmpty ? .complete : .waiting)
        ReliabilityLog.replicationEvent(
            "replication-pass-result",
            detail: "\(shared ? "shared" : "owned") state=\(result) outstandingHerds=\(pending.count)" +
                " reconciliationFailures=\(pendingFailures.count) writableZones=\(writable.count)"
        )
        return (result, issue)
    }
}

extension HerdTransferSnapshot {
    func reconciledGraph(local: HerdRecordGraph?, shared: Bool) throws -> HerdRecordGraph {
        switch (local, remote, acknowledged) {
        case (nil, nil, nil):
            throw HerdTransferError.incompleteRemoteGraph
        case (let local?, nil, nil) where !shared:
            return local
        case (nil, let remote?, nil):
            return remote
        case (let local?, let remote?, let base?):
            return try HerdRecordGraph.reconcile(
                base: base, local: local, remote: remote,
                previouslyQueued: previouslyQueued, unacknowledged: unacknowledged
            )
        case (let local?, let remote?, nil) where local == remote:
            return local
        default:
            throw HerdRecordError.conflict(.init(entity: "Herd", id: zone.herdID), "baseline")
        }
    }
}

