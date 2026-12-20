import AppKit
import Combine
import GolosokUpdates
import Observation

/// Includes work that can outlive the audio pipeline, such as a pending paste.
@MainActor @Observable
final class AppActivity {
    static let shared = AppActivity()

    private(set) var terminating = false
    private var pendingTasks = 0
    private var downloadingModel = false
    private var modelSubscription: AnyCancellable?

    var isBusy: Bool {
        AudioCapture.shared.recordingState.phase != .idle || pendingTasks > 0 || downloadingModel
    }

    func watchModels() {
        modelSubscription = ModelStore.shared.$downloadingID.sink { [weak self] id in
            self?.downloadingModel = id != nil
        }
    }

    func beginTask() { pendingTasks += 1 }
    func finishTask() { pendingTasks -= 1 }
    func beginTermination() { terminating = true }
}

extension AppDelegate {
    func startUpdates() {
        AppActivity.shared.watchModels()
        #if !DEBUG
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        updates.start()
        if let error = updates.startupError {
            AppLogger.shared.error("Updates", "Не удалось запустить Sparkle", details: error)
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Sparkle may install on normal quit without asking about relaunch first.
        guard updates.policy.canTerminate else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Голосок ещё работает")
            alert.informativeText = String(localized: "Завершите запись или дождитесь окончания обработки и загрузки файлов.")
            alert.runModal()
            return .terminateCancel
        }
        Task { @MainActor in
            guard await TranscriptSession.shared.finish() else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            NotificationCenter.default.post(name: .flushNoteEditor, object: nil)
            let capture = AudioCapture.shared
            let saved = await capture.flushHistorySave()
            let canQuit = saved || (capture.libraryReadOnly && capture.history.isEmpty)
            if canQuit { AppActivity.shared.beginTermination() }
            sender.reply(toApplicationShouldTerminate: canQuit)
        }
        return .terminateLater
    }
}
