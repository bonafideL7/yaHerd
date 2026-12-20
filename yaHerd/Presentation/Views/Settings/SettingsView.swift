//
//  SettingsView.swift
//  yaHerd
//

import Foundation
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(\.recoveryModeController) private var recoveryModeController
    @Environment(HerdDirectoryController.self) private var herdDirectory: HerdDirectoryController?
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?

    private var herdDirectorySubtitle: String {
        if !dataAccessMode.isRecoveryMode,
           storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess != true,
           let herd = herdDirectory?.selectedHerd {
            return "Current: \(herd.name)"
        }
        return "Choose, create or join a Herd."
    }

    var body: some View {
        List {
            if dataAccessMode.isRecoveryMode {
                Section("Storage Recovery") {
                    Button {
                        recoveryModeController?.isPresentingCenter = true
                    } label: {
                        SettingsRow(
                            title: "Recovery Mode — Read Only",
                            subtitle: "Changes cannot be saved. Export diagnostics or attempt store repair.",
                            systemImage: "externaldrive.badge.exclamationmark"
                        )
                    }

                    Text("Data editing is disabled for this launch.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Setup") {
                NavigationLink {
                    HerdDirectoryView()
                } label: {
                    SettingsRow(
                        title: "Herds",
                        subtitle: herdDirectorySubtitle,
                        systemImage: "square.stack.3d.up"
                    )
                }

                NavigationLink {
                    DashboardRulesView()
                } label: {
                    SettingsRow(
                        title: "Dashboard",
                        subtitle: "Configure dashboard visibility.",
                        systemImage: "gauge.with.dots.needle.67percent"
                    )
                }

                NavigationLink {
                    HerdSetupView()
                } label: {
                    SettingsRow(
                        title: "Herd Settings",
                        subtitle: "Configure tag colors and animal record behavior.",
                        systemImage: "tag"
                    )
                }
                .disabled(herdDirectory?.selectedHerdID == nil && !dataAccessMode.isRecoveryMode)

                NavigationLink {
                    PastureDefaultsView()
                } label: {
                    SettingsRow(
                        title: "Pasture",
                        subtitle: "Set default stocking and usable acreage assumptions.",
                        systemImage: "leaf"
                    )
                }
            }

            Section("Storage") {
                StorageActivityLink()
                if !dataAccessMode.isRecoveryMode {
                    NavigationLink {
                        HerdBackupView()
                    } label: {
                        SettingsRow(
                            title: "Backup & Restore",
                            subtitle: "Save or recover owned Herd records.",
                            systemImage: "externaldrive"
                        )
                    }
                }
            }

            Section("About") {
                NavigationLink {
                    AboutYaHerdView()
                } label: {
                    SettingsRow(
                        title: "About yaHerd",
                        subtitle: "Version, privacy, and acknowledgements.",
                        systemImage: "info.circle"
                    )
                }
            }
        }
        .navigationTitle("Settings")
        .settingsSaveAndCloseToolbar()
    }
}

private struct StorageActivityLink: View {
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?
    @Environment(ApplicationSettings.self) private var applicationSettings
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(HerdDirectoryController.self) private var herdDirectory: HerdDirectoryController?

    private var status: StorageStatusPresentation {
        StorageStatusPresentation.resolve(
            activity: storageActivity?.snapshot,
            isRecovery: dataAccessMode.isRecoveryMode,
            inventory: herdDirectory?.inventoryState,
            startupStatus: storageActivity?.startupStatus,
            isPaused: storageActivity?.activePreference.isPaused == true
        )
    }

    private var hasRecordIssues: Bool {
        (herdDirectory?.observedIntegrityConflicts ?? 0) > 0 ||
            (herdDirectory?.observedIncompleteRecords ?? 0) > 0
    }

    private var subtitle: String {
        if status.requiresAttention { return status.title }
        if storageActivity?.requiresRestart(for: applicationSettings.iCloudStoragePreference) == true {
            return "Change saved — restart required"
        }
        if hasRecordIssues { return "Records need attention" }
        return status.title
    }

    var body: some View {
        NavigationLink {
            StorageActivityView()
        } label: {
            SettingsRow(
                title: "Storage & iCloud",
                subtitle: subtitle,
                systemImage: status.requiresAttention || hasRecordIssues ? "exclamationmark.icloud" : "icloud"
            )
        }
    }
}

private struct StorageActivityView: View {
    @Environment(ApplicationSettings.self) private var applicationSettings
    @State private var showsEnableICloud = false
    @State private var showsDisableICloud = false
    @State private var showsRestartNotice = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?
    @Environment(HerdDirectoryController.self) private var herdDirectory: HerdDirectoryController?

    private var preference: ICloudStoragePreference {
        applicationSettings.iCloudStoragePreference
    }
    private var restartRequired: Bool {
        !dataAccessMode.isRecoveryMode &&
            storageActivity?.requiresRestart(for: preference) == true
    }
    private var isMirroring: Bool {
        let mode = AppLaunchDiagnostics.snapshot().actualStorageMode
        return mode == .cloudKitDevelopment || mode == .cloudKitProduction
    }
    private var isPaused: Bool {
        AppLaunchDiagnostics.snapshot().actualStorageMode == .cloudKitPaused
    }

    private var status: StorageStatusPresentation {
        StorageStatusPresentation.resolve(
            activity: storageActivity?.snapshot,
            isRecovery: dataAccessMode.isRecoveryMode,
            inventory: herdDirectory?.inventoryState,
            startupStatus: storageActivity?.startupStatus,
            isPaused: isPaused
        )
    }

    var body: some View {
        List {
            syncSection
            if !dataAccessMode.isRecoveryMode,
               storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess == false,
               let herdDirectory,
               herdDirectory.observedIntegrityConflicts > 0 || herdDirectory.observedIncompleteRecords > 0 {
                Section {
                    Label("Records need attention", systemImage: "exclamationmark.triangle")
                    Text("Some records are incomplete or inconsistent. Allow downloads to finish and review affected records before making corrections. See Synchronization Details for more information.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink("Synchronization Details") {
                    StorageDiagnosticsView()
                }
            }
        }
        .navigationTitle("Storage & iCloud")
        .navigationBarBackButtonHidden(restartRequired)
        .toolbar {
            if restartRequired {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.left") {
                        showsRestartNotice = true
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .settingsSaveAndCloseToolbar()
        .alert("Restart Required", isPresented: $showsRestartNotice) {
            Button("OK") { dismiss() }
        } message: {
            Text("Your synchronization setting is saved. It will not take effect until yaHerd is restarted.")
        }
        .confirmationDialog("Enable iCloud", isPresented: $showsEnableICloud, titleVisibility: .visible) {
            Button("Sync This Device’s Herds") {
                applicationSettings.iCloudStoragePreference = .syncLocalData
            }
            Button("Connect to Existing iCloud Herds") {
                applicationSettings.iCloudStoragePreference = .connectToExisting
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sync This Device’s Herds: Authorize yaHerd to upload your local Herds to the Apple Account signed in to iCloud and download its existing Herds. Choose this only for your own local data. Independently created Herds remain separate.\n\nConnect to Existing iCloud Herds: Download the existing iCloud Herds. This device’s local records are kept separately and are not uploaded or merged.")
        }
        .confirmationDialog("Turn Off iCloud Sync?", isPresented: $showsDisableICloud, titleVisibility: .visible) {
            Button("Turn Off Sync") { applicationSettings.iCloudStoragePreference = preference.paused }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("On the next launch, owned records remain on this device. Shared Herds from other owners will not be available. Verify recent changes on another device first; local changes may not have reached iCloud. The original Apple Account is required to resume synchronization, not to open owned local records. Turning sync back on resumes the same stores.")
        }
    }

    private var syncSection: some View {
        Section {
            Toggle("iCloud Sync", isOn: Binding(
                get: { preference.isEnabled },
                set: { enabled in
                    if enabled {
                        if preference.isPaused {
                            applicationSettings.iCloudStoragePreference = preference.resumed
                        } else {
                            showsEnableICloud = true
                        }
                    } else if isMirroring ||
                                (storageActivity?.startupStatus?.canCancelActivation == false && preference.isEnabled) {
                        showsDisableICloud = true
                    } else {
                        applicationSettings.iCloudStoragePreference = isPaused ? preference.paused : .localOnly
                    }
                }
            ))
            .disabled(dataAccessMode.isRecoveryMode || !ICloudStoragePreference.isSupportedByBuild ||
                      (storageActivity?.startupStatus?.isChecking == true &&
                       storageActivity?.startupStatus?.showingLocalHerds != true))
            if restartRequired {
                Label("Restart required", systemImage: "arrow.clockwise")
                Text("Tap the checkmark to apply your saved setting. If you go back, the change will apply the next time you restart yaHerd.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label(status.title, systemImage: status.symbol)
                    .foregroundStyle(.primary)
                Text(status.guidance)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let cloud = storageActivity?.snapshot.cloud, !dataAccessMode.isRecoveryMode {
                LabeledContent("Last successful sync") {
                    if let date = cloud.lastSuccessfulSynchronization {
                        Text(date, format: .dateTime.month().day().year().hour().minute())
                    } else {
                        Text(cloud.accountVerificationDeferred ? "Not verified" : "None yet")
                    }
                }
            }
            if !restartRequired, preference.isEnabled, !dataAccessMode.isRecoveryMode {
                if storageActivity?.isRetrying == true {
                    ProgressView("Retrying synchronization")
                } else if let retryTitle = status.retryTitle {
                    Button(retryTitle) {
                        storageActivity?.retryPendingStorage()
                    }
                }
            }
        } header: {
            Text("Synchronization")
        } footer: {
            if !ICloudStoragePreference.isSupportedByBuild {
                Text("This build does not support iCloud synchronization.")
            } else {
                Text("iCloud is optional. Changes to this setting take effect after restarting yaHerd.")
            }
        }
    }
}

/// Detailed observations are available on demand, not required for routine use.
private struct StorageDiagnosticsView: View {
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?
    @Environment(HerdDirectoryController.self) private var herdDirectory: HerdDirectoryController?

    private var isPaused: Bool {
        storageActivity?.activePreference.isPaused == true
    }

    var body: some View {
        List {
            if let startup = storageActivity?.startupStatus {
                Section("Storage status") {
                    Text(startup.message)
                    if !startup.isChecking && !startup.showingLocalHerds {
                        NavigationLink("Storage File Diagnostics") {
                            StartupStorageDiagnosticsView(message: startup.message, storeURL: startup.storeURL)
                        }
                    }
                }
            }
            if let activity = storageActivity?.snapshot {
                statusSections(activity)
            } else {
                Text("Storage information unavailable")
            }
        }
        .navigationTitle("Synchronization Details")
        .settingsSaveAndCloseToolbar()
    }

    @ViewBuilder
    private func statusSections(_ activity: StorageActivitySnapshot) -> some View {
        Section {
            if dataAccessMode.isRecoveryMode {
                Label("Read-only recovery — changes are not saved", systemImage: "exclamationmark.triangle")
            } else if storageActivity?.startupStatus.map({ !$0.showingLocalHerds }) == true ||
                        activity.cloud?.accessState.blocksHerdAccess == true ||
                        (isPaused && (herdDirectory?.inventoryState == .accountChanged ||
                                      herdDirectory?.inventoryState == .accountUnavailable)) {
                Text("Local save information is unavailable until account access is restored.")
            } else {
                LabeledContent("Local storage", value: "Available")
                if let saved = activity.lastLocalSave {
                    LabeledContent("Last local save") {
                        Text(saved, format: .dateTime.month().day().hour().minute().second())
                    }
                } else {
                    LabeledContent("Last local save", value: "None observed this session")
                }
            }
        } header: {
            Text("On This Device")
        } footer: {
            Text("Local saves are recorded for this app session across all Herds. Saving on this device does not confirm an upload.")
        }

        if dataAccessMode.isRecoveryMode {
            Section("iCloud") {
                Text("Synchronization is disabled in recovery mode.")
            }
        } else if let cloud = activity.cloud {
            Section {
                LabeledContent("Environment", value: AppLaunchDiagnostics.snapshot().actualStorageMode.displayName)
                let status = StorageStatusPresentation.resolve(
                    activity: activity, isRecovery: dataAccessMode.isRecoveryMode,
                    inventory: herdDirectory?.inventoryState, startupStatus: storageActivity?.startupStatus,
                    isPaused: isPaused
                )
                Label(status.title, systemImage: status.symbol)
                Text(status.guidance)
                if let date = cloud.lastSuccessfulSynchronization {
                    LabeledContent("Last successful sync") {
                        Text(date, format: .dateTime.month().day().year().hour().minute())
                    }
                }
            } header: {
                Text("iCloud")
            } footer: {
                Text("The last successful sync is the last completed check of both owned and shared Herds. It does not confirm delivery to other devices. Before signing out or disabling iCloud, verify recent changes on another authorized device.")
            }

            if cloud.olderCloudFormatPresent {
                Section("Development data") {
                    Label("Earlier development iCloud format", systemImage: "exclamationmark.icloud")
                    Text("Older development records remain untouched. This build does not restore cloud-only records or invitations from that format.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if !cloud.accessState.blocksHerdAccess {
                if let herdDirectory {
                    Section {
                        if let summary = herdDirectory.observedIntegritySummary {
                            LabeledContent("Incomplete records or links", value: String(summary.incomplete))
                            LabeledContent("Duplicate record identifiers", value: String(summary.duplicateIDs))
                            LabeledContent("Invalid Herd or store relationships", value: String(summary.foreignLinks))
                            LabeledContent("Primary tag conflicts", value: String(summary.primaryConflicts))
                            LabeledContent("Session conflicts", value: String(summary.sessionConflicts))
                            LabeledContent("Duplicate logical records", value: String(summary.logicalDuplicates))
                            LabeledContent("Potential pasture conflicts", value: String(summary.potentialPastureConflicts))
                            if summary.potentialPastureConflicts > 0 {
                                Text("Review unassigned active animals whose latest recorded destination no longer exists. Confirm their actual location with other Herd members before assigning a pasture. A missing destination may also reflect an intentional change or an incomplete import.")
                            }
                            if summary.conflictCount > 0 {
                                Text("Review affected records with the other Herd members. For primary tag conflicts, open the animal's tags and explicitly choose the correct primary tag. Do not delete records just to clear a warning.")
                            }
                            if summary.incomplete > 0 {
                                Text("Allow imports to finish, then check again. Missing relationships may be temporary.")
                            }
                        } else {
                            Text("No successful inspection observed this session.")
                        }
                        if herdDirectory.integrityInspectionFailed {
                            Text("The last check could not inspect all stores. Previous observations may be outdated. Try again.")
                                .foregroundStyle(.secondary)
                        }
                        if herdDirectory.isCheckingIntegrity {
                            ProgressView("Checking local records")
                        } else {
                            Button("Check Local Records Again") {
                                herdDirectory.recheckIntegrity()
                            }
                            .disabled(!herdDirectory.canInspectIntegrity)
                        }
                    } header: {
                        Text("Local Record Integrity")
                    } footer: {
                        Text("Checks inspect local records across the loaded stores without changing them. They do not confirm that iCloud has converged. Concurrent edits may require manual reconciliation. These local integrity checks do not resolve transfer conflicts or automatically change records.")
                    }
                }
                storeSection(title: "Owned Herds", activity: cloud.owned)
                storeSection(title: "Shared Herds", activity: cloud.shared)
            }
            StorageSynchronizationDiagnosticsSection(
                activity: activity, retrying: storageActivity?.isRetrying == true
            )
        }
    }

    private func storeSection(title: String, activity: CloudStoreActivity?) -> some View {
        Section(title) {
            if let activity {
                operationRow("Last sync check", outcome: activity.importing)
                ForEach(activity.reconciliationConflicts, id: \.herdID) { conflict in
                    VStack(alignment: .leading, spacing: 6) {
                        Label(conflict.herdName ?? "Herd " + conflict.herdID.uuidString,
                              systemImage: "exclamationmark.triangle")
                        Text(conflict.recordName.map { conflict.record.entity + ": " + $0 } ?? conflict.record.entity)
                        Text("Record ID: " + conflict.record.id.uuidString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if conflict.property == "record" {
                            Text("The record was changed or removed differently on two devices.")
                        } else if conflict.property == "baseline" {
                            Text("The device and iCloud versions have no confirmed common starting point.")
                        } else {
                            Text("Conflicting changes to " + conflict.property + ".")
                        }
                        if let local = conflict.localValue, let cloud = conflict.cloudValue {
                            LabeledContent("On this device", value: local)
                            LabeledContent("Last downloaded from iCloud", value: cloud)
                        }
                    }
                    .font(.subheadline)
                }
                if !activity.reconciliationConflicts.isEmpty {
                    Text("For a field conflict, compare the values and agree with other Herd members on the correct value. Use the normal record editor on this device to match iCloud, or ask an authorized editor on another device to make the agreed correction. Then retry synchronization. For deletion or missing-history conflicts, confirm the record history with the owner before changing anything. Do not delete records to clear a warning.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if storageActivity?.isRetrying == true {
                        ProgressView("Retrying Synchronization")
                    } else if storageActivity?.snapshot.cloud?.synchronizationStarted == nil,
                              storageActivity?.snapshot.cloud?.accountVerificationDeferred == false {
                        Button("Retry Synchronization") {
                            storageActivity?.retryPendingStorage()
                        }
                    }
                }
            } else {
                Text("Store activity unavailable")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func operationRow(_ name: String, outcome: CloudStoreActivity.Outcome?) -> some View {
        LabeledContent(name) {
            VStack(alignment: .trailing, spacing: 4) {
                Text(outcomeDescription(outcome))
                    .multilineTextAlignment(.trailing)
                if let outcome {
                    let date = outcome.endDate ?? outcome.startDate
                    Text(outcome.endDate == nil ? "Started" : "Ended")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(date, format: .dateTime.month().day().hour().minute().second())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if outcome.endDate == nil {
                        Text(date, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Elapsed since operation started")
                            .accessibilityValue(Text(date, style: .relative))
                    }
                    if outcome.consecutiveFailures > 0 {
                        Text("Consecutive observed failures: \(outcome.consecutiveFailures)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if outcome.state != .complete, let success = outcome.lastSuccessfulCompletion {
                        Text("Previous success")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(success, format: .dateTime.month().day().hour().minute().second())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func outcomeDescription(_ outcome: CloudStoreActivity.Outcome?) -> String {
        guard let outcome else { return "No activity observed" }
        switch outcome.state {
        case .waiting: return outcome.endDate == nil ? "In progress" : "Pending changes"
        case .complete: return "Last operation completed"
        case .accountUnavailable: return "Account authorization unavailable"
        case .accountChanged: return "Account changed"
        case .localOnly: return "Not enabled"
        case .failed:
            switch outcome.issue {
            case .network: return "Network unavailable or unreachable"
            case .permission: return "Permission denied"
            case .storageQuota: return "Storage quota exceeded"
            case .service: return "Service temporarily unavailable"
            case .multiple: return "Multiple transfer problems"
            case .other(let domain, let code): return "Transfer failed (\(domain), code \(code))"
            case nil: return "Last operation unsuccessful"
            }
        }
    }
}

/// Technical details remain separate from the user-facing sync status.
private struct StorageSynchronizationDiagnosticsSection: View {
    let activity: StorageActivitySnapshot
    let retrying: Bool
    @State private var events: [ReplicationDiagnosticHistory.Entry] = []
    @State private var copied = false

    var body: some View {
        Section {
            ForEach(["owned", "shared"], id: \.self) { scope in
                if let event = latestLedgerCheck(scope) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(scope == "owned" ? "Owned ledger" : "Shared ledger")
                        Text(event.line)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            DisclosureGroup("Recent synchronization events") {
                if events.isEmpty {
                    Text("No synchronization events recorded in this app session.")
                } else {
                    ForEach(Array(events.suffix(12).enumerated()), id: \.offset) { event in
                        Text(event.element.line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            Button {
                copyReport()
            } label: {
                Label(copied ? "Diagnostics Copied" : "Copy Diagnostics",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
        } header: {
            Text("Synchronization Diagnostics")
        } footer: {
            Text("Ledger counts reflect the latest completed check and may overlap. Pending tombstones are included in pending records. Copy includes recent events, timestamps and counts, not Herd records or account identifiers.")
        }
        .task {
            while !Task.isCancelled {
                events = ReliabilityLog.replicationDiagnostics()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }

    private func latestLedgerCheck(_ scope: String) -> ReplicationDiagnosticHistory.Entry? {
        events.last {
            $0.operation == "replication-outstanding" && $0.detail?.hasPrefix(scope + " ") == true
        }
    }

    private func copyReport() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        events = ReliabilityLog.replicationDiagnostics()
        UIPasteboard.general.string = ReplicationDiagnosticHistory.report(
            activity: activity, environment: AppLaunchDiagnostics.snapshot().actualStorageMode.displayName,
            build: version + " (" + build + ")", retrying: retrying, entries: events
        )
        copied = true
    }
}

/// Presentation of observed storage health, not a server-delivery guarantee.
struct StorageStatusPresentation {
    let title: String
    let guidance: String
    let symbol: String
    var requiresAttention = false
    var retryTitle: String? = nil

    static func resolve(
        activity: StorageActivitySnapshot?,
        isRecovery: Bool,
        inventory: HerdInventoryState?,
        startupStatus: StorageStartupStatus?,
        isPaused: Bool
    ) -> Self {
        if isRecovery {
            return Self(title: "Read-only recovery", guidance: "Changes cannot be saved. Open Storage Recovery in Settings to inspect or export your data.", symbol: "exclamationmark.triangle", requiresAttention: true)
        }
        if let startupStatus {
            let guidance = startupStatus.showingLocalHerds && !startupStatus.ownedStoreOffline
                ? "Your separate local Herds remain available. iCloud has not connected. " + startupStatus.message
                : startupStatus.message
            return Self(title: startupStatus.title, guidance: guidance,
                        symbol: startupStatus.isChecking ? "icloud" : "exclamationmark.icloud",
                        requiresAttention: !startupStatus.isChecking,
                        retryTitle: startupStatus.isChecking ? nil : (startupStatus.canResumeMirroring ? "Resume iCloud Sync" : "Retry iCloud Connection"))
        }
        if activity?.cloud?.accessState == .accountChanged || inventory == .accountChanged {
            return Self(title: "Apple Account changed", guidance: "Herd access is blocked. Sign in to the original Apple Account and reopen yaHerd.", symbol: "lock.icloud", requiresAttention: true)
        }
        if activity?.cloud?.accessState == .accountUnavailable || inventory == .accountUnavailable {
            return Self(title: "iCloud account unavailable", guidance: "Herd access is blocked. Check your iCloud sign-in and connection, then reopen yaHerd.", symbol: "lock.icloud", requiresAttention: true)
        }
        guard let activity else {
            return Self(title: "Storage status unavailable", guidance: "Storage information could not be read. Reopen yaHerd if the problem persists.", symbol: "exclamationmark.circle", requiresAttention: true)
        }
        guard let cloud = activity.cloud else {
            if isPaused {
                return Self(title: "Sync paused", guidance: "Owned Herds remain available on this device. The original Apple Account is required to resume syncing, and shared Herds are unavailable while sync is paused.", symbol: "icloud.slash")
            }
            return Self(title: "Sync off", guidance: "Records are saved on this device only. Enable iCloud to synchronize with other devices or join shared Herds.", symbol: "icloud.slash")
        }
        if cloud.accountVerificationDeferred {
            if cloud.synchronizationStarted != nil {
                return Self(title: "Connecting to iCloud", guidance: "Checking your Apple Account. Available owned Herds remain usable.", symbol: "icloud")
            }
            if let error = cloud.accountVerificationError {
                let title: String
                switch error {
                case .differentAccount: title = "Original Apple Account required"
                case .accountUnavailable: title = "iCloud account unavailable"
                case .accountTemporarilyUnavailable: title = "iCloud temporarily unavailable"
                default: title = "iCloud account verification failed"
                }
                let guidance: String
                switch error {
                case .differentAccount:
                    guidance = "Sign in to the original Apple Account to resume sync. Your owned Herds remain on this device."
                case .accountUnavailable, .accountTemporarilyUnavailable:
                    guidance = "Check your internet connection and iCloud sign-in. Your owned Herds remain available on this device."
                default:
                    guidance = "yaHerd could not verify your iCloud account. Your owned Herds remain on this device. Retry or review Synchronization Details."
                }
                return Self(title: title, guidance: guidance,
                            symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry iCloud Connection")
            }
            if cloud.accessState == .failed {
                return Self(title: "iCloud verification failed", guidance: "Owned Herds remain available on this device. Retry the connection to verify the account and resume synchronization.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry iCloud Connection")
            }
            return Self(title: "Waiting for iCloud", guidance: "Available Herd records remain usable on this device. Account verification and synchronization will resume when iCloud is available.", symbol: "icloud.slash", requiresAttention: true, retryTitle: "Retry iCloud Connection")
        }
        if cloud.synchronizationStarted != nil {
            if cloud.accessState == .failed {
                return Self(title: "Retrying synchronization",
                            guidance: "The last synchronization attempt was unsuccessful. Trying again automatically. You can continue working in your available Herds.",
                            symbol: "exclamationmark.icloud", requiresAttention: true)
            }
            return Self(title: "Synchronizing", guidance: "Checking for new records and sending available changes. You can continue working in your available Herds.", symbol: "arrow.triangle.2.circlepath.icloud")
        }
        if [cloud.owned, cloud.shared].compactMap({ $0 }).contains(where: { !$0.reconciliationConflicts.isEmpty }) {
            return Self(title: "Herd sync conflict", guidance: "Conflicting changes require review in Synchronization Details. Local records are retained and other Herds can continue syncing.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        let outcomes = [cloud.owned, cloud.shared].compactMap { $0 }.flatMap {
            [$0.setup, $0.importing, $0.exporting].compactMap { $0 }
        }
        let failures = outcomes.filter { $0.state == .failed }
        if failures.contains(where: { $0.issue == .multiple }) ||
            failures.contains(where: { $0.issue != failures.first?.issue }) {
            return Self(title: "iCloud transfer issues", guidance: "Some changes may not have transferred. Review Synchronization Details. You can continue working in Herds where editing is allowed.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        if failures.contains(where: { $0.issue == .storageQuota }) {
            return Self(title: "iCloud storage full", guidance: "Free up iCloud storage or increase available storage to resume transfers. Changes may remain on this device until then.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        if failures.contains(where: { $0.issue == .permission }) {
            return Self(title: "iCloud permission issue", guidance: "Some transfers were denied. Check Herd sharing access and contact the owner for shared Herds. Changes may not reach iCloud until access is restored.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        if failures.contains(where: { $0.issue == .network }) {
            return Self(title: "Connection unavailable", guidance: "Some transfers could not reach iCloud. Check your internet connection. You can continue saving in Herds where editing is allowed; iCloud retries transfers.", symbol: "wifi.exclamationmark", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        if failures.contains(where: { $0.issue == .service }) {
            return Self(title: "iCloud temporarily unavailable", guidance: "Some transfers could not complete. You can continue working where Herd access permits. Check again when iCloud is available.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        if cloud.accessState == .failed || !failures.isEmpty {
            return Self(title: "Synchronization failed", guidance: "Some records could not synchronize. Your local records remain available where access permits. Retry or review Synchronization Details.", symbol: "exclamationmark.icloud", requiresAttention: true, retryTitle: "Retry Synchronization")
        }
        // A local save during or after the last pass may not have been captured.
        let lastCheckStart = outcomes.map(\.startDate).min()
        let savedSinceCheck = activity.lastLocalSave.map { saved in
            lastCheckStart.map { saved >= $0 } ?? true
        } ?? false
        if cloud.accessState == .waiting || outcomes.contains(where: { $0.state == .waiting }) || savedSinceCheck {
            return Self(title: "Synchronization pending", guidance: "Some changes still need to be checked or transferred. yaHerd will try again automatically.", symbol: "clock.arrow.circlepath", retryTitle: "Retry Synchronization")
        }
        if cloud.accessState == .complete {
            return Self(title: "Up to date", guidance: "The last synchronization check completed with no known pending transfers. Other devices may still need to download changes.", symbol: "checkmark.icloud")
        }
        return Self(title: "Sync status unavailable", guidance: "No completed synchronization has been observed. Check Synchronization Details if records do not appear on another device.", symbol: "icloud", requiresAttention: true)
    }
}

private struct SettingsRow: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct HerdSetupView: View {
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(ApplicationSettings.self) private var applicationSettings

    var body: some View {
        @Bindable var applicationSettings = applicationSettings

        List {
            Section("Tags") {
                NavigationLink {
                    TagColorLibraryView()
                } label: {
                    Label("Tag Colors", systemImage: "tag")
                }

                Text("Control the color library used when assigning and displaying animal tags.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Animal Records") {
                Toggle("Inline Editing", isOn: $applicationSettings.inlineAnimalEditingEnabled)
                    .disabled(dataAccessMode.isRecoveryMode)

                Text("When enabled, tap an animal to edit it inline, or tap empty space to add one. Long-press an animal for the full editor or details. When disabled, tapping an animal opens the full editor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Swiping an active animal archives it. Permanent deletion is available only from an archived animal’s detail review.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Herd Setup")
        .settingsSaveAndCloseToolbar()
    }
}

struct DashboardRulesView: View {
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(ApplicationSettings.self) private var applicationSettings

    var body: some View {
        @Bindable var applicationSettings = applicationSettings
        Form {
            Section("Navigation") {
                Toggle("Show Dashboard", isOn: $applicationSettings.isDashboardEnabled)
                    .disabled(dataAccessMode.isRecoveryMode)

                Text("When off, the Dashboard tab is hidden.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Visible Sections") {
                ForEach(DashboardSection.allCases) { section in
                    Toggle(section.title, isOn: visibilityBinding(for: section))
                        .disabled(dataAccessMode.isRecoveryMode)
                }

                Text("Hide charts you do not need. Your choices are saved on this device and do not affect herd records.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Dashboard Setup")
        .settingsSaveAndCloseToolbar()
    }

    private func visibilityBinding(for section: DashboardSection) -> Binding<Bool> {
        Binding(
            get: { applicationSettings.isDashboardSectionVisible(section) },
            set: { isVisible in
                var hiddenSections = applicationSettings.hiddenDashboardSections
                if isVisible {
                    hiddenSections.remove(section)
                } else {
                    hiddenSections.insert(section)
                }
                applicationSettings.hiddenDashboardSections = hiddenSections
            }
        )
    }
}

struct PastureDefaultsView: View {
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(ApplicationSettings.self) private var applicationSettings

    var body: some View {
        @Bindable var applicationSettings = applicationSettings
        Form {
            Section("New Pasture Defaults") {
                Stepper(
                    "Target acres/head: \(applicationSettings.targetAcresPerHeadDefault, format: .number.precision(.fractionLength(2)))",
                    value: $applicationSettings.targetAcresPerHeadDefault,
                    in: 0.25...25.0,
                    step: 0.25
                )
                .disabled(dataAccessMode.isRecoveryMode)

                Stepper(
                    "Usable acreage: \(applicationSettings.usableAcreagePercentDefault)%",
                    value: $applicationSettings.usableAcreagePercentDefault,
                    in: 10...100
                )
                .disabled(dataAccessMode.isRecoveryMode)

                Text("Defaults are applied to newly created pasture records only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Pasture Setup")
        .settingsSaveAndCloseToolbar()
    }
}

private struct AboutYaHerdView: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    private var lucideProjectURL: URL? {
        URL(string: "https://github.com/JakubMazur/lucide-icons-swift")
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("yaHerd")
                        .font(.title2)
                        .bold()

                    Text("Beef cattle herd management")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Text("Keep herd records, pasture checks, working sessions, and health history together in one place.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }

            Section("Installed Version") {
                LabeledContent("Version", value: version)
                LabeledContent("Build", value: build)

                Text("Version \(version) (\(build))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                Text("Press and hold the version line to copy it when reporting an issue.")
                    .foregroundStyle(HierarchicalShapeStyle.tertiary)
                    .font(.caption)
            }

            Section("Data & Privacy") {
                Text("Herd records are stored on this device. If you enable iCloud synchronization, records also synchronize through your authorized Apple Account. Herds you share are available to authorized participants.")

                Text("yaHerd does not include advertising, third-party analytics tracking or developer-operated herd data servers.")
                    .foregroundStyle(.secondary)

                if let url = URL(string: "https://github.com/bonafideL7/yaHerd#privacy") {
                    Link("Privacy Policy", destination: url)
                }
            }

            Section("Support") {
                if let url = URL(string: "https://github.com/bonafideL7/yaHerd/issues") {
                    Link("Get Support", destination: url)
                }

                Text("Support issues are public. Do not include private herd records, account information or backup files.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Open Source") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Lucide Icons")
                        .font(.headline)

                    Text("Interface icons provided by Lucide Icons under the ISC License.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    if let lucideProjectURL {
                        Link("View project and license", destination: lucideProjectURL)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("About")
        .settingsSaveAndCloseToolbar()
    }
}

private struct SettingsSaveAndCloseToolbarModifier: ViewModifier {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(ApplicationSettings.self) private var applicationSettings
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?
    @Environment(\.appDataAccessMode) private var dataAccessMode

    private var restartRequired: Bool {
        !dataAccessMode.isRecoveryMode &&
            storageActivity?.requiresRestart(for: applicationSettings.iCloudStoragePreference) == true
    }

    func body(content: Content) -> some View {
        content
            .toolbar {
                if navigation.presentedSheet == .settings {
                    ToolbarItem(placement: .confirmationAction) {
                        ToolbarDoneButton(accessibilityLabel: restartRequired ? "Restart yaHerd" : "Save and Close Settings") {
                            navigation.confirmSettings(
                                storageActivity: storageActivity,
                                preference: applicationSettings.iCloudStoragePreference,
                                dataAccessMode: dataAccessMode
                            )
                        }
                    }
                }
            }
    }
}

extension AppNavigationState {
    /// Shared completion path for Settings pages, including those that must
    /// commit their own records before closing the Settings presentation.
    @MainActor
    func confirmSettings(
        storageActivity: StorageActivityController?,
        preference: ICloudStoragePreference,
        dataAccessMode: AppDataAccessMode
    ) {
        if !dataAccessMode.isRecoveryMode,
           storageActivity?.requestRestartIfNeeded(for: preference) == true {
            return
        }
        dismissSheet()
    }
}

extension View {
    func settingsSaveAndCloseToolbar() -> some View {
        modifier(SettingsSaveAndCloseToolbarModifier())
    }
}

@MainActor
struct HerdDirectoryView: View {
    @Environment(HerdDirectoryController.self) private var directory
    @Environment(AppNavigationState.self) private var navigation
    @Environment(ApplicationSettings.self) private var applicationSettings
    @Environment(\.appDataAccessMode) private var dataAccessMode
    @Environment(\.scenePhase) private var scenePhase
    @Environment(HerdSharingController.self) private var sharing: HerdSharingController?
    @Environment(StorageActivityController.self) private var storageActivity: StorageActivityController?
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController?
    @ObservedObject private var invitations = HerdInvitationInbox.shared
    @State private var showsLeaveConfirmation = false
    @State private var stopRoot: URL?
    @State private var showsStopConfirmation = false
    @State private var sharingTask: Task<Void, Never>?

    @State private var isCreating = false
    @State private var openingState = HerdDirectoryOpeningState()
    @State private var draftHerd: AccessibleHerd?
    @State private var pendingHerd: AccessibleHerd?
    @State private var validationTask: Task<Void, Never>?
    @State private var creationTask: Task<Void, Never>?
    @State private var showsCreatePrompt = false
    @State private var newHerdName = ""
    @State private var showsRenamePrompt = false
    @State private var renameTarget: AccessibleHerd?
    @State private var renamedHerdName = ""
    @State private var renameTask: Task<Void, Never>?
    @State private var showsDeleteConfirmation = false
    @State private var deleteTarget: AccessibleHerd?
    @State private var deletionTask: Task<Void, Never>?

    private var isEditingHerd: Bool {
        isCreating || renameTask != nil || deletionTask != nil || directory.isDeletingHerd
    }

    private var canDeleteCurrentHerd: Bool {
        guard !dataAccessMode.isRecoveryMode, !hasSelectionChange, !isEditingHerd,
              !isCommittingSelection, sharingTask == nil,
              sharing?.isPreparing != true, sharing?.isStopping != true,
              sharing?.isLeaving != true, directory.selectedHerd?.category == .owned,
              herdAuthorization?.canDelete == true,
              storageActivity?.activePreference.isPaused != true else { return false }
        if let cloud = storageActivity?.snapshot.cloud {
            return !cloud.accessState.blocksHerdAccess && !cloud.accountVerificationDeferred
        }
        return true
    }
    private var canRenameCurrentHerd: Bool {
        !dataAccessMode.isRecoveryMode && !hasSelectionChange &&
            !isEditingHerd && !isCommittingSelection && sharingTask == nil &&
            sharing?.isPreparing != true && sharing?.isStopping != true && sharing?.isLeaving != true &&
            storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess != true &&
            herdAuthorization?.canUpdate == true
    }

    private var isOpeningHerd: Bool { openingState.isOpening }
    private var isCommittingSelection: Bool { isOpeningHerd || pendingHerd != nil }
    private var displayedSelectionRoot: URL? {
        draftHerd?.rootIdentity ?? directory.selectedHerd?.rootIdentity
    }
    private var hasSelectionChange: Bool {
        draftHerd != nil && displayedSelectionRoot != directory.selectedHerd?.rootIdentity
    }
    private var canCommitSettings: Bool {
        guard !isEditingHerd, !isCommittingSelection, sharingTask == nil,
              sharing?.isPreparing != true, sharing?.isStopping != true,
              sharing?.isLeaving != true else { return false }
        if !hasSelectionChange { return true }
        return !dataAccessMode.isRecoveryMode &&
            storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess != true
    }

    var body: some View {
        List {
            invitationSections
            availableHerdSection
            createHerdSection
            joinHerdSection
            selectedHerdAccessSection
            ownerSharingSection
            participantSharingSection
            membershipSection
            deleteHerdSection
        }
        .navigationTitle("Herds")
        .onAppear { navigation.isHerdDirectoryVisible = true }
        .sheet(item: Binding(
            get: { sharing?.presentation },
            set: { sharing?.presentation = $0 }
        ), onDismiss: {
            directory.refresh(reportErrors: false)
        }) { _ in
            if let sharing {
                NavigationStack {
                    HerdSharingSettingsView(sharing: sharing) {
                        directory.refresh(reportErrors: false)
                    }
                }
            }
        }
        .confirmationDialog("Stop sharing this Herd?", isPresented: $showsStopConfirmation, titleVisibility: .visible) {
            Button("Remove All Participant Access", role: .destructive) {
                guard let sharing, let root = stopRoot else { return }
                stopRoot = nil
                Task { @MainActor in
                    await sharing.stop(expectedRoot: root) { directory.refresh(reportErrors: false) }
                }
            }
            Button("Cancel", role: .cancel) { stopRoot = nil }
        } message: {
            Text("All invited and accepted participants will lose access. Your Herd, animals, pastures and history remain yours. You can invite people again later.")
        }
        .confirmationDialog("Leave this shared Herd?", isPresented: $showsLeaveConfirmation, titleVisibility: .visible) {
            Button("Leave Shared Herd", role: .destructive) {
                guard let sharing else { return }
                Task { @MainActor in
                    await sharing.leave { directory.refresh(reportErrors: false) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your access will be removed. The owner's Herd and other participants' access are not deleted. Unsynced changes may not reach the owner.")
        }
        
        .alert("Sharing Unavailable", isPresented: Binding(
            get: { sharing?.errorMessage != nil },
            set: { if !$0 { sharing?.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { sharing?.errorMessage = nil }
        } message: {
            Text(sharing?.errorMessage ?? "Sharing is unavailable.")
        }
        .onChange(of: directory.selectedHerdID) { _, _ in
            renameTask?.cancel()
            showsRenamePrompt = false
            renameTarget = nil
            showsDeleteConfirmation = false
            deleteTarget = nil
            sharingTask?.cancel()
            showsLeaveConfirmation = false
            showsStopConfirmation = false
            stopRoot = nil
            sharing?.presentation = nil
        }
        .onChange(of: storageActivity?.snapshot.cloud?.accessState) { _, state in
            if state?.blocksHerdAccess == true {
                renameTask?.cancel()
                showsRenamePrompt = false
                renameTarget = nil
                showsDeleteConfirmation = false
                deleteTarget = nil
                sharingTask?.cancel()
                sharing?.presentation = nil
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                ToolbarDoneButton(accessibilityLabel: "Save and Close Settings") {
                    commitSettings()
                }
                .disabled(!canCommitSettings)
            }
        }
        .task {
            directory.refresh(reportErrors: false)
            // Keep the original stores active while imported relationships arrive.
            while !Task.isCancelled {
                // Do not overwrite the active validation task with a no-op
                // retry, or Cancel could miss the in-flight Herd opening.
                if let pendingHerd {
                    // Do not await an uncooperative canceled validation here:
                    // the retry loop must remain free to open another Herd.
                    beginOpeningHerd(herd: pendingHerd)
                }
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    break
                }
                directory.refresh(reportErrors: false)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { directory.refresh(reportErrors: false) }
        }
        .onDisappear {
            navigation.isHerdDirectoryVisible = false
            // Invalidate the old attempt immediately, even if its validation
            // callback does not cooperate with Task cancellation.
            validationTask?.cancel()
            validationTask = nil
            openingState.cancel()
            creationTask?.cancel()
            renameTask?.cancel()
            sharingTask?.cancel()
        }
        .alert("Create Herd", isPresented: $showsCreatePrompt) {
            TextField("Herd name", text: $newHerdName)
            Button("Create") {
                guard !isEditingHerd, !isCommittingSelection, directory.canCreateHerd else { return }
                validationTask?.cancel()
                pendingHerd = nil
                isCreating = true
                creationTask = Task { @MainActor in
                    defer {
                        isCreating = false
                        creationTask = nil
                    }
                    do {
                        try Task.checkCancellation()
                        let created = try await directory.createOwnedHerd(named: newHerdName)
                        guard !Task.isCancelled else { return }
                        // Creation is an explicit record operation; activation
                        // is still a draft until the Settings checkmark.
                        if let herd = directory.herds.first(where: { $0.id == created.id }) {
                            draftHerd = herd
                        }
                    } catch is CancellationError {
                        // A committed root is still available, but a dismissed
                        // chooser must not reactivate it.
                    } catch {
                        if !Task.isCancelled {
                            directory.report(error)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a separate owned Herd with its own animals and pastures.")
        }
        .alert("Rename Herd", isPresented: $showsRenamePrompt, presenting: renameTarget) { herd in
            TextField("Herd name", text: $renamedHerdName)
            Button("Save") {
                guard canRenameCurrentHerd else { return }
                let name = renamedHerdName
                renameTask = Task { @MainActor in
                    defer { renameTask = nil }
                    do {
                        try await directory.renameCurrentHerd(to: name, expectedRoot: herd)
                    } catch is CancellationError {
                        // The original selection or account is no longer active.
                    } catch {
                        if !Task.isCancelled { directory.report(error) }
                    }
                }
            }
            .disabled(renamedHerdName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: { herd in
            Text("Change the name of \"\(herd.name)\" without changing its animals, pastures or sharing access.")
        }
        .alert("Herd Unavailable", isPresented: Binding(
            get: { directory.errorMessage != nil },
            set: { if !$0 { directory.dismissError() } }
        )) {
            Button("OK", role: .cancel) { directory.dismissError() }
        } message: {
            Text(directory.errorMessage ?? "The Herd cannot be opened.")
        }
    }

    @ViewBuilder
    private var invitationSections: some View {
        if !invitations.importingIdentities.isEmpty {
            Section("Accepted Invitations") {
                ProgressView("Waiting for \(invitations.importingIdentities.count) shared Herd invitation(s) to import")
                Text("An accepted invitation is not yet an available Herd. Records must arrive from iCloud.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        if invitations.availableCount > 0 {
            Section {
                Label("Shared Herd invitation import observed", systemImage: "checkmark.circle")
                Text("Choose an available shared Herd below. Additional changes may still be arriving.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var availableHerdSection: some View {
        Section {
            ForEach(directory.herds) { herd in
                Button {
                    draftHerd = herd.rootIdentity == directory.selectedHerd?.rootIdentity ? nil : herd
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(herd.name)
                                .foregroundStyle(.primary)
                            Text(herd.category == .owned ? "Owned" : "Shared")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(recordCountDescription(for: herd))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let sharing = sharingDescription(for: herd.sharingMetadata) {
                                Text(sharing)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if displayedSelectionRoot == herd.rootIdentity {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                                .accessibilityLabel("Selected Herd")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(displayedSelectionRoot == herd.rootIdentity ? .isSelected : [])
                .disabled(dataAccessMode.isRecoveryMode || isEditingHerd || isCommittingSelection ||
                          sharingTask != nil || sharing?.isStopping == true || sharing?.isLeaving == true ||
                          storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess == true)
            }

            if directory.inventoryState == .loading {
                ProgressView("Loading available Herds")
            } else if directory.inventoryState == .unavailable {
                Label(
                    "The Herd list could not be read. Existing Herds may still be present.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.secondary)
                Button("Retry Loading Herds") {
                    directory.refresh()
                }
                .disabled(isEditingHerd || isCommittingSelection)
            } else if directory.inventoryState == .ambiguous {
                Label("Some Herds have duplicate identities and cannot be opened. Other available Herds can still be selected.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else if directory.inventoryState == .waitingForImport {
                Label("Waiting for iCloud Herd imports.", systemImage: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary)
            } else if directory.inventoryState == .accountChanged {
                Label("The iCloud account changed. Reopen yaHerd to safely check Herd access.", systemImage: "exclamationmark.icloud")
                    .foregroundStyle(.secondary)
            } else if directory.inventoryState == .accountUnavailable {
                Label("iCloud account authorization is unavailable.", systemImage: "exclamationmark.icloud")
                    .foregroundStyle(.secondary)
            } else if directory.inventoryState == .importUnavailable {
                Label("iCloud import is unavailable. Previously downloaded Herds may still be accessible.", systemImage: "exclamationmark.icloud")
                    .foregroundStyle(.secondary)
            } else if directory.inventoryState == .incomplete {
                Label(
                    "Some Herd records are incomplete and may still be importing. Available Herds update automatically.",
                    systemImage: "icloud.and.arrow.down"
                )
                .foregroundStyle(.secondary)
            } else if directory.herds.isEmpty {
                Text("No Herds are currently available in the local inventory.")
                    .foregroundStyle(.secondary)
            }

            if pendingHerd != nil {
                HStack {
                    ProgressView()
                    Text("Waiting for the selected Herd's records to finish importing.")
                        .font(.callout)
                    Spacer()
                    Button("Cancel") {
                        validationTask?.cancel()
                        validationTask = nil
                        openingState.cancel()
                        pendingHerd = nil
                    }
                }
            }
        } header: {
            Text("Available Herds")
        } footer: {
            if hasSelectionChange {
                Text("Tap the checkmark in the toolbar to apply your Herd selection. Sharing and permissions below refer to the current Herd until then.")
            }
            Text("Counts include animal records and pastures downloaded to this device. Additional records may still be syncing.")
        }
    }

    @ViewBuilder
    private var createHerdSection: some View {
        if !dataAccessMode.isRecoveryMode {
            Section {
                Button {
                    newHerdName = ""
                    showsCreatePrompt = true
                } label: {
                    Label(
                        directory.inventoryState == .available ? "Create Herd" : "Create Separate Herd",
                        systemImage: "plus"
                    )
                }
                .disabled(isEditingHerd || isCommittingSelection || sharingTask != nil || !directory.canCreateHerd)
            } footer: {
                Text("Creating a Herd adds a separate owned Herd. It does not join an invitation or replace incomplete imported records.")
            }
        }
    }

    @ViewBuilder
    private var joinHerdSection: some View {
        if !dataAccessMode.isRecoveryMode {
            Section {
                DisclosureGroup {
                    if let cloud = storageActivity?.snapshot.cloud {
                        if cloud.accessState.blocksHerdAccess || cloud.accountVerificationDeferred {
                            Text("iCloud must be available before accepting an invitation. You can continue working in accessible Herds.")
                        } else {
                            Text("Ask the Herd owner to send you an invitation with editing access. Open the invitation link on this device and accept it using your Apple Account.")
                            Text("After acceptance, the shared Herd appears in this list when its local records are ready. You do not need to create a Herd to join one.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Enable iCloud in Settings > Storage & iCloud, choose Connect to Existing iCloud Herds, then reopen yaHerd and the owner's invitation.")
                    }
                } label: {
                    Label("Join a Herd", systemImage: "person.badge.plus")
                }
            }
        }
    }

    @ViewBuilder
    private var selectedHerdAccessSection: some View {
        if let herd = directory.selectedHerd,
           storageActivity?.snapshot.cloud?.accessState.blocksHerdAccess != true,
           let herdAuthorization {
            Section {
                LabeledContent("Herd", value: herd.name)
                if !dataAccessMode.isRecoveryMode, herdAuthorization.canUpdate {
                    Button {
                        renameTarget = herd
                        renamedHerdName = herd.name
                        showsRenamePrompt = true
                    } label: {
                        if renameTask != nil {
                            ProgressView("Renaming Herd")
                        } else {
                            Label("Rename Herd", systemImage: "pencil")
                        }
                    }
                    .disabled(!canRenameCurrentHerd)
                }
                LabeledContent("Membership", value: herd.category == .owned ? "Owner" : "Participant")
                if let description = sharingDescription(for: herd.sharingMetadata) {
                    LabeledContent("Sharing") {
                        Text(description)
                            .multilineTextAlignment(.trailing)
                    }
                }
                LabeledContent("Add records", value: herdAuthorization.canInsert ? "Allowed" : "Unavailable")
                LabeledContent("Edit records", value: herdAuthorization.canUpdate ? "Allowed" : "Unavailable")
                LabeledContent("Delete records", value: herdAuthorization.canDelete ? "Allowed" : "Unavailable")
                if let restriction = herdAuthorization.writeRestrictionMessage {
                    Text(restriction)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Current Herd Access")
            } footer: {
                Text("Permissions reflect locally known access. Individual records and later iCloud transfers are checked separately.")
            }
        }
    }

    @ViewBuilder
    private var ownerSharingSection: some View {
        if !dataAccessMode.isRecoveryMode,
           let sharing,
           let cloud = storageActivity?.snapshot.cloud,
           !cloud.accessState.blocksHerdAccess,
           let herd = directory.selectedHerd,
           herd.category == .owned,
           herd.sharingMetadata == .noCachedShare || herd.sharingMetadata.access == .owner {
            Section {
                Button {
                    guard sharingTask == nil else { return }
                    sharingTask = Task { @MainActor in
                        defer { sharingTask = nil }
                        await sharing.open(root: herd.rootIdentity) { directory.refresh(reportErrors: false) }
                    }
                } label: {
                    if sharing.isPreparing {
                        ProgressView("Preparing Herd sharing")
                    } else {
                        Label(
                            herd.sharingMetadata.hasParticipantAccess ? "Manage Sharing" : "Invite People",
                            systemImage: "person.crop.circle.badge.plus"
                        )
                    }
                }
                .disabled(hasSelectionChange || isEditingHerd || isCommittingSelection || sharing.isPreparing || sharing.isStopping ||
                          sharing.isLeaving || sharingTask != nil || herdAuthorization?.authorization.canManageSharing != true)
                if herd.sharingMetadata.hasParticipantAccess {
                    Button("Stop Sharing", role: .destructive) {
                        stopRoot = herd.rootIdentity
                        showsStopConfirmation = true
                    }
                    .disabled(hasSelectionChange || sharing.isPreparing || sharing.isStopping || sharing.isLeaving || isEditingHerd || isCommittingSelection ||
                              herdAuthorization?.authorization.canManageSharing != true)
                    if sharing.isStopping { ProgressView("Removing participant access") }
                }
            } header: {
                Text("Sharing — \(herd.name)")
            } footer: {
                Text("Only you can invite or remove participants. Invited people can edit Herd records, not manage access. Removing access does not delete your Herd.")
            }
        }
    }

    @ViewBuilder
    private var participantSharingSection: some View {
        if !dataAccessMode.isRecoveryMode,
           let sharing,
           let cloud = storageActivity?.snapshot.cloud,
           !cloud.accessState.blocksHerdAccess,
           let herd = directory.selectedHerd,
           herd.category == .shared,
           herd.sharingMetadata.access == .readOnly || herd.sharingMetadata.access == .readWrite {
            Section {
                if cloud.shared?.exporting?.issue == .permission {
                    Label("The last shared-store upload was denied. Check sharing access and iCloud activity; this does not identify which Herd was affected.", systemImage: "exclamationmark.icloud")
                } else if cloud.shared?.exporting?.issue == .network || cloud.shared?.importing?.issue == .network {
                    Label("Recent iCloud activity encountered a network problem. Local edits can continue while cached access permits them.", systemImage: "icloud.slash")
                }
                Button("Leave Shared Herd", role: .destructive) {
                    showsLeaveConfirmation = true
                }
                .disabled(hasSelectionChange || sharing.isLeaving || isCommittingSelection || isEditingHerd)
                if sharing.isLeaving { ProgressView("Leaving shared Herd") }
            } header: {
                Text("Shared Herd — \(herd.name)")
            } footer: {
                Text("Editing uses the last locally known sharing permissions. Changes saved offline may be rejected by iCloud if the owner removes your access before synchronization.")
            }
        }
    }

    @ViewBuilder
    private var deleteHerdSection: some View {
        if !dataAccessMode.isRecoveryMode,
           let herd = directory.selectedHerd, herd.category == .owned {
            Section {
                if deletionTask != nil || directory.isDeletingHerd {
                    ProgressView("Deleting Herd")
                } else {
                    Button(role: .destructive) {
                        deleteTarget = herd
                        showsDeleteConfirmation = true
                    } label: {
                        Label("Delete Herd", systemImage: "trash")
                    }
                    .disabled(!canDeleteCurrentHerd)
                    .confirmationDialog(
                        "Permanently delete this Herd?",
                        isPresented: $showsDeleteConfirmation,
                        titleVisibility: .visible,
                        presenting: deleteTarget
                    ) { herd in
                        Button("Delete Herd and All Records", role: .destructive) {
                            guard canDeleteCurrentHerd,
                                  directory.selectedHerd?.rootIdentity == herd.rootIdentity else { return }
                            deleteTarget = nil
                            deletionTask = Task { @MainActor in
                                defer { deletionTask = nil }
                                do {
                                    try await directory.deleteOwnedHerd(expectedRoot: herd)
                                    if draftHerd?.rootIdentity == herd.rootIdentity { draftHerd = nil }
                                } catch {
                                    directory.report(error)
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) { deleteTarget = nil }
                    } message: { herd in
                        Text("This permanently deletes \"\(herd.name)\" and its animals, pastures, records and history. If synced, the Herd is removed from iCloud and other devices lose access when they reconnect. This cannot be undone in yaHerd.")
                    }
                }
            } footer: {
                if storageActivity?.activePreference.isPaused == true {
                    Text("Resume iCloud synchronization before deleting this Herd.")
                } else if storageActivity?.snapshot.cloud != nil {
                    Text("An active, verified iCloud connection is required for permanent deletion. If interrupted after deletion begins, synchronization will retry.")
                } else {
                    Text("Permanently removes this Herd and all its associated records.")
                }
            }
        }
    }

    @ViewBuilder
    private var membershipSection: some View {
        if let verification = sharing?.graphVerification,
           directory.selectedHerdID != nil {
            Section {
                switch verification {
                case .checking:
                    ProgressView("Checking local Herd records")
                case .complete:
                    Label("Local record membership checked", systemImage: "checkmark.circle")
                case .waitingForMembership(let count):
                    Label("\(count) local records are awaiting share membership or zone information.", systemImage: "icloud.and.arrow.down")
                case .inconsistent:
                    Label("Herd relationships or share membership are inconsistent. No automatic record moves or deletions were attempted.", systemImage: "exclamationmark.triangle")
                case .unavailable:
                    Label("Record membership could not be verified.", systemImage: "exclamationmark.icloud")
                }
            } header: {
                Text("Herd Record Membership")
            } footer: {
                Text("This checks the selected Herd's local graph and cached record zones, not delivery to another device.")
            }
        }
    }

    private func recordCountDescription(for herd: AccessibleHerd) -> String {
        let animals = herd.animalRecordCount.map { "\($0) animal \($0 == 1 ? "record" : "records")" }
            ?? "Animal count unavailable"
        let pastures = herd.pastureCount.map { "\($0) \($0 == 1 ? "pasture" : "pastures")" }
            ?? "Pasture count unavailable"
        return "\(animals) · \(pastures)"
    }

    private func sharingDescription(for metadata: HerdSharingMetadata) -> String? {
        switch metadata {
        case .notConfigured:
            return "iCloud sharing unavailable"
        case .noCachedShare:
            return "Not shared — status not verified"
        case .unavailable:
            return "Sharing information unavailable"
        case let .shared(access, accepted, pending):
            switch access {
            case .owner:
                if let accepted, let pending {
                    if accepted == 0 && pending == 0 { return "Not shared — status not verified" }
                    var statuses: [String] = []
                    if accepted > 0 {
                        statuses.append("\(accepted) accepted \(accepted == 1 ? "participant" : "participants")")
                    }
                    if pending > 0 {
                        statuses.append("\(pending) pending \(pending == 1 ? "invitation" : "invitations")")
                    }
                    return statuses.joined(separator: " · ") + " — status not verified"
                }
                return "Share owner — status not verified"
            case .readOnly:
                return "Editing access required — contact the owner"
            case .readWrite:
                return "Participant — status not verified"
            case .pending:
                return "Invitation pending — status not verified"
            case .removed:
                return "Access removed — status not verified"
            case .unknown:
                return "Share access unknown"
            }
        }
    }

    private func commitSettings() {
        guard canCommitSettings else { return }
        guard hasSelectionChange, let herd = draftHerd else {
            finishSettings()
            return
        }
        beginOpeningHerd(herd: herd)
    }

    private func finishSettings() {
        navigation.confirmSettings(
            storageActivity: storageActivity,
            preference: applicationSettings.iCloudStoragePreference,
            dataAccessMode: dataAccessMode
        )
    }

    /// Claim the opening attempt before scheduling its task, so a rapid
    /// second tap cannot cancel the first and lose the newer selection.
    @discardableResult
    @MainActor
    private func beginOpeningHerd(herd: AccessibleHerd) -> Task<Void, Never>? {
        guard let attemptID = openingState.begin() else { return nil }
        validationTask?.cancel()
        let attempt = Task { @MainActor in await openHerd(herd: herd, attemptID: attemptID) }
        validationTask = attempt
        return attempt
    }

    @MainActor
    private func openHerd(herd: AccessibleHerd, attemptID: UUID) async {
        defer {
            if openingState.finish(attemptID) {
                validationTask = nil
            }
        }
        do {
            try await directory.selectHerdWhenReady(id: herd.id, expectedRoot: herd)
            guard !Task.isCancelled, openingState.isCurrent(attemptID) else { return }
            pendingHerd = nil
            draftHerd = nil
            // RootAppView owns selection-driven navigation reset/restoration.
            finishSettings()
        } catch {
            // A canceled or superseded validation cannot publish old state.
            if Task.isCancelled || error is CancellationError ||
                !openingState.isCurrent(attemptID) { return }
            if storageActivity?.snapshot.cloud != nil,
               HerdImportReadiness.isImportPending(error) {
                if directory.shouldContinueWaitingForHerd(id: herd.id) {
                    pendingHerd = herd
                } else {
                    pendingHerd = nil
                    directory.report(HerdDirectoryError.pendingHerdUnavailable)
                }
                return
            }
            pendingHerd = nil
            directory.report(error)
        }
    }
}

@MainActor
struct HerdDirectoryOpeningState {
    private(set) var activeAttemptID: UUID?

    var isOpening: Bool { activeAttemptID != nil }

    mutating func begin() -> UUID? {
        guard activeAttemptID == nil else { return nil }
        let id = UUID()
        activeAttemptID = id
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        activeAttemptID == id
    }

    @discardableResult
    mutating func finish(_ id: UUID) -> Bool {
        guard activeAttemptID == id else { return false }
        activeAttemptID = nil
        return true
    }

    mutating func cancel() {
        activeAttemptID = nil
    }
}

private struct HerdSharingSettingsView: View {
    let sharing: HerdSharingController
    let onChange: @MainActor () -> Void
    @State private var email = ""
    @State private var removal: HerdSharingRoster.Participant?
    @State private var copied = false
    @State private var deliveryTask: Task<Void, Never>?
    @State private var shareSheet: InvitationShareSheetItem?

    private var roster: HerdSharingRoster { sharing.presentation?.roster ?? .empty }
    private var recipient: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            inviteSection
            invitationDeliverySection
            participantSection
            if sharing.isPreparing { ProgressView("Updating sharing…") }
        }
        .disabled(sharing.isPreparing || deliveryTask != nil)
        .interactiveDismissDisabled(sharing.isPreparing || deliveryTask != nil)
        .onChange(of: roster.invitationDelivery) { _, _ in copied = false }
        .onChange(of: sharing.presentation?.id) { _, _ in
            deliveryTask?.cancel()
            shareSheet = nil
        }
        .onDisappear { deliveryTask?.cancel() }
        .sheet(item: $shareSheet) { item in
            InvitationActivitySheet(url: item.url) {
                if shareSheet?.id == item.id { shareSheet = nil }
            }
        }
        .navigationTitle("Herd Sharing")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                ToolbarDoneButton(accessibilityLabel: "Close Herd Sharing") { sharing.presentation = nil }
                    .disabled(sharing.isPreparing || deliveryTask != nil)
            }
        }
        .confirmationDialog("Remove this person's access?", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible) {
            Button("Remove Access", role: .destructive) {
                guard let participant = removal else { return }
                removal = nil
                Task { @MainActor in await sharing.update(.remove(participantID: participant.id), onChange: onChange) }
            }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: {
            Text("Their access or pending invitation will be revoked. Your Herd records remain unchanged.")
        }
    }

    private var inviteSection: some View {
        Section {
            TextField("Apple Account email", text: $email)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Invite") {
                deliverInvitation(email: recipient)
            }
            .disabled(recipient.isEmpty || !recipient.contains("@") ||
                      roster.participants.contains(where: \.requiresReview))
        } header: {
            Text("Invite People")
        } footer: {
            Text("Invite opens the share sheet so you can send the link. Only the specified Apple Account can accept; invitees can edit records but cannot invite others.")
        }
    }

    private var participantSection: some View {
        Section("Participants") {
            if roster.participants.contains(where: \.requiresReview) {
                Label("Remove unidentified or delegated access before inviting anyone else.", systemImage: "exclamationmark.shield")
                    .foregroundStyle(.secondary)
            }
            if roster.participants.isEmpty {
                Text("No participants or pending invitations.")
                    .foregroundStyle(.secondary)
            }
            ForEach(roster.participants) { participant in
                VStack(alignment: .leading, spacing: 6) {
                    Text(participant.name)
                    Text(participant.status).font(.footnote).foregroundStyle(.secondary)
                    Button("Remove Access", role: .destructive) { removal = participant }
                }
            }
        }
    }

    @ViewBuilder
    private var invitationDeliverySection: some View {
        switch roster.invitationDelivery {
        case .unavailable:
            EmptyView()
        case .waitingForLink:
            Section("Invitation Delivery") {
                Text("Invitation saved. The link is not available yet.")
                Button("Retry Invitation Delivery") { deliverInvitation() }
            }
        case .ready(let url):
            Section {
                Button {
                    deliverInvitation()
                } label: {
                    Label("Resend Invitation", systemImage: "square.and.arrow.up")
                }
                Button(copied ? "Invitation Link Copied" : "Copy Invitation Link") {
                    UIPasteboard.general.url = url
                    copied = true
                }
            } header: {
                Text("Invitation Delivery")
            } footer: {
                Text("Send the link using Mail, Messages, or another sharing option. If you cancel delivery, you can resend it here. Participants remain pending until they accept.")
            }
        }
    }

    private func deliverInvitation(email address: String? = nil) {
        guard deliveryTask == nil, let sessionID = sharing.presentation?.id else { return }
        let action = address.map { HerdSharingAction.invite(email: $0) } ?? .load
        deliveryTask = Task { @MainActor in
            defer { deliveryTask = nil }
            guard let updated = await sharing.update(action, waitForInvitationLink: true, onChange: onChange),
                  !Task.isCancelled, sharing.presentation?.id == sessionID else { return }
            if address != nil {
                email = ""
                copied = false
            }
            if case .ready(let url) = updated.invitationDelivery {
                shareSheet = InvitationShareSheetItem(url: url)
            }
        }
    }
}

private struct InvitationShareSheetItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// The system controls actual delivery. Dismissal does not change the Cloud
/// roster, since even a completed activity is not proof of acceptance.
private struct InvitationActivitySheet: UIViewControllerRepresentable {
    let url: URL
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onDismiss()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
