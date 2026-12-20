import CloudKit
import Foundation
import OSLog
import Synchronization

/// Centralized reliability logging for persistence and user-visible failures.
enum ReliabilityLog {
    nonisolated private static let subsystem = Bundle.main.bundleIdentifier ?? "yaHerd"

    nonisolated static let persistence = Logger(subsystem: subsystem, category: "Persistence")
    nonisolated static let userVisibleError = Logger(subsystem: subsystem, category: "UserVisibleError")

    nonisolated static func persistenceEvent(_ operation: String, detail: String? = nil) {
        if let detail {
            persistence.notice("operation=\(operation, privacy: .public) detail=\(detail, privacy: .public)")
        } else {
            persistence.notice("operation=\(operation, privacy: .public)")
        }
    }

    nonisolated static func persistenceFailure(_ operation: String, error: Error) {
        let failure = error as NSError
        persistence.error(
            "operation=\(operation, privacy: .public) failed domain=\(failure.domain, privacy: .public) code=\(failure.code) error=\(String(describing: error), privacy: .private)"
        )
    }

    // Only synchronization call sites with fixed operation labels and
    // aggregate counts may enter the copyable report. Ordinary persistence
    // logs and user-visible error messages are deliberately excluded.
    nonisolated private static let replicationHistory = Mutex(ReplicationDiagnosticHistory())

    nonisolated static func replicationEvent(_ operation: String, detail: String? = nil) {
        persistenceEvent(operation, detail: detail)
        replicationHistory.withLock { $0.append(operation, detail: detail) }
    }

    nonisolated static func replicationFailure(_ operation: String, error: Error, scope: String? = nil) {
        persistenceFailure(operation, error: error)
        let reason = ReplicationDiagnosticHistory.safeFailure(error)
        replicationHistory.withLock {
            $0.append(operation, detail: [scope, reason].compactMap { $0 }.joined(separator: " "))
        }
    }

    nonisolated static func replicationDiagnostics() -> [ReplicationDiagnosticHistory.Entry] {
        replicationHistory.withLock { $0.entries }
    }

    /// Preserve the original Core Data error before repositories wrap it in a
    /// user-facing saveFailed message. The message alone loses the NSError
    /// domain, code, nested error and failing file required to diagnose a
    /// permission-denied SQLite write. File paths and raw details are private.
    nonisolated static func persistenceSaveFailure(_ operation: String, error: Error) {
        let failure = error as NSError
        let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        let path = (failure.userInfo[NSFilePathErrorKey] as? String)
            ?? (underlying?.userInfo[NSFilePathErrorKey] as? String)
        let fileName = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "unspecified"
        let underlyingDomain = underlying?.domain ?? "none"
        let underlyingCode = underlying?.code ?? -1

        persistence.error(
            "operation=\(operation, privacy: .public) save_failed domain=\(failure.domain, privacy: .public) code=\(failure.code) underlying_domain=\(underlyingDomain, privacy: .public) underlying_code=\(underlyingCode) file=\(fileName, privacy: .private) details=\(String(reflecting: failure), privacy: .private)"
        )
    }

    nonisolated static func userVisibleFailure(_ message: String, error: Error) {
        userVisibleError.error(
            "message=\(message, privacy: .private) error=\(String(describing: error), privacy: .private)"
        )
    }
}

/// In-memory only, bounded to the current app process. No record payload,
/// identifier, account information, or raw error description is retained.
nonisolated struct ReplicationDiagnosticHistory: Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        let date: Date
        let operation: String
        let detail: String?

        var line: String {
            [date.ISO8601Format(), operation, detail].compactMap { $0 }.joined(separator: " ")
        }
    }

    private(set) var entries: [Entry] = []
    private static let capacity = 512

    mutating func append(_ operation: String, detail: String? = nil, date: Date = .now) {
        if entries.count == Self.capacity { entries.removeFirst() }
        entries.append(Entry(date: date, operation: operation, detail: detail))
    }

    static func report(
        activity: StorageActivitySnapshot, environment: String, build: String,
        retrying: Bool, entries: [Entry]
    ) -> String {
        let cloud = activity.cloud
        let lines = [
            "yaHerd synchronization diagnostics",
            "Captured UTC: " + Date.now.ISO8601Format(),
            "Build: " + build,
            "Environment: " + environment,
            "Local save: " + timestamp(activity.lastLocalSave),
            "Account verification deferred: " + (cloud.map { String($0.accountVerificationDeferred) } ?? "unknown"),
            "Overall state: " + (cloud.map { String(describing: $0.accessState) } ?? "unavailable"),
            "Manual retry active: " + String(retrying),
            "Current pass started: " + timestamp(cloud?.synchronizationStarted),
            "Last successful sync: " + timestamp(cloud?.lastSuccessfulSynchronization),
            "Owned: " + outcome(cloud?.owned?.importing),
            "Shared: " + outcome(cloud?.shared?.importing),
            "Events (UTC; current app session, latest 512):"
        ]
        return (lines + (entries.isEmpty ? ["No events recorded"] : entries.map(\.line))).joined(separator: "\n")
    }

    private static func timestamp(_ date: Date?) -> String {
        date?.ISO8601Format() ?? "not observed"
    }

    private static func outcome(_ outcome: CloudStoreActivity.Outcome?) -> String {
        guard let outcome else { return "not observed" }
        return "\(outcome.state) start=\(timestamp(outcome.startDate)) end=\(timestamp(outcome.endDate))" +
            " lastSuccess=\(timestamp(outcome.lastSuccessfulCompletion)) failures=\(outcome.consecutiveFailures)"
    }

    static func safeFailure(_ error: Error) -> String {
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

enum UserVisibleErrorMessage {
    static func make(_ error: Error, context: String? = nil) -> String {
        let baseMessage = localizedMessage(for: error)
        if let context, !context.isEmpty {
            let message = "\(context): \(baseMessage)"
            ReliabilityLog.userVisibleFailure(message, error: error)
            return message
        }
        ReliabilityLog.userVisibleFailure(baseMessage, error: error)
        return baseMessage
    }

    static func saveFailed(_ error: Error) -> String {
        make(error, context: "Save failed")
    }

    private static func localizedMessage(for error: Error) -> String {
        if let localizedError = error as? LocalizedError,
           let errorDescription = localizedError.errorDescription,
           !errorDescription.isEmpty {
            return errorDescription
        }

        let localizedDescription = error.localizedDescription
        if !localizedDescription.isEmpty {
            return localizedDescription
        }

        return "An unexpected error occurred."
    }
}
