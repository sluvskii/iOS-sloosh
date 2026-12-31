import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The existing RTDB path and [FavoriteDto] wire format are shared with older clients.
// New clients merge typed intentions against a fresh snapshot and use conditional PUT.
struct FavoriteSyncKey: Codable, Hashable {
    let mediaId: String
    let type: String

    init?(mediaId: String?, type: String?) {
        guard let mediaId, !mediaId.isEmpty, let type, !type.isEmpty else { return nil }
        self.mediaId = mediaId
        self.type = type
    }

    init?(_ favorite: FavoriteDto) {
        self.init(mediaId: favorite.mediaId, type: favorite.type)
    }
}

struct FavoriteSyncChange: Codable {
    let revision: UUID
    let key: FavoriteSyncKey
    // nil means explicit removal, not "missing from an old snapshot".
    let favorite: FavoriteDto?

    init(key: FavoriteSyncKey, favorite: FavoriteDto?) {
        self.revision = UUID()
        self.key = key
        self.favorite = favorite
    }
}

struct FavoriteSyncState: Codable {
    var version = 1
    var importedLegacyLocal = false
    var pending: [FavoriteSyncChange] = []
    // Ambiguous pre-journal local-only rows are recoverable local favorites,
    // not evidence of a cloud mutation. Optional for journal compatibility.
    var recoveredLocal: [FavoriteDto]?

    mutating func record(_ change: FavoriteSyncChange) {
        recoveredLocal?.removeAll { FavoriteSyncKey($0) == change.key }
        pending.removeAll { $0.key == change.key }
        pending.append(change)
    }

    mutating func acknowledge(_ changes: [FavoriteSyncChange]) {
        let revisions = Set(changes.map(\.revision))
        pending.removeAll { revisions.contains($0.revision) }
    }

    // The old release kept no durable intent/tombstone. Missing local rows
    // may be offline additions OR intentional remote deletes. Preserve them in
    // a local recovery list, never automatically re-upload or discard them.
    mutating func protectLegacyLocal(_ local: [FavoriteDto], remote: [FavoriteDto]) {
        guard !importedLegacyLocal else { return }
        let present = Set(remote.compactMap(FavoriteSyncKey.init))
        var seen = Set<FavoriteSyncKey>()
        recoveredLocal = local.filter {
            guard let key = FavoriteSyncKey($0), !present.contains(key),
                  !pending.contains(where: { $0.key == key }) else { return false }
            return seen.insert(key).inserted
        }
        importedLegacyLocal = true
    }

    mutating func observeCanonical(_ remote: [FavoriteDto]) {
        let present = Set(remote.compactMap(FavoriteSyncKey.init))
        recoveredLocal?.removeAll {
            guard let key = FavoriteSyncKey($0) else { return false }
            return present.contains(key)
        }
    }

    func overlay(on favorites: [FavoriteDto]) -> [FavoriteDto] {
        var result = favorites
        for recovered in (recoveredLocal ?? []).reversed() {
            guard let key = FavoriteSyncKey(recovered),
                  !result.contains(where: { FavoriteSyncKey($0) == key }) else { continue }
            result.insert(recovered, at: 0)
        }
        for change in pending {
            if let favorite = change.favorite {
                if !result.contains(where: { FavoriteSyncKey($0) == change.key }) {
                    result.insert(favorite, at: 0)
                }
            } else {
                result.removeAll { FavoriteSyncKey($0) == change.key }
            }
        }
        return result
    }
}

// One journal per account. Do not clear on logout, failed read, or request failure.
// A corrupted/unknown journal must never be treated as an empty successful load.
struct FavoriteSyncJournal {
    let directory: URL

    func fileURL(for userId: String) throws -> URL {
        guard !userId.isEmpty, userId != "guest" else { throw FavoriteSyncError.invalidAccount }
        let safe = Data(userId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        return directory.appendingPathComponent(safe + ".json", isDirectory: false)
    }

    func load(userId: String) throws -> FavoriteSyncState {
        let url = try fileURL(for: userId)
        do {
            let state = try JSONDecoder().decode(FavoriteSyncState.self, from: Data(contentsOf: url))
            guard state.version == 1, state.pending.allSatisfy({ change in
                change.favorite == nil || change.favorite.flatMap(FavoriteSyncKey.init) == change.key
            }), (state.recoveredLocal ?? []).allSatisfy({ FavoriteSyncKey($0) != nil })
            else { throw FavoriteSyncError.invalidJournal }
            return state
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return FavoriteSyncState()
        }
    }

    func save(_ state: FavoriteSyncState, userId: String) throws {
        let url = try fileURL(for: userId)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }
}

enum FavoriteSyncError: Error {
    case invalidAccount
    case invalidJournal
    case invalidSnapshot
    case invalidResponse
    case missingETag
    case conflictLimit
}

// Preserve the raw untouched JSON objects, including fields that this build does
// not understand. Fail closed on malformed/partial data rather than dropping it.
// RTDB can return sparse numeric dictionaries or arrays with null holes.
struct FavoriteWireSnapshot {
    private var rows: [[String: Any]]
    private(set) var favorites: [FavoriteDto]

    init(data: Data) throws {
        let root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let values: [Any]
        if root is NSNull {
            values = []
        } else if let list = root as? [Any] {
            values = list
        } else if let dict = root as? [String: Any] {
            let keys = dict.keys.sorted()
            let ordered = keys.allSatisfy { Int($0) != nil }
                ? keys.sorted { (Int($0) ?? 0, $0) < (Int($1) ?? 0, $1) } : keys
            values = ordered.compactMap { dict[$0] }
        } else {
            throw FavoriteSyncError.invalidSnapshot
        }
        var rows: [[String: Any]] = []
        var favorites: [FavoriteDto] = []
        for value in values {
            if value is NSNull { continue }
            guard let row = value as? [String: Any] else { throw FavoriteSyncError.invalidSnapshot }
            let favorite = try JSONDecoder().decode(FavoriteDto.self, from: JSONSerialization.data(withJSONObject: row))
            guard FavoriteSyncKey(favorite) != nil else { throw FavoriteSyncError.invalidSnapshot }
            rows.append(row)
            favorites.append(favorite)
        }
        self.rows = rows
        self.favorites = favorites
    }

    mutating func apply(_ changes: [FavoriteSyncChange]) throws -> Bool {
        var changed = false
        for change in changes {
            let matching = favorites.indices.filter { FavoriteSyncKey(favorites[$0]) == change.key }
            if let favorite = change.favorite {
                guard FavoriteSyncKey(favorite) == change.key else { throw FavoriteSyncError.invalidJournal }
                // Addition is idempotent and never overwrites metadata on a remote row.
                guard matching.isEmpty else { continue }
                guard let row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(favorite)) as? [String: Any]
                else { throw FavoriteSyncError.invalidJournal }
                rows.insert(row, at: 0)
                favorites.insert(favorite, at: 0)
                changed = true
            } else {
                for index in matching.reversed() {
                    rows.remove(at: index)
                    favorites.remove(at: index)
                    changed = true
                }
            }
        }
        return changed
    }

    func encoded() throws -> Data {
        // Preserve the established array contract, read by both 2454 and newer clients.
        try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
    }
}

@MainActor
enum FavoriteSyncTransaction {
    struct Result {
        let favorites: [FavoriteDto]
        let acknowledged: [FavoriteSyncChange]
    }

    static func run(
        url: URL,
        stillCurrent: () -> Bool,
        prepare: ([FavoriteDto]) throws -> [FavoriteSyncChange],
        request: (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> Result {
        // Bounded retry, always re-read on 412. A missing ETag, a failed/partial
        // response or a changed account must never fall back to unconditional PUT.
        for _ in 0..<4 {
            guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
            var get = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            get.httpMethod = "GET"
            get.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
            let (data, response) = try await request(get)
            guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
            guard response.statusCode == 200 else { throw FavoriteSyncError.invalidResponse }
            var snapshot = try FavoriteWireSnapshot(data: data)
            let changes = try prepare(snapshot.favorites)
            guard try snapshot.apply(changes) else {
                return Result(favorites: snapshot.favorites, acknowledged: changes)
            }
            guard let etag = response.value(forHTTPHeaderField: "ETag"),
                  !etag.isEmpty, etag != "*" else { throw FavoriteSyncError.missingETag }
            var put = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            put.httpMethod = "PUT"
            put.setValue(etag, forHTTPHeaderField: "If-Match")
            put.setValue("application/json", forHTTPHeaderField: "Content-Type")
            put.httpBody = try snapshot.encoded()
            guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
            let (_, result) = try await request(put)
            guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
            if result.statusCode == 412 { continue }
            guard result.statusCode == 200 else { throw FavoriteSyncError.invalidResponse }
            return Result(favorites: snapshot.favorites, acknowledged: changes)
        }
        throw FavoriteSyncError.conflictLimit
    }
}
