import Foundation

/// A manual engine request remains owned until both the request and its
/// cancellation have returned. The caller need not wait indefinitely to
/// report a failure, but must not reuse or replace an undrained engine.
actor HerdEngineOperation {
    private let clock = ContinuousClock()
    private let timeout: Duration
    private let pollInterval: Duration
    private var lastProgress: ContinuousClock.Instant
    private var result: Result<Void, Error>?
    private var requestTask: Task<Void, Never>?
    private var cancelRequest: (@Sendable () async -> Void)?
    private(set) var interrupted = false
    private var cancellationFinished = false

    init(timeout: Duration = .seconds(120), pollInterval: Duration = .milliseconds(250)) {
        self.timeout = timeout
        self.pollInterval = pollInterval
        lastProgress = clock.now
    }

    var isDrained: Bool {
        result != nil && (!interrupted || cancellationFinished)
    }

    func recordProgress() -> Bool {
        guard !interrupted else { return false }
        lastProgress = clock.now
        return true
    }

    func run(
        request: @escaping @Sendable () async throws -> Void,
        cancel: @escaping @Sendable () async -> Void
    ) async throws {
        precondition(requestTask == nil)
        guard !interrupted else { throw CancellationError() }
        try Task.checkCancellation()
        cancelRequest = cancel
        lastProgress = clock.now
        requestTask = Task { @concurrent in
            do {
                try Task.checkCancellation()
                try await request()
                await self.finish(.success(()))
            } catch {
                await self.finish(.failure(error))
            }
        }
        do {
            while result == nil && !interrupted {
                if clock.now - lastProgress >= timeout {
                    interrupt()
                    break
                }
                try await Task.sleep(for: pollInterval)
            }
            try Task.checkCancellation()
            guard !interrupted, let result else { throw HerdTransferError.stalled }
            try result.get()
        } catch {
            if Task.isCancelled || result == nil { interrupt() }
            throw error
        }
    }

    private func finish(_ outcome: Result<Void, Error>) {
        result = outcome
    }

    private func finishCancellation() {
        cancellationFinished = true
    }

    func interrupt() {
        guard !interrupted else { return }
        interrupted = true
        guard let cancelRequest else {
            result = .failure(CancellationError())
            cancellationFinished = true
            return
        }
        requestTask?.cancel()
        Task { @concurrent in
            await cancelRequest()
            await self.finishCancellation()
        }
    }
}
