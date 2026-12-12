import Foundation

/// Move notifications carry no geometry. Read the latest frame once per main
/// queue turn and keep one sleeper while the drag extends the snap deadline.
@MainActor
final class PanelMoveScheduler {
    private var pending: (@MainActor () -> Void)?
    private var deadline: ContinuousClock.Instant?
    private var sleeper: Task<Void, Never>?

    func enqueue(_ action: @escaping @MainActor () -> Void) {
        guard pending == nil else { return }
        pending = action
        DispatchQueue.main.async { [weak self] in
            let work = self?.pending
            self?.pending = nil
            work?()
        }
    }

    func afterQuietPeriod(_ action: @escaping @MainActor () -> Void) {
        deadline = ContinuousClock.now.advanced(by: .milliseconds(140))
        guard sleeper == nil else { return }
        sleeper = Task { @MainActor [weak self] in
            while let next = self?.deadline {
                do {
                    try await Task.sleep(until: next, clock: .continuous)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard next == self?.deadline else { continue }
                self?.sleeper = nil
                self?.deadline = nil
                action()
                return
            }
        }
    }

    func cancel() {
        pending = nil
        sleeper?.cancel()
        sleeper = nil
        deadline = nil
    }
}
