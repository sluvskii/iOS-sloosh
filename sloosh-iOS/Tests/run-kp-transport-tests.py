"""Run production MoviesApi's candidate loop with an injected, non-network HTTP session."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
api = (src / "Data/Network/MoviesApi.swift").read_text()
start = api.index("    private func performRequest<T: Codable>(")
end = api.index("        throw lastError\n    }", start) + len("        throw lastError\n    }")
method = api[start:end]

fixture = r"""
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MediaArtworkOverride { let mediaId: String; let mediaType: String?; let kpId: Int? }
struct IdentityIds: Codable { let kp: Int?; let tmdb: Int? }
struct MediaDetailsDto: Codable { let id: String?; let externalIds: IdentityIds?; let ids: IdentityIds? }
struct ApiEnvelope<T: Codable>: Codable { let data: T? }
struct MediaResponse: Codable {
    let page: Int?
    let allItems: [String]
    let effectiveTotalPages: Int
    let nextCursor: String?
    struct Query: Codable { let corrected: Bool? }
    let query: Query?
}
struct Resource: Codable { let label: String }
struct CatalogServerError: Error, Codable {}
enum CatalogSearchRequest { static func encodedQuery(_ items: [URLQueryItem]) -> String { "" } }
enum NetworkError: Error, Equatable { case timeout, noInternetConnection, unauthorized, decodingError, serverError(Int) }
class AppDiagnostics { static let shared = AppDiagnostics(); func log(_ text: String) {} }
class AuthRepository { static let shared = AuthRepository(); func ensureFreshToken(force: Bool = false) async -> String? { nil } }
enum NetworkMonitor {
    struct Profile { let isOnline = true }
    struct Adaptive { let requestTimeoutInterval: TimeInterval = 10 }
    static let currentProfileSnapshot = Profile()
    static let currentAdaptivePolicySnapshot = Adaptive()
}
final class FakeSession {
    struct Reply {
        var marker: String?
        var status = 200
        var data: Data
    }
    var replies: [String: Reply] = [:]
    var requests: [URL] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        requests.append(url)
        guard let reply = replies[url.host!] else { throw URLError(.cannotFindHost) }
        let headers = reply.marker.map { ["X-Sloosh-KP-Identity": $0] } ?? [:]
        return (reply.data, HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: headers)!)
    }
}
final class MoviesApi {
    static let defaultBaseURL = "https://api.slooshapp.ru"
    static var activeBaseURL = defaultBaseURL
    static let fallbackBaseURLs = ["https://api-sloosh.vercel.app"]
    static var failed: [String] = []
    static var healthy: [String] = []
    static var lastRemoteConfigSuccessDate: Date? = Date()
    static let remoteConfigHealingCooldown: TimeInterval = 300
    static func orderedCandidates(primary: String, fallbacks: [String]) -> [String] { [primary] + fallbacks }
    static func markHostFailed(_ url: String, isPrimary: Bool) { failed.append(url) }
    static func markHostHealthy(_ url: String) { healthy.append(url) }
    static func logNetworkDiagnostic(host: String, endpoint: String, detail: String) {}
    static func loadRemoteConfig(force: Bool) async {}
    func loadRemoteConfig(force: Bool) async {}
    let decoder = JSONDecoder()
    let session = FakeSession()
    func details(_ id: String) async throws -> ApiEnvelope<MediaDetailsDto> {
        try await performRequest(endpoint: "api/v2/movie/\(id)")
    }
    func resource(_ endpoint: String) async throws -> ApiEnvelope<Resource> {
        try await performRequest(endpoint: endpoint)
    }
"""
fixture += method + "\n}\n"
fixture += r"""
@main struct Run {
    static func main() async throws {
        let api = MoviesApi()
        func encoded<T: Codable>(_ value: T?) throws -> Data { try JSONEncoder().encode(ApiEnvelope(data: value)) }
        let wrong = try encoded(MediaDetailsDto(id: "42", externalIds: IdentityIds(kp: 73, tmdb: 42), ids: IdentityIds(kp: 73, tmdb: 42)))
        let good = try encoded(MediaDetailsDto(id: "81", externalIds: IdentityIds(kp: 42, tmdb: 81), ids: IdentityIds(kp: 42, tmdb: 81)))
        let legacy = try encoded(Resource(label: "wrong"))
        let correct = try encoded(Resource(label: "correct"))
        var passes = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            precondition(condition(), label)
            passes += 1
            print("PASS:", label)
        }
        func reset(_ old: FakeSession.Reply, _ new: FakeSession.Reply) {
            MoviesApi.failed = []; MoviesApi.healthy = []
            api.session.requests = []
            api.session.replies = ["api.slooshapp.ru": old, "api-sloosh.vercel.app": new]
        }
        func switched() -> Bool {
            api.session.requests.map(\.host) == ["api.slooshapp.ru", "api-sloosh.vercel.app"] &&
                MoviesApi.failed.isEmpty && MoviesApi.healthy == ["https://api-sloosh.vercel.app"] &&
                MoviesApi.activeBaseURL == MoviesApi.defaultBaseURL
        }
        let fixed = FakeSession.Reply(marker: "1", data: good)
        for (old, name) in [
            (FakeSession.Reply(marker: nil, data: wrong), "missing marker"),
            (FakeSession.Reply(marker: "0", data: wrong), "old marker"),
            (FakeSession.Reply(marker: "1", data: wrong), "mismatched detail"),
            (FakeSession.Reply(marker: "1", data: Data("not JSON".utf8)), "malformed body"),
            (FakeSession.Reply(marker: "1", data: try encoded(Optional<MediaDetailsDto>.none)), "empty detail"),
            (FakeSession.Reply(marker: nil, status: 404, data: Data()), "unverified not-found"),
            (FakeSession.Reply(marker: nil, status: 403, data: Data()), "unverified blocked mirror")
        ] {
            reset(old, fixed)
            let result = try await api.details("kp_42")
            check(result.data?.id == "81" && switched(), "\(name) advances to good mirror without global cooldown")
            check(api.session.requests.allSatisfy { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "kpContract", value: "1")) == true }, "explicit KP query bypasses pre-contract CDN entries")
        }
        reset(FakeSession.Reply(marker: "1", status: 404, data: Data()), fixed)
        do {
            _ = try await api.details("kp_42")
            preconditionFailure("authoritative 404 should remain terminal")
        } catch { check(error as? NetworkError == .serverError(404) && api.session.requests.count == 1, "marked authoritative not-found remains terminal") }
        reset(FakeSession.Reply(marker: nil, data: wrong), FakeSession.Reply(marker: nil, data: wrong))
        do {
            _ = try await api.details("kp_42")
            preconditionFailure("both old mirrors returned data")
        } catch { check(error as? NetworkError == .serverError(502) && MoviesApi.failed.isEmpty && MoviesApi.healthy.isEmpty, "all unverified mirrors fail safely without global health changes") }

        for path in [
            "api/v1/media/kp_42/images",
            "api/v1/tv/kp_42/images",
            "api/v1/movie/kp_42/images",
            "api/v1/tv/kp_42/season/1",
            "api/v1/tv/kp_42/season/1/episode/3",
            "api/v1/media/movie/kp_42/related/studio",
            "api/v1/media/tv/kp_42/related/studio",
            "api/v1/media/movie/kp_42/collection"
        ] {
            reset(FakeSession.Reply(marker: nil, data: legacy), FakeSession.Reply(marker: "1", data: correct))
            let result = try await api.resource(path)
            check(result.data?.label == "correct" && switched(), "covered resource \(path) rejects old mirror")
        }
        reset(FakeSession.Reply(marker: nil, data: wrong), fixed)
        let numeric = try await api.details("42")
        check(numeric.data?.id == "42" && api.session.requests.count == 1 && api.session.requests.first?.query == nil && MoviesApi.healthy == ["https://api.slooshapp.ru"], "ordinary numeric response accepted without marker/query")
        check(CatalogKPDataContract(endpoint: "api/v1/movie/kp_42", method: "POST") == nil &&
              CatalogKPDataContract(endpoint: "api/v1/search/kp_42", method: "GET") == nil &&
              CatalogKPDataContract(endpoint: "api/v1/media/movie/kp_42/related/cast", method: "GET") == nil &&
              CatalogKPDataContract(endpoint: "api/v2/tv/kp_42/season/1/episode/2", method: "GET") != nil, "only exact covered read routes acquire contract")
        print("PASS: \(passes) typed KP mirror transport checks")
    }
}
"""
with TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "Fixture.swift").write_text(fixture)
    run(["swiftc", "-parse-as-library", src / "Data/Models/CatalogArtworkIdentity.swift",
         src / "Data/Network/MoviesApiHostPolicy.swift", folder / "Fixture.swift",
         "-o", folder / "tests"], check=True, timeout=90)
    run([folder / "tests"], check=True, timeout=20)
