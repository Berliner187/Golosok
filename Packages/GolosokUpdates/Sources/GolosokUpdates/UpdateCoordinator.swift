import Foundation
import Observation

@MainActor
protocol UpdateClient: AnyObject {
    var canCheck: Bool { get }
    var automaticChecks: Bool { get set }
    var automaticDownloads: Bool { get set }
    var lastCheck: Date? { get }
    var sessionInProgress: Bool { get }
    func start(owner: UpdateCoordinator) throws
    func check()
}

@MainActor @Observable
public final class UpdateCoordinator {
    public private(set) var isRunning = false
    public private(set) var startupError: String?
    public private(set) var canCheck = false
    public private(set) var automaticChecks = false
    public private(set) var automaticDownloads = false
    public private(set) var lastCheck: Date?
    public private(set) var sessionInProgress = false
    public internal(set) var availableVersion: String?
    public let version: String
    public let build: String
    public let policy: UpdatePolicy

    private let client: any UpdateClient

    public convenience init(isBusy: @escaping @MainActor () -> Bool) {
        self.init(client: SparkleClient(), bundle: .main, isBusy: isBusy)
    }

    init(client: any UpdateClient, bundle: Bundle, isBusy: @escaping @MainActor () -> Bool) {
        self.client = client
        self.policy = UpdatePolicy(isBusy: isBusy)
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    public func start() {
        guard !isRunning, startupError == nil else { return }
        do {
            try client.start(owner: self)
            isRunning = true
            refresh()
        } catch {
            startupError = error.localizedDescription
        }
    }

    func refresh() {
        guard isRunning else { return }
        canCheck = client.canCheck
        automaticChecks = client.automaticChecks
        automaticDownloads = client.automaticDownloads
        lastCheck = client.lastCheck
        sessionInProgress = client.sessionInProgress
    }

    public func check() {
        guard isRunning, client.canCheck, !policy.waiting else { return }
        client.check()
        refresh()
    }

    public func setAutomaticChecks(_ enabled: Bool) {
        guard isRunning else { return }
        client.automaticChecks = enabled
        refresh()
    }

    public func setAutomaticDownloads(_ enabled: Bool) {
        guard isRunning, client.automaticChecks else { return }
        client.automaticDownloads = enabled
        refresh()
    }
}
