import Foundation

@main
struct ClipStreamPolicyTests {
    @MainActor
    static func main() {
        precondition(ClipProgressMode(ready: false, playing: true, buffering: false, scrubbing: false) == .loading)
        precondition(ClipProgressMode(ready: false, playing: true, buffering: true, scrubbing: false) == .loading)
        precondition(ClipProgressMode(ready: true, playing: true, buffering: true, scrubbing: false) == .buffering)
        precondition(ClipProgressMode(ready: true, playing: true, buffering: true, scrubbing: true) == .scrubbing)
        precondition(ClipProgressMode(ready: true, playing: false, buffering: true, scrubbing: false) == .playback)
        precondition(ClipProgressMode(ready: true, playing: true, buffering: false, scrubbing: false) == .playback)
        print("Moment progress track startup, stall, scrub, pause and recovery passed.")

        struct Page: Identifiable { let id: String }
        let ids = ["a", "b", "c", "d"]
        let pages = ids.map { Page(id: $0) }
        for saved in ids {
            let order = ClipFeedOrder.startingWithSaved(pages, saved: saved).map(\.id)
            precondition(order == [saved] + ids.filter { $0 != saved })
            precondition(ClipStreamPolicy.upcoming(in: order, current: saved) == Array(order[1...2]))
        }
        precondition(ClipFeedOrder.startingWithSaved(pages, saved: "deleted").map(\.id) == ids)
        precondition(ClipFeedOrder.startingWithSaved(pages, saved: nil).map(\.id) == ids)
        print("Moment feed includes every page after a restored clip.")

        precondition(ClipStreamPolicy.upcoming(in: [], current: "a").isEmpty)
        precondition(ClipStreamPolicy.upcoming(in: ["a"], current: "a").isEmpty)
        precondition(ClipStreamPolicy.upcoming(in: ["a", "b"], current: "a") == ["b"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "a") == ["b", "c"])
        precondition(ClipStreamPolicy.upcoming(in: ["a", "d", "b", "c"], current: "a") == ["d", "b"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "d") == ["a", "b"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "c", landing: "b") == ["b", "a"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "a", landing: "c") == ["c", "d"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "a", landing: "deleted") == ["b", "c"])
        precondition(ClipStreamPolicy.upcoming(in: ids, current: "deleted").isEmpty)
        print("Moment prefetch after feed reorder, reverse swipe and deletion passed.")
        let known = URL(string: "https://cdn.interkh.com/film/master.m3u8")!
        let alternate = URL(string: "https://video.example.org/film/master.m3u8")!
        precondition(ClipStreamPolicy.needsInspection(known, backup: false))
        precondition(ClipStreamPolicy.needsInspection(alternate, backup: true))
        precondition(!ClipStreamPolicy.needsInspection(alternate, backup: false))
        precondition(!ClipStreamPolicy.needsInspection(URL(string: "https://interkh.com.example.org/x")!, backup: false))

        precondition(ClipStreamPolicy.route(alternate, backup: false) == .primaryHLS)
        precondition(ClipStreamPolicy.route(known, backup: false) == .inspectedBackup)
        precondition(ClipStreamPolicy.route(alternate, backup: true) == .inspectedBackup)
        let mp4 = URL(string: "https://video.example.org/film.mp4")!
        precondition(ClipStreamPolicy.route(mp4, backup: false) == .direct)
        precondition(ClipStreamPolicy.route(mp4, backup: true) == .inspectedBackup)
        let headers = [AllohaStreamHeaderPolicy.playlistControlKey: "playlist",
                       AllohaStreamHeaderPolicy.segmentControlKey: "segment"]
        precondition(AllohaStreamHeaderPolicy.effectiveHeaders(from: headers, isPlaylist: true) == ["Accepts-Controls": "playlist"])
        precondition(AllohaStreamHeaderPolicy.effectiveHeaders(from: headers, isPlaylist: false) == ["Accepts-Controls": "segment"])

        let primary = (0...3).map { ClipStreamPolicy.attempt(preferBackup: false, retry: $0) }
        let backup = (0...3).map { ClipStreamPolicy.attempt(preferBackup: true, retry: $0) }
        precondition(primary == [.primary, .backup, .freshPrimary, nil])
        precondition(backup == [.backup, .primary, .freshPrimary, nil])

        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nindex-v1.m3u8\n"
        let media = "#EXTM3U\r\n#EXT-X-START:TIME-OFFSET=0\r\n#EXT-X-TARGETDURATION:8\r\n"
            + (1...90).map { "#EXTINF:8,\r\nseg-\($0)-a1.ts\r\n" }.joined() + "#EXT-X-ENDLIST\r\n"
        for input in [master, media, media.replacingOccurrences(of: "-a1", with: "-v1")] {
            let rewritten = PlaybackHlsRewriter.rewriteMediaPlaylist(content: input, baseUrl: known, isCollaps: true) {
                "http://127.0.0.1:50000/" + $0
            }
            let start = 655.615469514
            let ready = ClipStreamPolicy.startingPlaylist(rewritten, at: start)
            precondition(ready.hasPrefix("#EXTM3U\n#EXT-X-START:TIME-OFFSET=655.615,PRECISE=YES\n"))
            precondition(ready.components(separatedBy: "#EXT-X-START:").count == 2)
            precondition(ready.contains("http://127.0.0.1:50000/"))
            precondition(ClipStreamPolicy.startingPlaylist(ready, at: start) == ready)
            if input != master {
                let timeline = PlaybackHlsRewriter.extractTimelineEntries(fromMediaPlaylist: ready)
                precondition(timeline.count == 90 && timeline[81].startSeconds == 648 && timeline[81].endSeconds == 656)
            }
            for invalid: Double? in [nil, 0, -1, .infinity, .nan] {
                precondition(ClipStreamPolicy.startingPlaylist(rewritten, at: invalid) == rewritten)
            }
        }
        precondition(ClipStreamPolicy.startingPlaylist(master, at: 3925.599282338).contains("TIME-OFFSET=3925.599,"))
        print("Moment HLS routing, start offsets, and bounded source recovery passed.")

        let name = "sloosh.clip.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let first = ClipSessionProgressStore(scope: "one", defaults: defaults)
        first.select("a")
        first.savePosition(125.3, for: "a")
        first.savePosition(126.54, for: "a")
        first.savePosition(.nan, for: "a")
        first.flush()
        let other = ClipSessionProgressStore(scope: "two", defaults: defaults)
        precondition(other.feedID == nil && other.getPosition(for: "a") == nil)
        let restored = ClipSessionProgressStore(scope: "one", defaults: defaults)
        precondition(restored.feedID == "a")
        precondition(ClipStreamPolicy.resumeTime(restored.getPosition(for: "a"), start: 107.49, end: 150) == 126.54)
        for invalid: Double? in [nil, .nan, .infinity, -1, 107.51, 149.4, 150, 155] {
            precondition(ClipStreamPolicy.resumeTime(invalid, start: 107.49, end: 150) == 107.49)
        }
        restored.clearPosition(for: "a")
        precondition(ClipSessionProgressStore(scope: "one", defaults: defaults).getPosition(for: "a") == nil)
        for index in 0..<40 { restored.savePosition(30, for: String(index)) }
        restored.savePosition(42, for: "0")
        restored.savePosition(10, for: "40")
        restored.flush()
        let capped = ClipSessionProgressStore(scope: "one", defaults: defaults)
        precondition(capped.getPosition(for: "0") == 42 && capped.getPosition(for: "1") == nil)
        for mask in 0..<8 {
            let result = ClipStreamPolicy.canPrebuffer(connected: mask & 1 != 0, constrained: mask & 2 != 0, lowPower: mask & 4 != 0)
            precondition(result == (mask == 1))
        }
        print("Moment stream routing, prebuffer limits, resume and account isolation passed.")
    }
}
