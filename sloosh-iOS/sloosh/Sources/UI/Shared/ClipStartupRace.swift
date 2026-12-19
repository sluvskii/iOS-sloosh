import Foundation

/// A candidate never plays or takes audio focus. It must reach the requested
/// position before it can be handed to the visible card.
@MainActor
protocol ClipStartupCandidate: AnyObject {
    func prepare(at seconds: Double, completion: @escaping (Bool) -> Void)
    func discard()
}

/// Includes resolution, proxy setup, AVPlayer readiness and positioning in the
/// same deadline. A slow resolver must not hold up the other source or cleanup.
@MainActor
final class ClipStartupRace<Slot: ClipStartupCandidate> {
    typealias Attempt = ClipStreamPolicy.Attempt
    private let preferBackup: Bool
    private let recoveringPrimary: Bool
    private let start: Double
    private let make: @MainActor (Attempt) async -> Slot?
    private let completion: @MainActor (Slot?, Int) -> Void
    private let deadline: Duration
    private var jobs: [Int: Task<Void, Never>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]
    private var slots: [Int: Slot] = [:]
    private var alternate: Task<Void, Never>?
    private var nextIndex: Int
    private var finished = false

    init(preferBackup: Bool, retry: Int, start: Double, recoveringPrimary: Bool = false, deadline: Duration = .seconds(7),
         make: @escaping @MainActor (Attempt) async -> Slot?,
         completion: @escaping @MainActor (Slot?, Int) -> Void) {
        self.preferBackup = preferBackup
        self.recoveringPrimary = recoveringPrimary && !preferBackup
        self.nextIndex = retry
        self.start = start
        self.deadline = deadline
        self.make = make
        self.completion = completion
    }

    func begin(prepared: Slot?, delay: Duration = .seconds(2)) {
        let first = nextIndex
        if first == 0 || (first == 1 && recoveringPrimary) {
            alternate = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.nextIndex == first + 1 else { return }
                self.launch()
            }
        }
        launch(prepared: prepared)
    }

    private func launch(prepared: Slot? = nil) {
        guard !finished else { return }
        let index = nextIndex
        guard let attempt = ClipStreamPolicy.attempt(preferBackup: preferBackup, retry: index, recoveringPrimary: recoveringPrimary) else {
            cancel()
            completion(nil, index)
            return
        }
        nextIndex += 1
        timers[index] = Task { [weak self, deadline] in
            do { try await Task.sleep(for: deadline) } catch { return }
            self?.settle(index, ready: false)
        }
        if let prepared {
            position(prepared, index: index)
            return
        }
        jobs[index] = Task { [weak self, make] in
            guard !Task.isCancelled else { return }
            let slot = await make(attempt)
            guard let self, !Task.isCancelled, self.timers[index] != nil else {
                slot?.discard()
                return
            }
            if let slot { self.position(slot, index: index) }
            else { self.settle(index, ready: false) }
        }
    }

    private func position(_ slot: Slot, index: Int) {
        slots[index] = slot
        slot.prepare(at: start) { [weak self] ready in
            self?.settle(index, ready: ready)
        }
    }

    private func settle(_ index: Int, ready: Bool) {
        guard !finished, let timer = timers.removeValue(forKey: index) else { return }
        timer.cancel()
        jobs.removeValue(forKey: index)?.cancel()
        let slot = slots.removeValue(forKey: index)
        if ready, let slot {
            cancel()
            completion(slot, index)
        } else {
            slot?.discard()
            // Never refresh the primary credential while that source is
            // still positioning, and never run three players at once.
            if timers.isEmpty { launch() }
        }
    }

    func cancel() {
        finished = true
        alternate?.cancel()
        timers.values.forEach { $0.cancel() }
        jobs.values.forEach { $0.cancel() }
        slots.values.forEach { $0.discard() }
        timers.removeAll()
        jobs.removeAll()
        slots.removeAll()
    }
}
