import SwiftUI

extension HomeView {
    @ViewBuilder
    var setupSuggestionsSection: some View {
        if hasSetupSuggestionRows {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy) {
                        applicationSettings.isHomeSetupSuggestionsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Setup Suggestions")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.primary)

                            Text(setupSuggestionsSummaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 12)

                        Image(systemName: applicationSettings.isHomeSetupSuggestionsExpanded ? "chevron.up" : "chevron.down")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .modifier(HomeGlassControlBackground(cornerRadius: 17, tint: .accentColor))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(RoundedRectangle(cornerRadius: HomeSuggestionLayout.sectionCornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Setup Suggestions")
                .accessibilityValue(applicationSettings.isHomeSetupSuggestionsExpanded ? "Expanded, \(setupSuggestionsSummaryText)" : "Collapsed, \(setupSuggestionsSummaryText)")
                .accessibilityHint(applicationSettings.isHomeSetupSuggestionsExpanded ? "Double tap to collapse" : "Double tap to expand")

                if applicationSettings.isHomeSetupSuggestionsExpanded {
                    setupSuggestionsCarousel
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.bottom, applicationSettings.isHomeSetupSuggestionsExpanded ? 12 : 0)
            .modifier(HomeGlassCardBackground(cornerRadius: HomeSuggestionLayout.sectionCornerRadius, tint: .accentColor))
            .clipShape(RoundedRectangle(cornerRadius: HomeSuggestionLayout.sectionCornerRadius, style: .continuous))
        }
    }

    var setupSuggestionsCarousel: some View {
        GlassEffectContainer(spacing: HomeSuggestionLayout.cardSpacing) {
            setupSuggestionsPeekCarousel
        }
    }

    var setupSuggestionsPeekCarousel: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: HomeSuggestionLayout.cardSpacing) {
                ForEach(visibleSetupSuggestionIDs, id: \.self) { id in
                    setupSuggestionRow(for: id)
                }
            }
            .padding(.vertical, HomeSuggestionLayout.carouselVerticalPadding)
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, HomeSuggestionLayout.carouselHorizontalPadding, for: .scrollContent)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHint(Text(visibleSetupSuggestionIDs.count > 1 ? "Swipe left or right for more setup suggestions." : ""))
    }

    var setupSuggestionsSummaryText: String {
        let count = visibleSetupSuggestionIDs.count
        return count == 1 ? "1 setup item" : "\(count) setup items"
    }

    @ViewBuilder
    func setupSuggestionRow(for id: HomeSetupSuggestionID) -> some View {
        switch id {
        case .addFirstPasture:
            HomeSuggestionButtonRow(
                title: "Add first pasture",
                subtitle: "Set up pasture checks and rotation.",
                systemImage: "leaf.fill",
                tint: .green,
                actionTitle: "Add",
                onAction: { presentAddPasture() },
                onDismiss: { dismissSetupSuggestion(.addFirstPasture) }
            )
        case .addFirstAnimal:
            HomeSuggestionButtonRow(
                title: "Add first animal",
                subtitle: "Create a herd record for fieldwork.",
                systemImage: "tag.fill",
                tint: .blue,
                actionTitle: "Add",
                onAction: { presentAddAnimal() },
                onDismiss: { dismissSetupSuggestion(.addFirstAnimal) }
            )
        case .startFirstPastureCheck:
            HomeSuggestionButtonRow(
                title: "Start a pasture check",
                subtitle: "Track rosters and missing animals.",
                systemImage: "checklist",
                tint: .purple,
                actionTitle: "Start",
                onAction: { presentFieldCheckStart() },
                onDismiss: { dismissSetupSuggestion(.startFirstPastureCheck) }
            )
        case .createWorkingTreatmentTemplate:
            HomeSuggestionNavigationRow(
                title: "Save common treatments",
                subtitle: "Reuse treatment sets during working sessions.",
                systemImage: "syringe.fill",
                tint: .orange,
                actionTitle: "Open",
                destination: { TreatmentTemplatesView() },
                onDismiss: { dismissSetupSuggestion(.createWorkingTreatmentTemplate) }
            )
        case .enableDashboard:
            HomeSuggestionNavigationRow(
                title: "Enable Dashboard",
                subtitle: "View herd summaries in a dedicated tab.",
                systemImage: "rectangle.3.group.fill",
                tint: .blue,
                actionTitle: "Open",
                destination: { DashboardRulesView() },
                onDismiss: { dismissSetupSuggestion(.enableDashboard) }
            )
        case .customizeTagColors:
            HomeSuggestionNavigationRow(
                title: "Customize tag colors",
                subtitle: "Add colors or prefixes for field identification.",
                systemImage: "tag.fill",
                tint: .yellow,
                actionTitle: "Open",
                destination: { TagColorLibraryView() },
                onDismiss: { dismissSetupSuggestion(.customizeTagColors) }
            )
        case .completePastureStockingData:
            HomeSuggestionButtonRow(
                title: "Complete stocking data",
                subtitle: "Set acreage and target acres per head.",
                systemImage: "ruler.fill",
                tint: .brown,
                actionTitle: "Open",
                onAction: { openPastureList(.missingStockingData) },
                onDismiss: { dismissSetupSuggestion(.completePastureStockingData) }
            )
        }
    }
}
