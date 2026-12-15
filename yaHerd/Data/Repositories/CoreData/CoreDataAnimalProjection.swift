@preconcurrency import CoreData
import Foundation

enum CoreDataAnimalPayloadCodec {
    static func encodeDistinguishingFeatures(
        _ features: [DistinguishingFeature]
    ) throws -> Data {
        try JSONEncoder().encode(features.normalizedDistinguishingFeatureOrder)
    }

    static func decodeDistinguishingFeatures(
        _ data: Data?,
        animalID: UUID
    ) throws -> [DistinguishingFeature] {
        guard let data else {
            throw CoreDataAnimalRepositoryError.corruptDistinguishingFeatures(
                animalID: animalID
            )
        }
        do {
            return try JSONDecoder().decode([DistinguishingFeature].self, from: data)
        } catch {
            throw CoreDataAnimalRepositoryError.corruptDistinguishingFeatures(
                animalID: animalID
            )
        }
    }
}

enum CoreDataAnimalProjection {
    private struct TimelineProjectionEvent {
        let event: AnimalTimelineEvent
        let sourceID: UUID
        let kindOrder: Int
    }

    static func summary(
        _ animal: CDAnimal,
        now: Date = .now,
        calendar: Calendar = .current
    ) throws -> AnimalSummary {
        try CoreDataAnimalMutation.validateOwnedGraphIdentity(animal)
        let tags = managedTags(animal)
        let primary = try primaryTagFields(tags)
        let damPrimary = try animal.dam.map { try primaryTagFields(managedTags($0)) }

        // Validate every imported date before selecting the newest pregnancy check.
        // A missing date cannot be treated as older than a valid historical event.
        // Prefer the newest date, then the smallest persisted UUID on ties.
        // Match WorkingMapper.makeQueueItemEditorSnapshot's pregnancy-check ordering.
        var latestPregnancyCheck: (check: CDPregnancyCheck, date: Date)?
        for check in managedPregnancyChecks(animal) {
            let date = try pregnancyDate(check)
            if let latest = latestPregnancyCheck {
                if date < latest.date { continue }
                if date == latest.date {
                    guard try check.requiredID().uuidString < latest.check.requiredID().uuidString else {
                        continue
                    }
                }
            }
            latestPregnancyCheck = (check, date)
        }
        let latestPregnancyResult = try latestPregnancyCheck.map {
            try pregnancyResult($0.check)
        }
        let expectedCalvingDate: Date? = {
            guard latestPregnancyResult == .pregnant, let latestPregnancyCheck else {
                return nil
            }
            if let dueDate = latestPregnancyCheck.check.dueDate {
                return dueDate
            }
            return Calendar.current.date(
                byAdding: .day,
                value: CattleReproductionRules.gestationDays,
                to: latestPregnancyCheck.date
            )
        }()

        var lastTreatmentDate: Date?
        var hasCastrationOrBandingRecord = false
        for record in managedHealthRecords(animal) {
            // Validate every treatment and date, even after finding a match.
            let treatment = try healthTreatment(record)
            let date = try healthDate(record)
            if lastTreatmentDate.map({ date > $0 }) ?? true {
                lastTreatmentDate = date
            }
            if !hasCastrationOrBandingRecord {
                hasCastrationOrBandingRecord = AnimalTypeClassifier.isCastrationOrBandingTreatment(treatment)
            }
        }
        let sex = try sex(animal)
        let birthDate = try birthDate(animal)

        return AnimalSummary(
            id: (try animal.requiredID()),
            name: animal.name,
            displayTagNumber: primary.number,
            displayTagColorID: primary.colorID,
            damDisplayTagNumber: animal.dam == nil
                ? nil
                : (damPrimary?.number.isEmpty == false ? damPrimary?.number : AnimalDisplayTagFormatter.untaggedPlaceholder),
            damDisplayTagColorID: damPrimary?.colorID,
            sex: sex,
            animalType: AnimalTypeClassifier.classify(
                sex: sex,
                birthDate: birthDate,
                hasMaternalOffspring: !managedMaternalOffspring(animal).isEmpty,
                hasCastrationOrBandingRecord: hasCastrationOrBandingRecord,
                now: now,
                calendar: calendar
            ),
            firstDistinguishingFeature: try distinguishingFeatures(animal)
                .firstOrderedDistinguishingFeatureDescription,
            birthDate: birthDate,
            status: try status(animal),
            isArchived: animal.isArchived,
            pastureID: (try animal.currentPasture.map { try $0.requiredID() }),
            pastureName: try animal.currentPasture.map { try $0.validatedName() },
            location: animal.activeWorkingSession == nil ? .pasture : .workingPen,
            lastPregnancyCheckDate: latestPregnancyCheck?.date,
            lastPregnancyStatus: pregnancyStatus(latestPregnancyResult),
            expectedCalvingDate: expectedCalvingDate,
            lastTreatmentDate: lastTreatmentDate
        )
    }

    static func detail(_ animal: CDAnimal) throws -> AnimalDetailSnapshot {
        try CoreDataAnimalMutation.validateOwnedGraphIdentity(animal)
        let activeTags = try orderedTags(
            managedTags(animal),
            matching: AnimalTagService.activeTags
        )
        let inactiveTags = try orderedTags(
            managedTags(animal),
            matching: AnimalTagService.inactiveTags
        )
        let primary = try primaryTagFields(managedTags(animal))
        let maternalOffspring = try managedMaternalOffspring(animal)
            .map { offspring in
                (animal: offspring, birthDate: try birthDate(offspring), tagNumber: try primaryTagFields(managedTags(offspring)).number)
            }
            .sorted { lhs, rhs in
                if lhs.birthDate != rhs.birthDate {
                    return lhs.birthDate > rhs.birthDate
                }
                let tagOrder = lhs.tagNumber.localizedStandardCompare(rhs.tagNumber)
                if tagOrder != .orderedSame {
                    return tagOrder == .orderedAscending
                }
                return (try lhs.animal.requiredID()).uuidString < (try rhs.animal.requiredID()).uuidString
            }

        return AnimalDetailSnapshot(
            id: (try animal.requiredID()),
            name: animal.name,
            displayTagNumber: primary.number,
            displayTagColorID: primary.colorID,
            sex: try sex(animal),
            animalType: try animalType(animal),
            birthDate: try birthDate(animal),
            status: try status(animal),
            pastureID: (try animal.currentPasture.map { try $0.requiredID() }),
            pastureName: try animal.currentPasture.map { try $0.validatedName() },
            sireID: (try animal.sire.map { try $0.requiredID() }),
            sire: try animal.sire.map { try parentDisplayName($0) },
            damID: (try animal.dam.map { try $0.requiredID() }),
            dam: try animal.dam.map { try parentDisplayName($0) },
            distinguishingFeatures: try distinguishingFeatures(animal)
                .normalizedDistinguishingFeatureOrder,
            saleDate: animal.saleDate,
            salePrice: animal.salePrice?.doubleValue,
            reasonSold: animal.reasonSold,
            deathDate: animal.deathDate,
            causeOfDeath: animal.causeOfDeath,
            statusReferenceID: (try animal.statusReference.map { try $0.requiredID() }),
            statusReferenceName: try animal.statusReference.map { try statusReferenceName($0) },
            isArchived: animal.isArchived,
            archivedAt: animal.archivedAt,
            archiveReason: animal.archiveReason,
            activeTags: try activeTags.map(tagSnapshot),
            inactiveTags: try inactiveTags.map(tagSnapshot),
            location: animal.activeWorkingSession == nil ? .pasture : .workingPen,
            maternalOffspringCountIncludingArchived: managedMaternalOffspring(animal).count,
            maternalOffspring: try maternalOffspring.map { offspring in
                try summary(offspring.animal)
            }
        )
    }

    static func statusReferenceName(_ reference: CDAnimalStatusReference) throws -> String {
        guard let name = reference.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CoreDataAnimalStatusReferenceRepositoryError.invalidName(referenceID: (try reference.requiredID()))
        }
        return name
    }

    static func parentOption(_ animal: CDAnimal) throws -> AnimalParentOption {
        try CoreDataAnimalMutation.validateOwnedGraphIdentity(animal)
        let primary = try primaryTagFields(managedTags(animal))
        return AnimalParentOption(
            id: (try animal.requiredID()),
            name: animal.name,
            displayTagNumber: primary.number,
            displayTagColorID: primary.colorID,
            sex: try sex(animal),
            isArchived: animal.isArchived
        )
    }

    static func tagSnapshot(_ tag: CDAnimalTag) throws -> AnimalTagSnapshot {
        AnimalTagSnapshot(
            id: (try tag.requiredID()),
            number: try tagNumber(tag),
            colorID: (try tag.color.map { try $0.requiredID() }),
            isPrimary: tag.isPrimary,
            isActive: tag.isActive,
            assignedAt: try tagAssignmentDate(tag),
            removedAt: tag.removedAt
        )
    }

    static func timeline(_ animal: CDAnimal) throws -> [AnimalTimelineEvent] {
        try CoreDataAnimalMutation.validateOwnedGraphIdentity(animal)
        var events: [TimelineProjectionEvent] = [
            TimelineProjectionEvent(
                event: AnimalTimelineEvent(
                    id: "birth:primary:\((try animal.requiredID()).uuidString)",
                    date: try birthDate(animal),
                    type: .birth,
                    title: "Birth",
                    details: try birthEventDetails(animal)
                ),
                sourceID: (try animal.requiredID()),
                kindOrder: 0
            )
        ]

        for offspring in managedMaternalOffspring(animal) where !offspring.isArchived {
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "birth:offspring:\((try offspring.requiredID()).uuidString)",
                        date: try birthDate(offspring),
                        type: .birth,
                        title: "Offspring Recorded",
                        details: try offspringBirthEventDetails(offspring)
                    ),
                    sourceID: (try offspring.requiredID()),
                    kindOrder: 1
                )
            )
        }

        for record in managedHealthRecords(animal) {
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "health:\((try record.requiredID()).uuidString)",
                        date: try healthDate(record),
                        type: .health,
                        title: try healthTreatment(record),
                        details: record.notes
                    ),
                    sourceID: (try record.requiredID()),
                    kindOrder: 0
                )
            )
        }

        for check in managedPregnancyChecks(animal) {
            let result = try pregnancyResult(check)
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "pregnancy:\((try check.requiredID()).uuidString)",
                        date: try pregnancyDate(check),
                        type: .pregnancy,
                        title: "Pregnancy Check: \(result.rawValue.capitalized)",
                        details: check.technician
                    ),
                    sourceID: (try check.requiredID()),
                    kindOrder: 0
                )
            )
        }

        for movement in managedMovementRecords(animal) {
            guard let movementDate = movement.date else {
                throw CoreDataAnimalRepositoryError.missingMovementDate(recordID: (try movement.requiredID()))
            }
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "movement:\((try movement.requiredID()).uuidString)",
                        date: movementDate,
                        type: .movement,
                        title: "Pasture Movement",
                        details: "\(movement.fromPastureNameSnapshot ?? "—") → \(movement.toPastureNameSnapshot ?? "—")"
                    ),
                    sourceID: (try movement.requiredID()),
                    kindOrder: 0
                )
            )
        }

        for record in managedStatusRecords(animal) {
            guard let statusDate = record.date else {
                throw CoreDataAnimalRepositoryError.missingStatusHistoryDate(recordID: (try record.requiredID()))
            }
            let oldStatus = try statusHistoryValue(record.oldStatusRawValue, record: record)
            let newStatus = try statusHistoryValue(record.newStatusRawValue, record: record)
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "status:\((try record.requiredID()).uuidString)",
                        date: statusDate,
                        type: .status,
                        title: "Status Change",
                        details: "\(oldStatus.label) → \(newStatus.label)"
                    ),
                    sourceID: (try record.requiredID()),
                    kindOrder: 0
                )
            )
        }

        for tag in managedTags(animal) {
            let normalizedNumber = try tagNumber(tag).trimmingCharacters(in: .whitespacesAndNewlines)
            events.append(
                TimelineProjectionEvent(
                    event: AnimalTimelineEvent(
                        id: "tag:assigned:\((try tag.requiredID()).uuidString)",
                        date: try tagAssignmentDate(tag),
                        type: .tag,
                        title: "Tag Assigned",
                        details: normalizedNumber
                    ),
                    sourceID: (try tag.requiredID()),
                    kindOrder: 0
                )
            )
            if let removedAt = tag.removedAt {
                events.append(
                    TimelineProjectionEvent(
                        event: AnimalTimelineEvent(
                            id: "tag:retired:\((try tag.requiredID()).uuidString)",
                            date: removedAt,
                            type: .tag,
                            title: "Tag Retired",
                            details: normalizedNumber
                        ),
                        sourceID: (try tag.requiredID()),
                        kindOrder: 1
                    )
                )
            }
        }

        return events.sorted(by: timelineSort).map(\.event)
    }

    static func primaryTagFields(_ tags: [CDAnimalTag]) throws -> AnimalPrimaryTagFields {
        let states = try tags.map(tagState)
        // Preserve readable records while a concurrent tag edit is unresolved.
        // A conflict is not an untagged animal or an authoritative primary.
        let active = states.filter(\.isActive)
        if (!active.isEmpty && active.filter(\.isPrimary).count != 1) ||
            states.contains(where: { !$0.isActive && $0.isPrimary }) {
            return AnimalPrimaryTagFields(number: "Tag conflict", colorID: nil)
        }
        return AnimalTagService.primaryTagFields(
            in: states,
            fallbackNumber: "",
            fallbackColorID: nil
        )
    }

    static func tagNumber(_ tag: CDAnimalTag) throws -> String {
        guard let number = tag.number else {
            throw CoreDataAnimalRepositoryError.missingAnimalTagNumber(tagID: (try tag.requiredID()))
        }
        return number
    }

    static func tagState(_ tag: CDAnimalTag) throws -> AnimalTagState {
        AnimalTagState(
            id: (try tag.requiredID()),
            number: try tagNumber(tag),
            colorID: (try tag.color.map { try $0.requiredID() }),
            isPrimary: tag.isPrimary,
            isActive: tag.isActive,
            assignedAt: try tagAssignmentDate(tag),
            removedAt: tag.removedAt
        )
    }

    static func birthDate(_ animal: CDAnimal) throws -> Date {
        guard let date = animal.birthDate else {
            throw CoreDataAnimalRepositoryError.missingAnimalBirthDate(animalID: (try animal.requiredID()))
        }
        return date
    }

    static func tagAssignmentDate(_ tag: CDAnimalTag) throws -> Date {
        guard let assignedAt = tag.assignedAt else {
            throw CoreDataAnimalRepositoryError.missingTagAssignmentDate(tagID: (try tag.requiredID()))
        }
        return assignedAt
    }

    static func managedTags(_ animal: CDAnimal) -> [CDAnimalTag] {
        (animal.tags?.allObjects as? [CDAnimalTag]) ?? []
    }

    static func healthDate(_ record: CDHealthRecord) throws -> Date {
        guard let date = record.date else {
            throw CoreDataAnimalRepositoryError.missingHealthDate(recordID: (try record.requiredID()))
        }
        return date
    }

    static func healthTreatment(_ record: CDHealthRecord) throws -> String {
        guard let treatment = record.treatment else {
            throw CoreDataAnimalRepositoryError.corruptHealthTreatment(recordID: (try record.requiredID()))
        }
        return treatment
    }

    static func managedHealthRecords(_ animal: CDAnimal) -> [CDHealthRecord] {
        (animal.healthRecords?.allObjects as? [CDHealthRecord]) ?? []
    }

    static func managedPregnancyChecks(_ animal: CDAnimal) -> [CDPregnancyCheck] {
        (animal.pregnancyChecks?.allObjects as? [CDPregnancyCheck]) ?? []
    }

    static func pregnancyDate(_ check: CDPregnancyCheck) throws -> Date {
        guard let date = check.date else {
            throw CoreDataAnimalRepositoryError.missingPregnancyDate(recordID: (try check.requiredID()))
        }
        return date
    }

    static func managedMovementRecords(_ animal: CDAnimal) -> [CDMovementRecord] {
        (animal.movementRecords?.allObjects as? [CDMovementRecord]) ?? []
    }

    static func managedStatusRecords(_ animal: CDAnimal) -> [CDStatusRecord] {
        (animal.statusRecords?.allObjects as? [CDStatusRecord]) ?? []
    }

    static func managedMaternalOffspring(_ animal: CDAnimal) -> [CDAnimal] {
        (animal.damOffspring?.allObjects as? [CDAnimal]) ?? []
    }

    static func distinguishingFeatures(_ animal: CDAnimal) throws -> [DistinguishingFeature] {
        try CoreDataAnimalPayloadCodec.decodeDistinguishingFeatures(
            animal.distinguishingFeaturesData,
            animalID: (try animal.requiredID())
        )
    }

    static func animalType(
        _ animal: CDAnimal,
        now: Date = .now,
        calendar: Calendar = .current
    ) throws -> AnimalType {
        AnimalTypeClassifier.classify(
            sex: try sex(animal),
            birthDate: try birthDate(animal),
            hasMaternalOffspring: !managedMaternalOffspring(animal).isEmpty,
            hasCastrationOrBandingRecord: try managedHealthRecords(animal)
                .map { try healthTreatment($0) }
                .contains(where: AnimalTypeClassifier.isCastrationOrBandingTreatment),
            now: now,
            calendar: calendar
        )
    }

    static func parentDisplayName(_ animal: CDAnimal) throws -> String {
        let tag = try primaryTagFields(managedTags(animal)).number
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !tag.isEmpty {
            return tag
        }

        let name = animal.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            return name
        }

        switch try sex(animal) {
        case .female:
            return "Untagged dam"
        case .male:
            return "Untagged sire"
        case .unknown:
            return "Untagged animal"
        }
    }

    static func sex(_ animal: CDAnimal) throws -> Sex {
        guard let value = Sex(rawValue: animal.sexRawValue) else {
            throw CoreDataAnimalRepositoryError.invalidAnimalSexRawValue(
                animalID: (try animal.requiredID()),
                value: animal.sexRawValue
            )
        }
        return value
    }

    static func status(_ animal: CDAnimal) throws -> AnimalStatus {
        guard let rawValue = animal.statusRawValue,
              let value = AnimalStatus(rawValue: rawValue) else {
            throw CoreDataAnimalRepositoryError.invalidAnimalStatusRawValue(
                animalID: (try animal.requiredID()),
                value: animal.statusRawValue
            )
        }
        return value
    }

    private static func pregnancyResult(_ check: CDPregnancyCheck) throws -> PregnancyResult {
        guard let rawValue = check.resultRawValue,
              let value = PregnancyResult(rawValue: rawValue) else {
            throw CoreDataAnimalRepositoryError.invalidPregnancyResultRawValue(
                checkID: (try check.requiredID()),
                value: check.resultRawValue ?? ""
            )
        }
        return value
    }

    static func statusHistoryValue(
        _ rawValue: String?,
        record: CDStatusRecord
    ) throws -> AnimalStatus {
        guard let rawValue, let value = AnimalStatus(rawValue: rawValue) else {
            throw CoreDataAnimalRepositoryError.invalidStatusHistoryRawValue(
                recordID: (try record.requiredID()),
                value: rawValue
            )
        }
        return value
    }

    private static func orderedTags(
        _ tags: [CDAnimalTag],
        matching ordering: ([AnimalTagState]) -> [AnimalTagState]
    ) throws -> [CDAnimalTag] {
        let orderedIDs = ordering(try tags.map(tagState)).map(\.id)
        return try orderedIDs.compactMap { id in
            try tags.first { try $0.requiredID() == id }
        }
    }

    private static func timelineSort(
        _ lhs: TimelineProjectionEvent,
        _ rhs: TimelineProjectionEvent
    ) -> Bool {
        if lhs.event.date != rhs.event.date {
            return lhs.event.date > rhs.event.date
        }

        let localizedTitleOrder = lhs.event.title.localizedStandardCompare(rhs.event.title)
        if localizedTitleOrder != .orderedSame {
            return localizedTitleOrder == .orderedAscending
        }
        if lhs.event.title != rhs.event.title {
            return lhs.event.title < rhs.event.title
        }

        let lhsDetails = lhs.event.details ?? ""
        let rhsDetails = rhs.event.details ?? ""
        let localizedDetailsOrder = lhsDetails.localizedStandardCompare(rhsDetails)
        if localizedDetailsOrder != .orderedSame {
            return localizedDetailsOrder == .orderedAscending
        }
        if lhsDetails != rhsDetails {
            return lhsDetails < rhsDetails
        }

        let lhsTypeOrder = timelineTypeOrder(lhs.event.type)
        let rhsTypeOrder = timelineTypeOrder(rhs.event.type)
        if lhsTypeOrder != rhsTypeOrder {
            return lhsTypeOrder < rhsTypeOrder
        }

        if lhs.sourceID != rhs.sourceID {
            return lhs.sourceID.uuidString < rhs.sourceID.uuidString
        }

        return lhs.kindOrder < rhs.kindOrder
    }

    private static func timelineTypeOrder(_ type: AnimalTimelineEventType) -> Int {
        switch type {
        case .birth:
            return 0
        case .health:
            return 1
        case .pregnancy:
            return 2
        case .movement:
            return 3
        case .status:
            return 4
        case .tag:
            return 5
        }
    }

    private static func pregnancyStatus(_ result: PregnancyResult?) -> AnimalPregnancyStatus? {
        guard let result else {
            return nil
        }
        switch result {
        case .open:
            return .open
        case .pregnant:
            return .pregnant
        case .unknown:
            return .unknown
        }
    }

    private static func birthEventDetails(_ animal: CDAnimal) throws -> String? {
        var details: [String] = []
        if let dam = animal.dam {
            let display = try primaryTagFields(managedTags(dam)).number
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !display.isEmpty {
                details.append("Dam: \(display)")
            }
        }
        if let sire = animal.sire {
            let display = try primaryTagFields(managedTags(sire)).number
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !display.isEmpty {
                details.append("Sire: \(display)")
            }
        }
        return details.isEmpty ? nil : details.joined(separator: " • ")
    }

    private static func offspringBirthEventDetails(_ offspring: CDAnimal) throws -> String {
        var components = [
            "Offspring: \(try primaryTagFields(managedTags(offspring)).number)"
        ]
        let name = offspring.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            components.append("Name: \(offspring.name)")
        }
        if let sire = offspring.sire {
            let display = try primaryTagFields(managedTags(sire)).number
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !display.isEmpty {
                components.append("Sire: \(display)")
            }
        }
        return components.joined(separator: " • ")
    }
}


/// Shared Core Data relationship integrity boundary for direct Animal reads and M9 projections.
/// Kept outside the read-model actor so synchronous repository reads validate the same graph.
enum CoreDataAnimalReadGraphValidator {
    static func validateAnimalReadRelationships(
        _ animal: CDAnimal,
        herdID: UUID,
        validateOffspringSummaries: Bool = false
    ) throws {
        guard animal.herd?.id == herdID else {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDAnimal.coreDataEntityName,
                id: (try animal.requiredID()),
                expectedHerdID: herdID,
                actualHerdID: animal.herd?.id
            )
        }
        if let pasture = animal.currentPasture {
            // The relationship can arrive before its application identity.
            // Never project a linked pasture as an absent pasture.
            _ = try pasture.requiredID()
            if pasture.herd?.id != herdID {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDPasture.coreDataEntityName,
                    id: (try pasture.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: pasture.herd?.id
                )
            }
        }
        if let session = animal.activeWorkingSession,
           session.herd?.id != herdID {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: CDWorkingSession.coreDataEntityName,
                id: (try session.requiredID()),
                expectedHerdID: herdID,
                actualHerdID: session.herd?.id
            )
        }
        if let dam = animal.dam {
            guard dam.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDAnimal.coreDataEntityName,
                    id: (try dam.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: dam.herd?.id
                )
            }
            try validateTagRelationships(
                dam,
                herdID: herdID
            )
        }

        if let sire = animal.sire {
            try validateHerd(
                sire.herd?.id, herdID: herdID,
                entity: CDAnimal.coreDataEntityName, id: (try sire.requiredID())
            )
            try validateTagRelationships(sire, herdID: herdID)
        }
        if let reference = animal.statusReference {
            try validateHerd(
                reference.herd?.id, herdID: herdID,
                entity: CDAnimalStatusReference.coreDataEntityName, id: (try reference.requiredID())
            )
        }

        try validateTagRelationships(
            animal,
            herdID: herdID
        )
        for record in CoreDataAnimalProjection.managedHealthRecords(animal) {
            guard record.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDHealthRecord.coreDataEntityName,
                    id: (try record.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: record.herd?.id
                )
            }
            guard record.animal?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDHealthRecord.coreDataEntityName,
                    id: (try record.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: record.animal?.id
                )
            }
            if let session = record.workingSession {
                try validateHerd(
                    session.herd?.id, herdID: herdID,
                    entity: CDWorkingSession.coreDataEntityName, id: (try session.requiredID())
                )
            }
        }
        for check in CoreDataAnimalProjection.managedPregnancyChecks(animal) {
            guard check.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDPregnancyCheck.coreDataEntityName,
                    id: (try check.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: check.herd?.id
                )
            }
            guard check.animal?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDPregnancyCheck.coreDataEntityName,
                    id: (try check.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: check.animal?.id
                )
            }
            if let sire = check.sire {
                try validateHerd(
                    sire.herd?.id, herdID: herdID,
                    entity: CDAnimal.coreDataEntityName, id: (try sire.requiredID())
                )
            }
            if let session = check.workingSession {
                try validateHerd(
                    session.herd?.id, herdID: herdID,
                    entity: CDWorkingSession.coreDataEntityName, id: (try session.requiredID())
                )
            }
        }
        for offspring in CoreDataAnimalProjection.managedMaternalOffspring(animal) {
            guard offspring.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDAnimal.coreDataEntityName,
                    id: (try offspring.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: offspring.herd?.id
                )
            }
            guard offspring.dam?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDAnimal.coreDataEntityName,
                    id: (try offspring.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: offspring.dam?.id
                )
            }
            if validateOffspringSummaries {
                try validateAnimalReadRelationships(
                    offspring, herdID: herdID
                )
            }
        }
        for movement in CoreDataAnimalProjection.managedMovementRecords(animal) {
            guard movement.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDMovementRecord.coreDataEntityName,
                    id: (try movement.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: movement.herd?.id
                )
            }
            guard movement.animal?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDMovementRecord.coreDataEntityName,
                    id: (try movement.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: movement.animal?.id
                )
            }
        }
        for statusRecord in CoreDataAnimalProjection.managedStatusRecords(animal) {
            guard statusRecord.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDStatusRecord.coreDataEntityName,
                    id: (try statusRecord.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: statusRecord.herd?.id
                )
            }
            guard statusRecord.animal?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDStatusRecord.coreDataEntityName,
                    id: (try statusRecord.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: statusRecord.animal?.id
                )
            }
        }
    }

    static func validateTagRelationships(
        _ animal: CDAnimal,
        herdID: UUID
    ) throws {
        let tags = CoreDataAnimalProjection.managedTags(animal)
        for tag in tags {
            _ = try CoreDataAnimalProjection.tagNumber(tag)
            guard tag.herd?.id == herdID else {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDAnimalTag.coreDataEntityName,
                    id: (try tag.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: tag.herd?.id
                )
            }
            guard tag.animal?.objectID == animal.objectID else {
                throw CoreDataReadModelError.invalidAnimalRelationship(
                    entity: CDAnimalTag.coreDataEntityName,
                    id: (try tag.requiredID()),
                    expectedAnimalID: (try animal.requiredID()),
                    actualAnimalID: tag.animal?.id
                )
            }
            if let color = tag.color,
               color.herd?.id != herdID {
                throw CoreDataReadModelError.invalidHerdOwnership(
                    entity: CDTagColorDefinition.coreDataEntityName,
                    id: (try color.requiredID()),
                    expectedHerdID: herdID,
                    actualHerdID: color.herd?.id
                )
            }
        }

        let activeTags = tags.filter(\.isActive)
        guard activeTags.isEmpty || activeTags.filter(\.isPrimary).count == 1 else {
            throw CoreDataReadModelError.invalidActivePrimaryTagCardinality(
                animalID: (try animal.requiredID()),
                activeTagCount: activeTags.count,
                primaryTagCount: activeTags.filter(\.isPrimary).count
            )
        }
    }

    private static func validateHerd(
        _ actualHerdID: UUID?,
        herdID: UUID,
        entity: String,
        id: UUID
    ) throws {
        guard actualHerdID == herdID else {
            throw CoreDataReadModelError.invalidHerdOwnership(
                entity: entity, id: id,
                expectedHerdID: herdID, actualHerdID: actualHerdID
            )
        }
    }
}
