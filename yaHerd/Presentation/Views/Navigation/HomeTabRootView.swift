import SwiftUI

struct HomeTabRootView: View {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(HerdDirectoryController.self) private var directory
    @Environment(StorageActivityController.self) private var storageActivity

    var body: some View {
        NavigationStack {
            Group {
                if herdSelection.currentHerdID != nil {
                    HomeView(
                        openAnimalList: { navigation.openAnimalList($0) },
                        openPastureList: { navigation.openPastureList($0) },
                        openFieldCheckArea: { navigation.openFieldCheckArea($0) },
                        openWorkArea: { navigation.openWorkArea($0) }
                    )
                    .id(herdSelection.selectionRevision)
                } else {
                    // Keep the normal Home navigation and Settings available.
                    // Do not present fake empty records or Herd-scoped actions.
                    List {
                        Section {
                            if let startup = storageActivity.startupStatus, !startup.showingLocalHerds {
                                Label(startup.title, systemImage: startup.isChecking ? "icloud" : "exclamationmark.icloud")
                                Text(startup.message)
                                    .foregroundStyle(.secondary)
                            } else {
                                switch directory.inventoryState {
                                case .loading, .waitingForImport, .incomplete:
                                    ProgressView("Loading Herd records…")
                                case .available where !directory.herds.isEmpty:
                                    Label("Select an existing Herd in Settings.", systemImage: "info.circle")
                                case .available:
                                    Label("No Herd records are available.", systemImage: "icloud")
                                case .accountChanged:
                                    Label("Apple Account changed", systemImage: "lock.icloud")
                                    Text("Sign in to the original Apple Account and reopen yaHerd to restore access to your Herds.")
                                        .foregroundStyle(.secondary)
                                case .accountUnavailable:
                                    Label("iCloud account unavailable", systemImage: "lock.icloud")
                                    Text("Check your iCloud sign-in and connection, then reopen yaHerd.")
                                        .foregroundStyle(.secondary)
                                case .unavailable, .importUnavailable, .ambiguous:
                                    Label("Herd records are currently unavailable.", systemImage: "exclamationmark.circle")
                                }
                            }
                        } footer: {
                            Text("Herds and storage information are available in Settings.")
                        }
                    }
                }
            }
            .yaherdInlineLargeNavigationTitle("Home")
            .appSettingsToolbar()
            .onAppear { navigation.isHomeRootVisible = true }
            .onDisappear { navigation.isHomeRootVisible = false }
        }
    }
}

struct DashboardTabRootView: View {
    var body: some View {
        NavigationStack {
            DashboardView()
                .yaherdInlineLargeNavigationTitle("Dashboard")
                .appSettingsToolbar()
        }
    }
}
