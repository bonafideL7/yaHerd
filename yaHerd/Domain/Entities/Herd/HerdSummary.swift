//
//  HerdSummary.swift
//  yaHerd
//

import Foundation

struct HerdSummary: Identifiable, Equatable, Sendable {
    let publicID: UUID
    let name: String
    let createdAt: Date
    let updatedAt: Date

    var id: UUID { publicID }
}

/// Last locally available share information, not a live server authorization.
/// Inventory metadata contains no participant identities or invitation URLs.
enum HerdSharingMetadata: Codable, Equatable, Sendable {
    enum Access: Codable, Equatable, Sendable {
        case owner
        case readOnly
        case readWrite
        case pending
        case removed
        case unknown
    }

    case notConfigured
    case noCachedShare
    case unavailable
    case shared(access: Access, acceptedParticipants: Int?, pendingInvitations: Int?)

    /// An existing share zone does not mean anyone has been invited.
    var hasParticipantAccess: Bool {
        guard case let .shared(.owner, accepted?, pending?) = self else { return false }
        return accepted > 0 || pending > 0
    }

    var access: Access? {
        guard case let .shared(access, _, _) = self else { return nil }
        return access
    }
}

/// Transient owner-only roster; never stored in preferences or logged.
struct HerdSharingRoster: Sendable {
    struct Participant: Identifiable, Sendable {
        let id: String
        let name: String
        let status: String
        let requiresReview: Bool
        let isPending: Bool
    }

    enum InvitationDelivery: Equatable, Sendable {
        case unavailable
        case waitingForLink
        case ready(URL)
    }

    let participants: [Participant]
    let invitationDelivery: InvitationDelivery

    init(participants: [Participant], invitationURL: URL?) {
        self.participants = participants
        if participants.contains(where: \.requiresReview) || !participants.contains(where: \.isPending) {
            invitationDelivery = .unavailable
        } else if let invitationURL {
            invitationDelivery = .ready(invitationURL)
        } else {
            invitationDelivery = .waitingForLink
        }
    }

    static let empty = Self(participants: [], invitationURL: nil)
}

enum HerdSharingAction: Sendable {
    case load
    case invite(email: String)
    case remove(participantID: String)
    case removeAll
}

/// A complete local Herd root available in an owned or joined persistent store.
/// Shared access permissions are resolved separately; store location alone
/// must never be interpreted as permission to edit.
struct AccessibleHerd: Identifiable, Equatable, Sendable {
    enum Category: Equatable, Sendable {
        case owned
        case shared
    }

    let summary: HerdSummary
    let category: Category
    /// Local store-qualified identity of the actual root, not its application UUID.
    let rootIdentity: URL
    let sharingMetadata: HerdSharingMetadata
    /// Counts of records currently downloaded for this exact Herd root.
    /// Nil means the count could not be read, not that the Herd is empty.
    let animalRecordCount: Int?
    let pastureCount: Int?

    init(
        summary: HerdSummary,
        category: Category,
        rootIdentity: URL,
        sharingMetadata: HerdSharingMetadata = .notConfigured,
        animalRecordCount: Int? = nil,
        pastureCount: Int? = nil
    ) {
        self.summary = summary
        self.category = category
        self.rootIdentity = rootIdentity
        self.sharingMetadata = sharingMetadata
        self.animalRecordCount = animalRecordCount
        self.pastureCount = pastureCount
    }

    var id: UUID { summary.id }
    var name: String { summary.name }
}

/// Complete selectable Herds and whether other roots are awaiting metadata.
/// An incomplete root has no safe domain identity and is never selectable.
struct HerdInventory: Sendable {
    let herds: [AccessibleHerd]
    let hasIncompleteRoots: Bool
    let hasIncompleteOwnedRoots: Bool
    let ambiguousHerdIDs: Set<UUID>
    // Hidden roots can still need a metadata retry; do not expose them just
    // to signal that the inventory has unresolved sharing information.
    var hasUnresolvedSharingMetadata: Bool = false
}


/// Locally resolved authorization; the server remains authoritative.
struct HerdAuthorization: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case owner, participant, revoked, unavailable
    }

    let role: Role
    let canInsert: Bool
    let canUpdate: Bool
    let canDelete: Bool

    static func denied(_ role: Role = .unavailable) -> Self {
        Self(role: role, canInsert: false, canUpdate: false, canDelete: false)
    }

    var canManageSharing: Bool { role == .owner && canUpdate }
}
