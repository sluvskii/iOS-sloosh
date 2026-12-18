import Foundation

enum ClipStreamPolicy {
    static func needsInspection(_ url: URL, backup: Bool) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return backup || host == "interkh.com" || host.hasSuffix(".interkh.com")
    }

    static func resumeTime(_ saved: Double?, start: Double, end: Double) -> Double {
        guard let saved, saved.isFinite, saved > start + 0.5, saved < end - 0.75 else { return start }
        return saved
    }

    static func canPrebuffer(connected: Bool, constrained: Bool, lowPower: Bool) -> Bool {
        connected && !constrained && !lowPower
    }
}

// One small per-account checkpoint. No video, signed URLs, or provider headers on disk.
@MainActor
final class ClipSessionProgressStore {
    private struct Checkpoint: Codable {
        var feedID: String?
        var positions: [String: Double] = [:]
        var order: [String] = []
    }

    private let defaults: UserDefaults
    private let key: String
    private var state: Checkpoint
    private var lastFlush = Date.distantPast
    private var dirty = false

    init(scope: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "sloosh.clip.resume.v1." + scope
        state = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Checkpoint.self, from: $0) } ?? Checkpoint()
    }

    var feedID: String? { state.feedID }

    func select(_ id: String) {
        guard id != state.feedID else { return }
        state.feedID = id
        dirty = true
        flush()
    }

    func getPosition(for id: String) -> Double? { state.positions[id] }

    func savePosition(_ seconds: Double, for id: String) {
        guard seconds.isFinite, seconds >= 0 else { return }
        if state.order.last != id {
            state.order.removeAll { $0 == id }
            state.order.append(id)
            while state.order.count > 40 {
                state.positions.removeValue(forKey: state.order.removeFirst())
            }
        }
        state.positions[id] = seconds
        dirty = true
        if Date().timeIntervalSince(lastFlush) >= 4 { flush() }
    }

    func clearPosition(for id: String) {
        guard state.positions.removeValue(forKey: id) != nil else { return }
        state.order.removeAll { $0 == id }
        dirty = true
        flush()
    }

    func flush() {
        guard dirty, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: key)
        lastFlush = Date()
        dirty = false
    }
}
