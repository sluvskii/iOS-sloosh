import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
private final class FakeFirebase {
    let url = URL(string: "https://fixture.invalid/users/test/favorites.json")!
    var data = Data("null".utf8)
    var etag = 0
    var getCount = 0
    var putCount = 0
    var conflicts = 0
    var beforePut: (() -> Void)?
    var afterGet: (() -> Void)?
    var missingETag = false
    var reject = false
    var forceConflict = false

    func overwrite(_ json: String) {
        data = Data(json.utf8)
        etag += 1
    }

    func request(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        precondition(req.url == url)
        func reply(_ code: Int, _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!)
        }
        let current = "\"v\(etag)\""
        switch req.httpMethod {
        case "GET":
            getCount += 1
            precondition(req.value(forHTTPHeaderField: "X-Firebase-ETag") == "true")
            let result = reply(200, missingETag ? [:] : ["ETag": current])
            afterGet?()
            return result
        case "PUT":
            putCount += 1
            precondition(req.value(forHTTPHeaderField: "If-Match") != nil)
            let callback = beforePut
            beforePut = nil
            callback?()
            if reject { return reply(403) }
            if forceConflict || req.value(forHTTPHeaderField: "If-Match") != "\"v\(etag)\"" {
                conflicts += 1
                return reply(412)
            }
            data = req.httpBody!
            etag += 1
            return reply(200)
        default:
            preconditionFailure("unexpected fixture request")
        }
    }

    var favorites: [FavoriteDto] { try! FavoriteWireSnapshot(data: data).favorites }
}

@main
struct FavoriteSyncTests {
    @MainActor static func main() async throws {
        var count = 0
        func check(_ value: Bool, _ subject: String) {
            precondition(value, subject)
            count += 1
            print("PASS:", subject)
        }
        func add(_ id: String, _ type: String = "movie") -> FavoriteSyncChange {
            FavoriteSyncChange(key: FavoriteSyncKey(mediaId: id, type: type)!,
                               favorite: FavoriteDto(id: "fixture-" + id + type, mediaId: id, type: type, title: "Test", genres: [GenreDto(id: "g", name: "Genre")]))
        }
        func remove(_ id: String, _ type: String = "movie") -> FavoriteSyncChange {
            FavoriteSyncChange(key: FavoriteSyncKey(mediaId: id, type: type)!, favorite: nil)
        }
        func keys(_ list: [FavoriteDto]) -> Set<FavoriteSyncKey> { Set(list.compactMap(FavoriteSyncKey.init)) }
        func reconcile(_ server: FakeFirebase, _ pending: [FavoriteSyncChange]) async throws -> FavoriteSyncTransaction.Result {
            try await FavoriteSyncTransaction.run(url: server.url, stillCurrent: { true }, prepare: { _ in pending }, request: server.request)
        }
        let a = add("1"), b = add("2"), tv = add("1", "tv"), deletion = remove("1")
        let server = FakeFirebase()
        _ = try await reconcile(server, [a])
        check(keys(server.favorites) == [a.key], "RTDB null -> compatible JSON array")
        server.beforePut = { server.overwrite(#"[{"mediaId":"1","type":"movie"},{"mediaId":"3","type":"movie","future":{"preserve":true}}]"#) }
        let concurrent = try await reconcile(server, [b, tv])
        check(server.conflicts == 1 && keys(concurrent.favorites) == [a.key, b.key, tv.key, add("3").key], "conflict retries merge concurrent legacy/new disjoint writes")
        let raw = String(decoding: server.data, as: UTF8.self)
        check(raw.contains("\"future\"") && raw.contains("\"preserve\":true"), "untouched unknown metadata survives")
        _ = try await reconcile(server, [deletion])
        check(keys(server.favorites) == [b.key, tv.key, add("3").key], "remove uses typed key, no movie/TV collision")
        let writes = server.putCount
        _ = try await reconcile(server, [tv, deletion])
        check(server.putCount == writes, "already applied intentions are idempotent and avoid write")
        _ = try await reconcile(server, [])
        check(server.putCount == writes, "read-only synchronization issues no PUT")
        server.overwrite(#"{"10":{"mediaId":"10","type":"movie"},"2":{"mediaId":"2","type":"movie"}}"#)
        check(server.favorites.map(\.mediaId) == ["2", "10"], "sparse legacy numeric dictionary retains order")
        _ = try await reconcile(server, [tv])
        check((try? JSONDecoder().decode([FavoriteDto].self, from: server.data))?.count == 3, "old 2454 array decoding contract still valid")
        server.overwrite(#"[null,{"mediaId":"2","type":"movie"},null]"#)
        check(server.favorites.count == 1, "sparse legacy array with null holes")
        server.overwrite(#"[{"mediaId":"2","type":"movie"},{"title":"damaged"}]"#)
        let beforeInvalid = server.putCount
        do {
            _ = try await reconcile(server, [a])
            preconditionFailure("invalid snapshot accepted")
        } catch { }
        check(server.putCount == beforeInvalid, "malformed partial row prevents writes")
        server.overwrite("null")
        server.missingETag = true
        do {
            _ = try await reconcile(server, [a])
            preconditionFailure("missing etag accepted")
        } catch FavoriteSyncError.missingETag { }
        check(server.putCount == beforeInvalid, "missing ETag does not fall back to unconditional PUT")
        server.missingETag = false
        server.forceConflict = true
        let prior = server.putCount
        do {
            _ = try await reconcile(server, [a])
            preconditionFailure("infinite retry")
        } catch FavoriteSyncError.conflictLimit { }
        check(server.putCount == prior + 4, "bounded four conflict attempts")
        server.forceConflict = false
        server.reject = true
        do {
            _ = try await reconcile(server, [a])
            preconditionFailure("403 treated as ack")
        } catch FavoriteSyncError.invalidResponse { }
        check(server.favorites.isEmpty, "failed write cannot acknowledge operation")
        server.reject = false

        var current = true
        server.afterGet = { current = false }
        let beforeSwitch = server.putCount
        do {
            _ = try await FavoriteSyncTransaction.run(url: server.url, stillCurrent: { current }, prepare: { _ in [a] }, request: server.request)
            preconditionFailure("stale account accepted")
        } catch is CancellationError { }
        check(server.putCount == beforeSwitch, "account switch after GET prevents PUT")
        current = true
        server.afterGet = nil
        server.beforePut = { current = false }
        do {
            _ = try await FavoriteSyncTransaction.run(url: server.url, stillCurrent: { current }, prepare: { _ in [a] }, request: server.request)
            preconditionFailure("ack delivered to different account")
        } catch is CancellationError { }
        check(keys(server.favorites) == [a.key], "already-sent write may complete for original account but no stale acknowledgment")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("favorite-sync-fixture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = FavoriteSyncJournal(directory: dir)
        var state = try journal.load(userId: "account-a")
        state.record(deletion)
        state.record(b)
        try journal.save(state, userId: "account-a")
        let restarted = FavoriteSyncJournal(directory: dir)
        let restored = try restarted.load(userId: "account-a")
        check(restored.pending.map(\.revision) == [deletion.revision, b.revision], "offline remove/add durable across launch")
        check((try restarted.load(userId: "account-b")).pending.isEmpty, "account B does not receive pending A")
        check(keys(restored.overlay(on: [a.favorite!, tv.favorite!])) == [tv.key, b.key], "recovery overlay hides pending deletes and restores adds")
        state = restored
        state.record(a)
        state.acknowledge([deletion, b])
        check(state.pending.count == 1 && state.pending[0].revision == a.revision, "ack of old op cannot clear newer opposite op")
        state = restored
        state.protectLegacyLocal([a.favorite!, tv.favorite!], remote: [b.favorite!])
        check(Set(state.pending.map(\.key)) == [deletion.key, b.key] && state.pending.first?.favorite == nil, "one-time legacy protection does not convert ambiguous rows into cloud writes")
        check(keys(state.recoveredLocal ?? []) == [tv.key] && keys(state.overlay(on: [b.favorite!])) == [tv.key, b.key], "legacy local-only recoverable without resurrection in cloud")
        state.record(tv)
        check((state.recoveredLocal ?? []).isEmpty && state.pending.contains(where: { $0.key == tv.key }), "user's explicit action replaces recovery protection with normal intent")
        state.acknowledge(state.pending)
        state.protectLegacyLocal([a.favorite!], remote: [])
        check(state.pending.isEmpty && (state.recoveredLocal ?? []).isEmpty, "legacy protection never repeats")
        var canonical = FavoriteSyncState()
        canonical.protectLegacyLocal([a.favorite!], remote: [])
        canonical.observeCanonical([a.favorite!])
        check((canonical.recoveredLocal ?? []).isEmpty, "confirmed canonical presence clears protection; later remote delete can be respected")
        try restarted.save(canonical, userId: "account-b")
        canonical = try restarted.load(userId: "account-b")
        check(canonical.importedLegacyLocal, "migration decision persists across launch")
        try restarted.save(state, userId: "account-a")
        let corrupt = try restarted.fileURL(for: "account-a")
        try Data("{".utf8).write(to: corrupt)
        do {
            _ = try restarted.load(userId: "account-a")
            preconditionFailure("corrupted journal treated as empty")
        } catch { }
        check((try Data(contentsOf: corrupt)) == Data("{".utf8), "corrupted journal retained rather than erased")
        print("PASS: \(count) favorite synchronization scenarios")
    }
}
