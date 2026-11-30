//
//  RecoveryModeController.swift
//  yaHerd
//

import Combine
@preconcurrency import CoreData
import Foundation

@MainActor
final class RecoveryModeController: ObservableObject {
  enum StoreCheckResult: Equatable {
    case succeeded(String)
    case failed(String)
  }

  let context: RecoveryModeContext

  @Published var isPresentingCenter = false
  @Published private(set) var isPreparingExport = false
  @Published private(set) var isCheckingPersistentStore = false
  @Published private(set) var exportDocument: RecoveryArchiveDocument?
  @Published private(set) var exportErrorMessage: String?
  @Published private(set) var storeCheckResult: StoreCheckResult?
  @Published private(set) var diagnostics = RecoveryStorageDiagnostics.empty
  @Published private(set) var diagnosticsErrorMessage: String?

  private let fileManager: FileManager
  private let applicationSupportURL: URL?

  init(
    context: RecoveryModeContext,
    fileManager: FileManager = .default,
    applicationSupportURL: URL? = nil,
    automaticallyRefreshDiagnostics: Bool = true
  ) {
    self.context = context
    self.fileManager = fileManager
    self.applicationSupportURL = applicationSupportURL

    if automaticallyRefreshDiagnostics {
      refreshDiagnostics()
    }
  }

  var exportFilename: String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return "yaHerd-Recovery-\(formatter.string(from: .now)).tar"
  }

  /// Only an explicitly requested backup of a known local-only store may
  /// include database bytes. Mirrored or uncertain stores are diagnostics-only.
  var canExportLocalBackup: Bool {
    guard context.hasInMemoryStore,
          let directory = try? applicationSupportDirectoryURL().appendingPathComponent("yaHerd", isDirectory: true)
    else { return false }
    let privateURL = directory.appendingPathComponent(CoreDataPersistentContainer.storeFileName)
    return !CloudKitStoreAccountBinding.mayContainCloudRecords(at: privateURL, fileManager: fileManager) &&
        fileManager.fileExists(atPath: privateURL.path)
  }

  func prepareExport(includeLocalBackup: Bool = false) {
    guard !isPreparingExport else { return }
    isPreparingExport = true
    exportErrorMessage = nil
    refreshDiagnostics()

    do {
      // An incomplete inventory must not be exported as a successful backup.
      if let diagnosticsErrorMessage {
        throw RecoveryStoreInventoryError.unavailable(diagnosticsErrorMessage)
      }
      let entries = try makeRecoveryArchiveEntries(includeLocalBackup: includeLocalBackup)
      let archive = try RecoveryTarArchiveBuilder.makeArchive(entries: entries)
      exportDocument = RecoveryArchiveDocument(data: archive)
    } catch {
      exportDocument = nil
      exportErrorMessage = UserVisibleErrorMessage.make(error)
    }

    isPreparingExport = false
  }

  func clearPreparedExport() {
    exportDocument = nil
  }

  func recordExportFailure(_ error: Error) {
    exportErrorMessage = UserVisibleErrorMessage.make(error)
  }

  func refreshDiagnostics() {
    do {
      let files = try recoverableStoreFiles()
      diagnostics = RecoveryStorageDiagnostics(
        generatedAt: .now,
        recoverableStoreFiles: files.map { file in
          RecoveryStoreFileDiagnostic(
            archiveName: file.archiveName,
            originalFilename: file.url.lastPathComponent,
            byteCount: file.byteCount,
            modifiedAt: file.modifiedAt
          )
        }
      )
      diagnosticsErrorMessage = nil
    } catch {
      diagnostics = .empty
      diagnosticsErrorMessage = UserVisibleErrorMessage.make(error)
    }
  }

  /// A non-mutating probe of the existing Core Data store. This never runs a
  /// schema migration, opens a writable store, or changes this recovery session.
  func checkPersistentStoreReadOnly() async {
    guard !isCheckingPersistentStore else { return }
    isCheckingPersistentStore = true
    storeCheckResult = nil
    defer { isCheckingPersistentStore = false }

    do {
      let directory = try applicationSupportDirectoryURL()
        .appendingPathComponent("yaHerd", isDirectory: true)
      let sharedURL = directory.appendingPathComponent(
        CoreDataPersistentContainer.sharedStoreFileName
      )
      let sharedExists = fileManager.fileExists(atPath: sharedURL.path)
      let sharedJournalExists = ["-wal", "-shm", "-journal"].contains {
        fileManager.fileExists(atPath: sharedURL.path + $0)
      }
      var openedStores: [String] = []
      var failures: [String] = []

      // Inspect each existing store independently. A failed shared store must
      // not prevent diagnosis of the private store, or vice versa.
      do {
        let storeURL = try existingCoreDataStoreURL()
        _ = try await probeHerdCount(at: storeURL)
        openedStores.append("Private store opened read-only.")
      } catch {
        failures.append("Private store: " + UserVisibleErrorMessage.make(error))
      }

      if sharedExists {
        do {
          let values = try sharedURL.resourceValues(forKeys: [.isRegularFileKey])
          guard values.isRegularFile == true else {
            throw RecoveryStoreProbeError.invalidSharedStore
          }
          _ = try await probeHerdCount(at: sharedURL)
          openedStores.append("Shared store opened read-only.")
        } catch {
          failures.append("Shared store: " + UserVisibleErrorMessage.make(error))
        }
      } else if sharedJournalExists {
        failures.append("Shared store: " + RecoveryStoreProbeError.missingSharedStore.localizedDescription)
      }

      if failures.isEmpty {
        storeCheckResult = .succeeded(
          (openedStores + ["No repair, migration, or write was performed. Recovery mode stays read-only for this launch. Restart yaHerd to retry normal storage."])
            .joined(separator: "\n")
        )
      } else {
        storeCheckResult = .failed(
          (openedStores + failures + ["No repair, migration, or write was performed. Recovery mode remains read-only."])
            .joined(separator: "\n")
        )
      }
    } catch {
      storeCheckResult = .failed(
        "The persistent Core Data store still could not be opened read-only: \(UserVisibleErrorMessage.make(error))"
      )
    }
  }

  private func probeHerdCount(at storeURL: URL) async throws -> Int {
    let assembly = try await CoreDataPersistenceAssembly.load(
      storeURL: storeURL,
      accessMode: .readOnly
    )
    let context = assembly.contextFactory.makeReadContext()
    return try context.performAndWait {
      try context.count(for: NSFetchRequest<CDHerd>(
        entityName: CDHerd.coreDataEntityName
      ))
    }
  }

  private func makeRecoveryArchiveEntries(includeLocalBackup: Bool) throws -> [RecoveryArchiveEntry] {
    let storeFiles = try recoverableStoreFiles()
    guard !includeLocalBackup || canExportLocalBackup else {
      throw RecoveryStoreInventoryError.unavailable("Account-protected or shared stores cannot be exported.")
    }
    let backupFiles = includeLocalBackup ? storeFiles.filter {
      $0.archiveName == CoreDataPersistentContainer.storeFileName ||
        $0.archiveName.hasPrefix(CoreDataPersistentContainer.storeFileName + "-")
    } : []
    let diagnosticsData = try makeDiagnosticsJSON(
      snapshot: diagnostics,
      storeFiles: storeFiles,
      includesLocalBackup: includeLocalBackup
    )
    let readme = """
      yaHerd recovery export

      No repair, replacement, migration or write to the original stores was performed.
      RecoveryDiagnostics.json contains build and file inventory metadata, not record contents.
      \(includeLocalBackup ? "Storage/ contains the explicitly requested local-only database and journal files. Keep these files private." : "No database, journal, account binding, invitation or share metadata is included.")
      """

    var entries = [
      RecoveryArchiveEntry(
        path: "RecoveryDiagnostics.json",
        data: diagnosticsData,
        modifiedAt: .now
      ),
      RecoveryArchiveEntry(
        path: "README.txt",
        data: Data(readme.utf8),
        modifiedAt: .now
      ),
    ]

    for file in backupFiles {
      let data = try Data(contentsOf: file.url, options: [.mappedIfSafe])
      entries.append(
        RecoveryArchiveEntry(
          path: "Storage/\(file.archiveName)",
          data: data,
          modifiedAt: file.modifiedAt
        )
      )
    }

    return entries
  }

  private func makeDiagnosticsJSON(
    snapshot: RecoveryStorageDiagnostics,
    storeFiles: [RecoverableStoreFile],
    includesLocalBackup: Bool
  ) throws -> Data {
    let launchSnapshot = AppLaunchDiagnostics.snapshot()
    let payload: [String: Any] = [
      "generatedAt": ISO8601DateFormatter().string(from: snapshot.generatedAt),
      "recoveryEnteredAt": ISO8601DateFormatter().string(from: context.enteredAt),
      "actualStorageMode": launchSnapshot.actualStorageMode.rawValue,
      "includesLocalBackup": includesLocalBackup,
      "bundleIdentifier": Bundle.main.bundleIdentifier ?? "Unknown",
      "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown",
      "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown",
      "recoveryStoreIsInMemory": context.hasInMemoryStore,
      "dataMutationsAllowed": false,
      "recoverableStoreFiles": storeFiles.map { file in
        [
          "archiveName": file.archiveName,
          "originalFilename": file.url.lastPathComponent,
          "byteCount": file.byteCount,
          "modifiedAt": ISO8601DateFormatter().string(from: file.modifiedAt),
        ] as [String: Any]
      },
    ]

    return try JSONSerialization.data(
      withJSONObject: payload,
      options: [.prettyPrinted, .sortedKeys]
    )
  }

  /// Unlike the normal launch helper, the diagnostic check must not create
  /// Application Support, the yaHerd directory, or a replacement SQLite store.
  /// Resolve the same location used by the recovery file inventory.
  private func existingCoreDataStoreURL() throws -> URL {
    let directory = try applicationSupportDirectoryURL()
      .appendingPathComponent("yaHerd", isDirectory: true)
    let storeURL = directory.appendingPathComponent(
      CoreDataPersistentContainer.storeFileName
    )

    guard fileManager.fileExists(atPath: storeURL.path) else {
      throw RecoveryStoreProbeError.missingMainStore
    }
    let values = try storeURL.resourceValues(forKeys: [.isRegularFileKey])
    guard values.isRegularFile == true else {
      throw RecoveryStoreProbeError.invalidMainStore
    }

    return storeURL
  }

  private func applicationSupportDirectoryURL() throws -> URL {
    guard let url = applicationSupportURL ?? fileManager.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first else {
      throw RecoveryStoreInventoryError.unavailable("Application Support directory is unavailable.")
    }
    return url
  }

  private func recoverableStoreFiles() throws -> [RecoverableStoreFile] {
    let appSupportURL = try applicationSupportDirectoryURL()

    // This path mirrors CoreDataPersistentContainer.defaultStoreURL without
    // creating a directory merely to prepare diagnostics.
    let directory = appSupportURL.appendingPathComponent("yaHerd", isDirectory: true)
    let storeNames = [
      CoreDataPersistentContainer.storeFileName,
      CoreDataPersistentContainer.sharedStoreFileName
    ]
    let allowedNames = Set(storeNames.flatMap { name in
      ["", "-wal", "-shm", "-journal"].map { name + $0 }
    })
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey,
      .fileSizeKey,
      .contentModificationDateKey
    ]
    // An absent store directory is expected for a fresh launch or failed store
    // initialization; distinguish it from a present but unreadable directory.
    guard fileManager.fileExists(atPath: directory.path) else {
      return []
    }
    let files: [URL]
    do {
      files = try fileManager.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles]
      )
    } catch CocoaError.fileNoSuchFile {
      // No Core Data directory exists on a fresh or failed-storage launch.
      files = []
    }

    let coreDataFiles = try files.compactMap { url -> RecoverableStoreFile? in
      guard allowedNames.contains(url.lastPathComponent) else { return nil }
      let values = try url.resourceValues(forKeys: keys)
      guard values.isRegularFile == true else { return nil }
      return RecoverableStoreFile(
        url: url,
        archiveName: url.lastPathComponent,
        byteCount: values.fileSize ?? 0,
        modifiedAt: values.contentModificationDate ?? .distantPast
      )
    }

    return coreDataFiles.sorted { $0.archiveName < $1.archiveName }
  }
}

private struct RecoverableStoreFile {
  let url: URL
  let archiveName: String
  let byteCount: Int
  let modifiedAt: Date
}

private enum RecoveryStoreInventoryError: LocalizedError {
  case unavailable(String)

  var errorDescription: String? {
    switch self {
    case .unavailable(let message):
      return "Recovery store inventory failed: \(message)"
    }
  }
}

private enum RecoveryStoreProbeError: LocalizedError {
  case missingMainStore
  case invalidMainStore
  case missingSharedStore
  case invalidSharedStore

  var errorDescription: String? {
    switch self {
    case .missingMainStore:
      "The Core Data SQLite store does not exist. No replacement store was created."
    case .invalidMainStore:
      "The Core Data store path is not a regular file. No repair or replacement was attempted."
    case .missingSharedStore:
      "The shared Core Data SQLite store is missing, but its journal files remain. No repair or replacement was attempted."
    case .invalidSharedStore:
      "The shared Core Data SQLite store path is not a regular file. No repair or replacement was attempted."
    }
  }
}
