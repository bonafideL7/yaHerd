import SwiftUI

struct PastureGroupListView: View {
    @Environment(\.pastureFeatureDependencies) private var pastureDependencies
    @Environment(AppCurrentHerdSelection.self) private var herdSelection
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    private var repository: any PastureGroupListRepository { pastureDependencies.groupListRepository }
    @State private var model = PastureGroupListViewModel()

    var body: some View {
        Group {
            if model.hasInitialLoadFailure {
                VStack(spacing: 12) {
                    ContentUnavailableView(
                        "Pasture Groups Unavailable",
                        systemImage: "arrow.clockwise",
                        description: Text(
                            model.errorMessage ?? "Pasture groups could not be loaded."
                        )
                    )
                    Button {
                        model.load(using: repository, selection: herdSelection)
                    } label: {
                        Label("Retry Loading Groups", systemImage: "arrow.clockwise")
                    }
                }
            } else if !model.isLoadedForCurrentSelection(herdSelection) {
                ProgressView("Loading pasture groups…")
            } else if model.groups.isEmpty {
                ContentUnavailableView(
                    "No Pasture Groups",
                    systemImage: "rectangle.3.group",
                    description: Text("Create groups to organize pastures by grazing and rest schedules.")
                )
            } else if let rowOrigin = model.loadedSelectionIdentity {
                List {
                    ForEach(model.groups) { group in
                        NavigationLink {
                            PastureGroupDetailView(
                                groupID: group.id,
                                originatingHerdID: rowOrigin.herdID,
                                originatingSelectionRevision: rowOrigin.revision
                            )
                        } label: {
                            PastureGroupRow(group: group)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", role: .destructive) {
                                guard herdAuthorization.canDelete else { return }
                                model.requestDelete(
                                    group,
                                    originatingHerdID: rowOrigin.herdID,
                                    originatingSelectionRevision: rowOrigin.revision,
                                    selection: herdSelection
                                )
                            }
                            .disabledWhenDataReadOnly()
                        }
                    }
                }
                .id(herdSelection.selectionRevision)
            }
        }
        .navigationTitle("Pasture Groups")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    guard herdAuthorization.canInsert else { return }
                    model.requestAddGroup()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Pasture Group")
                .disabled(!model.isLoadedForCurrentSelection(herdSelection))
                .disabledWhenDataReadOnly()
            }
        }
        .sheet(isPresented: $model.isPresentingAddGroup) {
            AddPastureGroupView {
                model.load(using: repository, selection: herdSelection)
            }
        }
        .confirmationDialog(
            "Delete Pasture Group?",
            isPresented: deleteConfirmationBinding,
            titleVisibility: .visible
        ) {
            if let group = model.groupPendingDeletion {
                Button("Delete \(group.name)", role: .destructive) {
                    guard herdAuthorization.canDelete else { return }
                    model.deleteGroup(
                        id: group.id, using: repository, selection: herdSelection
                    )
                }
                .disabled(!herdAuthorization.canDelete)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let group = model.groupPendingDeletion {
                Text("This will remove \(group.name) and unassign its pastures from the group. The pastures will not be deleted.")
            } else {
                Text("The pastures in this group will not be deleted.")
            }
        }
        .task {
            model.load(using: repository, selection: herdSelection)
        }
        .onChange(of: pastureDependencies.mutationStream.pastureRevision) { _, _ in
            model.load(using: repository, selection: herdSelection)
        }
        .onChange(of: herdSelection.selectionRevision) { _, _ in
            model.resetForHerdChange()
            model.load(using: repository, selection: herdSelection)
        }
        .alert("Can’t Complete Request", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "Unknown error")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil && !model.hasInitialLoadFailure },
            set: { newValue in
                if !newValue {
                    model.clearError()
                }
            }
        )
    }

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { model.groupPendingDeletion != nil },
            set: { newValue in
                if !newValue {
                    model.clearPendingDeletion()
                }
            }
        )
    }
}

private struct PastureGroupRow: View {
    let group: PastureGroupSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(group.name)
                .font(.headline)
            Text("\(group.pastureCount) pastures • Graze \(group.grazeDays)d • Rest \(group.restDays)d")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}
