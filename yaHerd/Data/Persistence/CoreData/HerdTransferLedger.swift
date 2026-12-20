import Foundation

/// Cloud identity belongs to a transfer session, never to the owned database.
/// The adapter is scoped to an existing verified account and environment.
struct HerdTransferScope: Codable, Equatable, Sendable {
    let accountDigest: Data
    let environment: String
    let storeIdentity: String
    let shared: Bool

    // Removed participant zones are retained as tombstones until an explicit
    // invitation is accepted. Owned removals still need deletion recovery.
    func tracksOutstandingZone(removed: Bool, permanentlyDeleted: Bool) -> Bool {
        !permanentlyDeleted && !(shared && removed)
    }
}

/// Values exposed to the local reconciliation transaction. Missing graphs
/// are explicitly distinguished from complete remote graphs or lost access.
struct HerdTransferSnapshot: Sendable {
    let zone: HerdTransferZone
    let acknowledged: HerdRecordGraph?
    let previouslyQueued: HerdRecordGraph?
    let unacknowledged: Set<HerdRecordIdentity>
    let remote: HerdRecordGraph?
    let revision: [String: String]
    let removed: Bool
    let fetched: Bool
    let blocked: Bool
    let failure: String?
}

enum HerdTransferError: LocalizedError, Equatable, Sendable {
    case unavailable
    case invalidState
    case staleVersion
    case remoteRemoved
    case incompleteRemoteGraph
    case oversizedRecord
    case stalled

    var errorDescription: String? {
        switch self {
        case .unavailable: "iCloud synchronization is not authorized."
        case .invalidState: "The synchronization state could not be verified. Local records were retained."
        case .staleVersion: "iCloud records changed during reconciliation. Retry synchronization."
        case .remoteRemoved: "The remote Herd is no longer available. Local records were retained."
        case .incompleteRemoteGraph: "The remote Herd has not finished downloading."
        case .oversizedRecord: "A record exceeds the supported iCloud transfer size."
        case .stalled: "iCloud stopped responding. Local changes were retained; synchronization can be retried."
        }
    }
}


/// A tombstone is saved as a record rather than a blind CloudKit deletion.
/// It retains the change tag so an offline delete cannot erase a competing edit.
struct HerdTransferValue: Codable, Equatable, Sendable {
    let identity: HerdRecordIdentity
    let record: HerdRecord?

    static let maxPayloadBytes = 750_000

    var recordName: String { identity.entity + "." + identity.id.uuidString }
}

struct HerdTransferVersion: Codable, Equatable, Sendable {
    let value: HerdTransferValue
    let systemFields: Data
    let changeTag: String
}

struct HerdTransferPending: Codable, Equatable, Sendable {
    let value: HerdTransferValue
    /// The exact remote version against which the application reconciled.
    let expectedChangeTag: String?
}

struct HerdTransferZoneState: Codable, Equatable, Sendable {
    var remote: [String: HerdTransferVersion] = [:]
    var pending: [String: HerdTransferPending] = [:]
    var acknowledged: HerdRecordGraph?
    var queuedGraph: HerdRecordGraph?
    // Confirmed values of an unfinished first publication, including
    // tombstones. Preserve evidence across local edits and lost send replies.
    var initialPublicationBase: [String: HerdTransferValue] = [:]
    var removed = false
    var permanentlyDeleted: Bool?
    var fetched = false
    var mayCreate = false
    var blocked = false
    // Durable until a fresh engine has completed and validated the whole zone.
    var refreshRequired: Bool?
    // Only a validated whole-zone refresh can establish an empty zone.
    // An older ledger or an incremental completion alone is not proof.
    var emptyZoneConfirmed: Bool?
    var failure: String?
}

extension HerdTransferZoneState {
    /// The database cursor is independent of the application's per-zone
    /// completion flag. An incomplete existing zone must be fetched anew.
    mutating func requireRefreshForIncompleteFetch() -> Bool {
        guard !fetched, !removed, !blocked, refreshRequired != true else { return false }
        refreshRequired = true
        return true
    }

    /// Called only for an inventoried, unshared owned zone without a local
    /// graph. Never discard a publication, baseline or deletion evidence.
    mutating func reconcileUnpublishedZone() -> Bool {
        guard fetched, !removed, permanentlyDeleted != true, !blocked, refreshRequired != true,
              remote.isEmpty, acknowledged == nil, pending.isEmpty,
              queuedGraph == nil, initialPublicationBase.isEmpty else { return false }
        guard emptyZoneConfirmed == true else {
            fetched = false
            refreshRequired = true
            return false
        }
        failure = nil
        return true
    }

    /// A successful engine request is not an acknowledgement of every
    /// record in its batch. Obtain a fresh snapshot for unconfirmed writes
    /// rather than relying on an incremental cursor or resending blindly.
    mutating func requireRefreshForUnconfirmedSend(_ name: String) -> Bool {
        guard pending[name] != nil, !removed, !blocked, failure == nil else { return false }
        guard refreshRequired != true else { return false }
        fetched = false
        refreshRequired = true
        return true
    }

    /// The next publication batch may contain only current versions. Do
    /// not publish a new root until all other pending changes are acknowledged.
    var sendableRecordNames: [String] {
        pending.keys.filter(isSendableRecord)
    }

    func isSendableRecord(_ name: String) -> Bool {
        guard fetched, !removed, !blocked, failure == nil, refreshRequired != true,
              let change = pending[name], remote[name]?.changeTag == change.expectedChangeTag else { return false }
        return change.value.identity.entity != "Herd" || remote[name] != nil || pending.count == 1
    }

    static func pendingChanges(
        for records: [HerdRecordIdentity: HerdRecord],
        against previous: [String: HerdTransferVersion]
    ) throws -> [String: HerdTransferPending] {
        var pending: [String: HerdTransferPending] = [:]
        for record in records.values {
            let value = HerdTransferValue(identity: record.identity, record: record)
            if previous[value.recordName]?.value != value {
                guard try JSONEncoder().encode(value).count <= HerdTransferValue.maxPayloadBytes else {
                    throw HerdTransferError.oversizedRecord
                }
                pending[value.recordName] = HerdTransferPending(
                    value: value, expectedChangeTag: previous[value.recordName]?.changeTag
                )
            }
        }
        for (name, version) in previous where version.value.record != nil && records[version.value.identity] == nil {
            guard version.value.identity.entity != "Herd" else {
                throw HerdTransferError.remoteRemoved
            }
            pending[name] = HerdTransferPending(
                value: HerdTransferValue(identity: version.value.identity, record: nil),
                expectedChangeTag: version.changeTag
            )
        }
        return pending
    }

    /// Finish only a proven interrupted upload. An invalid remote graph is
    /// never imported or used as a new reconciliation ancestor.
    func interruptedUpdatePending(herdID: UUID) throws -> [String: HerdTransferPending]? {
        guard fetched, !removed, !blocked, refreshRequired != true,
              let base = acknowledged, let queued = queuedGraph, !pending.isEmpty else { return nil }
        let records = remote.values.compactMap(\.value.record)
        let remoteGraph = HerdRecordGraph.canonical(herdID: herdID, records: records)
        guard (try? remoteGraph.indexedRecords()) == nil else { return nil }
        guard try Self.matchesInterruptedUpdate(
            base: base, queued: queued, remote: remoteGraph,
            pending: Set(pending.values.map(\.value.identity))
        ) else { return nil }
        // Physical disappearance is not an application tombstone.
        guard base.records.allSatisfy({
            remote[HerdTransferValue(identity: $0.identity, record: nil).recordName] != nil
        }) else { return nil }
        let queuedRecords = try queued.indexedRecords()
        var remaining = pending
        for (name, change) in pending {
            guard name == change.value.recordName,
                  change.value.record == queuedRecords[change.value.identity] else { return nil }
            if remote[name]?.value == change.value {
                remaining.removeValue(forKey: name)
            } else if remote[name]?.changeTag != change.expectedChangeTag {
                return nil
            }
        }
        guard !remaining.isEmpty else { return nil }
        return remaining
    }

    private static func matchesInterruptedUpdate(
        base: HerdRecordGraph, queued: HerdRecordGraph, remote: HerdRecordGraph,
        pending: Set<HerdRecordIdentity>
    ) throws -> Bool {
        guard base.herdID == queued.herdID, queued.herdID == remote.herdID else { return false }
        let prior = try base.indexedRecords()
        let desired = try queued.indexedRecords()
        var downloaded: [HerdRecordIdentity: HerdRecord] = [:]
        for record in remote.records {
            guard downloaded.updateValue(record, forKey: record.identity) == nil else { return false }
        }
        guard downloaded[remote.rootIdentity] != nil else { return false }
        let identities = Set(prior.keys).union(desired.keys).union(downloaded.keys)
        guard pending.isSubset(of: identities) else { return false }
        return identities.allSatisfy { identity in
            downloaded[identity] == desired[identity] ||
                (pending.contains(identity) && downloaded[identity] == prior[identity])
        }
    }
}

extension HerdTransferZoneState {
    mutating func completeRefresh(records: [String: HerdTransferVersion], herdID: UUID, shared: Bool) {
        // A previously observed record must still exist as a live value or
        // tombstone. A missing record is not an authorized application edit.
        guard Set(remote.keys).isSubset(of: Set(records.keys)) else {
            markPhysicalDeletion()
            return
        }
        guard validatesRefresh(records: records, herdID: herdID, shared: shared) else { return }
        remote = records
        emptyZoneConfirmed = records.isEmpty ? true : nil
        fetched = true
        blocked = false
        refreshRequired = nil
        if !records.isEmpty { mayCreate = false }
        failure = nil
        // Reconciliation alone advances the ancestor and pending writes.
    }

    private func validatesRefresh(records: [String: HerdTransferVersion], herdID: UUID, shared: Bool) -> Bool {
        if records.isEmpty && acknowledged == nil { return true }
        let live = records.values.compactMap { $0.value.record }
        let root = HerdRecordIdentity(entity: "Herd", id: herdID)
        if live.contains(where: { $0.identity == root }) {
            let graph = HerdRecordGraph.canonical(herdID: herdID, records: live)
            if (try? graph.indexedRecords()) != nil { return true }
            // A root-present graph can be temporarily invalid during a
            // bounded upload. Apply the same proof used for incremental
            // recovery, without clearing the durable pending changes.
            var refreshed = self
            refreshed.remote = records
            refreshed.fetched = true
            refreshed.blocked = false
            refreshed.refreshRequired = nil
            return (try? refreshed.interruptedUpdatePending(herdID: herdID)) != nil
        }
        // Initial publication is root-last. Only durable evidence of our
        // own unfinished publication can authorize its resumption.
        let rootName = HerdTransferValue(identity: root, record: nil).recordName
        guard !shared, acknowledged == nil, let queued = queuedGraph, queued.herdID == herdID,
              let pendingRoot = pending[rootName], pendingRoot.expectedChangeTag == nil,
              let queuedRoot = (try? queued.indexedRecords())?[root],
              pendingRoot.value.record == queuedRoot,
              Set(initialPublicationBase.keys).isSubset(of: Set(records.keys)) else { return false }
        return records.allSatisfy { name, version in
            version.value == initialPublicationBase[name] || version.value == pending[name]?.value
        }
    }

    mutating func accept(_ version: HerdTransferVersion, isAcknowledgement: Bool) throws {
        guard !removed else { throw HerdTransferError.remoteRemoved }
        let value = version.value
        remote[value.recordName] = version
        emptyZoneConfirmed = nil
        mayCreate = false
        guard isAcknowledgement, pending[value.recordName]?.value == value else { return }
        if acknowledged == nil, value.identity.entity != "Herd" {
            initialPublicationBase[value.recordName] = value
        }
        pending.removeValue(forKey: value.recordName)
        guard pending.isEmpty else { return }
        guard let sent = queuedGraph else { throw HerdTransferError.invalidState }
        _ = try sent.indexedRecords()
        // Only the graph actually queued by the local transaction is acknowledged.
        acknowledged = sent
        queuedGraph = nil
        initialPublicationBase = [:]
    }

    mutating func markPhysicalDeletion() {
        emptyZoneConfirmed = nil
        blocked = true
        refreshRequired = nil
        failure = "A remote record was removed outside yaHerd."
    }

    mutating func markUnavailable() {
        emptyZoneConfirmed = nil
        blocked = true
        refreshRequired = nil
        failure = "The remote Herd or record is unavailable."
    }
}
