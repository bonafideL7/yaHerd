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
            updateLocalIdentity: false, preflightOnly: true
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

    static func verifyAndBind(
        privateURL: URL, sharedURL: URL, allowLocalAdoption: Bool,
        requiresExistingBinding: Bool = false,
        updateLocalIdentity: Bool = true,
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
                    if updateLocalIdentity {
                        try installVerifiedLocalEvidence(candidate, at: privateURL)
                    } else {
                        return candidate
                    }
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

    /// Called only after exact remote account verification and, for a runtime
    /// recheck, under the current generation lock. Do not replace a binding
    /// if either the account digest or local identity has changed.
    static func installVerifiedLocalEvidence(_ candidate: Data, at privateURL: URL) throws {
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

        func follows(_ previous: Self?) -> Bool {
            guard let previous else { return true }
            return startDate > previous.startDate ||
                (startDate == previous.startDate && previous.endDate == nil && endDate != nil)
        }

        func retainingDiagnostics(from previous: Self?) -> Self {
            var result = self
            result.lastSuccessfulCompletion = previous?.lastSuccessfulCompletion
            result.consecutiveFailures = previous?.consecutiveFailures ?? 0
            if state == .complete {
                result.consecutiveFailures = 0
                result.lastSuccessfulCompletion = endDate
            } else if state == .failed || state == .accountUnavailable {
                result.consecutiveFailures += 1
            }
            return result
        }
    }

    var setup: Outcome?
    var importing: Outcome?
    var exporting: Outcome?
    var reconciliationConflicts: [HerdReconciliationConflict] = []
}

/// Application-facing values only; never expose store UUIDs or server errors.
struct CloudStorageActivity: Equatable, Sendable {
    let accessState: HerdImportState
    let owned: CloudStoreActivity?
    let shared: CloudStoreActivity?
    var accountVerificationDeferred = false
    var requiresOwnedStoreFallback = false
    var olderCloudFormatPresent = false
}

struct StorageActivitySnapshot: Equatable, Sendable {
    let lastLocalSave: Date?
    let cloud: CloudStorageActivity?
}

/// Tracks store-qualified setup/import/export outcomes for this container lifetime.
private final class HerdImportResults: Sendable {
    private typealias Outcome = CloudStoreActivity.Outcome

    private struct State {
        var imports: [String: Outcome] = [:]
        var setup: [String: Outcome] = [:]
        var exports: [String: Outcome] = [:]
        var accountChanged = false
        var accountCheckPending = false
        var accountCheckRunning = false
        var accountCheckAllowsLocalAccess = false
        var accountVerificationDeferred = false
        var accountCheckGeneration: UInt64 = 0
        var accountMonitoringEnabled = false
        var accountMonitoringStopped = false
        var authenticationOutcomes: [String: Outcome] = [:]
    }

    private let state = Mutex(State())

    func record(_ event: NSPersistentCloudKitContainer.Event) -> Bool {
        let outcome: HerdImportState
        if event.endDate == nil {
            outcome = .waiting
        } else if event.succeeded {
            outcome = .complete
        } else {
            outcome = event.error.map { Self.isAuthenticationFailure($0 as NSError) } == true
                ? .accountUnavailable : .failed
        }
        let issue = outcome == .failed
            ? event.error.flatMap { Self.activityIssue(for: $0 as NSError) }
            : nil
        let value = Outcome(
            startDate: event.startDate, endDate: event.endDate, state: outcome, issue: issue
        )
        let storeID = event.storeIdentifier
        return state.withLock { state in
            // Export progress is independent of import readiness, but an
            // explicit authentication failure is evidence of lost access.
            if event.type == .export {
                guard value.follows(state.exports[storeID]) else { return false }
                state.exports[storeID] = value.retainingDiagnostics(from: state.exports[storeID])
            } else if event.type == .setup {
                guard value.follows(state.setup[storeID]) else {
                    return false
                }
                state.setup[storeID] = value.retainingDiagnostics(from: state.setup[storeID])
                if outcome != .complete {
                    state.imports.removeValue(forKey: storeID)
                }
            } else if event.type == .import {
                guard value.follows(state.imports[storeID]) else { return false }
                state.imports[storeID] = value.retainingDiagnostics(from: state.imports[storeID])
            } else {
                return false
            }
            // Only newer completed authentication evidence may replace a
            // known denial; pending and transient network failures do not.
            if (outcome == .accountUnavailable || outcome == .complete),
               value.follows(state.authenticationOutcomes[storeID]) {
                state.authenticationOutcomes[storeID] = value
            }
            return true
        }
    }

    /// An account-wide authentication failure can arrive wrapped by Core Data.
    /// Follow only the causal error chain; per-record partial errors do not
    /// establish loss of account access.
    private static func isAuthenticationFailure(_ error: NSError, depth: Int = 0) -> Bool {
        guard depth < 8 else { return false }
        if error.domain == CKError.errorDomain {
            if error.code == CKError.Code.notAuthenticated.rawValue { return true }
            if error.code == CKError.Code.partialFailure.rawValue { return false }
        }
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else {
            return false
        }
        return isAuthenticationFailure(underlying, depth: depth + 1)
    }

    /// Core Data and CloudKit may wrap transfer failures. Classify nested
    /// errors without exposing item IDs, error payloads or participant data.
    /// A partial failure never implies an account-wide authorization loss.
    private static func activityIssue(
        for error: NSError, depth: Int = 0
    ) -> CloudStoreActivity.Issue? {
        guard depth < 8 else { return nil }
        if error.domain == CKError.errorDomain {
            switch error.code {
            case CKError.Code.networkUnavailable.rawValue, CKError.Code.networkFailure.rawValue:
                return .network
            case CKError.Code.permissionFailure.rawValue, CKError.Code.notAuthenticated.rawValue:
                return .permission
            case CKError.Code.quotaExceeded.rawValue:
                return .storageQuota
            case CKError.Code.serviceUnavailable.rawValue, CKError.Code.requestRateLimited.rawValue,
                 CKError.Code.zoneBusy.rawValue, CKError.Code.accountTemporarilyUnavailable.rawValue:
                return .service
            default:
                break
            }
        }
        var nested: [NSError] = []
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            nested.append(underlying)
        }
        if let partial = error.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            nested.append(contentsOf: partial.values.map { $0 as NSError })
        }
        if let detailed = error.userInfo[NSDetailedErrorsKey] as? [NSError] {
            nested.append(contentsOf: detailed)
        }
        let issues = nested.compactMap { activityIssue(for: $0, depth: depth + 1) }
        guard let first = issues.first else { return nil }
        return issues.allSatisfy { $0 == first } ? first : .multiple
    }

    func activity(for identifiers: [String]) -> [String: CloudStoreActivity] {
        state.withLock { state in
            Dictionary(uniqueKeysWithValues: Set(identifiers).map { id in
                (id, CloudStoreActivity(
                    setup: state.setup[id],
                    importing: state.imports[id],
                    exporting: state.exports[id]
                ))
            })
        }
    }

    /// A notification alone is not proof of a different account. Keep local
    /// access only when the original, previously verified device identity matches.
    func requestAccountCheck(preserveLocalAccess: Bool, onlyIfDeferred: Bool = false) -> UInt64? {
        state.withLock {
            guard !$0.accountChanged, !$0.accountMonitoringStopped else { return nil }
            if onlyIfDeferred {
                guard $0.accountMonitoringEnabled, !$0.accountCheckRunning,
                      $0.accountVerificationDeferred || $0.accountCheckPending else { return nil }
            }
            let wasBlocked = $0.accountCheckPending && !$0.accountCheckAllowsLocalAccess
            $0.accountCheckPending = true
            $0.accountCheckRunning = $0.accountMonitoringEnabled
            $0.accountCheckAllowsLocalAccess = preserveLocalAccess && !wasBlocked
            $0.accountCheckGeneration &+= 1
            return $0.accountMonitoringEnabled ? $0.accountCheckGeneration : nil
        }
    }

    var accountVerificationDeferred: Bool {
        state.withLock { $0.accountVerificationDeferred || $0.accountCheckPending }
    }

    var accountCheckInProgress: Bool {
        state.withLock { $0.accountCheckRunning }
    }

    var accountCheckGeneration: UInt64 {
        state.withLock { $0.accountCheckGeneration }
    }

    /// Enable runtime monitoring only after one uninterrupted startup check.
    /// Notifications during startup invalidate the candidate, but cannot start
    /// a competing verification or cause a stale result to authorize a store.
    func finishInitialAccountCheck(generation: UInt64) -> Bool {
        state.withLock {
            guard !$0.accountMonitoringStopped, !$0.accountChanged,
                  $0.accountCheckGeneration == generation else { return false }
            $0.accountCheckPending = false
            $0.accountCheckRunning = false
            $0.accountCheckAllowsLocalAccess = false
            $0.accountVerificationDeferred = false
            $0.accountMonitoringEnabled = true
            return true
        }
    }

    func completeAccountCheck(
        generation: UInt64, outcome: HerdImportState, temporaryFailure: Bool,
        matchingLocalIdentity: Bool, verifiedEvidence: Data?, privateURL: URL
    ) -> Bool {
        state.withLock {
            guard !$0.accountMonitoringStopped, !$0.accountChanged,
                  $0.accountCheckGeneration == generation, $0.accountCheckPending else { return false }
            if outcome == .complete, let verifiedEvidence {
                do {
                    try CloudKitStoreAccountBinding.installVerifiedLocalEvidence(verifiedEvidence, at: privateURL)
                } catch {
                    ReliabilityLog.persistenceFailure("icloud-local-identity-recording", error: error)
                }
            }
            $0.accountChanged = outcome == .accountChanged
            $0.accountCheckRunning = false
            let retainLocalAccess = temporaryFailure && matchingLocalIdentity && $0.accountCheckAllowsLocalAccess
            $0.accountCheckPending = outcome != .complete && !retainLocalAccess
            $0.accountCheckAllowsLocalAccess = retainLocalAccess
            $0.accountVerificationDeferred = retainLocalAccess
            return true
        }
    }

    func stopAccountMonitoring() {
        state.withLock { $0.accountMonitoringStopped = true }
    }

    func importState(for identifiers: [String?]) -> HerdImportState {
        state.withLock { state in
            if state.accountChanged { return .accountChanged }
            if state.accountCheckPending && !state.accountCheckAllowsLocalAccess { return .accountUnavailable }
            if identifiers.compactMap({ $0 }).contains(where: {
                state.authenticationOutcomes[$0]?.state == .accountUnavailable
            }) {
                return .accountUnavailable
            }
            let outcomes: [HerdImportState] = identifiers.map { id in
                guard let id else { return .waiting }
                let setup = state.setup[id]?.state
                if let setup, setup != .complete { return setup }
                return state.imports[id]?.state ?? .waiting
            }
            if outcomes.contains(.accountUnavailable) { return .accountUnavailable }
            if outcomes.contains(.failed) { return .failed }
            return !outcomes.isEmpty && outcomes.allSatisfy { $0 == .complete }
                ? .complete : .waiting
        }
    }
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
    private static let departedRootsPreference = "yaHerd.departedSharedRoots.v1"

    private static func departedRoots() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: departedRootsPreference) as? [String: String] ?? [:]
    }

    private static let departureLock = Mutex<Void>(())

    private static func rememberDeparture(root: URL, shareIdentity: String) {
        departureLock.withLock { _ in
            var roots = departedRoots()
            roots[root.absoluteString] = shareIdentity
            UserDefaults.standard.set(roots, forKey: departedRootsPreference)
        }
    }

    private static func clearDeparture(for identity: String) {
        departureLock.withLock { _ in
            let roots = departedRoots().filter { $0.value != identity }
            UserDefaults.standard.set(roots, forKey: departedRootsPreference)
        }
    }

    static func isDeparted(_ root: URL) -> Bool {
        departureLock.withLock { _ in departedRoots()[root.absoluteString] != nil }
    }
    let accessMode: CoreDataStoreAccessMode
    let storeURL: URL?
    private let cloudKitEventObserver: (any NSObjectProtocol)?
    private let accountObservers: [any NSObjectProtocol]
    private let importResults: HerdImportResults?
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
        importResults?.stopAccountMonitoring()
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

    var cloudStoreActivity: [String: CloudStoreActivity] {
        let identifiers = container.persistentStoreCoordinator.persistentStores.compactMap { store -> String? in
            store.identifier
        }
        return importResults?.activity(for: identifiers) ?? [:]
    }

    var cloudStorageActivity: CloudStorageActivity? {
        if let replicationAccess { return replicationAccess.activity }
        guard importResults != nil else { return nil }
        let stores = container.persistentStoreCoordinator.persistentStores
        let activitiesByID = cloudStoreActivity
        func activity(for fileName: String) -> CloudStoreActivity? {
            guard let store = stores.first(where: { $0.url?.lastPathComponent == fileName }) else {
                return nil
            }
            let identifier: String? = store.identifier
            guard let identifier else { return nil }
            return activitiesByID[identifier]
        }
        let accessState = herdImportState
        return CloudStorageActivity(
            accessState: accessState,
            owned: activity(for: Self.storeFileName),
            shared: activity(for: Self.sharedStoreFileName),
            accountVerificationDeferred: importResults?.accountVerificationDeferred == true,
            requiresOwnedStoreFallback: !isRetiring && accessState.blocksHerdAccess &&
                (accessState == .accountChanged || importResults?.accountCheckInProgress == false)
        )
    }

    var herdImportState: HerdImportState {
        if isRetiring { return .accountUnavailable }
        if let replicationAccess { return replicationAccess.activity.accessState }
        guard let importResults else { return .localOnly }
        return importResults.importState(for: container.persistentStoreCoordinator.persistentStores.map(\.identifier))
    }

    private init(
        container: NSPersistentContainer,
        accessMode: CoreDataStoreAccessMode,
        storeURL: URL?,
        cloudKitEventObserver: (any NSObjectProtocol)? = nil,
        accountObservers: [any NSObjectProtocol] = [],
        importResults: HerdImportResults? = nil,
        replicationAccess: HerdReplicationAccess? = nil,
        historyWakeups: CoreDataHistoryWakeups? = nil,
        historyObserver: (any NSObjectProtocol)? = nil
    ) {
        self.container = container
        self.accessMode = accessMode
        self.storeURL = storeURL
        self.cloudKitEventObserver = cloudKitEventObserver
        self.accountObservers = accountObservers
        self.importResults = importResults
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
        importResults?.stopAccountMonitoring()
        if let historyObserver {
            NotificationCenter.default.removeObserver(historyObserver)
        }
        historyWakeups?.finish()
        for observer in accountObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let cloudKitEventObserver {
            NotificationCenter.default.removeObserver(cloudKitEventObserver)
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

    /// Stage 2 store topology. The existing app continues using its local-only
    /// loader until Herd-qualified reads and every write path can route to the
    /// correct store. Constructing descriptions must never move or modify data.
    static func cloudKitStoreDescriptions(
        privateStoreURL: URL
    ) -> [NSPersistentStoreDescription] {
        let privateStore = NSPersistentStoreDescription(url: privateStoreURL)
        let sharedStore = NSPersistentStoreDescription(
            url: privateStoreURL.deletingLastPathComponent()
                .appendingPathComponent(sharedStoreFileName)
        )

        func configure(
            _ description: NSPersistentStoreDescription,
            scope: CKDatabase.Scope
        ) {
            description.type = NSSQLiteStoreType
            description.shouldAddStoreAsynchronously = true
            description.shouldMigrateStoreAutomatically = false
            description.shouldInferMappingModelAutomatically = false
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(
                true as NSNumber,
                forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey
            )
            let options = NSPersistentCloudKitContainerOptions(
                containerIdentifier: cloudKitContainerIdentifier
            )
            options.databaseScope = scope
            description.cloudKitContainerOptions = options
        }

        configure(privateStore, scope: .private)
        configure(sharedStore, scope: .shared)
        return [privateStore, sharedStore]
    }

    /// Loads the existing local SQLite store as the private database and a
    /// separate shared SQLite store. Not used by app startup until all Herd
    /// reads and writes are store-qualified.
    static func loadCloudKit(
        storeURL: URL,
        mirroringEnabled: Bool,
        allowLocalAdoption: Bool = false,
        authorization: CloudMirroringAuthorization? = nil
    ) async throws -> CoreDataPersistentContainer {
        let descriptions = cloudKitStoreDescriptions(privateStoreURL: storeURL)
        if !mirroringEnabled {
            descriptions.forEach { $0.cloudKitContainerOptions = nil }
        }
        return try await loadCloudKit(
            storeDescriptions: descriptions, allowLocalAdoption: allowLocalAdoption,
            authorization: authorization
        )
    }

    /// The same dual-store loading path can be exercised with mirroring disabled
    /// in unsigned simulator tests; production descriptions retain CloudKit options.
    static func loadCloudKit(
        storeDescriptions: [NSPersistentStoreDescription],
        allowLocalAdoption: Bool = false,
        authorization: CloudMirroringAuthorization? = nil
    ) async throws -> CoreDataPersistentContainer {
        guard storeDescriptions.count == 2 else {
            throw CoreDataPersistenceError.storeLoadFailed(
                url: nil,
                description: "Both private and shared persistent store descriptions are required."
            )
        }

        // Reject an invalid topology before Core Data opens either store.
        // Loading two descriptions for the same SQLite file could expose an
        // existing private Herd through the shared CloudKit database.
        let privateDescription = storeDescriptions[0]
        let sharedDescription = storeDescriptions[1]
        guard privateDescription.type == NSSQLiteStoreType,
              sharedDescription.type == NSSQLiteStoreType,
              let privateURL = privateDescription.url, privateURL.isFileURL,
              let sharedURL = sharedDescription.url, sharedURL.isFileURL,
              privateURL.standardizedFileURL.resolvingSymlinksInPath()
                != sharedURL.standardizedFileURL.resolvingSymlinksInPath() else {
            throw CoreDataPersistenceError.storeLoadFailed(
                url: sharedDescription.url,
                description: "Private and shared stores require distinct local SQLite files."
            )
        }

        // The second store must be the stable shared sibling of the first.
        // Distinct file URLs alone cannot prevent reversed private/shared
        // descriptions from exporting an existing Herd to the wrong database.
        let expectedSharedURL = privateURL.deletingLastPathComponent()
            .appendingPathComponent(sharedStoreFileName)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard sharedURL.standardizedFileURL.resolvingSymlinksInPath()
            == expectedSharedURL else {
            throw CoreDataPersistenceError.storeLoadFailed(
                url: sharedURL,
                description: "The shared store must use the configured shared SQLite URL."
            )
        }

        let privateOptions = privateDescription.cloudKitContainerOptions
        let sharedOptions = sharedDescription.cloudKitContainerOptions
        let localOnly = privateOptions == nil && sharedOptions == nil
        let cloudKitConfigured =
            privateOptions?.databaseScope == .private
            && sharedOptions?.databaseScope == .shared
            && privateOptions?.containerIdentifier == cloudKitContainerIdentifier
            && sharedOptions?.containerIdentifier == cloudKitContainerIdentifier
        guard localOnly || cloudKitConfigured else {
            throw CoreDataPersistenceError.storeLoadFailed(
                url: sharedURL,
                description: "Private and shared CloudKit scopes must both match the configured container."
            )
        }

        // Different URLs can still point at one physical SQLite file via hard
        // links. A private store must never also be attached as a shared store.
        let fileManager = FileManager.default
        let privateFilePath = privateURL.standardizedFileURL.resolvingSymlinksInPath().path
        let sharedFilePath = sharedURL.standardizedFileURL.resolvingSymlinksInPath().path
        if let privateFileNumber = try? fileManager.attributesOfItem(
            atPath: privateFilePath
        )[.systemFileNumber] as? NSNumber,
           let sharedFileNumber = try? fileManager.attributesOfItem(
            atPath: sharedFilePath
           )[.systemFileNumber] as? NSNumber,
           privateFileNumber == sharedFileNumber {
            throw CoreDataPersistenceError.storeLoadFailed(
                url: sharedURL,
                description: "Private and shared stores must be different physical SQLite files."
            )
        }

        let model = try loadModel()
        let container = NSPersistentCloudKitContainer(
            name: modelName,
            managedObjectModel: model
        )
        container.persistentStoreDescriptions = storeDescriptions

        // Subscribe before store loading so the first setup/import events are
        // captured even when the initial import completes before the chooser opens.
        let importResults = cloudKitConfigured ? HerdImportResults() : nil
        let historyWakeups = cloudKitConfigured ? CoreDataHistoryWakeups() : nil
        // Notifications are scoped to this exact coordinator. They are wakeups,
        // never checkpoint boundaries: each drain checks both store identities.
        let historyObserver = historyWakeups.map { wakeups in
            NotificationCenter.default.addObserver(
                forName: remoteStoreChangeNotification,
                object: container.persistentStoreCoordinator,
                queue: nil
            ) { _ in
                wakeups.requestProcessing()
            }
        }
        let eventObserver = importResults.map { results in
            NotificationCenter.default.addObserver(
                forName: NSPersistentCloudKitContainer.eventChangedNotification,
                object: container, queue: nil
            ) { notification in
                guard let event = notification.userInfo?[
                    NSPersistentCloudKitContainer.eventNotificationUserInfoKey
                ] as? NSPersistentCloudKitContainer.Event else { return }
                // Log native events in both environments, including an
                // earlier completion arriving after a newer start.
                CloudKitTransferLog.record(event)
                let previousAccess = results.importState(for: [event.storeIdentifier])
                if results.record(event) {
                    let currentAccess = results.importState(for: [event.storeIdentifier])
                    NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil)
                    // Readiness changes (including authorization loss) need
                    // immediate directory invalidation. Other setup/import
                    // completions use the coalesced history consumer instead
                    // of causing another synchronous inventory fetch.
                    if previousAccess != currentAccess {
                        NotificationCenter.default.post(name: CoreDataPersistentContainer.herdImportStateChanged, object: nil)
                    }
                    // Even a failed import may have committed transactions.
                    // Ordinary exports do not request a history drain.
                    if event.type != .export, event.endDate != nil {
                        historyWakeups?.requestProcessing()
                    }
                }
            }
        }
        // Subscribe before checking identity or attaching either store.
        // Status notifications temporarily gate access; only a verified
        // different account requires coordinated runtime retirement.
        let accountObservers = importResults.map {
            observeAccountChanges(privateURL: privateURL, results: $0, historyWakeups: historyWakeups)
        } ?? []
        var storesLoaded = false
        defer {
            if !storesLoaded {
                importResults?.stopAccountMonitoring()
                if let eventObserver { NotificationCenter.default.removeObserver(eventObserver) }
                for observer in accountObservers { NotificationCenter.default.removeObserver(observer) }
                if let historyObserver { NotificationCenter.default.removeObserver(historyObserver) }
                historyWakeups?.finish()
            }
        }

        do {
            if let importResults {
                try await verifyAccountBeforeAttachment(
                    privateURL: privateURL, sharedURL: sharedURL, results: importResults,
                    allowLocalAdoption: allowLocalAdoption,
                    authorization: authorization
                )
            }
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                let progress = Mutex(StoreLoadProgress(
                    continuation: continuation,
                    remaining: storeDescriptions.count
                ))

                // Core Data calls this once for each store description. Do not
                // report success after only the private store has finished loading.
                container.loadPersistentStores { description, error in
                    progress.withLock { state in
                        if let error, state.firstFailure == nil {
                            state.firstFailure = .storeLoadFailed(
                                url: description.url,
                                description: error.localizedDescription
                            )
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
            // A confirmed different identity during attachment is handled
            // before the store is made available to any application context.
            if importResults?.importState(for: []) == .accountChanged {
                throw CloudKitStoreAccessError.differentAccount
            }
        } catch {
            // All load callbacks have finished. A partially opened topology
            // must be detached before another coordinator opens its files.
            do {
                try detachStores(from: container)
            } catch {
                ReliabilityLog.persistenceSaveFailure("partial-store-detach", error: error)
                throw CloudKitStoreAccessError.storeRetirementFailed
            }
            throw error
        }

        storesLoaded = true
        if cloudKitConfigured {
            ReliabilityLog.persistenceEvent(
                "icloud-mirroring-active",
                detail: "private-and-shared-stores; watch icloud_transfer events"
            )
        }
        return CoreDataPersistentContainer(
            container: container,
            accessMode: .readWrite,
            storeURL: storeDescriptions[0].url,
            cloudKitEventObserver: eventObserver,
            accountObservers: accountObservers,
            importResults: importResults,
            historyWakeups: historyWakeups,
            historyObserver: historyObserver
        )
    }

    private static func verifyAccountBeforeAttachment(
        privateURL: URL, sharedURL: URL, results: HerdImportResults,
        allowLocalAdoption: Bool, authorization: CloudMirroringAuthorization?
    ) async throws {
        // A notification can arrive during the account lookup. Keep startup
        // verification serial until a result covers the latest notification.
        // Retry superseded successful or temporary results, not authentication denials.
        let requiresExistingBinding = authorization?.requiresExistingBinding == true
        if let authorization {
            guard authorization.privateStoreURL == privateURL.standardizedFileURL.resolvingSymlinksInPath(),
                  authorization.allowLocalAdoption == (allowLocalAdoption && !requiresExistingBinding) else {
                throw CloudKitStoreAccessError.adoptionRequired
            }
        }
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let generation = results.accountCheckGeneration
            // A cached device token is only local evidence. It must not
            // authorize attaching a native mirroring delegate. The app opens
            // owned data independently and reaches this path to start sync.
            do {
                _ = try await CloudKitStoreAccountBinding.verifyAndBind(
                    privateURL: privateURL, sharedURL: sharedURL,
                    allowLocalAdoption: attempt == 0 && allowLocalAdoption && !requiresExistingBinding,
                    requiresExistingBinding: requiresExistingBinding,
                    expectedAccountDigest: authorization?.accountDigest
                )
            } catch CloudKitStoreAccessError.accountTemporarilyUnavailable
                where results.accountCheckGeneration != generation {
                // A new status arrived during the failed lookup. Recheck
                // the current account rather than losing its recovery event.
                continue
            }
            if results.finishInitialAccountCheck(generation: generation) {
                ReliabilityLog.persistenceEvent("icloud-account-verified")
                return
            }
            ReliabilityLog.persistenceEvent("icloud-account-startup-recheck", detail: "account notification superseded verification")
        }
        ReliabilityLog.persistenceEvent("icloud-account-verification-unavailable", detail: "account status did not stabilize during startup")
        throw CloudKitStoreAccessError.accountUnavailable
    }

    private static func publishAccountStatus(historyWakeups: CoreDataHistoryWakeups?) {
        NotificationCenter.default.post(name: herdImportStateChanged, object: nil)
        NotificationCenter.default.post(name: storageActivityChanged, object: nil)
        historyWakeups?.requestProcessing()
    }

    /// Recheck the same bound account using current CloudKit identity, without
    /// offline fallback or any new binding. Stale completions cannot reopen
    /// access after a later notification or runtime retirement.
    private static func verifyAccountChange(
        privateURL: URL, results: HerdImportResults, generation: UInt64,
        historyWakeups: CoreDataHistoryWakeups?
    ) async {
        let outcome: HerdImportState
        var temporaryFailure = false
        var verifiedEvidence: Data?
        do {
            verifiedEvidence = try await CloudKitStoreAccountBinding.verifyAndBind(
                privateURL: privateURL,
                sharedURL: privateURL.deletingLastPathComponent().appendingPathComponent(sharedStoreFileName),
                allowLocalAdoption: false, requiresExistingBinding: true, updateLocalIdentity: false
            )
            outcome = .complete
        } catch CloudKitStoreAccessError.differentAccount {
            outcome = .accountChanged
        } catch CloudKitStoreAccessError.accountTemporarilyUnavailable {
            outcome = .accountUnavailable
            temporaryFailure = true
        } catch {
            outcome = .accountUnavailable
        }
        guard results.completeAccountCheck(
            generation: generation, outcome: outcome, temporaryFailure: temporaryFailure,
            matchingLocalIdentity: CloudKitStoreAccountBinding.matchesPreviouslyVerifiedLocalIdentity(at: privateURL),
            verifiedEvidence: verifiedEvidence, privateURL: privateURL
        ) else { return }
        switch outcome {
        case .complete:
            ReliabilityLog.persistenceEvent("icloud-account-reverified")
        case .accountChanged:
            ReliabilityLog.persistenceEvent("icloud-account-changed")
        default:
            ReliabilityLog.persistenceEvent("icloud-account-verification-unavailable")
        }
        // Never remove stores from a notification callback. If identity really
        // changed, the application runtime retires the stack through its
        // context/native-operation drain before detaching anything.
        publishAccountStatus(historyWakeups: historyWakeups)
    }

    private static func scheduleAccountCheck(
        privateURL: URL, results: HerdImportResults, historyWakeups: CoreDataHistoryWakeups?,
        onlyIfDeferred: Bool = false
    ) {
        guard let generation = results.requestAccountCheck(
            preserveLocalAccess: CloudKitStoreAccountBinding.matchesPreviouslyVerifiedLocalIdentity(at: privateURL),
            onlyIfDeferred: onlyIfDeferred
        ) else { return }
        ReliabilityLog.persistenceEvent("icloud-account-verification-started")
        Task { @concurrent in
            publishAccountStatus(historyWakeups: historyWakeups)
            await verifyAccountChange(privateURL: privateURL, results: results,
                                      generation: generation, historyWakeups: historyWakeups)
        }
    }

    /// Called after the UI is available, and on foreground return. Account
    /// notifications also recheck, including while temporarily unavailable.
    func reverifyDeferredAccount() {
        guard !isRetiring, let storeURL,
              let results = importResults else { return }
        Self.scheduleAccountCheck(privateURL: storeURL, results: results,
                                  historyWakeups: historyWakeups, onlyIfDeferred: true)
    }

    private static func observeAccountChanges(
        privateURL: URL, results: HerdImportResults,
        historyWakeups: CoreDataHistoryWakeups? = nil
    ) -> [any NSObjectProtocol] {
        let recheck: @Sendable (Notification) -> Void = { _ in
            scheduleAccountCheck(privateURL: privateURL, results: results, historyWakeups: historyWakeups)
        }
        let accountObserver = NotificationCenter.default.addObserver(
            forName: accountStatusChangedNotification, object: nil, queue: nil, using: recheck
        )
        let identityObserver = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange, object: nil, queue: nil, using: recheck
        )
        return [accountObserver, identityObserver]
    }

    private static func detachStores(from container: NSPersistentContainer) throws {
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            try coordinator.remove(store)
        }
    }

    #if DEBUG
    static func developmentSchemaFingerprint() throws -> String {
        let hashes = try loadModel().entityVersionHashesByName
        let signature = hashes.keys.sorted().map { name in
            name + ":" + (hashes[name]?.base64EncodedString() ?? "")
        }.joined(separator: "|")
        return Data(SHA256.hash(data: Data((cloudKitContainerIdentifier + "|" +
            HerdRecordTransport.recordType + "|payload:Bytes|" + signature).utf8))).base64EncodedString()
    }

    /// The new transport has one explicit record type. Dry-run validates
    /// the current model mapping and account without writing server data.
    /// Only a deliberate signed development command creates a schema probe.
    static func runDevelopmentSchemaValidation(initialize: Bool) async throws {
        #if YAHERD_ICLOUD_DEVELOPMENT
        let model = try loadModel()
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
        NSLog("yaHerd CloudKit schema: %@, payload (Bytes)", HerdRecordTransport.recordType)
        guard initialize else { return }
        let database = cloud.privateCloudDatabase
        let zoneID = CKRecordZone.ID(zoneName: "yaHerd.SchemaProbe." + UUID().uuidString)
        let record = CKRecord(recordType: HerdRecordTransport.recordType,
                              recordID: CKRecord.ID(recordName: "schema-probe", zoneID: zoneID))
        record["payload"] = Data("yaHerd development schema probe".utf8) as NSData
        guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
        _ = try await database.save(CKRecordZone(zoneID: zoneID))
        do {
            guard try await cloud.userRecordID() == account else { throw CloudKitStoreAccessError.differentAccount }
            _ = try await database.save(record)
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
        let model = try loadModel()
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
        guard !isRetiring, accessMode == .readWrite, importResults == nil,
              !(container is NSPersistentCloudKitContainer) else { throw HerdTransferError.unavailable }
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

    func ownedReplicationStoreIdentity() throws -> String {
        try replicationStoreIdentity(shared: false)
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

    /// Sharing uses the actual configured private store, not the filename or
    /// a UUID-only lookup. A joined share must never be recreated as owned.
    private func ownedSharingContainer(for rootID: NSManagedObjectID) throws -> NSPersistentCloudKitContainer {
        guard accessMode == .readWrite else {
            throw CoreDataHerdSharingError.readOnly
        }
        guard importResults != nil,
              let mirrored = container as? NSPersistentCloudKitContainer else {
            throw CoreDataHerdSharingError.notConfigured
        }
        guard !herdImportState.blocksHerdAccess else {
            throw HerdRepositoryError.accountUnavailable
        }
        guard let privateURL = storeURL else {
            throw CoreDataHerdSharingError.notOwned
        }
        try Self.validateOwnedShareRoot(rootID, privateURL: privateURL, in: mirrored)
        return mirrored
    }

    private static func validateOwnedShareRoot(
        _ rootID: NSManagedObjectID,
        privateURL: URL,
        in mirrored: NSPersistentCloudKitContainer
    ) throws {
        guard let store = rootID.persistentStore,
              !rootID.isTemporaryID,
              store.url == privateURL,
              mirrored.persistentStoreCoordinator.persistentStores.contains(where: { $0 === store }),
              mirrored.persistentStoreDescriptions.contains(where: {
                  $0.url == privateURL && $0.cloudKitContainerOptions?.databaseScope == .private
              }) else {
            throw CoreDataHerdSharingError.notOwned
        }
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
        guard let mirrored = container as? NSPersistentCloudKitContainer,
              importResults != nil, !herdImportState.blocksHerdAccess else {
            return .unavailable
        }
        guard let store = rootID.persistentStore,
              mirrored.persistentStoreCoordinator.persistentStores.contains(where: { $0 === store }),
              let description = mirrored.persistentStoreDescriptions.first(where: { $0.url == store.url }),
              let options = description.cloudKitContainerOptions,
              options.containerIdentifier == Self.cloudKitContainerIdentifier,
              options.databaseScope == .private || options.databaseScope == .shared,
              objectIDs.contains(rootID),
              objectIDs.allSatisfy({ !$0.isTemporaryID && $0.persistentStore === store }) else {
            return .inconsistent
        }
        let shares = try mirrored.fetchShares(matching: objectIDs)
        guard let share = shares[rootID] else {
            if !shares.isEmpty { return .inconsistent }
            return options.databaseScope == .private ? .complete : .waitingForMembership(objectIDs.count)
        }
        guard let participant = share.currentUserParticipant,
              participant.acceptanceStatus == .accepted,
              (options.databaseScope == .private
                ? participant.role == .owner
                : participant.role == .privateUser && share.publicPermission == .none) else {
            return .unavailable
        }
        guard shares.values.allSatisfy({ $0.recordID == share.recordID }) else {
            return .inconsistent
        }
        let records = mirrored.recordIDs(for: objectIDs)
        let missing = objectIDs.filter {
            shares[$0] == nil || records[$0]?.zoneID != share.recordID.zoneID
        }.count
        return missing == 0 ? .complete : .waitingForMembership(missing)
    }

    /// Only permanent object IDs cross the context/mutex boundary.
    func inspectOwnedShare(rootID: NSManagedObjectID, objectIDs: [NSManagedObjectID]) throws -> HerdShareDiscovery {
        let mirrored = try ownedSharingContainer(for: rootID)
        return try Self.inspectShare(rootID: rootID, ids: objectIDs, in: mirrored).discovery
    }

    private static func inspectShare(
        rootID: NSManagedObjectID,
        ids: [NSManagedObjectID],
        in mirrored: NSPersistentCloudKitContainer
    ) throws -> (discovery: HerdShareDiscovery, share: CKShare?) {
        let shares = try mirrored.fetchShares(matching: ids)
        let rootShare = shares[rootID]
        // Refuse to adopt a child from any other share, including a share
        // for which the root has no locally known association.
        guard shares.values.allSatisfy({ $0.recordID == rootShare?.recordID }) else {
            throw CoreDataHerdSharingError.conflictingMembership
        }
        guard let rootShare else {
            return (.unshared, nil)
        }
        guard rootShare.currentUserParticipant?.role == .owner,
              rootShare.currentUserParticipant?.acceptanceStatus == .accepted else {
            throw CoreDataHerdSharingError.notOwned
        }
        // A cache association alone is not proof of zone placement. Inspect
        // each locally known CloudKit record ID, including recently added
        // descendants. Missing/still-moving records remain incomplete.
        let recordIDs = mirrored.recordIDs(for: ids)
        let missing = ids.filter {
            shares[$0] == nil || recordIDs[$0]?.zoneID != rootShare.recordID.zoneID
        }.count
        return (.existing(membership: missing == 0 ? .complete : .incomplete(missingCount: missing)), rootShare)
    }

    /// Native sharing migrates the connected graph to one share zone. New
    /// children maintain a direct Herd relationship and Core Data assigns
    /// their zone through its mirroring delegate. Reinspect membership when
    /// preparing a share again; never create a second share for that root.
    func prepareOwnedShare(
        herdID: UUID,
        rootIdentity: URL,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) throws {
        guard importResults?.accountVerificationDeferred != true else {
            throw CoreDataHerdSharingError.sharingNetworkUnavailable
        }
        // Create and use the context inside the persistence boundary. No
        // queue-confined managed objects are imported into the mutex region.
        guard !isRetiring, !herdImportState.blocksHerdAccess else {
            throw HerdRepositoryError.accountUnavailable
        }
        guard let importResults,
              let mirrored = container as? NSPersistentCloudKitContainer else {
            throw CoreDataHerdSharingError.notConfigured
        }
        guard accessMode == .readWrite else {
            throw CoreDataHerdSharingError.readOnly
        }
        guard let privateURL = storeURL else {
            throw CoreDataHerdSharingError.notOwned
        }
        let context = mirrored.newBackgroundContext()
        try context.performAndWait {
            context.userInfo[CoreDataLookup.expectedHerdRootKey] = rootIdentity
            let lookup = CoreDataLookup()
            guard let root = try lookup.herd(id: herdID, in: context) else {
                throw HerdRepositoryError.missingHerd
            }
            _ = try root.toSummary()
            try Self.validateOwnedShareRoot(root.objectID, privateURL: privateURL, in: mirrored)
            guard !importResults.importState(for: mirrored.persistentStoreCoordinator.persistentStores.map(\.identifier)).blocksHerdAccess else {
                throw HerdRepositoryError.accountUnavailable
            }
            let objects = try lookup.objectsForSharing(root: root, in: context)
            let existing = try Self.inspectShare(rootID: root.objectID, ids: objects.map(\.objectID), in: mirrored)
            if case .existing = existing.discovery {
                // An incomplete cache can reflect unsent children. Do not force
                // a zone move or recreate a share while mirroring catches up.
                completion(.success(()))
                return
            }
            // A missing cached share during initial or failed import is not
            // enough evidence that the Herd has never been shared on another
            // device. Do not create until the private-store import has completed.
            guard let store = root.objectID.persistentStore else {
                throw CoreDataHerdSharingError.notOwned
            }
            let identifier: String? = store.identifier
            guard let identifier,
                  let activity = importResults.activity(for: [identifier])[identifier],
                  activity.setup?.state == .complete,
                  activity.importing?.state == .complete else {
                throw CoreDataHerdSharingError.awaitingPrivateImport
            }
            guard !importResults.importState(for: mirrored.persistentStoreCoordinator.persistentStores.map(\.identifier)).blocksHerdAccess else {
                throw HerdRepositoryError.accountUnavailable
            }
            guard !importResults.accountVerificationDeferred else {
                throw CoreDataHerdSharingError.sharingNetworkUnavailable
            }
            let expectedIDs = Set(objects.map(\.objectID))
            // A nil share creates a zone without invited participants.
            // The presentation adapter requires invitation-only permission before opening it.
            mirrored.share(objects, to: nil) { ids, share, _, error in
                if let error {
                    let failure = error as NSError
                    ReliabilityLog.persistence.error(
                        "operation=herd-share-create domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
                    )
                    completion(.failure(CoreDataHerdSharingError.operationFailed))
                } else if let ids, share != nil, expectedIDs.isSubset(of: ids) {
                    completion(.success(()))
                } else {
                    // Do not purge or create again: a share may already exist.
                    completion(.failure(CoreDataHerdSharingError.incompleteMembership))
                }
            }
        }
    }

    /// Accept only into the loaded, configured shared database. The native
    /// operation, not a locally constructed Herd, establishes membership.
    func acceptHerdInvitation(
        _ invitation: HerdInvitation,
        completion: @escaping @Sendable (Result<Void, HerdInvitationError>) -> Void
    ) throws {
        guard accessMode == .readWrite, importResults != nil,
              let mirrored = container as? NSPersistentCloudKitContainer,
              let privateURL = storeURL else { throw HerdInvitationError.unavailable }
        guard !herdImportState.blocksHerdAccess,
              importResults?.accountVerificationDeferred != true else { throw HerdInvitationError.accountUnavailable }
        let sharedURL = privateURL.deletingLastPathComponent().appendingPathComponent(Self.sharedStoreFileName)
        guard let description = mirrored.persistentStoreDescriptions.first(where: {
            $0.url == sharedURL && $0.cloudKitContainerOptions?.databaseScope == .shared &&
            $0.cloudKitContainerOptions?.containerIdentifier == Self.cloudKitContainerIdentifier
        }), let url = description.url,
        let store = mirrored.persistentStoreCoordinator.persistentStores.first(where: { $0.url == url }) else {
            throw HerdInvitationError.unavailable
        }
        let metadata = invitation.metadata
        guard metadata.containerIdentifier == Self.cloudKitContainerIdentifier,
              metadata.share.publicPermission == .none,
              metadata.participantRole == .privateUser,
              metadata.participantPermission == .readWrite else { throw HerdInvitationError.invalid }
        // Repeated deliveries use the same native share identity. A previously
        // accepted, locally registered share need not be accepted again.
        let cached = try mirrored.fetchShares(in: store)
        let wasDeparted = Self.departureLock.withLock { _ in
            Self.departedRoots().values.contains(invitation.identity)
        }
        if !wasDeparted, metadata.participantStatus == .accepted,
           cached.contains(where: {
               $0.recordID == metadata.share.recordID &&
               $0.publicPermission == .none &&
               $0.currentUserParticipant?.acceptanceStatus == .accepted &&
               $0.currentUserParticipant?.role == .privateUser &&
               $0.currentUserParticipant?.permission == .readWrite
           }) {
            completion(.success(()))
            return
        }
        guard metadata.participantStatus != .removed else { throw HerdInvitationError.invalid }
        mirrored.acceptShareInvitations(from: [metadata], into: store) { accepted, error in
            if let error {
                let failure = error as NSError
                ReliabilityLog.persistence.error(
                    "operation=herd-invitation-accept domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
                )
                completion(.failure(HerdInvitationError.classify(error)))
            } else if accepted?.contains(where: { $0.share.recordID == metadata.share.recordID }) == true {
                Self.clearDeparture(for: invitation.identity)
                completion(.success(()))
            } else {
                completion(.failure(.failed))
            }
        }
    }

    /// Match only actual shared Herd roots from a successful inventory read.
    func importedInvitationRoots(
        identities: Set<String>, roots: [URL]
    ) throws -> Set<String> {
        guard let mirrored = container as? NSPersistentCloudKitContainer,
              importResults != nil, !herdImportState.blocksHerdAccess else {
            throw HerdInvitationError.accountUnavailable
        }
        let coordinator = mirrored.persistentStoreCoordinator
        let ids = roots.compactMap { coordinator.managedObjectID(forURIRepresentation: $0) }
        let shares = try mirrored.fetchShares(matching: ids)
        return Set(shares.compactMap { id, share in
            guard let store = id.persistentStore,
                  mirrored.persistentStoreDescriptions.contains(where: {
                      $0.url == store.url && $0.cloudKitContainerOptions?.databaseScope == .shared
                  }),
                  share.publicPermission == .none,
                  share.currentUserParticipant?.acceptanceStatus == .accepted,
                  share.currentUserParticipant?.role == .privateUser else { return nil }
            let identity = HerdInvitation.identity(container: Self.cloudKitContainerIdentifier, record: share.recordID)
            return identities.contains(identity) ? identity : nil
        })
    }

    /// Leaving a joined share removes only the current participant's access
    /// in the shared database. Never delete the owner's private zone.
    func leaveJoinedHerd(
        rootIdentity: URL,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) throws {
        guard importResults?.accountVerificationDeferred != true else {
            throw CoreDataHerdSharingError.sharingNetworkUnavailable
        }
        guard accessMode == .readWrite, importResults != nil,
              let mirrored = container as? NSPersistentCloudKitContainer,
              !herdImportState.blocksHerdAccess,
              let id = mirrored.persistentStoreCoordinator.managedObjectID(forURIRepresentation: rootIdentity),
              let store = id.persistentStore,
              mirrored.persistentStoreDescriptions.contains(where: {
                  $0.url == store.url &&
                  $0.cloudKitContainerOptions?.databaseScope == .shared &&
                  $0.cloudKitContainerOptions?.containerIdentifier == Self.cloudKitContainerIdentifier
              }),
              let share = try mirrored.fetchShares(matching: [id])[id],
              let participant = share.currentUserParticipant,
              participant.role != .owner,
              participant.acceptanceStatus == .accepted else {
            throw HerdInvitationError.invalid
        }
        let shareIdentity = HerdInvitation.identity(container: Self.cloudKitContainerIdentifier, record: share.recordID)
        let database = CKContainer(identifier: Self.cloudKitContainerIdentifier).sharedCloudDatabase
        database.delete(withRecordID: share.recordID) { _, error in
            if let error {
                let failure = error as NSError
                ReliabilityLog.persistence.error(
                    "operation=herd-leave domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
                )
                completion(.failure(HerdInvitationError.classify(error)))
            } else {
                // Record the successful departure before any inventory refresh
                // can expose the cached root, including after a process restart.
                Self.rememberDeparture(root: rootIdentity, shareIdentity: shareIdentity)
                completion(.success(()))
            }
        }
    }

    /// Withdraw every guest's access without deleting the owner's share zone.
    /// Keeping the private zone and its object identities intact is intentional.
    /// Fetch the current server roster for each operation. Never present an
    /// anonymous invitation or grant administrator privileges. The owner
    /// may remove participants without deleting the underlying share zone.
    func manageOwnedSharing(
        rootIdentity: URL,
        action: HerdSharingAction,
        completion: @escaping @Sendable (Result<HerdSharingRoster, Error>) -> Void
    ) throws {
        guard let id = container.persistentStoreCoordinator.managedObjectID(forURIRepresentation: rootIdentity),
              id.entity.name == CDHerd.coreDataEntityName,
              let store = id.persistentStore else { throw HerdRepositoryError.missingHerd }
        let mirrored = try ownedSharingContainer(for: id)
        guard let importResults else { throw CoreDataHerdSharingError.notConfigured }
        guard !importResults.accountVerificationDeferred else {
            throw CoreDataHerdSharingError.sharingNetworkUnavailable
        }
        guard let share = try mirrored.fetchShares(matching: [id])[id] else {
            if case .load = action {
                // The cached absence of a share is conclusive only after the
                // private store's initial import. Do not claim an empty roster
                // while an existing share may still be arriving.
                guard let identifier = store.identifier,
                      let activity = importResults.activity(for: [identifier])[identifier],
                      activity.setup?.state == .complete,
                      activity.importing?.state == .complete else {
                    throw CoreDataHerdSharingError.awaitingPrivateImport
                }
                completion(.success(.empty))
                return
            }
            throw CoreDataHerdSharingError.incompleteMembership
        }
        guard share.currentUserParticipant?.role == .owner,
              share.currentUserParticipant?.acceptanceStatus == .accepted else {
            throw CoreDataHerdSharingError.notOwned
        }
        let cloud = CKContainer(identifier: Self.cloudKitContainerIdentifier)
        let database = cloud.privateCloudDatabase
        let isAuthorized: @Sendable () -> Bool = {
            !importResults.accountVerificationDeferred &&
                !importResults.importState(for: mirrored.persistentStoreCoordinator.persistentStores.map(\.identifier)).blocksHerdAccess &&
                mirrored.persistentStoreCoordinator.persistentStores.contains(where: { $0 === store })
        }
        let fail: @Sendable (Error) -> Void = { error in
            let failure = error as NSError
            ReliabilityLog.persistence.error(
                "operation=owner-sharing domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
            )
            if failure.domain == CKError.errorDomain,
               let code = CKError.Code(rawValue: failure.code) {
                switch code {
                case .notAuthenticated:
                    completion(.failure(HerdRepositoryError.accountUnavailable))
                case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
                    completion(.failure(CoreDataHerdSharingError.sharingNetworkUnavailable))
                case .permissionFailure:
                    completion(.failure(CoreDataHerdSharingError.sharingPermissionDenied))
                case .serverRecordChanged:
                    completion(.failure(CoreDataHerdSharingError.sharingConflict))
                default:
                    completion(.failure(CoreDataHerdSharingError.operationFailed))
                }
            } else {
                completion(.failure(CoreDataHerdSharingError.operationFailed))
            }
        }
        let fetchAndApply: @Sendable (CKShare.Participant?) -> Void = { recipient in
            guard isAuthorized() else {
                completion(.failure(HerdRepositoryError.accountUnavailable))
                return
            }
            database.fetch(withRecordID: share.recordID) { record, error in
                if let error { fail(error); return }
                guard isAuthorized(), let current = record as? CKShare,
                      let owner = current.currentUserParticipant,
                      owner.role == .owner, owner.acceptanceStatus == .accepted else {
                    completion(.failure(CoreDataHerdSharingError.notOwned))
                    return
                }
                // A public share needs explicit owner remediation, not an
                // implicit permission change while reading or inviting.
                guard current.publicPermission == .none else {
                    completion(.failure(CoreDataHerdSharingError.publicShareUnsupported))
                    return
                }
                let guests = current.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }
                switch action {
                case .load:
                    completion(.success(Self.ownerRoster(current)))
                    return
                case .invite:
                    guard let recipient, !recipient.isEqual(owner),
                          Self.hasNamedSharingIdentity(recipient) else {
                        completion(.failure(CoreDataHerdSharingError.invalidRecipient))
                        return
                    }
                    guard !guests.contains(where: Self.hasUnsafeSharingRole) else {
                        completion(.failure(CoreDataHerdSharingError.unsafeParticipant))
                        return
                    }
                    recipient.role = .privateUser
                    recipient.permission = .readWrite
                    // Reinviting the same identity is idempotent.
                    current.addParticipant(recipient)
                case .remove(let participantID):
                    guard let guest = guests.first(where: { $0.participantID == participantID }) else {
                        completion(.success(Self.ownerRoster(current)))
                        return
                    }
                    current.removeParticipant(guest)
                case .removeAll:
                    for guest in guests { current.removeParticipant(guest) }
                }
                guard isAuthorized() else {
                    completion(.failure(HerdRepositoryError.accountUnavailable))
                    return
                }
                // Core Data owns the mirrored share cache and exports updates.
                // Wait for the export before exposing an invitation URL.
                mirrored.persistUpdatedShare(current, in: store) { _, error in
                    if let error { fail(error); return }
                    guard isAuthorized() else {
                        completion(.failure(HerdRepositoryError.accountUnavailable))
                        return
                    }
                    database.fetch(withRecordID: current.recordID) { record, error in
                        if let error { fail(error); return }
                        guard isAuthorized(), let saved = record as? CKShare,
                              saved.publicPermission == .none,
                              saved.currentUserParticipant?.role == .owner,
                              saved.currentUserParticipant?.acceptanceStatus == .accepted else {
                            completion(.failure(CoreDataHerdSharingError.notOwned))
                            return
                        }
                        completion(.success(Self.ownerRoster(saved)))
                    }
                }
            }
        }
        if case .invite(let email) = action {
            cloud.fetchShareParticipant(withEmailAddress: email) { participant, error in
                if let error { fail(error); return }
                guard let participant else {
                    completion(.failure(CoreDataHerdSharingError.invalidRecipient))
                    return
                }
                fetchAndApply(participant)
            }
        } else {
            fetchAndApply(nil)
        }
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
        if importResults == nil {
            guard stores.count == 1, let store = stores.first else {
                throw CoreDataPersistenceError.unscopedMultiStoreWrite
            }
            return store
        }
        guard let mirrored = container as? NSPersistentCloudKitContainer,
              let storeURL,
              let store = stores.first(where: { $0.url == storeURL }),
              mirrored.persistentStoreDescriptions.contains(where: {
                  $0.url == storeURL &&
                  $0.cloudKitContainerOptions?.databaseScope == .private &&
                  $0.cloudKitContainerOptions?.containerIdentifier == Self.cloudKitContainerIdentifier
              }), mirrored.canModifyManagedObjects(in: store) else {
            throw CoreDataPersistenceError.herdWriteNotAuthorized(.unavailable)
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
            guard let rootIdentity, !Self.isDeparted(rootIdentity),
                  let rootID = coordinator.managedObjectID(forURIRepresentation: rootIdentity),
                  rootID.entity.name == CDHerd.coreDataEntityName,
                  let store = rootID.persistentStore,
                  store.identifier == replicationAccess.ownedStoreID ||
                    (store.identifier == replicationAccess.sharedStoreID && replicationAccess.canRead(rootIdentity)) else {
                throw HerdRepositoryError.missingHerd
            }
            return
        }
        guard importResults != nil else { return }
        let coordinator = container.persistentStoreCoordinator
        guard let rootIdentity, !Self.isDeparted(rootIdentity),
              let rootID = coordinator.managedObjectID(forURIRepresentation: rootIdentity),
              rootID.entity.name == CDHerd.coreDataEntityName,
              let store = rootID.persistentStore,
              coordinator.persistentStores.contains(where: { $0 === store }),
              let options = container.persistentStoreDescriptions.first(where: { $0.url == store.url })?.cloudKitContainerOptions,
              options.containerIdentifier == Self.cloudKitContainerIdentifier else {
            throw HerdRepositoryError.missingHerd
        }
        switch options.databaseScope {
        case .private:
            break
        case .shared:
            let access = sharingMetadata(for: [rootID])[rootID]?.access
            guard access == .readOnly || access == .readWrite else {
                throw HerdRepositoryError.missingHerd
            }
        default:
            throw HerdRepositoryError.missingHerd
        }
        guard !herdImportState.blocksHerdAccess else {
            throw HerdRepositoryError.accountUnavailable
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
        if Self.isDeparted(rootID.uriRepresentation()) { return .denied(.revoked) }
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
        guard let mirrored = container as? NSPersistentCloudKitContainer, importResults != nil else {
            guard container.persistentStoreCoordinator.persistentStores.count == 1 else { return .denied() }
            return HerdAuthorization(role: .owner, canInsert: true, canUpdate: true, canDelete: true)
        }
        guard let description = mirrored.persistentStoreDescriptions.first(where: { $0.url == store.url }),
              let options = description.cloudKitContainerOptions,
              options.containerIdentifier == Self.cloudKitContainerIdentifier else { return .denied() }
        let role: HerdAuthorization.Role
        switch options.databaseScope {
        case .private:
            role = .owner
        case .shared:
            guard let share = try? mirrored.fetchShares(matching: [rootID])[rootID],
                  let participant = share.currentUserParticipant else { return .denied() }
            if participant.acceptanceStatus == .removed { return .denied(.revoked) }
            guard share.publicPermission == .none,
                  participant.acceptanceStatus == .accepted, participant.role == .privateUser else { return .denied() }
            guard participant.permission == .readWrite else { return .denied() }
            role = .participant
            // Both callers verify the child's Herd relationship and store
            // before entering this adapter. A locally saved child may not yet
            // have a CloudKit record or share association, including after
            // relaunch while offline. A failed lookup is not that condition.
            do {
                let recordShare = try mirrored.fetchShares(matching: [recordID])[recordID]
                let recordZone = mirrored.recordIDs(for: [recordID])[recordID]?.zoneID
                if let recordShare, recordShare.recordID != share.recordID {
                    return .denied()
                }
                if let recordZone, recordZone != share.recordID.zoneID {
                    return .denied()
                }
                if recordShare == nil {
                    guard recordID != rootID, recordZone == nil else { return .denied() }
                    // No cloud identity exists yet. Inherit the verified
                    // root's cached write authorization for this local child.
                    // Once a cloud identity exists, require its own metadata
                    // and native capabilities instead of using this fallback.
                    let canWrite = mirrored.canModifyManagedObjects(in: store) &&
                        mirrored.canUpdateRecord(forManagedObjectWith: rootID)
                    return HerdAuthorization(
                        role: role, canInsert: canWrite, canUpdate: canWrite, canDelete: canWrite
                    )
                }
            } catch {
                return .denied()
            }
        default: return .denied()
        }
        return HerdAuthorization(
            role: role,
            canInsert: mirrored.canModifyManagedObjects(in: store) && mirrored.canUpdateRecord(forManagedObjectWith: rootID),
            canUpdate: mirrored.canUpdateRecord(forManagedObjectWith: recordID),
            canDelete: mirrored.canDeleteRecord(forManagedObjectWith: recordID)
        )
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
        guard importResults != nil,
              let mirrored = container as? NSPersistentCloudKitContainer else {
            return Dictionary(uniqueKeysWithValues: objectIDs.map { ($0, .notConfigured) })
        }
        guard !herdImportState.blocksHerdAccess else {
            return Dictionary(uniqueKeysWithValues: objectIDs.map { ($0, .unavailable) })
        }

        // Read each store independently so a failed shared-store metadata
        // lookup cannot hide successfully loaded owned-share information.
        let groups = Dictionary(grouping: objectIDs, by: { $0.persistentStore })
        var metadata: [NSManagedObjectID: HerdSharingMetadata] = [:]
        for (store, ids) in groups {
            guard store != nil else {
                for id in ids { metadata[id] = .unavailable }
                continue
            }
            do {
                let shares = try mirrored.fetchShares(matching: ids)
                for id in ids {
                    if Self.isDeparted(id.uriRepresentation()) {
                        metadata[id] = .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil)
                    } else {
                        metadata[id] = shares[id].map(Self.sharingMetadata(for:)) ?? .noCachedShare
                    }
                }
            } catch {
                let failure = error as NSError
                ReliabilityLog.persistence.error(
                    "operation=share-metadata-read domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)"
                )
                for id in ids {
                    metadata[id] = Self.isDeparted(id.uriRepresentation())
                        ? .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil)
                        : .unavailable
                }
            }
        }
        return metadata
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

    private static func loadModel() throws -> NSManagedObjectModel {
        let bundle = Bundle(for: CDHerd.self)
        let url = bundle.url(forResource: modelName, withExtension: "momd")
            ?? bundle.url(forResource: modelName, withExtension: "mom")

        guard let url, let model = NSManagedObjectModel(contentsOf: url) else {
            throw CoreDataPersistenceError.modelNotFound(name: modelName)
        }
        return model
    }
}

/// Native transfer observations in development and production. Never log
/// account identifiers, record contents, invitations, or error payloads.
enum CloudKitTransferLog {
    static func operationName(
        for type: NSPersistentCloudKitContainer.EventType
    ) -> String {
        switch type {
        case .setup: "setup"
        case .export: "upload"
        case .import: "download"
        @unknown default: "unknown"
        }
    }

    static func status(endDate: Date?, succeeded: Bool) -> String {
        guard endDate != nil else { return "started" }
        return succeeded ? "succeeded" : "failed"
    }

    static func record(_ event: NSPersistentCloudKitContainer.Event) {
        let action = operationName(for: event.type)
        let state = status(endDate: event.endDate, succeeded: event.succeeded)
        let store = event.storeIdentifier
        let eventID = event.identifier.uuidString
        let elapsed = event.endDate.map {
            String(format: "%.1f", max(0, $0.timeIntervalSince(event.startDate)))
        } ?? "pending"

        if event.endDate != nil, !event.succeeded {
            let failure = event.error as NSError?
            let domain = failure?.domain ?? "unknown"
            let code = failure?.code ?? 0
            ReliabilityLog.persistence.error(
                "icloud_transfer action=\(action, privacy: .public) state=failed duration_seconds=\(elapsed, privacy: .public) store=\(store, privacy: .private) event=\(eventID, privacy: .private) error_domain=\(domain, privacy: .public) error_code=\(code)"
            )
            #if DEBUG
            NSLog("yaHerd iCloud %@ failed (error %@/%ld)", action, domain, code)
            #endif
        } else {
            ReliabilityLog.persistence.notice(
                "icloud_transfer action=\(action, privacy: .public) state=\(state, privacy: .public) duration_seconds=\(elapsed, privacy: .public) store=\(store, privacy: .private) event=\(eventID, privacy: .private)"
            )
            #if DEBUG
            NSLog("yaHerd iCloud %@ %@", action, state)
            #endif
        }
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

/// Cloud identity belongs to a transfer session, never to the owned database.
/// The adapter is scoped to an existing verified account and environment.
struct HerdTransferScope: Codable, Equatable, Sendable {
    let accountDigest: Data
    let environment: String
    let storeIdentity: String
    let shared: Bool
}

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

    init?(zoneID: CKRecordZone.ID) {
        guard zoneID.zoneName.hasPrefix(Self.prefix),
              let herdID = UUID(uuidString: String(zoneID.zoneName.dropFirst(Self.prefix.count))),
              !zoneID.ownerName.isEmpty else { return nil }
        self.init(herdID: herdID, owner: zoneID.ownerName)
    }
}

/// A tombstone is saved as a record rather than a blind CloudKit deletion.
/// It retains the change tag so an offline delete cannot erase a competing edit.
private struct HerdTransferValue: Codable, Equatable, Sendable {
    let identity: HerdRecordIdentity
    let record: HerdRecord?

    var recordName: String { identity.entity + "." + identity.id.uuidString }
}

private struct HerdTransferVersion: Codable, Equatable, Sendable {
    let value: HerdTransferValue
    let systemFields: Data
    let changeTag: String
}

private struct HerdTransferPending: Codable, Equatable, Sendable {
    let value: HerdTransferValue
    /// The exact remote version against which the application reconciled.
    let expectedChangeTag: String?
}

private struct HerdTransferZoneState: Codable, Equatable, Sendable {
    var remote: [String: HerdTransferVersion] = [:]
    var pending: [String: HerdTransferPending] = [:]
    var acknowledged: HerdRecordGraph?
    var queuedGraph: HerdRecordGraph?
    // Confirmed values of an unfinished first publication, including
    // tombstones. Preserve evidence across local edits and lost send replies.
    var initialPublicationBase: [String: HerdTransferValue] = [:]
    var removed = false
    var fetched = false
    var mayCreate = false
    var blocked = false
    // Durable until a fresh engine has completed and validated the whole zone.
    var refreshRequired: Bool?
    var failure: String?
}

private struct HerdTransferState: Codable, Sendable {
    let scope: HerdTransferScope
    var engine: CKSyncEngine.State.Serialization?
    var zones: [HerdTransferZone: HerdTransferZoneState] = [:]
}

/// Values exposed to the local reconciliation transaction. Missing graphs
/// are explicitly distinguished from complete remote graphs or lost access.
struct HerdTransferSnapshot: Sendable {
    let zone: HerdTransferZone
    let acknowledged: HerdRecordGraph?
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

    var errorDescription: String? {
        switch self {
        case .unavailable: "iCloud synchronization is not authorized."
        case .invalidState: "The synchronization state could not be verified. Local records were retained."
        case .staleVersion: "iCloud records changed during reconciliation. Retry synchronization."
        case .remoteRemoved: "The remote Herd is no longer available. Local records were retained."
        case .incompleteRemoteGraph: "The remote Herd has not finished downloading."
        case .oversizedRecord: "A record exceeds the supported iCloud transfer size."
        }
    }
}

/// Apple's sync engine handles scheduling primitives, change tokens and
/// retries. This actor owns durable application-level state, scoped to one
/// account, store and database. It never deletes or opens the local database.
/// The caller may reconcile/apply only complete graphs, then acknowledge
/// the exact remote revision before queuing outgoing work.
actor HerdRecordTransport: CKSyncEngineDelegate {
    fileprivate static let recordType = "YaHerdRecordV1"
    private static let maxPayloadBytes = 750_000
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
    private(set) var olderCloudFormatPresent = false
    private let accountInvalidated: @Sendable () -> Void

    init(
        storeURL: URL, storeIdentity: String, authorization: CloudMirroringAuthorization,
        shared: Bool, accountInvalidated: @escaping @Sendable () -> Void = {}
    ) throws {
        self.accountInvalidated = accountInvalidated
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
        try await verifyAccount()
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

    private func verifyAccount() async throws {
        guard !stopped, !storageFailure else { throw HerdTransferError.unavailable }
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
        guard !stopped, !storageFailure else { throw HerdTransferError.unavailable }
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
        var candidate = state
        var entry = candidate.zones[zone] ?? HerdTransferZoneState()
        try update(&entry)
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
        let pending = try Self.pendingChanges(for: records, against: entry.remote)
        try updateZone(zone) {
            $0.initialPublicationBase = entry.remote.mapValues(\.value)
            $0.pending = pending
            $0.queuedGraph = local
            $0.failure = nil
        }
        return true
    }

    func suspend(_ zone: HerdTransferZone, reason: String) throws {
        guard !processing, !stopped, !storageFailure else { throw HerdTransferError.unavailable }
        try updateZone(zone) { $0.failure = reason }
    }

    func outstandingZones() -> Set<HerdTransferZone> {
        Set(state.zones.compactMap { zone, entry in
            !entry.pending.isEmpty || entry.failure != nil || entry.removed || !entry.fetched || entry.refreshRequired == true ? zone : nil
        })
    }

    func snapshot(for zone: HerdTransferZone) throws -> HerdTransferSnapshot {
        guard !stopped, !storageFailure,
              let entry = state.zones[zone] else { throw HerdTransferError.unavailable }
        guard entry.refreshRequired != true else { throw HerdTransferError.incompleteRemoteGraph }
        let records = entry.remote.values.compactMap { $0.value.record }
        let graph: HerdRecordGraph?
        if records.isEmpty {
            graph = nil
        } else {
            let candidate = HerdRecordGraph.canonical(herdID: zone.herdID, records: records)
            // Partial downloads must never be treated as deletions or a new
            // empty Herd. They remain durable until all references resolve.
            _ = try candidate.indexedRecords()
            graph = candidate
        }
        return HerdTransferSnapshot(
            zone: zone, acknowledged: entry.acknowledged, remote: graph,
            revision: entry.remote.mapValues(\.changeTag), removed: entry.removed,
            fetched: entry.fetched, blocked: entry.blocked, failure: entry.failure
        )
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
            let pending = try Self.pendingChanges(for: records, against: entry.remote)
            entry.pending = pending
            entry.queuedGraph = pending.isEmpty ? nil : local
            if pending.isEmpty { entry.acknowledged = local }
            entry.failure = nil
        }
    }

    private static func pendingChanges(
        for records: [HerdRecordIdentity: HerdRecord],
        against previous: [String: HerdTransferVersion]
    ) throws -> [String: HerdTransferPending] {
        var pending: [String: HerdTransferPending] = [:]
        for record in records.values {
            let value = HerdTransferValue(identity: record.identity, record: record)
            if previous[value.recordName]?.value != value {
                guard try JSONEncoder().encode(value).count <= maxPayloadBytes else {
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

    /// Fetch then reconcile through the caller before any send. A successful
    /// complete fetch makes missing remote zones distinguishable from an
    /// interrupted fetch. Existing owned records remain untouched.
    func fetch() async throws {
        guard !processing else { throw HerdTransferError.unavailable }
        processing = true
        defer {
            processing = false
            refreshRecords = [:]
            completedRefreshes = []
        }
        if !needsFullRefresh {
            let engine = try await verifiedEngine()
            do {
                try await engine.fetchChanges()
            } catch {
                guard needsFullRefresh, (error as? CKError)?.code == .changeTokenExpired else { throw error }
            }
        }
        if needsFullRefresh {
            try await beginFullRefresh()
            let engine = try await verifiedEngine()
            try await engine.fetchChanges()
        }
        try await verifyAccount()
        // Only a successful per-zone completion establishes a fetched
        // existing zone. The explicit inventory below establishes absence
        // for a newly requested owned zone, never for a previously seen one.
        let database = scope.shared ? cloud.sharedCloudDatabase : cloud.privateCloudDatabase
        let remoteZones = try await database.allRecordZones()
        let available = Set(remoteZones.compactMap { HerdTransferZone(zoneID: $0.zoneID) })
        try await verifyAccount()
        olderCloudFormatPresent = remoteZones.contains {
            HerdTransferZone(zoneID: $0.zoneID) == nil &&
                $0.zoneID.zoneName.hasPrefix("com.apple.coredata.cloudkit")
        }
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
            candidate.zones[zone] = entry
        }
        for zone in completedRefreshes where available.contains(zone) {
            guard var entry = candidate.zones[zone], !entry.removed,
                  entry.refreshRequired == true, let records = refreshRecords[zone] else { continue }
            // yaHerd deletes through tombstones. A missing previously observed
            // record is evidence of physical deletion, not an ordinary edit.
            guard Set(entry.remote.keys).isSubset(of: Set(records.keys)) else {
                entry.blocked = true
                entry.refreshRequired = nil
                entry.failure = "A remote record was removed outside yaHerd."
                candidate.zones[zone] = entry
                continue
            }
            let live = records.values.compactMap { $0.value.record }
            let root = HerdRecordIdentity(entity: "Herd", id: zone.herdID)
            if live.contains(where: { $0.identity == root }) {
                let graph = HerdRecordGraph.canonical(herdID: zone.herdID, records: live)
                guard (try? graph.indexedRecords()) != nil else { continue }
            } else if !(records.isEmpty && !scope.shared && entry.mayCreate && entry.acknowledged == nil) {
                // Initial publication is root-last. Only durable evidence of
                // our own unfinished publication can authorize its resumption.
                let rootName = HerdTransferValue(identity: root, record: nil).recordName
                guard !scope.shared, entry.acknowledged == nil,
                      let queued = entry.queuedGraph, queued.herdID == zone.herdID,
                      let pendingRoot = entry.pending[rootName], pendingRoot.expectedChangeTag == nil,
                      let queuedRoot = (try? queued.indexedRecords())?[root],
                      pendingRoot.value.record == queuedRoot,
                      Set(entry.initialPublicationBase.keys).isSubset(of: Set(records.keys)),
                      records.allSatisfy({ name, version in
                          version.value == entry.initialPublicationBase[name] ||
                              version.value == entry.pending[name]?.value
                      }) else { continue }
            }
            entry.remote = records
            entry.fetched = true
            entry.blocked = false
            entry.refreshRequired = nil
            if !records.isEmpty { entry.mayCreate = false }
            entry.failure = nil
            // Keep the acknowledged ancestor, pending writes and publication
            // evidence. The normal reconciliation pass owns their advancement.
            candidate.zones[zone] = entry
        }
        try persist(candidate)
    }

    private var needsFullRefresh: Bool {
        state.zones.values.contains { !$0.removed && $0.refreshRequired == true }
    }

    private func beginFullRefresh() async throws {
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
        defer { processing = false }
        let engine = try await verifiedEngine()
        var zones: [CKSyncEngine.PendingDatabaseChange] = []
        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        for (zone, entry) in state.zones where entry.fetched && !entry.removed && !entry.blocked && entry.failure == nil {
            if let allowedZones, !allowedZones.contains(zone) { continue }
            if scope.shared && allowedZones == nil { continue }
            if !scope.shared, entry.mayCreate, entry.remote.isEmpty, !entry.pending.isEmpty {
                zones.append(.saveZone(CKRecordZone(zoneID: zone.zoneID)))
            }
            for (name, pending) in entry.pending
            where entry.remote[name]?.changeTag == pending.expectedChangeTag {
                changes.append(.saveRecord(CKRecord.ID(recordName: name, zoneID: zone.zoneID)))
            }
        }
        // The application ledger is authoritative. Stale serialized work
        // must not recreate zones or send edits excluded by reconciliation.
        engine.state.remove(pendingDatabaseChanges: engine.state.pendingDatabaseChanges)
        engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        engine.state.add(pendingDatabaseChanges: zones)
        engine.state.add(pendingRecordZoneChanges: changes)
        try await engine.sendChanges()
        try await verifyAccount()
        guard !storageFailure else { throw HerdTransferError.invalidState }
    }

    func isRemoved(_ zone: HerdTransferZone) -> Bool { state.zones[zone]?.removed == true }

    private var database: CKDatabase { scope.shared ? cloud.sharedCloudDatabase : cloud.privateCloudDatabase }

    private func shareID(for zone: HerdTransferZone) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
    }

    private func fetchShare(_ zone: HerdTransferZone) async throws -> CKShare? {
        try await verifyAccount()
        do {
            let record = try await database.record(for: shareID(for: zone))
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

    func leave(_ zone: HerdTransferZone) async throws {
        guard scope.shared, !processing, !stopped else { throw HerdInvitationError.unavailable }
        let permission = try await membership(zone)
        guard permission.access == .readOnly || permission.access == .readWrite else {
            throw HerdInvitationError.invalid
        }
        try await verifyAccount()
        _ = try await database.deleteRecord(withID: shareID(for: zone))
        try await verifyAccount()
        try markRemoved(zone)
    }

    func stop() async {
        stopped = true
        let previous = engine
        engine = nil
        await previous?.cancelOperations()
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine, !stopped, !storageFailure else { return }
        do {
            switch event {
            case .accountChange:
                // Never rebind or re-upload in response to an account event.
                // The runtime must create a new verified session if appropriate.
                stopped = true
                accountInvalidated()
                return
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
                if let zone = HerdTransferZone(zoneID: change.zoneID) {
                    completedRefreshes.remove(zone)
                    try updateZone(zone) { $0.fetched = false }
                }
            case .didFetchRecordZoneChanges(let change):
                if let zone = HerdTransferZone(zoneID: change.zoneID) {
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
                for modification in changes.modifications {
                    try acceptRemote(modification.record, isAcknowledgement: false)
                }
                for deletion in changes.deletions {
                    guard let zone = HerdTransferZone(zoneID: deletion.recordID.zoneID) else { continue }
                    // Physical record deletion is not an application tombstone.
                    // Refuse to infer the intent or resurrect missing data.
                    try updateZone(zone) {
                        $0.blocked = true
                        $0.refreshRequired = nil
                        $0.failure = "A remote record was removed outside yaHerd."
                    }
                }
            case .sentRecordZoneChanges(let changes):
                for saved in changes.savedRecords {
                    try acceptRemote(saved, isAcknowledgement: true)
                }
                for failure in changes.failedRecordSaves {
                    guard let zone = HerdTransferZone(zoneID: failure.record.recordID.zoneID) else { continue }
                    switch failure.error.code {
                    case .serverRecordChanged:
                        if let server = failure.error.serverRecord {
                            try acceptRemote(server, isAcknowledgement: false)
                        }
                        try updateZone(zone) { $0.failure = "Remote changes require reconciliation." }
                    case .zoneNotFound, .unknownItem, .permissionFailure:
                        try updateZone(zone) {
                            $0.blocked = true
                            $0.refreshRequired = nil
                            $0.failure = "The remote Herd or record is unavailable."
                        }
                    case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                         .notAuthenticated, .operationCancelled, .requestRateLimited:
                        break
                    default:
                        try updateZone(zone) { $0.failure = "A record could not synchronize." }
                    }
                }
            default:
                break
            }
        } catch {
            storageFailure = true
            ReliabilityLog.persistenceFailure("herd-record-transfer-state", error: error)
        }
    }

    private func markRemoved(_ zone: HerdTransferZone) throws {
        try updateZone(zone) {
            $0.removed = true
            $0.mayCreate = false
            $0.fetched = false
            $0.refreshRequired = nil
            $0.failure = "The remote Herd is no longer available."
        }
    }

    private func acceptRemote(_ record: CKRecord, isAcknowledgement: Bool) throws {
        guard let zone = HerdTransferZone(zoneID: record.recordID.zoneID),
              record.recordType == Self.recordType else { return }
        guard let payload = record["payload"] as? Data,
              payload.count <= Self.maxPayloadBytes,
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
        if state.zones[zone]?.refreshRequired == true {
            // Observing a remote record revokes creation authorization even
            // if the refresh is interrupted or the zone subsequently vanishes.
            if state.zones[zone]?.mayCreate == true {
                try updateZone(zone) { $0.mayCreate = false }
            }
            // Incomplete refreshes never replace the durable remote cache.
            // An expiration during an ordinary fetch has no staging buffer.
            if !isAcknowledgement, refreshRecords[zone] != nil {
                refreshRecords[zone]?[value.recordName] = version
            }
            return
        }
        try updateZone(zone) {
            guard !$0.removed else { throw HerdTransferError.remoteRemoved }
            $0.remote[value.recordName] = version
            $0.mayCreate = false
            if isAcknowledgement, $0.pending[value.recordName]?.value == value {
                if $0.acknowledged == nil, value.identity.entity != "Herd" {
                    $0.initialPublicationBase[value.recordName] = value
                }
                $0.pending.removeValue(forKey: value.recordName)
                // Once the full outgoing graph is acknowledged, retain its
                // exact remote baseline for later independent local edits.
                if $0.pending.isEmpty {
                    guard let sent = $0.queuedGraph else { throw HerdTransferError.invalidState }
                    _ = try sent.indexedRecords()
                    // Only the graph actually queued by the local transaction
                    // is acknowledged. Remote changes that arrived during a
                    // send must still be reconciled into the local database.
                    $0.acknowledged = sent
                    $0.queuedGraph = nil
                    $0.initialPublicationBase = [:]
                }
            }
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, !stopped, !storageFailure else { return nil }
        do { try await verifyAccount() }
        catch { return nil }
        // Root-last initial publication: a second device cannot mistake a
        // partially uploaded set of children for a ready Herd. Bound batches
        // keep individual requests under CloudKit's operation limits.
        let eligible = syncEngine.state.pendingRecordZoneChanges.compactMap { change -> CKRecord.ID? in
            guard context.options.scope.contains(change), case .saveRecord(let id) = change,
                  let zone = HerdTransferZone(zoneID: id.zoneID), let entry = state.zones[zone],
                  !entry.blocked, entry.failure == nil, !entry.removed,
                  let pending = entry.pending[id.recordName],
                  entry.remote[id.recordName]?.changeTag == pending.expectedChangeTag else { return nil }
            if pending.value.identity.entity == "Herd", entry.remote[id.recordName] == nil,
               entry.pending.count > 1 { return nil }
            return id
        }
        var records: [CKRecord] = []
        var bytes = 0
        for id in eligible.prefix(100) {
            guard let record = recordToSend(id), let payload = record["payload"] as? Data else { continue }
            if bytes + payload.count > 1_500_000 { break }
            bytes += payload.count
            records.append(record)
        }
        guard !records.isEmpty, !storageFailure else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(
            recordsToSave: records, recordIDsToDelete: [], atomicByZone: true
        )
    }

    private func recordToSend(_ id: CKRecord.ID) -> CKRecord? {
        guard !stopped, !storageFailure,
              let zone = HerdTransferZone(zoneID: id.zoneID), let entry = state.zones[zone],
              entry.fetched, !entry.removed, !entry.blocked, entry.failure == nil,
              let pending = entry.pending[id.recordName],
              entry.remote[id.recordName]?.changeTag == pending.expectedChangeTag else { return nil }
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
            guard payload.count <= Self.maxPayloadBytes else { throw HerdTransferError.oversizedRecord }
            record["payload"] = payload as NSData
            return record
        } catch {
            storageFailure = true
            ReliabilityLog.persistenceFailure("herd-record-transfer-encode", error: error)
            return nil
        }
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
        }
    }

    func invalidate(notify: Bool = true) {
        state.withLock {
            $0.generation &+= 1
            $0.authorized = false
            $0.status = .waiting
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
        }
        if notify { publish() }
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

    func removeAccess(to zone: HerdTransferZone, generation: UInt64) throws {
        try state.withLock {
            guard $0.authorized, $0.generation == generation, var ledger = $0.ledger else {
                throw HerdTransferError.unavailable
            }
            for (root, member) in ledger.members where member.zone == zone {
                ledger.members[root] = Member(zone: zone, metadata: .shared(access: .removed, acceptedParticipants: nil, pendingInvitations: nil))
            }
            // Revoke in memory even if writing the permission cache fails.
            $0.sharedConflicts.removeValue(forKey: zone)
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
                                        olderCloudFormatPresent: $0.olderCloudFormatPresent)
        }
    }

    func report(start: Date, owned: HerdImportState, shared: HerdImportState,
                olderCloudFormatPresent: Bool, generation: UInt64) {
        state.withLock {
            guard $0.generation == generation else { return }
            let end = Date()
            $0.olderCloudFormatPresent = olderCloudFormatPresent
            let ownedState: HerdImportState = $0.ownedConflicts.isEmpty ? owned : .failed
            // A conflict without a readable cached root is still a failure;
            // its record details are withheld until that root is authorized.
            let sharedState: HerdImportState = $0.sharedConflicts.isEmpty ? shared : .failed
            $0.owned.importing = CloudStoreActivity.Outcome(startDate: start, endDate: end, state: ownedState)
            $0.shared.importing = CloudStoreActivity.Outcome(startDate: start, endDate: end, state: sharedState)
            $0.owned.exporting = CloudStoreActivity.Outcome(startDate: start, endDate: end, state: ownedState)
            $0.shared.exporting = CloudStoreActivity.Outcome(startDate: start, endDate: end, state: sharedState)
            // Transfer failures never block authorized local Herd access.
            if ownedState == .failed || sharedState == .failed {
                $0.status = .failed
            } else {
                $0.status = ownedState == .complete && sharedState == .complete ? .complete : .waiting
            }
        }
        publish()
    }

    private func publish() {
        NotificationCenter.default.post(name: CoreDataPersistentContainer.herdImportStateChanged, object: nil)
        NotificationCenter.default.post(name: CoreDataPersistentContainer.storageActivityChanged, object: nil)
    }
}
