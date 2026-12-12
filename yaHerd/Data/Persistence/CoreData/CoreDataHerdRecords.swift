import Foundation
@preconcurrency import CoreData

/// Stable application identity, independent of a device's SQLite object URI.
/// The enclosing Herd identifies the replication scope.
struct HerdRecordIdentity: Codable, Hashable, Sendable {
    let entity: String
    let id: UUID
}

enum HerdRecordValue: Codable, Equatable, Sendable {
    case null
    case string(String)
    case uuid(UUID)
    case date(Date)
    case integer(Int64)
    case double(Double)
    case boolean(Bool)
    case binary(Data)
}

enum HerdRecordLink: Codable, Equatable, Sendable {
    case null
    case record(HerdRecordIdentity)
}

/// All attributes other than the immutable identity, plus the authoritative
/// to-one relationships. Inverse to-many collections are derived by Core Data.
struct HerdRecord: Codable, Equatable, Sendable {
    let identity: HerdRecordIdentity
    let attributes: [String: HerdRecordValue]
    let links: [String: HerdRecordLink]
}

enum HerdRecordError: LocalizedError, Equatable, Sendable {
    case invalidIdentity
    case invalidGraph
    case unsupportedProperty(String)
    case invalidValue(String)
    case staleLocalGraph
    case conflict(HerdRecordIdentity, String)

    var errorDescription: String? {
        switch self {
        case .invalidIdentity: "A Herd record has a missing or duplicate identity."
        case .invalidGraph: "The Herd record graph is incomplete or contains a relationship outside the Herd."
        case .unsupportedProperty(let name): "The record property \(name) is not supported."
        case .invalidValue(let name): "The record property \(name) has an invalid value."
        case .staleLocalGraph: "Herd records changed during synchronization. Reconcile again before applying changes."
        case .conflict(let identity, let property): "Concurrent changes to \(identity.entity) (\(property)) require reconciliation."
        }
    }
}

/// A complete graph for one Herd, never a partial import. Transfer metadata
/// and account authorization are checked by the replication caller, not
/// inferred from these domain values.
struct HerdRecordGraph: Codable, Equatable, Sendable {
    let herdID: UUID
    let records: [HerdRecord]

    var rootIdentity: HerdRecordIdentity {
        HerdRecordIdentity(entity: "Herd", id: herdID)
    }

    /// Reject ambiguous identities, orphaned records, and cross-Herd references
    /// before a caller is allowed to stage a graph in the local store.
    func indexedRecords() throws -> [HerdRecordIdentity: HerdRecord] {
        var index: [HerdRecordIdentity: HerdRecord] = [:]
        for record in records {
            guard !record.identity.entity.isEmpty,
                  index.updateValue(record, forKey: record.identity) == nil else {
                throw HerdRecordError.invalidIdentity
            }
        }
        guard let root = index[rootIdentity], root.links["herd"] == nil else {
            throw HerdRecordError.invalidGraph
        }
        for record in records {
            if record.identity != rootIdentity {
                guard record.identity.entity != "Herd",
                      record.links["herd"] == .record(rootIdentity) else {
                    throw HerdRecordError.invalidGraph
                }
            }
            for link in record.links.values {
                if case .record(let identity) = link, index[identity] == nil {
                    throw HerdRecordError.invalidGraph
                }
            }
        }
        return index
    }

    /// Use the same canonical ordering for captures and reconciled graphs.
    static func canonical(herdID: UUID, records: [HerdRecord]) -> Self {
        Self(herdID: herdID, records: records.sorted {
            if $0.identity.entity != $1.identity.entity {
                return $0.identity.entity < $1.identity.entity
            }
            return $0.identity.id.uuidString < $1.identity.id.uuidString
        })
    }

    /// Three-way comparison against the last acknowledged remote graph.
    /// Disjoint changes survive; concurrent changes to the same value or
    /// update/delete races fail explicitly instead of dropping a local edit.
    /// Absence denotes deletion only in these complete, validated graphs.
    static func reconcile(
        base: Self, local: Self, remote: Self
    ) throws -> Self {
        guard base.herdID == local.herdID, local.herdID == remote.herdID else {
            throw HerdRecordError.invalidGraph
        }
        let baseRecords = try base.indexedRecords()
        let localRecords = try local.indexedRecords()
        let remoteRecords = try remote.indexedRecords()
        let identities = Set(baseRecords.keys)
            .union(localRecords.keys)
            .union(remoteRecords.keys)
        var merged: [HerdRecord] = []
        for identity in identities {
            let previous = baseRecords[identity]
            let left = localRecords[identity]
            let right = remoteRecords[identity]
            if left == right || right == previous {
                if let left { merged.append(left) }
            } else if left == previous {
                if let right { merged.append(right) }
            } else {
                guard let previous, let left, let right else {
                    throw HerdRecordError.conflict(identity, "record")
                }
                merged.append(HerdRecord(
                    identity: identity,
                    attributes: try reconcileFields(
                        base: previous.attributes, local: left.attributes, remote: right.attributes,
                        identity: identity
                    ),
                    links: try reconcileFields(
                        base: previous.links, local: left.links, remote: right.links,
                        identity: identity
                    )
                ))
            }
        }
        let result = canonical(herdID: local.herdID, records: merged)
        _ = try result.indexedRecords()
        return result
    }

    private static func reconcileFields<Value: Equatable>(
        base: [String: Value], local: [String: Value], remote: [String: Value],
        identity: HerdRecordIdentity
    ) throws -> [String: Value] {
        guard Set(base.keys) == Set(local.keys), Set(local.keys) == Set(remote.keys) else {
            throw HerdRecordError.invalidGraph
        }
        var result = local
        for key in base.keys {
            if local[key] == remote[key] || remote[key] == base[key] {
                continue
            }
            if local[key] == base[key] {
                result[key] = remote[key]
            } else {
                throw HerdRecordError.conflict(identity, key)
            }
        }
        return result
    }
}

/// Transport-neutral mapping at the existing Core Data boundary.
/// Call only on the context's queue. This type neither opens stores nor
/// commits a transaction, and must not be used to bypass write authorization.
enum CoreDataHerdRecords {
    static func capture(root: CDHerd, in context: NSManagedObjectContext) throws -> HerdRecordGraph {
        guard !context.hasChanges, root.managedObjectContext === context else {
            throw HerdRecordError.invalidGraph
        }
        let herdID = try root.requiredID()
        guard try CoreDataLookup().herd(id: herdID, in: context) === root else {
            throw HerdRecordError.invalidIdentity
        }
        let objects = try CoreDataLookup().objectsForSharing(root: root, in: context)
        var records: [HerdRecord] = []
        records.reserveCapacity(objects.count)
        for object in objects {
            records.append(try captureRecord(object))
        }
        let graph = HerdRecordGraph.canonical(herdID: herdID, records: records)
        guard let model = context.persistentStoreCoordinator?.managedObjectModel else {
            throw HerdRecordError.invalidGraph
        }
        try validate(graph, against: model)
        return graph
    }

    private static func captureRecord(_ object: NSManagedObject) throws -> HerdRecord {
        var attributes: [String: HerdRecordValue] = [:]
        var links: [String: HerdRecordLink] = [:]
        for (name, attribute) in object.entity.attributesByName where name != "id" {
            attributes[name] = try value(from: object.value(forKey: name), attribute: attribute)
        }
        for (name, relationship) in object.entity.relationshipsByName {
            try validateRelationship(relationship)
            if relationship.isToMany { continue }
            if let target = object.value(forKey: name) as? NSManagedObject {
                links[name] = .record(try identity(of: target))
            } else {
                links[name] = .null
            }
        }
        return HerdRecord(identity: try identity(of: object), attributes: attributes, links: links)
    }

    /// Stage a reconciled complete graph into the same store. A stale
    /// baseline, ambiguous identity or invalid payload cannot overwrite data.
    /// Root creation and deletion, authorization, import authorship, and the
    /// final save are explicit responsibilities of the calling transaction.
    static func stage(
        _ desired: HerdRecordGraph, replacing expected: HerdRecordGraph,
        root: CDHerd, in context: NSManagedObjectContext
    ) throws {
        guard !context.hasChanges, context.parent == nil, root.managedObjectContext === context,
              let store = root.objectID.persistentStore,
              let model = context.persistentStoreCoordinator?.managedObjectModel,
              desired.herdID == expected.herdID,
              desired.herdID == (try root.requiredID()) else {
            throw HerdRecordError.invalidGraph
        }
        try validate(desired, against: model)
        guard try CoreDataLookup().herd(id: desired.herdID, in: context) === root else {
            throw HerdRecordError.invalidIdentity
        }
        let currentObjects = try CoreDataLookup().objectsForSharing(root: root, in: context)
        let current = HerdRecordGraph.canonical(
            herdID: desired.herdID, records: try currentObjects.map(captureRecord)
        )
        guard try current.indexedRecords() == expected.indexedRecords() else {
            throw HerdRecordError.staleLocalGraph
        }

        var objects: [HerdRecordIdentity: NSManagedObject] = [:]
        for object in currentObjects {
            let key = try identity(of: object)
            guard objects.updateValue(object, forKey: key) == nil else {
                throw HerdRecordError.invalidIdentity
            }
        }

        try checkNewIdentities(
            desired.records.filter { objects[$0.identity] == nil },
            herdID: desired.herdID, store: store, context: context
        )
        do {
            try stage(desired, objects: &objects, store: store, in: context)
        } catch {
            // The context was clean on entry; no unrelated changes are lost.
            context.rollback()
            throw error
        }
    }

    /// First import requires an explicitly authorized destination and a
    /// complete graph, never a placeholder for a missing or pending root.
    static func stageNew(
        _ desired: HerdRecordGraph, in store: NSPersistentStore,
        context: NSManagedObjectContext
    ) throws {
        guard !context.hasChanges, context.parent == nil,
              let coordinator = context.persistentStoreCoordinator,
              coordinator.persistentStores.contains(where: { $0 === store }) else {
            throw HerdRecordError.invalidGraph
        }
        try validate(desired, against: coordinator.managedObjectModel)
        guard try CoreDataLookup().herd(id: desired.herdID, in: context) == nil else {
            throw HerdRecordError.staleLocalGraph
        }
        try checkNewIdentities(
            desired.records.filter { $0.identity != desired.rootIdentity },
            herdID: desired.herdID, store: store, context: context
        )
        var objects: [HerdRecordIdentity: NSManagedObject] = [:]
        do {
            try stage(desired, objects: &objects, store: store, in: context)
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func checkNewIdentities(
        _ records: [HerdRecord], herdID: UUID, store: NSPersistentStore,
        context: NSManagedObjectContext
    ) throws {
        // Reject colliding or orphaned records rather than inserting a second
        // copy into this store. Other Herds may legitimately reuse child IDs.
        let byEntity = Dictionary(grouping: records) { $0.identity.entity }
        for (entity, records) in byEntity {
            let ids = records.map { $0.identity.id as NSUUID }
            for start in stride(from: 0, to: ids.count, by: 256) {
                let batch = Array(ids[start..<min(start + 256, ids.count)])
                let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                request.affectedStores = [store]
                request.predicate = NSPredicate(
                    format: "id IN %@ AND (herd == nil OR herd.id == %@)",
                    argumentArray: [batch, herdID as NSUUID]
                )
                request.fetchLimit = 1
                guard try context.fetch(request).isEmpty else { throw HerdRecordError.invalidIdentity }
            }
        }
    }

    private static func stage(
        _ desired: HerdRecordGraph, objects: inout [HerdRecordIdentity: NSManagedObject],
        store: NSPersistentStore, in context: NSManagedObjectContext
    ) throws {
        let desiredRecords = try desired.indexedRecords()
        // Allocate first so references never require provisional placeholder
        // records, then fill attributes and links in a second pass.
        for record in desired.records where objects[record.identity] == nil {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: record.identity.entity, into: context
            )
            context.assign(object, to: store)
            object.setValue(record.identity.id, forKey: "id")
            objects[record.identity] = object
        }
        for record in desired.records {
            guard let object = objects[record.identity] else { throw HerdRecordError.invalidGraph }
            for (name, value) in record.attributes {
                guard let attribute = object.entity.attributesByName[name] else {
                    throw HerdRecordError.unsupportedProperty(name)
                }
                let current: HerdRecordValue? = object.isInserted
                    ? nil : try self.value(from: object.value(forKey: name), attribute: attribute)
                if current != value {
                    object.setValue(try foundationValue(value, attribute: attribute), forKey: name)
                }
            }
            for (name, link) in record.links {
                let target: NSManagedObject?
                switch link {
                case .null: target = nil
                case .record(let key):
                    guard let resolved = objects[key] else { throw HerdRecordError.invalidGraph }
                    target = resolved
                }
                if (object.value(forKey: name) as? NSManagedObject) !== target {
                    object.setValue(target, forKey: name)
                }
            }
        }

        // Relink retained children before deleting obsolete records. All
        // cascade/nullify targets were confined to this Herd by capture.
        for (key, object) in objects where desiredRecords[key] == nil && !object.isDeleted {
            guard key != desired.rootIdentity else { throw HerdRecordError.invalidGraph }
            context.delete(object)
        }
        context.processPendingChanges()
        let stagedObjects = Set(objects.values)
        guard context.insertedObjects.union(context.updatedObjects).union(context.deletedObjects)
            .isSubset(of: stagedObjects) else { throw HerdRecordError.invalidGraph }
        for record in desired.records {
            guard let object = objects[record.identity], !object.isDeleted,
                  try captureRecord(object) == record else {
                throw HerdRecordError.invalidGraph
            }
        }
    }

    private static func validate(_ graph: HerdRecordGraph, against model: NSManagedObjectModel) throws {
        _ = try graph.indexedRecords()
        for record in graph.records {
            guard let entity = model.entitiesByName[record.identity.entity],
                  entity.attributesByName["id"]?.type == .uuid else {
                throw HerdRecordError.invalidIdentity
            }
            guard Set(record.attributes.keys) == Set(entity.attributesByName.keys).subtracting(["id"]),
                  Set(record.links.keys) == Set(entity.relationshipsByName.values.filter { !$0.isToMany }.map(\.name)) else {
                throw HerdRecordError.invalidGraph
            }
            for (name, attribute) in entity.attributesByName where name != "id" {
                guard let value = record.attributes[name] else { throw HerdRecordError.invalidGraph }
                _ = try foundationValue(value, attribute: attribute)
            }
            for (name, relationship) in entity.relationshipsByName {
                try validateRelationship(relationship)
                guard !relationship.isToMany else { continue }
                guard let link = record.links[name] else { throw HerdRecordError.invalidGraph }
                switch link {
                case .null:
                    guard relationship.isOptional else { throw HerdRecordError.invalidValue(name) }
                case .record(let target):
                    guard target.entity == relationship.destinationEntity?.name else {
                        throw HerdRecordError.invalidValue(name)
                    }
                }
            }
        }
    }

    private static func validateRelationship(_ relationship: NSRelationshipDescription) throws {
        guard let inverse = relationship.inverseRelationship,
              relationship.isToMany != inverse.isToMany,
              !relationship.isOrdered, !inverse.isOrdered else {
            throw HerdRecordError.unsupportedProperty(relationship.name)
        }
    }

    private static func identity(of object: NSManagedObject) throws -> HerdRecordIdentity {
        guard let identified = object as? any CoreDataApplicationIdentifiedManagedObject,
              let entity = object.entity.name, let id = identified.id else {
            throw HerdRecordError.invalidIdentity
        }
        return HerdRecordIdentity(entity: entity, id: id)
    }

    private static func value(from raw: Any?, attribute: NSAttributeDescription) throws -> HerdRecordValue {
        guard let raw else {
            guard attribute.isOptional else { throw HerdRecordError.invalidValue(attribute.name) }
            return .null
        }
        switch attribute.type {
        case .string:
            if let value = raw as? String { return .string(value) }
        case .uuid:
            if let value = raw as? UUID { return .uuid(value) }
        case .date:
            if let value = raw as? Date, value.timeIntervalSinceReferenceDate.isFinite { return .date(value) }
        case .integer64:
            if let value = raw as? NSNumber { return .integer(value.int64Value) }
        case .double:
            if let value = raw as? NSNumber, value.doubleValue.isFinite { return .double(value.doubleValue) }
        case .boolean:
            if let value = raw as? NSNumber { return .boolean(value.boolValue) }
        case .binaryData:
            if let value = raw as? Data { return .binary(value) }
        default:
            throw HerdRecordError.unsupportedProperty(attribute.name)
        }
        throw HerdRecordError.invalidValue(attribute.name)
    }

    private static func foundationValue(_ value: HerdRecordValue, attribute: NSAttributeDescription) throws -> Any? {
        switch (value, attribute.type) {
        case (.null, _) where attribute.isOptional: return nil
        case (.string(let value), .string): return value
        case (.uuid(let value), .uuid): return value
        case (.date(let value), .date) where value.timeIntervalSinceReferenceDate.isFinite: return value
        case (.integer(let value), .integer64): return NSNumber(value: value)
        case (.double(let value), .double) where value.isFinite: return NSNumber(value: value)
        case (.boolean(let value), .boolean): return NSNumber(value: value)
        case (.binary(let value), .binaryData): return value
        default: throw HerdRecordError.invalidValue(attribute.name)
        }
    }
}

/// One executable owned-Herd synchronization pass. The local Core Data
/// database remains authoritative regardless of transport availability.
/// A failed or conflicting Herd does not block unrelated Herds.
actor OwnedHerdReplication {
    private let contextFactory: CoreDataContextFactory
    private let transport: HerdRecordTransport
    private var running = false
    private var stopped = false

    init(contextFactory: CoreDataContextFactory, transport: HerdRecordTransport) {
        self.contextFactory = contextFactory
        self.transport = transport
    }

    struct Outcome: Sendable {
        let imported: Set<UUID>
        let pending: Set<UUID>
        let failures: [UUID: String]
    }

    func synchronize() async throws -> Outcome {
        guard !running, !stopped else { throw HerdTransferError.unavailable }
        running = true
        defer { running = false }

        // Register deliberately created owned local Herds, never shared
        // roots or a synthetic default created for a pending cloud import.
        let localIDs = try await contextFactory.ownedReplicationHerdIDs()
        let known = Set(await transport.knownZones())
        for id in localIDs {
            let zone = HerdTransferZone.owned(id)
            if !known.contains(zone) {
                try await transport.register(zone, allowCreation: true)
            }
        }
        try await transport.fetch()
        var imported = Set<UUID>()
        var failures: [UUID: String] = [:]
        for zone in await transport.knownZones() {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            do {
                guard zone == .owned(zone.herdID) else { throw HerdTransferError.invalidState }
                let local = try await contextFactory.captureOwnedReplicationHerd(zone.herdID)
                if try await transport.resumeInitialPublication(zone, local: local) {
                    continue
                }
                let snapshot = try await transport.snapshot(for: zone)
                guard !snapshot.removed, !snapshot.blocked else { throw HerdTransferError.remoteRemoved }
                guard snapshot.fetched else { throw HerdTransferError.incompleteRemoteGraph }
                let desired: HerdRecordGraph
                switch (local, snapshot.remote, snapshot.acknowledged) {
                case (let local?, nil, nil):
                    // New local-only Herd. Only the transport may confirm
                    // that its zone has never been published.
                    desired = local
                case (nil, let remote?, nil):
                    desired = remote
                case (let local?, let remote?, let base?):
                    desired = try HerdRecordGraph.reconcile(base: base, local: local, remote: remote)
                case (let local?, let remote?, nil) where local == remote:
                    desired = local
                default:
                    // No common ancestor, a missing previously acknowledged
                    // root, or an incomplete transfer is not permission to
                    // overwrite either copy.
                    throw HerdRecordError.conflict(
                        HerdRecordIdentity(entity: "Herd", id: zone.herdID), "baseline"
                    )
                }
                try await transport.verifySession()
                guard !stopped else { throw CancellationError() }
                if local != desired {
                    try await contextFactory.applyOwnedReplicationHerd(desired, replacing: local)
                    imported.insert(zone.herdID)
                }
                // A failed disk commit never acknowledges a remote version.
                // A later local edit is retained and captured on the next pass.
                try await transport.queue(local: desired, against: snapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures[zone.herdID] = error.localizedDescription
                try await transport.suspend(zone, reason: error.localizedDescription)
                ReliabilityLog.persistenceFailure("owned-herd-reconciliation", error: error)
            }
        }

        // Already durable pending records are also eligible here. This lets
        // an interrupted root-last publication finish after a cold launch.
        guard !stopped else { throw CancellationError() }
        try await transport.send()
        let pending = Set(await transport.outstandingZones().map(\.herdID))
        return Outcome(imported: imported, pending: pending.union(failures.keys), failures: failures)
    }

    func stop() async {
        stopped = true
        await transport.stop()
    }
}
