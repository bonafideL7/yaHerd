import Foundation
import Observation

/// Owns the selected Herd and its local store-qualified root identity.
/// Preferences restore access only after a successful inventory read.
@MainActor
@Observable
final class AppCurrentHerdSelection: CurrentHerdSelectionReading {
    private(set) var currentHerdID: UUID?
    private(set) var selectionRevision: UInt64 = 0

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let preferenceKey: String
    @ObservationIgnored private var activeHerd: AccessibleHerd?

    private var storeCategoryPreferenceKey: String { preferenceKey + ".storeCategory" }
    private var rootIdentityPreferenceKey: String { preferenceKey + ".rootIdentity" }

    var selectedRootIdentity: URL? { activeHerd?.rootIdentity }
    var hasRememberedHerd: Bool {
        rememberedHerdID != nil
    }
    var isRememberedSelection: Bool {
        guard let activeHerd else { return false }
        return rememberedAccessibleHerd(from: [activeHerd]) != nil
    }

    private var rememberedHerdID: UUID? {
        UUID(uuidString: defaults?.string(forKey: preferenceKey) ?? "")
    }

    init(
        currentHerdID: UUID? = nil,
        defaults: UserDefaults? = nil,
        preferenceKey: String = "yaHerd.selectedHerdID.v1"
    ) {
        self.currentHerdID = currentHerdID
        self.defaults = defaults
        self.preferenceKey = preferenceKey
    }

    func rememberedAccessibleHerd(from accessibleHerds: [AccessibleHerd]) -> AccessibleHerd? {
        guard let rememberedHerdID else { return nil }
        let matches = accessibleHerds.filter { $0.id == rememberedHerdID }
        guard matches.count == 1, let herd = matches.first else { return nil }
        let category = herd.category == .owned ? "owned" : "shared"
        // UUID-only local preferences identify an owned Herd, never a shared one.
        guard (defaults?.string(forKey: storeCategoryPreferenceKey) ?? "owned") == category else {
            return nil
        }
        if let identity = defaults?.string(forKey: rootIdentityPreferenceKey),
           identity != herd.rootIdentity.absoluteString {
            return nil
        }
        return herd
    }

    /// Prefer the exact previous selection. A single accessible Herd can
    /// otherwise be the startup choice, even during unrelated cloud imports.
    /// Never substitute a different store-qualified root for a remembered UUID.
    func startupCandidate(
        from accessibleHerds: [AccessibleHerd], allowAutomaticChoice: Bool
    ) -> AccessibleHerd? {
        if let remembered = rememberedAccessibleHerd(from: accessibleHerds) {
            return remembered
        }
        guard allowAutomaticChoice, accessibleHerds.count == 1,
              let herd = accessibleHerds.first,
              herd.id != rememberedHerdID else { return nil }
        return herd
    }

    func restoreAccessibleHerd(
        from accessibleHerds: [AccessibleHerd], allowAutomaticChoice: Bool = true,
        remember: Bool = true
    ) {
        if let herd = startupCandidate(from: accessibleHerds, allowAutomaticChoice: allowAutomaticChoice) {
            activate(herd, remember: remember)
        }
    }

    /// A successfully read inventory is authoritative for the active root.
    /// Absence, ambiguity or replacement invalidates all existing UI work,
    /// while the preference remains available for a later explicit reopening.
    func revalidateActiveHerd(from accessibleHerds: [AccessibleHerd]) {
        guard let currentHerdID else { return }
        let matches = accessibleHerds.filter { $0.id == currentHerdID }
        guard matches.count == 1, let herd = matches.first,
              activeHerd == nil || (
                  activeHerd?.category == herd.category &&
                  activeHerd?.rootIdentity == herd.rootIdentity
              ) else {
            deferCurrentHerdUntilImportReady()
            return
        }
        // Metadata such as a renamed Herd does not change its selection revision.
        activeHerd = herd
    }

    func deferCurrentHerdUntilImportReady() {
        guard currentHerdID != nil else { return }
        activeHerd = nil
        currentHerdID = nil
        selectionRevision &+= 1
    }

    /// Only an explicitly confirmed permanent deletion clears the preference.
    /// A missing or inaccessible imported root is not sufficient.
    func forgetDeletedHerd(_ herd: AccessibleHerd) {
        if rememberedAccessibleHerd(from: [herd]) != nil {
            defaults?.removeObject(forKey: preferenceKey)
            defaults?.removeObject(forKey: storeCategoryPreferenceKey)
            defaults?.removeObject(forKey: rootIdentityPreferenceKey)
        }
        if currentHerdID == herd.id, selectedRootIdentity == herd.rootIdentity {
            deferCurrentHerdUntilImportReady()
        }
    }

    func selectAccessibleHerd(
        _ id: UUID,
        from accessibleHerds: [AccessibleHerd],
        remember: Bool = true
    ) throws {
        let matches = accessibleHerds.filter { $0.id == id }
        guard matches.count == 1, let herd = matches.first else {
            throw HerdRepositoryError.missingHerd
        }
        activate(herd, remember: remember)
    }

    private func activate(_ herd: AccessibleHerd, remember shouldRemember: Bool) {
        let changed = currentHerdID != herd.id
            || activeHerd?.category != herd.category
            || activeHerd?.rootIdentity != herd.rootIdentity
        activeHerd = herd
        currentHerdID = herd.id
        if changed { selectionRevision &+= 1 }
        if shouldRemember { remember(herd) }
    }

    private func remember(_ herd: AccessibleHerd) {
        defaults?.set(herd.id.uuidString, forKey: preferenceKey)
        defaults?.set(herd.category == .owned ? "owned" : "shared", forKey: storeCategoryPreferenceKey)
        defaults?.set(herd.rootIdentity.absoluteString, forKey: rootIdentityPreferenceKey)
    }
}
