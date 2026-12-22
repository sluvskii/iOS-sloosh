import Foundation

enum MessageMutation {
    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    // No collection path and no decision based on the number of cached rows.
    static func rowPath(user: String, peer: String, chat: String, id: String) -> String? {
        guard user != peer, [user, peer, id].allSatisfy(validKey),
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

struct ComposerDraft<Attachment: Codable & Equatable>: Codable, Equatable {
    var text = ""
    var media: Attachment?
    var publicationID: String?
    var timestamp: Int64?

    mutating func invalidatePublication() {
        publicationID = nil
        timestamp = nil
    }
}

struct ComposerBuffer<Attachment: Codable & Equatable> {
    typealias Draft = ComposerDraft<Attachment>
    let owner: String
    private let key: String
    private let store: UserDefaults
    private(set) var draft: Draft
    var edit: Draft?

    init(owner: String, kind: String, destination: String, store: UserDefaults = .standard) {
        self.owner = owner
        self.store = store
        key = "sloosh_draft_v1_" + MessageReliability.key(owner: owner, kind: kind, destination: destination)
        draft = store.data(forKey: key).flatMap { try? JSONDecoder().decode(Draft.self, from: $0) } ?? Draft()
    }

    var value: Draft {
        get { edit ?? draft }
        set {
            if edit != nil { edit = newValue; return }
            if draft != newValue {
                var next = newValue
                if draft.text != next.text || draft.media != next.media { next.invalidatePublication() }
                draft = next
                guard !owner.isEmpty else { return }
                if next == Draft() { store.removeObject(forKey: key) }
                else if let data = try? JSONEncoder().encode(next) { store.set(data, forKey: key) }
            }
        }
    }
}

// Firebase key ranges are inclusive. Keep the overlap for reconciliation,
// but never use it as evidence that another page exists.
enum HistoryQuery: Equatable {
    case latest, before(String), after(String)
    static let size = 60

    var items: [URLQueryItem]? {
        var items = [URLQueryItem(name: "orderBy", value: "\"$key\"")]
        switch self {
        case .latest:
            items.append(.init(name: "limitToLast", value: String(Self.size)))
        case .before(let id), .after(let id):
            guard MessageMutation.validKey(id) else { return nil }
            let earlier = self == .before(id)
            items.append(.init(name: earlier ? "endAt" : "startAt", value: "\"\(id)\""))
            items.append(.init(name: earlier ? "limitToLast" : "limitToFirst", value: String(Self.size + 1)))
        }
        return items
    }

    func candidates<Row: Identifiable>(cache: [Row], page: [Row]) -> [Row] where Row.ID == String {
        let ids = Set(page.map(\.id))
        let low = ids.min()
        let high = ids.max()
        return cache.reversed().lazy.filter { row in
            guard !ids.contains(row.id) else { return false }
            switch self {
            case .latest: return page.count < Self.size || (low.map { row.id >= $0 } ?? false)
            case .before, .after:
                guard let low, let high else { return false }
                return row.id >= low && row.id <= high
            }
        }.prefix(Self.size).map { $0 }
    }

    static func merge<Row: Identifiable & Equatable>(baseline: [Row], current: [Row], page: [Row]) -> [Row] {
        let start = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { _, row in row })
        var rows = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, row in row })
        for item in page where start[item.id] == rows[item.id] { rows[item.id] = item }
        return Array(rows.values)
    }
}

struct HistoryWindow {
    var lower: String?
    var upper: String?
    var exhausted = false

    mutating func confirmLatest(_ ids: [String]) {
        // A short server page establishes the beginning only if this window
        // actually includes it. A short *cache* says nothing about the server.
        guard ids.count < HistoryQuery.size, let first = ids.min(), let lower else { return }
        exhausted = lower <= first
    }

    func request(earlier: Bool) -> HistoryQuery? {
        if earlier { return exhausted ? nil : lower.map(HistoryQuery.before) }
        return upper.map(HistoryQuery.after)
    }

    mutating func select<Row: Identifiable>(_ cache: [Row]) -> [Row] where Row.ID == String {
        if lower == nil { lower = cache.suffix(HistoryQuery.size).map(\.id).min() }
        return cache.filter { row in
            (lower.map { row.id >= $0 } ?? true) && (upper.map { row.id <= $0 } ?? true)
        }
    }

    mutating func expand(_ ids: [String], earlier: Bool) {
        if earlier {
            let previous = lower
            lower = ids.min() ?? lower
            exhausted = previous == lower || ids.count < HistoryQuery.size + 1
        } else {
            upper = ids.count < HistoryQuery.size + 1 ? nil : ids.max()
        }
    }
}

extension HistoryWindow {
    static func around<Row: Identifiable>(_ id: String, in rows: [Row]) -> Self? where Row.ID == String {
        let ids = rows.map(\.id).sorted()
        guard let index = ids.firstIndex(of: id) else { return nil }
        let radius = HistoryQuery.size / 2
        let end = min(ids.count - 1, index + radius)
        return Self(lower: ids[max(0, index - radius)], upper: end == ids.count - 1 ? nil : ids[end])
    }
}

// Quantize scroll updates to avoid a SwiftUI callback on every pixel.
struct HistoryProximity: Equatable {
    let offset: Int
    let overflows: Bool
    let nearStart: Bool
    let nearEnd: Bool

    // ScrollGeometry already includes the composer in its bottom inset.
    init(contentHeight: CGFloat, viewportHeight: CGFloat, offsetY: CGFloat,
         topInset: CGFloat, bottomInset: CGFloat) {
        self.init(top: offsetY + topInset,
                  bottom: contentHeight + bottomInset - viewportHeight - offsetY)
    }

    init(top: CGFloat, bottom: CGFloat) {
        // The sum cancels the scroll offset, even during rubber-banding.
        overflows = top + bottom > 2
        offset = Int(floor(top / 24))
        nearStart = top < 280
        nearEnd = bottom < 280
    }

    func direction(from old: Self, scrolling: Bool) -> Bool? {
        guard scrolling else { return nil }
        if nearStart && offset < old.offset { return true }
        if nearEnd && offset > old.offset { return false }
        return nil
    }
}
