import Foundation
import Sparkle

@MainActor
final class SparkleClient: NSObject, UpdateClient, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    private weak var owner: UpdateCoordinator?
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
    )
    private var updater: SPUUpdater { controller.updater }
    private var observations: [NSKeyValueObservation] = []

    var canCheck: Bool { updater.canCheckForUpdates }
    var lastCheck: Date? { updater.lastUpdateCheckDate }
    var sessionInProgress: Bool { updater.sessionInProgress }
    var automaticChecks: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticDownloads: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    func start(owner: UpdateCoordinator) throws {
        self.owner = owner
        try updater.start()
        observe(\.canCheckForUpdates)
        observe(\.sessionInProgress)
        observe(\.lastUpdateCheckDate)
        observe(\.automaticallyChecksForUpdates)
        observe(\.automaticallyDownloadsUpdates)
    }

    private func observe<Value>(_ keyPath: KeyPath<SPUUpdater, Value>) {
        observations.append(updater.observe(keyPath, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.owner?.refresh() }
        })
    }

    func check() {
        controller.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Scheduled checks must not take keyboard focus from the dictation target.
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        owner?.availableVersion = handleShowingUpdate ? nil : update.displayVersionString
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        owner?.availableVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        owner?.availableVersion = nil
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        owner?.policy.postponeIfBusy(installHandler) ?? false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        owner?.policy.cancel()
        owner?.availableVersion = nil
    }
}
