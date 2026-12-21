import Foundation

enum MessageMutation {
    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    // No collection path and no decision based on the number of cached rows.
    static func rowPath(user: String, peer: String, chat: String, id: String) -> String? {
        guard [user, peer, id].allSatisfy(validKey),
              chat == [user, peer].sorted().joined(separator: "_") else { return nil }
        return "chats/\(chat)/messages/\(id)"
    }

    static func confirmed(_ status: Int) -> Bool { (200..<300).contains(status) }
}

enum MessageReliability {
    static func remainingUnread(count: Int, latest: Int64, acknowledged: Int64, rows: Int) -> Int {
        guard latest <= acknowledged else { return count }
        return max(0, count - rows)
    }

    static func restore<Row: Identifiable>(_ disk: [Row], pending: [Row]) -> [Row] {
        let pendingIDs = Set(pending.map(\.id))
        return disk.filter { !pendingIDs.contains($0.id) } + pending
    }

    static func key(owner: String, kind: String, destination: String) -> String {
        [owner, kind, destination].map { "\($0.utf8.count):\($0)" }.joined()
    }
}
