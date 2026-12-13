//
//  AnimalListEmptyStateContainer.swift
//

import SwiftUI

struct AnimalListEmptyStateContainer: View {
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController

    let configuration: AnimalListEmptyStateConfiguration
    let hasItems: Bool
    let filtersAreActive: Bool
    let hasHiddenOffHerdAnimals: Bool
    let hasHiddenArchivedRecords: Bool
    let showRemovedStatuses: Bool
    let showArchivedRecords: Bool
    let allowsInlineEditing: Bool
    let onStartInlineEntry: () -> Void
    let onAddAnimal: () -> Void
    let onAddSampleData: (() -> Void)?
    let onAddLargeSampleData: (() -> Void)?
    let isSeedingSampleData: Bool
    let onClearFilters: () -> Void
    let onShowInactive: () -> Void
    let onShowArchivedRecords: () -> Void

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    if allowsInlineEditing && herdAuthorization.canMutate && !isSeedingSampleData {
                        onStartInlineEntry()
                    }
                }

            AnimalListEmptyStateView(
                configuration: configuration,
                hasItems: hasItems,
                filtersAreActive: filtersAreActive,
                hasHiddenOffHerdAnimals: hasHiddenOffHerdAnimals,
                hasHiddenArchivedRecords: hasHiddenArchivedRecords,
                showRemovedStatuses: showRemovedStatuses,
                showArchivedRecords: showArchivedRecords,
                onAddAnimal: onAddAnimal,
                onAddSampleData: onAddSampleData,
                onAddLargeSampleData: onAddLargeSampleData,
                isSeedingSampleData: isSeedingSampleData,
                onClearFilters: onClearFilters,
                onShowInactive: onShowInactive,
                onShowArchivedRecords: onShowArchivedRecords
            )
        }
    }
}
