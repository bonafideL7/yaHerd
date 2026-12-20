import CloudKit
import CryptoKit
@preconcurrency import CoreData
import Foundation
import Synchronization
import UIKit
import Combine

enum CoreDataStoreAccessMode: Equatable, Sendable {
    case readWrite
    case readOnly
}

/// A mirrored store must not be opened using an unverified Apple Account.
/// The binding is written beside the stores before mirroring can start, so it
/// survives process termination and ordinary restoration of the app directory.
enum CloudKitStoreAccessError: LocalizedError, Equatable, Sendable {
    case accountUnavailable
    case accountTemporarilyUnavailable
    case differentAccount
    case differentEnvironment
    case unboundMirroredStore
    case adoptionRequired
    case bindingUnavailable
    case mirroredStoreRequiresCloudKit
    case storeRetirementFailed

    var errorDescription: String? {
        switch self {
        case .accountUnavailable:
            "yaHerd could not verify your iCloud account. Check that you are signed in to the original Apple Account in Settings and have an internet connection, then tap Try Again. Your existing records have not been replaced."
        case .accountTemporarilyUnavailable:
            "Your iCloud account is temporarily unavailable. yaHerd will retry when iCloud reports a change in account status. Your existing records are preserved."
        case .differentAccount:
            "These local stores belong to another Apple Account. Return to the original account to open them. yaHerd will not reassign, delete or upload them to a different account."
        case .differentEnvironment:
            "These local stores belong to a different iCloud environment. Open them with the original development or production build. yaHerd will not copy development records into production."
        case .unboundMirroredStore:
            "Existing mirrored store files have no verified account binding. They have been left untouched. For development, use a known local-only backup or a clean installation instead of adopting these caches."
        case .adoptionRequired:
            "An existing private store has no verified account binding or authorization to synchronize local data. Existing store files have not been replaced."
        case .bindingUnavailable:
            "The local account binding could not be read or saved. Existing files have not been replaced."
        case .mirroredStoreRequiresCloudKit:
            "These files may contain iCloud data. Open them in the iCloud-enabled build using their original account. Local-only mode cannot safely expose them."
        case .storeRetirementFailed:
            "Storage could not be safely closed. Reopen yaHerd before attempting another storage connection. Existing records have not been replaced."
        }
    }
}

/// In-memory result of a cloud preflight. It is not a local-access grant;
/// the persistence adapter verifies the same account again before attachment.
struct CloudMirroringAuthorization: Equatable, Sendable {
    fileprivate let accountDigest: Data
    fileprivate let privateStoreURL: URL
    fileprivate let requiresExistingBinding: Bool
    fileprivate let allowLocalAdoption: Bool
}

enum CloudKitStoreAccountBinding {
    private static let fileName = "yaHerd-cloud-account.v1"

    private static func bindingURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    static func hasStoreArtifacts(at url: URL, fileManager: FileManager = .default) -> Bool {
        ["", "-wal", "-shm", "-journal"].contains {
            fileManager.fileExists(atPath: url.path + $0)
        }
    }

    /// Indicates a previous binding attempt, not current account authorization.
    /// Opening the stores still requires verification of the existing binding.
    static func hasAccountBinding(at privateURL: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: bindingURL(for: privateURL).path)
    }

    /// Used by local-only startup and recovery; the sidecar is never exported.
    static func mayContainCloudRecords(at privateURL: URL, fileManager: FileManager = .default) -> Bool {
        hasAccountBinding(at: privateURL, fileManager: fileManager) ||
            hasStoreArtifacts(
                at: privateURL.deletingLastPathComponent()
                    .appendingPathComponent(CoreDataPersistentContainer.sharedStoreFileName),
                fileManager: fileManager
            )
    }

    private struct Binding: Codable {
        let accountDigest: Data
        let localIdentityDigest: Data?
        // The opaque system identity is compared as an object, not as an
        // assumed Data representation or a hash of an archive.
        var localIdentityArchive: Data? = nil
        // Existing prelaunch bindings were created only in development.
        let environment: String?
    }

    private static var environment: String {
        #if YAHERD_ICLOUD_PRODUCTION
        "Production"
        #else
        "Development"
        #endif
    }

    // This is corroborating evidence for local access, not proof of a
    // CloudKit login. Apple's opaque token supports object equality; the
    // archived bytes themselves are not a stable identity.
    private static func archiveLocalIdentity() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken as? NSObject,
              token is NSSecureCoding else { return nil }
        guard let archive = try? NSKeyedArchiver.archivedData(
            withRootObject: token, requiringSecureCoding: true
        ), matchesLocalIdentity(archive) else { return nil }
        return archive
    }

    private static func matchesLocalIdentity(_ archive: Data) -> Bool {
        guard let token = FileManager.default.ubiquityIdentityToken as? NSObject,
              let previous = try? NSKeyedUnarchiver.unarchivedObject(
                  ofClasses: [type(of: token), NSData.self, NSString.self, NSNumber.self,
                              NSArray.self, NSDictionary.self, NSDate.self, NSUUID.self],
                  from: archive
              ) else { return false }
        return token.isEqual(previous)
    }

    // Existing pre-release bindings may contain a digest of a Data token.
    // Keep exact matching evidence, but never synthesize it from a nil token.
    private static func localIdentityDigest() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken as? Data,
              !token.isEmpty else { return nil }
        return Data(SHA256.hash(data: token))
    }

    private static func matchesLocalIdentity(_ binding: Binding) -> Bool {
        if let archive = binding.localIdentityArchive {
            return matchesLocalIdentity(archive)
        }
        guard let identity = localIdentityDigest() else { return false }
        return binding.localIdentityDigest == identity
    }

    /// Local evidence is only sufficient for a previously verified binding.
    /// It never establishes a new CloudKit identity or authorizes a remote operation.
    static func matchesPreviouslyVerifiedLocalIdentity(at privateURL: URL) -> Bool {
        guard let data = try? Data(contentsOf: bindingURL(for: privateURL)),
              let binding = try? JSONDecoder().decode(Binding.self, from: data),
              binding.accountDigest.count == 32,
              (binding.environment ?? "Development") == environment else { return false }
        return matchesLocalIdentity(binding)
    }

    /// The private SQLite store is local application data. Its binding
    /// identifies the permitted remote destination, not the local device owner.
    /// No shared store or mirroring delegate may be attached on this path.
    static func validateOwnedLocalStore(at privateURL: URL) throws {
        guard FileManager.default.fileExists(atPath: privateURL.path),
              let data = try? Data(contentsOf: bindingURL(for: privateURL)),
              let binding = try? JSONDecoder().decode(Binding.self, from: data),
              binding.accountDigest.count == 32 else {
            throw CloudKitStoreAccessError.bindingUnavailable
        }
        guard (binding.environment ?? "Development") == environment else {
            throw CloudKitStoreAccessError.differentEnvironment
        }
    }

    /// Preflight is performed with the owned store still available locally.
    /// It neither opens stores nor changes their binding. Mirroring attachment
    /// performs a fresh check, so a preflight is never an authorization grant.
    static func preflightMirroring(
        at privateURL: URL, allowLocalAdoption: Bool, requiresExistingBinding: Bool
    ) async throws -> CloudMirroringAuthorization {
        guard let digest = try await verifyAndBind(
            privateURL: privateURL,
            sharedURL: privateURL.deletingLastPathComponent()
                .appendingPathComponent(CoreDataPersistentContainer.sharedStoreFileName),
            allowLocalAdoption: allowLocalAdoption, requiresExistingBinding: requiresExistingBinding,
            preflightOnly: true
        ) else { throw CloudKitStoreAccessError.bindingUnavailable }
        return CloudMirroringAuthorization(
            accountDigest: digest, privateStoreURL: privateURL.standardizedFileURL.resolvingSymlinksInPath(),
            requiresExistingBinding: requiresExistingBinding, allowLocalAdoption: allowLocalAdoption
        )
    }

    static func boundAccountDigest(at privateURL: URL) -> Data? {
        guard let data = try? Data(contentsOf: bindingURL(for: privateURL)),
              let binding = try? JSONDecoder().decode(Binding.self, from: data),
              binding.accountDigest.count == 32,
              (binding.environment ?? "Development") == environment else { return nil }
        return binding.accountDigest
    }

    /// The enabled local route is already open. Binding authorizes only
    /// transfer to the original account; it never replaces the local store.
    static func authorizeReplication(
        at privateURL: URL, expected: CloudMirroringAuthorization? = nil
    ) async throws -> CloudMirroringAuthorization {
        let existing = hasAccountBinding(at: privateURL)
        let authorization = try await preflightMirroring(
            at: privateURL, allowLocalAdoption: !existing, requiresExistingBinding: existing
        )
        if let expected {
            guard expected.privateStoreURL == authorization.privateStoreURL,
                  expected.accountDigest == authorization.accountDigest else {
                throw CloudKitStoreAccessError.differentAccount
            }
        }
        _ = try await verifyAndBind(
            privateURL: privateURL,
            sharedURL: privateURL.deletingLastPathComponent().appendingPathComponent(CoreDataPersistentContainer.sharedStoreFileName),
            allowLocalAdoption: !existing, requiresExistingBinding: existing,
            expectedAccountDigest: authorization.accountDigest
        )
        return authorization
    }

    private static func isTransientTransportFailure(_ error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == CKError.errorDomain,
              let code = CKError.Code(rawValue: failure.code) else { return false }
        switch code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return true
        default:
            return false
        }
    }

    private static func isTemporaryAccountFailure(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == CKError.errorDomain &&
            failure.code == CKError.Code.accountTemporarilyUnavailable.rawValue
    }

    private static func verifyAndBind(
        privateURL: URL, sharedURL: URL, allowLocalAdoption: Bool,
        requiresExistingBinding: Bool = false,
        preflightOnly: Bool = false,
        expectedAccountDigest: Data? = nil
    ) async throws -> Data? {
        let url = bindingURL(for: privateURL)
        let existing: Binding?
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                existing = try JSONDecoder().decode(Binding.self, from: data)
                guard existing?.accountDigest.count == 32 else {
                    throw CloudKitStoreAccessError.bindingUnavailable
                }
            } catch {
                throw CloudKitStoreAccessError.bindingUnavailable
            }
            guard (existing?.environment ?? "Development") == environment else {
                throw CloudKitStoreAccessError.differentEnvironment
            }
        } else {
            guard !requiresExistingBinding else { throw CloudKitStoreAccessError.bindingUnavailable }
            existing = nil
            guard !hasStoreArtifacts(at: sharedURL) else {
                throw CloudKitStoreAccessError.unboundMirroredStore
            }
        }

        let cloud = CKContainer(identifier: CoreDataPersistentContainer.cloudKitContainerIdentifier)
        let originalToken = FileManager.default.ubiquityIdentityToken
        let localIdentity = localIdentityDigest()
        let localIdentityArchive = archiveLocalIdentity()
        // This path always establishes the exact CloudKit identity. The local
        // authorization path is separate; a failed remote check never binds
        // or silently treats the account as remotely verified.
        do {
            let status = try await cloud.accountStatus()
            ReliabilityLog.persistenceEvent("icloud-account-status", detail: String(describing: status))
            if status == .temporarilyUnavailable || status == .couldNotDetermine {
                throw CloudKitStoreAccessError.accountTemporarilyUnavailable
            }
            guard status == .available else {
                throw CloudKitStoreAccessError.accountUnavailable
            }
        } catch CloudKitStoreAccessError.accountTemporarilyUnavailable {
            ReliabilityLog.persistenceEvent("icloud-account-temporarily-unavailable")
            throw CloudKitStoreAccessError.accountTemporarilyUnavailable
        } catch {
            ReliabilityLog.persistenceFailure("icloud-account-status", error: error)
            if isTemporaryAccountFailure(error) {
                throw CloudKitStoreAccessError.accountTemporarilyUnavailable
            }
            if isTransientTransportFailure(error) {
                throw CloudKitStoreAccessError.accountTemporarilyUnavailable
            }
            throw CloudKitStoreAccessError.accountUnavailable
        }

        let digest: Data
        do {
            let user = try await cloud.userRecordID()
            digest = Data(SHA256.hash(data: Data(user.recordName.utf8)))
        } catch {
            try Task.checkCancellation()
            ReliabilityLog.persistenceFailure("icloud-account-identity", error: error)
            if isTemporaryAccountFailure(error) {
                throw CloudKitStoreAccessError.accountTemporarilyUnavailable
            }
            if isTransientTransportFailure(error) {
                throw CloudKitStoreAccessError.accountTemporarilyUnavailable
            }
            throw CloudKitStoreAccessError.accountUnavailable
        }
        try Task.checkCancellation()

        // An account transition during the asynchronous CloudKit identity
        // lookup must not authorize a cached store, even before notifications arrive.
        let currentToken = FileManager.default.ubiquityIdentityToken
        let tokenUnchanged: Bool
        switch (originalToken, currentToken) {
        case (nil, nil): tokenUnchanged = true
        case (let previous?, let current?): tokenUnchanged = previous.isEqual(current)
        default: tokenUnchanged = false
        }
        guard tokenUnchanged, localIdentityDigest() == localIdentity,
              localIdentityArchive.map({ matchesLocalIdentity($0) }) ?? true else {
            ReliabilityLog.persistenceEvent("icloud-account-verification-invalidated", detail: "local identity changed during verification")
            throw CloudKitStoreAccessError.accountUnavailable
        }
        if let expectedAccountDigest, expectedAccountDigest != digest {
            throw CloudKitStoreAccessError.differentAccount
        }
        if let existing {
            guard existing.accountDigest == digest else {
                throw CloudKitStoreAccessError.differentAccount
            }
            if preflightOnly { return digest }
            // Refresh corroborating evidence only after exact CloudKit
            // identity verification, never during an offline fallback.
            if (!matchesLocalIdentity(existing) ||
                (existing.localIdentityArchive == nil && localIdentityArchive != nil)),
               localIdentityArchive != nil || localIdentity != nil {
                do {
                    let candidate = try JSONEncoder().encode(Binding(
                        accountDigest: digest, localIdentityDigest: localIdentity,
                        localIdentityArchive: localIdentityArchive, environment: environment
                    ))
                    try installVerifiedLocalEvidence(candidate, at: privateURL)
                } catch {
                    throw CloudKitStoreAccessError.bindingUnavailable
                }
            }
            return nil
        }

        if hasStoreArtifacts(at: privateURL), !allowLocalAdoption {
            throw CloudKitStoreAccessError.adoptionRequired
        }
        if preflightOnly { return digest }
        // The verified identity is unchanged; only remote verification binds a store.
        do {
            try JSONEncoder().encode(Binding(
                accountDigest: digest, localIdentityDigest: localIdentity,
                localIdentityArchive: localIdentityArchive, environment: environment
            )).write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw CloudKitStoreAccessError.bindingUnavailable
        }
        return nil
    }

    /// Called only after exact remote account verification. Do not replace a binding
    /// if either the account digest or local identity has changed.
    private static func installVerifiedLocalEvidence(_ candidate: Data, at privateURL: URL) throws {
        let url = bindingURL(for: privateURL)
        let current = try JSONDecoder().decode(Binding.self, from: Data(contentsOf: url))
        let verified = try JSONDecoder().decode(Binding.self, from: candidate)
        guard current.accountDigest == verified.accountDigest,
              (current.environment ?? "Development") == environment,
              verified.environment == environment,
              matchesLocalIdentity(verified) else {
            throw CloudKitStoreAccessError.bindingUnavailable
        }
        try candidate.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Local SQLite contents alone cannot establish whether iCloud has finished importing.
enum HerdImportState: Equatable, Sendable {
    case localOnly
    case waiting
    case complete
    case failed
    case accountUnavailable
    case accountChanged

    var blocksHerdAccess: Bool {
        self == .accountUnavailable || self == .accountChanged
    }
}

/// Local inspection only: a complete result does not attest to server delivery.
enum HerdGraphVerification: Equatable, Sendable {
    case checking
    case complete
    case waitingForMembership(Int)
    case inconsistent
    case unavailable
}

enum HerdShareMembership: Equatable, Sendable {
    case complete
    case incomplete(missingCount: Int)
}

/// Local cache discovery, not confirmation of server-side delivery.
enum HerdShareDiscovery: Equatable, Sendable {
    case unshared
    case existing(membership: HerdShareMembership)
}

enum CoreDataHerdSharingError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case readOnly
    case notOwned
    case selectionChanged
    case inProgress
    case awaitingPrivateImport
    case invalidGraph
    case conflictingMembership
    case incompleteMembership
    case operationFailed
    case publicShareUnsupported
    case invalidRecipient
    case unsafeParticipant
    case sharingNetworkUnavailable
    case sharingPermissionDenied
    case sharingConflict

    var errorDescription: String? {
        switch self {
        case .notConfigured: "iCloud sharing is not enabled for this launch."
        case .readOnly: "Sharing is unavailable in read-only recovery."
        case .notOwned: "Only the Herd owner can prepare a share."
        case .selectionChanged: "The selected Herd changed. Open the intended Herd again."
        case .inProgress: "Herd sharing is already in progress. Try again when it finishes."
        case .awaitingPrivateImport: "Wait for the owned Herds' iCloud import to complete before creating a share."
        case .invalidGraph: "The Herd has inconsistent relationships. Sharing cannot safely proceed."
        case .conflictingMembership: "Records already belong to another share. Sharing cannot safely proceed."
        case .incompleteMembership: "The complete share membership is not yet available. Check iCloud activity and try again."
        case .operationFailed: "iCloud could not prepare the Herd share. Check iCloud activity and try again."
        case .publicShareUnsupported: "This Herd has public sharing enabled. Invitation-only sharing cannot safely open it."
        case .invalidRecipient: "Enter another person's Apple Account email address."
        case .unsafeParticipant: "Remove existing participants with unrestricted or unidentified access before inviting anyone else."
        case .sharingNetworkUnavailable: "iCloud sharing is temporarily unavailable. Check your connection and try again."
        case .sharingPermissionDenied: "iCloud denied this sharing operation. Check your account and ownership."
        case .sharingConflict: "Sharing changed on another device. Reopen sharing before trying again."
        }
    }
}

/// A value-only snapshot of each operation for one loaded persistent store.
/// An export outcome must never be substituted for an import outcome.
struct CloudStoreActivity: Equatable, Sendable {
    enum Issue: Equatable, Sendable {
        case network
        case permission
        case storageQuota
        case service
        case multiple
        case other(domain: String, code: Int)

        static func classify(_ error: Error) -> Self {
            if (error as? HerdTransferError) == .stalled { return .service }
            let failure = error as NSError
            let unclassified = Self.other(domain: failure.domain, code: failure.code)
            guard let cloudError = error as? CKError else { return unclassified }
            if cloudError.code == .partialFailure, let failures = cloudError.partialErrorsByItemID {
                return failures.values.reduce(nil as Self?) { combined, failure in
                    let item = (failure as? CKError)?.code == .partialFailure ? unclassified : classify(failure)
                    return combining(combined, item)
                } ?? unclassified
            }
            switch cloudError.code {
            case .networkUnavailable, .networkFailure: return .network
            case .permissionFailure, .notAuthenticated: return .permission
            case .quotaExceeded: return .storageQuota
            case .serviceUnavailable, .zoneBusy, .requestRateLimited: return .service
            default: return unclassified
            }
        }

        static func combining(_ first: Self?, _ second: Self?) -> Self? {
            guard let first else { return second }
            guard let second else { return first }
            return first == second ? first : .multiple
        }
    }

    struct Outcome: Equatable, Sendable {
        let startDate: Date
        let endDate: Date?
        let state: HerdImportState
        var issue: Issue? = nil
        // Consecutive observed failures for this store and operation type,
        // retained while a retry is in progress. Not a queue depth.
        var consecutiveFailures: Int = 0
        var lastSuccessfulCompletion: Date? = nil

    }

    var setup: Outcome?
    var importing: Outcome?
    var exporting: Outcome?
    var reconciliationConflicts: [HerdReconciliationConflict] = []
}

/// Converts transfer failures into a report-safe label without exposing payloads,
/// record IDs, error descriptions, or arbitrary error domains.
nonisolated enum ReplicationDiagnosticFailure {
    static func describe(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let transfer = error as? HerdTransferError { return "HerdTransferError.\(transfer)" }
        if let account = error as? CloudKitStoreAccessError { return "CloudKitStoreAccessError.\(account)" }
        if let record = error as? HerdRecordError {
            switch record {
            case .invalidIdentity: return "HerdRecordError.invalidIdentity"
            case .invalidGraph: return "HerdRecordError.invalidGraph"
            case .unsupportedProperty: return "HerdRecordError.unsupportedProperty"
            case .invalidValue: return "HerdRecordError.invalidValue"
            case .staleLocalGraph: return "HerdRecordError.staleLocalGraph"
            case .conflict: return "HerdRecordError.conflict"
            }
        }
        let failure = error as NSError
        let domains = [CKErrorDomain, NSCocoaErrorDomain, NSURLErrorDomain, NSPOSIXErrorDomain]
        let domain = domains.contains(failure.domain) ? failure.domain : "OtherError"
        return "\(domain) code=\(failure.code)"
    }
}

extension ReliabilityLog {
    nonisolated static func replicationFailure(_ operation: String, error: Error, scope: String? = nil) {
        persistenceFailure(operation, error: error)
        let reason = ReplicationDiagnosticFailure.describe(error)
        recordReplicationDiagnostic(operation, detail: [scope, reason].compactMap { $0 }.joined(separator: " "))
    }
}

/// Application-facing values only; never expose store UUIDs or raw server error details.
struct CloudStorageActivity: Equatable, Sendable {
    let accessState: HerdImportState
    let owned: CloudStoreActivity?
    let shared: CloudStoreActivity?
    var accountVerificationDeferred = false
    var accountVerificationError: CloudKitStoreAccessError? = nil
    var olderCloudFormatPresent = false
    var synchronizationStarted: Date? = nil
    var lastSuccessfulSynchronization: Date? = nil
}

struct StorageActivitySnapshot: Equatable, Sendable {
    let lastLocalSave: Date?
    let cloud: CloudStorageActivity?
}

final class CoreDataPersistentContainer {
    static let modelName = "yaHerdModel"
    static let storeFileName = "yaHerd.sqlite"
    static let sharedStoreFileName = "yaHerd-shared.sqlite"
    // A native mirroring cache is not an application-authorized record cache.
    // Leave pre-release native shared files untouched.
    static let replicationSharedStoreFileName = "yaHerd-shared-records.sqlite"

    static func isSharedStoreFile(_ name: String?) -> Bool {
        name == sharedStoreFileName || name == replicationSharedStoreFileName
    }
    static let remoteStoreChangeNotification = Notification.Name.NSPersistentStoreRemoteChange
    static let accountStatusChangedNotification = Notification.Name.CKAccountChanged
    static let herdImportStateChanged = Notification.Name("yaHerd.herdImportStateChanged")
    static let storageActivityChanged = Notification.Name("yaHerd.storageActivityChanged")
    // Must match the app's CloudKit capability when that capability is enabled.
    static let cloudKitContainerIdentifier = "iCloud.ltd.yaherd"

    private struct StoreLoadProgress {
        let continuation: CheckedContinuation<Void, Error>
        var remaining: Int
        var firstFailure: CoreDataPersistenceError? = nil
    }

    private let container: NSPersistentContainer
    let accessMode: CoreDataStoreAccessMode
    let storeURL: URL?
    private let accountObservers: [any NSObjectProtocol]
    let replicationAccess: HerdReplicationAccess?
    let historyWakeups: CoreDataHistoryWakeups?
    private let historyObserver: (any NSObjectProtocol)?
    private(set) var isRetiring = false
    private var observersRemoved = false
    // Accessed only while the factory's persistence mutex is held. Contexts
    // are weakly tracked so pending work, not retained UI, determines readiness.
    private let activeContexts = NSHashTable<NSManagedObjectContext>.weakObjects()

    func beginRuntimeReload() {
        isRetiring = true
        replicationAccess?.retire()
        historyWakeups?.finish()
    }

    func closeRetiredStoresIfIdle() -> Bool? {
        guard isRetiring, activeContexts.allObjects.isEmpty else { return nil }
        removeObservers()
        do {
            try Self.detachStores(from: container)
            return true
        } catch {
            ReliabilityLog.persistenceSaveFailure("runtime-store-detach", error: error)
            return false
        }
    }

    var cloudStorageActivity: CloudStorageActivity? {
        replicationAccess?.activity
    }

    var herdImportState: HerdImportState {
        if isRetiring { return .accountUnavailable }
        return replicationAccess?.activity.accessState ?? .localOnly
    }

    private init(
        container: NSPersistentContainer,
        accessMode: CoreDataStoreAccessMode,
        storeURL: URL?,
        accountObservers: [any NSObjectProtocol] = [],
        replicationAccess: HerdReplicationAccess? = nil,
        historyWakeups: CoreDataHistoryWakeups? = nil,
        historyObserver: (any NSObjectProtocol)? = nil
    ) {
        self.container = container
        self.accessMode = accessMode
        self.storeURL = storeURL
        self.accountObservers = accountObservers
        self.replicationAccess = replicationAccess
        self.historyWakeups = historyWakeups
        self.historyObserver = historyObserver
    }

    deinit {
        removeObservers()
    }

    private func removeObservers() {
        guard !observersRemoved else { return }
        observersRemoved = true
        if let historyObserver {
            NotificationCenter.default.removeObserver(historyObserver)
        }
        historyWakeups?.finish()
        for observer in accountObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static func load(
        storeURL: URL,
        accessMode: CoreDataStoreAccessMode = .readWrite
    ) async throws -> CoreDataPersistentContainer {
        try await load(
            storeURL: storeURL,
            storeType: NSSQLiteStoreType,
            accessMode: accessMode
        )
    }

    /// Open the original owned private store without network authorization.
    /// Retain its binding and persistent history; never attach the shared store.
    static func loadPausedCloudKit(storeURL: URL) async throws -> CoreDataPersistentContainer {
        try CloudKitStoreAccountBinding.validateOwnedLocalStore(at: storeURL)
        return try await load(
            storeURL: storeURL, storeType: NSSQLiteStoreType,
            accessMode: .readWrite, pausedCloudKit: true
        )
    }

    /// Open the authoritative private store and a separately authorized
    /// participant cache. Neither description has native mirroring options.
    static func loadReplication(
        storeURL: URL, authorization: CloudMirroringAuthorization? = nil
    ) async throws -> CoreDataPersistentContainer {
        if CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL) {
            try CloudKitStoreAccountBinding.validateOwnedLocalStore(at: storeURL)
        } else if CloudKitStoreAccountBinding.mayContainCloudRecords(at: storeURL) {
            throw CloudKitStoreAccessError.unboundMirroredStore
        }
        let sharedURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent(replicationSharedStoreFileName)
        return try await load(
            storeURL: storeURL, storeType: NSSQLiteStoreType,
            accessMode: .readWrite, pausedCloudKit: true, replicationSharedURL: sharedURL,
            replicationAuthorization: authorization
        )
    }

    static func inMemory() async throws -> CoreDataPersistentContainer {
        try await load(
            storeURL: nil,
            storeType: NSInMemoryStoreType,
            accessMode: .readWrite
        )
    }

    static func defaultStoreURL(
        fileManager: FileManager = .default,
        separateCloudStore: Bool = false,
        createDirectory: Bool = true
    ) throws -> URL {
        let applicationSupport = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: createDirectory
        )
        // Connecting to existing cloud Herds must not upload the local
        // default Herd or discard the local-only database.
        let directory = applicationSupport.appendingPathComponent(
            separateCloudStore ? "yaHerd-iCloud" : "yaHerd", isDirectory: true
        )
        if createDirectory {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        return directory.appendingPathComponent(storeFileName)
    }

    private static func detachStores(from container: NSPersistentContainer) throws {
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            try coordinator.remove(store)
        }
    }

    #if DEBUG
    static func developmentSchemaFingerprint() throws -> String {
        let hashes = try bundledModel.get().entityVersionHashesByName
        let signature = hashes.keys.sorted().map { name in
            name + ":" + (hashes[name]?.base64EncodedString() ?? "")
        }.joined(separator: "|")
        return Data(SHA256.hash(data: Data((cloudKitContainerIdentifier + "|" +
            HerdRecordTransport.recordType + "|payload:Bytes|" +
             HerdRecordTransport.deletionRecordType + "|\(HerdRecordTransport.deletionDateField):Date|" + signature).utf8))).base64EncodedString()
    }

    /// Dry-run validates
    /// the current model mapping and account without writing server data.
    /// Only a deliberate signed development command creates a schema probe.
    static func runDevelopmentSchemaValidation(initialize: Bool) async throws {
        #if YAHERD_ICLOUD_DEVELOPMENT
        let model = try bundledModel.get()
        for entity in model.entities {
            guard entity.attributesByName["id"]?.type == .uuid else { throw HerdRecordError.invalidIdentity }
            for attribute in entity.attributesByName.values {
                switch attribute.type {
                case .uuid, .string, .date, .integer64, .double, .boolean, .binaryData: break
                default: throw HerdRecordError.unsupportedProperty(attribute.name)
                }
            }
            for relationship in entity.relationshipsByName.values {
                guard let inverse = relationship.inverseRelationship,
                      inverse.isToMany != relationship.isToMany,
                      !inverse.isOrdered, !relationship.isOrdered else {
                    throw HerdRecordError.unsupportedProperty(relationship.name)
                }
            }
        }
        let cloud = CKContainer(identifier: cloudKitContainerIdentifier)
        guard try await cloud.accountStatus() == .available else {
            throw CloudKitStoreAccessError.accountUnavailable
        }
        let account = try await cloud.userRecordID()
        NSLog("yaHerd CloudKit schema: %@, payload (Bytes); %@, %@ (Date)",
              HerdRecordTransport.recordType, HerdRecordTransport.deletionRecordType, HerdRecordTransport.deletionDateField)
        guard initialize else { return }
        let database = cloud.privateCloudDatabase
        let zoneID = CKRecordZone.ID(zoneName: "yaHerd.SchemaProbe." + UUID().uuidString)
        let record = CKRecord(recordType: HerdRecordTransport.recordType,
                              recordID: CKRecord.ID(recordName: "schema-probe", zoneID: zoneID))
        record["payload"] = Data("yaHerd development schema probe".utf8) as NSData
        // Keep the marker probe in the disposable zone, not the default zone
        // used for permanent deletion decisions by the production transport.
        let deletionRecord = HerdRecordTransport.makeDeletionRecord(
            id: CKRecord.ID(recordName: "deletion-schema-probe", zoneID: zoneID))
        guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
        _ = try await database.save(CKRecordZone(zoneID: zoneID))
        do {
            guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
            _ = try await database.save(record)
            guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
            _ = try await database.save(deletionRecord)
            guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
            _ = try await database.deleteRecordZone(withID: zoneID)
        } catch {
            if (try? await cloud.userRecordID()) == account {
                _ = try? await database.deleteRecordZone(withID: zoneID)
            }
            throw error
        }
        #else
        throw CoreDataPersistenceError.storeLoadFailed(url: nil, description: "Schema validation requires a signed Debug build.")
        #endif
    }
    #endif

    private static func load(
        storeURL: URL?,
        storeType: String,
        accessMode: CoreDataStoreAccessMode,
        pausedCloudKit: Bool = false,
        replicationSharedURL: URL? = nil,
        replicationAuthorization: CloudMirroringAuthorization? = nil
    ) async throws -> CoreDataPersistentContainer {
        if !pausedCloudKit, accessMode == .readWrite, let storeURL,
           CloudKitStoreAccountBinding.mayContainCloudRecords(at: storeURL) {
            throw CloudKitStoreAccessError.mirroredStoreRequiresCloudKit
        }
        let model = try bundledModel.get()
        let container = NSPersistentContainer(name: modelName, managedObjectModel: model)

        let description: NSPersistentStoreDescription
        if let storeURL {
            description = NSPersistentStoreDescription(url: storeURL)
        } else {
            description = NSPersistentStoreDescription()
        }
        description.type = storeType
        description.shouldAddStoreAsynchronously = true
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        if storeType == NSSQLiteStoreType {
            // This is the same physical private SQLite store used by CloudKit.
            // Once opened with persistent history, later local-only launches
            // must retain this option or Core Data forces it read-only.
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(
                true as NSNumber,
                forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey
            )
        }
        if accessMode == .readOnly {
            description.setOption(true as NSNumber, forKey: NSReadOnlyPersistentStoreOption)
        }
        var descriptions = [description]
        if let replicationSharedURL {
            guard let storeURL,
                  replicationSharedURL.standardizedFileURL.resolvingSymlinksInPath() != storeURL.standardizedFileURL.resolvingSymlinksInPath() else {
                throw HerdRecordError.invalidGraph
            }
            let shared = NSPersistentStoreDescription(url: replicationSharedURL)
            shared.type = NSSQLiteStoreType
            shared.shouldAddStoreAsynchronously = true
            shared.shouldMigrateStoreAutomatically = false
            shared.shouldInferMappingModelAutomatically = false
            shared.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            shared.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            descriptions.append(shared)
        }
        container.persistentStoreDescriptions = descriptions

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let progress = Mutex(StoreLoadProgress(continuation: continuation, remaining: descriptions.count))
                container.loadPersistentStores { description, error in
                    progress.withLock { state in
                        if let error, state.firstFailure == nil {
                            state.firstFailure = .storeLoadFailed(url: description.url, description: error.localizedDescription)
                        }
                        state.remaining -= 1
                        guard state.remaining == 0 else { return }
                        if let failure = state.firstFailure {
                            state.continuation.resume(throwing: failure)
                        } else {
                            state.continuation.resume()
                        }
                    }
                }
            }
        } catch {
            do {
                try detachStores(from: container)
            } catch {
                ReliabilityLog.persistenceSaveFailure("partial-store-detach", error: error)
                throw CloudKitStoreAccessError.storeRetirementFailed
            }
            throw error
        }
        let stores = container.persistentStoreCoordinator.persistentStores
        let loadedStoreURL = storeURL ?? stores.first?.url
        if let storeURL, let replicationSharedURL {
            guard let ownedID = stores.first(where: { $0.url == storeURL })?.identifier,
                  let sharedID = stores.first(where: { $0.url == replicationSharedURL })?.identifier else {
                try detachStores(from: container)
                throw HerdRecordError.invalidGraph
            }
            // Never bind an existing unqualified participant cache to a
            // different account. An interrupted first activation has only
            // an empty participant store.
            if !CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL),
               let sharedStore = stores.first(where: { $0.identifier == sharedID }) {
                let context = container.newBackgroundContext()
                let hasRows = try context.performAndWait {
                    for entity in model.entities {
                        guard let name = entity.name else { continue }
                        let request = NSFetchRequest<NSManagedObject>(entityName: name)
                        request.affectedStores = [sharedStore]
                        request.fetchLimit = 1
                        if try !context.fetch(request).isEmpty { return true }
                    }
                    return false
                }
                if hasRows {
                    try detachStores(from: container)
                    throw CloudKitStoreAccessError.unboundMirroredStore
                }
            }
            let access = HerdReplicationAccess(privateURL: storeURL, ownedStoreID: ownedID,
                                               sharedStoreID: sharedID, initialAuthorization: replicationAuthorization)
            let wakeups = CoreDataHistoryWakeups()
            let historyObserver = NotificationCenter.default.addObserver(
                forName: remoteStoreChangeNotification, object: container.persistentStoreCoordinator, queue: nil
            ) { _ in wakeups.requestProcessing() }
            let observers = [Notification.Name.CKAccountChanged, .NSUbiquityIdentityDidChange].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                    access.invalidate()
                    wakeups.requestProcessing()
                }
            }
            return CoreDataPersistentContainer(
                container: container, accessMode: accessMode, storeURL: storeURL,
                accountObservers: observers, replicationAccess: access,
                historyWakeups: wakeups, historyObserver: historyObserver
            )
        }
        return CoreDataPersistentContainer(container: container, accessMode: accessMode, storeURL: loadedStoreURL)
    }

    func replicationStoreIdentity(shared: Bool) throws -> String {
        let stores = container.persistentStoreCoordinator.persistentStores
        guard !isRetiring, accessMode == .readWrite else { throw HerdTransferError.unavailable }
        if let replicationAccess {
            let id = shared ? replicationAccess.sharedStoreID : replicationAccess.ownedStoreID
            guard stores.contains(where: { $0.identifier == id && $0.type == NSSQLiteStoreType }) else {
                throw HerdTransferError.unavailable
            }
            return id
        }
        guard !shared, stores.count == 1, let store = stores.first,
              store.type == NSSQLiteStoreType, store.url == storeURL,
              let identifier = store.identifier, !identifier.isEmpty else { throw HerdTransferError.unavailable }
        return identifier
    }

    /// Restore only into an independent local coordinator. A previously
    /// bound store must use new Herd identities, even if an original root is
    /// missing locally, because that identity might still exist in iCloud.
    func backupRestoreRequiresCopies() throws -> Bool {
        guard replicationAccess == nil, let storeURL else { throw HerdBackupError.pauseSynchronization }
        _ = try replicationStoreIdentity(shared: false)
        if CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL) {
            try CloudKitStoreAccountBinding.validateOwnedLocalStore(at: storeURL)
            return true
        }
        guard !CloudKitStoreAccountBinding.mayContainCloudRecords(at: storeURL),
              !CloudKitStoreAccountBinding.hasStoreArtifacts(
                  at: storeURL.deletingLastPathComponent().appendingPathComponent(Self.replicationSharedStoreFileName)
              ) else { throw HerdBackupError.unavailable }
        return false
    }

    var persistentStoreCoordinator: NSPersistentStoreCoordinator {
        container.persistentStoreCoordinator
    }

    func makeBackgroundContext() throws -> NSManagedObjectContext {
        guard !herdImportState.blocksHerdAccess else { throw HerdRepositoryError.accountUnavailable }
        let context = container.newBackgroundContext()
        activeContexts.add(context)
        return context
    }

    /// Verify owned and joined roots using the same store-qualified graph.
    /// Never move, purge, or recreate objects in response to incomplete imports.
    func verifyHerdMembership(rootID: NSManagedObjectID, objectIDs: [NSManagedObjectID]) throws -> HerdGraphVerification {
        if let replicationAccess {
            guard let store = rootID.persistentStore, objectIDs.contains(rootID),
                  objectIDs.allSatisfy({ !$0.isTemporaryID && $0.persistentStore === store }) else {
                return .inconsistent
            }
            if store.identifier == replicationAccess.ownedStoreID ||
                (store.identifier == replicationAccess.sharedStoreID && replicationAccess.canRead(rootID.uriRepresentation())) {
                return .complete
            }
            return .unavailable
        }
        return .unavailable
    }

    fileprivate static func hasNamedSharingIdentity(_ participant: CKShare.Participant) -> Bool {
        // CloudKit can vet a specified email at acceptance even if the
        // recipient does not yet have a resolved user record ID.
        participant.userIdentity.userRecordID != nil ||
            participant.userIdentity.lookupInfo?.emailAddress?.isEmpty == false
    }

    fileprivate static func hasUnsafeSharingRole(_ participant: CKShare.Participant) -> Bool {
        participant.role != .privateUser || !hasNamedSharingIdentity(participant)
    }

    fileprivate static func ownerRoster(_ share: CKShare) -> HerdSharingRoster {
        let guests = share.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }
        let participants = guests.enumerated().map { index, guest in
            let name = guest.userIdentity.nameComponents.map {
                PersonNameComponentsFormatter.localizedString(from: $0, style: .default)
            }
            let displayName = guest.userIdentity.lookupInfo?.emailAddress ??
                name.flatMap { $0.isEmpty ? nil : $0 } ?? "Participant \(index + 1)"
            let unsafe = hasUnsafeSharingRole(guest)
            let status: String
            if unsafe {
                status = "Unverified or delegated access"
            } else if guest.acceptanceStatus == .pending {
                status = "Invitation pending"
            } else if guest.acceptanceStatus == .accepted {
                status = guest.permission == .readWrite ? "Can edit records" : "Read-only access"
            } else {
                status = "Access unknown"
            }
            return HerdSharingRoster.Participant(
                id: guest.participantID, name: displayName, status: status,
                requiresReview: unsafe, isPending: guest.acceptanceStatus == .pending
            )
        }
        let canCopy = !guests.contains(where: hasUnsafeSharingRole) &&
            guests.contains { $0.acceptanceStatus == .pending }
        return HerdSharingRoster(participants: participants, invitationURL: canCopy ? share.url : nil)
    }

    /// Resolve permissions for an exact persisted object, never from a UI
    /// selection's cached participant label alone.
    func authorizedNewHerdStore() throws -> NSPersistentStore {
        guard accessMode == .readWrite, !herdImportState.blocksHerdAccess else {
            throw CoreDataPersistenceError.herdWriteNotAuthorized(.unavailable)
        }
        let stores = container.persistentStoreCoordinator.persistentStores
        if let replicationAccess {
            guard let store = stores.first(where: { $0.identifier == replicationAccess.ownedStoreID }) else {
                throw CoreDataPersistenceError.unscopedMultiStoreWrite
            }
            return store
        }
        guard stores.count == 1, let store = stores.first else {
            throw CoreDataPersistenceError.unscopedMultiStoreWrite
        }
        return store
    }

    /// A selected root can lose cached membership before the next directory
    /// refresh. Never rely on an already-open UI selection to authorize reads.
    func validateSelectedHerdAccess(rootIdentity: URL?) throws {
        guard !herdImportState.blocksHerdAccess else {
            throw HerdRepositoryError.accountUnavailable
        }
        if let replicationAccess {
            let coordinator = container.persistentStoreCoordinator
            guard let rootIdentity,
                  let rootID = coordinator.managedObjectID(forURIRepresentation: rootIdentity),
                  rootID.entity.name == CDHerd.coreDataEntityName,
                  let store = rootID.persistentStore,
                  store.identifier == replicationAccess.ownedStoreID ||
                    (store.identifier == replicationAccess.sharedStoreID && replicationAccess.canRead(rootIdentity)) else {
                throw HerdRepositoryError.missingHerd
            }
            return
        }
    }

    func authorization(rootID: NSManagedObjectID, recordID: NSManagedObjectID) -> HerdAuthorization {
        guard accessMode == .readWrite, !herdImportState.blocksHerdAccess,
              !rootID.isTemporaryID, !recordID.isTemporaryID,
              rootID.entity.name == CDHerd.coreDataEntityName,
              let store = rootID.persistentStore,
              recordID.persistentStore === store,
              container.persistentStoreCoordinator.persistentStores.contains(where: { $0 === store }) else {
            return .denied()
        }
        if let replicationAccess {
            if store.identifier == replicationAccess.ownedStoreID {
                return HerdAuthorization(role: .owner, canInsert: true, canUpdate: true, canDelete: true)
            }
            guard store.identifier == replicationAccess.sharedStoreID else { return .denied() }
            let access = replicationAccess.metadata(rootID.uriRepresentation(), shared: true).access
            guard access == .readOnly || access == .readWrite else {
                return .denied(access == .removed ? .revoked : .unavailable)
            }
            let writable = access == .readWrite
            return HerdAuthorization(role: .participant, canInsert: writable, canUpdate: writable, canDelete: writable)
        }
        guard container.persistentStoreCoordinator.persistentStores.count == 1 else { return .denied() }
        return HerdAuthorization(role: .owner, canInsert: true, canUpdate: true, canDelete: true)
    }

    /// Read only the shares already imported by this container. This does not
    /// contact the server or establish current authorization while offline.
    func sharingMetadata(for objectIDs: [NSManagedObjectID]) -> [NSManagedObjectID: HerdSharingMetadata] {
        guard !objectIDs.isEmpty else { return [:] }
        if let replicationAccess {
            return Dictionary(uniqueKeysWithValues: objectIDs.map { id in
                let metadata: HerdSharingMetadata
                if id.persistentStore?.identifier == replicationAccess.ownedStoreID {
                    metadata = replicationAccess.metadata(id.uriRepresentation(), shared: false)
                } else if id.persistentStore?.identifier == replicationAccess.sharedStoreID {
                    metadata = replicationAccess.metadata(id.uriRepresentation(), shared: true)
                } else { metadata = .unavailable }
                return (id, metadata)
            })
        }
        return Dictionary(uniqueKeysWithValues: objectIDs.map { ($0, .notConfigured) })
    }

    fileprivate static func sharingMetadata(for share: CKShare) -> HerdSharingMetadata {
        let access: HerdSharingMetadata.Access
        if let participant = share.currentUserParticipant {
            switch participant.acceptanceStatus {
            case .removed: access = .removed
            case .pending: access = .pending
            case .accepted:
                if participant.role == .owner {
                    access = .owner
                } else if participant.role == .privateUser, share.publicPermission == .none {
                    switch participant.permission {
                    case .readOnly: access = .readOnly
                    case .readWrite: access = .readWrite
                    default: access = .unknown
                    }
                } else {
                    access = .unknown
                }
            default: access = .unknown
            }
        } else {
            access = .unknown
        }

        // A participant is not guaranteed to see the owner's entire roster.
        // Counts are therefore only meaningful for the current share owner.
        let guests = share.participants.filter { $0.role != .owner }
        return .shared(
            access: access,
            acceptedParticipants: access == .owner
                ? guests.filter { $0.acceptanceStatus == .accepted }.count : nil,
            pendingInvitations: access == .owner
                ? guests.filter { $0.acceptanceStatus == .pending }.count : nil
        )
    }

    // Core Data registers entity/class mappings globally. Reuse the same
    // immutable model across coordinators, including local/cloud route reloads.
    // No caller mutates the compiled model.
    nonisolated(unsafe) private static let bundledModel: Result<NSManagedObjectModel, Error> = Result {
        let bundle = Bundle(for: CDHerd.self)
        let url = bundle.url(forResource: modelName, withExtension: "momd")
            ?? bundle.url(forResource: modelName, withExtension: "mom")
        guard let url, let model = NSManagedObjectModel(contentsOf: url) else {
            throw CoreDataPersistenceError.modelNotFound(name: modelName)
        }
        return model
    }
}

/// An immutable native delivery envelope. Metadata is supplied by UIKit and
/// is never modified, archived, or logged by the app.
struct HerdInvitation: Sendable {
    fileprivate let metadata: CKShare.Metadata
    var identity: String {
        Self.identity(container: metadata.containerIdentifier, record: metadata.share.recordID)
    }

    fileprivate static func identity(container: String, record: CKRecord.ID) -> String {
        [container, record.zoneID.ownerName, record.zoneID.zoneName, record.recordName]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }
}

enum HerdInvitationError: LocalizedError, Sendable {
    case unavailable, accountUnavailable, invalid, network, failed

    var errorDescription: String? {
        switch self {
        case .unavailable: "Invitation acceptance requires iCloud. If it is off, enable it in Settings > Storage & iCloud, reopen yaHerd, then open the invitation again."
        case .accountUnavailable: "iCloud account access is unavailable. Check your account and reopen the invitation."
        case .invalid: "This invitation is invalid, expired, or access has been removed. Ask the owner for a new invitation."
        case .network: "The invitation could not be accepted over the network. Reopen the invitation to retry."
        case .failed: "The invitation could not be accepted. Check iCloud activity and reopen the invitation."
        }
    }

    fileprivate static func classify(_ error: Error) -> Self {
        let failure = error as NSError
        guard failure.domain == CKError.errorDomain,
              let code = CKError.Code(rawValue: failure.code) else { return .failed }
        switch code {
        case .notAuthenticated: return .accountUnavailable
        case .unknownItem, .permissionFailure, .zoneNotFound, .invalidArguments: return .invalid
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy: return .network
        default: return .failed
        }
    }
}

/// UIKit forwards both cold connection options and subsequent deliveries.
/// The inbox survives scene creation and waits for the actual app assembly.
@MainActor
final class HerdInvitationAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = HerdInvitationSceneDelegate.self
        if let metadata = options.cloudKitShareMetadata {
            HerdInvitationInbox.shared.receive(HerdInvitation(metadata: metadata))
        }
        return configuration
    }
}

@MainActor
final class HerdInvitationSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        // UIKit may reuse a retained scene configuration without asking the
        // application delegate for a new configuration on cold relaunch.
        if let metadata = connectionOptions.cloudKitShareMetadata {
            HerdInvitationInbox.shared.receive(HerdInvitation(metadata: metadata))
        }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        HerdInvitationInbox.shared.receive(HerdInvitation(metadata: metadata))
    }
}

@MainActor
final class HerdInvitationInbox: ObservableObject {
    static let shared = HerdInvitationInbox()
    @Published var message: String?
    @Published private(set) var importingIdentities: Set<String> = []
    @Published private(set) var availableCount = 0
    private var pending: [HerdInvitation] = []
    private var activeIdentity: String?
    private var accessGeneration = UUID()
    private var handler: (@MainActor (HerdInvitation) async throws -> Void)?

    private init() {}

    func receive(_ invitation: HerdInvitation) {
        guard activeIdentity != invitation.identity,
              !pending.contains(where: { $0.identity == invitation.identity }) else { return }
        pending.append(invitation)
        drain()
    }

    func install(_ handler: @escaping @MainActor (HerdInvitation) async throws -> Void) {
        self.handler = handler
        drain()
    }

    /// Release the runtime captured by the handler. An active acceptance
    /// keeps its own lifetime until it returns; new invitations stay queued.
    func suspendForStorageReload() {
        handler = nil
    }

    func reconcileImported(_ identities: Set<String>) {
        let completed = importingIdentities.intersection(identities)
        guard !completed.isEmpty else { return }
        importingIdentities.subtract(completed)
        availableCount += completed.count
    }

    func clearAvailability() {
        accessGeneration = UUID()
        pending.removeAll()
        importingIdentities = []
        availableCount = 0
        message = nil
    }

    private func drain() {
        guard activeIdentity == nil, let handler, !pending.isEmpty else { return }
        let invitation = pending.removeFirst()
        activeIdentity = invitation.identity
        let generation = accessGeneration
        Task { @MainActor in
            defer {
                activeIdentity = nil
                drain()
            }
            do {
                guard generation == accessGeneration else { return }
                try await handler(invitation)
                guard generation == accessGeneration else { return }
                importingIdentities.insert(invitation.identity)
                message = "Invitation accepted. Check Herds for import progress."
            } catch {
                guard generation == accessGeneration else { return }
                message = (error as? HerdInvitationError)?.localizedDescription ?? HerdInvitationError.failed.localizedDescription
            }
        }
    }
}

// MARK: - Application-owned record transport

struct HerdTransferZone: Codable, Hashable, Sendable {
    let herdID: UUID
    let owner: String

    private static let prefix = "yaHerd.Herd.v1."

    var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.prefix + herdID.uuidString, ownerName: owner)
    }

    static func owned(_ herdID: UUID) -> Self {
        Self(herdID: herdID, owner: CKCurrentUserDefaultName)
    }

    init(herdID: UUID, owner: String) {
        self.herdID = herdID
        self.owner = owner
    }

    // Each pass inventories the database again. Never fetch a zone outside
    // that verified inventory, including newly created unrelated zones.
    static func fetchZoneIDs(for inventory: [CKRecordZone.ID]) -> [CKRecordZone.ID] {
        inventory.filter { Self(zoneID: $0) != nil }
    }

    init?(zoneID: CKRecordZone.ID) {
        guard zoneID.zoneName.hasPrefix(Self.prefix),
              let herdID = UUID(uuidString: String(zoneID.zoneName.dropFirst(Self.prefix.count))),
              !zoneID.ownerName.isEmpty else { return nil }
        self.init(herdID: herdID, owner: zoneID.ownerName)
    }
}

private struct HerdTransferState: Codable, Sendable {
    let scope: HerdTransferScope
    var engine: CKSyncEngine.State.Serialization?
    var zones: [HerdTransferZone: HerdTransferZoneState] = [:]
}

/// Apple's sync engine handles scheduling primitives, change tokens and
/// retries. This actor owns durable application-level state, scoped to one
/// account, store and database. It never deletes or opens the local database.
/// The caller may reconcile/apply only complete graphs, then acknowledge
/// the exact remote revision before queuing outgoing work.
actor HerdRecordTransport {
    fileprivate static let recordType = "YaHerdRecordV1"
    fileprivate static let deletionRecordType = "YaHerdDeletionV1"
    fileprivate static let deletionDateField = "deletedAt"
    private let cloud: CKContainer
    private let scope: HerdTransferScope
    private let stateURL: URL
    private var state: HerdTransferState
    private var engine: CKSyncEngine?
    private var stopped = false
    private var processing = false
    private var storageFailure = false
    private var refreshRecords: [HerdTransferZone: [String: HerdTransferVersion]] = [:]
    private var completedRefreshes: Set<HerdTransferZone> = []
    private var availableZones: Set<HerdTransferZone> = []
    private(set) var olderCloudFormatPresent = false
    private var transferIssues: [HerdTransferZone: CloudStoreActivity.Issue] = [:]

    var transferIssue: CloudStoreActivity.Issue? {
        transferIssues.reduce(nil as CloudStoreActivity.Issue?) { combined, pair in
            let (zone, issue) = pair
            if let entry = state.zones[zone],
               !scope.tracksOutstandingZone(removed: entry.removed, permanentlyDeleted: entry.permanentlyDeleted == true) {
                return combined
            }
            return CloudStoreActivity.Issue.combining(combined, issue)
        }
    }
    private let accountInvalidated: @Sendable () -> Void
    private let authorizationIsCurrent: @Sendable () -> Bool
    private var engineOperation: HerdEngineOperation?
    private var authorizedBatch = Set<CKRecord.ID>()

    init(
        storeURL: URL, storeIdentity: String, authorization: CloudMirroringAuthorization,
        shared: Bool, authorizationIsCurrent: @escaping @Sendable () -> Bool,
        accountInvalidated: @escaping @Sendable () -> Void
    ) throws {
        self.accountInvalidated = accountInvalidated
        self.authorizationIsCurrent = authorizationIsCurrent
        guard authorization.privateStoreURL == storeURL.standardizedFileURL.resolvingSymlinksInPath(),
              !storeIdentity.isEmpty, authorization.accountDigest.count == 32 else {
            throw HerdTransferError.invalidState
        }
        let environment: String
        #if YAHERD_ICLOUD_PRODUCTION
        environment = "Production"
        #else
        environment = "Development"
        #endif
        let scope = HerdTransferScope(
            accountDigest: authorization.accountDigest, environment: environment,
            storeIdentity: storeIdentity, shared: shared
        )
        self.scope = scope
        cloud = CKContainer(identifier: CoreDataPersistentContainer.cloudKitContainerIdentifier)
        let stateURL = storeURL.appendingPathExtension(shared ? "participant-transfer-v1" : "owned-transfer-v1")
        self.stateURL = stateURL
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let loaded = try JSONDecoder().decode(HerdTransferState.self, from: Data(contentsOf: stateURL))
            guard loaded.scope == scope else { throw HerdTransferError.invalidState }
            state = loaded
        } else {
            state = HerdTransferState(scope: scope)
        }
    }

    /// Explicit operations are initiated only after verifying the exact
    /// account. Automatic sends are disabled: a stale process must not
    /// schedule a private-zone creation under a different Apple Account.
    private func verifiedEngine() async throws -> CKSyncEngine {
        ReliabilityLog.replicationEvent("replication-engine-account-check-started", detail: scopeName)
        try await verifyAccount()
        ReliabilityLog.replicationEvent("replication-engine-account-check-completed", detail: scopeName)
        if let engine { return engine }
        var configuration = CKSyncEngine.Configuration(
            database: scope.shared ? cloud.sharedCloudDatabase : cloud.privateCloudDatabase,
            stateSerialization: state.engine, delegate: self
        )
        configuration.automaticallySync = false
        let created = CKSyncEngine(configuration)
        engine = created
        return created
    }

    var canReuse: Bool { !stopped && !storageFailure && authorizationIsCurrent() }

    private var scopeName: String { scope.shared ? "shared" : "owned" }

    private func verifyAccount() async throws {
        guard canReuse else { throw HerdTransferError.unavailable }
        try await recoverEngineIfDrained()
        let status = try await cloud.accountStatus()
        if status == .temporarilyUnavailable || status == .couldNotDetermine {
            throw CloudKitStoreAccessError.accountTemporarilyUnavailable
        }
        guard status == .available else {
            stopped = true
            accountInvalidated()
            throw CloudKitStoreAccessError.accountUnavailable
        }
        let user = try await cloud.userRecordID()
        let digest = Data(SHA256.hash(data: Data(user.recordName.utf8)))
        guard canReuse else { throw HerdTransferError.unavailable }
        guard digest == scope.accountDigest else {
            stopped = true
            accountInvalidated()
            throw CloudKitStoreAccessError.differentAccount
        }
        try Task.checkCancellation()
    }

    private func persist(_ candidate: HerdTransferState) throws {
        // Advance the in-memory state only after its complete disk image is
        // committed. On failure, stop processing and retain the prior cursor.
        do {
            try JSONEncoder().encode(candidate).write(
                to: stateURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            state = candidate
        } catch {
            storageFailure = true
            throw error
        }
    }

    private func updateZone(
        _ zone: HerdTransferZone, _ update: (inout HerdTransferZoneState) throws -> Void
    ) throws {
        let previous = state.zones[zone]
        var entry = previous ?? HerdTransferZoneState()
        try update(&entry)
        guard previous != entry else { return }
        var candidate = state
        candidate.zones[zone] = entry
        try persist(candidate)
    }

    /// Only the owner may explicitly establish a new zone; a removed zone
    /// is never silently recreated. A participant can only use an imported
    /// zone whose owner and permission were established by the caller.
    func register(_ zone: HerdTransferZone, allowCreation: Bool) throws {
        guard !processing, !stopped, !storageFailure,
              (scope.shared ? zone.owner != CKCurrentUserDefaultName : zone.owner == CKCurrentUserDefaultName),
              !scope.shared || !allowCreation else { throw HerdTransferError.unavailable }
        try updateZone(zone) {
            guard !$0.removed else { throw HerdTransferError.remoteRemoved }
            if allowCreation { $0.mayCreate = true }
        }
    }

    func knownZones() -> [HerdTransferZone] {
        Array(state.zones.keys)
    }

    func verifySession() async throws {
        try await verifyAccount()
    }

    /// Resume root-last publication using the latest local graph, not the
    /// graph captured before the interruption. The remote children must be
    /// accounted for by durable evidence of our own previous writes.
    func resumeInitialPublication(_ zone: HerdTransferZone, local: HerdRecordGraph?) throws -> Bool {
        guard !processing, !stopped, !storageFailure, !scope.shared,
              let entry = state.zones[zone], !entry.removed, !entry.blocked,
              entry.fetched, entry.acknowledged == nil, !entry.pending.isEmpty,
              let queued = entry.queuedGraph, let local,
              local.herdID == zone.herdID, queued.herdID == zone.herdID else { return false }
        let rootName = HerdTransferValue(identity: queued.rootIdentity, record: nil).recordName
        guard let pendingRoot = entry.pending[rootName],
              pendingRoot.value.record == (try queued.indexedRecords())[queued.rootIdentity],
              pendingRoot.expectedChangeTag == nil else { return false }

        if let root = entry.remote[rootName] {
            // The final send may have reached the server before its reply
            // was durably recorded. All child writes were acknowledged before
            // the root became eligible. Use that exact published graph as
            // the merge ancestor; do not overwrite newer remote edits.
            guard entry.pending.count == 1, root.value == pendingRoot.value else { return false }
            try updateZone(zone) {
                $0.acknowledged = queued
                $0.queuedGraph = nil
                $0.pending = [:]
                $0.initialPublicationBase = [:]
                $0.failure = nil
            }
            return false
        }

        // Every cached child must be either previously confirmed or an
        // outstanding write that reached the server before its reply.
        // Unknown/changed payloads are not ours to overwrite.
        guard Set(entry.initialPublicationBase.keys).isSubset(of: Set(entry.remote.keys)),
              entry.remote.allSatisfy({ name, version in
                  version.value == entry.initialPublicationBase[name] ||
                      version.value == entry.pending[name]?.value
              }) else { return false }

        let records = try local.indexedRecords()
        let pending = try HerdTransferZoneState.pendingChanges(for: records, against: entry.remote)
        try updateZone(zone) {
            $0.initialPublicationBase = entry.remote.mapValues(\.value)
            $0.pending = pending
            $0.queuedGraph = local
            $0.failure = nil
        }
        return true
    }

    func resumeInterruptedUpdate(_ zone: HerdTransferZone) throws -> Bool {
        guard !processing, !stopped, !storageFailure, let entry = state.zones[zone],
              let remaining = try entry.interruptedUpdatePending(herdID: zone.herdID) else { return false }
        try updateZone(zone) {
            $0.pending = remaining
            $0.failure = nil
        }
        return true
    }

    /// The caller has already checked ownership, the deletion marker and
    /// local absence. Retain the zone in discovery for future publication.
    func reconcileUnpublishedOwnedZone(_ zone: HerdTransferZone) throws -> Bool {
        guard !processing, canReuse, !scope.shared, availableZones.contains(zone) else { return false }
        var settled = false
        try updateZone(zone) { settled = $0.reconcileUnpublishedZone() }
        if settled {
            ReliabilityLog.replicationEvent("replication-unpublished-zone-confirmed", detail: scopeName)
        }
        return settled
    }

    func suspend(_ zone: HerdTransferZone, reason: String) throws {
        guard !processing, !stopped, !storageFailure else { throw HerdTransferError.unavailable }
        try updateZone(zone) { $0.failure = reason }
    }

    func outstandingZones() -> Set<HerdTransferZone> {
        let outstanding = state.zones.filter { _, entry in
            guard scope.tracksOutstandingZone(removed: entry.removed, permanentlyDeleted: entry.permanentlyDeleted == true) else { return false }
            return !entry.pending.isEmpty || entry.failure != nil || entry.removed || !entry.fetched || entry.refreshRequired == true
        }
        let entries = outstanding.values
        let pending = entries.reduce(0) { $0 + $1.pending.count }
        let tombstones = entries.reduce(0) { total, entry in
            total + entry.pending.values.filter { $0.value.record == nil }.count
        }
        let sendable = entries.reduce(0) { $0 + $1.sendableRecordNames.count }
        let incomplete = entries.filter { !$0.fetched }.count
        let refreshing = entries.filter { $0.refreshRequired == true }.count
        let blocked = entries.filter(\.blocked).count
        let removed = entries.filter(\.removed).count
        let failures = entries.filter { $0.failure != nil }.count
        ReliabilityLog.replicationEvent(
            "replication-outstanding",
            detail: "\(scopeName) zones=\(outstanding.count) pendingRecords=\(pending)" +
                " pendingTombstones=\(tombstones) sendable=\(sendable) incompleteZones=\(incomplete)" +
                " refreshRequired=\(refreshing) blockedZones=\(blocked) removedZones=\(removed) failedZones=\(failures)"
        )
        return Set(outstanding.keys)
    }

    func snapshot(for zone: HerdTransferZone) throws -> HerdTransferSnapshot {
        guard !stopped, !storageFailure,
              let entry = state.zones[zone] else { throw HerdTransferError.unavailable }
        guard entry.refreshRequired != true else { throw HerdTransferError.incompleteRemoteGraph }
        let records = entry.remote.values.compactMap { $0.value.record }
        let graph = try Self.downloadedGraph(
            herdID: zone.herdID, records: records, hasRemoteHistory: !entry.remote.isEmpty,
            hasRootVersion: entry.remote["Herd." + zone.herdID.uuidString] != nil,
            acknowledged: entry.acknowledged
        )
        return HerdTransferSnapshot(
            zone: zone, acknowledged: entry.acknowledged,
            previouslyQueued: entry.queuedGraph,
            unacknowledged: Set(entry.pending.values.map(\.value.identity)),
            remote: graph, revision: entry.remote.mapValues(\.changeTag), removed: entry.removed,
            fetched: entry.fetched, blocked: entry.blocked, failure: entry.failure
        )
    }

    nonisolated static func downloadedGraph(
        herdID: UUID, records: [HerdRecord], hasRemoteHistory: Bool,
        hasRootVersion: Bool, acknowledged: HerdRecordGraph?
    ) throws -> HerdRecordGraph? {
        if !hasRemoteHistory { return nil }
        // The root is published last. Children without a root version are
        // not a complete graph and cannot authorize importing or uploading.
        if !hasRootVersion, acknowledged == nil { throw HerdTransferError.incompleteRemoteGraph }
        let graph = HerdRecordGraph.canonical(herdID: herdID, records: records)
        _ = try graph.indexedRecords()
        return graph
    }

    /// Acknowledge the remote graph only after the caller has committed its
    /// reconciled local graph. Persist pending writes before registering them
    /// with the engine, so a crash can reconstruct the outgoing work.
    func queue(
        local: HerdRecordGraph, against snapshot: HerdTransferSnapshot
    ) throws {
        guard !processing, !stopped, !storageFailure, local.herdID == snapshot.zone.herdID else {
            throw HerdTransferError.unavailable
        }
        let records = try local.indexedRecords()
        try updateZone(snapshot.zone) { entry in
            guard !entry.removed, !entry.blocked, entry.fetched, snapshot.fetched,
                  entry.remote.mapValues(\.changeTag) == snapshot.revision else {
                throw HerdTransferError.staleVersion
            }
            if snapshot.remote == nil {
                guard !scope.shared, entry.mayCreate, entry.remote.isEmpty,
                      entry.acknowledged == nil else { throw HerdTransferError.remoteRemoved }
            }
            entry.acknowledged = snapshot.remote
            entry.initialPublicationBase = snapshot.remote == nil ? entry.remote.mapValues(\.value) : [:]
            let pending = try HerdTransferZoneState.pendingChanges(for: records, against: entry.remote)
            entry.pending = pending
            entry.queuedGraph = pending.isEmpty ? nil : local
            if pending.isEmpty { entry.acknowledged = local }
            entry.failure = nil
        }
    }

    // Never replace an engine that might still be sending or fetching.
    // The persisted cursor/ledger remains authoritative after interruption.
    private func recoverEngineIfDrained() async throws {
        guard let operation = engineOperation else { return }
        guard await operation.isDrained else { throw HerdTransferError.stalled }
        if await operation.interrupted {
            engine = nil
            ReliabilityLog.replicationEvent("replication-engine-drained", detail: scopeName)
        }
        engineOperation = nil
    }

    private func performEngineOperation(
        _ engine: CKSyncEngine, operation: String,
        request: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard engineOperation == nil, canReuse else { throw HerdTransferError.unavailable }
        let active = HerdEngineOperation()
        engineOperation = active
        ReliabilityLog.replicationEvent("replication-" + operation + "-started", detail: scopeName)
        do {
            try await active.run(request: request, cancel: { await engine.cancelOperations() })
        } catch {
            if await active.interrupted {
                ReliabilityLog.replicationEvent(
                    (error as? HerdTransferError) == .stalled ? "replication-engine-stalled" : "replication-engine-interrupted",
                    detail: scopeName
                )
            } else {
                engineOperation = nil
            }
            throw error
        }
        engineOperation = nil
        ReliabilityLog.replicationEvent("replication-" + operation + "-completed", detail: scopeName)
    }

    private func operationGroup(_ operation: String) -> CKOperationGroup {
        let group = CKOperationGroup()
        group.name = "yaHerd-" + scopeName + "-" + operation
        let configuration = CKOperation.Configuration()
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        group.defaultConfiguration = configuration
        return group
    }

    private func fetchChanges(using engine: CKSyncEngine, inventory: [CKRecordZone]) async throws {
        let zoneIDs = HerdTransferZone.fetchZoneIDs(for: inventory.map(\.zoneID))
        guard !zoneIDs.isEmpty else {
            ReliabilityLog.replicationEvent("replication-fetch-skipped-no-herd-zones", detail: scopeName)
            return
        }
        let request = CKSyncEngine.FetchChangesOptions(
            scope: .zoneIDs(zoneIDs), operationGroup: operationGroup("fetch")
        )
        try await performEngineOperation(engine, operation: "fetch") {
            try await engine.fetchChanges(request)
        }
    }

    private func fetchZoneInventory() async throws -> [CKRecordZone] {
        try await verifyAccount()
        ReliabilityLog.replicationEvent("replication-zone-inventory-started", detail: scopeName)
        let zones = try await database.allRecordZones()
        try await verifyAccount()
        ReliabilityLog.replicationEvent("replication-zone-inventory-completed", detail: scopeName)
        olderCloudFormatPresent = zones.contains {
            HerdTransferZone(zoneID: $0.zoneID) == nil &&
                $0.zoneID.zoneName.hasPrefix("com.apple.coredata.cloudkit")
        }
        return zones
    }

    /// Fetch then reconcile through the caller before any send. A successful
    /// complete fetch makes missing remote zones distinguishable from an
    /// interrupted fetch. Existing owned records remain untouched.
    func fetch() async throws {
        guard !processing else { throw HerdTransferError.unavailable }
        transferIssues.removeAll()
        processing = true
        defer {
            processing = false
            refreshRecords = [:]
            completedRefreshes = []
        }
        // A restored database cursor may omit unchanged zones even when the
        // application's previous zone fetch never completed. Recover those
        // zones from a fresh cursor rather than waiting for a remote edit.
        let inventory = try await fetchZoneInventory()
        try requireIncompleteZoneRefresh(inventory)
        if !needsFullRefresh {
            let engine = try await verifiedEngine()
            do {
                try await fetchChanges(using: engine, inventory: inventory)
            } catch {
                guard needsFullRefresh, (error as? CKError)?.code == .changeTokenExpired else { throw error }
            }
        }
        if needsFullRefresh {
            try await beginFullRefresh()
            let engine = try await verifiedEngine()
            try await fetchChanges(using: engine, inventory: try await fetchZoneInventory())
        }
        // Only a successful per-zone completion establishes a fetched
        // existing zone. The explicit inventory below establishes absence
        // for a newly requested owned zone, never for a previously seen one.
        let remoteZones = try await fetchZoneInventory()
        let available = Set(remoteZones.compactMap { HerdTransferZone(zoneID: $0.zoneID) })
        availableZones = available
        try await recoverOmittedZoneRefreshes(available: available)
        var candidate = state
        for zone in available where candidate.zones[zone] == nil {
            candidate.zones[zone] = HerdTransferZoneState()
        }
        for zone in Array(candidate.zones.keys) where !available.contains(zone) {
            guard var entry = candidate.zones[zone], !entry.removed else { continue }
            if !scope.shared, !entry.blocked, entry.mayCreate, entry.remote.isEmpty, entry.acknowledged == nil {
                entry.fetched = true
            } else {
                entry.removed = true
                entry.fetched = false
                entry.mayCreate = false
                entry.failure = "The remote Herd is no longer available."
            }
            entry.refreshRequired = nil
            entry.emptyZoneConfirmed = nil
            candidate.zones[zone] = entry
        }
        for zone in completedRefreshes where available.contains(zone) {
            guard var entry = candidate.zones[zone], !entry.removed,
                  entry.refreshRequired == true, let records = refreshRecords[zone] else { continue }
            entry.completeRefresh(records: records, herdID: zone.herdID, shared: scope.shared)
            candidate.zones[zone] = entry
        }
        if candidate.zones != state.zones { try persist(candidate) }
    }

    // CKSyncEngine can complete a scoped database fetch without emitting a
    // zone completion. Even a fresh engine cursor is not evidence that a
    // particular zone was downloaded. Explicitly page missing refreshes.
    private func recoverOmittedZoneRefreshes(available: Set<HerdTransferZone>) async throws {
        let zones = Self.omittedRefreshZones(
            available: available, entries: state.zones, completed: completedRefreshes
        )
        for zone in zones {
            do {
                try await fetchCompleteZone(zone)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await verifyAccount()
                refreshRecords.removeValue(forKey: zone)
                transferIssues[zone] = .combining(transferIssues[zone], .classify(error))
                ReliabilityLog.replicationFailure("replication-explicit-zone-refresh", error: error, scope: scopeName)
            }
        }
    }

    nonisolated static func omittedRefreshZones(
        available: Set<HerdTransferZone>, entries: [HerdTransferZone: HerdTransferZoneState],
        completed: Set<HerdTransferZone>
    ) -> Set<HerdTransferZone> {
        Set(available.subtracting(completed).filter { zone in
            guard let entry = entries[zone], !entry.removed else { return false }
            return entry.refreshRequired == true
        })
    }

    private func fetchCompleteZone(_ zone: HerdTransferZone) async throws {
        refreshRecords[zone] = [:]
        var token: CKServerChangeToken?
        var moreComing = true
        while moreComing {
            try await verifyAccount()
            let page = try await database.recordZoneChanges(inZoneWith: zone.zoneID, since: token)
            try await verifyAccount()
            // Preserve evidence of remote records even if another item in
            // the page fails and the staged snapshot must be discarded.
            if page.modificationResultsByID.values.contains(where: {
                (try? $0.get().record.recordType) == Self.recordType
            }) {
                try updateZone(zone) { $0.mayCreate = false }
            }
            var candidate = state
            for result in page.modificationResultsByID.values {
                let modification = try result.get()
                try acceptRemote(modification.record, isAcknowledgement: false, into: &candidate)
            }
            // Match the existing application's physical-deletion protection.
            if page.deletions.contains(where: { $0.recordType == Self.recordType }) {
                candidate.zones[zone]?.markPhysicalDeletion()
            }
            if candidate.zones != state.zones { try persist(candidate) }
            guard state.zones[zone]?.refreshRequired == true else { return }
            token = page.changeToken
            moreComing = page.moreComing
        }
        completedRefreshes.insert(zone)
        ReliabilityLog.replicationEvent("replication-explicit-zone-refresh-completed", detail: scopeName)
    }

    private func requireIncompleteZoneRefresh(_ inventory: [CKRecordZone]) throws {
        // A fresh engine already has no cursor to recover. Do not reset it
        // for local-only zones that have not been created in CloudKit yet.
        guard state.engine != nil || engine != nil else { return }
        var candidate = state
        for zone in inventory.compactMap({ HerdTransferZone(zoneID: $0.zoneID) }) {
            var entry = candidate.zones[zone] ?? HerdTransferZoneState()
            if entry.requireRefreshForIncompleteFetch() {
                candidate.zones[zone] = entry
            }
        }
        guard candidate.zones != state.zones else { return }
        try persist(candidate)
        ReliabilityLog.replicationEvent("replication-incomplete-zone-refresh", detail: scopeName)
    }

    private var needsFullRefresh: Bool {
        state.zones.values.contains { !$0.removed && $0.refreshRequired == true }
    }

    private func beginFullRefresh() async throws {
        try await recoverEngineIfDrained()
        // Engine serialization is opaque and database-wide. Retire it
        // outside delegate callbacks and rebuild every usable zone from a
        // fresh cursor, without clearing the durable reconciliation ledger.
        let previous = engine
        engine = nil
        await previous?.cancelOperations()
        try await verifyAccount()
        var candidate = state
        candidate.engine = nil
        for zone in Array(candidate.zones.keys) {
            guard var entry = candidate.zones[zone], !entry.removed,
                  !entry.blocked || entry.refreshRequired == true else { continue }
            entry.refreshRequired = true
            entry.fetched = false
            candidate.zones[zone] = entry
            refreshRecords[zone] = [:]
        }
        try persist(candidate)
    }

    func send(allowedZones: Set<HerdTransferZone>? = nil) async throws {
        guard !processing else { throw HerdTransferError.unavailable }
        processing = true
        defer {
            processing = false
            authorizedBatch.removeAll()
        }
        let engine = try await verifiedEngine()
        // Each bounded batch has its own account and owner-marker preflight.
        // Only continue when acknowledgements reduce the durable pending work.
        while true {
            let pendingBefore = state.zones.values.reduce(0) { $0 + $1.pending.count }
            guard try await sendBatch(using: engine, allowedZones: allowedZones) else { return }
            let pendingAfter = state.zones.values.reduce(0) { $0 + $1.pending.count }
            guard pendingAfter < pendingBefore else { return }
        }
    }

    private func sendCandidates(allowedZones: Set<HerdTransferZone>?) -> [CKRecord.ID] {
        state.zones.flatMap { zone, entry -> [CKRecord.ID] in
            if let allowedZones, !allowedZones.contains(zone) { return [] }
            if scope.shared && allowedZones == nil { return [] }
            return entry.sendableRecordNames.map { CKRecord.ID(recordName: $0, zoneID: zone.zoneID) }
        }
    }

    private func sendBatch(using engine: CKSyncEngine, allowedZones: Set<HerdTransferZone>?) async throws -> Bool {
        let candidates = sendCandidates(allowedZones: allowedZones)
        var batch = boundedBatch(candidates)
        guard !storageFailure else { throw HerdTransferError.invalidState }
        // Strip stale serialized work even if there is nothing to send.
        let previousDatabase = engine.state.pendingDatabaseChanges
        let previousRecords = engine.state.pendingRecordZoneChanges
        if !previousDatabase.isEmpty { engine.state.remove(pendingDatabaseChanges: previousDatabase) }
        if !previousRecords.isEmpty { engine.state.remove(pendingRecordZoneChanges: previousRecords) }
        guard !batch.isEmpty else { return false }
        batch = try await checkDeletionMarkers(in: batch)
        // Marker recovery removed this batch; the next iteration may still
        // find other authorized work, but only if pending counts decreased.
        guard !batch.isEmpty else { return true }
        // No CloudKit requests from nextRecordZoneChangeBatch. The exact
        // account and markers were verified outside the serial callback.
        try await verifyAccount()
        guard engine === self.engine else { throw HerdTransferError.staleVersion }
        batch = batch.filter { id in
            guard let zone = HerdTransferZone(zoneID: id.zoneID) else { return false }
            return state.zones[zone]?.isSendableRecord(id.recordName) == true
        }
        guard !batch.isEmpty else { return false }
        let selectedZones = Set(batch.compactMap { HerdTransferZone(zoneID: $0.zoneID) })
        let zones: [CKSyncEngine.PendingDatabaseChange] = selectedZones.compactMap { zone in
            guard !scope.shared, let entry = state.zones[zone], entry.mayCreate, entry.remote.isEmpty else { return nil }
            return .saveZone(CKRecordZone(zoneID: zone.zoneID))
        }
        authorizedBatch = Set(batch)
        if !zones.isEmpty { engine.state.add(pendingDatabaseChanges: zones) }
        engine.state.add(pendingRecordZoneChanges: batch.map { .saveRecord($0) })
        var options = CKSyncEngine.SendChangesOptions()
        options.operationGroup = operationGroup("send")
        let request = options
        try await performEngineOperation(engine, operation: "send") {
            try await engine.sendChanges(request)
        }
        authorizedBatch.removeAll()
        try await verifyAccount()
        guard !storageFailure else { throw HerdTransferError.invalidState }
        _ = try await checkDeletionMarkers(in: batch)
        try requireUnconfirmedSendRefresh(batch)
        return true
    }

    private func requireUnconfirmedSendRefresh(_ batch: [CKRecord.ID]) throws {
        var candidate = state
        for id in batch {
            guard let zone = HerdTransferZone(zoneID: id.zoneID), transferIssues[zone] == nil else { continue }
            _ = candidate.zones[zone]?.requireRefreshForUnconfirmedSend(id.recordName)
        }
        guard candidate.zones != state.zones else { return }
        try persist(candidate)
        ReliabilityLog.replicationEvent("replication-unconfirmed-send-refresh", detail: scopeName)
    }

    private func checkDeletionMarkers(in batch: [CKRecord.ID]) async throws -> [CKRecord.ID] {
        guard !scope.shared else { return batch }
        let zones = Set(batch.compactMap { HerdTransferZone(zoneID: $0.zoneID) })
        var authorized = batch
        for zone in zones {
            if try await hasDeletionMarker(for: zone.herdID) {
                try suspendForDeletion(zone)
                authorized.removeAll { $0.zoneID == zone.zoneID }
            }
        }
        return authorized
    }

    private func boundedBatch(_ candidates: [CKRecord.ID]) -> [CKRecord.ID] {
        var selected: [CKRecord.ID] = []
        var bytes = 0
        for id in candidates.prefix(100) {
            guard let record = recordToSend(id), let payload = record["payload"] as? Data else { continue }
            if bytes + payload.count > 1_500_000 { break }
            bytes += payload.count
            selected.append(id)
        }
        return selected
    }

    private func suspendForDeletion(_ zone: HerdTransferZone) throws {
        try updateZone(zone) {
            $0.removed = true
            $0.mayCreate = false
            $0.pending.removeAll()
            $0.queuedGraph = nil
            $0.failure = "Permanent Herd deletion is pending."
        }
    }

    func isRemoved(_ zone: HerdTransferZone) -> Bool { state.zones[zone]?.removed == true }

    private var database: CKDatabase { scope.shared ? cloud.sharedCloudDatabase : cloud.privateCloudDatabase }

    nonisolated static func makeDeletionRecord(id: CKRecord.ID, deletedAt: Date = Date()) -> CKRecord {
        let record = CKRecord(recordType: deletionRecordType, recordID: id)
        record[deletionDateField] = deletedAt as NSDate
        return record
    }

    private func deletionRecordID(for herdID: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: "DeletedHerd." + herdID.uuidString)
    }
    
    nonisolated static func recordFailure(_ error: Error, for id: CKRecord.ID) -> Error {
        guard let cloudError = error as? CKError, cloudError.code == .partialFailure,
              let failures = cloudError.partialErrorsByItemID, failures.count == 1,
              let itemError = failures[id] else { return error }
        return itemError
    }

    private func fetchRecord(_ id: CKRecord.ID) async throws -> CKRecord {
        do {
            return try await database.record(for: id)
        } catch {
            throw Self.recordFailure(error, for: id)
        }
    }

    func hasDeletionMarker(for herdID: UUID) async throws -> Bool {
        guard !scope.shared else { throw HerdTransferError.unavailable }
        try await verifyAccount()

        do {
            let record = try await fetchRecord(deletionRecordID(for: herdID))
            
            try await verifyAccount()
            
            guard record.recordType == Self.deletionRecordType else { throw HerdTransferError.invalidState }
            
            return true
        } catch let error as CKError where error.code == .unknownItem {
            try await verifyAccount()
            return false
        }
    }
    
    /// Only an account-private marker authorizes permanent deletion. An
    /// absent zone or revoked share is not evidence of deletion intent.
    func reconcileOwnedDeletion(_ zone: HerdTransferZone) async throws -> Bool {
        guard !scope.shared, zone == .owned(zone.herdID) else {
            throw HerdTransferError.invalidState
        }
        if state.zones[zone]?.permanentlyDeleted == true {
            if availableZones.contains(zone) {
                // A stale device may have recreated the zone while deleting.
                try await deleteOwnedZone(zone)
            }
            return true
        }
        guard try await hasDeletionMarker(for: zone.herdID) else { return false }
        try await deleteOwnedZone(zone)
        return true
    }

    private func writeDeletionMarker(for herdID: UUID) async throws {
        if try await hasDeletionMarker(for: herdID) {
            return
        }
        
        let record = Self.makeDeletionRecord(id: deletionRecordID(for: herdID))
        
        try await verifyAccount()
        
        do {
            _ = try await database.save(record)
        } catch {
            let failure = Self.recordFailure(error, for: record.recordID)
            guard (failure as? CKError)?.code == .serverRecordChanged,
                  try await hasDeletionMarker(for: herdID) else { throw failure }
        }
        
        try await verifyAccount()
    }
    
    private func shareID(for zone: HerdTransferZone) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
    }

    private func fetchShare(_ zone: HerdTransferZone) async throws -> CKShare? {
        try await verifyAccount()
        do {
            let record = try await fetchRecord(shareID(for: zone))
            try await verifyAccount()
            guard let share = record as? CKShare, share.publicPermission == .none else {
                throw CoreDataHerdSharingError.publicShareUnsupported
            }
            return share
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            try await verifyAccount()
            return nil
        }
    }

    func membership(_ zone: HerdTransferZone) async throws -> HerdSharingMetadata {
        guard !stopped else { throw HerdTransferError.unavailable }
        do {
            guard let share = try await fetchShare(zone) else {
                return scope.shared ? .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil) : .noCachedShare
            }
            let metadata = CoreDataPersistentContainer.sharingMetadata(for: share)
            if scope.shared {
                guard metadata.access == .readOnly || metadata.access == .readWrite else {
                    return .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil)
                }
            } else if metadata.access != .owner {
                throw CoreDataHerdSharingError.notOwned
            }
            return metadata
        } catch let error as CKError where scope.shared && error.code == .permissionFailure {
            return .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil)
        } catch CoreDataHerdSharingError.publicShareUnsupported where scope.shared {
            return .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil)
        }
    }

    func prepareShare(_ zone: HerdTransferZone, local: HerdRecordGraph) async throws -> HerdSharingMetadata {
        guard !scope.shared, !processing, !stopped,
              let entry = state.zones[zone], entry.fetched, !entry.removed, !entry.blocked,
              entry.pending.isEmpty, entry.failure == nil,
              entry.acknowledged == local,
              try snapshot(for: zone).remote == local else {
            throw CoreDataHerdSharingError.awaitingPrivateImport
        }
        guard try await hasDeletionMarker(for: zone.herdID) == false else {
            throw HerdTransferError.remoteRemoved
        }
        if let share = try await fetchShare(zone) {
            guard share.currentUserParticipant?.role == .owner else { throw CoreDataHerdSharingError.notOwned }
            return CoreDataPersistentContainer.sharingMetadata(for: share)
        }
        let share = CKShare(recordZoneID: zone.zoneID)
        share.publicPermission = .none
        if let root = local.records.first(where: { $0.identity == local.rootIdentity }),
           case .string(let name) = root.attributes["name"] {
            share[CKShare.SystemFieldKey.title] = name as NSString
        }
        try await verifyAccount()
        guard let saved = try await database.save(share) as? CKShare else {
            throw CoreDataHerdSharingError.operationFailed
        }
        try await verifyAccount()
        guard saved.currentUserParticipant?.role == .owner, saved.publicPermission == .none else {
            throw CoreDataHerdSharingError.notOwned
        }
        return CoreDataPersistentContainer.sharingMetadata(for: saved)
    }

    func manageShare(_ zone: HerdTransferZone, action: HerdSharingAction) async throws -> (HerdSharingRoster, HerdSharingMetadata) {
        guard !scope.shared, !processing, !stopped else { throw HerdTransferError.unavailable }
        guard try await hasDeletionMarker(for: zone.herdID) == false else {
            throw HerdTransferError.remoteRemoved
        }
        guard let share = try await fetchShare(zone) else {
            if case .load = action { return (.empty, .noCachedShare) }
            throw CoreDataHerdSharingError.incompleteMembership
        }
        guard let owner = share.currentUserParticipant, owner.role == .owner,
              owner.acceptanceStatus == .accepted else { throw CoreDataHerdSharingError.notOwned }
        let guests = share.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }
        switch action {
        case .load:
            return (CoreDataPersistentContainer.ownerRoster(share), CoreDataPersistentContainer.sharingMetadata(for: share))
        case .invite(let email):
            let recipient = try await cloud.shareParticipant(forEmailAddress: email)
            guard !recipient.isEqual(owner), CoreDataPersistentContainer.hasNamedSharingIdentity(recipient) else {
                throw CoreDataHerdSharingError.invalidRecipient
            }
            guard !guests.contains(where: CoreDataPersistentContainer.hasUnsafeSharingRole) else {
                throw CoreDataHerdSharingError.unsafeParticipant
            }
            recipient.role = .privateUser
            recipient.permission = .readWrite
            share.addParticipant(recipient)
        case .remove(let id):
            if let guest = guests.first(where: { $0.participantID == id }) { share.removeParticipant(guest) }
        case .removeAll:
            for guest in guests { share.removeParticipant(guest) }
        }
        try await verifyAccount()
        guard let saved = try await database.save(share) as? CKShare else { throw CoreDataHerdSharingError.operationFailed }
        try await verifyAccount()
        guard saved.publicPermission == .none, saved.currentUserParticipant?.role == .owner else {
            throw CoreDataHerdSharingError.notOwned
        }
        return (CoreDataPersistentContainer.ownerRoster(saved), CoreDataPersistentContainer.sharingMetadata(for: saved))
    }

    func accept(_ invitation: HerdInvitation) async throws -> HerdTransferZone {
        guard scope.shared, !processing, !stopped else { throw HerdInvitationError.unavailable }
        let metadata = invitation.metadata
        guard metadata.containerIdentifier == CoreDataPersistentContainer.cloudKitContainerIdentifier,
              metadata.share.recordID.recordName == CKRecordNameZoneWideShare,
              let zone = HerdTransferZone(zoneID: metadata.share.recordID.zoneID),
              metadata.share.publicPermission == .none,
              metadata.participantRole == .privateUser, metadata.participantPermission == .readWrite,
              metadata.participantStatus != .removed else { throw HerdInvitationError.invalid }
        try await verifyAccount()
        if metadata.participantStatus != .accepted { _ = try await cloud.accept(metadata) }
        try await verifyAccount()
        let permission = try await membership(zone)
        guard permission.access == .readWrite else { throw HerdInvitationError.invalid }
        if state.zones[zone]?.removed == true {
            let previous = engine
            engine = nil
            await previous?.cancelOperations()
            var candidate = state
            candidate.engine = nil
            candidate.zones[zone]?.removed = false
            candidate.zones[zone]?.blocked = false
            candidate.zones[zone]?.refreshRequired = nil
            candidate.zones[zone]?.fetched = false
            candidate.zones[zone]?.remote = [:]
            candidate.zones[zone]?.failure = nil
            try persist(candidate)
        } else if state.zones[zone] == nil {
            try register(zone, allowCreation: false)
        }
        return zone
    }

    func deleteOwnedZone(_ zone: HerdTransferZone) async throws {
        guard !scope.shared,
              zone.owner == CKCurrentUserDefaultName,
              !processing,
              !stopped,
              !storageFailure else {
            throw HerdTransferError.unavailable
        }
        
        processing = true
        defer { processing = false }
        
        try await verifyAccount()
        
        if let share = try await fetchShare(zone) {
            guard share.currentUserParticipant?.role == .owner else {
                throw CoreDataHerdSharingError.notOwned
            }
        }
        
        try await writeDeletionMarker(for: zone.herdID)

        // The marker is the irreversible decision. Disable stale publication
        // even if the zone deletion or the local transaction is interrupted.
        do {
            try suspendForDeletion(zone)
            try await verifyAccount()

            do {
                _ = try await database.deleteRecordZone(withID: zone.zoneID)
            } catch let error as CKError where error.code == .zoneNotFound {
                // The zone has already been deleted.
            }

            try await verifyAccount()

            try updateZone(zone) { entry in
                entry = HerdTransferZoneState()
                entry.removed = true
                entry.permanentlyDeleted = true
            }
            availableZones.remove(zone)
        } catch {
            ReliabilityLog.replicationFailure("herd-deletion-cloud-cleanup", error: error, scope: scopeName)
            throw HerdRepositoryError.deletionPending
        }
    }
    
    func leave(_ zone: HerdTransferZone) async throws {
        guard scope.shared, !processing, !stopped else {
            throw HerdInvitationError.unavailable
        }
        
        let permission = try await membership(zone)
        
        guard permission.access == .readOnly ||
                permission.access == .readWrite else {
            throw HerdInvitationError.invalid
        }
        
        try await verifyAccount()
        _ = try await database.deleteRecord(withID: shareID(for: zone))
        try await verifyAccount()
        try markRemoved(zone)
    }

    func stop() async -> Bool {
        stopped = true
        if let operation = engineOperation {
            await operation.interrupt()
            guard await operation.isDrained else { return false }
            engineOperation = nil
        }
        engine = nil
        return true
    }

    nonisolated static func matchesVerifiedSignIn(
        _ change: CKSyncEngine.Event.AccountChange.ChangeType, digest: Data
    ) -> Bool {
        guard case .signIn(let currentUser) = change else { return false }
        return Data(SHA256.hash(data: Data(currentUser.recordName.utf8))) == digest
    }

    func recordSharedAccessRemoval(_ zone: HerdTransferZone) throws {
        guard scope.shared, !processing, canReuse else { throw HerdTransferError.unavailable }
        try markRemoved(zone)
    }

    private func markRemoved(_ zone: HerdTransferZone) throws {
        guard state.zones[zone]?.permanentlyDeleted != true else { return }
        try updateZone(zone) {
            $0.removed = true
            $0.mayCreate = false
            $0.fetched = false
            $0.refreshRequired = nil
            $0.failure = "The remote Herd is no longer available."
        }
    }

    private func acceptRemote(
        _ record: CKRecord, isAcknowledgement: Bool, into candidate: inout HerdTransferState
    ) throws {
        guard let zone = HerdTransferZone(zoneID: record.recordID.zoneID),
              record.recordType == Self.recordType else { return }
        // Removed zones remain inaccessible until an explicit shared
        // reacceptance. Late callbacks cannot reactivate their ledger.
        guard candidate.zones[zone]?.removed != true else { return }
        guard let payload = record["payload"] as? Data,
              payload.count <= HerdTransferValue.maxPayloadBytes,
              let changeTag = record.recordChangeTag else { throw HerdTransferError.invalidState }
        let value = try JSONDecoder().decode(HerdTransferValue.self, from: payload)
        guard value.recordName == record.recordID.recordName,
              value.record?.identity == nil || value.record?.identity == value.identity else {
            throw HerdTransferError.invalidState
        }
        if value.identity.entity == "Herd" {
            guard value.identity.id == zone.herdID, value.record != nil else {
                throw HerdTransferError.invalidState
            }
        } else if let record = value.record {
            guard record.links["herd"] == .record(HerdRecordIdentity(entity: "Herd", id: zone.herdID)) else {
                throw HerdTransferError.invalidState
            }
        }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        let version = HerdTransferVersion(value: value, systemFields: coder.encodedData, changeTag: changeTag)
        if candidate.zones[zone]?.refreshRequired == true {
            // Observing a remote record revokes creation authorization even
            // if the refresh is interrupted or the zone subsequently vanishes.
            if candidate.zones[zone]?.mayCreate == true {
                candidate.zones[zone]?.mayCreate = false
            }
            // Incomplete refreshes never replace the durable remote cache.
            // An expiration during an ordinary fetch has no staging buffer.
            if !isAcknowledgement, refreshRecords[zone] != nil {
                refreshRecords[zone]?[value.recordName] = version
            }
            return
        }
        try candidate.zones[zone, default: HerdTransferZoneState()].accept(
            version, isAcknowledgement: isAcknowledgement
        )
    }

    private func recordToSend(_ id: CKRecord.ID) -> CKRecord? {
        guard !stopped, !storageFailure,
              let zone = HerdTransferZone(zoneID: id.zoneID), let entry = state.zones[zone],
              entry.isSendableRecord(id.recordName),
              let pending = entry.pending[id.recordName] else { return nil }
        do {
            let record: CKRecord
            if let previous = entry.remote[id.recordName] {
                let decoder = try NSKeyedUnarchiver(forReadingFrom: previous.systemFields)
                decoder.requiresSecureCoding = true
                defer { decoder.finishDecoding() }
                guard let restored = CKRecord(coder: decoder),
                      restored.recordID == id, restored.recordChangeTag == pending.expectedChangeTag else {
                    throw HerdTransferError.invalidState
                }
                record = restored
            } else {
                record = CKRecord(recordType: Self.recordType, recordID: id)
            }
            let payload = try JSONEncoder().encode(pending.value)
            guard payload.count <= HerdTransferValue.maxPayloadBytes else { throw HerdTransferError.oversizedRecord }
            record["payload"] = payload as NSData
            return record
        } catch {
            storageFailure = true
            ReliabilityLog.replicationFailure("herd-record-transfer-encode", error: error, scope: scopeName)
            return nil
        }
    }
}


extension HerdRecordTransport: CKSyncEngineDelegate {
    private func acceptsEngineEvent(_ event: CKSyncEngine.Event, engine syncEngine: CKSyncEngine) async -> Bool {
        guard engine === syncEngine, canReuse else { return false }
        guard let operation = engineOperation else { return true }
        let acceptsEvent = await operation.recordProgress()
        guard engine === syncEngine, canReuse else { return false }
        if acceptsEvent { return true }
        // Account changes must revoke authorization even during quarantine.
        if case .accountChange = event { return true }
        return false
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard await acceptsEngineEvent(event, engine: syncEngine),
              engine === syncEngine, canReuse else { return }
        do {
            switch event {
            case .accountChange(let change):
                try handleAccountChange(change.changeType)
            case .stateUpdate(let update):
                var candidate = state
                candidate.engine = update.stateSerialization
                try persist(candidate)
            case .fetchedDatabaseChanges(let changes):
                for deletion in changes.deletions {
                    guard let zone = HerdTransferZone(zoneID: deletion.zoneID) else { continue }
                    try markRemoved(zone)
                }
            case .willFetchRecordZoneChanges(let change):
                ReliabilityLog.replicationEvent("replication-fetch-zone-started", detail: scopeName)
                if let zone = HerdTransferZone(zoneID: change.zoneID) {
                    completedRefreshes.remove(zone)
                    try updateZone(zone) { $0.fetched = false }
                }
                ReliabilityLog.replicationEvent("replication-fetch-zone-ready", detail: scopeName)
            case .didFetchRecordZoneChanges(let change):
                let result = change.error.map { "errorCode=\($0.code.rawValue)" } ?? "success"
                ReliabilityLog.replicationEvent("replication-fetch-zone-completed", detail: "\(scopeName) \(result)")
                if let zone = HerdTransferZone(zoneID: change.zoneID) {
                    if let error = change.error, error.code != .changeTokenExpired {
                        transferIssues[zone] = .combining(transferIssues[zone], .classify(error))
                        ReliabilityLog.replicationFailure("replication-fetch-zone", error: error, scope: scopeName)
                    }
                    try updateZone(zone) {
                        $0.fetched = change.error == nil && !$0.removed && $0.refreshRequired != true
                        if change.error?.code == .changeTokenExpired,
                           !$0.removed, !$0.blocked || $0.refreshRequired == true {
                            $0.fetched = false
                            $0.blocked = true
                            $0.refreshRequired = true
                            $0.failure = "Remote history expired; a complete refresh is required."
                        }
                    }
                    if state.zones[zone]?.refreshRequired == true {
                        if change.error == nil, refreshRecords[zone] != nil {
                            completedRefreshes.insert(zone)
                        } else {
                            completedRefreshes.remove(zone)
                            refreshRecords.removeValue(forKey: zone)
                        }
                    }
                }
            case .fetchedRecordZoneChanges(let changes):
                try handleFetchedRecords(changes)
            case .sentRecordZoneChanges(let changes):
                try handleSentRecords(changes)
            default:
                break
            }
        } catch {
            storageFailure = true
            ReliabilityLog.replicationFailure("herd-record-transfer-state", error: error, scope: scopeName)
        }
    }

    private func handleFetchedRecords(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) throws {
        // Commit the entire callback before allowing the engine to
        // advance its cursor. Rewriting the ledger per record holds
        // CloudKit's serial delegate for the duration of every write.
        var candidate = state
        for modification in changes.modifications {
            try acceptRemote(modification.record, isAcknowledgement: false, into: &candidate)
        }
        for deletion in changes.deletions {
            guard let zone = HerdTransferZone(zoneID: deletion.recordID.zoneID),
                  candidate.zones[zone]?.removed != true else { continue }
            // Physical record deletion is not an application tombstone.
            // Refuse to infer the intent or resurrect missing data.
            candidate.zones[zone, default: HerdTransferZoneState()].markPhysicalDeletion()
        }
        if candidate.zones != state.zones { try persist(candidate) }
        ReliabilityLog.replicationEvent("replication-fetch-page-persisted", detail: scopeName)
    }

    private func handleSentRecords(_ changes: CKSyncEngine.Event.SentRecordZoneChanges) throws {
        let before = state.zones.values.reduce(0) { $0 + $1.pending.count }
        var candidate = state
        for saved in changes.savedRecords {
            try acceptRemote(saved, isAcknowledgement: true, into: &candidate)
        }
        for failure in changes.failedRecordSaves {
            guard let zone = HerdTransferZone(zoneID: failure.record.recordID.zoneID),
                  candidate.zones[zone]?.removed != true else { continue }
            if failure.error.code != .serverRecordChanged {
                transferIssues[zone] = .combining(transferIssues[zone], .classify(failure.error))
            }
            switch failure.error.code {
            case .serverRecordChanged:
                if let server = failure.error.serverRecord {
                    try acceptRemote(server, isAcknowledgement: false, into: &candidate)
                }
                candidate.zones[zone, default: HerdTransferZoneState()].failure = "Remote changes require reconciliation."
            case .zoneNotFound, .unknownItem, .permissionFailure:
                candidate.zones[zone, default: HerdTransferZoneState()].markUnavailable()
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                 .notAuthenticated, .operationCancelled, .requestRateLimited:
                break
            default:
                candidate.zones[zone, default: HerdTransferZoneState()].failure = "A record could not synchronize."
            }
        }
        if candidate.zones != state.zones { try persist(candidate) }
        let after = state.zones.values.reduce(0) { $0 + $1.pending.count }
        let failureCodes = Set(changes.failedRecordSaves.map { $0.error.code.rawValue }).sorted()
        ReliabilityLog.replicationEvent(
            "replication-send-acknowledgements",
            detail: "\(scopeName) saved=\(changes.savedRecords.count) acknowledged=\(before - after)" +
                " pendingRecords=\(after) failed=\(changes.failedRecordSaves.count) errorCodes=\(failureCodes)"
        )
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange.ChangeType) throws {
        // The event contains the exact CloudKit user identity. The
        // explicit fetch/send verifies the account before and after
        // the operation; awaiting another CloudKit request inside
        // this serial delegate callback delays engine completion.
        if Self.matchesVerifiedSignIn(change, digest: scope.accountDigest) {
            var candidate = state
            for zone in Array(candidate.zones.keys) {
                guard var entry = candidate.zones[zone], !entry.removed,
                      !entry.blocked, entry.refreshRequired != true,
                      !entry.remote.isEmpty || entry.acknowledged != nil ||
                        entry.emptyZoneConfirmed == true else { continue }
                entry.refreshRequired = true
                entry.fetched = false
                candidate.zones[zone] = entry
            }
            if candidate.zones != state.zones { try persist(candidate) }
            ReliabilityLog.replicationEvent("replication-engine-verified-sign-in", detail: scopeName)
            return
        }
        // Sign-out, another account and unknown events never
        // authorize transfer or cached access.
        stopped = true
        accountInvalidated()
        ReliabilityLog.replicationEvent("replication-engine-account-invalidated")
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, canReuse, let operation = engineOperation,
              await operation.recordProgress(), engine === syncEngine, canReuse else { return nil }
        // Only the preflighted records of this explicit batch are eligible.
        // Recheck local authorization and versions without suspending on iCloud.
        let records = syncEngine.state.pendingRecordZoneChanges.compactMap { change -> CKRecord? in
            guard context.options.scope.contains(change), case .saveRecord(let id) = change,
                  authorizedBatch.contains(id) else { return nil }
            return recordToSend(id)
        }
        ReliabilityLog.replicationEvent("replication-send-batch-ready", detail: scopeName)
        guard !records.isEmpty, !storageFailure else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(
            recordsToSave: records, recordIDsToDelete: [], atomicByZone: true
        )
    }
}


/// Synchronous authorization projection for repository reads and commits.
/// It is tied to both exact SQLite store identities and the bound account.
/// Account events invalidate the projection, not the owned database.
final class HerdReplicationAccess: Sendable {
    struct Member: Codable, Equatable, Sendable {
        let zone: HerdTransferZone
        let metadata: HerdSharingMetadata
    }

    private struct Ledger: Codable, Sendable {
        let digest: Data
        let ownedStoreID: String
        let sharedStoreID: String
        var members: [URL: Member]
        var sharedZones: [UUID: HerdTransferZone]
        var authorizedOffline: Bool
        var lastSuccessfulSynchronization: Date? = nil
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var authorized = false
        var ledger: Ledger?
        var owned = CloudStoreActivity()
        var shared = CloudStoreActivity()
        var ownedConflicts: [HerdTransferZone: HerdReconciliationConflict] = [:]
        var sharedConflicts: [HerdTransferZone: HerdReconciliationConflict] = [:]
        var status: HerdImportState = .waiting
        var synchronizationStarted: Date?
        var verificationError: CloudKitStoreAccessError?
        var olderCloudFormatPresent = false
    }

    let privateURL: URL
    let ownedStoreID: String
    let sharedStoreID: String
    let initialAuthorization: CloudMirroringAuthorization?
    private let url: URL
    private let state: Mutex<State>

    init(privateURL: URL, ownedStoreID: String, sharedStoreID: String,
         initialAuthorization: CloudMirroringAuthorization?) {
        self.initialAuthorization = initialAuthorization
        self.privateURL = privateURL
        self.ownedStoreID = ownedStoreID
        self.sharedStoreID = sharedStoreID
        url = privateURL.appendingPathExtension("replication-members-v1")
        var initial = State()
        if let data = try? Data(contentsOf: url),
           let ledger = try? JSONDecoder().decode(Ledger.self, from: data),
           ledger.digest == CloudKitStoreAccountBinding.boundAccountDigest(at: privateURL),
           ledger.ownedStoreID == ownedStoreID, ledger.sharedStoreID == sharedStoreID {
            initial.ledger = ledger
            initial.authorized = ledger.authorizedOffline &&
                CloudKitStoreAccountBinding.matchesPreviouslyVerifiedLocalIdentity(at: privateURL)
        }
        state = Mutex(initial)
    }

    var generation: UInt64 { state.withLock { $0.generation } }

    func isAuthorized(_ generation: UInt64) -> Bool {
        state.withLock { $0.generation == generation && $0.authorized }
    }

    func retire() {
        state.withLock {
            $0.generation &+= 1
            $0.authorized = false
            $0.synchronizationStarted = nil
        }
    }

    func invalidate(notify: Bool = true, generation: UInt64? = nil,
                    verificationError: CloudKitStoreAccessError? = nil) {
        let invalidated = state.withLock {
            if let generation, $0.generation != generation { return false }
            $0.generation &+= 1
            $0.authorized = false
            $0.status = .waiting
            $0.synchronizationStarted = nil
            $0.verificationError = verificationError
            $0.ownedConflicts.removeAll()
            $0.sharedConflicts.removeAll()
            if var ledger = $0.ledger {
                ledger.authorizedOffline = false
                $0.ledger = ledger
                do {
                    try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    // A stale authorization file must not survive sign-out.
                    try? FileManager.default.removeItem(at: url)
                }
            }
            return true
        }
        if invalidated && notify { publish() }
    }

    func establish(_ authorization: CloudMirroringAuthorization, generation: UInt64) throws {
        try state.withLock {
            guard $0.generation == generation,
                  authorization.privateStoreURL == privateURL.standardizedFileURL.resolvingSymlinksInPath(),
                  authorization.accountDigest == CloudKitStoreAccountBinding.boundAccountDigest(at: privateURL) else {
                throw HerdTransferError.unavailable
            }
            var ledger = $0.ledger ?? Ledger(digest: authorization.accountDigest,
                ownedStoreID: ownedStoreID, sharedStoreID: sharedStoreID, members: [:],
                sharedZones: [:], authorizedOffline: false)
            guard ledger.digest == authorization.accountDigest else { throw HerdTransferError.invalidState }
            ledger.authorizedOffline = true
            try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            $0.ledger = ledger
            $0.authorized = true
            $0.verificationError = nil
        }
        publish()
    }

    func metadata(_ root: URL, shared: Bool) -> HerdSharingMetadata {
        state.withLock {
            guard $0.authorized else { return .unavailable }
            return $0.ledger?.members[root]?.metadata ?? (shared ? .unavailable : .noCachedShare)
        }
    }

    func canRead(_ root: URL) -> Bool {
        let access = metadata(root, shared: true).access
        return access == .readOnly || access == .readWrite
    }

    func member(_ root: URL, generation: UInt64) -> Member? {
        state.withLock {
            guard $0.authorized, $0.generation == generation else { return nil }
            return $0.ledger?.members[root]
        }
    }

    func recordedMember(_ root: URL) -> Member? {
        state.withLock { $0.ledger?.members[root] }
    }

    func recordedZone(_ herdID: UUID) -> HerdTransferZone? {
        state.withLock { $0.ledger?.sharedZones[herdID] }
    }

    // Persist the zone association before the first graph save so a crash
    // between the Core Data commit and permission publication is recoverable.
    func reserveSharedZone(_ zone: HerdTransferZone, generation: UInt64) throws {
        try state.withLock {
            guard $0.authorized, $0.generation == generation, var ledger = $0.ledger else {
                throw HerdTransferError.unavailable
            }
            if let previous = ledger.sharedZones[zone.herdID] {
                guard previous == zone else { throw HerdRecordError.invalidIdentity }
                return
            }
            ledger.sharedZones[zone.herdID] = zone
            try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            $0.ledger = ledger
        }
    }

    func remember(_ member: Member, root: URL, generation: UInt64) throws {
        try state.withLock {
            guard $0.authorized, $0.generation == generation, var ledger = $0.ledger else {
                throw HerdTransferError.unavailable
            }
            if let previous = ledger.members[root], previous.zone != member.zone {
                throw HerdRecordError.invalidIdentity
            }
            if ledger.members[root] == member { return }
            ledger.members[root] = member
            try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            $0.ledger = ledger
        }
        publish()
    }

    func forgetDeletedOwnedZone(_ zone: HerdTransferZone, generation: UInt64) throws {
        guard zone == .owned(zone.herdID) else { throw HerdTransferError.invalidState }
        try state.withLock {
            guard $0.authorized, $0.generation == generation, var ledger = $0.ledger else {
                throw HerdTransferError.unavailable
            }
            $0.ownedConflicts.removeValue(forKey: zone)
            let members = ledger.members.filter { $0.value.zone != zone }
            guard members.count != ledger.members.count else { return }
            ledger.members = members
            try JSONEncoder().encode(ledger).write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            $0.ledger = ledger
        }
    }

    func removeAccess(to zone: HerdTransferZone, generation: UInt64) throws {
        try state.withLock {
            guard $0.authorized, $0.generation == generation, var ledger = $0.ledger else {
                throw HerdTransferError.unavailable
            }
            $0.sharedConflicts.removeValue(forKey: zone)
            let removed = Member(zone: zone, metadata: .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil))
            let roots = ledger.members.compactMap { root, member in
                member.zone == zone && member != removed ? root : nil
            }
            guard !roots.isEmpty else { return }
            for root in roots { ledger.members[root] = removed }
            // Revoke in memory even if writing the permission cache fails.
            $0.ledger = ledger
            do {
                try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                $0.authorized = false
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
        publish()
    }

    func invitationIdentities(roots: [URL]) -> Set<String> {
        state.withLock { current in
            guard current.authorized else { return [] }
            return Set(roots.compactMap { root in
                guard let member = current.ledger?.members[root],
                      member.metadata.access == .readOnly || member.metadata.access == .readWrite else { return nil }
                return HerdInvitation.identity(
                    container: CoreDataPersistentContainer.cloudKitContainerIdentifier,
                    record: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: member.zone.zoneID)
                )
            })
        }
    }

    // Keep conflict evidence until this exact zone reconciles successfully.
    // A later network failure or partial fetch does not resolve a conflict.
    func recordConflict(_ conflict: HerdReconciliationConflict?, for zone: HerdTransferZone,
                        shared: Bool, generation: UInt64) {
        state.withLock {
            guard $0.authorized, $0.generation == generation else { return }
            if shared {
                $0.sharedConflicts[zone] = conflict
            } else {
                $0.ownedConflicts[zone] = conflict
            }
        }
    }

    private static func visibleSharedConflicts(_ state: State) -> [HerdReconciliationConflict] {
        guard state.authorized, let ledger = state.ledger else { return [] }
        let readableZones = Set(ledger.members.values.compactMap { member in
            member.metadata.access == .readOnly || member.metadata.access == .readWrite ? member.zone : nil
        })
        return state.sharedConflicts.compactMap { zone, conflict in
            readableZones.contains(zone) && ledger.sharedZones[zone.herdID] == zone ? conflict : nil
        }.sorted { $0.herdID.uuidString < $1.herdID.uuidString }
    }

    var activity: CloudStorageActivity {
        state.withLock {
            var owned = $0.owned
            var shared = $0.shared
            if $0.authorized {
                owned.reconciliationConflicts = $0.ownedConflicts.values.sorted {
                    $0.herdID.uuidString < $1.herdID.uuidString
                }
                shared.reconciliationConflicts = Self.visibleSharedConflicts($0)
            }
            return CloudStorageActivity(accessState: $0.status, owned: owned, shared: shared,
                                        accountVerificationDeferred: !$0.authorized,
                                        accountVerificationError: $0.verificationError,
                                        olderCloudFormatPresent: $0.olderCloudFormatPresent,
                                        synchronizationStarted: $0.synchronizationStarted,
                                        lastSuccessfulSynchronization: $0.authorized ? $0.ledger?.lastSuccessfulSynchronization : nil)
        }
    }

    func beginSynchronization(start: Date, generation: UInt64) {
        let changed = state.withLock {
            guard $0.generation == generation else { return false }
            $0.synchronizationStarted = start
            return true
        }
        if changed { NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil) }
    }

    func endSynchronization(generation: UInt64) {
        let changed = state.withLock {
            guard $0.generation == generation, $0.synchronizationStarted != nil else { return false }
            $0.synchronizationStarted = nil
            return true
        }
        if changed { NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil) }
    }

    private static func outcome(
        previous: CloudStoreActivity.Outcome?, start: Date, end: Date,
        state: HerdImportState, issue: CloudStoreActivity.Issue?
    ) -> CloudStoreActivity.Outcome {
        .init(startDate: start, endDate: end, state: state, issue: issue,
              consecutiveFailures: state == .failed ? (previous?.consecutiveFailures ?? 0) + 1 : 0,
              lastSuccessfulCompletion: state == .complete ? end : previous?.lastSuccessfulCompletion)
    }

    func report(start: Date, owned: HerdImportState, shared: HerdImportState,
                olderCloudFormatPresent: Bool, generation: UInt64,
                verificationError: CloudKitStoreAccessError? = nil,
                ownedIssue: CloudStoreActivity.Issue? = nil, sharedIssue: CloudStoreActivity.Issue? = nil) {
        state.withLock {
            guard $0.generation == generation else { return }
            $0.verificationError = verificationError
            let end = Date()
            $0.olderCloudFormatPresent = olderCloudFormatPresent
            let ownedState: HerdImportState = $0.ownedConflicts.isEmpty ? owned : .failed
            // A conflict without a readable cached root is still a failure;
            // its record details are withheld until that root is authorized.
            let sharedState: HerdImportState = $0.sharedConflicts.isEmpty ? shared : .failed
            $0.synchronizationStarted = nil
            let ownedOutcome = Self.outcome(previous: $0.owned.importing, start: start, end: end,
                                           state: ownedState, issue: ownedIssue)
            let sharedOutcome = Self.outcome(previous: $0.shared.importing, start: start, end: end,
                                            state: sharedState, issue: sharedIssue)
            $0.owned.importing = ownedOutcome
            $0.shared.importing = sharedOutcome
            $0.owned.exporting = ownedOutcome
            $0.shared.exporting = sharedOutcome
            // Transfer failures never block authorized local Herd access.
            if ownedState == .failed || sharedState == .failed {
                $0.status = .failed
            } else {
                $0.status = ownedState == .complete && sharedState == .complete ? .complete : .waiting
            }
            if $0.status == .complete, $0.authorized, var ledger = $0.ledger {
                ledger.lastSuccessfulSynchronization = end
                $0.ledger = ledger
                do {
                    try JSONEncoder().encode(ledger).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    // Diagnostic metadata must not invalidate existing account access.
                    ReliabilityLog.persistenceFailure("replication-success-time", error: error)
                }
            }
        }
        publish()
    }

    private func publish() {
        NotificationCenter.default.post(name: CoreDataPersistentContainer.herdImportStateChanged, object: nil)
        NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil)
    }
}
