@preconcurrency import CoreData
import Foundation
import OSLog
import Synchronization

/// All notifications are hints. A one-element buffer coalesces bursts without
/// dropping a store: each wakeup enumerates every loaded mirrored store.
final class CoreDataHistoryWakeups: Sendable {
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let inspectionRevision = Mutex<UInt64>(0)

    init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stream = pair.stream
        continuation = pair.continuation
    }

    func requestProcessing() { continuation.yield(()) }

    var requestedInspectionRevision: UInt64 { inspectionRevision.withLock { $0 } }

    func requestIntegrityInspection() -> UInt64 {
        let revision = inspectionRevision.withLock { value in
            value += 1
            return value
        }
        requestProcessing()
        return revision
    }
    func finish() { continuation.finish() }
}

struct CoreDataHistoryStore: Hashable, Sendable {
    let identifier: String
    let url: URL

    var checkpointURL: URL {
        url.appendingPathExtension("history-checkpoint-v1")
    }
}

/// Only value metadata crosses the context queue. No object IDs, tombstone
/// contents, user records or Core Data history objects leave that queue.
struct PersistentHistoryChanges: Sendable {
    let storeID: String
    let reasons: Set<DataMutationReason>
    let requiresFullRefresh: Bool

    /// Translate Core Data entity names at the persistence boundary. Consumers
    /// see the same domain mutation reasons as locally committed changes.
    /// Classify child-only transactions too; CloudKit can import a child
    /// without a corresponding parent change in the same history page.
    init(storeID: String, entityNames: Set<String>, requiresFullRefresh: Bool) {
        self.storeID = storeID
        var reasons = Set<DataMutationReason>()
        var needsFullRefresh = requiresFullRefresh || entityNames.isEmpty
        for entity in entityNames {
            switch entity {
            case "Herd":
                reasons.insert(.herd)
                // Root changes may alter access, identity or the entire graph.
                needsFullRefresh = true
            case "TagColorDefinition":
                reasons.insert(.tagColor)
            case "AnimalStatusReference", "Animal", "AnimalTag",
                 "MovementRecord", "StatusRecord", "HealthRecord", "PregnancyCheck":
                reasons.insert(.animal)
            case "Pasture", "PastureGroup":
                reasons.insert(.pasture)
            case "FieldCheckSession", "FieldCheckAnimalCheck", "FieldCheckFinding":
                reasons.insert(.fieldCheck)
            case "WorkingSession", "WorkingQueueItem", "WorkingTreatmentRecord",
                 "WorkingTreatmentTemplate":
                reasons.insert(.working)
            default:
                // An unrecognized entity cannot safely be ignored.
                needsFullRefresh = true
            }
        }
        self.reasons = reasons
        self.requiresFullRefresh = needsFullRefresh
    }
}

struct ImportedIntegritySummary: Equatable, Sendable {
    let incomplete: Int
    let duplicateIDs: Int
    let foreignLinks: Int
    let primaryConflicts: Int
    let sessionConflicts: Int
    let logicalDuplicates: Int
    var potentialPastureConflicts: Int = 0

    var conflictCount: Int {
        duplicateIDs + foreignLinks + primaryConflicts + sessionConflicts + logicalDuplicates + potentialPastureConflicts
    }
}

enum CoreDataHistoryError: Error {
    case unidentifiedStore
    case storeChanged
    case invalidResult
    case missingTransactionFetchRequest
    case checkpointDidNotAdvance
    case publicationRejected
}

/// The checkpoint is tied to the persistent store UUID as well as its file.
/// The token is a secure archive, never a timestamp or a cross-store token.
private struct HistoryCheckpoint: Codable, Equatable, Sendable {
    let storeID: String
    let token: Data?
    let transactionNumber: Int64?
}

private struct HistoryPage: Sendable {
    let checkpoint: HistoryCheckpoint?
    let changes: PersistentHistoryChanges?
    let hasMore: Bool
    let rebuiltCursor: Bool
}

/// One consumer owns the cursor for each store, even when several scenes are
/// open. Reads are on fresh private contexts and disk I/O stays off MainActor.
actor CoreDataPersistentHistoryConsumer {
    private static let pageSize = 128
    private static let pagesPerStore = 8
    private let contextFactory: CoreDataContextFactory

    // If persistence of an already published page fails, retry that checkpoint
    // without republishing it in this process. A crash may replay it, never lose it.
    private var pendingCheckpoints: [CoreDataHistoryStore: HistoryCheckpoint] = [:]

    // A successful import can finish without another retained history row.
    // Previously incomplete reads still need a chance to reload. Remember
    // acknowledged completions by store identity, not by notification count.
    private var completedImports: [CoreDataHistoryStore: CloudStoreActivity.Outcome] = [:]
    private var attemptedInspectionRevision: UInt64 = 0

    init(contextFactory: CoreDataContextFactory) {
        self.contextFactory = contextFactory
    }

    func run(
        wakeups: CoreDataHistoryWakeups,
        refreshInventory: @escaping @MainActor @Sendable () -> Bool,
        reportIntegrity: @escaping @MainActor @Sendable (String, ImportedIntegritySummary?) -> Void = { _, _ in },
        reportInspection: @escaping @MainActor @Sendable (UInt64, [String: ImportedIntegritySummary]?) -> Void = { _, _ in },
        publish: @escaping @MainActor @Sendable (PersistentHistoryChanges) -> Bool
    ) async {
        for await _ in wakeups.stream {
            guard !Task.isCancelled else { return }
            // Keep Stage 3 directory revalidation even for notifications that
            // contain no record history (for example a share metadata change).
            let inventoryReady = await refreshInventory()
            guard !contextFactory.herdImportState.blocksHerdAccess else {
                await inspectIfRequested(wakeups: wakeups, reportInspection: reportInspection)
                continue
            }

            // One bounded retry handles a transient inventory, fetch, publication
            // or checkpoint failure. Later wakeups and foreground entry can retry.
            let drained = await drain(wakeups: wakeups, reportIntegrity: reportIntegrity, publish: publish)
            if !inventoryReady || !drained {
                ReliabilityLog.persistence.notice(
                    "operation=history-retry inventory_ready=\(inventoryReady) history_drained=\(drained)"
                )
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
                let retryInventoryReady = await refreshInventory()
                if !contextFactory.herdImportState.blocksHerdAccess {
                    let retryDrained = await drain(wakeups: wakeups, reportIntegrity: reportIntegrity, publish: publish)
                    if !retryInventoryReady || !retryDrained {
                        ReliabilityLog.persistence.warning(
                            "operation=history-retry incomplete inventory_ready=\(retryInventoryReady) history_drained=\(retryDrained)"
                        )
                    }
                }
            }
            await inspectIfRequested(wakeups: wakeups, reportInspection: reportInspection)
        }
    }

    // Explicit checks use the same consumer as import-triggered inspections.
    // This keeps diagnostic results ordered and allows checking after a local
    // correction even if no additional CloudKit import has completed.
    private func inspectIfRequested(
        wakeups: CoreDataHistoryWakeups,
        reportInspection: @MainActor @Sendable (UInt64, [String: ImportedIntegritySummary]?) -> Void
    ) async {
        let revision = wakeups.requestedInspectionRevision
        guard revision > attemptedInspectionRevision else { return }
        attemptedInspectionRevision = revision
        do {
            try Task.checkCancellation()
            try contextFactory.validateHerdAccess()
            let stores = try contextFactory.historyStores()
            var summaries: [String: ImportedIntegritySummary] = [:]
            for store in stores {
                summaries[store.identifier] = try await inspectImportedIntegrity(store)
            }
            try Task.checkCancellation()
            try contextFactory.validateHerdAccess()
            guard Set(try contextFactory.historyStores()) == Set(stores) else {
                throw CoreDataHistoryError.storeChanged
            }
            await reportInspection(revision, summaries)
        } catch {
            Self.logFailure(error, storeID: nil)
            await reportInspection(revision, nil)
        }
    }

    private func drain(
        wakeups: CoreDataHistoryWakeups,
        reportIntegrity: @MainActor @Sendable (String, ImportedIntegritySummary?) -> Void,
        publish: @MainActor @Sendable (PersistentHistoryChanges) -> Bool
    ) async -> Bool {
        let stores: [CoreDataHistoryStore]
        do {
            stores = try contextFactory.historyStores()
        } catch {
            Self.logFailure(error, storeID: nil)
            return false
        }
        pendingCheckpoints = pendingCheckpoints.filter { stores.contains($0.key) }
        completedImports = completedImports.filter { stores.contains($0.key) }
        let activity = contextFactory.cloudStoreActivity
        var success = true
        for store in stores {
            if Task.isCancelled || contextFactory.herdImportState.blocksHerdAccess { return true }
            do {
                let hasMore = try await consume(store, publish: publish)
                if hasMore {
                    wakeups.requestProcessing()
                } else if let completion = activity[store.identifier]?.importing,
                          completion.state == .complete,
                          completion.endDate != nil,
                          completion.follows(completedImports[store]) {
                    // Consume retained history first. An import completion is
                    // also a retry boundary for previously incomplete reads,
                    // even when the last page was already acknowledged.
                    try Task.checkCancellation()
                    try contextFactory.validateHerdAccess()
                    guard try contextFactory.historyStores().contains(store) else {
                        throw CoreDataHistoryError.storeChanged
                    }
                    // Inspection is diagnostic, not a publication or repair gate.
                    // Missing links can still arrive in a later import.
                    do {
                        let summary = try await inspectImportedIntegrity(store)
                        await reportIntegrity(store.identifier, summary)
                    } catch {
                        Self.logFailure(error, storeID: store.identifier)
                        await reportIntegrity(store.identifier, nil)
                    }
                    try Task.checkCancellation()
                    try contextFactory.validateHerdAccess()
                    guard await publish(PersistentHistoryChanges(
                        storeID: store.identifier, entityNames: [], requiresFullRefresh: true
                    )) else {
                        throw CoreDataHistoryError.publicationRejected
                    }
                    try Task.checkCancellation()
                    try contextFactory.validateHerdAccess()
                    completedImports[store] = completion
                }
            } catch is CancellationError where Task.isCancelled {
                return true
            } catch {
                success = false
                Self.logFailure(error, storeID: store.identifier)
            }
        }
        return success
    }

    private struct ActiveTagAssignment: Hashable, Sendable {
        let number: String
        let colorID: UUID?
    }

    /// Inspect a drained store after a successful import without changing records.
    /// Counts describe the current local graph, not a global consistency guarantee.
    private func inspectImportedIntegrity(_ store: CoreDataHistoryStore) async throws -> ImportedIntegritySummary {
        try contextFactory.validateHerdAccess()
        let context = try contextFactory.makeReadContext()
        let counts = try await context.perform {
            guard let coordinator = context.persistentStoreCoordinator,
                  let persistentStore = coordinator.persistentStores.first(where: {
                      $0.identifier == store.identifier && $0.url == store.url
                  }) else {
                throw CoreDataHistoryError.storeChanged
            }

            var incomplete = 0
            var duplicates = 0
            var foreignLinks = 0
            var primaryConflicts = 0
            var sessionConflicts = 0
            var logicalDuplicates = 0
            var potentialPastureConflicts = 0
            var pastureIDsByHerd: [NSManagedObjectID: Set<UUID>] = [:]
            var rootIDs = Set<UUID>()
            for entity in coordinator.managedObjectModel.entities {
                guard let name = entity.name,
                      entity.attributesByName["id"] != nil else { continue }
                let request = NSFetchRequest<NSManagedObject>(entityName: name)
                request.affectedStores = [persistentStore]
                request.fetchBatchSize = 128
                let records = try context.fetch(request)
                var identities: [NSManagedObjectID: Set<UUID>] = [:]
                var sessionAnimals: [NSManagedObjectID: Set<UUID>] = [:]
                var templateNames: [NSManagedObjectID: [String]] = [:]
                var pastureNames: [NSManagedObjectID: [String]] = [:]
                var activeTagAssignments: [NSManagedObjectID: Set<ActiveTagAssignment>] = [:]
                for record in records {
                    try Task.checkCancellation()
                    let root = (record as? CDHerd) ?? (record as? any CoreDataHerdOwnedManagedObject)?.herd
                    guard let root, let id = record.value(forKey: "id") as? UUID else {
                        incomplete += 1
                        continue
                    }
                    if record is CDHerd {
                        if !rootIDs.insert(id).inserted { duplicates += 1 }
                    } else if !identities[root.objectID, default: []].insert(id).inserted {
                        duplicates += 1
                    }
                    for relationship in entity.relationshipsByName.values where !relationship.isToMany {
                        guard let target = record.value(forKey: relationship.name) as? NSManagedObject else {
                            continue
                        }
                        let targetRoot = (target as? CDHerd) ?? (target as? any CoreDataHerdOwnedManagedObject)?.herd
                        if target.objectID.persistentStore !== persistentStore ||
                            (targetRoot != nil && targetRoot?.objectID != root.objectID) {
                            foreignLinks += 1
                        } else if targetRoot == nil {
                            incomplete += 1
                        }
                    }
                    if let tag = record as? CDAnimalTag {
                        if let animal = tag.animal, tag.isActive,
                           let number = tag.number?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !number.isEmpty {
                            let assignment = ActiveTagAssignment(number: number, colorID: tag.color?.id)
                            // Only identical active assignments on the same animal.
                            // Reused numbers across animals are not a proven conflict.
                            if !activeTagAssignments[animal.objectID, default: []].insert(assignment).inserted {
                                logicalDuplicates += 1
                            }
                        } else if tag.animal == nil || tag.number == nil {
                            incomplete += 1
                        }
                    } else if let check = record as? CDFieldCheckAnimalCheck {
                        if check.countedAt != nil && check.missingConfirmedAt != nil {
                            sessionConflicts += 1
                        }
                        if let session = check.session, let animalID = check.animalIDSnapshot {
                            if !sessionAnimals[session.objectID, default: []].insert(animalID).inserted {
                                logicalDuplicates += 1
                            }
                        } else {
                            incomplete += 1
                        }
                        if let animal = check.animal, let actual = animal.id,
                           let expected = check.animalIDSnapshot, actual != expected {
                            sessionConflicts += 1
                        }
                    } else if let item = record as? CDWorkingQueueItem {
                        if let raw = item.statusRawValue, let status = WorkingQueueStatus(rawValue: raw) {
                            if (status == .done) != (item.completedAt != nil) {
                                sessionConflicts += 1
                            }
                        } else if item.statusRawValue == nil {
                            incomplete += 1
                        } else {
                            sessionConflicts += 1
                        }
                        if let session = item.session, let animalID = item.animalIDSnapshot {
                            if !sessionAnimals[session.objectID, default: []].insert(animalID).inserted {
                                logicalDuplicates += 1
                            }
                        } else {
                            incomplete += 1
                        }
                        if let animal = item.animal, let actual = animal.id,
                           let expected = item.animalIDSnapshot, actual != expected {
                            sessionConflicts += 1
                        }
                    } else if record is CDPasture || record is CDPastureGroup {
                        if let name = record.value(forKey: "name") as? String {
                            if pastureNames[root.objectID, default: []].contains(where: {
                                $0.caseInsensitiveCompare(name) == .orderedSame
                            }) {
                                logicalDuplicates += 1
                            } else {
                                pastureNames[root.objectID, default: []].append(name)
                            }
                        } else {
                            incomplete += 1
                        }
                    } else if let template = record as? CDWorkingTreatmentTemplate {
                        if let name = template.name {
                            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            if templateNames[root.objectID, default: []].contains(where: {
                                $0.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                            }) {
                                logicalDuplicates += 1
                            } else {
                                templateNames[root.objectID, default: []].append(normalized)
                            }
                        } else {
                            incomplete += 1
                        }
                    } else if let session = record as? CDFieldCheckSession {
                        if let start = session.startedAt, let end = session.completedAt, end < start {
                            sessionConflicts += 1
                        }
                    } else if let session = record as? CDWorkingSession {
                        if let raw = session.statusRawValue {
                            if WorkingSessionStatus(rawValue: raw) == nil { sessionConflicts += 1 }
                        } else {
                            incomplete += 1
                        }
                    }

                    if let animal = record as? CDAnimal {
                        // A move imported after its destination was deleted can leave the
                        // animal unassigned. Historical movement evidence is not proof of
                        // the animal's location, so report only a potential conflict.
                        if !animal.isArchived, animal.statusRawValue == AnimalStatus.active.rawValue,
                           animal.currentPasture == nil, animal.activeWorkingSession == nil {
                            let movements = (animal.movementRecords?.allObjects as? [CDMovementRecord]) ?? []
                            if movements.allSatisfy({ $0.date != nil && $0.herd?.objectID == root.objectID &&
                                $0.animal?.objectID == animal.objectID }),
                               let latestDate = movements.compactMap(\.date).max() {
                                let latest = movements.filter { $0.date == latestDate }
                                if latest.count == 1, let destination = latest.first?.toPastureIDSnapshot {
                                    if pastureIDsByHerd[root.objectID] == nil {
                                        let pastures = (root.pastures?.allObjects as? [CDPasture]) ?? []
                                        pastureIDsByHerd[root.objectID] = Set(pastures.compactMap(\.id))
                                    }
                                    if pastureIDsByHerd[root.objectID]?.contains(destination) == false {
                                        potentialPastureConflicts += 1
                                    }
                                }
                            }
                        }
                        if let session = animal.activeWorkingSession {
                            if let raw = session.statusRawValue,
                               let status = WorkingSessionStatus(rawValue: raw), status != .active {
                                sessionConflicts += 1
                            }
                            if animal.currentPasture != nil {
                                sessionConflicts += 1
                            }
                            let queue = (session.queueItems?.allObjects as? [CDWorkingQueueItem]) ?? []
                            if !queue.contains(where: { $0.animal?.objectID == animal.objectID }) {
                                // A queue relationship may still arrive in a later import.
                                incomplete += 1
                            }
                        }
                        let tags = (animal.tags?.allObjects as? [CDAnimalTag]) ?? []
                        let active = tags.filter(\.isActive)
                        if (!active.isEmpty && active.filter(\.isPrimary).count != 1) ||
                            tags.contains(where: { !$0.isActive && $0.isPrimary }) {
                            primaryConflicts += 1
                        }
                    }
                }
            }
            return ImportedIntegritySummary(
                incomplete: incomplete, duplicateIDs: duplicates, foreignLinks: foreignLinks,
                primaryConflicts: primaryConflicts, sessionConflicts: sessionConflicts,
                logicalDuplicates: logicalDuplicates, potentialPastureConflicts: potentialPastureConflicts
            )
        }
        try contextFactory.validateHerdAccess()
        guard try contextFactory.historyStores().contains(store) else {
            throw CoreDataHistoryError.storeChanged
        }
        if counts.incomplete > 0 || counts.conflictCount > 0 {
            ReliabilityLog.persistence.warning(
                "operation=import-integrity incomplete=\(counts.incomplete) duplicateIDs=\(counts.duplicateIDs) foreignLinks=\(counts.foreignLinks) primaryConflicts=\(counts.primaryConflicts) sessionConflicts=\(counts.sessionConflicts) logicalDuplicates=\(counts.logicalDuplicates) potentialPastureConflicts=\(counts.potentialPastureConflicts)"
            )
        }
        return counts
    }

    private func consume(
        _ store: CoreDataHistoryStore,
        publish: @MainActor @Sendable (PersistentHistoryChanges) -> Bool
    ) async throws -> Bool {
        try contextFactory.validateHerdAccess()
        if let pending = pendingCheckpoints[store] {
            try persist(pending, for: store)
        }

        let loaded = try loadCheckpoint(for: store)
        var checkpoint = loaded.checkpoint
        var needsFullRefresh = loaded.needsFullRefresh
        var rebuiltCursor = false

        for _ in 0..<Self.pagesPerStore {
            try Task.checkCancellation()
            try contextFactory.validateHerdAccess()
            let page = try await readPage(
                store: store,
                checkpoint: checkpoint,
                needsFullRefresh: needsFullRefresh
            )
            try Task.checkCancellation()
            try contextFactory.validateHerdAccess()
            guard let next = page.checkpoint else { return false }

            // Cursor recovery and broad feature invalidation are separate.
            // A Herd-root change must never excuse a non-advancing cursor.
            if page.rebuiltCursor {
                guard !rebuiltCursor else {
                    throw CoreDataHistoryError.checkpointDidNotAdvance
                }
                rebuiltCursor = true
            } else if let previous = checkpoint?.transactionNumber,
                      let current = next.transactionNumber, current <= previous {
                throw CoreDataHistoryError.checkpointDidNotAdvance
            }
            guard try contextFactory.historyStores().contains(store) else {
                throw CoreDataHistoryError.storeChanged
            }
            if let changes = page.changes, !(await publish(changes)) {
                // Rejection is not task cancellation. Leave this page pending
                // on disk and let the independent store progress.
                throw CoreDataHistoryError.publicationRejected
            }

            // Access can change during the MainActor acknowledgement.
            try Task.checkCancellation()
            try contextFactory.validateHerdAccess()
            guard try contextFactory.historyStores().contains(store) else {
                throw CoreDataHistoryError.storeChanged
            }
            // Only a successfully processed page is eligible for a checkpoint.
            // Persist even a page of entirely local transactions.
            pendingCheckpoints[store] = next
            try persist(next, for: store)
            checkpoint = next
            needsFullRefresh = false
            if !page.hasMore { return false }
        }
        // Bound work per store so a busy private store cannot starve the shared one.
        return true
    }

    private func loadCheckpoint(
        for store: CoreDataHistoryStore
    ) throws -> (checkpoint: HistoryCheckpoint?, needsFullRefresh: Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: store.checkpointURL)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain &&
                (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
            // First launch or a removed checkpoint: replay available history,
            // including a broad refresh if no retained history remains.
            return (nil, true)
        }
        do {
            let checkpoint = try JSONDecoder().decode(HistoryCheckpoint.self, from: data)
            guard checkpoint.storeID == store.identifier,
                  (checkpoint.token == nil) == (checkpoint.transactionNumber == nil) else {
                return (nil, true)
            }
            return (checkpoint, false)
        } catch {
            // Corrupt bytes are not a store-load failure. Rebuild only this
            // application's cursor, without touching the SQLite history.
            Self.logFailure(error, storeID: store.identifier)
            return (nil, true)
        }
    }

    private func persist(_ checkpoint: HistoryCheckpoint, for store: CoreDataHistoryStore) throws {
        try contextFactory.validateHerdAccess()
        // A removed or replaced store cannot receive the previous store's token.
        guard try contextFactory.historyStores().contains(store) else {
            pendingCheckpoints.removeValue(forKey: store)
            throw CoreDataHistoryError.storeChanged
        }
        let data = try JSONEncoder().encode(checkpoint)
        try data.write(to: store.checkpointURL, options: .atomic)
        pendingCheckpoints.removeValue(forKey: store)
    }

    private func readPage(
        store: CoreDataHistoryStore,
        checkpoint: HistoryCheckpoint?,
        needsFullRefresh: Bool
    ) async throws -> HistoryPage {
        let context = try contextFactory.makeReadContext()
        let localAuthor = contextFactory.localTransactionAuthor
        return try await context.perform {
            let loaded = context.persistentStoreCoordinator?.persistentStores.filter {
                $0.identifier == store.identifier && $0.url == store.url
            } ?? []
            guard loaded.count == 1, let persistentStore = loaded.first else {
                throw CoreDataHistoryError.storeChanged
            }

            var rebuildingCursor = needsFullRefresh
            var fullRefresh = needsFullRefresh
            var token: NSPersistentHistoryToken?
            if let encoded = checkpoint?.token {
                do {
                    token = try NSKeyedUnarchiver.unarchivedObject(
                        ofClass: NSPersistentHistoryToken.self, from: encoded
                    )
                    if token == nil { rebuildingCursor = true }
                } catch {
                    rebuildingCursor = true
                    Self.logFailure(error, storeID: store.identifier)
                }
            }

            var transactions: [NSPersistentHistoryTransaction]
            do {
                transactions = try Self.fetch(after: token, store: persistentStore, context: context)
            } catch let error as NSError
                where token != nil && error.domain == NSCocoaErrorDomain &&
                    error.code == NSPersistentHistoryTokenExpiredError {
                // Lost history cannot be reconstructed from a date. Publish a
                // broad refresh and establish a fresh cursor from retained history.
                rebuildingCursor = true
                transactions = try Self.fetch(after: nil, store: persistentStore, context: context)
            }

            // A validly archived token paired with inconsistent cursor metadata
            // must not silently skip work or repeatedly publish the same page.
            if !rebuildingCursor, let previous = checkpoint?.transactionNumber,
               let first = transactions.first, first.transactionNumber <= previous {
                rebuildingCursor = true
                transactions = try Self.fetch(after: nil, store: persistentStore, context: context)
            }
            fullRefresh = fullRefresh || rebuildingCursor

            guard let last = transactions.last else {
                guard fullRefresh else {
                    return HistoryPage(checkpoint: nil, changes: nil, hasMore: false, rebuiltCursor: false)
                }
                return HistoryPage(
                    checkpoint: HistoryCheckpoint(
                        storeID: store.identifier, token: nil, transactionNumber: nil
                    ),
                    changes: PersistentHistoryChanges(
                        storeID: store.identifier, entityNames: [], requiresFullRefresh: true
                    ),
                    hasMore: false,
                    rebuiltCursor: rebuildingCursor
                )
            }

            var remoteFound = false
            var entities = Set<String>()
            for transaction in transactions {
                guard transaction.storeID == store.identifier else {
                    throw CoreDataHistoryError.invalidResult
                }
                // Exact current-process authors only. Never filter by a
                // CloudKit/Apple author prefix or by the application's name.
                guard transaction.author != localAuthor else { continue }
                remoteFound = true
                guard let changes = transaction.changes, !changes.isEmpty else {
                    fullRefresh = true
                    continue
                }
                for change in changes {
                    if let name = change.changedObjectID.entity.name {
                        entities.insert(name)
                    } else {
                        fullRefresh = true
                    }
                }
            }

            let encoded = try NSKeyedArchiver.archivedData(
                withRootObject: last.token, requiringSecureCoding: true
            )
            let changes = remoteFound || fullRefresh
                ? PersistentHistoryChanges(
                    storeID: store.identifier, entityNames: entities, requiresFullRefresh: fullRefresh
                )
                : nil
            return HistoryPage(
                checkpoint: HistoryCheckpoint(
                    storeID: store.identifier, token: encoded,
                    transactionNumber: last.transactionNumber
                ),
                changes: changes,
                hasMore: transactions.count >= Self.pageSize,
                rebuiltCursor: rebuildingCursor
            )
        }
    }

    private static func fetch(
        after token: NSPersistentHistoryToken?,
        store: NSPersistentStore,
        context: NSManagedObjectContext
    ) throws -> [NSPersistentHistoryTransaction] {
        let request = NSPersistentHistoryChangeRequest.fetchHistory(after: token)
        request.affectedStores = [store]
        request.resultType = .transactionsAndChanges
        guard let fetch = NSPersistentHistoryTransaction.fetchRequest else {
            throw CoreDataHistoryError.missingTransactionFetchRequest
        }
        // Preserve Core Data's native history order for token-based paging.
        // transactionNumber is a returned transaction property, not a fetchable
        // key on the SQLite history entity. Sorting by it raises NSException.
        fetch.fetchLimit = pageSize
        request.fetchRequest = fetch
        guard let result = try context.execute(request) as? NSPersistentHistoryResult else {
            throw CoreDataHistoryError.invalidResult
        }
        guard let payload = result.result else { return [] }
        guard let transactions = payload as? [NSPersistentHistoryTransaction] else {
            throw CoreDataHistoryError.invalidResult
        }
        // The history request can return more than its nested fetch limit.
        // Bound the actual acknowledged page before choosing its final token.
        // Sort the returned values, never the underlying history entity.
        return Array(transactions.sorted {
            $0.transactionNumber < $1.transactionNumber
        }.prefix(pageSize))
    }

    private static func logFailure(_ error: Error, storeID: String?) {
        let failure = error as NSError
        ReliabilityLog.persistence.error(
            "operation=history-consumption store=\(storeID ?? "unknown", privacy: .private) domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
        )
    }
}
