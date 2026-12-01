/// Device-local consent, not a synchronized Herd preference.
nonisolated enum ICloudStoragePreference: String, Sendable {
    case localOnly
    case syncLocalData
    case connectToExisting

    var isEnabled: Bool { self != .localOnly }
    var usesSeparateStore: Bool { self == .connectToExisting }

    static var isSupportedByBuild: Bool {
        #if YAHERD_ICLOUD_PRODUCTION || YAHERD_ICLOUD_DEVELOPMENT
        true
        #else
        false
        #endif
    }
}

nonisolated enum ApplicationSettingKey: String, CaseIterable, Sendable {
    case iCloudStoragePreference = "settings.iCloudStoragePreference"
    case dashboardEnabled = "settings.dashboardEnabled"
    case dashboardHiddenSections = "settings.dashboardHiddenSections"
    case hardDeleteAnimals = "settings.hardDeleteAnimals"
    case inlineAnimalEditingEnabled = "settings.inlineAnimalEditingEnabled"
    case targetAcresPerHeadDefault = "settings.targetAcresPerHeadDefault"
    case usableAcreagePercentDefault = "settings.usableAcreagePercentDefault"
    case recentPastureIDs = "settings.recentPastureIDs"
    case homeDismissedSetupSuggestionIDs = "settings.homeDismissedSetupSuggestionIDs"
    case homeSetupSuggestionsExpanded = "settings.homeSetupSuggestionsExpanded"
    case legacyRecentPastureNames = "settings.legacy.recentPastureNames"

    var legacyKeys: [String] {
        switch self {
        case .iCloudStoragePreference:
            []
        case .dashboardEnabled:
            ["isDashboardEnabled"]
        case .dashboardHiddenSections:
            []
        case .hardDeleteAnimals:
            []
        case .inlineAnimalEditingEnabled:
            []
        case .targetAcresPerHeadDefault:
            ["targetAcresPerHeadDefault"]
        case .usableAcreagePercentDefault:
            ["usableAcreagePercentDefault"]
        case .recentPastureIDs:
            ["recentPastureIDs"]
        case .homeDismissedSetupSuggestionIDs:
            ["homeDismissedSetupSuggestionIDs"]
        case .homeSetupSuggestionsExpanded:
            ["homeSetupSuggestionsExpanded"]
        case .legacyRecentPastureNames:
            ["recentPastureNames"]
        }
    }
}

nonisolated enum ApplicationSettingsCatalog {
    static let currentSchemaVersion = 1
    static let schemaVersionKey = "settings.schemaVersion"
}
