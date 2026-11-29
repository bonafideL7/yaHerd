import SwiftUI

struct AnimalListContentList: View {
    @Environment(SelectedHerdAuthorizationController.self) private var herdAuthorization: SelectedHerdAuthorizationController
    @State private var inlineQuickAddRowBottom: CGFloat?

    let groupedAnimals: [AnimalSection]
    let shouldUseSections: Bool
    let batchMode: Bool
    let allowsInlineEditing: Bool
    @Binding var selectedAnimalIDs: Set<UUID>
    @Binding var collapsedSectionIDs: Set<String>
    let inlineEntryIsActive: Bool
    let inlineEntryIdentity: UUID
    let editingAnimalID: UUID?
    @Binding var inlineText: String
    @Binding var inlineSex: Sex
    @Binding var inlineBirthDate: Date
    @Binding var inlinePastureID: UUID?
    @Binding var inlineSireID: UUID?
    @Binding var inlineSire: String
    @Binding var inlineDamID: UUID?
    @Binding var inlineDam: String
    let pastureOptions: [PastureOption]
    let inlineHelperText: String
    let inlineFocusRequestID: UUID
    let onStartNewInlineEntry: () -> Void
    let onStartEditingAnimal: (AnimalSummary) -> Void
    let onOpenAnimalEditor: (UUID) -> Void
    let onSubmitInlineEntry: () -> Void
    let onPrepareInlinePicker: () -> Void
    let onShowInlineBirthDatePicker: () -> Void
    let onRequestInlineEntryFocus: () -> Void
    let onShowInlineDamPicker: () -> Void
    let onShowInlineSirePicker: () -> Void
    let onCommitInlineEntryFocusLoss: () -> Void
    let onCancelInlineEntry: () -> Void
    let onOpenInlineDetails: (UUID) -> Void
    let usesHardDelete: Bool
    let onPrimarySwipeAction: (AnimalSummary) -> Void
    let onRestoreArchivedRecord: (AnimalSummary) -> Void

    private var hasVisibleRows: Bool {
        groupedAnimals.contains { !$0.animals.isEmpty }
    }

    private var canStartInlineEntry: Bool {
        !batchMode && !inlineEntryIsActive && allowsInlineEditing && herdAuthorization.canMutate
    }

    var body: some View {
        List(selection: batchMode ? $selectedAnimalIDs : nil) {
            if inlineEntryIsActive && !batchMode && !hasVisibleRows {
                inlineEntryRow(mode: .new)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            ForEach(groupedAnimals) { section in
                Section {
                    if !isCollapsed(section) {
                        sectionRows(section.animals)
                    }
                } header: {
                    sectionHeader(for: section)
                } footer: {
                    if canStartInlineEntry && section.id == groupedAnimals.last?.id {
                        // Measure the existing section's end. A separate clear List row
                        // still creates a visible rounded group in insetGrouped style.
                        Color.clear
                            .frame(height: 0)
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.frame(in: .named("animalListQuickEntry")).minY
                            } action: { bottom in
                                inlineQuickAddRowBottom = bottom
                            }
                            .onDisappear { inlineQuickAddRowBottom = nil }
                    }
                }
            }

            if inlineEntryIsActive && !batchMode && hasVisibleRows && editingAnimalID == nil {
                inlineEntryRow(mode: .new)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .environment(\.editMode, .constant(batchMode ? .active : .inactive))
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.clear)
        .coordinateSpace(name: "animalListQuickEntry")
        .overlay(alignment: .bottom) {
            // Extend the tap target below the last section without inserting
            // another List row or covering any existing animal rows.
            if canStartInlineEntry, let rowBottom = inlineQuickAddRowBottom {
                GeometryReader { geometry in
                    if rowBottom > 0 && rowBottom < geometry.size.height {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            AnimalListInlineTapRow(
                                height: geometry.size.height - rowBottom,
                                onTap: onStartNewInlineEntry
                            )
                            .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private func sectionHeader(for section: AnimalSection) -> some View {
        if shouldUseSections {
            Button {
                withAnimation(.snappy) {
                    toggleSection(section)
                }
            } label: {
                AnimalListSectionHeader(
                    title: section.title,
                    count: section.animals.count,
                    showsDisclosure: true,
                    isCollapsed: isCollapsed(section)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sectionHeaderAccessibilityLabel(for: section))
            .accessibilityValue(isCollapsed(section) ? "Collapsed" : "Expanded")
            .accessibilityHint("Double-tap to \(isCollapsed(section) ? "expand" : "collapse") this group")
        } else if hasVisibleRows {
            AnimalListSectionHeader(
                title: nil,
                count: section.animals.count,
                showsDisclosure: false,
                isCollapsed: false
            )
        }
    }

    @ViewBuilder
    private func sectionRows(_ animals: [AnimalSummary]) -> some View {
        ForEach(animals) { animal in
            if batchMode {
                AnimalListRowContent(animal: animal)
                    .tag(animal.id)
                    .listRowBackground(batchRowBackground(for: animal))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width }
            } else if editingAnimalID == animal.id {
                inlineEntryRow(mode: .edit, animalID: animal.id)
                    .listRowBackground(Color.clear)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width }
            } else {
                if herdAuthorization.canMutate {
                    editableAnimalRow(animal)
                        .swipeActions(edge: .trailing, allowsFullSwipe: !animal.isArchived) {
                            trailingSwipeActions(for: animal)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            if animal.isArchived {
                                Button {
                                    onRestoreArchivedRecord(animal)
                                } label: {
                                    Label("Restore", systemImage: "arrow.uturn.backward")
                                }
                                .tint(AccessibleControlContrast.nativeSwipeBlue)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width }
                } else {
                    editableAnimalRow(animal)
                        .listRowBackground(Color.clear)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width }
                }
            }
        }
    }

    private func editableAnimalRow(_ animal: AnimalSummary) -> some View {
        Button {
            if herdAuthorization.canMutate {
                if allowsInlineEditing {
                    onStartEditingAnimal(animal)
                } else {
                    onOpenAnimalEditor(animal.id)
                }
            } else {
                onOpenInlineDetails(animal.id)
            }
        } label: {
            AnimalListRowContent(animal: animal)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if herdAuthorization.canMutate && allowsInlineEditing {
                Button {
                    onOpenAnimalEditor(animal.id)
                } label: {
                    Label("Full Editor", systemImage: "square.and.pencil")
                }
            }
            Button {
                onOpenInlineDetails(animal.id)
            } label: {
                Label("View Details", systemImage: "info.circle")
            }
        }
        .accessibilityHint(
            herdAuthorization.canMutate
                ? (allowsInlineEditing
                    ? "Double-tap to edit inline; long-press for full editor or details"
                    : "Double-tap to open the full editor; long-press for details")
                : "Double-tap to view this animal"
        )
    }

    private func inlineEntryRow(mode: AnimalListInlineEntryRow.Mode, animalID: UUID? = nil) -> some View {
        AnimalListInlineEntryRow(
            text: $inlineText,
            sex: $inlineSex,
            birthDate: $inlineBirthDate,
            pastureID: $inlinePastureID,
            sireID: $inlineSireID,
            sire: $inlineSire,
            damID: $inlineDamID,
            dam: $inlineDam,
            mode: mode,
            pastureOptions: pastureOptions,
            helperText: inlineHelperText,
            focusRequestID: inlineFocusRequestID,
            onSubmit: onSubmitInlineEntry,
            onPreparePicker: onPrepareInlinePicker,
            onShowBirthDatePicker: onShowInlineBirthDatePicker,
            onRequestFocus: onRequestInlineEntryFocus,
            onShowDamPicker: onShowInlineDamPicker,
            onShowSirePicker: onShowInlineSirePicker,
            onCommitFocusLoss: onCommitInlineEntryFocusLoss,
            onCancel: onCancelInlineEntry,
            detailsAnimalID: animalID,
            onOpenDetails: onOpenInlineDetails
        )
        .id(animalID ?? inlineEntryIdentity)
    }

    @ViewBuilder
    private func trailingSwipeActions(for animal: AnimalSummary) -> some View {
        if !animal.isArchived {
            Button {
                onPrimarySwipeAction(animal)
            } label: {
                if usesHardDelete {
                    Label("Delete", systemImage: "trash")
                } else {
                    Label("Archive", systemImage: "archivebox")
                }
            }
            .tint(usesHardDelete ? .red : .orange)
        }
    }

    @ViewBuilder
    private func batchRowBackground(for animal: AnimalSummary) -> some View {
        if selectedAnimalIDs.contains(animal.id) {
            Color.accentColor.opacity(0.14)
        } else {
            Color.clear
        }
    }

    private func isCollapsed(_ section: AnimalSection) -> Bool {
        shouldUseSections && collapsedSectionIDs.contains(section.id)
    }

    private func toggleSection(_ section: AnimalSection) {
        if collapsedSectionIDs.contains(section.id) {
            collapsedSectionIDs.remove(section.id)
        } else {
            collapsedSectionIDs.insert(section.id)
        }
    }

    private func sectionHeaderAccessibilityLabel(for section: AnimalSection) -> String {
        let countText = section.animals.count == 1 ? "1 animal" : "\(section.animals.count) animals"
        return "\(section.title), \(countText)"
    }
}

private struct AnimalListInlineTapRow: View {
    var height: CGFloat = 52
    let onTap: () -> Void

    var body: some View {
        Color.clear
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityElement()
            .accessibilityLabel("Add animal")
            .accessibilityHint("Double-tap to start a new inline animal entry")
    }
}

private struct AnimalListSectionHeader: View {
    let title: String?
    let count: Int
    let showsDisclosure: Bool
    let isCollapsed: Bool

    private var countText: String {
        count == 1 ? "1 animal" : "\(count) animals"
    }

    var body: some View {
        HStack(spacing: 8) {
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .accessibilityHidden(true)
            }

            if let title {
                Text(title)
            } else {
                Text(countText)
            }

            if title != nil {
                Spacer(minLength: 12)
                Text(countText)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption.weight(.semibold))
        .textCase(.uppercase)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy, value: isCollapsed)
    }
}
