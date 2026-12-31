"""Exercise production DetailsViewModel lifecycle with synthetic suspended responses."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
details = (src / "UI/Details/DetailsView.swift").read_text()
assert "viewModel.cancelPendingDetailWork()" in details

def section(start, end):
    a = details.index(start)
    return details[a:details.index(end, a)]

methods = section("    func cancelPendingDetailWork()", "    // MARK: - Sources cache")
methods += section("    func loadDetails(id: String", "    func checkFavoriteStatus()")
methods = methods.replace('UserDefaults.standard.string(forKey: "preferredStreamSource")', 'FixturePreferences.preferredSource')
fixture = r"""
import Foundation

struct MediaArtworkOverride { let mediaId: String; let mediaType: String?; let kpId: Int? }
struct IDs { let kp: Int?; let tmdb: Int?; let imdb: String? }
struct StudioBrand { let id: String; let name: String; let tmdbId: Int?; let isNetwork: Bool; let logo: String? }
struct MediaDetailsDto {
    let id: String?; let type: String?; let title: String?
    var ids: IDs? = nil; var externalIds: IDs? = nil
    var originalTitle: String? = nil; var year: Int? = nil
    var identifiedStudio: StudioBrand? = nil
}
struct MediaDto { let id: String; var type: String? = "movie"; var externalIds: IDs? = nil }
struct RelatedStudioResponse {
    var items: [MediaDto]; var label: String?; var tmdbId: Int?; var type: String?; var logo: String?
    var page: Int?; var totalPages: Int?; var totalResults: Int?
    var allItems: [MediaDto] { items }
}
struct MovieCollectionDto { let title: String }
struct FixtureAPIResult { var isSerial = true; var seasons = [1]; let label: String }
struct FixtureCollapsResult { let apiResult: FixtureAPIResult }
struct SourceResultWrapper { var allohaResult: FixtureAPIResult?; var collapsResult: FixtureCollapsResult?; var kpId: Int? }
enum MediaStreamSource: String { case source1, source2 }
enum FixturePreferences { static let preferredSource: String? = nil }
@MainActor final class CollapsRepository {
    static let shared = CollapsRepository()
    func fetchMedia(kpId: Int?, imdbId: String?, title: String, isTv: Bool) async throws -> FixtureCollapsResult {
        FixtureCollapsResult(apiResult: .init(label: title))
    }
}
@MainActor final class AllohaRepository {
    static let shared = AllohaRepository()
    var hold: CheckedContinuation<FixtureAPIResult, Never>?
    var holdNext = false
    func fetchByKpId(kpId: Int, tmdbId: Int?, imdbId: String?, title: String, originalTitle: String?, year: Int?, isTv: Bool) async throws -> FixtureAPIResult {
        if holdNext {
            holdNext = false
            return await withCheckedContinuation { hold = $0 }
        }
        return .init(label: title)
    }
}
@MainActor final class PlaybackProgressStore {
    static let shared = PlaybackProgressStore()
    var saved: [String] = []
    func saveMetadata(details: MediaDetailsDto) { saved.append(details.title ?? "") }
}
@MainActor final class MoviesRepository {
    static let shared = MoviesRepository()
    var detailRequests: [String] = []
    var detailResponses: [String: MediaDetailsDto] = [:]
    var detailHoldNext: Set<String> = []
    var detailHolds: [String: CheckedContinuation<MediaDetailsDto?, Never>] = [:]
    var relatedRequests: [String] = []
    var relatedHoldNext: Set<String> = []
    var relatedHolds: [String: CheckedContinuation<RelatedStudioResponse?, Never>] = [:]
    var relatedMissing: Set<String> = []
    var collectionRequests: [String] = []
    var collectionHoldNext: Set<String> = []
    var collectionHolds: [String: CheckedContinuation<MovieCollectionDto?, Never>] = [:]
    var brandHolds: [String: CheckedContinuation<([MediaDto], Int), Never>] = [:]
    var brandHoldNext: Set<String> = []
    func canonicalDetailsKey(id: String, type: String?) -> String { (type ?? "movie") + "_" + id }
    func isDetailsFresh(id: String, type: String?) -> Bool { true }
    func getDetails(id: String, type: String?, force: Bool) async throws -> MediaDetailsDto? {
        detailRequests.append(id)
        if detailHoldNext.remove(id) != nil { return await withCheckedContinuation { detailHolds[id] = $0 } }
        return detailResponses[id] ?? MediaDetailsDto(id: id, type: type ?? "movie", title: id)
    }
    func related(_ id: String) -> RelatedStudioResponse {
        RelatedStudioResponse(items: [.init(id: "1000")], label: id, tmdbId: 1, type: "movie", logo: nil, page: 1, totalPages: 1, totalResults: 1)
    }
    func getRelatedByStudio(type: String, id: String) async -> RelatedStudioResponse? {
        relatedRequests.append(id)
        if relatedHoldNext.remove(id) != nil { return await withCheckedContinuation { relatedHolds[id] = $0 } }
        return relatedMissing.contains(id) ? nil : related(id)
    }
    func getMovieCollection(id: String) async -> MovieCollectionDto? {
        collectionRequests.append(id)
        if collectionHoldNext.remove(id) != nil { return await withCheckedContinuation { collectionHolds[id] = $0 } }
        return .init(title: id)
    }
    func getCollection(id: String, page: Int) async throws -> (items: [MediaDto], totalPages: Int) {
        if brandHoldNext.remove(id) != nil { return await withCheckedContinuation { brandHolds[id] = $0 } }
        return ([.init(id: "1000")], 1)
    }
}
@MainActor final class DetailsViewModel {
    var details: MediaDetailsDto?
    var isLoading = true
    var relatedStudio: RelatedStudioResponse?
    var movieCollection: MovieCollectionDto?
    var inlineSourceWrapper: SourceResultWrapper?
    var selectedInlineSeason = 1
    var isFavorite = false
    var isFetchingRelatedStudio = false
    var isFetchingCollection = false
    var isFetchingInlineSeasons = false
    private var trackedDetailsKey: String?
    private var detailLoadGeneration = 0
    private var secondaryGeneration = 0
    private var inlineSeasonsTask: Task<Void, Never>?
    private var relatedStudioTask: Task<Void, Never>?
    private var movieCollectionTask: Task<Void, Never>?
    func checkFavoriteStatus() {}
"""
fixture += methods + "\n}\n"
fixture += r"""
@main struct Run {
    @MainActor static func main() async throws {
        let repo = MoviesRepository.shared
        var passes = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            precondition(condition(), label)
            passes += 1
            print("PASS:", label)
        }
        @MainActor func until(_ condition: () -> Bool) async {
            for _ in 0..<5000 {
                if condition() { return }
                await Task.yield()
            }
            precondition(condition(), "synthetic operation did not reach expected state")
        }
        @MainActor func settle() async { for _ in 0..<20 { await Task.yield() } }

        let first = DetailsViewModel()
        repo.detailHoldNext.insert("1")
        let older = Task { await first.loadDetails(id: "1", type: "movie") }
        await until { repo.detailHolds["1"] != nil }
        await first.loadDetails(id: "2", type: "movie")
        await until { first.relatedStudio?.label == "2" && first.movieCollection?.title == "2" }
        repo.detailHolds.removeValue(forKey: "1")?.resume(returning: .init(id: "1", type: "movie", title: "old A"))
        await older.value
        check(first.details?.id == "2" && first.relatedStudio?.label == "2" && !repo.relatedRequests.contains("1"), "A details finishing after B cannot publish or launch A secondary")
        check(!PlaybackProgressStore.shared.saved.contains("old A"), "late title cannot commit metadata")

        let repeatTitle = DetailsViewModel()
        repo.detailHoldNext.insert("3")
        let oldest = Task { await repeatTitle.loadDetails(id: "3", type: "movie", force: true) }
        await until { repo.detailHolds["3"] != nil }
        await repeatTitle.loadDetails(id: "4", type: "movie")
        repo.detailResponses["3"] = .init(id: "3", type: "movie", title: "new A")
        await repeatTitle.loadDetails(id: "3", type: "movie", force: true)
        repo.detailHolds.removeValue(forKey: "3")?.resume(returning: .init(id: "3", type: "movie", title: "old A same key"))
        await oldest.value
        check(repeatTitle.details?.title == "new A", "generation rejects A→B→A earliest response even with same key")

        let secondary = DetailsViewModel()
        repo.relatedHoldNext.insert("5"); repo.collectionHoldNext.insert("5")
        await secondary.loadDetails(id: "5", type: "movie")
        await until { repo.relatedHolds["5"] != nil && repo.collectionHolds["5"] != nil }
        await secondary.loadDetails(id: "6", type: "movie")
        await until { secondary.relatedStudio?.label == "6" && secondary.movieCollection?.title == "6" }
        repo.relatedHolds.removeValue(forKey: "5")?.resume(returning: repo.related("5"))
        repo.collectionHolds.removeValue(forKey: "5")?.resume(returning: .init(title: "5"))
        await settle()
        check(secondary.relatedStudio?.label == "6" && secondary.movieCollection?.title == "6" && !secondary.isFetchingRelatedStudio && !secondary.isFetchingCollection, "stale related/collection responses cannot replace B or leave loading state")

        let fallback = DetailsViewModel()
        repo.relatedMissing.insert("7"); repo.brandHoldNext.insert("brandA")
        let brand = StudioBrand(id: "brandA", name: "Brand A", tmdbId: 1, isNetwork: false, logo: nil)
        await fallback.loadDetails(id: "7", type: "movie", studio: brand)
        await until { repo.brandHolds["brandA"] != nil }
        await fallback.loadDetails(id: "8", type: "movie")
        await until { fallback.relatedStudio?.label == "8" }
        repo.brandHolds.removeValue(forKey: "brandA")?.resume(returning: ([.init(id: "1000")], 1))
        await settle()
        check(fallback.relatedStudio?.label == "8", "late studio collection fallback cannot replace newer title")

        let same = DetailsViewModel()
        repo.relatedHoldNext.insert("9")
        await same.loadDetails(id: "9", type: "movie", force: true)
        await until { repo.relatedHolds["9"] != nil }
        let oldRelated = repo.relatedHolds.removeValue(forKey: "9")!
        repo.relatedHoldNext.insert("9")
        await same.loadDetails(id: "9", type: "movie", force: true)
        await until { repo.relatedHolds["9"] != nil }
        oldRelated.resume(returning: repo.related("old same"))
        await settle()
        check(same.isFetchingRelatedStudio && same.relatedStudio == nil, "cancelled same-key related defer cannot clear newer loading indicator")
        repo.relatedHolds.removeValue(forKey: "9")?.resume(returning: repo.related("new same"))
        await until { !same.isFetchingRelatedStudio && same.relatedStudio?.label == "new same" }
        check(same.relatedStudio?.label == "new same", "new same-key related response completes normally")

        let leave = DetailsViewModel()
        repo.detailHoldNext.insert("10")
        let pending = Task { await leave.loadDetails(id: "10", type: "movie") }
        await until { repo.detailHolds["10"] != nil }
        leave.cancelPendingDetailWork()
        repo.detailHolds.removeValue(forKey: "10")?.resume(returning: .init(id: "10", type: "movie", title: "dismissed"))
        await pending.value
        check(leave.details == nil && !leave.isLoading && !repo.relatedRequests.contains("10"), "view disappearance invalidates pending details even if repository completes")
        await leave.loadDetails(id: "10", type: "movie")
        await until { leave.relatedStudio?.label == "10" }
        check(leave.details?.id == "10", "same title can load again upon return")

        let inline = DetailsViewModel()
        AllohaRepository.shared.holdNext = true
        await inline.loadDetails(id: "11", type: "tv")
        await until { AllohaRepository.shared.hold != nil }
        await inline.loadDetails(id: "12", type: "tv")
        await until { inline.inlineSourceWrapper?.allohaResult?.label == "12" }
        AllohaRepository.shared.hold?.resume(returning: .init(label: "11"))
        AllohaRepository.shared.hold = nil
        await settle()
        check(inline.inlineSourceWrapper?.allohaResult?.label == "12" && !inline.isFetchingInlineSeasons, "late inline seasons cannot replace active title")
        print("PASS: \(passes) detail lifecycle checks")
    }
}
"""
with TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "Fixture.swift").write_text(fixture)
    run(["swiftc", "-parse-as-library", src / "Data/Models/CatalogArtworkIdentity.swift",
         folder / "Fixture.swift", "-o", folder / "tests"], check=True, timeout=90)
    run([folder / "tests"], check=True, timeout=20)
