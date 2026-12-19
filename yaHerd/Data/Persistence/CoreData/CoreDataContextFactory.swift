@preconcurrency import CoreData
import Synchronization
import Foundation

enum HerdMutationKind: Sendable {
    case insert, update, delete
}

/// Shares only the ability to create fresh private-queue contexts with read actors.
/// The container is kept behind the same checked-Sendable Mutex pattern used by
/// Core Data's write coordinators. No managed object or context is stored here.
final class CoreDataContextFactory: Sendable {
    private let persistence: Mutex<CoreDataPersistentContainer>
    private let recoveryWritesDisabled = Mutex(false)
    // Serialize only the final local commits and the complete read/compare/
    // apply import transaction. No network request or asynchronous wait
    // occurs while this gate is held.
    private let commitGate = Mutex<Void>(())
    private let nativeOperations = Mutex(0)
    private let replicationSession = Mutex<HerdReplicationSession?>(nil)

    var replicationAccess: HerdReplicationAccess? {
        persistence.withLock { $0.replicationAccess }
    }

    private func session() -> HerdReplicationSession? {
        guard let access = replicationAccess else { return nil }
        return replicationSession.withLock {
            if let existing = $0 { return existing }
            let created = HerdReplicationSession(contextFactory: self, access: access)
            $0 = created
            return created
        }
    }

    func synchronizeReplication(userInitiated: Bool = false) async {
        do {
            try beginNativeOperation()
            defer { endNativeOperation() }
            await session()?.synchronize(userInitiated: userInitiated)
        } catch { }
    }

    func stopReplication() async -> Bool {
        guard let session = replicationSession.withLock({ $0 }) else { return true }
        guard await session.stop() else { return false }
        replicationSession.withLock { $0 = nil }
        return true
    }
    private let lastLocalSave = Mutex<Date?>(nil)
    private let localSaveObserver = Mutex<(any NSObjectProtocol)?>(nil)
    // Only this running process can claim its own published local saves.
    // Older or unknown authors are processed conservatively.
    let localTransactionAuthor = "yaHerd.local." + UUID().uuidString

    var historyWakeups: CoreDataHistoryWakeups? {
        persistence.withLock { $0.historyWakeups }
    }

    func beginRuntimeReload() {
        persistence.withLock { $0.beginRuntimeReload() }
    }

    @concurrent
    func closeForRuntimeReload() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        repeat {
            let result = persistence.withLock { container -> Bool? in
                guard nativeOperations.withLock({ $0 == 0 }) else { return nil }
                return container.closeRetiredStoresIfIdle()
            }
            if let result { return result }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch { return false }
        } while clock.now < deadline
        return false
    }

    // Native share/acceptance callbacks may outlive their initiating views.
    // Count them atomically with the retirement gate before opening a store.
    private func beginNativeOperation() throws {
        try persistence.withLock { container in
            guard !container.isRetiring else { throw HerdRepositoryError.accountUnavailable }
            nativeOperations.withLock { $0 += 1 }
        }
    }

    private func endNativeOperation() {
        nativeOperations.withLock { $0 -= 1 }
    }

    func historyStores() throws -> [CoreDataHistoryStore] {
        try persistence.withLock { container in
            guard !container.isRetiring else { throw HerdRepositoryError.accountUnavailable }
            // Store identity enumeration is independent of notification registration.
            // Runtime consumption is started only when CloudKit wakeups are installed.
            return try container.persistentStoreCoordinator.persistentStores.map { store in
                let identifier: String? = store.identifier
                guard store.type == NSSQLiteStoreType,
                      let identifier, !identifier.isEmpty,
                      let url = store.url, url.isFileURL else {
                    throw CoreDataHistoryError.unidentifiedStore
                }
                return CoreDataHistoryStore(identifier: identifier, url: url)
            }
        }
    }

    func disableRecoveryWrites() {
        recoveryWritesDisabled.withLock { $0 = true }
    }

    private func validateWritableMode() throws {
        guard !recoveryWritesDisabled.withLock({ $0 }),
              persistence.withLock({ $0.accessMode == .readWrite }) else {
            throw CoreDataPersistenceError.readOnlyStore
        }
    }

    func authorization(for selection: HerdSelectionSnapshot, recordIdentity: URL? = nil) -> HerdAuthorization {
        guard !recoveryWritesDisabled.withLock({ $0 }), let herdID = selection.id, let rootIdentity = selection.rootIdentity else { return .denied() }
        do {
            let context = try makeReadContext(expectedHerdRoot: rootIdentity)
            let ids = try context.performAndWait {
                guard let root = try CoreDataLookup().herd(id: herdID, in: context) else {
                    throw HerdRepositoryError.missingHerd
                }
                guard let recordIdentity else { return (root.objectID, root.objectID) }
                guard let recordID = context.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: recordIdentity),
                      let record = try? context.existingObject(with: recordID),
                      !record.isDeleted,
                      recordID == root.objectID ||
                          (record as? any CoreDataHerdOwnedManagedObject)?.herd?.objectID == root.objectID else {
                    throw HerdRepositoryError.missingHerd
                }
                return (root.objectID, recordID)
            }
            return persistence.withLock { $0.authorization(rootID: ids.0, recordID: ids.1) }
        } catch {
            return .denied()
        }
    }

    func sharingMetadata(for objectIDs: [NSManagedObjectID]) -> [NSManagedObjectID: HerdSharingMetadata] {
        persistence.withLock { $0.sharingMetadata(for: objectIDs) }
    }

    func verifyHerdGraph(for selection: HerdSelectionSnapshot) async throws -> HerdGraphVerification {
        try validateHerdAccess()
        guard let id = selection.id, let identity = selection.rootIdentity else { return .unavailable }
        try validateSelectedHerdAccess(rootIdentity: identity)
        let context = try makeReadContext(expectedHerdRoot: identity)
        let graph = try await context.perform {
            let lookup = CoreDataLookup()
            guard let root = try lookup.herd(id: id, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            _ = try root.toSummary()
            let objects = try lookup.objectsForSharing(root: root, in: context)
            return (root.objectID, objects.map(\.objectID))
        }
        try Task.checkCancellation()
        let result = try persistence.withLock {
            try $0.verifyHerdMembership(rootID: graph.0, objectIDs: graph.1)
        }
        try validateSelectedHerdAccess(rootIdentity: identity)
        return result
    }

    func discoverOwnedShare(for selection: HerdSelectionSnapshot) async throws -> HerdShareDiscovery {
        try beginNativeOperation()
        defer { endNativeOperation() }
        guard let session = session() else { throw CoreDataHerdSharingError.notConfigured }
        guard let root = selection.rootIdentity else { throw HerdRepositoryError.missingHerd }
        return try await session.discover(root: root)
    }

    func prepareOwnedShare(for selection: HerdSelectionSnapshot) async throws -> HerdShareDiscovery {
        try beginNativeOperation()
        defer { endNativeOperation() }
        try Task.checkCancellation()
        guard let session = session() else { throw CoreDataHerdSharingError.notConfigured }
        guard let root = selection.rootIdentity else { throw HerdRepositoryError.missingHerd }
        return try await session.prepare(root: root)
    }

    func acceptHerdInvitation(_ invitation: HerdInvitation) async throws {
        try beginNativeOperation()
        defer { endNativeOperation() }
        guard let session = session() else { throw HerdInvitationError.unavailable }
        try await session.accept(invitation)
        historyWakeups?.requestProcessing()
    }

    func importedInvitationRoots(identities: Set<String>, roots: [URL]) throws -> Set<String> {
        guard let access = replicationAccess else { throw HerdInvitationError.accountUnavailable }
        return access.invitationIdentities(roots: roots).intersection(identities)
    }
    
    func deleteOwnedHerd(
        id: UUID,
        rootIdentity: URL
    ) async throws {
        try beginNativeOperation()
        defer { endNativeOperation() }
        
        try Task.checkCancellation()
        try validateWritableMode()
        try validateHerdAccess()
        try validateSelectedHerdAccess(rootIdentity: rootIdentity)
        
        if let session = session() {
            try await session.deleteOwnedHerd(id: id, root: rootIdentity)
        } else {
            // A paused, previously bound store may still have a cloud copy.
            // Never delete it locally without a durable account-private marker.
            try await deleteOwnedHerdRecords(id: id, root: rootIdentity)
        }
        
        historyWakeups?.requestProcessing()
    }

    func leaveJoinedHerd(rootIdentity: URL) async throws {
        try beginNativeOperation()
        defer { endNativeOperation() }
        guard let session = session() else { throw HerdInvitationError.unavailable }
        try await session.leave(root: rootIdentity)
        historyWakeups?.requestProcessing()
    }

    func manageOwnedSharing(
        rootIdentity: URL, action: HerdSharingAction
    ) async throws -> HerdSharingRoster {
        try beginNativeOperation()
        defer { endNativeOperation() }
        try Task.checkCancellation()
        guard let session = session() else { throw CoreDataHerdSharingError.notConfigured }
        let roster = try await session.manage(root: rootIdentity, action: action)
        historyWakeups?.requestProcessing()
        return roster
    }

    var storageActivity: StorageActivitySnapshot {
        StorageActivitySnapshot(
            lastLocalSave: lastLocalSave.withLock { $0 },
            cloud: persistence.withLock { $0.cloudStorageActivity }
        )
    }

    init(persistence: sending CoreDataPersistentContainer) {
        self.persistence = Mutex(persistence)

        // One observer covers the transaction executor and direct repository
        // saves. The author identifies only this factory's local write contexts.
        // Notifications arrive on the saving context's queue.
        let observer = NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didSaveObjectIDsNotification,
            object: nil, queue: nil
        ) { [weak self] notification in
            guard let self, let context = notification.object as? NSManagedObjectContext,
                  context.transactionAuthor == self.localTransactionAuthor,
                  context.parent == nil else { return }

            let changed = [NSInsertedObjectIDsKey, NSUpdatedObjectIDsKey, NSDeletedObjectIDsKey]
                .contains { key in
                    guard let ids = notification.userInfo?[key] as? Set<NSManagedObjectID> else {
                        return false
                    }
                    return ids.contains { $0.persistentStore?.type == NSSQLiteStoreType }
                }
            guard changed else { return }

            self.lastLocalSave.withLock { $0 = Date() }
            NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil)
        }
        localSaveObserver.withLock { $0 = observer }
    }

    deinit {
        localSaveObserver.withLock { observer in
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }

    var herdImportState: HerdImportState {
        persistence.withLock { $0.herdImportState }
    }

    func makeReadContext(expectedHerdRoot: URL? = nil) throws -> NSManagedObjectContext {
        if let expectedHerdRoot { try validateSelectedHerdAccess(rootIdentity: expectedHerdRoot) }
        let context = try persistence.withLock { container in
            try Self.makePrivateContext(
                name: "CoreDataReadContext",
                using: container
            )
        }
        Self.bind(context, to: expectedHerdRoot)
        return context
    }

    func validateHerdAccess() throws {
        guard !herdImportState.blocksHerdAccess else {
            throw HerdRepositoryError.accountUnavailable
        }
    }

    func validateSelectedHerdAccess(rootIdentity: URL?) throws {
        try persistence.withLock {
            try $0.validateSelectedHerdAccess(rootIdentity: rootIdentity)
        }
    }

    func withCommitGate<Result: Sendable>(_ operation: () throws -> Result) rethrows -> Result {
        try commitGate.withLock { _ in try operation() }
    }

    func replicationStoreIdentity(shared: Bool) throws -> String {
        try validateWritableMode()
        return try persistence.withLock { try $0.replicationStoreIdentity(shared: shared) }
    }

    func replicationHerdIDs(shared: Bool) async throws -> [UUID] {
        let identity = try replicationStoreIdentity(shared: shared)
        let context = try makeReadContext()
        return try await context.perform {
            guard let store = context.persistentStoreCoordinator?.persistentStores.first(where: { $0.identifier == identity }) else {
                throw HerdRecordError.invalidGraph
            }
            try context.setQueryGenerationFrom(.current)
            let request = NSFetchRequest<CDHerd>(entityName: CDHerd.coreDataEntityName)
            request.affectedStores = [store]
            let ids = try context.fetch(request).map { try $0.requiredID() }
            guard Set(ids).count == ids.count else { throw HerdRecordError.invalidIdentity }
            return ids
        }
    }

    var canRestoreOwnedBackup: Bool {
        !recoveryWritesDisabled.withLock({ $0 }) &&
            (try? persistence.withLock { try $0.backupRestoreRequiresCopies() }) != nil
    }

    func makeOwnedBackup() async throws -> Data {
        let identity = try replicationStoreIdentity(shared: false)
        let context = try makeReadContext()
        return try await context.perform {
            guard let coordinator = context.persistentStoreCoordinator,
                  let store = coordinator.persistentStores.first(where: { $0.identifier == identity }) else {
                throw HerdBackupError.unavailable
            }
            try context.setQueryGenerationFrom(.current)
            let request = NSFetchRequest<CDHerd>(entityName: CDHerd.coreDataEntityName)
            request.affectedStores = [store]
            let roots = try context.fetch(request)
            guard !roots.isEmpty else { throw HerdBackupError.empty }
            let graphs = try roots.map { root in
                _ = try root.toSummary()
                return try CoreDataHerdRecords.capture(root: root, in: context)
            }.sorted { $0.herdID.uuidString < $1.herdID.uuidString }

            // Do not report a complete backup if orphaned or otherwise
            // unreachable records in the owned store were left out.
            var storedCount = 0
            for entity in coordinator.managedObjectModel.entities {
                guard let name = entity.name else { throw HerdBackupError.incompleteStore }
                let records = NSFetchRequest<NSManagedObject>(entityName: name)
                records.affectedStores = [store]
                records.includesSubentities = false
                storedCount += try context.count(for: records)
            }
            guard storedCount == graphs.reduce(0, { $0 + $1.records.count }) else {
                throw HerdBackupError.incompleteStore
            }
            let archive = HerdBackupArchive(createdAt: .now, herds: graphs)
            try archive.validate()
            return try JSONEncoder().encode(archive)
        }
    }

    func restoreOwnedBackup(_ archive: HerdBackupArchive) async throws -> HerdBackupRestoreResult {
        try validateWritableMode()
        let context = try makeWriteContext()
        return try await context.perform {
            try self.withCommitGate {
                do {
                    try self.validateWritableMode()
                    let forceCopies = try self.persistence.withLock { try $0.backupRestoreRequiresCopies() }
                    let store = try self.persistence.withLock { try $0.authorizedNewHerdStore() }
                    let request = NSFetchRequest<CDHerd>(entityName: CDHerd.coreDataEntityName)
                    request.affectedStores = [store]
                    let ids = try context.fetch(request).map { try $0.requiredID() }
                    guard Set(ids).count == ids.count else { throw HerdRecordError.invalidIdentity }
                    let graphs = try archive.recoveryGraphs(existing: Set(ids), forceCopies: forceCopies)
                    try CoreDataHerdRecords.stageNew(graphs, in: store, context: context)
                    // Recheck the same local-only route before committing.
                    try self.validateWritableMode()
                    guard try self.persistence.withLock({ try $0.backupRestoreRequiresCopies() }) == forceCopies else {
                        throw HerdBackupError.pauseSynchronization
                    }
                    try Task.checkCancellation()
                    try context.save()
                    return HerdBackupRestoreResult(
                        restoredCount: graphs.count,
                        recoveredCopyCount: zip(archive.herds, graphs).filter { $0.0.herdID != $0.1.herdID }.count
                    )
                } catch {
                    context.rollback()
                    throw error
                }
            }
        }
    }

    struct ReplicationCapture: Sendable {
        let graph: HerdRecordGraph
        let root: URL
    }

    /// Retained participant records are transport-internal. The caller must
    /// establish account and exact zone membership before transfer.
    func captureReplicationHerd(_ id: UUID, shared: Bool) async throws -> ReplicationCapture? {
        let identity = try replicationStoreIdentity(shared: shared)
        let context = try makeReadContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            guard let root = try CoreDataLookup().herd(id: id, in: context) else { return nil }
            guard root.objectID.persistentStore?.identifier == identity else { throw HerdRecordError.invalidGraph }
            return ReplicationCapture(graph: try CoreDataHerdRecords.capture(root: root, in: context),
                                      root: root.objectID.uriRepresentation())
        }
    }

    func replicationOwnedHerdID(root: URL) async throws -> UUID {
        let identity = try replicationStoreIdentity(shared: false)
        let context = try makeReadContext(expectedHerdRoot: root)
        return try await context.perform {
            guard let id = context.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: root),
                  id.persistentStore?.identifier == identity,
                  let object = try context.existingObject(with: id) as? CDHerd,
                  !object.isDeleted else { throw CoreDataHerdSharingError.notOwned }
            return try object.requiredID()
        }
    }
    
    private func validateOwnedDeletionAccess(
        access: HerdReplicationAccess?, generation: UInt64?
    ) throws {
        try validateWritableMode()
        try validateHerdAccess()
        if let access, let generation {
            guard replicationAccess === access, access.isAuthorized(generation) else {
                throw HerdRepositoryError.accountUnavailable
            }
        } else {
            guard access == nil, generation == nil, replicationAccess == nil,
                  try persistence.withLock({ try $0.backupRestoreRequiresCopies() }) == false else {
                throw HerdRepositoryError.deletionRequiresICloud
            }
        }
    }

    /// A nil root is reserved for marker-driven recovery in the verified
    /// owned store. The user-initiated path must match the exact confirmed root.
    func deleteOwnedHerdRecords(
        id: UUID, root: URL?, access: HerdReplicationAccess? = nil,
        generation: UInt64? = nil
    ) async throws {
        guard root != nil || access != nil else { throw HerdRepositoryError.deletionNotAuthorized }
        try validateOwnedDeletionAccess(access: access, generation: generation)
        let identity = try replicationStoreIdentity(shared: false)
        let context = try makeWriteContext(expectedHerdRoot: root)
        let deleted = try await context.perform {
            try self.withCommitGate {
                do {
                    try self.validateOwnedDeletionAccess(access: access, generation: generation)
                    guard try self.replicationStoreIdentity(shared: false) == identity,
                          let store = context.persistentStoreCoordinator?.persistentStores.first(where: {
                              $0.identifier == identity
                          }) else { throw HerdRepositoryError.deletionNotAuthorized }
                    let request = NSFetchRequest<CDHerd>(entityName: CDHerd.coreDataEntityName)
                    request.affectedStores = [store]
                    request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
                    request.fetchLimit = 2
                    let roots = try context.fetch(request)
                    if roots.isEmpty, root == nil, access != nil { return false }
                    guard roots.count == 1, let herd = roots.first,
                          root == nil || herd.objectID.uriRepresentation() == root,
                          herd.objectID.persistentStore === store else {
                        throw HerdRepositoryError.deletionNotAuthorized
                    }
                    let records = try CoreDataLookup().objectsForSharing(root: herd, in: context)
                    let expectedIDs = Set(records.map(\.objectID)).union([herd.objectID])
                    context.transactionAuthor = "yaHerd.replication.import"
                    for record in records where record !== herd { context.delete(record) }
                    context.delete(herd)
                    context.processPendingChanges()
                    guard Set(context.deletedObjects.map(\.objectID)) == expectedIDs,
                          context.insertedObjects.isEmpty, context.updatedObjects.isEmpty else {
                        throw HerdRecordError.invalidGraph
                    }
                    try self.validateOwnedDeletionAccess(access: access, generation: generation)
                    try context.save()
                    return true
                } catch {
                    context.rollback()
                    throw error
                }
            }
        }
        if deleted { historyWakeups?.requestProcessing() }
    }

    func applyReplicationHerd(
        _ desired: HerdRecordGraph, replacing expected: HerdRecordGraph?,
        shared: Bool, access: HerdReplicationAccess, generation: UInt64
    ) async throws -> URL {
        let identity = try replicationStoreIdentity(shared: shared)
        let context = try makeWriteContext()
        let root = try await context.perform {
            try self.withCommitGate {
                guard access.isAuthorized(generation),
                      try self.replicationStoreIdentity(shared: shared) == identity,
                      let store = context.persistentStoreCoordinator?.persistentStores.first(where: { $0.identifier == identity }) else {
                    throw HerdRecordError.invalidGraph
                }
                context.transactionAuthor = "yaHerd.replication.import"
                do {
                    if let expected {
                        guard let root = try CoreDataLookup().herd(id: desired.herdID, in: context),
                              root.objectID.persistentStore === store else {
                            throw HerdRecordError.staleLocalGraph
                        }
                        try CoreDataHerdRecords.stage(desired, replacing: expected, root: root, in: context)
                    } else {
                        try CoreDataHerdRecords.stageNew(desired, in: store, context: context)
                    }
                    guard let root = try CoreDataLookup().herd(id: desired.herdID, in: context),
                          access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
                    try self.validateWritableMode()
                    try self.validateHerdAccess()
                    if context.hasChanges { try context.save() }
                    guard !root.objectID.isTemporaryID, root.objectID.persistentStore === store else {
                        throw HerdRecordError.invalidGraph
                    }
                    return root.objectID.uriRepresentation()
                } catch {
                    context.rollback()
                    throw error
                }
            }
        }
        historyWakeups?.requestProcessing()
        return root
    }

    /// Single application save boundary, called on the context's queue.
    /// Native mirroring imports do not use this application write path.
    func authorizeSave(in context: NSManagedObjectContext, herdID: UUID?) throws {
        try validateWritableMode()
        try validateHerdAccess()
        context.processPendingChanges()
        guard context.hasChanges else { return }
        if let herdID {
            try CoreDataLookup().prepareForSave(herdID: herdID, in: context) { rootID, recordID, kind in
                let authorization = self.persistence.withLock {
                    $0.authorization(rootID: rootID, recordID: recordID)
                }
                let permitted: Bool
                switch kind {
                case .insert: permitted = authorization.canInsert
                case .update: permitted = authorization.canUpdate
                case .delete: permitted = authorization.canDelete
                }
                guard permitted else {
                    throw CoreDataPersistenceError.herdWriteNotAuthorized(authorization.role)
                }
            }
        } else {
            // Only creation of an owned Herd is permitted without a selected
            // root. An unscoped operation cannot mutate any existing record.
            guard context.updatedObjects.isEmpty, context.deletedObjects.isEmpty,
                  context.insertedObjects.count == 1,
                  let root = context.insertedObjects.first as? CDHerd else {
                throw CoreDataPersistenceError.unscopedMultiStoreWrite
            }
            let destination = try persistence.withLock { try $0.authorizedNewHerdStore() }
            if let assigned = root.objectID.persistentStore, assigned !== destination {
                throw CoreDataPersistenceError.herdWriteNotAuthorized(.unavailable)
            }
            context.assign(root, to: destination)
        }
        try validateWritableMode()
        try validateHerdAccess()
    }

    func makeWriteContext(expectedHerdRoot: URL? = nil) throws -> NSManagedObjectContext {
        try validateWritableMode()
        if let expectedHerdRoot { try validateSelectedHerdAccess(rootIdentity: expectedHerdRoot) }
        let context = try persistence.withLock { container in
            guard !container.herdImportState.blocksHerdAccess else {
                throw HerdRepositoryError.accountUnavailable
            }
            return try Self.makePrivateContext(
                name: "CoreDataWriteContext",
                using: container
            )
        }
        let author = localTransactionAuthor
        context.performAndWait {
            context.transactionAuthor = author
        }
        Self.bind(context, to: expectedHerdRoot)
        return context
    }

    /// An expected root belongs to this context only. Unscoped inventory
    /// and creation contexts remain independent of the active Herd.
    private static func bind(_ context: NSManagedObjectContext, to root: URL?) {
        guard let root else { return }
        context.performAndWait {
            context.userInfo[CoreDataLookup.expectedHerdRootKey] = root
        }
    }

    private static func makePrivateContext(
        name: String,
        using container: CoreDataPersistentContainer
    ) throws -> NSManagedObjectContext {
        let context = try container.makeBackgroundContext()
        context.name = name
        context.mergePolicy = NSErrorMergePolicy
        context.undoManager = nil
        return context
    }
}
