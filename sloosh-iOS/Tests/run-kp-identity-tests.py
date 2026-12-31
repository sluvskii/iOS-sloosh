"""Execute the current iOS KP detail/cache/related-route code against fake local transport.

Only Foundation and synthetic DTOs are used. No network, accounts or real caches.
"""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
repository = (src / "Data/Repositories/MoviesRepository.swift").read_text()
api = (src / "Data/Network/MoviesApi.swift").read_text()
host_policy = (src / "Data/Network/MoviesApiHostPolicy.swift").read_text()
details = (src / "UI/Details/DetailsView.swift").read_text()

def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]

# Keep the real screen methods wired to the tested identity policy.
assert "let catalogID = CatalogKPIdentityPolicy.secondaryRequestID(" in details
assert "fetchRelatedByStudio(type: resolvedType, id: catalogID, requestedID: id" in details
assert "fetchMovieCollection(id: catalogID, requestKey: requestKey" in details
assert "CatalogKPIdentityPolicy.isSameRelease(" in details
assert "CatalogKPIdentityPolicy.acceptsDetails(requestID: id" in details
assert "CatalogKPIdentityPolicy.relatedCacheKey(type: type, id: id, page: page)" in repository
assert "CatalogKPIdentityPolicy.collectionCacheKey(id: id)" in repository

repository_code = section(repository, "    func canonicalDetailsKey(", "    // MARK: - Seasons & Episodes")
api_code = section(api, "    func getRelatedByStudio(", "    func getRelatedByCast(")
host_code = section(host_policy, "public enum MoviesRepositoryCacheKeyPolicy {", "/// Pure image URL rewriter")
fixture = r"""
import Foundation

struct MediaArtworkOverride { let mediaId: String; let mediaType: String?; let kpId: Int? }
struct IdentityIds { let kp: Int?; let tmdb: Int? }
struct MediaDetailsDto: Equatable {
    let id: String?
    let type: String?
    let kp: Int?
    let tmdb: Int?
    var externalIds: IdentityIds? { IdentityIds(kp: kp, tmdb: tmdb) }
    var ids: IdentityIds? { externalIds }
}
struct RelatedStudioResponse {}
struct MovieCollectionDto {}
struct ApiEnvelope<T> { let data: T? }
enum CatalogSearchError: Error { case invalidResponse }
enum FixtureError: Error { case offline }
actor FixtureDisk {
    struct Snapshot { let details: MediaDetailsDto; let savedAt: Date; let isFresh: Bool }
    var snapshots: [String: Snapshot] = [:]
    func loadSnapshot(id: String) -> Snapshot? { snapshots[id] }
    func save(_ details: MediaDetailsDto, id: String) { seed(details, id: id) }
    func seed(_ details: MediaDetailsDto, id: String, fresh: Bool = true) {
        snapshots[id] = Snapshot(details: details, savedAt: Date(), isFresh: fresh)
    }
}
@MainActor final class FixturePublisher {
    var count = 0
    func send(_ update: (cacheKey: String, details: MediaDetailsDto)) { count += 1 }
}
@MainActor final class MoviesApi {
    static let shared = MoviesApi()
    var replies: [String:MediaDetailsDto] = [:]
    var requestedIDs: [String] = []
    var endpoints: [String] = []
    func getDetails(id: String, type: String? = nil, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaDetailsDto> {
        requestedIDs.append(id)
        guard let data = replies[id] else { throw FixtureError.offline }
        return ApiEnvelope(data: data)
    }
    func performRequest<T>(endpoint: String, queryItems: [URLQueryItem] = []) async throws -> ApiEnvelope<T> {
        endpoints.append(endpoint)
        return ApiEnvelope(data: nil)
    }
"""
fixture += api_code + "\n}\n"
fixture += r"""
@MainActor final class MoviesRepository {
    var detailsMemory: [String: MediaDetailsDto] = [:]
    var detailsFetchedAt: [String: Date] = [:]
    let detailsMemoryFreshTTL: TimeInterval = 1800
    let detailsDiskCache = FixtureDisk()
    var inFlightDetails: [String: Task<MediaDetailsDto?, Error>] = [:]
    let detailsDidRefresh = FixturePublisher()
"""
fixture += repository_code + "\n}\n"
fixture += r"""
@main struct Run {
    @MainActor static func main() async throws {
        let api = MoviesApi.shared
        let valid = MediaDetailsDto(id: "81", type: "movie", kp: 42, tmdb: 81)
        let wrong = MediaDetailsDto(id: "42", type: "movie", kp: 73, tmdb: 42)
        let unknown = MediaDetailsDto(id: "42", type: "movie", kp: nil, tmdb: 42)
        let typedKey = "movie_kp_42"
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            precondition(condition(), label)
            checks += 1
            print("PASS:", label)
        }
        let policy = CatalogKPIdentityPolicy.self
        check(policy.number("kp_42") == 42 && policy.number("movie_kp_42") == 42 && policy.number("tv_kp_42") == 42, "explicit KP aliases stay typed")
        check(policy.number("42") == nil && policy.number("tmdb_42") == nil && policy.number("kp_42x") == nil && policy.number("kp_-42") == nil, "plain numbers and malformed KP are not parsed as explicit KP")
        check(policy.secondaryRequestID(requestID: "kp_42", detailID: "81", detailType: "movie", externalKP: 42, idsKP: 42, externalTMDB: 81, idsTMDB: 81) == "81", "mapped canonical TMDB used for secondary sections")
        check(policy.secondaryRequestID(requestID: "kp_42", detailID: "81", detailType: "movie", externalKP: nil, idsKP: 42, externalTMDB: 0, idsTMDB: 81) == "81", "zero placeholder does not hide positive attested canonical TMDB")
        check(policy.secondaryRequestID(requestID: "kp_42", detailID: "42", detailType: "movie", externalKP: 73, idsKP: 73, externalTMDB: 42, idsTMDB: 42) == "kp_42", "wrong cached numeric details cannot select another TMDB")
        check(policy.secondaryRequestID(requestID: "kp_42", detailID: "81", detailType: "movie", externalKP: 42, idsKP: 42, externalTMDB: 81, idsTMDB: 82) == "kp_42", "conflicting TMDB evidence leaves explicit KP fallback")
        check(policy.secondaryRequestID(requestID: "movie_42", detailID: "81", detailType: "movie", externalKP: 42, idsKP: 42, externalTMDB: 81, idsTMDB: 81) == "movie_42", "legacy numeric or TMDB route unchanged")
        check(!policy.isSameRelease(requestID: "kp_42", catalogID: "81", type: "movie", itemID: "42", itemType: "movie", itemKP: 73, itemTMDB: 42), "related list retains unrelated same-number movie")
        check(!policy.isSameRelease(requestID: "kp_42", catalogID: "81", type: "movie", itemID: "81", itemType: "tv", itemKP: nil, itemTMDB: 81), "related list retains movie/TV numeric collision")
        check(policy.isSameRelease(requestID: "kp_42", catalogID: "81", type: "movie", itemID: "81", itemType: "movie", itemKP: nil, itemTMDB: 81)
              && policy.isSameRelease(requestID: "kp_42", catalogID: "81", type: "movie", itemID: "kp_42", itemType: "movie", itemKP: 42, itemTMDB: nil), "related list excludes original via either typed identity")
        check(policy.relatedCacheKey(type: "movie", id: "42", page: 1) == "related_v2_movie_42_1" && policy.collectionCacheKey(id: "42") == "movie_col_42", "ordinary numeric cache unchanged")
        check(policy.relatedCacheKey(type: "movie", id: "kp_42", page: 1) != "related_v2_movie_kp_42_1" && policy.collectionCacheKey(id: "kp_42") != "movie_col_kp_42", "only potentially wrong explicit-KP secondary cache bypassed")
        _ = try await api.getRelatedByStudio(type: "tv", id: "kp_42", page: 2)
        _ = try await api.getMovieCollection(id: "movie_kp_42")
        _ = try await api.getMovieCollection(id: "42")
        check(api.endpoints == ["api/v1/media/tv/kp_42/related/studio","api/v1/media/movie/kp_42/collection","api/v1/media/movie/42/collection"], "actual API routes preserve KP namespace and numeric contract")

        let memory = MoviesRepository()
        memory.detailsMemory[typedKey] = wrong
        check(memory.getCachedDetails(id: "kp_42", type: "movie") == nil, "wrong in-memory KP record not presented")
        memory.detailsMemory[typedKey] = unknown
        check(memory.getCachedDetails(id: "kp_42", type: "movie") == nil, "unverified legacy memory record not presented")
        memory.detailsMemory[typedKey] = valid
        memory.detailsFetchedAt[typedKey] = Date()
        let cached = try await memory.getDetails(id: "kp_42", type: "movie")
        check(cached == valid && api.requestedIDs.isEmpty, "proven old cache kept and remains usable offline")

        let disk = MoviesRepository()
        await disk.detailsDiskCache.seed(wrong, id: typedKey)
        await disk.detailsDiskCache.seed(unknown, id: "kp_42")
        api.replies["kp_42"] = valid
        let resolved = try await disk.getDetails(id: "kp_42", type: "movie")
        check(resolved == valid && api.requestedIDs == ["kp_42"], "old poisoned typed/raw disk rows bypassed and resolved online")
        let repaired = await disk.detailsDiskCache.loadSnapshot(id: typedKey)?.details
        check(repaired == valid, "network correction persisted at original typed cache key")

        let offline = MoviesRepository()
        await offline.detailsDiskCache.seed(wrong, id: typedKey)
        api.replies = [:]
        do {
            _ = try await offline.getDetails(id: "kp_42", type: "movie")
            preconditionFailure("wrong stale detail returned offline")
        } catch { check(offline.getCachedDetails(id: "kp_42", type: "movie") == nil, "failed lookup never falls back to wrong stale disk") }
        api.replies["kp_42"] = wrong
        do {
            _ = try await offline.getDetails(id: "kp_42", type: "movie")
            preconditionFailure("old mirror response used")
        } catch { check(offline.getCachedDetails(id: "kp_42", type: "movie") == nil, "wrong network/mirror response never cached or returned") }
        api.replies["kp_42"] = unknown
        do {
            _ = try await offline.getDetails(id: "kp_42", type: "movie")
            preconditionFailure("unattested mirror response used")
        } catch { check(offline.getCachedDetails(id: "kp_42", type: "movie") == nil, "unattested legacy network response fails safely") }

        let refresh = MoviesRepository()
        refresh.detailsMemory[typedKey] = valid
        api.replies["kp_42"] = wrong
        let validDuringRefresh = try await refresh.getDetails(id: "kp_42", type: "movie")
        for _ in 0..<1000 {
            if refresh.inFlightDetails.isEmpty { break }
            await Task.yield()
        }
        check(validDuringRefresh == valid && refresh.inFlightDetails.isEmpty && refresh.getCachedDetails(id: "kp_42", type: "movie") == valid && refresh.detailsDidRefresh.count == 0, "SWR never replaces correct KP cached details with wrong background response")
        let numeric = MoviesRepository()
        numeric.detailsMemory["movie_42"] = wrong
        numeric.detailsFetchedAt["movie_42"] = Date()
        let stillNumeric = try await numeric.getDetails(id: "42", type: "movie")
        check(stillNumeric == wrong, "ordinary numeric TMDB cache semantics preserved")
        print("PASS: \(checks) typed KP identity checks")
    }
}
"""
with TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "Actual.swift").write_text("import Foundation\n" + host_code)
    (folder / "Fixture.swift").write_text(fixture)
    run(["swiftc", "-parse-as-library", src / "Data/Models/CatalogArtworkIdentity.swift",
         folder / "Actual.swift", folder / "Fixture.swift", "-o", folder / "tests"], check=True, timeout=90)
    run([folder / "tests"], check=True, timeout=20)
