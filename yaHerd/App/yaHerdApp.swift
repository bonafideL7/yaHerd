//
//  yaHerdApp.swift
//  yaHerd
//
//  Created by mm on 11/28/25.
//

import SwiftUI
import UIKit

@main
struct yaHerdApp: App {
    @UIApplicationDelegateAdaptor(HerdInvitationAppDelegate.self) private var invitationDelegate
    @StateObject private var invitations = HerdInvitationInbox.shared
    @State private var bootstrapState: AppBootstrapState = .loading
    @State private var bootstrapStarted = false
    @State private var unopenedRuntime: AppRuntime?
    @State private var isOpeningStorage = false
    @Environment(\.scenePhase) private var scenePhase
    private let applicationSettings: ApplicationSettings

    init() {
        self.applicationSettings = ApplicationSettings()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch bootstrapState {
                case .loading:
                    if let unopenedRuntime {
                        pendingStorageView(
                            runtime: unopenedRuntime,
                            status: StorageStartupStatus(
                                attemptedPreference: unopenedRuntime.activePreference,
                                title: "Connecting to iCloud",
                                message: "Existing Herd records will be available when their local access is verified.",
                                isChecking: true, canCancelActivation: false, storeURL: nil
                            )
                        )
                    } else {
                        ProgressView("Opening yaHerd…")
                    }

                case .ready(let runtime):
                    RunningAppView(
                        runtime: runtime,
                        applicationSettings: applicationSettings,
                        restartStorage: { restartStorage() }
                    )
                    .id(runtime.id)
                    .task(id: runtime.id) {
                        if runtime.cloudStartupStatus?.verifyOnAppearance == true {
                            await checkOwnedStoreConnection()
                        }
                    }

                case .restarting:
                    ProgressView("Restarting yaHerd…")

                case .restartRequired:
                    ContentUnavailableView {
                        Label("Restart yaHerd", systemImage: "arrow.clockwise")
                    } description: {
                        Text("Close and reopen yaHerd to safely reopen its storage. Your saved synchronization setting will be retained.")
                    }

                case .storageUnavailable(let message):
                    StartupStorageFailureView(message: message)

                case .accountProtectionBlocked(let error, let storeURL):
                    if let unopenedRuntime {
                        pendingStorageView(
                            runtime: unopenedRuntime,
                            status: startupStatus(for: error, storeURL: storeURL)
                        )
                    } else {
                        StartupStorageFailureView(message: "The application interface could not be prepared.")
                    }

                case .developmentMirroringBlocked(let message, let storeURL):
                    if let unopenedRuntime {
                        pendingStorageView(
                            runtime: unopenedRuntime,
                            status: StorageStartupStatus(
                                attemptedPreference: unopenedRuntime.activePreference,
                                title: "iCloud setup incomplete", message: message,
                                isChecking: false,
                                canCancelActivation: canCancelActivation(at: storeURL), storeURL: storeURL
                            )
                        )
                    } else {
                        StartupStorageFailureView(message: "The application interface could not be prepared.")
                    }

                #if DEBUG
                case .developmentSchemaResult(let message):
                    ContentUnavailableView {
                        Label("iCloud Schema Validation", systemImage: "icloud")
                    } description: {
                        Text(message)
                    }

                #endif
                }
            }
            .task {
                guard !bootstrapStarted else { return }
                bootstrapStarted = true
                await openApplication()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: CoreDataPersistentContainer.accountStatusChangedNotification
                ).receive(on: DispatchQueue.main)
            ) { _ in
                if case .accountProtectionBlocked(let error, _) = bootstrapState,
                   error == .accountTemporarilyUnavailable || error == .accountUnavailable || error == .differentAccount {
                    retryStartup()
                } else if case .ready(let runtime) = bootstrapState {
                    if runtime.cloudStartupStatus?.canCheckConnection == true {
                        Task { @MainActor in await checkOwnedStoreConnection() }
                    } else if let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly {
                        Task { @MainActor in await persistence.synchronizeReplication() }
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { @MainActor in await checkOwnedStoreConnection() }
                }
            }
            .alert("Herd Invitation", isPresented: Binding(
                get: { invitations.message != nil },
                set: { if !$0 { invitations.message = nil } }
            )) {
                Button("OK", role: .cancel) { invitations.message = nil }
            } message: {
                Text(invitations.message ?? "")
            }
        }
    }

    @MainActor
    private func pendingStorageView(runtime: AppRuntime, status: StorageStartupStatus) -> some View {
        RunningAppView(
            runtime: runtime, applicationSettings: applicationSettings,
            restartStorage: { restartStorage() },
            startupStatus: status
        )
        .id(runtime.id)
    }

    @MainActor
    private func startupStatus(for error: CloudKitStoreAccessError, storeURL: URL?) -> StorageStartupStatus {
        let title: String
        switch error {
        case .accountTemporarilyUnavailable: title = "iCloud temporarily unavailable"
        case .accountUnavailable: title = "iCloud account access unavailable"
        case .differentAccount: title = "Apple Account changed"
        default: title = "Herd access requires attention"
        }
        return StorageStartupStatus(
            attemptedPreference: applicationSettings.iCloudStoragePreference,
            title: title, message: error.localizedDescription,
            isChecking: false, canCancelActivation: canCancelActivation(at: storeURL), storeURL: storeURL
        )
    }

    @MainActor
    private func retryStartup() {
        guard !isOpeningStorage else { return }
        switch bootstrapState {
        case .accountProtectionBlocked, .developmentMirroringBlocked:
            bootstrapState = .loading
            Task { @MainActor in
                await openApplication()
            }
        case .ready(let runtime) where runtime.cloudStartupStatus != nil:
            restartStorage()
        default: return
        }
    }

    /// Check remote authorization while the original owned store is open.
    /// A failed check changes status only; it never retires local storage.
    @MainActor
    private func checkOwnedStoreConnection() async {
        guard !isOpeningStorage, case .ready(var runtime) = bootstrapState,
              var status = runtime.cloudStartupStatus, status.canCheckConnection,
              !status.isChecking, let url = status.storeURL,
              status.attemptedPreference == applicationSettings.iCloudStoragePreference,
              status.attemptedPreference.isEnabled else { return }
        status.isChecking = true
        status.mirroringAuthorization = nil
        status.verifyOnAppearance = false
        status.title = "Checking iCloud"
        status.message = "Your owned Herds remain available while yaHerd checks synchronization access."
        runtime.cloudStartupStatus = status
        bootstrapState = .ready(runtime)
        do {
            status.mirroringAuthorization = try await CloudKitStoreAccountBinding.preflightMirroring(
                at: url,
                allowLocalAdoption: status.canCancelActivation && status.attemptedPreference == .syncLocalData,
                requiresExistingBinding: !status.canCancelActivation
            )
            status.title = "iCloud ready"
            status.message = "Your owned Herds are saved locally. Synchronization can resume when it is safe to reopen storage."
        } catch {
            status.title = (error as? CloudKitStoreAccessError) == .differentAccount
                ? "Original iCloud account required for sync" : "iCloud synchronization waiting"
            status.message = status.canCancelActivation
                ? "Your local Herds remain available and changes are saved on this device. iCloud activation will resume when the account and service are available."
                : "Your owned Herds remain available and changes are saved on this device. Shared Herds and synchronization require the original verified account."
            ReliabilityLog.persistenceFailure("icloud-offline-preflight", error: error)
        }
        status.isChecking = false
        guard case .ready(var current) = bootstrapState, current.id == runtime.id else { return }
        if status.attemptedPreference != applicationSettings.iCloudStoragePreference {
            status.mirroringAuthorization = nil
        }
        current.cloudStartupStatus = status
        bootstrapState = .ready(current)
    }

    /// iOS cannot relaunch the process. Rebuild the entire application runtime
    /// after the old stack stops accepting work and detaches its stores.
    @MainActor
    private func restartStorage() {
        guard !isOpeningStorage else { return }
        switch bootstrapState {
        case .accountProtectionBlocked, .developmentMirroringBlocked:
            retryStartup()
            return
        default: break
        }
        guard case .ready(let runtime) = bootstrapState,
              !runtime.dataAccessMode.isRecoveryMode,
              let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly else { return }
        if runtime.activePreference == applicationSettings.iCloudStoragePreference,
           runtime.cloudStartupStatus == nil, persistence.usesReplication {
            Task { @MainActor in await persistence.synchronizeReplication() }
            return
        }
        guard runtime.activePreference != applicationSettings.iCloudStoragePreference ||
                  runtime.cloudStartupStatus != nil || persistence.herdImportState.blocksHerdAccess else { return }
        let preference = applicationSettings.iCloudStoragePreference
        let resumeMirroring = runtime.cloudStartupStatus?.canCheckConnection == true &&
            runtime.cloudStartupStatus?.attemptedPreference == preference && preference.isEnabled
        let authorization = resumeMirroring ? runtime.cloudStartupStatus?.mirroringAuthorization : nil
        if resumeMirroring && authorization == nil {
            Task { @MainActor in await checkOwnedStoreConnection() }
            return
        }
        let forceOwnedOffline = preference.isEnabled && persistence.herdImportState.blocksHerdAccess
        persistence.beginRuntimeReload()
        invitations.suspendForStorageReload()
        let history = runtime.remoteHistory
        history?.stop()
        bootstrapState = .restarting

        // Retire the stores explicitly. SwiftUI may retain old repositories
        // or view state after removal; those references cannot reopen a context.
        Task { @MainActor in
            guard await persistence.closeForRuntimeReload() else {
                // Never attach another coordinator while the old one might
                // still own stores. The saved preference survives a cold launch.
                bootstrapState = .restartRequired
                return
            }
            await history?.waitForStop()
            await openApplication(
                authorization: applicationSettings.iCloudStoragePreference == preference ? authorization : nil,
                forceOwnedOffline: forceOwnedOffline
            )
        }
    }

    @MainActor
    private func canCancelActivation(at storeURL: URL?) -> Bool {
        guard applicationSettings.iCloudStoragePreference.isEnabled,
              let storeURL, !CloudKitStoreAccountBinding.mayContainCloudRecords(at: storeURL)
        else { return false }
        return true
    }

    @MainActor
    private func restoreBoundStoragePreferenceIfNeeded() {
        guard ICloudStoragePreference.isSupportedByBuild,
              applicationSettings.iCloudStoragePreference == .localOnly else { return }
        #if DEBUG && YAHERD_ICLOUD_DEVELOPMENT
        // Schema commands must not change the user's storage preference.
        guard !CloudKitDevelopmentLaunch.hasSchemaCommand(ProcessInfo.processInfo.environment)
        else { return }
        #endif

        // Earlier development builds bound stores before recording consent.
        // A binding can restore the storage route, but never grants access.
        // Do not infer activation from shared SQLite files alone.
        guard let original = try? CoreDataPersistentContainer.defaultStoreURL(createDirectory: false),
              let separate = try? CoreDataPersistentContainer.defaultStoreURL(
                separateCloudStore: true, createDirectory: false
              ) else { return }
        let originalBound = CloudKitStoreAccountBinding.hasAccountBinding(at: original)
        let separateBound = CloudKitStoreAccountBinding.hasAccountBinding(at: separate)
        if originalBound && !separateBound {
            applicationSettings.iCloudStoragePreference = .syncLocalData
        } else if separateBound && !CloudKitStoreAccountBinding.mayContainCloudRecords(at: original) {
            applicationSettings.iCloudStoragePreference = .connectToExisting
        }
        // Ambiguous or unbound caches remain protected; do not guess a route.
    }

    @MainActor
    private func openApplication(
        authorization: CloudMirroringAuthorization? = nil, forceOwnedOffline: Bool = false
    ) async {
        guard !isOpeningStorage else { return }
        isOpeningStorage = true
        defer { isOpeningStorage = false }
        restoreBoundStoragePreferenceIfNeeded()
        let preference = applicationSettings.iCloudStoragePreference
        if preference.isEnabled || preference.isPaused {
            if unopenedRuntime?.activePreference != preference {
                unopenedRuntime = try? await Self.makeUnopenedRuntime(preference: preference)
            }
            if unopenedRuntime != nil { bootstrapState = .loading }
        }
        let result = await Self.bootstrap(
            iCloudPreference: preference, authorization: authorization,
            forceOwnedOffline: forceOwnedOffline
        )
        switch result {
        case .accountProtectionBlocked(let error, let url):
            let status = startupStatus(for: error, storeURL: url)
            // A failed cloud activation must not lock unrelated local records.
            if let localRuntime = await Self.openIndependentLocalHerds(status: status) {
                bootstrapState = .ready(localRuntime)
                unopenedRuntime = nil
            } else {
                if unopenedRuntime == nil {
                    unopenedRuntime = try? await Self.makeUnopenedRuntime(preference: preference)
                }
                bootstrapState = result
            }
        case .developmentMirroringBlocked(let message, let url):
            let status = StorageStartupStatus(
                attemptedPreference: preference, title: "iCloud setup incomplete",
                message: message, isChecking: false,
                canCancelActivation: canCancelActivation(at: url), storeURL: url
            )
            if let localRuntime = await Self.openIndependentLocalHerds(status: status) {
                bootstrapState = .ready(localRuntime)
                unopenedRuntime = nil
            } else {
                if unopenedRuntime == nil {
                    unopenedRuntime = try? await Self.makeUnopenedRuntime(preference: preference)
                }
                bootstrapState = result
            }
        default:
            bootstrapState = result
            unopenedRuntime = nil
        }
        // Install acceptance only after both verified stores are available.
        if case .ready(let runtime) = bootstrapState,
           !runtime.dataAccessMode.isRecoveryMode,
           runtime.persistenceLifetime.storageActivity.cloud != nil,
           let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly {
            invitations.install { invitation in
                try await persistence.acceptHerdInvitation(invitation)
                runtime.herdDirectory.refresh(reportErrors: false)
            }
        } else {
            invitations.install { _ in throw HerdInvitationError.unavailable }
        }
    }

    @MainActor
    private static func makeUnopenedRuntime(preference: ICloudStoragePreference) async throws -> AppRuntime {
        let persistence = try await CoreDataAppPersistenceAssembly.unopenedStorage()
        let dependencies = persistence.makeDependencies(dataAccessMode: .readWrite)
        let directory = HerdDirectoryController(
            repository: dependencies.herdRepository,
            selection: persistence.currentHerdSelection,
            readImportState: { .accountUnavailable }
        )
        directory.refresh(reportErrors: false)
        return AppRuntime(
            persistenceLifetime: persistence, dependencies: dependencies,
            dataAccessMode: .readWrite, recoveryContext: nil, storageError: nil,
            herdSelection: persistence.currentHerdSelection, herdDirectory: directory,
            remoteHistory: nil, activePreference: preference
        )
    }

    @MainActor
    private static func openIndependentLocalHerds(status: StorageStartupStatus) async -> AppRuntime? {
        guard let original = try? CoreDataPersistentContainer.defaultStoreURL(createDirectory: false),
              FileManager.default.fileExists(atPath: original.path),
              !CloudKitStoreAccountBinding.mayContainCloudRecords(at: original),
              let assembly = try? await CoreDataPersistenceAssembly.load(storeURL: original) else { return nil }
        // Keep the local dataset independent. Do not bootstrap a new Herd,
        // overwrite the requested iCloud route or expose an account-bound cache.
        let persistence = CoreDataAppPersistenceAssembly.resolveHerdForChoice(
            using: assembly,
            selectionPreferences: status.attemptedPreference.usesSeparateStore ? nil : .standard
        )
        var pending = status
        pending.showingLocalHerds = true
        return makeRuntime(
            persistence: persistence, storageMode: .local, activePreference: .localOnly,
            cloudStartupStatus: pending
        )
    }

    /// Open existing owned records, with the same SQLite identity and
    /// history, but without attaching a mirroring delegate or shared store.
    @MainActor
    private static func openOwnedStoreOffline(
        at storeURL: URL, preference: ICloudStoragePreference,
        verifyOnAppearance: Bool
    ) async throws -> AppRuntime {
        let assembly = try await CoreDataPersistenceAssembly.loadPausedCloudKit(storeURL: storeURL)
        let persistence = await resolveReadyHerd(using: assembly, rememberAutomaticChoice: false)
        let status = StorageStartupStatus(
            attemptedPreference: preference,
            title: "Working offline",
            message: "Owned Herds are saved on this device. Shared Herds and synchronization will resume after the original account is verified.",
            isChecking: false, canCancelActivation: false, storeURL: storeURL,
            showingLocalHerds: true, ownedStoreOffline: true,
            verifyOnAppearance: verifyOnAppearance
        )
        return makeRuntime(
            persistence: persistence, storageMode: .cloudKitPaused,
            activePreference: preference.paused, cloudStartupStatus: status
        )
    }

    @MainActor
    private static func bootstrap(
        iCloudPreference: ICloudStoragePreference,
        authorization: CloudMirroringAuthorization?, forceOwnedOffline: Bool
    ) async -> AppBootstrapState {
        // The saved Settings choice is the authorization to adopt the original
        // local-only store. Connecting to iCloud must never adopt a cache.
        let allowLocalAdoption = iCloudPreference == .syncLocalData
        #if DEBUG
        // The Debug development configuration permits developer commands,
        // but normal mirroring still requires explicit device-local consent.
        #if YAHERD_ICLOUD_DEVELOPMENT
        let developmentMirroringRequested = true
        #else
        let developmentMirroringRequested = false
        #endif
        #endif
        var attemptedStoreURL: URL?
        var attemptedMirroring = false
        do {
            let storeURL = try CoreDataPersistentContainer.defaultStoreURL(
                separateCloudStore: iCloudPreference.usesSeparateStore
            )
            attemptedStoreURL = storeURL
            if (iCloudPreference.isEnabled || iCloudPreference.isPaused) &&
                !ICloudStoragePreference.isSupportedByBuild {
                throw CloudKitStoreAccessError.mirroredStoreRequiresCloudKit
            }
            let persistence: CoreDataAppPersistenceAssembly
            let storageMode: AppLaunchStorageMode
            #if DEBUG && YAHERD_ICLOUD_DEVELOPMENT
            let isSchemaCommand = CloudKitDevelopmentLaunch.hasSchemaCommand(ProcessInfo.processInfo.environment)
            #else
            let isSchemaCommand = false
            #endif
            // Ordinary enabled launches use an app-owned SQLite stack. No
            // CloudKit account check or mirroring delegate can gate startup.
            if iCloudPreference.isEnabled && !isSchemaCommand {
                let bound = CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL)
                if !bound && authorization == nil && !CloudKitStoreAccountBinding.hasStoreArtifacts(at: storeURL) {
                    // Connecting to another dataset preserves the original
                    // local Herds while the initial account choice is verified.
                    let status = StorageStartupStatus(
                        attemptedPreference: iCloudPreference,
                        title: "iCloud synchronization waiting",
                        message: "Local Herds remain available while yaHerd prepares iCloud synchronization.",
                        isChecking: false,
                        canCancelActivation: !CloudKitStoreAccountBinding.mayContainCloudRecords(at: storeURL),
                        storeURL: storeURL, verifyOnAppearance: !forceOwnedOffline
                    )
                    if let local = await openIndependentLocalHerds(status: status) {
                        return .ready(local)
                    }
                }
                attemptedMirroring = true
                let local = try await CoreDataPersistenceAssembly.loadReplication(
                    storeURL: storeURL, authorization: authorization
                )
                let persistence = await resolveReadyHerd(using: local, rememberAutomaticChoice: false)
                #if YAHERD_ICLOUD_PRODUCTION
                let storageMode: AppLaunchStorageMode = .cloudKitProduction
                #else
                let storageMode: AppLaunchStorageMode = .cloudKitDevelopment
                #endif
                return .ready(makeRuntime(persistence: persistence, storageMode: storageMode,
                                          activePreference: iCloudPreference))
            }
            if iCloudPreference.isPaused && !isSchemaCommand {
                let assembly: CoreDataPersistenceAssembly
                if CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL) {
                    assembly = try await CoreDataPersistenceAssembly.loadPausedCloudKit(storeURL: storeURL)
                } else {
                    assembly = try await CoreDataPersistenceAssembly.load(storeURL: storeURL)
                }
                persistence = await resolveReadyHerd(using: assembly)
                storageMode = .cloudKitPaused
            } else {
                #if YAHERD_ICLOUD_PRODUCTION
                if iCloudPreference.isEnabled {
                    attemptedMirroring = true
                    persistence = try await openMirroredStores(
                        at: storeURL, allowLocalAdoption: allowLocalAdoption,
                        authorization: authorization
                    )
                    storageMode = .cloudKitProduction
                } else {
                    persistence = try await CoreDataAppPersistenceAssembly.load(at: storeURL)
                    storageMode = .local
                }
                #elseif DEBUG
                // Explicit schema commands remain independent of user consent;
                // ordinary development startup stays local until iCloud is enabled.
                let environment = ProcessInfo.processInfo.environment
                switch try CloudKitDevelopmentLaunch.resolve(
                    enabled: developmentMirroringRequested &&
                        (iCloudPreference.isEnabled ||
                         CloudKitDevelopmentLaunch.hasSchemaCommand(environment)),
                    environment: environment
                ) {
                case .disabled:
                    persistence = try await CoreDataAppPersistenceAssembly.load(
                        at: storeURL
                    )
                    storageMode = .local
                case .schemaValidation(let initialize):
                    do {
                        try await CoreDataPersistentContainer.runDevelopmentSchemaValidation(
                            initialize: initialize
                        )
                        try CloudKitDevelopmentLaunch.recordValidation()
                        let message = initialize
                            ? "Development record schema initialized. Inspect YaHerdRecordV1 and its payload field in the iCloud developer console before deployment. No application Herd store was opened."
                            : "Development model mapping and account validation succeeded. No schema records were uploaded; server schema deployment is not confirmed."
                        AppLaunchDiagnostics.record(
                            actualStorageMode: .cloudKitSchemaValidation
                        )
                        NSLog("yaHerd: %@", message)
                        return .developmentSchemaResult(message)
                    } catch {
                        let message = "Development schema validation failed: " + error.localizedDescription
                        AppLaunchDiagnostics.record(
                            actualStorageMode: .cloudKitDevelopmentBlocked,
                            startupError: message
                        )
                        return .developmentMirroringBlocked(message, storeURL)
                    }
                case .mirrored(let selectedHerdID):
                    if !CloudKitStoreAccountBinding.hasAccountBinding(at: storeURL) {
                        do {
                            try await CloudKitDevelopmentLaunch.ensureValidated()
                        } catch {
                            let message = "iCloud development schema validation failed. Check the signed iCloud account and development container. " + error.localizedDescription
                            AppLaunchDiagnostics.record(
                                actualStorageMode: .cloudKitDevelopmentBlocked, startupError: message
                            )
                            return .developmentMirroringBlocked(message, storeURL)
                        }
                    }
                    attemptedMirroring = true
                    persistence = try await openMirroredStores(
                        at: storeURL, allowLocalAdoption: allowLocalAdoption,
                        requestedHerdID: selectedHerdID,
                        authorization: authorization
                    )
                    storageMode = .cloudKitDevelopment
                }
                #else
                persistence = try await CoreDataAppPersistenceAssembly.load(
                    at: storeURL
                )
                storageMode = .local
                #endif
            }
            return .ready(Self.makeRuntime(
                persistence: persistence,
                storageMode: storageMode,
                activePreference: iCloudPreference
            ))
        } catch {
            // If an attempted mirror could not be authorized, do not discard
            // the owned local runtime. A corrupt or unbound cache is not adopted.
            if attemptedMirroring,
               let url = attemptedStoreURL,
               (error as? CloudKitStoreAccessError) != .storeRetirementFailed,
               let offline = try? await openOwnedStoreOffline(
                   at: url, preference: iCloudPreference, verifyOnAppearance: false
               ) {
                return .ready(offline)
            }
            if let protectionError = error as? CloudKitStoreAccessError {
                AppLaunchDiagnostics.record(actualStorageMode: .unavailable)
                return .accountProtectionBlocked(protectionError, attemptedStoreURL)
            }
            #if DEBUG && YAHERD_ICLOUD_DEVELOPMENT
            // The development build treats an import or activation
            // failure as an iCloud problem rather than a SQLite load failure.
            if iCloudPreference.isEnabled,
               let message = CloudKitDevelopmentLaunch.nonStorageStartupMessage(for: error) {
                AppLaunchDiagnostics.record(
                    actualStorageMode: .cloudKitDevelopmentBlocked,
                    startupError: message
                )
                return .developmentMirroringBlocked(message, attemptedStoreURL)
            }
            #endif
            let primaryError = error
            do {
                let persistence = try await CoreDataAppPersistenceAssembly.inMemoryRecovery()
                let startupMessage = """
                Persistent Core Data storage could not be opened. yaHerd is running in read-only recovery mode. Changes from this session will not be saved.

                Original error: \(primaryError.localizedDescription)
                """
                let dependencies = persistence.makeDependencies(
                    dataAccessMode: .recoveryReadOnly
                )
                AppLaunchDiagnostics.record(
                    actualStorageMode: .recovery,
                    startupError: startupMessage
                )
                return .ready(
                    AppRuntime(
                        persistenceLifetime: persistence,
                        dependencies: dependencies,
                        dataAccessMode: .recoveryReadOnly,
                        recoveryContext: RecoveryModeContext(
                            startupError: startupMessage, storeURL: attemptedStoreURL
                        ),
                        storageError: startupMessage,
                        herdSelection: persistence.currentHerdSelection,
                        herdDirectory: HerdDirectoryController(
                            repository: dependencies.herdRepository,
                            selection: persistence.currentHerdSelection
                        ),
                        remoteHistory: nil,
                        activePreference: iCloudPreference
                    )
                )
            } catch {
                let startupMessage = """
                Persistent Core Data storage could not be opened, and the in-memory Core Data recovery store could not be started. No data was loaded and changes are disabled.

                Primary store error: \(primaryError.localizedDescription)
                In-memory recovery error: \(error.localizedDescription)
                """
                AppLaunchDiagnostics.record(
                    actualStorageMode: .unavailable,
                    startupError: startupMessage
                )
                return .storageUnavailable(startupMessage)
            }
        }
    }


    @MainActor
    private static func openMirroredStores(
        at storeURL: URL, allowLocalAdoption: Bool, requestedHerdID: UUID? = nil,
        authorization: CloudMirroringAuthorization? = nil
    ) async throws -> CoreDataAppPersistenceAssembly {
        let assembly = try await CoreDataPersistenceAssembly.loadCloudKit(
            storeURL: storeURL, mirroringEnabled: true,
            allowLocalAdoption: allowLocalAdoption,
            authorization: authorization
        )
        return await resolveReadyHerd(using: assembly, requestedHerdID: requestedHerdID)
    }

    @MainActor
    private static func resolveReadyHerd(
        using assembly: CoreDataPersistenceAssembly, requestedHerdID: UUID? = nil,
        rememberAutomaticChoice: Bool = true
    ) async -> CoreDataAppPersistenceAssembly {
        let candidate = CoreDataAppPersistenceAssembly.resolveHerdForChoice(
            using: assembly, requestedHerdID: requestedHerdID,
            rememberAutomaticChoice: rememberAutomaticChoice
        )
        // Previously mirrored stores must withhold incomplete graphs from feature views.
        if candidate.currentHerdSelection.currentHerdID != nil {
            do {
                try await HerdImportReadiness.validateHomeReadiness(candidate)
            } catch {
                candidate.currentHerdSelection.deferCurrentHerdUntilImportReady()
            }
        }
        return candidate
    }

    @MainActor
    private static func makeRuntime(
        persistence: CoreDataAppPersistenceAssembly,
        storageMode: AppLaunchStorageMode,
        activePreference: ICloudStoragePreference,
        cloudStartupStatus: StorageStartupStatus? = nil
    ) -> AppRuntime {
        if persistence.herdImportState.blocksHerdAccess {
            persistence.currentHerdSelection.deferCurrentHerdUntilImportReady()
        }
        let dependencies = persistence.makeDependencies(dataAccessMode: .readWrite)
        AppLaunchDiagnostics.record(actualStorageMode: storageMode)
        #if DEBUG
        NSLog("yaHerd active storage mode: %@", storageMode.displayName)
        #endif
        let validateReadiness: (@MainActor (AccessibleHerd) async throws -> Void)?
        if storageMode == .cloudKitDevelopment || storageMode == .cloudKitProduction ||
            storageMode == .cloudKitPaused {
            validateReadiness = { herd in
                // Probe the exact selected root without changing live selection.
                try await HerdImportReadiness.validateHomeReadiness(
                    persistence.makeReadinessCandidate(for: herd)
                )
            }
        } else {
            validateReadiness = nil
        }
        let herdDirectory = HerdDirectoryController(
            repository: dependencies.herdRepository,
            selection: persistence.currentHerdSelection,
            validateReadiness: validateReadiness,
            readImportState: { persistence.herdImportState },
            rememberAutomaticChoice: cloudStartupStatus?.ownedStoreOffline != true
        )
        let remoteHistory = persistence.makeRemoteHistoryCoordinator(
            mutationCenter: dependencies.applicationMutationCenter,
            herdDirectory: herdDirectory
        )
        return AppRuntime(
            persistenceLifetime: persistence,
            dependencies: dependencies,
            dataAccessMode: .readWrite,
            recoveryContext: nil,
            storageError: nil,
            herdSelection: persistence.currentHerdSelection,
            herdDirectory: herdDirectory,
            remoteHistory: remoteHistory,
            activePreference: activePreference,
            cloudStartupStatus: cloudStartupStatus
        )
    }

}

private enum AppBootstrapState {
    case loading
    case restarting
    case restartRequired
    case ready(AppRuntime)
    case storageUnavailable(String)
    case accountProtectionBlocked(CloudKitStoreAccessError, URL?)
    case developmentMirroringBlocked(String, URL?)
    #if DEBUG
    case developmentSchemaResult(String)
    #endif
}

private struct AppRuntime {
    let id = UUID()
    // Retain the one Core Data assembly for the runtime lifetime. Presentation sees
    // only the persistence-neutral feature dependencies and access mode.
    let persistenceLifetime: any PersistenceAssembly
    let dependencies: AppDependencies
    let dataAccessMode: AppDataAccessMode
    let recoveryContext: RecoveryModeContext?
    let storageError: String?
    let herdSelection: AppCurrentHerdSelection
    let herdDirectory: HerdDirectoryController
    let remoteHistory: AppRemoteHistoryCoordinator?
    let activePreference: ICloudStoragePreference
    var cloudStartupStatus: StorageStartupStatus? = nil
}

private struct GraphVerificationTrigger: Equatable {
    let selection: HerdSelectionSnapshot
    let mutation: UInt64
    let activity: StorageActivitySnapshot
    let active: Bool
}

private struct RunningAppView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var invitations = HerdInvitationInbox.shared
    @StateObject private var tagColorLibrary: TagColorLibraryStore
    @StateObject private var recoveryModeController: RecoveryModeController
    @State private var storageActivity: StorageActivityController
    @State private var herdSharing: HerdSharingController
    @State private var herdAuthorization: SelectedHerdAuthorizationController
    private var herdDirectory: HerdDirectoryController { runtime.herdDirectory }

    private let runtime: AppRuntime
    private let applicationSettings: ApplicationSettings
    private let restartStorage: @MainActor () -> Void
    private let startupStatus: StorageStartupStatus?

    init(
        runtime: AppRuntime,
        applicationSettings: ApplicationSettings,
        restartStorage: @escaping @MainActor () -> Void,
        startupStatus: StorageStartupStatus? = nil
    ) {
        self.runtime = runtime
        self.applicationSettings = applicationSettings
        self.restartStorage = restartStorage
        self.startupStatus = startupStatus ?? runtime.cloudStartupStatus
        self._storageActivity = State(initialValue: StorageActivityController(
            assembly: runtime.persistenceLifetime, activePreference: runtime.activePreference,
            startupStatus: startupStatus ?? runtime.cloudStartupStatus, retryStorage: restartStorage
        ))
        self._herdSharing = State(initialValue: HerdSharingController(assembly: runtime.persistenceLifetime))
        self._herdAuthorization = State(initialValue: SelectedHerdAuthorizationController(
            assembly: runtime.persistenceLifetime, dataAccessMode: runtime.dataAccessMode
        ))
        self._tagColorLibrary = StateObject(
            wrappedValue: TagColorLibraryStore(
                repository: runtime.dependencies.tagColorRepository
            )
        )
        self._recoveryModeController = StateObject(
            wrappedValue: RecoveryModeController(
                context: runtime.recoveryContext ?? RecoveryModeContext(
                    startupError: "Recovery mode is not active."
                ),
                automaticallyRefreshDiagnostics: false
            )
        )
    }

    private var navigationRestorationValidator: RepositoryAppNavigationRestorationValidator {
        RepositoryAppNavigationRestorationValidator(
            herdRepository: runtime.dependencies.herdRepository,
            selection: runtime.herdSelection,
            animalRepository: runtime.dependencies.animalFeatureDependencies.detailRepository,
            pastureRepository: runtime.dependencies.pastureFeatureDependencies.existenceChecker,
            fieldCheckRepository: runtime.dependencies.fieldCheckFeatureDependencies.sessionDetailRepository,
            workingRepository: runtime.dependencies.workingSessionFeatureDependencies.sessionDetailRepository
        )
    }

    var body: some View {
        RootAppView(
            storageError: runtime.storageError,
            dataAccessMode: runtime.dataAccessMode,
            navigationRestorationValidator: navigationRestorationValidator,
            navigationMutationRevision: runtime.dependencies.applicationMutationCenter.currentSequence,
            restartStorage: restartStorage
        )
            .environment(applicationSettings)
            .environment(runtime.herdSelection)
            .environment(herdDirectory)
            .environment(storageActivity)
            .environment(herdSharing)
            .environment(herdAuthorization)
            .environmentObject(tagColorLibrary)
            .environment(\.appDataAccessMode, runtime.dataAccessMode)
            .environment(
                \.recoveryModeController,
                runtime.dataAccessMode.isRecoveryMode ? recoveryModeController : nil
            )
            .environment(\.homeFeatureDependencies, runtime.dependencies.homeFeatureDependencies)
            .environment(\.animalFeatureDependencies, runtime.dependencies.animalFeatureDependencies)
            .environment(\.pastureFeatureDependencies, runtime.dependencies.pastureFeatureDependencies)
            .environment(\.fieldCheckFeatureDependencies, runtime.dependencies.fieldCheckFeatureDependencies)
            .environment(
                \.workingSessionFeatureDependencies,
                runtime.dependencies.workingSessionFeatureDependencies
            )
            .task(id: GraphVerificationTrigger(
                selection: runtime.herdSelection.snapshot,
                mutation: runtime.dependencies.applicationMutationCenter.currentSequence,
                activity: storageActivity.snapshot,
                active: scenePhase == .active
            )) {
                await herdSharing.verifyGraph(
                    enabled: !runtime.dataAccessMode.isRecoveryMode &&
                        runtime.herdSelection.currentHerdID != nil &&
                        storageActivity.snapshot.cloud != nil &&
                        storageActivity.snapshot.cloud?.accessState.blocksHerdAccess == false &&
                        scenePhase == .active
                )
            }
            .onChange(of: startupStatus, initial: true) { _, status in
                storageActivity.startupStatus = status
            }
            .onChange(of: invitations.importingIdentities, initial: true) { _, _ in
                reconcileInvitations()
            }
            .onChange(of: herdDirectory.herds) { _, _ in
                herdAuthorization.refresh()
                reconcileInvitations()
            }
            .onChange(of: storageActivity.snapshot.cloud?.requiresOwnedStoreFallback, initial: true) { _, required in
                if required == true { restartStorage() }
            }
            .onChange(of: storageActivity.snapshot.cloud?.accessState) { _, state in
                herdAuthorization.refresh()
                if state?.blocksHerdAccess == true {
                    invitations.clearAvailability()
                    herdSharing.presentation = nil
                    herdSharing.errorMessage = nil
                    herdDirectory.refresh(reportErrors: false)
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active, !runtime.dataAccessMode.isRecoveryMode,
                      let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly,
                      persistence.usesReplication else { return }
                // Transfers are asynchronous and never own the local store
                // lifecycle. The session coalesces overlapping scene requests.
                while !Task.isCancelled {
                    await persistence.synchronizeReplication()
                    do { try await Task.sleep(for: .seconds(15)) }
                    catch { return }
                }
            }
            .onChange(of: storageActivity.snapshot.lastLocalSave) { _, _ in
                guard scenePhase == .active,
                      let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly,
                      persistence.usesReplication else { return }
                Task { @MainActor in await persistence.synchronizeReplication() }
            }
            .onChange(of: runtime.dependencies.applicationMutationCenter.currentSequence) { _, _ in
                herdAuthorization.refresh()
                guard !runtime.dataAccessMode.isRecoveryMode,
                      runtime.herdSelection.currentHerdID != nil else { return }
                tagColorLibrary.refresh()
            }
            .onChange(of: runtime.herdSelection.selectionRevision) { _, _ in
                herdAuthorization.refresh()
                tagColorLibrary.resetForHerdChange()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: CoreDataPersistentContainer.remoteStoreChangeNotification
                ).receive(on: DispatchQueue.main)
            ) { _ in
                // Mirrored data changes are processed by the single history
                // consumer, which refreshes inventory before publication.
                guard !runtime.dataAccessMode.isRecoveryMode,
                      runtime.remoteHistory == nil else { return }
                herdDirectory.refresh(reportErrors: false)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: CoreDataPersistentContainer.herdImportStateChanged
                ).receive(on: DispatchQueue.main)
            ) { _ in
                guard !runtime.dataAccessMode.isRecoveryMode else { return }
                herdDirectory.refresh(reportErrors: false)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: CoreDataPersistentContainer.storageActivityChanged
                ).receive(on: DispatchQueue.main)
            ) { _ in
                storageActivity.refresh()
                herdAuthorization.refresh()
                reconcileInvitations()
            }
            .task {
                storageActivity.refresh()
                herdAuthorization.refresh()
                guard !runtime.dataAccessMode.isRecoveryMode else { return }
                herdDirectory.refresh(reportErrors: false)
                (runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly)?.reverifyDeferredAccount()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    (runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly)?.reverifyDeferredAccount()
                    storageActivity.refresh()
                    herdAuthorization.refresh()
                    if !runtime.dataAccessMode.isRecoveryMode {
                        herdDirectory.refresh(reportErrors: false)
                        runtime.remoteHistory?.requestProcessing()
                        reconcileInvitations()
                    }
                    if runtime.herdSelection.currentHerdID != nil {
                        tagColorLibrary.refresh()
                    }
                }
            }
    }

    private func reconcileInvitations() {
        guard !invitations.importingIdentities.isEmpty,
              let persistence = runtime.persistenceLifetime as? CoreDataAppPersistenceAssembly,
              herdDirectory.refresh(reportErrors: false) else { return }
        let roots = herdDirectory.herds.filter { $0.category == .shared }.compactMap(\.rootIdentity)
        if let imported = try? persistence.importedInvitationRoots(
            identities: invitations.importingIdentities, roots: roots
        ) {
            invitations.reconcileImported(imported)
        }
    }
}

/// Scene restoration is durable state, not part of the ephemeral recovery graph.
/// In recovery we neither read/validate the stored snapshot against a temporary
/// Herd nor write any transient navigation routes back into SceneStorage.
@MainActor
enum AppNavigationSceneStorageAccess {
    static func restore(
        navigation: AppNavigationState,
        from payload: String,
        using validator: any AppNavigationRestorationValidating,
        dataAccessMode: AppDataAccessMode
    ) -> AppNavigationRestoreOutcome? {
        guard !dataAccessMode.isRecoveryMode else { return nil }
        return navigation.restorePreservingStoredSnapshot(
            from: payload,
            using: validator
        )
    }

    /// Home may be visible before a remembered CloudKit Herd imports.
    /// On its first activation, validate the original scene payload against
    /// that Herd instead of replacing it with empty navigation.
    static func restoreForSelectedHerd(
        navigation: AppNavigationState,
        selectedHerdID: UUID?,
        selectedHerdRootIdentity: URL?,
        from payload: String,
        using validator: any AppNavigationRestorationValidating,
        dataAccessMode: AppDataAccessMode
    ) -> AppNavigationRestoreOutcome? {
        navigation.selectedHerdID = selectedHerdID
        navigation.selectedHerdRootIdentity = selectedHerdRootIdentity
        return restore(
            navigation: navigation,
            from: payload,
            using: validator,
            dataAccessMode: dataAccessMode
        )
    }

    /// The first selection itself is not a user navigation decision. While
    /// record validation is pending, only an actual subsequent navigation
    /// change may replace the previously saved scene payload.
    static func shouldPersistNavigation(
        snapshot: AppNavigationSnapshot,
        deferredBaseline: AppNavigationSnapshot?,
        isRestorationDeferred: Bool
    ) -> Bool {
        !isRestorationDeferred || snapshot != deferredBaseline
    }

    static func payload(
        for navigation: AppNavigationState,
        dataAccessMode: AppDataAccessMode
    ) -> String? {
        guard !dataAccessMode.isRecoveryMode else { return nil }
        return navigation.restorationPayload()
    }
}

private struct RootAppView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(StorageActivityController.self) private var storageActivity
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(HerdDirectoryController.self) private var herdDirectory

    let storageError: String?
    let dataAccessMode: AppDataAccessMode
    let navigationRestorationValidator: any AppNavigationRestorationValidating
    let navigationMutationRevision: UInt64
    let restartStorage: @MainActor () -> Void

    @State private var showsStorageError: Bool
    @State private var navigation = AppNavigationState()
    @State private var hasRestoredNavigation = false
    @State private var navigationRestorationDeferred = false
    @State private var deferredNavigationBaseline: AppNavigationSnapshot?
    @SceneStorage("navigation.restoration.v1") private var navigationRestorationPayload = ""

    // An independent local fallback must not overwrite the cloud Herd's
    // remembered navigation. Its current session still navigates normally.
    private var preservesCloudNavigation: Bool {
        if storageActivity.startupStatus?.ownedStoreOffline == true {
            return herdSelection.hasRememberedHerd && !herdSelection.isRememberedSelection
        }
        return storageActivity.startupStatus?.attemptedPreference.usesSeparateStore == true
    }

    // Reattachment retires the whole runtime, not only its visible tab.
    // A Herd or Search destination may keep an editor or a local sheet alive
    // after switching to Home. Let each stack return to its root normally
    // rather than removing it without its own save/discard handling.
    private var canAutomaticallyResumeMirroring: Bool {
        storageActivity.startupStatus?.canResumeMirroring == true &&
            scenePhase == .active && navigation.selectedTab == .home &&
            navigation.isHomeRootVisible &&
            navigation.herdRouter.path.isEmpty && navigation.herdRouter.searchPath.isEmpty &&
            navigation.presentedSheet == nil && navigation.fullScreenWorkflow == nil &&
            (hasRestoredNavigation || herdSelection.currentHerdID == nil) &&
            UIApplication.shared.connectedScenes.count <= 1
    }

    init(
        storageError: String?,
        dataAccessMode: AppDataAccessMode,
        navigationRestorationValidator: any AppNavigationRestorationValidating,
        navigationMutationRevision: UInt64,
        restartStorage: @escaping @MainActor () -> Void
    ) {
        self.restartStorage = restartStorage
        self.storageError = storageError
        self.dataAccessMode = dataAccessMode
        self.navigationRestorationValidator = navigationRestorationValidator
        self.navigationMutationRevision = navigationMutationRevision
        self._showsStorageError = State(
            initialValue: storageError != nil && !dataAccessMode.isRecoveryMode
        )
    }

    var body: some View {
        Group {
            if !dataAccessMode.isRecoveryMode && herdSelection.currentHerdID != nil && (
                !hasRestoredNavigation || navigation.selectedHerdID != herdSelection.currentHerdID ||
                navigation.selectedHerdRootIdentity != herdSelection.selectedRootIdentity
            ) {
                ProgressView("Opening Herd…")
            } else {
                MainTabView()
                    // Discard old Herd drafts and async state even after A → B → A.
                    .id(herdSelection.selectionRevision)
            }
        }
            .environment(navigation)
            .task(id: canAutomaticallyResumeMirroring) {
                guard !Task.isCancelled, canAutomaticallyResumeMirroring else { return }
                restartStorage()
            }
            .onChange(of: storageActivity.restartRequested) { _, requested in
                guard requested else { return }
                navigation.resetForHerdChange(
                    to: herdSelection.currentHerdID,
                    rootIdentity: herdSelection.selectedRootIdentity,
                    force: true
                )
                if !preservesCloudNavigation { navigationRestorationPayload = "" }
                restartStorage()
            }
            .task(id: scenePhase == .active && navigation.presentedSheet != .settings &&
                      storageActivity.startupStatus?.showingLocalHerds != false &&
                      herdDirectory.hasPendingStartupRestoration) {
                guard scenePhase == .active, navigation.presentedSheet != .settings,
                      storageActivity.startupStatus?.showingLocalHerds != false,
                      !dataAccessMode.isRecoveryMode, herdDirectory.hasPendingStartupRestoration else { return }
                // Let an explicit Settings draft take precedence over automatic
                // startup selection. Resume restoration when Settings closes.
                while herdDirectory.hasPendingStartupRestoration && !Task.isCancelled {
                    await herdDirectory.restoreStartupHerdIfReady()
                    guard herdDirectory.hasPendingStartupRestoration else { break }
                    do {
                        try await Task.sleep(for: .seconds(5))
                    } catch {
                        break
                    }
                }
            }
            .task {
                guard !hasRestoredNavigation else { return }
                guard dataAccessMode.isRecoveryMode || herdSelection.currentHerdID != nil else {
                    // Preserve the original scene payload until an accessible
                    // Herd has been selected and its records can be validated.
                    return
                }
                restoreInitialNavigation(for: herdSelection.currentHerdID)
            }
            .onChange(of: herdSelection.selectionRevision) { _, _ in
                if !hasRestoredNavigation, !dataAccessMode.isRecoveryMode {
                    guard let selectedHerdID = herdSelection.currentHerdID else { return }
                    // The first selection after pending import is delayed
                    // startup, not a switch away from an open Herd.
                    restoreInitialNavigation(for: selectedHerdID)
                    return
                }
                navigation.resetForHerdChange(
                    to: herdSelection.currentHerdID,
                    rootIdentity: herdSelection.selectedRootIdentity,
                    force: true
                )
                hasRestoredNavigation = true
                navigationRestorationDeferred = false
                deferredNavigationBaseline = nil
                if !preservesCloudNavigation,
                   let payload = AppNavigationSceneStorageAccess.payload(
                    for: navigation,
                    dataAccessMode: dataAccessMode
                ) {
                    navigationRestorationPayload = payload
                }
            }
            .onChange(of: navigation.snapshot) { _, newSnapshot in
                guard hasRestoredNavigation, !dataAccessMode.isRecoveryMode,
                      !preservesCloudNavigation else { return }

                guard AppNavigationSceneStorageAccess.shouldPersistNavigation(
                    snapshot: newSnapshot,
                    deferredBaseline: deferredNavigationBaseline,
                    isRestorationDeferred: navigationRestorationDeferred
                ) else { return }

                // Explicit navigation may replace a deferred snapshot; the
                // automatic first Herd activation itself must not.
                navigationRestorationDeferred = false
                deferredNavigationBaseline = nil
                guard let payload = AppNavigationSceneStorageAccess.payload(
                    for: navigation,
                    dataAccessMode: dataAccessMode
                ) else { return }
                navigationRestorationPayload = payload
            }
            .onChange(of: navigationMutationRevision) { _, _ in
                guard hasRestoredNavigation, !dataAccessMode.isRecoveryMode else { return }

                if navigationRestorationDeferred {
                    retryDeferredNavigationRestoration()
                    return
                }
                navigation.revalidateIdentityBoundState(using: navigationRestorationValidator)
                if !preservesCloudNavigation,
                   let payload = AppNavigationSceneStorageAccess.payload(
                    for: navigation,
                    dataAccessMode: dataAccessMode
                ) {
                    navigationRestorationPayload = payload
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: CoreDataPersistentContainer.remoteStoreChangeNotification
                ).receive(on: DispatchQueue.main)
            ) { _ in
                // Stage 3 retries only a pending scene restoration; broad remote
                // feature invalidation belongs to the later history work.
                retryDeferredNavigationRestoration()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    retryDeferredNavigationRestoration()
                }
            }
            .onOpenURL { url in
                navigation.handle(url: url, using: navigationRestorationValidator)
            }
            .alert("Storage Error", isPresented: $showsStorageError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(storageError ?? "Persistent storage could not be opened.")
            }
    }

    @MainActor
    private func restoreInitialNavigation(for selectedHerdID: UUID?) {
        if preservesCloudNavigation {
            navigation.resetForHerdChange(
                to: selectedHerdID, rootIdentity: herdSelection.selectedRootIdentity, force: true
            )
            hasRestoredNavigation = true
            return
        }
        let outcome = AppNavigationSceneStorageAccess.restoreForSelectedHerd(
            navigation: navigation,
            selectedHerdID: selectedHerdID,
            selectedHerdRootIdentity: herdSelection.selectedRootIdentity,
            from: navigationRestorationPayload,
            using: navigationRestorationValidator,
            dataAccessMode: dataAccessMode
        )
        hasRestoredNavigation = true
        guard let outcome else { return }

        navigationRestorationDeferred = outcome == .deferredValidation
        deferredNavigationBaseline = navigationRestorationDeferred ? navigation.snapshot : nil
        guard outcome == .applied,
              let payload = AppNavigationSceneStorageAccess.payload(
                for: navigation,
                dataAccessMode: dataAccessMode
              ) else { return }
        navigationRestorationPayload = payload
    }

    @MainActor
    private func retryDeferredNavigationRestoration() {
        guard hasRestoredNavigation,
              navigationRestorationDeferred,
              !dataAccessMode.isRecoveryMode,
              let activeHerdID = herdSelection.currentHerdID,
              navigation.selectedHerdID == activeHerdID,
              navigation.selectedHerdRootIdentity == herdSelection.selectedRootIdentity else { return }

        let outcome = navigation.restorePreservingStoredSnapshot(
            from: navigationRestorationPayload,
            using: navigationRestorationValidator
        )
        navigationRestorationDeferred = outcome == .deferredValidation
        guard outcome == .applied,
              let payload = AppNavigationSceneStorageAccess.payload(
                  for: navigation,
                  dataAccessMode: dataAccessMode
              ) else { return }
        deferredNavigationBaseline = nil
        navigationRestorationPayload = payload
    }
}

/// Explicitly opened from Settings; never replaces the launch interface.
struct StartupStorageDiagnosticsView: View {
    @StateObject private var recovery: RecoveryModeController

    init(message: String, storeURL: URL?) {
        _recovery = StateObject(wrappedValue: RecoveryModeController(
            context: RecoveryModeContext(
                startupError: message, hasInMemoryStore: false, storeURL: storeURL
            ),
            automaticallyRefreshDiagnostics: false
        ))
    }

    var body: some View {
        RecoveryModeView(controller: recovery)
            .task { recovery.refreshDiagnostics() }
            .settingsSaveAndCloseToolbar()
    }
}

private struct StartupStorageFailureView: View {
    let message: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("Storage Unavailable", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text("yaHerd could not open persistent storage or start an in-memory recovery store.")
            } actions: {
                VStack(alignment: .leading, spacing: 12) {
                    Text("No data was loaded. Changes are disabled for this launch.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal)
            }
            .navigationTitle("yaHerd")
        }
    }
}

#if DEBUG
/// Debug permits development mirroring after user consent.
/// Schema commands remain explicit developer-only operations.
enum CloudKitDevelopmentLaunch: Equatable {
    case disabled
    case schemaValidation(initialize: Bool)
    case mirrored(selectedHerdID: UUID?)

    static func hasSchemaCommand(_ environment: [String: String]) -> Bool {
        environment["YAHERD_CREATE_ICLOUD_DEV_SCHEMA"] == "1" ||
            environment["YAHERD_VALIDATE_ICLOUD_SCHEMA"] == "1"
    }

    static func resolve(
        enabled: Bool, environment: [String: String]
    ) throws -> Self {
        guard enabled else { return .disabled }
        let initialize = environment["YAHERD_CREATE_ICLOUD_DEV_SCHEMA"] == "1"
        if initialize || environment["YAHERD_VALIDATE_ICLOUD_SCHEMA"] == "1" {
            return .schemaValidation(initialize: initialize)
        }
        if let rawHerdID = environment["YAHERD_SELECTED_ICLOUD_HERD_ID"] {
            guard let selectedHerdID = UUID(uuidString: rawHerdID) else {
                throw CloudKitDevelopmentLaunchError.invalidSelectedHerdID
            }
            return .mirrored(selectedHerdID: selectedHerdID)
        }
        return .mirrored(selectedHerdID: nil)
    }

    // A successful validation belongs to the exact model and container,
    // not to a particular storage route or transient Xcode launch environment.
    private static let validationKey = "development.cloudKit.schemaValidation.v1"

    static func recordValidation() throws {
        UserDefaults.standard.set(
            try CoreDataPersistentContainer.developmentSchemaFingerprint(),
            forKey: validationKey
        )
    }

    static func ensureValidated() async throws {
        let fingerprint = try CoreDataPersistentContainer.developmentSchemaFingerprint()
        guard UserDefaults.standard.string(forKey: validationKey) != fingerprint else { return }
        // This is a signed disposable-store dry run after explicit activation.
        // Never initialize or deploy a schema automatically.
        try await CoreDataPersistentContainer.runDevelopmentSchemaValidation(initialize: false)
        try recordValidation()
    }

    static func nonStorageStartupMessage(for error: Error) -> String? {
        if let configurationError = error as? CloudKitDevelopmentLaunchError {
            return configurationError.localizedDescription
        }
        if error as? HerdRepositoryError == .missingHerd {
            return "The selected or default Herd is not available yet. It may still " +
                "be importing. No replacement Herd was created. Relaunch yaHerd " +
                "to check again."
        }
        if error is CoreDataHerdMappingError {
            return "A Herd is missing required fields. Its import may be " +
                "incomplete. No data was changed. Relaunch yaHerd to check again."
        }
        if error is CoreDataAppHerdBootstrapError {
            return "More than one owned Herd exists. Automatic development " +
                "selection cannot choose one; no Herd data was changed."
        }
        if let readError = error as? CoreDataReadModelError {
            if case .invalidHerdOwnership(
                let entity, let id, let expected, let actual
            ) = readError {
                return "Cannot open imported \(entity) \(id): Herd link is " +
                    "\(actual?.uuidString ?? "missing"), expected \(expected.uuidString). " +
                    "No records were changed."
            }
            return "The imported Herd cannot safely open: \(readError.localizedDescription) " +
                "No data was changed. Check the development iCloud records and ownership."
        }
        if let persistenceError = error as? CoreDataPersistenceError {
            switch persistenceError {
            case .duplicateApplicationID:
                return "Duplicate application IDs prevent safe Herd selection. " +
                    "No Herd was selected or modified. Resolve the duplicate " +
                    "identity before using development iCloud mirroring."
            case .unresolvedHerdStore:
                return "The selected Herd's owning persistent store could not " +
                    "be resolved. No Herd was selected or modified."
            default:
                break
            }
        }
        return nil
    }
}

enum CloudKitDevelopmentLaunchError: LocalizedError, Equatable {
    case invalidSelectedHerdID

    var errorDescription: String? {
        switch self {
        case .invalidSelectedHerdID:
            return "YAHERD_SELECTED_ICLOUD_HERD_ID must be an existing Herd UUID. " +
                "Use it only with a signed Debug build to select a " +
                "specific owned or shared Herd. No Herd records were changed."
        }
    }
}
#endif

/// The same graph readiness policy applies to development and production.
enum HerdImportReadiness {
    @MainActor
    static func validateHomeReadiness(
        _ persistence: CoreDataAppPersistenceAssembly
    ) async throws {
        let home = persistence.makeDependencies(
            dataAccessMode: .readWrite
        ).homeFeatureDependencies
        _ = try await LoadHomeUseCase(
            dashboardRepository: home.dashboardQueryReader,
            fieldCheckRepository: home.homeFieldCheckQueryReader,
            workingRepository: home.homeWorkingQueryReader
        ).execute(configuration: DashboardConfiguration())
    }

    static func isImportPending(_ error: Error) -> Bool {
        if (error as? HerdRepositoryError) == .missingHerd
            || error is CoreDataHerdMappingError {
            return true
        }
        // Only a missing Herd link is an expected partially imported graph.
        // An explicit other-Herd link is a real isolation violation.
        if let readError = error as? CoreDataReadModelError,
           case .invalidHerdOwnership(_, _, _, let actualHerdID) = readError {
            return actualHerdID == nil
        }
        if let persistenceError = error as? CoreDataPersistenceError,
           case .missingApplicationID = persistenceError {
            return true
        }
        if let animalError = error as? CoreDataAnimalRepositoryError {
            switch animalError {
            case .missingHealthDate, .missingHealthAnimalRelationship,
                 .missingPregnancyAnimalRelationship, .missingTagAssignmentDate,
                 .missingAnimalTagNumber, .missingAnimalEditorRevision,
                 .missingAnimalHerdRelationship, .missingAnimalBirthDate,
                 .missingPregnancyDate, .missingMovementDate,
                 .missingMovementAnimalRelationship, .missingStatusHistoryDate,
                 .missingStatusHistoryAnimalRelationship:
                return true
            case .invalidAnimalStatusRawValue(_, let value),
                 .invalidStatusHistoryRawValue(_, let value):
                return value == nil
            default:
                return false
            }
        }
        if let fieldCheckError = error as? CoreDataFieldCheckMappingError {
            switch fieldCheckError {
            case .missingFindingSession, .missingAnimalCheckSession,
                 .missingFindingDate, .missingSessionStartDate, .missingAnimalIDSnapshot:
                return true
            case .invalidFindingType(_, let value), .invalidFindingStatus(_, let value),
                 .invalidAnimalType(_, let value):
                return value == nil
            default:
                return false
            }
        }
        if let workingError = error as? CoreDataWorkingMappingError {
            switch workingError {
            case .missingQueueAnimalID, .missingTreatmentDate, .missingSessionDate:
                return true
            case .invalidSessionStatus(_, let value), .invalidQueueStatus(_, let value):
                return value == nil
            default:
                return false
            }
        }
        if let workingError = error as? CoreDataWorkingRepositoryError {
            switch workingError {
            case .missingTreatmentSession, .missingQueueSession:
                return true
            case .invalidHerdOwnership(_, _, let actual),
                 .invalidSessionRelationship(_, _, let actual):
                return actual == nil
            default:
                return false
            }
        }
        if let tagError = error as? CoreDataTagColorRepositoryError {
            switch tagError {
            case .missingTagAnimal, .missingName, .missingCreatedAt, .missingUpdatedAt:
                return true
            }
        }
        return false
    }
}
