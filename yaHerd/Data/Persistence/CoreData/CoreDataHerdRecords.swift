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

/// User-facing conflict evidence from an authorized Herd reconciliation.
struct HerdReconciliationConflict: Equatable, Sendable {
    let herdID: UUID
    let herdName: String?
    let record: HerdRecordIdentity
    let recordName: String?
    let property: String
    let localValue: String?
    let cloudValue: String?

    init(herdID: UUID, record: HerdRecordIdentity, property: String,
         local: HerdRecordGraph?, remote: HerdRecordGraph?) {
        self.herdID = herdID
        self.record = record
        self.property = property
        herdName = Self.name(of: local?.rootIdentity, in: local) ?? Self.name(of: remote?.rootIdentity, in: remote)
        recordName = Self.name(of: record, in: local) ?? Self.name(of: record, in: remote)
        localValue = Self.value(of: property, record: record, in: local)
        cloudValue = Self.value(of: property, record: record, in: remote)
    }

    private static func value(of property: String, record identity: HerdRecordIdentity,
                              in graph: HerdRecordGraph?) -> String? {
        guard property != "baseline", let graph else { return nil }
        let record = graph.records.first { $0.identity == identity }
        if property == "record" { return record == nil ? "Not present" : "Present" }
        if let value = record?.attributes[property] {
            switch value {
            case .null: return "Not set"
            case .string(let value): return value.isEmpty ? "(empty)" : value
            case .uuid(let value): return value.uuidString
            case .date(let value): return value.formatted(date: .abbreviated, time: .shortened)
            case .integer(let value): return String(value)
            case .double(let value): return String(value)
            case .boolean(let value): return value ? "Yes" : "No"
            case .binary: return nil
            }
        }
        if let link = record?.links[property] {
            switch link {
            case .null: return "Not set"
            case .record(let target):
                return name(of: target, in: graph) ?? target.entity + " " + target.id.uuidString
            }
        }
        return nil
    }

    private static func name(of identity: HerdRecordIdentity?, in graph: HerdRecordGraph?) -> String? {
        guard let identity, let graph else { return nil }
        if case .string(let name)? = graph.records.first(where: { $0.identity == identity })?.attributes["name"],
           !name.isEmpty {
            return name
        }
        if identity.entity == "Animal",
           let tag = graph.records.first(where: {
               $0.identity.entity == "AnimalTag" && $0.links["animal"] == .record(identity) &&
                   $0.attributes["isPrimary"] == .boolean(true) && $0.attributes["isActive"] == .boolean(true)
           }), case .string(let number)? = tag.attributes["number"], !number.isEmpty {
            return "Tag " + number
        }
        return nil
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

    static func matchesInterruptedUpdate(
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

    /// Three-way comparison against the last acknowledged remote graph.
    /// Disjoint changes survive; concurrent changes to the same value or
    /// update/delete races fail explicitly instead of dropping a local edit.
    /// Absence denotes deletion only in these complete, validated graphs.
    static func reconcile(
        base: Self, local: Self, remote: Self,
        previouslyQueued: Self? = nil,
        unacknowledged: Set<HerdRecordIdentity> = []
    ) throws -> Self {
        guard base.herdID == local.herdID, local.herdID == remote.herdID else {
            throw HerdRecordError.invalidGraph
        }
        var baseRecords = try base.indexedRecords()
        if let previouslyQueued {
            guard previouslyQueued.herdID == base.herdID else { throw HerdRecordError.invalidGraph }
            let queuedRecords = try previouslyQueued.indexedRecords()
            // A confirmed save is a newer ancestor for that record even when
            // another record in the same outgoing graph is still pending.
            // Retain the old ancestor for unconfirmed writes. The mixed
            // ancestor is not a graph to import; validate the inputs and the
            // final merged graph, not this per-record comparison state.
            let identities = Set(baseRecords.keys).union(queuedRecords.keys)
            guard unacknowledged.isSubset(of: identities) else { throw HerdRecordError.invalidGraph }
            for identity in identities where !unacknowledged.contains(identity) {
                baseRecords[identity] = queuedRecords[identity]
            }
        }
        let localRecords = try local.indexedRecords()
        let remoteRecords = try remote.indexedRecords()
        let identities = Set(baseRecords.keys)
            .union(localRecords.keys)
            .union(remoteRecords.keys)
        var merged: [HerdRecord] = []
        // Stable ordering keeps the first unresolved conflict consistent
        // across retries until the user resolves it.
        for identity in identities.sorted(by: {
            if $0.entity != $1.entity { return $0.entity < $1.entity }
            return $0.id.uuidString < $1.id.uuidString
        }) {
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
                    ) { key in
                        // A combined edit invalidates editors on both devices.
                        if identity.entity == "Animal", key == "editorRevision",
                           case .uuid? = previous.attributes[key],
                           case .uuid? = left.attributes[key],
                           case .uuid? = right.attributes[key] {
                            return .uuid(UUID())
                        }
                        // Only these two entities have generated modification
                        // timestamps. Retain the latest observed timestamp
                        // without choosing a winner for any business value.
                        if (identity.entity == "Herd" || identity.entity == "TagColorDefinition"),
                           key == "updatedAt",
                           case .date(let baseDate)? = previous.attributes[key],
                           case .date(let localDate)? = left.attributes[key],
                           case .date(let remoteDate)? = right.attributes[key] {
                            return .date(max(baseDate, max(localDate, remoteDate)))
                        }
                        return nil
                    },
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
        identity: HerdRecordIdentity,
        resolveConflict: (String) -> Value? = { _ in nil }
    ) throws -> [String: Value] {
        guard Set(base.keys) == Set(local.keys), Set(local.keys) == Set(remote.keys) else {
            throw HerdRecordError.invalidGraph
        }
        var result = local
        for key in base.keys.sorted() {
            if local[key] == remote[key] || remote[key] == base[key] {
                continue
            }
            if local[key] == base[key] {
                result[key] = remote[key]
            } else if let value = resolveConflict(key) {
                result[key] = value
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
        try stageNew([desired], in: store, context: context)
    }

    /// Stage an entire backup as new, independent Herds in one clean
    /// transaction. Every graph is validated by the same replication mapper.
    static func stageNew(
        _ graphs: [HerdRecordGraph], in store: NSPersistentStore,
        context: NSManagedObjectContext
    ) throws {
        guard !context.hasChanges, context.parent == nil,
              let coordinator = context.persistentStoreCoordinator,
              coordinator.persistentStores.contains(where: { $0 === store }),
              Set(graphs.map(\.herdID)).count == graphs.count else {
            throw HerdRecordError.invalidGraph
        }
        var stagedObjects = Set<NSManagedObject>()
        do {
            for desired in graphs {
                try validate(desired, against: coordinator.managedObjectModel)
                guard try CoreDataLookup().herd(id: desired.herdID, in: context) == nil else {
                    throw HerdRecordError.staleLocalGraph
                }
                try checkNewIdentities(
                    desired.records.filter { $0.identity != desired.rootIdentity },
                    herdID: desired.herdID, store: store, context: context
                )
                var objects: [HerdRecordIdentity: NSManagedObject] = [:]
                try stage(desired, objects: &objects, store: store, in: context,
                          previouslyStaged: stagedObjects)
                stagedObjects.formUnion(objects.values)
            }
            guard context.insertedObjects == stagedObjects,
                  context.updatedObjects.isEmpty, context.deletedObjects.isEmpty else {
                throw HerdRecordError.invalidGraph
            }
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
        store: NSPersistentStore, in context: NSManagedObjectContext,
        previouslyStaged: Set<NSManagedObject> = []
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
        let stagedObjects = Set(objects.values).union(previouslyStaged)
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

    func synchronize(generation: UInt64) async throws -> (state: HerdImportState, issue: CloudStoreActivity.Issue?) {
        guard access.isAuthorized(generation) else { throw HerdTransferError.unavailable }
        ReliabilityLog.persistenceEvent("replication-pass-started", detail: shared ? "shared" : "owned")
        var issue: CloudStoreActivity.Issue?
        if !shared {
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
                    ReliabilityLog.persistenceFailure("herd-deletion-recovery", error: error)
                }
            }
        }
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
                if local == nil, snapshot.remote == nil, snapshot.acknowledged == nil {
                    access.recordConflict(nil, for: zone, shared: shared, generation: generation)
                }
                phase = "merge"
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
                ReliabilityLog.persistenceFailure("herd-reconciliation-" + phase, error: error)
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
                    ReliabilityLog.persistenceFailure("herd-deletion-recovery", error: error)
                }
            }
        }
        let pending = Set(await transport.outstandingZones().map(\.herdID))
        issue = .combining(issue, await transport.transferIssue)
        if let issue { return (.failed, issue) }
        return (pending.union(pendingFailures).isEmpty ? .complete : .waiting, nil)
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
            try await active.owned.verifySession()
            return active
        }
        if let active {
            await active.owned.stop()
            await active.shared.stop()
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
            ReliabilityLog.persistenceEvent("replication-manual-retry", detail: busy ? "waiting for active operation" : "starting")
            do { try await acquireInteractive() }
            catch { return }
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
            ReliabilityLog.persistenceEvent("replication-session-preparing")
            let session = try await prepare()
            ReliabilityLog.persistenceEvent("replication-session-prepared")
            let owned = HerdReplicationPass(contextFactory: contextFactory, transport: session.owned, access: access, shared: false)
            let shared = HerdReplicationPass(contextFactory: contextFactory, transport: session.shared, access: access, shared: true)
            do {
                let result = try await owned.synchronize(generation: session.generation)
                ownedState = result.state
                ownedIssue = result.issue
            } catch is CancellationError { throw CancellationError() }
              catch {
                ownedIssue = .classify(error)
                ReliabilityLog.persistenceFailure("owned-replication", error: error)
            }
            do {
                let result = try await shared.synchronize(generation: session.generation)
                sharedState = result.state
                sharedIssue = result.issue
            } catch is CancellationError { throw CancellationError() }
              catch {
                sharedIssue = .classify(error)
                ReliabilityLog.persistenceFailure("shared-replication", error: error)
            }
        } catch is CancellationError {
            return
        } catch {
            verificationError = error as? CloudKitStoreAccessError
            ownedIssue = .classify(error)
            sharedIssue = ownedIssue
            if let account = verificationError,
               account == .differentAccount || account == .accountUnavailable {
                access.invalidate(generation: generation, verificationError: account)
            }
            ReliabilityLog.persistenceFailure("replication-session", error: error)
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
            ReliabilityLog.persistenceFailure("herd-deletion-local-cleanup", error: error)
            throw HerdRepositoryError.deletionPending
        }
        do {
            try access.forgetDeletedOwnedZone(.owned(id), generation: session.generation)
        } catch {
            // The local and cloud records are gone. Retry metadata cleanup
            // during reconciliation rather than reporting a failed deletion.
            ReliabilityLog.persistenceFailure("herd-deletion-metadata-cleanup", error: error)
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

    func stop() async {
        stopped = true
        if let active {
            await active.owned.stop()
            await active.shared.stop()
        }
        active = nil
    }
}
