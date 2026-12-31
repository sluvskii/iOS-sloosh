"""Exercise production GenreCatalogViewModel/StudioCatalogViewModel with local DTOs.

The repository boundary is injected; no network, UIKit or real-account data is used.
The DTO response/identity contracts are extracted verbatim from the app.
"""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
genre = (src / "UI/Details/GenreCatalogView.swift").read_text()
studio = (src / "UI/Details/StudioCatalogView.swift").read_text()
models = (src / "Data/Models/Models.swift").read_text()

def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]

# Keep the user-facing paths connected to the exact production methods below.
assert "await viewModel.retryLoad()" in genre
assert "if viewModel.needsContinuation &&" in genre
assert "else if viewModel.canLoadMore" in genre
assert "movie.artworkIdentifier == viewModel.items.last?.artworkIdentifier && !viewModel.needsContinuation" in studio
assert "if viewModel.needsContinuation &&" in studio
assert "else if viewModel.canLoadMore" in studio
assert "await viewModel.retryLoad()" in studio
actual = section(models, "struct MediaResponse: Codable", "enum AnyCodableValue: Codable")
actual += section(models, "enum AnyCodableValue: Codable", "struct MediaDto: Codable")
actual += section(models, "struct MediaDto: Codable", "    private func matchesCachedArtwork") + "\n}\n"
actual += genre[genre.index("@MainActor\nclass GenreCatalogViewModel:"):]
actual += section(studio, "@MainActor\nfinal class StudioCatalogViewModel:", "struct StudioCatalogView: View")

fixture = r"""
import Foundation
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
protocol ObservableObject: AnyObject {}
struct PlayerConfig {}
struct SearchQueryInfo: Codable {}
struct SearchResponseMeta: Codable {}
struct RatingsV2Dto: Codable {}
struct GenreDto: Codable {}
struct ExternalIdsDto: Codable {}
struct MediaArtworkOverride { let mediaId: String; let mediaType: String?; let kpId: Int? }
struct SearchFilters: Equatable { var type: String?; var genres: String? }
struct CatalogGenreDiscovery {
    let filters: SearchFilters
    func accepts(_ item: MediaDto) -> Bool { item.type == filters.type }
}
enum FixtureError: Error { case unavailable }
@MainActor final class MoviesRepository {
    static let shared = MoviesRepository()
    struct Request: Equatable {
        let page: Int; let cursor: String?; let filters: SearchFilters; let scope: String
    }
    var replies: [Int: MediaResponse] = [:]
    var studioReplies: [Int: [MediaDto]] = [:]
    var studioTotal = 1
    var cached: [MediaDto]?
    var requests: [Request] = []
    var failingPages: Set<Int> = []
    var fallback: MediaResponse?
    var holdPage: Int?
    var held: CheckedContinuation<Void, Never>?
    func reset() {
        replies = [:]; studioReplies = [:]; studioTotal = 1; cached = nil
        requests = []; failingPages = []; fallback = nil; holdPage = nil; held = nil
    }
    func searchMoviesResponse(query: String, page: Int, filters: SearchFilters, cursor: String? = nil) async throws -> MediaResponse {
        precondition(query.isEmpty)
        requests.append(Request(page: page, cursor: cursor, filters: filters, scope: "genre"))
        if holdPage == page {
            await withCheckedContinuation { held = $0 }
        }
        if failingPages.contains(page) { throw FixtureError.unavailable }
        return try replies[page] ?? fallback ?? { throw FixtureError.unavailable }()
    }
    func getCachedCollection(id: String, page: Int) -> (items: [MediaDto], totalPages: Int)? {
        cached.map { ($0, studioTotal) }
    }
    func getCollection(id: String, page: Int, force: Bool = false) async throws -> (items: [MediaDto], totalPages: Int) {
        requests.append(Request(page: page, cursor: nil, filters: SearchFilters(), scope: id))
        if holdPage == page {
            await withCheckedContinuation { held = $0 }
        }
        if failingPages.contains(page) { throw FixtureError.unavailable }
        return (studioReplies[page] ?? [], studioTotal)
    }
}
@main struct Run {
    @MainActor static func main() async throws {
        let repo = MoviesRepository.shared
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ description: String) {
            precondition(condition(), description)
            print("PASS:", description)
            checks += 1
        }
        func movie(_ id: String, _ type: String = "movie", _ poster: String = "poster") -> MediaDto {
            MediaDto(originalId: .string(id), title: "title " + id, poster: poster, type: type)
        }
        let one = movie("42")
        let sameIDTV = movie("42", "tv")
        let invalid = movie("13", "movie", "no-poster")
        let two = movie("43")
        let three = movie("44")
        let scope = SearchFilters(type: "movie", genres: "comedy")
        let selection = CatalogGenreDiscovery(filters: scope)
        func model() -> GenreCatalogViewModel { GenreCatalogViewModel(genre: "Комедия", discoveryCategory: selection) }

        // Real DTO decoding: the versioned API uses items and totalPages aliases.
        repo.replies[1] = try JSONDecoder().decode(MediaResponse.self, from: Data(#"{"items":[{"id":42,"type":"movie","title":"A","poster":"poster"}],"totalPages":1}"#.utf8))
        let itemsOnly = model()
        await itemsOnly.loadInitial()
        check(itemsOnly.items.map(\.artworkIdentifier) == ["movie_42"], "items-only response renders the right title")
        await itemsOnly.loadNextPage()
        check(!itemsOnly.canLoadMore && repo.requests.count == 1, "terminal page does not trigger an extra request")

        repo.reset()
        repo.replies = [1: MediaResponse(results: [invalid], pages: 2, nextCursor: "c2"),
                        2: MediaResponse(results: [one, one], pages: 2)]
        let filtered = model()
        await filtered.loadInitial()
        check(filtered.items.map(\.artworkIdentifier) == [one.artworkIdentifier], "first filtered page reaches later content, same typed row deduped")
        check(repo.requests.map(\.page) == [1,2] && repo.requests.map(\.cursor) == [nil,"c2"] && repo.requests.allSatisfy { $0.filters == scope }, "cursor, genre, media type and bounded request order preserved")

        repo.reset()
        repo.replies = [1: MediaResponse(results: [], totalPages: 3),
                        2: MediaResponse(results: [sameIDTV], total_pages: 3, nextCursor: "third"),
                        3: MediaResponse(items: [three], totalPages: 3)]
        let noCardsYet = model()
        await noCardsYet.loadInitial()
        check(noCardsYet.items.isEmpty && noCardsYet.canLoadMore && noCardsYet.needsContinuation && repo.requests.count == 2, "two empty/filtered pages expose continue without a third automatic request")
        await noCardsYet.retryLoad()
        check(noCardsYet.items.map(\.artworkIdentifier) == [three.artworkIdentifier] && !noCardsYet.canLoadMore && repo.requests.map(\.cursor) == [nil,nil,"third"], "explicit continue from empty view advances exact cursor")

        repo.reset()
        repo.replies = [1: MediaResponse(results: [one], pages: 4, nextCursor: "next"),
                        2: MediaResponse(results: [one], pages: 4, nextCursor: "third"),
                        3: MediaResponse(results: [invalid], pages: 4, nextCursor: "fourth"),
                        4: MediaResponse(results: [sameIDTV, two], pages: 4)]
        let mixed = GenreCatalogViewModel(genre: "Genre")
        await mixed.loadInitial()
        await mixed.loadNextPage()
        check(mixed.items.count == 1 && mixed.needsContinuation && repo.requests.map(\.page) == [1,2,3], "duplicate/invalid-only window does not loop or hide continue")
        await mixed.retryLoad()
        check(mixed.items.map(\.artworkIdentifier) == [one, sameIDTV, two].map(\.artworkIdentifier), "same raw movie/TV IDs remain distinct in genre")

        repo.reset()
        repo.replies = [1: MediaResponse(results: [one], pages: 3, nextCursor: "c2"),
                        2: MediaResponse(results: [], pages: 3, nextCursor: "c3"),
                        3: MediaResponse(items: [two], pages: 3)]
        repo.failingPages = [3]
        let failedAppend = model()
        await failedAppend.loadInitial()
        await failedAppend.loadNextPage()
        check(failedAppend.items.count == 1 && failedAppend.hasError && failedAppend.needsContinuation, "failed later scan retains visible results and explicit retry")
        repo.failingPages = []
        await failedAppend.retryLoad()
        check(failedAppend.items.count == 2 && repo.requests.map(\.page) == [1,2,3,2,3] && repo.requests.map(\.cursor) == [nil,"c2","c3","c2","c3"], "retry restores exact window/cursor rather than skipping failed page")

        repo.reset()
        repo.replies = [1: MediaResponse(results: [one], pages: 2, nextCursor: "c2"), 2: MediaResponse(items: [two], pages: 2)]
        let concurrent = model()
        await concurrent.loadInitial()
        repo.holdPage = 2
        let pending = Task { await concurrent.loadNextPage() }
        for _ in 0..<1000 {
            if repo.held != nil { break }
            await Task.yield()
        }
        precondition(repo.held != nil, "injected page did not suspend")
        await concurrent.loadInitial(force: true)
        check(repo.requests.map(\.page) == [1,2], "refresh cannot overlap an in-flight append")
        pending.cancel()
        repo.held?.resume(); repo.held = nil; repo.holdPage = nil
        await pending.value
        check(concurrent.items.count == 1 && concurrent.canLoadMore && !concurrent.isAppending, "cancelled request does not apply data or consume page")
        await concurrent.loadNextPage()
        check(concurrent.items.count == 2 && repo.requests.map(\.cursor) == [nil,"c2","c2"], "cancelled page is safely repeatable")

        repo.reset()
        repo.fallback = MediaResponse(results: [], pages: 50_000, nextCursor: "bad-repeat")
        let endless = model()
        await endless.loadInitial()
        while endless.canLoadMore && repo.requests.count < 502 { await endless.retryLoad() }
        check(repo.requests.count == 500 && repo.requests.last?.page == 500 && !endless.canLoadMore, "misbehaving cursor cannot exceed shared 500-page cap")

        repo.reset()
        repo.cached = [one, one]
        repo.studioReplies = [1:[one,one], 2:[sameIDTV,sameIDTV,two,one]]
        repo.studioTotal = 2
        let brand = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        check(brand.items.count == 1, "cached studio first page dedupes typed IDs")
        for _ in 0..<1000 {
            if !repo.requests.isEmpty && !brand.isLoading { break }
            await Task.yield()
        }
        check(repo.requests.map(\.page) == [1] && brand.items.count == 1, "refreshed studio first page stays unique")
        await brand.loadNextPage()
        check(brand.items.map(\.artworkIdentifier) == [one,sameIDTV,two].map(\.artworkIdentifier), "studio retains different typed identities and removes same-page repeats")
        await brand.loadNextPage()
        check(repo.requests.map(\.page) == [1,2] && repo.requests.allSatisfy { $0.scope == "company-007" }, "studio route and terminal page unchanged")

        @MainActor func waitStudioInitial(_ model: StudioCatalogViewModel) async {
            for _ in 0..<1000 {
                if !repo.requests.isEmpty && !model.isLoading { break }
                await Task.yield()
            }
            precondition(!repo.requests.isEmpty && !model.isLoading, "studio initial load did not finish")
        }

        // Empty first page must not hide valid later content.
        repo.reset()
        repo.studioTotal = 3
        repo.studioReplies = [1:[], 2:[], 3:[three]]
        let blankStudio = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        await waitStudioInitial(blankStudio)
        check(blankStudio.items.isEmpty && blankStudio.needsContinuation && blankStudio.canLoadMore && repo.requests.map(\.page) == [1,2], "studio empty first window exposes bounded explicit continuation")
        await blankStudio.retryLoad()
        check(blankStudio.items.map(\.artworkIdentifier) == [three.artworkIdentifier] && !blankStudio.canLoadMore && repo.requests.map(\.page) == [1,2,3], "studio empty view continuation reaches next unique release")

        // Duplicate-only windows must make progress without depending on the last card changing.
        repo.reset()
        repo.studioTotal = 5
        repo.studioReplies = [1:[one], 2:[one], 3:[one], 4:[one], 5:[sameIDTV, two]]
        let duplicates = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        await waitStudioInitial(duplicates)
        await duplicates.loadNextPage()
        check(duplicates.items.count == 1 && duplicates.currentPage == 3 && duplicates.needsContinuation && repo.requests.map(\.page) == [1,2,3], "studio duplicate-only window advances boundedly")
        await duplicates.retryLoad()
        check(duplicates.items.map(\.artworkIdentifier) == [one,sameIDTV,two].map(\.artworkIdentifier) && !duplicates.canLoadMore && repo.requests.map(\.page) == [1,2,3,4,5], "studio continuation preserves typed identities and reaches later releases")

        // A failure in a later page of a window must retain the exact retry boundary.
        repo.reset()
        repo.studioTotal = 3
        repo.studioReplies = [1:[one], 2:[one], 3:[two]]
        repo.failingPages = [3]
        let failedStudio = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        await waitStudioInitial(failedStudio)
        await failedStudio.loadNextPage()
        check(failedStudio.items.count == 1 && failedStudio.currentPage == 1 && failedStudio.hasError && failedStudio.needsContinuation && !failedStudio.isAppending, "failed studio append keeps cards and retry page")
        repo.failingPages = []
        await failedStudio.retryLoad()
        check(failedStudio.items.count == 2 && !failedStudio.hasError && !failedStudio.needsContinuation && repo.requests.map(\.page) == [1,2,3,2,3], "studio retry repeats failed window without skipping a page")

        repo.reset()
        repo.studioTotal = 2
        repo.studioReplies = [1:[one], 2:[two]]
        repo.failingPages = [1]
        let failedInitialStudio = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        await waitStudioInitial(failedInitialStudio)
        check(failedInitialStudio.items.isEmpty && failedInitialStudio.hasError && !failedInitialStudio.needsContinuation, "studio failed initial page exposes retry")
        repo.failingPages = []
        await failedInitialStudio.retryLoad()
        check(failedInitialStudio.items.count == 1 && repo.requests.map(\.page) == [1,1], "studio initial retry replays page one")

        repo.reset()
        repo.studioTotal = 2
        repo.studioReplies = [1:[one], 2:[two]]
        let cancelledStudio = StudioCatalogViewModel(studioId: "company-007", studioName: "Fixture")
        await waitStudioInitial(cancelledStudio)
        repo.holdPage = 2
        let pendingStudio = Task { await cancelledStudio.loadNextPage() }
        for _ in 0..<1000 {
            if repo.held != nil { break }
            await Task.yield()
        }
        precondition(repo.held != nil, "injected studio page did not suspend")
        await cancelledStudio.loadInitial(force: true)
        check(repo.requests.map(\.page) == [1,2], "studio refresh cannot overlap pending append")
        pendingStudio.cancel()
        repo.held?.resume(); repo.held = nil; repo.holdPage = nil
        await pendingStudio.value
        check(cancelledStudio.items.count == 1 && cancelledStudio.currentPage == 1 && cancelledStudio.canLoadMore && !cancelledStudio.isAppending, "cancelled studio append does not consume page")
        await cancelledStudio.loadNextPage()
        check(cancelledStudio.items.count == 2 && repo.requests.map(\.page) == [1,2,2], "cancelled studio page safely repeats")

        print("PASS: \(checks) catalog pagination checks")
    }
}
"""
with TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "Actual.swift").write_text("import Foundation\n" + actual)
    (folder / "Fixture.swift").write_text(fixture)
    run(["swiftc", "-parse-as-library", src / "Data/Models/CatalogArtworkIdentity.swift",
         folder / "Actual.swift", folder / "Fixture.swift", "-o", folder / "tests"], check=True, timeout=90)
    run([folder / "tests"], check=True, timeout=20)
