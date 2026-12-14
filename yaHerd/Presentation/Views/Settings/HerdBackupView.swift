import SwiftUI
import UniformTypeIdentifiers

struct HerdBackupView: View {
    @Environment(StorageActivityController.self) private var storage: StorageActivityController?
    @Environment(HerdDirectoryController.self) private var herdDirectory: HerdDirectoryController?
    @Environment(ApplicationSettings.self) private var settings
    @State private var document: HerdBackupDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var pendingArchive: HerdBackupArchive?
    @State private var confirmingRestore = false
    @State private var busy = false
    @State private var message: String?
    @State private var errorMessage: String?

    private var canRestore: Bool {
        storage?.canRestoreOwnedBackup == true &&
            storage?.requiresRestart(for: settings.iCloudStoragePreference) == false
    }

    var body: some View {
        List {
            Section {
                Button("Export Owned Herds", systemImage: "square.and.arrow.up") {
                    Task { @MainActor in await exportBackup() }
                }
                .disabled(busy || storage == nil)
            } header: {
                Text("Backup")
            } footer: {
                Text("Saves all owned Herd records in the currently open storage, including their relationships and history records. Shared Herds, iCloud account information and device preferences are excluded. The file is not encrypted by yaHerd; keep it private and save a copy outside this device.")
            }
            Section {
                Button("Restore from Backup", systemImage: "square.and.arrow.down") {
                    importing = true
                }
                .disabled(busy || !canRestore)
                if !canRestore {
                    Text("Restore requires local storage with iCloud synchronization off. Turn off sync and reopen storage first.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Restore")
            } footer: {
                Text("Existing Herds are never overwritten. A Herd that already exists, or any Herd restored into a previously synchronized store, is added as a separate recovered Herd. If you resume iCloud sync, recovered copies may synchronize as new Herds to the original account.")
            }
            if busy {
                ProgressView("Processing backup…")
            }
            if let message {
                Text(message)
            }
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Backup & Restore")
        .settingsSaveAndCloseToolbar()
        .fileExporter(
            isPresented: $exporting,
            document: document,
            contentType: .json,
            defaultFilename: "yaHerd-Backup-\(Date.now.formatted(.iso8601.year().month().day()))"
        ) { result in
            document = nil
            switch result {
            case .success:
                message = "Backup saved."
            case .failure(let error):
                errorMessage = UserVisibleErrorMessage.make(error)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task { @MainActor in await prepareRestore(result) }
        }
        .confirmationDialog("Restore Owned Herds?", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("Restore Herds") {
                if let archive = pendingArchive {
                    pendingArchive = nil
                    Task { @MainActor in await restore(archive) }
                }
            }
            Button("Cancel", role: .cancel) { pendingArchive = nil }
        } message: {
            if let archive = pendingArchive {
                Text("This backup contains \(archive.herds.count) owned Herd(s), saved \(archive.createdAt.formatted(date: .abbreviated, time: .shortened)). Existing records will not be replaced. Recovered Herds will appear in Settings > Herds.")
            }
        }
    }

    private func exportBackup() async {
        guard !busy, let storage else { return }
        busy = true
        message = nil
        errorMessage = nil
        defer { busy = false }
        do {
            document = HerdBackupDocument(data: try await storage.makeOwnedBackup())
            exporting = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func prepareRestore(_ result: Result<URL, Error>) async {
        guard !busy, canRestore else { return }
        busy = true
        message = nil
        errorMessage = nil
        pendingArchive = nil
        defer { busy = false }
        do {
            pendingArchive = try await HerdBackupArchive.read(from: result.get())
            confirmingRestore = true
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }

    private func restore(_ archive: HerdBackupArchive) async {
        guard !busy, canRestore, let storage else { return }
        busy = true
        message = nil
        errorMessage = nil
        defer { busy = false }
        do {
            let result = try await storage.restoreOwnedBackup(archive)
            _ = herdDirectory?.refresh()
            message = "Restored \(result.restoredCount) Herd(s), including \(result.recoveredCopyCount) separate recovered copies. Open Settings > Herds to choose a restored Herd."
        } catch {
            errorMessage = UserVisibleErrorMessage.make(error)
        }
    }
}

private struct HerdBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    private let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
