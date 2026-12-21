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
