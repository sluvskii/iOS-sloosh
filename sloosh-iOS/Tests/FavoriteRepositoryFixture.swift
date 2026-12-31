import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol ObservableObject: AnyObject {}
struct AnyCancellable: Hashable {}
struct Publisher<Value> {
    func map<Other>(_ transform: (Value) -> Other) -> Publisher<Other> { .init() }
    func removeDuplicates() -> Self { self }
    func dropFirst() -> Self { self }
    func receive(on _: RunLoop) -> Self { self }
    func sink(_ callback: (Value) -> Void) -> Cancellation { .init() }
}
struct Cancellation { func store(in _: inout Set<AnyCancellable>) {} }
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    var projectedValue: Publisher<Value> { .init() }
}
struct SortDescriptor<Model> {
    init<Value>(_ key: KeyPath<Model, Value>, order: Order) {}
    enum Order { case reverse }
}
struct FetchDescriptor<Model> {
    let predicate: (Model) -> Bool
    init(predicate: @escaping (Model) -> Bool, sortBy: [SortDescriptor<Model>] = []) { self.predicate = predicate }
}
enum FixtureError: Error { case offline, store }
@MainActor final class ModelContext {
    var rows: [FavoriteModel] = []
    var failSaves = false
    func fetch(_ descriptor: FetchDescriptor<FavoriteModel>) throws -> [FavoriteModel] {
        rows.filter(descriptor.predicate).sorted { $0.addedAt > $1.addedAt }
    }
    func insert(_ model: FavoriteModel) { rows.append(model) }
    func delete(_ model: FavoriteModel) { rows.removeAll { $0 === model } }
    func save() throws { if failSaves { throw FixtureError.store } }
}
@MainActor struct FixtureContainer { let mainContext = ModelContext() }
@MainActor final class AppDatabase {
    static let shared = AppDatabase()
    let container = FixtureContainer()
    var isPersistent = true
}
struct FixtureUser {
    let id: String
    let idToken: String? = "fixture-token"
    let isAnonymous = false
}
@MainActor final class AuthRepository {
    static let shared = AuthRepository()
    @Published var currentUser: FixtureUser? = nil
    var isAuthenticated: Bool { currentUser?.idToken != nil }
    var afterToken: (() -> Void)?
    func ensureFreshToken() async -> String? {
        let captured = currentUser?.idToken
        afterToken?()
        return captured
    }
}
@MainActor final class NetworkMonitor {
    static let shared = NetworkMonitor()
    @Published var reconnectGeneration = 0
}
@MainActor final class ToastManager {
    static let shared = ToastManager()
    func show(title: String, subtitle: String? = nil, icon: String) {}
}
@MainActor final class AppDiagnostics {
    static let shared = AppDiagnostics()
    func log(_ text: String) {}
}
struct FixtureDetails {
    let year: Int? = 2026
    let title: String? = "fixture"
    let originalTitle: String? = nil
    let poster: String? = nil
    let backdrop: String? = nil
    struct Ratings { let kp: Double? }
    let ratings: Ratings? = nil
    let genres: [String]? = nil
}
@MainActor final class MoviesRepository {
    static let shared = MoviesRepository()
    func getDetails(id: String, type: String?) async throws -> FixtureDetails? { nil }
}
enum FixtureContext {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("favorites-repository-" + UUID().uuidString)
}
@MainActor final class FixtureTransport {
    static let shared = FixtureTransport()
    var dataByUid: [String: Data] = [:]
    var etagByUid: [String: Int] = [:]
    var offline = false
    var afterGet: (() -> Void)?
    var requests: [(String, String)] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let uid = url.deletingLastPathComponent().lastPathComponent
        let method = request.httpMethod!
        requests.append((uid, method))
        if offline { throw FixtureError.offline }
        let etag = "\(etagByUid[uid] ?? 0)"
        if method == "GET" {
            let response = (dataByUid[uid] ?? Data("null".utf8),
                            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": etag])!)
            let callback = afterGet
            afterGet = nil
            callback?()
            return response
        }
        precondition(method == "PUT" && request.value(forHTTPHeaderField: "If-Match") == etag)
        dataByUid[uid] = request.httpBody
        etagByUid[uid, default: 0] += 1
        return (request.httpBody!, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func ids(_ uid: String) -> Set<String> {
        let values = try! FavoriteWireSnapshot(data: dataByUid[uid] ?? Data("null".utf8))
        return Set(values.favorites.compactMap(\.mediaId))
    }
}
@main struct FavoriteRepositoryFixture {
    @MainActor static func main() async throws {
        defer { try? FileManager.default.removeItem(at: FixtureContext.root) }
        let auth = AuthRepository.shared
        let store = AppDatabase.shared.container.mainContext
        let server = FixtureTransport.shared
        let journal = FavoriteSyncJournal(directory: FixtureContext.root.appendingPathComponent("FavoriteIntents-v1"))
        var count = 0
        func check(_ condition: Bool, _ subject: String) {
            precondition(condition, subject)
            count += 1
            print("PASS:", subject)
        }
        auth.currentUser = FixtureUser(id: "A")
        store.rows = [FavoriteModel(userId: "A", mediaId: "legacy", type: "movie", year: "2026", genresRaw: "[]")]
        server.dataByUid["A"] = Data(#"[{"mediaId":"remote","type":"movie","year":"2026","genres":[]}]"#.utf8)
        let repo = FavoritesRepository()
        await repo.syncFavorites(userId: "A")
        check(server.ids("A") == ["remote"] && Set(repo.favorites.compactMap(\.mediaId)) == ["legacy", "remote"], "first sync protects ambiguous legacy rows locally without auto-uploading")
        let migrated = try journal.load(userId: "A")
        check(migrated.pending.isEmpty && migrated.recoveredLocal?.first?.mediaId == "legacy" && server.requests.allSatisfy { $0.1 == "GET" }, "legacy protection is durable and never issues PUT")

        server.offline = true
        repo.removeFromFavorites(mediaId: "remote", mediaType: "movie")
        repo.addToFavorites(mediaId: "new", mediaType: "movie", title: "Test", posterUrl: nil, rating: nil, year: "2026", genres: [])
        await repo.pushLocalFavoritesToCloud()
        check(Set(repo.favorites.compactMap(\.mediaId)) == ["legacy", "new"], "offline operations immediately reflected locally")
        let pending = try journal.load(userId: "A").pending
        check(pending.count == 2 && server.ids("A") == ["remote"], "failed transport retains both explicit intents")
        // Simulate process restart with a stale local database, before its save.
        store.rows = [FavoriteModel(userId: "A", mediaId: "remote", type: "movie")]
        let restarted = FavoritesRepository()
        check(Set(restarted.favorites.compactMap(\.mediaId)) == ["legacy", "new"], "relaunch overlays durable pending intents instead of resurrecting")
        server.offline = false
        // New content arriving from other device before reconnect must survive.
        server.dataByUid["A"] = Data(#"[{"mediaId":"legacy","type":"movie"},{"mediaId":"remote","type":"movie"},{"mediaId":"other","type":"movie"}]"#.utf8)
        server.etagByUid["A", default: 0] += 1
        await restarted.pushLocalFavoritesToCloud()
        check(try server.ids("A") == ["legacy", "new", "other"] && journal.load(userId: "A").pending.isEmpty, "offline drained onto current cloud without disturbing another device")
        check(Set(restarted.favorites.compactMap(\.mediaId)) == ["legacy", "new", "other"], "local state follows confirmed merged server")

        server.offline = true
        restarted.addToFavorites(mediaId: "pendingA", mediaType: "movie", title: "A", posterUrl: nil, rating: nil)
        await restarted.pushLocalFavoritesToCloud()
        check(!(try journal.load(userId: "A").pending.isEmpty), "A pending before switching accounts")
        auth.currentUser = FixtureUser(id: "B")
        restarted.handleUserChanged()
        check(restarted.favorites.isEmpty, "account switch never displays prior account's favorites")
        server.offline = false
        server.dataByUid["B"] = Data(#"[{"mediaId":"B","type":"movie"}]"#.utf8)
        await restarted.syncFavorites(userId: "B")
        check(server.ids("B") == ["B"] && Set(restarted.favorites.compactMap(\.mediaId)) == ["B"], "A pending never enters B cloud/local")
        auth.currentUser = FixtureUser(id: "A")
        restarted.handleUserChanged()
        server.afterGet = { auth.currentUser = FixtureUser(id: "B") }
        let before = server.requests.count
        await restarted.syncFavorites(userId: "A")
        check(Array(server.requests.dropFirst(before)).allSatisfy { $0.1 == "GET" }, "switch accounts while GET in flight prevents old-account writes")
        check(!(try journal.load(userId: "A").pending.isEmpty), "interrupted account-specific journal remains on disk")
        auth.currentUser = FixtureUser(id: "A")
        restarted.handleUserChanged()
        let beforeToken = server.requests.count
        auth.afterToken = { auth.currentUser = FixtureUser(id: "B") }
        await restarted.syncFavorites(userId: "A")
        auth.afterToken = nil
        check(server.requests.count == beforeToken, "token refresh account switch prevents originating HTTP")
        auth.currentUser = FixtureUser(id: "A")
        restarted.handleUserChanged()
        await restarted.syncFavorites(userId: "A")
        check(server.ids("A").contains("pendingA"), "original account resumes pending work")
        server.dataByUid["A"] = Data(#"[{"mediaId":"new","type":"movie"}, {"broken":true}]"#.utf8)
        let beforeMalformed = server.requests.count
        let beforeLocal = Set(restarted.favorites.compactMap(\.mediaId))
        await restarted.syncFavorites(userId: "A")
        check(Set(restarted.favorites.compactMap(\.mediaId)) == beforeLocal && Array(server.requests.dropFirst(beforeMalformed)).allSatisfy { $0.1 == "GET" }, "partial snapshot cannot delete local records or overwrite cloud")

        server.dataByUid["A"] = Data(#"[{"mediaId":"new","type":"movie"}]"#.utf8)
        store.failSaves = true
        restarted.addToFavorites(mediaId: "saveFail", mediaType: "movie", title: "test", posterUrl: nil, rating: nil)
        await restarted.pushLocalFavoritesToCloud()
        check(try server.ids("A").contains("saveFail") && !journal.load(userId: "A").pending.isEmpty, "local database save failure does not clear cloud-committed intent")
        store.failSaves = false
        let putBefore = server.requests.filter { $0.1 == "PUT" }.count
        await restarted.syncFavorites(userId: "A")
        check((try journal.load(userId: "A").pending.isEmpty) && server.requests.filter { $0.1 == "PUT" }.count == putBefore, "retry after local save failure idempotently acknowledges existing server row")
        AppDatabase.shared.isPersistent = false
        let requestsBeforeRAM = server.requests.count
        restarted.addToFavorites(mediaId: "ram", mediaType: "movie", title: nil, posterUrl: nil, rating: nil)
        await restarted.pushLocalFavoritesToCloud()
        check(try server.requests.count == requestsBeforeRAM && journal.load(userId: "A").pending.isEmpty, "recovery-only RAM store never pushes or persists account mutations")
        print("PASS: \(count) repository integration scenarios")
    }
}
