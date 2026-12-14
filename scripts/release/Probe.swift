// Use Sparkle's information-only check. Never download or install the application.
import AppKit
import Sparkle

@MainActor
final class Probe: NSObject, SPUUpdaterDelegate {
    private var verified = false
    private let expected = CommandLine.arguments[1]

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        verified = appcast.signingValidationStatus == .succeeded
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        print("Offered", item.displayVersionString, "build", item.versionString, "verified", verified)
        exit(verified && expected == item.displayVersionString ? 0 : 1)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let code = (error as NSError).code
        print("Sparkle", code, error.localizedDescription, "verified", verified)
        if expected == "none", verified, code == 1001 { exit(0) }
        if expected == "invalid", !verified, code == 1000 { exit(0) }
        exit(1)
    }
}

@main
@MainActor
struct FeedCheck {
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let probe = Probe()
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: probe, userDriverDelegate: nil
        )
        try controller.updater.start()
        controller.updater.checkForUpdateInformation()
        withExtendedLifetime((controller, probe)) { RunLoop.main.run() }
    }
}
