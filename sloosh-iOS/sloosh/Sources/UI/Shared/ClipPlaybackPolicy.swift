import Foundation

// Keep the playhead visible on a stall, but never carry it across to an incoming clip.
enum ClipProgressMode {
    case loading, buffering, playback, scrubbing

    init(ready: Bool, playing: Bool, buffering: Bool, scrubbing: Bool) {
        if !ready { self = .loading }
        else if scrubbing { self = .scrubbing }
        else if playing && buffering { self = .buffering }
        else { self = .playback }
    }
}

enum ClipFeedOrder {
    // Anchor once per screen. Updating the anchor on every swipe would move the
    // scroll target under the user's finger. Preserve the order of the other items.
    static func startingWithSaved<Item: Identifiable>(_ items: [Item], saved: Item.ID?) -> [Item] {
        guard let saved, let index = items.firstIndex(where: { $0.id == saved }), index != 0 else { return items }
        var result = items
        let first = result.remove(at: index)
        result.insert(first, at: 0)
        return result
    }
}

enum ClipStreamPolicy {
    static func needsInspection(_ url: URL, backup: Bool) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return backup || host == "interkh.com" || host.hasSuffix(".interkh.com")
    }

    // A direct MP4 isn't an HLS playlist. Protected backup routes always
    // retain inspection, even if the URL has no recognizable extension.
    enum Route {
        case direct, primaryHLS, inspectedBackup
    }

    static func route(_ url: URL, backup: Bool) -> Route {
        if needsInspection(url, backup: backup) { return .inspectedBackup }
        return url.pathExtension.lowercased() == "m3u8" ? .primaryHLS : .direct
    }

    enum Attempt {
        case primary, freshPrimary, backup
    }

    static func attempt(preferBackup: Bool, retry: Int, recoveringPrimary: Bool = false) -> Attempt? {
        // After a playing primary stalls, renew its URL before switching tracks.
        // Keep the original three-slot limit and respect an explicit backup choice.
        if recoveringPrimary && !preferBackup {
            if retry == 1 { return .freshPrimary }
            if retry == 2 { return .backup }
        }
        switch (preferBackup, retry) {
        case (true, 0), (false, 1): return .backup
        case (true, 1), (false, 0): return .primary
        case (_, 2): return .freshPrimary
        default: return nil
        }
    }

    // AVPlayer can fetch the first audio/video segment before readyToPlay.
    // Give every rendition the same VOD start hint, keeping absolute timestamps
    // intact for precise seeking, replay, and the per-account checkpoint.
    static func startingPlaylist(_ playlist: String, at seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0,
              playlist.hasPrefix("#EXTM3U\n") else { return playlist }
        let offset = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds)
        let tag = "#EXT-X-START:TIME-OFFSET=\(offset),PRECISE=YES"
        let body = playlist.dropFirst("#EXTM3U\n".count)
        if body.contains("#EXT-X-START:") {
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            return "#EXTM3U\n\(tag)\n" + lines.filter { !$0.hasPrefix("#EXT-X-START:") }.joined(separator: "\n")
        }
        return "#EXTM3U\n\(tag)\n" + body
    }

    static func resumeTime(_ saved: Double?, start: Double, end: Double) -> Double {
        guard let saved, saved.isFinite, saved > start + 0.5, saved < end - 0.75 else { return start }
        return saved
    }

    // The disk snapshot can be reordered by the network refresh. Resolve
    // neighbours from the live order, including a reverse or multi-page drag.
    static func upcoming(in ids: [String], current: String, landing: String? = nil) -> [String] {
        guard ids.count > 1, let index = ids.firstIndex(of: current) else { return [] }
        let target = landing.flatMap { ids.firstIndex(of: $0) } ?? index
        let first = target == index ? (index + 1) % ids.count : target
        let step = target < index ? -1 : 1
        let second = (first + step + ids.count) % ids.count
        return second == index ? [ids[first]] : [ids[first], ids[second]]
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
