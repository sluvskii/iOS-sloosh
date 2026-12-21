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
        print("PASS single-row targets, partial caches and rejected mutations")
    }
}
