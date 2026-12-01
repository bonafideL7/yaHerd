import SwiftUI

struct PastureTileListView: View {
    @Environment(\.pastureFeatureDependencies) private var pastureDependencies
    private var repository: any PastureListManagingRepository { pastureDependencies.listRepository }
    private var deletionCommand: any PastureDeletionPerforming { pastureDependencies.deletionCommand }
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @Environment(AppCurrentHerdSelection.self) private var herdSelection

    private let model: PastureTileListViewModel
    @Binding private var isManaging: Bool

    private let externalFilter: Binding<PastureListFilter>?
    private let onOpenPasture: ((UUID) -> Void)?
    private let onOpenFieldChecks: () -> Void
    private let onOpenWorkSessions: () -> Void
    private let onOpenSettings: () -> Void

    init(
        model: PastureTileListViewModel = PastureTileListViewModel(),
        isManaging: Binding<Bool>,
        filter: Binding<PastureListFilter>? = nil,
        onOpenPasture: ((UUID) -> Void)? = nil,
        onOpenFieldChecks: @escaping () -> Void = {},
        onOpenWorkSessions: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.model = model
        self._isManaging = isManaging
        self.externalFilter = filter
        self.onOpenPasture = onOpenPasture
        self.onOpenFieldChecks = onOpenFieldChecks
        self.onOpenWorkSessions = onOpenWorkSessions
        self.onOpenSettings = onOpenSettings
    }

    private var filterBinding: Binding<PastureListFilter> {
        Binding {
            externalFilter?.wrappedValue ?? model.internalFilter
        } set: { newValue in
            if let externalFilter {
                externalFilter.wrappedValue = newValue
            } else {
                model.internalFilter = newValue
            }
        }
    }

    private var filterValue: PastureListFilter {
        filterBinding.wrappedValue
    }

    private var filteredItems: [PastureSummary] {
        model.filteredItems(for: filterValue)
    }

    var body: some View {
        @Bindable var model = model

        pastureContent(draggedPasture: $model.draggedPasture)
        .disabled(model.isDeletingPastures)
        .navigationDestination(item: $model.selectedPasture) { pasture in
            PastureDetailView(pastureID: pasture.id)
        }
        .toolbar {
            if !isManaging {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Filter Pastures", selection: filterBinding) {
                            ForEach(PastureListFilter.allCases, id: \.self) { option in
                                Text(option.label).tag(option)
                            }
                        }

                        if filterValue != .all {
                            Divider()

                            Button {
                                filterBinding.wrappedValue = .all
                            } label: {
                                Label("Clear Filter", systemImage: "xmark.circle")
                            }
                        }
                    } label: {
                        Label(
                            "Filter",
                            systemImage: filterValue == .all
                                ? "line.3.horizontal.decrease.circle"
                                : "line.3.horizontal.decrease.circle.fill"
                        )
                        .labelStyle(.titleAndIcon)
                    }
                    .accessibilityLabel(
                        filterValue == .all
                            ? "Filter Pastures"
                            : "Filter Pastures, \(filterValue.label) active"
                    )
                    .disabled(model.isDeletingPastures)
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                PastureTileToolbar(
                    isManaging: isManaging,
                    onToggleManageMode: toggleManageMode,
                    onOpenFieldChecks: onOpenFieldChecks,
                    onOpenWorkSessions: onOpenWorkSessions,
                    onOpenSettings: onOpenSettings
                )
                .disabled(model.isDeletingPastures)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: 88)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if herdAuthorization.canInsert && !isManaging && !model.isDeletingPastures {
                PastureAddButton(onAddPasture: model.requestAddPasture)
                    .padding(.trailing, 24)
                    .padding(.bottom, 12)
            }
        }
        .sheet(isPresented: $model.isPresentingAddPasture) {
            AddPastureView {
                model.load(using: repository)
            }
        }
        .confirmationDialog(
            "Delete Pasture?",
            isPresented: deleteConfirmationBinding,
            titleVisibility: .visible
        ) {
            if let pasture = model.pasturePendingDeletion {
                Button("Delete \(pasture.name)", role: .destructive) {
                    guard herdAuthorization.canDelete,
                          let originatingHerdID = model.pendingDeletionHerdID,
                          let originatingSelectionRevision = model.pendingDeletionSelectionRevision else { return }
                    Task { @MainActor in
                        await model.deletePasture(
                            id: pasture.id,
                            deletionCommand: deletionCommand,
                            orderingRepository: repository,
                            selection: herdSelection,
                            originatingHerdID: originatingHerdID,
                            originatingSelectionRevision: originatingSelectionRevision
                        )
                    }
                }
                .disabled(!herdAuthorization.canDelete)
            }

            Button("Cancel", role: .cancel) {}
        } message: {
            if let pasture = model.pasturePendingDeletion {
                Text("This will permanently delete the pasture record for \(pasture.name). Historical pasture checks will remain available under Archived Pastures.")
            } else {
                Text("Historical pasture checks will remain available under Archived Pastures.")
            }
        }
        .onChange(of: herdAuthorization.authorization) { _, _ in
            if !herdAuthorization.canUpdate { isManaging = false }
        }
        .task(id: herdSelection.selectionRevision) {
            model.configure(selection: herdSelection)
            await model.observe(
                using: repository,
                mutationStream: pastureDependencies.mutationStream
            )
        }
        .alert("Can’t Complete Request", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "Unknown error")
        }
    }

    @ViewBuilder
    private func pastureContent(draggedPasture: Binding<PastureSummary?>) -> some View {
        let originatingSelectionRevision = herdSelection.selectionRevision
        if !model.hasLoaded || !model.isCurrentHerdSelection {
            initialContentView
        } else if model.items.isEmpty {
            PastureEmptyStateView(onAddPasture: { if herdAuthorization.canInsert { model.requestAddPasture() } })
        } else if isManaging {
            PastureManageGrid(
                items: model.items,
                draggedPasture: draggedPasture,
                onDelete: { pasture in
                    guard herdAuthorization.canDelete else { return }
                    model.requestDelete(
                        pasture,
                        originatingSelectionRevision: originatingSelectionRevision
                    )
                },
                onBeginDrag: { pasture in
                    guard herdAuthorization.canUpdate else { return }
                    model.beginDragging(
                        pasture,
                        originatingSelectionRevision: originatingSelectionRevision
                    )
                },
                onMove: { source, destination in
                    guard herdAuthorization.canUpdate else { return }
                    withAnimation(.snappy) {
                        model.moveDraggedPasture(
                            from: source,
                            to: destination,
                            originatingSelectionRevision: originatingSelectionRevision
                        )
                    }
                },
                onCommitMove: {
                    guard herdAuthorization.canUpdate else { return }
                    model.commitDragOrder(
                        using: repository,
                        originatingSelectionRevision: originatingSelectionRevision
                    )
                }
            )
        } else if filteredItems.isEmpty {
            PastureNoMatchesStateView(filter: filterValue) {
                filterBinding.wrappedValue = .all
            }
        } else {
            PastureTileGrid(
                items: filteredItems,
                filter: filterValue,
                totalCount: model.items.count,
                onSelect: openPasture,
                onBeginManaging: toggleManageMode,
                onClearFilter: {
                    filterBinding.wrappedValue = .all
                }
            )
        }
    }

    @ViewBuilder
    private var initialContentView: some View {
        if model.hasInitialLoadFailure {
            ContentUnavailableView {
                Label("Unable to Load Pastures", systemImage: "exclamationmark.triangle")
            } description: {
                Text("The pasture list could not be loaded.")
            } actions: {
                Button {
                    _ = model.load(using: repository)
                } label: {
                    Text("Try Again")
                        .readableAccentForeground()
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ProgressView("Loading Pastures")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func toggleManageMode() {
        guard herdAuthorization.canUpdate || isManaging else { return }
        withAnimation(.snappy) {
            isManaging.toggle()
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { newValue in
                if !newValue {
                    model.clearError()
                }
            }
        )
    }

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { model.pasturePendingDeletion != nil },
            set: { newValue in
                if !newValue {
                    model.clearPendingDeletion()
                }
            }
        )
    }
    private func openPasture(_ pasture: PastureSummary) {
        if let onOpenPasture {
            onOpenPasture(pasture.id)
        } else {
            model.select(pasture)
        }
    }

}
