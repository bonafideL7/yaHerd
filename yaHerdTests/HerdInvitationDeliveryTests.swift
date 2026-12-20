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

@MainActor
final class HerdInvitationDeliveryWorkflowTests: XCTestCase {
    private let shareURL = URL(string: "https://www.icloud.com/share/example")!
    private let root = URL(string: "x-coredata://store/Herd/p1")!

    func testInviteReturnsSavedLinkWithoutReloading() async {
        let assembly = SharingAssemblyStub(responses: [pendingRoster(url: shareURL)])
        let controller = makeController(assembly)

        let result = await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}

        XCTAssertEqual(result?.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(controller.presentation?.roster.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(assembly.invitedEmails, ["invitee@example.com"])
        XCTAssertEqual(assembly.loadCount, 0)
        XCTAssertFalse(controller.isPreparing)
    }

    func testDelayedLinkRefreshesWithoutInvitingAgain() async {
        let assembly = SharingAssemblyStub(responses: [pendingRoster(url: nil), pendingRoster(url: shareURL)])
        let controller = makeController(assembly)

        let result = await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}

        XCTAssertEqual(result?.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(assembly.invitedEmails, ["invitee@example.com"])
        XCTAssertEqual(assembly.loadCount, 1)
    }

    func testUnavailableLinkStopsRetryingAndLeavesPendingInvitation() async {
        let assembly = SharingAssemblyStub(responses: Array(repeating: pendingRoster(url: nil), count: 4))
        let controller = makeController(assembly)

        let result = await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}

        XCTAssertEqual(result?.invitationDelivery, .waitingForLink)
        XCTAssertEqual(controller.presentation?.roster.invitationDelivery, .waitingForLink)
        XCTAssertEqual(assembly.invitedEmails.count, 1)
        XCTAssertEqual(assembly.loadCount, 3)
        XCTAssertFalse(controller.isPreparing)
    }

    func testResendLoadsExistingInvitationWithoutChangingParticipants() async {
        let pending = pendingRoster(url: shareURL)
        let assembly = SharingAssemblyStub(responses: [pending, pending])
        let controller = makeController(assembly)

        let initial = await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}
        let resent = await controller.update(.load, waitForInvitationLink: true) {}

        XCTAssertEqual(initial?.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(resent?.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(resent?.participants.map(\.id), initial?.participants.map(\.id))
        XCTAssertEqual(assembly.invitedEmails.count, 1)
        XCTAssertEqual(assembly.loadCount, 1)
    }

    func testResendDoesNotExposeLinkAfterAcceptanceOrRevocation() async {
        let assembly = SharingAssemblyStub(responses: [.empty])
        let controller = makeController(assembly, roster: pendingRoster(url: shareURL))

        let result = await controller.update(.load, waitForInvitationLink: true) {}

        XCTAssertEqual(result?.invitationDelivery, .unavailable)
        XCTAssertEqual(controller.presentation?.roster.invitationDelivery, .unavailable)
        XCTAssertTrue(assembly.invitedEmails.isEmpty)
    }

    func testCancelledDeliveryKeepsSuccessfullySavedParticipant() async {
        let assembly = SharingAssemblyStub(responses: [pendingRoster(url: shareURL)])
        let controller = makeController(assembly)
        let task = Task { @MainActor in
            await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}
        }
        assembly.onManage = { task.cancel() }

        let result = await task.value
        assembly.onManage = nil

        XCTAssertNil(result)
        XCTAssertEqual(controller.presentation?.roster.invitationDelivery, .ready(shareURL))
        XCTAssertEqual(assembly.invitedEmails.count, 1)
        XCTAssertFalse(controller.isPreparing)
    }

    func testChangedPresentationDiscardsReturnedLink() async {
        let assembly = SharingAssemblyStub(responses: [pendingRoster(url: shareURL)])
        let controller = makeController(assembly)
        assembly.onManage = { [weak controller] in controller?.presentation = nil }

        let result = await controller.update(.invite(email: "invitee@example.com"), waitForInvitationLink: true) {}

        XCTAssertNil(result)
        XCTAssertNil(controller.presentation)
        XCTAssertFalse(controller.isPreparing)
    }

    private func pendingRoster(url: URL?) -> HerdSharingRoster {
        HerdSharingRoster(participants: [
            .init(id: "invitee", name: "Invitee", status: "Pending", requiresReview: false, isPending: true)
        ], invitationURL: url)
    }

    private func makeController(_ assembly: SharingAssemblyStub, roster: HerdSharingRoster = .empty) -> HerdSharingController {
        let controller = HerdSharingController(assembly: assembly)
        controller.presentation = .init(id: UUID(), root: root, roster: roster)
        return controller
    }
}

@MainActor
private final class SharingAssemblyStub: PersistenceAssembly {
    private var responses: [HerdSharingRoster]
    private(set) var invitedEmails: [String] = []
    private(set) var loadCount = 0
    var onManage: (() -> Void)?

    init(responses: [HerdSharingRoster]) {
        self.responses = responses
    }

    func manageSelectedHerdSharing(expectedRoot: URL, action: HerdSharingAction) async throws -> HerdSharingRoster {
        switch action {
        case .invite(let email): invitedEmails.append(email)
        case .load: loadCount += 1
        case .remove, .removeAll: XCTFail("Unexpected participant removal")
        }
        guard !responses.isEmpty else {
            XCTFail("Unexpected sharing request")
            return .empty
        }
        let roster = responses.removeFirst()
        onManage?()
        return roster
    }

    var storageActivity: StorageActivitySnapshot { fatalError("Not used by invitation delivery") }
    var canRestoreOwnedBackup: Bool { false }
    func makeOwnedBackup() async throws -> Data { fatalError("Unexpected backup") }
    func restoreOwnedBackup(_ archive: HerdBackupArchive) async throws -> HerdBackupRestoreResult {
        fatalError("Unexpected restore")
    }
    func selectedHerdAuthorization(recordIdentity: URL?) -> HerdAuthorization { .denied() }
    func verifySelectedHerdGraph() async throws -> HerdGraphVerification { .unavailable }
    func stopSelectedHerdSharing(expectedRoot: URL) async throws { XCTFail("Unexpected stop sharing") }
    func leaveSelectedHerd() async throws { XCTFail("Unexpected leave") }
    func makeDependencies(dataAccessMode: AppDataAccessMode) -> AppDependencies { fatalError("Unexpected dependency request") }
}
