import Foundation

/// A portable snapshot of the owned Herd graphs only. No CloudKit credentials,
/// transfer metadata, SQLite object URIs, participant cache or device settings.
struct HerdBackupArchive: Codable, Sendable {
    private static let currentFormat = "yaHerd-owned-herds"
    private static let currentVersion = 1

    let format: String
    let version: Int
    let createdAt: Date
    let herds: [HerdRecordGraph]

    init(createdAt: Date, herds: [HerdRecordGraph]) {
        format = Self.currentFormat
        version = Self.currentVersion
        self.createdAt = createdAt
        self.herds = herds
    }

    func validate() throws {
        guard format == Self.currentFormat, version == Self.currentVersion,
              createdAt.timeIntervalSinceReferenceDate.isFinite,
              !herds.isEmpty, Set(herds.map(\.herdID)).count == herds.count else {
            throw HerdBackupError.invalidArchive
        }
        for herd in herds {
            let records = try herd.indexedRecords()
            guard let root = records[herd.rootIdentity],
                  case .string(let name)? = root.attributes["name"],
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  case .date? = root.attributes["createdAt"],
                  case .date? = root.attributes["updatedAt"] else {
                throw HerdBackupError.invalidArchive
            }
        }
    }

    @concurrent
    static func read(from url: URL) async throws -> Self {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let archive = try JSONDecoder().decode(Self.self, from: data)
        try archive.validate()
        return archive
    }

    /// Restore the original identity only when it is safe to do so. Copies
    /// retain record IDs and historical snapshots within their own new Herd;
    /// all relationships to the original root are redirected to the new root.
    func recoveryGraphs(existing: Set<UUID>, forceCopies: Bool) throws -> [HerdRecordGraph] {
        try validate()
        var reserved = existing.union(herds.map(\.herdID))
        return try herds.map { graph in
            guard forceCopies || existing.contains(graph.herdID) else { return graph }
            var newID = UUID()
            while reserved.contains(newID) { newID = UUID() }
            reserved.insert(newID)
            let newRoot = HerdRecordIdentity(entity: "Herd", id: newID)
            let records = try graph.records.map { record in
                var attributes = record.attributes
                if record.identity == graph.rootIdentity {
                    guard case .string(let name)? = attributes["name"] else {
                        throw HerdBackupError.invalidArchive
                    }
                    attributes["name"] = .string(name + " (Recovered)")
                }
                return HerdRecord(
                    identity: record.identity == graph.rootIdentity ? newRoot : record.identity,
                    attributes: attributes,
                    links: record.links.mapValues { link in
                        link == .record(graph.rootIdentity) ? .record(newRoot) : link
                    }
                )
            }
            return HerdRecordGraph.canonical(herdID: newID, records: records)
        }
    }
}

struct HerdBackupRestoreResult: Sendable {
    let restoredCount: Int
    let recoveredCopyCount: Int
}

enum HerdBackupError: LocalizedError {
    case unavailable
    case empty
    case invalidArchive
    case incompleteStore
    case pauseSynchronization

    var errorDescription: String? {
        switch self {
        case .unavailable: "Owned Herd storage is not available for backup."
        case .empty: "There are no owned Herds to back up."
        case .invalidArchive: "This file is not a valid, supported yaHerd backup."
        case .incompleteStore: "Some owned records cannot be included safely. No partial backup was created."
        case .pauseSynchronization: "Turn off iCloud synchronization and reopen storage before restoring a backup."
        }
    }
}
