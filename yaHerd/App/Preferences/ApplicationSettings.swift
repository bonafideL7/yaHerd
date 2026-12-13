import Foundation
import Observation

@MainActor
@Observable
final class ApplicationSettings {
    nonisolated static let defaultTargetAcresPerHead = 3.0
    nonisolated static let defaultUsableAcreagePercent = 100
    nonisolated static let targetAcresPerHeadRange = 0.25...25.0
    nonisolated static let usableAcreagePercentRange = 10...100
    nonisolated static let maximumRecentPastures = 4

    @ObservationIgnored private let store: any ApplicationSettingsStore

    private var iCloudStoragePreferenceValue: ICloudStoragePreference
    private var dashboardEnabledValue: Bool
    private var hiddenDashboardSectionsValue: Set<DashboardSection>
    private var hardDeleteAnimalsValue: Bool
    private var inlineAnimalEditingEnabledValue: Bool
    private var targetAcresPerHeadDefaultValue: Double
    private var usableAcreagePercentDefaultValue: Int
    private var recentPastureIDsByHerdValue: [UUID: [UUID]]
    private var homeDismissedSetupSuggestionIDsByHerdValue: [UUID: Set<String>]
    private var homeSetupSuggestionsExpandedValue: Bool
    private var legacyRecentPastureNamesValue: [String]

    convenience init() {
        self.init(store: UserDefaultsApplicationSettingsStore())
    }

    init(store: any ApplicationSettingsStore) {
        self.store = store
        ApplicationSettingsKeyMigrator.migrate(store: store)

        self.iCloudStoragePreferenceValue = (
            store.object(forKey: ApplicationSettingKey.iCloudStoragePreference.rawValue) as? String
        ).flatMap(ICloudStoragePreference.init(rawValue:)) ?? .localOnly

        self.dashboardEnabledValue = Self.decodeBool(
            store.object(forKey: ApplicationSettingKey.dashboardEnabled.rawValue),
            defaultValue: false
        )
        let hiddenSectionIDs: Set<String> = Self.decodeStrings(
            store.object(forKey: ApplicationSettingKey.dashboardHiddenSections.rawValue),
            legacySeparator: ","
        )
        self.hiddenDashboardSectionsValue = Set(
            hiddenSectionIDs.compactMap(DashboardSection.init(rawValue:))
        )
        self.hardDeleteAnimalsValue = Self.decodeBool(
            store.object(forKey: ApplicationSettingKey.hardDeleteAnimals.rawValue),
            defaultValue: false
        )
        self.inlineAnimalEditingEnabledValue = Self.decodeBool(
            store.object(forKey: ApplicationSettingKey.inlineAnimalEditingEnabled.rawValue),
            defaultValue: false
        )
        self.targetAcresPerHeadDefaultValue = Self.validatedTargetAcresPerHead(
            Self.decodeDouble(
                store.object(forKey: ApplicationSettingKey.targetAcresPerHeadDefault.rawValue),
                defaultValue: Self.defaultTargetAcresPerHead
            )
        )
        self.usableAcreagePercentDefaultValue = Self.validatedUsableAcreagePercent(
            Self.decodeInt(
                store.object(forKey: ApplicationSettingKey.usableAcreagePercentDefault.rawValue),
                defaultValue: Self.defaultUsableAcreagePercent
            )
        )
        self.recentPastureIDsByHerdValue = Self.decodeRecentPasturesByHerd(
            store.object(forKey: ApplicationSettingKey.recentPastureIDs.rawValue)
        )
        self.homeDismissedSetupSuggestionIDsByHerdValue = Self.decodeHomeDismissalsByHerd(
            store.object(forKey: ApplicationSettingKey.homeDismissedSetupSuggestionIDs.rawValue)
        )
        self.homeSetupSuggestionsExpandedValue = Self.decodeBool(
            store.object(forKey: ApplicationSettingKey.homeSetupSuggestionsExpanded.rawValue),
            defaultValue: true
        )
        self.legacyRecentPastureNamesValue = Self.decodeStrings(
            store.object(forKey: ApplicationSettingKey.legacyRecentPastureNames.rawValue),
            legacySeparator: "|"
        )

        persistNormalizedValues()
    }

    var iCloudStoragePreference: ICloudStoragePreference {
        get { iCloudStoragePreferenceValue }
        set {
            guard iCloudStoragePreferenceValue != newValue else { return }
            iCloudStoragePreferenceValue = newValue
            persistChange(key: .iCloudStoragePreference, encodedValue: newValue.rawValue)
        }
    }

    var isDashboardEnabled: Bool {
        get { dashboardEnabledValue }
        set {
            guard dashboardEnabledValue != newValue else { return }
            dashboardEnabledValue = newValue
            persistChange(key: .dashboardEnabled, encodedValue: newValue)
        }
    }

    var hiddenDashboardSections: Set<DashboardSection> {
        get { hiddenDashboardSectionsValue }
        set {
            guard hiddenDashboardSectionsValue != newValue else { return }
            hiddenDashboardSectionsValue = newValue
            persistChange(
                key: .dashboardHiddenSections,
                encodedValue: newValue.map(\.rawValue).sorted()
            )
        }
    }

    func isDashboardSectionVisible(_ section: DashboardSection) -> Bool {
        !hiddenDashboardSections.contains(section)
    }

    var hardDeleteAnimals: Bool {
        get { hardDeleteAnimalsValue }
        set {
            guard hardDeleteAnimalsValue != newValue else { return }
            hardDeleteAnimalsValue = newValue
            persistChange(key: .hardDeleteAnimals, encodedValue: newValue)
        }
    }

    var inlineAnimalEditingEnabled: Bool {
        get { inlineAnimalEditingEnabledValue }
        set {
            guard inlineAnimalEditingEnabledValue != newValue else { return }
            inlineAnimalEditingEnabledValue = newValue
            persistChange(key: .inlineAnimalEditingEnabled, encodedValue: newValue)
        }
    }

    var targetAcresPerHeadDefault: Double {
        get { targetAcresPerHeadDefaultValue }
        set {
            let validatedValue = Self.validatedTargetAcresPerHead(newValue)
            guard targetAcresPerHeadDefaultValue != validatedValue else { return }
            targetAcresPerHeadDefaultValue = validatedValue
            persistChange(
                key: .targetAcresPerHeadDefault,
                encodedValue: validatedValue
            )
        }
    }

    var usableAcreagePercentDefault: Int {
        get { usableAcreagePercentDefaultValue }
        set {
            let validatedValue = Self.validatedUsableAcreagePercent(newValue)
            guard usableAcreagePercentDefaultValue != validatedValue else { return }
            usableAcreagePercentDefaultValue = validatedValue
            persistChange(
                key: .usableAcreagePercentDefault,
                encodedValue: validatedValue
            )
        }
    }

    /// Recent pasture navigation belongs to the selected Herd, not the device as a whole.
    /// UUIDs can be reused in different Herd scopes without implying the same record.
    func recentPastureIDs(for herdID: UUID) -> [UUID] {
        recentPastureIDsByHerdValue[herdID] ?? []
    }

    func setRecentPastureIDs(_ ids: [UUID], for herdID: UUID) {
        let validated = Self.validatedRecentPastureIDs(ids)
        guard recentPastureIDs(for: herdID) != validated else { return }
        if validated.isEmpty {
            recentPastureIDsByHerdValue.removeValue(forKey: herdID)
        } else {
            recentPastureIDsByHerdValue[herdID] = validated
        }
        persistChange(key: .recentPastureIDs, encodedValue: encodedRecentPasturesByHerd())
    }

    /// Setup guidance is evaluated against one Herd's records. Dismissing a
    /// suggestion in that Herd must not suppress it in another.
    func dismissedHomeSetupSuggestionIDs(for herdID: UUID) -> Set<String> {
        homeDismissedSetupSuggestionIDsByHerdValue[herdID] ?? []
    }

    func setDismissedHomeSetupSuggestionIDs(_ ids: Set<String>, for herdID: UUID) {
        let validated = Self.validatedStringSet(ids)
        guard dismissedHomeSetupSuggestionIDs(for: herdID) != validated else { return }
        if validated.isEmpty {
            homeDismissedSetupSuggestionIDsByHerdValue.removeValue(forKey: herdID)
        } else {
            homeDismissedSetupSuggestionIDsByHerdValue[herdID] = validated
        }
        persistChange(
            key: .homeDismissedSetupSuggestionIDs,
            encodedValue: encodedHomeDismissalsByHerd()
        )
    }

    var isHomeSetupSuggestionsExpanded: Bool {
        get { homeSetupSuggestionsExpandedValue }
        set {
            guard homeSetupSuggestionsExpandedValue != newValue else { return }
            homeSetupSuggestionsExpandedValue = newValue
            persistChange(
                key: .homeSetupSuggestionsExpanded,
                encodedValue: newValue
            )
        }
    }

    var legacyRecentPastureNames: [String] {
        legacyRecentPastureNamesValue
    }

    func clearLegacyRecentPastureNames() {
        guard !legacyRecentPastureNamesValue.isEmpty else { return }
        legacyRecentPastureNamesValue = []
        store.removeObject(forKey: ApplicationSettingKey.legacyRecentPastureNames.rawValue)
    }

    func resetToDefaults() {
        // Storage consent must not be reset by unrelated UI preferences.
        isDashboardEnabled = false
        hiddenDashboardSections = []
        hardDeleteAnimals = false
        inlineAnimalEditingEnabled = false
        targetAcresPerHeadDefault = Self.defaultTargetAcresPerHead
        usableAcreagePercentDefault = Self.defaultUsableAcreagePercent
        recentPastureIDsByHerdValue = [:]
        persistChange(key: .recentPastureIDs, encodedValue: encodedRecentPasturesByHerd())
        homeDismissedSetupSuggestionIDsByHerdValue = [:]
        persistChange(
            key: .homeDismissedSetupSuggestionIDs,
            encodedValue: encodedHomeDismissalsByHerd()
        )
        isHomeSetupSuggestionsExpanded = true
        clearLegacyRecentPastureNames()
    }

    private func persistNormalizedValues() {
        for key in ApplicationSettingKey.allCases {
            guard let value = encodedValue(for: key) else {
                store.removeObject(forKey: key.rawValue)
                continue
            }
            if key == .legacyRecentPastureNames, legacyRecentPastureNamesValue.isEmpty {
                store.removeObject(forKey: key.rawValue)
            } else {
                store.set(value, forKey: key.rawValue)
            }
        }
    }

    private func encodedValue(for key: ApplicationSettingKey) -> Any? {
        switch key {
        case .iCloudStoragePreference:
            iCloudStoragePreference.rawValue
        case .dashboardEnabled:
            isDashboardEnabled
        case .dashboardHiddenSections:
            hiddenDashboardSections.map(\.rawValue).sorted()
        case .hardDeleteAnimals:
            hardDeleteAnimals
        case .inlineAnimalEditingEnabled:
            inlineAnimalEditingEnabled
        case .targetAcresPerHeadDefault:
            targetAcresPerHeadDefault
        case .usableAcreagePercentDefault:
            usableAcreagePercentDefault
        case .recentPastureIDs:
            encodedRecentPasturesByHerd()
        case .homeDismissedSetupSuggestionIDs:
            encodedHomeDismissalsByHerd()
        case .homeSetupSuggestionsExpanded:
            isHomeSetupSuggestionsExpanded
        case .legacyRecentPastureNames:
            legacyRecentPastureNames
        }
    }

    private func persistChange(
        key: ApplicationSettingKey,
        encodedValue: Any
    ) {
        store.set(encodedValue, forKey: key.rawValue)
    }

    private static func decodeBool(_ value: Any?, defaultValue: Bool) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String {
            switch value.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: break
            }
        }
        return defaultValue
    }

    private static func decodeDouble(_ value: Any?, defaultValue: Double) -> Double {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String, let number = Double(value) { return number }
        return defaultValue
    }

    private static func decodeInt(_ value: Any?, defaultValue: Int) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let number = Int(value) { return number }
        return defaultValue
    }

    private static func decodeRecentPasturesByHerd(_ value: Any?) -> [UUID: [UUID]] {
        // The previous device-wide array or string has no trustworthy Herd identity;
        // never infer an owner from a matching pasture UUID on another Herd.
        guard let values = value as? [String: [String]] else { return [:] }
        var recentByHerd: [UUID: [UUID]] = [:]
        for (herdKey, pastureKeys) in values {
            guard let herdID = UUID(uuidString: herdKey) else { continue }
            let ids = validatedRecentPastureIDs(pastureKeys.compactMap(UUID.init(uuidString:)))
            if !ids.isEmpty {
                recentByHerd[herdID] = ids
            }
        }
        return recentByHerd
    }

    private func encodedRecentPasturesByHerd() -> [String: [String]] {
        var encoded: [String: [String]] = [:]
        for (herdID, pastureIDs) in recentPastureIDsByHerdValue {
            encoded[herdID.uuidString] = pastureIDs.map(\.uuidString)
        }
        return encoded
    }

    private static func decodeHomeDismissalsByHerd(_ value: Any?) -> [UUID: Set<String>] {
        // Previous unscoped dismissals do not identify which Herd owns the
        // guidance. Do not let them suppress setup steps in unrelated Herds.
        guard let values = value as? [String: [String]] else { return [:] }
        var dismissedByHerd: [UUID: Set<String>] = [:]
        for (herdKey, identifiers) in values {
            guard let herdID = UUID(uuidString: herdKey) else { continue }
            let dismissed = validatedStringSet(Set(identifiers))
            if !dismissed.isEmpty {
                dismissedByHerd[herdID] = dismissed
            }
        }
        return dismissedByHerd
    }

    private func encodedHomeDismissalsByHerd() -> [String: [String]] {
        var encoded: [String: [String]] = [:]
        for (herdID, identifiers) in homeDismissedSetupSuggestionIDsByHerdValue {
            encoded[herdID.uuidString] = identifiers.sorted()
        }
        return encoded
    }

    private static func decodeStrings(_ value: Any?, legacySeparator: Character) -> Set<String> {
        if let values = value as? [String] {
            return Set(values)
        }
        if let value = value as? String {
            return Set(value.split(separator: legacySeparator).map(String.init))
        }
        return []
    }

    private static func decodeStrings(_ value: Any?, legacySeparator: Character) -> [String] {
        let values: [String]
        if let storedValues = value as? [String] {
            values = storedValues
        } else if let storedValue = value as? String {
            values = storedValue.split(separator: legacySeparator).map(String.init)
        } else {
            values = []
        }

        var seen: Set<String> = []
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    private static func validatedTargetAcresPerHead(_ value: Double) -> Double {
        guard value.isFinite else { return defaultTargetAcresPerHead }
        return min(max(value, targetAcresPerHeadRange.lowerBound), targetAcresPerHeadRange.upperBound)
    }

    private static func validatedUsableAcreagePercent(_ value: Int) -> Int {
        min(max(value, usableAcreagePercentRange.lowerBound), usableAcreagePercentRange.upperBound)
    }

    private static func validatedRecentPastureIDs(_ values: [UUID]) -> [UUID] {
        var seen: Set<UUID> = []
        return values.filter { seen.insert($0).inserted }.prefix(maximumRecentPastures).map { $0 }
    }

    private static func validatedStringSet(_ values: Set<String>) -> Set<String> {
        Set(
            values
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(64)
        )
    }
}
