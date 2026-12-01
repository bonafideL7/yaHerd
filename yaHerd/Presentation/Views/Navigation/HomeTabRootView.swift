import SwiftUI

struct HomeTabRootView: View {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(HerdDirectoryController.self) private var directory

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
                } else {
                    // Keep the normal Home navigation and Settings available.
                    // Do not present fake empty records or Herd-scoped actions.
                    List {
                        Section {
                            switch directory.inventoryState {
                            case .loading, .waitingForImport, .incomplete:
                                ProgressView("Loading Herd records…")
                            case .available where !directory.herds.isEmpty:
                                Label("Select an existing Herd in Settings.", systemImage: "info.circle")
                            case .available:
                                Label("No Herd records are available.", systemImage: "icloud")
                            case .accountUnavailable, .accountChanged:
                                Label("iCloud account access is unavailable.", systemImage: "exclamationmark.icloud")
                            case .unavailable, .importUnavailable, .ambiguous:
                                Label("Herd records are currently unavailable.", systemImage: "exclamationmark.circle")
                            }
                        } footer: {
                            Text("Herds and storage information are available in Settings.")
                        }
                    }
                }
            }
            .yaherdInlineLargeNavigationTitle("Home")
            .appSettingsToolbar()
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
