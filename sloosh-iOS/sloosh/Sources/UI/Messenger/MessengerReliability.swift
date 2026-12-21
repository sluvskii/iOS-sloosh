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
