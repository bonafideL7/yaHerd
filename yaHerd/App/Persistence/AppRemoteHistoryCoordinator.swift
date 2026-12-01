import Foundation

/// Owned by the app runtime, not a scene or feature. It provides the single
/// acknowledgement boundary between persistent history and the mutation stream.
@MainActor
final class AppRemoteHistoryCoordinator {
    private let wakeups: CoreDataHistoryWakeups
    private let task: Task<Void, Never>

    init(
        contextFactory: CoreDataContextFactory,
        wakeups: CoreDataHistoryWakeups,
        mutationCenter: ApplicationMutationCenter,
        herdDirectory: HerdDirectoryController
    ) {
        self.wakeups = wakeups
        herdDirectory.configureIntegrityInspection { wakeups.requestIntegrityInspection() }
        let consumer = CoreDataPersistentHistoryConsumer(contextFactory: contextFactory)
        task = Task { @MainActor in
            await consumer.run(wakeups: wakeups, refreshInventory: {
                // A metadata-only change has no history transaction. Retry
                // unknown cache reads independently of data acknowledgement.
                herdDirectory.refresh(reportErrors: false) &&
                    !herdDirectory.hasUnresolvedSharingMetadata
            }, reportIntegrity: { storeID, summary in
                guard !contextFactory.herdImportState.blocksHerdAccess else { return }
                herdDirectory.recordImportedIntegrity(storeID: storeID, summary: summary)
            }, reportInspection: { revision, summaries in
                herdDirectory.recordCompletedIntegrityInspection(
                    revision: revision, summaries: summaries
                )
            }) { changes in
                guard !contextFactory.herdImportState.blocksHerdAccess else { return false }
                // Resolve access first; feature reloads must see the new selection.
                guard herdDirectory.refresh(reportErrors: false),
                      !contextFactory.herdImportState.blocksHerdAccess else { return false }
                mutationCenter.recordRemoteChanges(
                    storeID: changes.storeID,
                    reasons: changes.reasons,
                    requiresFullRefresh: changes.requiresFullRefresh
                )
                return true
            }
        }
        // Catch commits made before the consumer was created or during downtime.
        wakeups.requestProcessing()
    }

    deinit { task.cancel() }

    func stop() {
        task.cancel()
        wakeups.finish()
    }

    func waitForStop() async { await task.value }

    func requestProcessing() { wakeups.requestProcessing() }
}
