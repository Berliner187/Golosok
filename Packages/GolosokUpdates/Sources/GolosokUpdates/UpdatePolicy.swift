import Observation

/// Read observable activity flags on the main actor only while a restart is pending.
@MainActor @Observable
public final class UpdatePolicy {
    private let isBusy: @MainActor () -> Bool
    private var pending: (() -> Void)?
    public var waiting: Bool { pending != nil }
    public var canTerminate: Bool { !isBusy() }

    init(isBusy: @escaping @MainActor () -> Bool) {
        self.isBusy = isBusy
    }

    func postponeIfBusy(_ install: @escaping () -> Void) -> Bool {
        guard !canTerminate else { return false }
        pending = install
        resumeWhenIdle()
        return true
    }

    func cancel() {
        pending = nil
    }

    private func resumeWhenIdle() {
        guard let install = pending else { return }
        let busy = withObservationTracking {
            isBusy()
        } onChange: { [weak self] in
            Task { @MainActor in self?.resumeWhenIdle() }
        }
        guard !busy else { return }
        pending = nil
        install()
    }
}
