import Foundation
import XCTest
@testable import yaHerd

final class HerdInvitationDeliveryTests: XCTestCase {
    private let shareURL = URL(string: "https://www.icloud.com/share/example")!

    func testPendingNamedInviteeExposesSavedLinkForDelivery() {
        let roster = HerdSharingRoster(participants: [participant(pending: true)], invitationURL: shareURL)

        XCTAssertEqual(roster.invitationDelivery, .ready(shareURL))
    }

    func testPendingInviteeWithoutLinkCanReload() {
        let roster = HerdSharingRoster(participants: [participant(pending: true)], invitationURL: nil)

        XCTAssertEqual(roster.invitationDelivery, .waitingForLink)
    }

    func testRemovedOrAcceptedInviteesDoNotExposeDeliveryLink() {
        XCTAssertEqual(HerdSharingRoster.empty.invitationDelivery, .unavailable)
        XCTAssertEqual(
            HerdSharingRoster(participants: [], invitationURL: shareURL).invitationDelivery, .unavailable
        )
        XCTAssertEqual(
            HerdSharingRoster(participants: [participant(pending: false)], invitationURL: shareURL).invitationDelivery,
            .unavailable
        )
    }

    func testUnsafeAccessBlocksDeliveryEvenWithAnotherPendingInvitee() {
        let roster = HerdSharingRoster(
            participants: [participant(pending: true), participant(pending: false, requiresReview: true)],
            invitationURL: shareURL
        )

        XCTAssertEqual(roster.invitationDelivery, .unavailable)
    }

    private func participant(pending: Bool, requiresReview: Bool = false) -> HerdSharingRoster.Participant {
        .init(id: UUID().uuidString, name: "Invitee", status: pending ? "Pending" : "Accepted",
              requiresReview: requiresReview, isPending: pending)
    }
}
