import Foundation
import Observation
import Testing
@testable import GolosokUpdates

@MainActor
private final class FakeClient: UpdateClient {
    var canCheck = true
    var automaticChecks = false
    var automaticDownloads = false
    var sessionInProgress = false
    var lastCheck: Date?
    var starts = 0
    var checks = 0
    var fails = false

    func start(owner: UpdateCoordinator) throws {
        starts += 1
        if fails { throw CocoaError(.fileReadCorruptFile) }
    }

    func check() {
        checks += 1
        canCheck = false
        sessionInProgress = true
    }
}

@MainActor @Observable
private final class Activity {
    var recording = true
    var processing = true
}

@MainActor
struct UpdateTests {
    @Test func startOnceAndFollowAvailability() {
        let client = FakeClient()
        let updates = UpdateCoordinator(client: client, bundle: .main) { false }
        updates.check()
        #expect(client.checks == 0)
        updates.start()
        updates.start()
        #expect(client.starts == 1)
        updates.check()
        updates.check()
        #expect(client.checks == 1)
        #expect(updates.sessionInProgress && !updates.canCheck)
        client.canCheck = true
        client.lastCheck = .now
        updates.refresh()
        #expect(updates.canCheck)
        #expect(updates.lastCheck == client.lastCheck)
    }

    @Test func configurationFailureDisablesChecks() {
        let client = FakeClient()
        client.fails = true
        let updates = UpdateCoordinator(client: client, bundle: .main) { false }
        updates.start()
        updates.check()
        #expect(!updates.isRunning && !updates.canCheck)
        #expect(updates.startupError != nil)
        #expect(client.checks == 0)
    }

    @Test func preferencesBelongToSparkle() {
        let client = FakeClient()
        let updates = UpdateCoordinator(client: client, bundle: .main) { false }
        updates.start()
        updates.setAutomaticDownloads(true)
        #expect(!client.automaticDownloads)
        updates.setAutomaticChecks(true)
        #expect(!updates.automaticDownloads)
        updates.setAutomaticDownloads(true)
        #expect(client.automaticDownloads)
        client.automaticDownloads = false
        updates.refresh()
        #expect(!updates.automaticDownloads)
    }

    @Test func restartWaitsForAllWork() async {
        let activity = Activity()
        let policy = UpdatePolicy { activity.recording || activity.processing }
        var calls = 0
        #expect(policy.postponeIfBusy { calls += 1 })
        activity.recording = false
        await Task.yield()
        #expect(policy.waiting && calls == 0)
        activity.processing = false
        for _ in 0..<100 where policy.waiting { await Task.yield() }
        #expect(!policy.waiting && calls == 1)
        #expect(!policy.postponeIfBusy { calls += 1 })
        #expect(calls == 1)
    }

    @Test func abortClearsPendingRestart() async {
        let activity = Activity()
        let policy = UpdatePolicy { activity.recording }
        var calls = 0
        #expect(policy.postponeIfBusy { calls += 1 })
        policy.cancel()
        activity.recording = false
        await Task.yield()
        #expect(calls == 0 && !policy.waiting)
    }
}
