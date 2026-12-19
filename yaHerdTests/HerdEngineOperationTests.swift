@preconcurrency import CoreData
import XCTest
@testable import yaHerd

@MainActor
final class HerdEngineOperationTests: XCTestCase {
    private actor Suspension {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        var hasWaiter: Bool { continuation != nil }

        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    func testStallReturnsBeforeRequestAndCancellationDrain() async throws {
        let request = Suspension()
        let cancellation = Suspension()
        let operation = HerdEngineOperation(timeout: .milliseconds(30), pollInterval: .milliseconds(5))

        do {
            try await operation.run(
                request: { await request.wait() },
                cancel: { await cancellation.wait() }
            )
            XCTFail("A suspended request must report a stall.")
        } catch HerdTransferError.stalled {
            // Both tasks deliberately ignore task cancellation.
        }
        let interrupted = await operation.interrupted
        let drained = await operation.isDrained
        let acceptsProgress = await operation.recordProgress()
        XCTAssertTrue(interrupted)
        XCTAssertFalse(drained)
        XCTAssertFalse(acceptsProgress)

        await request.release()
        let stillCancelling = await operation.isDrained
        XCTAssertFalse(stillCancelling)
        await cancellation.release()
        try await assertDrained(operation)
    }

    func testCallerCancellationAlsoQuarantinesRequest() async throws {
        let request = Suspension()
        let cancellation = Suspension()
        let operation = HerdEngineOperation(pollInterval: .milliseconds(5))
        let caller = Task {
            try await operation.run(
                request: { await request.wait() },
                cancel: { await cancellation.wait() }
            )
        }
        // Wait until the request is actually registered before cancelling.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !(await request.hasWaiter), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await request.hasWaiter
        XCTAssertTrue(started)
        caller.cancel()
        do {
            try await caller.value
            XCTFail("Caller cancellation must be reported.")
        } catch is CancellationError { }
        let drained = await operation.isDrained
        XCTAssertFalse(drained)
        await cancellation.release()
        await request.release()
        try await assertDrained(operation)
    }

    func testCancellationBeforeStartingDoesNotLaunchRequest() async throws {
        let operation = HerdEngineOperation()
        await operation.interrupt()
        do {
            try await operation.run(
                request: { XCTFail("A retired operation must not start.") },
                cancel: { XCTFail("There is no active request to cancel.") }
            )
            XCTFail("A retired operation must fail.")
        } catch is CancellationError { }
        let drained = await operation.isDrained
        XCTAssertTrue(drained)
    }

    func testSuccessfulRequestDrainsWithoutCancellation() async throws {
        let operation = HerdEngineOperation(pollInterval: .milliseconds(5))
        try await operation.run(request: {}, cancel: { XCTFail("Successful request must not be cancelled.") })
        let drained = await operation.isDrained
        let interrupted = await operation.interrupted
        XCTAssertTrue(drained)
        XCTAssertFalse(interrupted)
    }

    func testIndependentContainersReuseTheCompiledModel() async throws {
        let first = try await CoreDataPersistentContainer.inMemory()
        let second = try await CoreDataPersistentContainer.inMemory()
        XCTAssertTrue(first.persistentStoreCoordinator.managedObjectModel === second.persistentStoreCoordinator.managedObjectModel)
        XCTAssertFalse(first.persistentStoreCoordinator === second.persistentStoreCoordinator)
    }

    private func assertDrained(_ operation: HerdEngineOperation) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !(await operation.isDrained), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let drained = await operation.isDrained
        XCTAssertTrue(drained)
    }
}
