import Foundation

@main
struct ClipStreamPolicyTests {
    @MainActor
    static func main() {
        let known = URL(string: "https://cdn.interkh.com/film/master.m3u8")!
        let alternate = URL(string: "https://video.example.org/film/master.m3u8")!
        precondition(ClipStreamPolicy.needsInspection(known, backup: false))
        precondition(ClipStreamPolicy.needsInspection(alternate, backup: true))
        precondition(!ClipStreamPolicy.needsInspection(alternate, backup: false))
        precondition(!ClipStreamPolicy.needsInspection(URL(string: "https://interkh.com.example.org/x")!, backup: false))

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
