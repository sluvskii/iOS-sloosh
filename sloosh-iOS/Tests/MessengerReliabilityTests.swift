import Foundation

@main
struct MessengerReliabilityTests {
    static func main() throws {
        for cache in [[], ["one"], ["one", "two"]] as [[String]] {
            var server = Set(["one", "two", "three"])
            var local = cache
            let path = MessageMutation.rowPath(user: "a", peer: "b", chat: "a_b", id: "one")
            precondition(path == "chats/a_b/messages/one")
            for status in [403, 500, 200] {
                if MessageMutation.confirmed(status) {
                    let key = String(path!.split(separator: "/").last!)
                    server.remove(key)
                    local.removeAll { $0 == key }
                } else {
                    precondition(local == cache && server.count == 3)
                }
            }
            precondition(server == ["two", "three"] && !local.contains("one"))
        }
        for id in ["", "/", "../", "%2F", "x/y", ".", "#", "?"] {
            precondition(MessageMutation.rowPath(user: "a", peer: "b", chat: "a_b", id: id) == nil)
        }
        precondition(MessageMutation.rowPath(user: "a", peer: "c", chat: "a_b", id: "one") == nil)
        struct Row: Codable, Identifiable, Equatable { let id: String; let text: String }
        let suite = "test." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        func buffer(_ owner: String, _ destination: String, _ kind: String = "chat") -> ComposerBuffer<String> {
            ComposerBuffer(owner: owner, kind: kind, destination: destination, store: store)
        }
        var normal = buffer("a", "b")
        normal.value.text = "мой текст"
        normal.value.media = "film"
        normal.edit = .init(text: "правка")
        normal.value.text = "отмена"
        normal.edit = nil
        precondition(normal.value.text == "мой текст" && buffer("a", "b").value == normal.value)
        precondition(buffer("b", "a").value.text.isEmpty && buffer("a", "c").value.text.isEmpty)
        precondition(buffer("a", "b", "channel").value.text.isEmpty)
        print("PASS draft account, destination, kind, edit cancellation and persistence")
        var post = buffer("a", "b", "channel")
        post.value = .init(text: "жанр", media: "film")
        post.value.publicationID = "post_123"
        post.value.timestamp = 123
        for status in [503, 408, 200] {
            post = buffer("a", "b", "channel")
            precondition(post.value.publicationID == "post_123" && post.value.media == "film" && post.value.text == "жанр")
            if MessageMutation.confirmed(status) { post.value = .init() }
        }
        precondition(buffer("a", "b", "channel").value == .init())
        print("PASS failed publication and stable identity on retry")
        let all = (0..<10000).map { Row(id: String(format: "msg_%013d", $0), text: "строка \($0)") }
        for offset: CGFloat in [-200, -60, 0, 100] {
            for height: CGFloat in [200, 602, 650] {
                let position = HistoryProximity(contentHeight: height, viewportHeight: 740,
                                                offsetY: offset, topInset: 60, bottomInset: 78)
                precondition(position.overflows == (height > 602))
            }
        }
        print("PASS scroll range stays stable during bounce in short and tall timelines")
        let top = HistoryProximity(top: 30, bottom: 800)
        let middle = HistoryProximity(top: 500, bottom: 500)
        let bottom = HistoryProximity(top: 800, bottom: 30)
        precondition(top.direction(from: middle, scrolling: true) == true)
        precondition(bottom.direction(from: middle, scrolling: true) == false)
        precondition(top.direction(from: middle, scrolling: false) == nil)
        precondition(middle.direction(from: top, scrolling: true) == nil)
        for (height, bar): (CGFloat, CGFloat) in [(830, 78), (510, 58), (510, 144)] {
            let end = 2000 + bar - height
            for distance: CGFloat in [-20, 0, 2, 279, 280, 300] {
                let position = HistoryProximity(contentHeight: 2000, viewportHeight: height,
                    offsetY: end - distance, topInset: 60, bottomInset: bar)
                precondition(position == HistoryProximity(top: end - distance + 60, bottom: distance))
            }
        }
        print("PASS single native composer inset during bounce, scroll, keyboard and multiline input")
        var short = HistoryWindow()
        let few = short.select(Array(all.prefix(4)))
        short.confirmLatest(few.map(\.id))
        precondition(short.request(earlier: true) == nil && short.request(earlier: false) == nil)
        var contextWindow = HistoryWindow.around(all[100].id, in: all)!
        precondition(contextWindow.request(earlier: false) == .after(all[130].id))
        contextWindow.expand([all[130].id, all[131].id], earlier: false)
        precondition(contextWindow.request(earlier: false) == nil)
        print("PASS automatic page direction, idle layout, short history and final page")
        var window = HistoryWindow()
        let recent = window.select(all)
        precondition(recent.count == 60 && recent.last == all.last)
        var merged = recent
        var pages = 0
        while !window.exhausted {
            let page = Array(all.prefix { $0.id <= window.lower! }.suffix(61))
            window.expand(page.map(\.id), earlier: true)
            merged = HistoryQuery.merge(baseline: merged, current: merged, page: page)
            pages += 1
            precondition(pages < 170)
        }
        precondition(merged.sorted { $0.id < $1.id } == all)
        let quote = all[81]
        var jump = HistoryWindow.around(quote.id, in: all)!
        let context = jump.select(all)
        precondition(context.count == 61 && context[30] == quote)
        let updated = Row(id: recent[1].id, text: "updated")
        let current = Array(recent.dropFirst(2)) + [updated]
        let race = HistoryQuery.merge(baseline: recent, current: current, page: Array(recent.prefix(2)))
        precondition(race.count == 59 && race.contains(updated) && !race.contains(recent[0]))
        precondition(HistoryQuery.before("bad/key").items == nil)
        precondition(HistoryQuery.before(quote.id).items?.last?.value == "61")
        print("PASS 10,000 rows, \(pages) inclusive pages, old quote, edit and delete during fetch")
        var remote: [String: Row] = [:]
        for account in ["account-A", "account-B"] {
            var cache: [Row] = []
            for cycle in 0..<20 {
                let row = Row(id: "\(account)-\(cycle)", text: "тест \(cycle)")
                let encoded = try JSONEncoder().encode([row])
                let pending = try JSONDecoder().decode([Row].self, from: encoded)
                cache = MessageReliability.restore(cache, pending: pending)
                for _ in 0..<3 {
                    cache = MessageReliability.restore(cache, pending: pending)
                    remote[row.id] = pending.first
                }
                precondition(cache.count == cycle + 1 && cache.last == row)
                precondition(Set(cache.map(\.id)).count == cache.count)
            }
        }
        precondition(remote.count == 40)
        precondition(MessageReliability.remainingUnread(count: 2, latest: 101, acknowledged: 100, rows: 1) == 2)
        precondition(MessageReliability.remainingUnread(count: 3, latest: 100, acknowledged: 100, rows: 2) == 1)
        precondition(MessageReliability.remainingUnread(count: 1, latest: 100, acknowledged: 100, rows: 5) == 0)
        print("PASS 2 synthetic accounts x 20 queue restores, duplicate retry and late receipt")
        print("PASS single-row targets, partial caches and rejected mutations")
    }
}
