import Foundation
import UIKit
import Combine

@MainActor
class MoviesRepository: ObservableObject {
    static let shared = MoviesRepository()

    let detailsDidRefresh = PassthroughSubject<(cacheKey: String, details: MediaDetailsDto), Never>()
    let personDidRefresh = PassthroughSubject<(id: Int, details: PersonDetailsDto), Never>()
    let listDidRefresh = PassthroughSubject<(key: String, items: [MediaDto]), Never>()

    // MARK: - List caches (in-memory, session-scoped + SWR timestamps)
    private var popularCache: [Int: [MediaDto]] = [:]
    private var topMoviesCache: [Int: [MediaDto]] = [:]
    private var popularTvCache: [Int: [MediaDto]] = [:]
    private var topTvCache: [Int: [MediaDto]] = [:]
    private var cartoonsCache: [Int: [MediaDto]] = [:]
    private var popularAnimeCache: [Int: [MediaDto]] = [:]
    private var topAnimeCache: [Int: [MediaDto]] = [:]
    private var trendingCache: [Int: [MediaDto]] = [:]
    private var listFetchedAt: [String: Date] = [:]
    private var episodeCache: [String: TvEpisodeDetailsDto] = [:]
    private var seasonCache: [String: TvSeasonDto] = [:]
    private var categoriesCache: [CategorySectionDto]?
    private var categoriesFetchedAt: Date?
    private var collectionCache: [String: CollectionCachePayload] = [:]
    private var collectionFetchedAt: [String: Date] = [:]
    private var relatedByStudioCache: [String: RelatedStudioResponse] = [:]
    private var movieCollectionCache: [String: MovieCollectionDto] = [:]
    private var memoryWarningToken: Any?

    // In-flight request coalescing (prevents duplicate network calls for the same resource)
    private var inFlightLists: [String: Task<[MediaDto], Error>] = [:]
    private var inFlightDetails: [String: Task<MediaDetailsDto?, Error>] = [:]
    private var inFlightPersons: [Int: Task<PersonDetailsDto?, Error>] = [:]
    private var inFlightSeasons: [String: Task<TvSeasonDto?, Error>] = [:]
    private var inFlightEpisodes: [String: Task<TvEpisodeDetailsDto?, Error>] = [:]
    private var inFlightCollections: [String: Task<CollectionCachePayload, Error>] = [:]
    private var inFlightRelatedByStudio: [String: Task<RelatedStudioResponse?, Never>] = [:]
    private var inFlightMovieCollections: [String: Task<MovieCollectionDto?, Never>] = [:]
    private var inFlightCategories: Task<[CategorySectionDto], Never>?

    private struct CollectionCachePayload: Codable {
        let items: [MediaDto]
        let totalPages: Int
    }

    // MARK: - Details cache (memory + disk SWR)
    private var detailsMemory: [String: MediaDetailsDto] = [:]
    private var detailsFetchedAt: [String: Date] = [:]
    private var personMemory: [Int: PersonDetailsDto] = [:]
    private var personFetchedAt: [Int: Date] = [:]
    private let detailsDiskCache = MediaDetailsDiskCache()
    private let listDiskCache = MediaListDiskCache()
    private let personDiskCache = PersonDetailsDiskCache()
    private let auxDiskCache = SlooshDiskCache(namespace: "sloosh.catalog_aux", maxEntries: 100)

    private let listMemoryFreshTTL: TimeInterval = 10 * 60
    private let detailsMemoryFreshTTL: TimeInterval = 30 * 60
    private let personMemoryFreshTTL: TimeInterval = 30 * 60
    private let collectionFreshTTL: TimeInterval = 30 * 60
    private let categoriesFreshTTL: TimeInterval = 6 * 60 * 60
    private let relatedFreshTTL: TimeInterval = 6 * 60 * 60
    private let movieCollectionFreshTTL: TimeInterval = 12 * 60 * 60

    private init() {
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.clearMemoryCache()
            }
        }
    }

    @MainActor
    func clearMemoryCache() {
        popularCache.removeAll()
        topMoviesCache.removeAll()
        popularTvCache.removeAll()
        topTvCache.removeAll()
        cartoonsCache.removeAll()
        popularAnimeCache.removeAll()
        topAnimeCache.removeAll()
        trendingCache.removeAll()
        listFetchedAt.removeAll()
        episodeCache.removeAll()
        seasonCache.removeAll()
        categoriesCache = nil
        categoriesFetchedAt = nil
        collectionCache.removeAll()
        collectionFetchedAt.removeAll()
        relatedByStudioCache.removeAll()
        movieCollectionCache.removeAll()
        detailsMemory.removeAll()
        detailsFetchedAt.removeAll()
        personMemory.removeAll()
        personFetchedAt.removeAll()
    }

    @MainActor
    func clearAllCaches() {
        inFlightLists.values.forEach { $0.cancel() }
        inFlightLists.removeAll()
        inFlightDetails.values.forEach { $0.cancel() }
        inFlightDetails.removeAll()
        inFlightPersons.values.forEach { $0.cancel() }
        inFlightPersons.removeAll()
        inFlightSeasons.values.forEach { $0.cancel() }
        inFlightSeasons.removeAll()
        inFlightEpisodes.values.forEach { $0.cancel() }
        inFlightEpisodes.removeAll()
        inFlightCollections.values.forEach { $0.cancel() }
        inFlightCollections.removeAll()
        inFlightRelatedByStudio.values.forEach { $0.cancel() }
        inFlightRelatedByStudio.removeAll()
        inFlightMovieCollections.values.forEach { $0.cancel() }
        inFlightMovieCollections.removeAll()
        inFlightCategories?.cancel()
        inFlightCategories = nil
        clearMemoryCache()
        auxDiskCache.clearAll()
        Task {
            await detailsDiskCache.clearAll()
            await listDiskCache.clearAll()
            await personDiskCache.clearAll()
        }
    }

    // MARK: - Generic List SWR Helper

    func loadCachedListFromDiskOnly(key: String) async -> [MediaDto]? {
        guard let snapshot = await listDiskCache.loadSnapshot(key: key), !snapshot.items.isEmpty else {
            return nil
        }
        return snapshot.items
    }

    private func fetchListSWR(
        key: String,
        force: Bool,
        readMemory: @escaping @MainActor () -> [MediaDto]?,
        writeMemory: @escaping @MainActor ([MediaDto]) -> Void,
        networkFetch: @escaping (_ ignoreCache: Bool) async throws -> [MediaDto]
    ) async throws -> [MediaDto] {
        if !force {
            if let cached = readMemory(), !cached.isEmpty {
                let isFresh = listFetchedAt[key].map { Date().timeIntervalSince($0) < listMemoryFreshTTL } ?? false
                if !isFresh && inFlightLists[key] == nil {
                    triggerBackgroundListRefresh(key: key, writeMemory: writeMemory, networkFetch: networkFetch)
                }
                return cached
            }
            if let snapshot = await listDiskCache.loadSnapshot(key: key), !snapshot.items.isEmpty {
                writeMemory(snapshot.items)
                if snapshot.isFresh {
                    listFetchedAt[key] = snapshot.savedAt
                } else if inFlightLists[key] == nil {
                    triggerBackgroundListRefresh(key: key, writeMemory: writeMemory, networkFetch: networkFetch)
                }
                return snapshot.items
            }
        }

        if !force, let existing = inFlightLists[key] {
            return try await existing.value
        }

        let task = Task<[MediaDto], Error> {
            try await networkFetch(force)
        }
        inFlightLists[key] = task

        do {
            let results = try await task.value
            if inFlightLists[key] == task {
                inFlightLists.removeValue(forKey: key)
            }
            if !results.isEmpty {
                writeMemory(results)
                listFetchedAt[key] = Date()
                await listDiskCache.save(results, key: key)
            }
            return results
        } catch {
            if inFlightLists[key] == task {
                inFlightLists.removeValue(forKey: key)
            }
            if let cached = readMemory(), !cached.isEmpty { return cached }
            if let stale = await listDiskCache.loadSnapshot(key: key), !stale.items.isEmpty {
                writeMemory(stale.items)
                return stale.items
            }
            throw error
        }
    }

    private func triggerBackgroundListRefresh(
        key: String,
        writeMemory: @escaping @MainActor ([MediaDto]) -> Void,
        networkFetch: @escaping (_ ignoreCache: Bool) async throws -> [MediaDto]
    ) {
        let task = Task<[MediaDto], Error> {
            try await networkFetch(false)
        }
        inFlightLists[key] = task
        Task { @MainActor [weak self] in
            defer {
                if self?.inFlightLists[key] == task {
                    self?.inFlightLists.removeValue(forKey: key)
                }
            }
            if let results = try? await task.value, !results.isEmpty {
                writeMemory(results)
                self?.listFetchedAt[key] = Date()
                await self?.listDiskCache.save(results, key: key)
                self?.listDidRefresh.send((key: key, items: results))
            }
        }
    }

    // MARK: - Lists

    func getPopularMovies(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "popular_\(page)",
            force: force,
            readMemory: { self.popularCache[page] },
            writeMemory: { self.popularCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getPopularMovies(page: page, ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getTopMovies(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "topMovies_\(page)",
            force: force,
            readMemory: { self.topMoviesCache[page] },
            writeMemory: { self.topMoviesCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getTopMovies(page: page, ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getTopTv(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "topTv_\(page)",
            force: force,
            readMemory: { self.topTvCache[page] },
            writeMemory: { self.topTvCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getTopTv(page: page, ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getPopularTv(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        do {
            let results = try await fetchListSWR(
                key: "tv_popular_\(page)",
                force: force,
                readMemory: { self.popularTvCache[page] },
                writeMemory: { self.popularTvCache[page] = $0 },
                networkFetch: { ignoreCache in
                    let response = try await MoviesApi.shared.getPopularTv(page: page, ignoreCache: ignoreCache)
                    return response.data?.results ?? []
                }
            )
            if !results.isEmpty { return results }
        } catch {
            // Fallback to top TV if popular endpoint is unavailable
        }
        return try await getTopTv(page: page, force: force)
    }

    func getCartoons(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "cartoons_\(page)",
            force: force,
            readMemory: { self.cartoonsCache[page] },
            writeMemory: { self.cartoonsCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getCartoons(page: page, ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getPopularAnime(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "anime_popular_\(page)",
            force: force,
            readMemory: { self.popularAnimeCache[page] },
            writeMemory: { self.popularAnimeCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getAnime(page: page, order: "popular", ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getTopAnime(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "anime_top_\(page)",
            force: force,
            readMemory: { self.topAnimeCache[page] },
            writeMemory: { self.topAnimeCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getAnime(page: page, order: "top", ignoreCache: ignoreCache)
                return response.data?.results ?? []
            }
        )
    }

    func getTrending(page: Int = 1, force: Bool = false) async throws -> [MediaDto] {
        try await fetchListSWR(
            key: "trending_\(page)",
            force: force,
            readMemory: { self.trendingCache[page] },
            writeMemory: { self.trendingCache[page] = $0 },
            networkFetch: { ignoreCache in
                let response = try await MoviesApi.shared.getTrending(page: page, ignoreCache: ignoreCache)
                return response.data?.allItems ?? response.data?.results ?? []
            }
        )
    }

    // MARK: - Details (two-level SWR: memory → disk → coalesced network)

    func canonicalDetailsKey(id: String, type: String? = nil) -> String {
        MoviesRepositoryCacheKeyPolicy.detailsKey(id: id, type: type)
    }

    func isDetailsFresh(id: String, type: String? = nil) -> Bool {
        let cacheKey = canonicalDetailsKey(id: id, type: type)
        return detailsFetchedAt[cacheKey].map { Date().timeIntervalSince($0) < detailsMemoryFreshTTL } ?? false
    }

    func getCachedDetails(id: String, type: String? = nil) -> MediaDetailsDto? {
        let inferredType = type ?? (id.hasPrefix("tv_") ? "tv" : (id.hasPrefix("movie_") ? "movie" : nil))
        let cacheKey = canonicalDetailsKey(id: id, type: inferredType)
        if let hit = detailsMemory[cacheKey], hasMatchingKPDetails(hit, requestID: id) { return hit }
        if cacheKey != id, let hit = detailsMemory[id],
           (inferredType == nil || hit.type == inferredType), hasMatchingKPDetails(hit, requestID: id) { return hit }
        return nil
    }

    private func hasMatchingKPDetails(_ details: MediaDetailsDto, requestID: String) -> Bool {
        CatalogKPIdentityPolicy.acceptsDetails(requestID: requestID, detailID: details.id,
                                              externalKP: details.externalIds?.kp, idsKP: details.ids?.kp)
    }

    func getDetails(id: String, type: String? = nil, force: Bool = false) async throws -> MediaDetailsDto? {
        let inferredType = type ?? (id.hasPrefix("tv_") ? "tv" : (id.hasPrefix("movie_") ? "movie" : nil))
        let cacheKey = canonicalDetailsKey(id: id, type: inferredType)

        if !force {
            // 1. Memory hit (with lazy SWR refresh if stale)
            if let hit = getCachedDetails(id: id, type: inferredType) {
                let isFresh = detailsFetchedAt[cacheKey].map { Date().timeIntervalSince($0) < detailsMemoryFreshTTL } ?? false
                if !isFresh && inFlightDetails[cacheKey] == nil {
                    triggerBackgroundDetailsRefresh(id: id, inferredType: inferredType, cacheKey: cacheKey)
                }
                return hit
            }

            // 2. Disk hit (even stale -> instant UI + background revalidation)
            if let snapshot = await detailsDiskCache.loadSnapshot(id: cacheKey),
               hasMatchingKPDetails(snapshot.details, requestID: id) {
                detailsMemory[cacheKey] = snapshot.details
                if snapshot.isFresh {
                    detailsFetchedAt[cacheKey] = snapshot.savedAt
                } else if inFlightDetails[cacheKey] == nil {
                    triggerBackgroundDetailsRefresh(id: id, inferredType: inferredType, cacheKey: cacheKey)
                }
                return snapshot.details
            }
            if cacheKey != id,
               let snapshot = await detailsDiskCache.loadSnapshot(id: id),
               (inferredType == nil || snapshot.details.type == inferredType),
               hasMatchingKPDetails(snapshot.details, requestID: id) {
                detailsMemory[cacheKey] = snapshot.details
                if snapshot.isFresh {
                    detailsFetchedAt[cacheKey] = snapshot.savedAt
                } else if inFlightDetails[cacheKey] == nil {
                    triggerBackgroundDetailsRefresh(id: id, inferredType: inferredType, cacheKey: cacheKey)
                }
                return snapshot.details
            }

            if let existing = inFlightDetails[cacheKey] {
                return try await existing.value
            }
        }

        // 3. Network (coalesced)
        let task = Task<MediaDetailsDto?, Error> {
            let response = try await MoviesApi.shared.getDetails(id: id, type: inferredType, ignoreCache: force)
            if let details = response.data, !self.hasMatchingKPDetails(details, requestID: id) {
                throw CatalogSearchError.invalidResponse
            }
            return response.data
        }
        inFlightDetails[cacheKey] = task

        do {
            let details = try await task.value
            if inFlightDetails[cacheKey] == task {
                inFlightDetails.removeValue(forKey: cacheKey)
            }
            if let details {
                detailsMemory[cacheKey] = details
                detailsFetchedAt[cacheKey] = Date()
                await detailsDiskCache.save(details, id: cacheKey)
            }
            return details
        } catch {
            if inFlightDetails[cacheKey] == task {
                inFlightDetails.removeValue(forKey: cacheKey)
            }
            if let cached = getCachedDetails(id: id, type: inferredType) { return cached }
            if let stale = await detailsDiskCache.loadSnapshot(id: cacheKey)?.details,
               hasMatchingKPDetails(stale, requestID: id) {
                detailsMemory[cacheKey] = stale
                return stale
            }
            throw error
        }
    }

    private func triggerBackgroundDetailsRefresh(id: String, inferredType: String?, cacheKey: String) {
        let task = Task<MediaDetailsDto?, Error> {
            let response = try await MoviesApi.shared.getDetails(id: id, type: inferredType)
            if let details = response.data, !self.hasMatchingKPDetails(details, requestID: id) {
                throw CatalogSearchError.invalidResponse
            }
            return response.data
        }
        inFlightDetails[cacheKey] = task
        Task { @MainActor [weak self] in
            defer {
                if self?.inFlightDetails[cacheKey] == task {
                    self?.inFlightDetails.removeValue(forKey: cacheKey)
                }
            }
            if let details = try? await task.value {
                self?.detailsMemory[cacheKey] = details
                self?.detailsFetchedAt[cacheKey] = Date()
                await self?.detailsDiskCache.save(details, id: cacheKey)
                self?.detailsDidRefresh.send((cacheKey: cacheKey, details: details))
            }
        }
    }

    // MARK: - Seasons & Episodes

    func getSeason(id: String, season: Int) async throws -> TvSeasonDto? {
        let cacheKey = "\(id)-\(season)"
        if let cached = seasonCache[cacheKey] { return cached }
        if let existing = inFlightSeasons[cacheKey] { return try await existing.value }
        let task = Task<TvSeasonDto?, Error> {
            let response = try await MoviesApi.shared.getSeason(id: id, season: season)
            return response.data
        }
        inFlightSeasons[cacheKey] = task
        defer { inFlightSeasons.removeValue(forKey: cacheKey) }
        let data = try await task.value
        if let data { seasonCache[cacheKey] = data }
        return data
    }

    func getEpisodeDetails(id: String, season: Int, episode: Int) async throws -> TvEpisodeDetailsDto? {
        let cacheKey = "\(id)-\(season)-\(episode)"
        if let cached = episodeCache[cacheKey] { return cached }
        if let existing = inFlightEpisodes[cacheKey] { return try await existing.value }
        let task = Task<TvEpisodeDetailsDto?, Error> {
            let response = try await MoviesApi.shared.getEpisodeDetails(id: id, season: season, episode: episode)
            return response.data
        }
        inFlightEpisodes[cacheKey] = task
        defer { inFlightEpisodes.removeValue(forKey: cacheKey) }
        let data = try await task.value
        if let data { episodeCache[cacheKey] = data }
        return data
    }

    // MARK: - Person Details

    func isPersonFresh(id: Int) -> Bool {
        personFetchedAt[id].map { Date().timeIntervalSince($0) < personMemoryFreshTTL } ?? false
    }

    func getCachedPersonDetails(id: Int) -> PersonDetailsDto? {
        personMemory[id]
    }

    func getPersonDetails(id: Int, force: Bool = false) async throws -> PersonDetailsDto? {
        if !force {
            if let hit = personMemory[id] {
                let isFresh = personFetchedAt[id].map { Date().timeIntervalSince($0) < personMemoryFreshTTL } ?? false
                if !isFresh && inFlightPersons[id] == nil {
                    triggerBackgroundPersonRefresh(id: id)
                }
                return hit
            }
            if let snapshot = await personDiskCache.loadSnapshot(id: id) {
                personMemory[id] = snapshot.details
                if snapshot.isFresh {
                    personFetchedAt[id] = snapshot.savedAt
                } else if inFlightPersons[id] == nil {
                    triggerBackgroundPersonRefresh(id: id)
                }
                return snapshot.details
            }
            if let existing = inFlightPersons[id] {
                return try await existing.value
            }
        }

        let task = Task<PersonDetailsDto?, Error> {
            let response = try await MoviesApi.shared.getPersonDetails(id: id, ignoreCache: force)
            return response.data
        }
        inFlightPersons[id] = task

        do {
            let details = try await task.value
            if inFlightPersons[id] == task {
                inFlightPersons.removeValue(forKey: id)
            }
            if let details {
                personMemory[id] = details
                personFetchedAt[id] = Date()
                await personDiskCache.save(details, id: id)
            }
            return details
        } catch {
            if inFlightPersons[id] == task {
                inFlightPersons.removeValue(forKey: id)
            }
            if let cached = personMemory[id] { return cached }
            if let stale = await personDiskCache.loadSnapshot(id: id)?.details {
                personMemory[id] = stale
                return stale
            }
            throw error
        }
    }

    private func triggerBackgroundPersonRefresh(id: Int) {
        let task = Task<PersonDetailsDto?, Error> {
            let response = try await MoviesApi.shared.getPersonDetails(id: id)
            return response.data
        }
        inFlightPersons[id] = task
        Task { @MainActor [weak self] in
            defer {
                if self?.inFlightPersons[id] == task {
                    self?.inFlightPersons.removeValue(forKey: id)
                }
            }
            if let details = try? await task.value {
                self?.personMemory[id] = details
                self?.personFetchedAt[id] = Date()
                await self?.personDiskCache.save(details, id: id)
                self?.personDidRefresh.send((id: id, details: details))
            }
        }
    }

    // MARK: - Search

    func searchMovies(query: String, page: Int = 1) async throws -> [MediaDto] {
        let response = try await searchMoviesResponse(query: query, page: page)
        return CatalogSearchPolicy.merge([], response.allItems, order: nil)
    }

    /// The versioned server owns filtering and correction. Legacy responses
    /// without a contract marker retain their conservative metadata validation.
    func searchMoviesResponse(query: String, page: Int = 1, filters: SearchFilters = SearchFilters(), cursor: String? = nil) async throws -> MediaResponse {
        let query = CatalogSearchQuery.text(query)
        let filters = filters.normalized
        if !query.isEmpty, filters.studio != nil { throw CatalogSearchError.studioWithTitle }
        let response = try await MoviesApi.shared.searchMovies(query: query, page: page, filters: filters, cursor: cursor)
        guard response.success != false, response.status != "error", let data = response.data,
              data.results != nil || data.items != nil else { throw CatalogSearchError.invalidResponse }
        try Task.checkCancellation()
        if data.meta?.contractVersion != nil {
            AppDiagnostics.shared.log("[CatalogSearch] repository versioned=true received=\(data.allItems.count) retained=\(data.allItems.count)")
            return data
        }
        var legacyData = data
        if query.isEmpty, let studio = filters.studio {
            // During the rollout the old server only understands collection scopes.
            // A missing contract marker, not an empty result, selects this adapter.
            let collection = try await MoviesApi.shared.getCollection(id: studio, page: page)
            guard collection.success != false, collection.status != "error", let value = collection.data,
                  value.results != nil || value.items != nil else { throw CatalogSearchError.invalidResponse }
            legacyData = value
        }
        let items = legacyData.allItems.filter { CatalogSearchPolicy.matches($0, filters: filters, serverFiltered: query.isEmpty && filters.studio == nil) }
        AppDiagnostics.shared.log("[CatalogSearch] repository versioned=false received=\(legacyData.allItems.count) retained=\(items.count)")
        return MediaResponse(page: legacyData.page ?? page,
                             results: CatalogSearchPolicy.merge([], items, order: filters.order),
                             pages: legacyData.effectiveTotalPages)
    }

    // MARK: - Categories, Studios & Collections

    func getCategories(force: Bool = false) async -> [CategorySectionDto] {
        if !force {
            if let cached = categoriesCache, !cached.isEmpty {
                let isFresh = categoriesFetchedAt.map { Date().timeIntervalSince($0) < categoriesFreshTTL } ?? false
                if !isFresh && inFlightCategories == nil {
                    let bgTask = Task<[CategorySectionDto], Never> { await self.fetchCategoriesFromNetwork(ignoreCache: false) }
                    inFlightCategories = bgTask
                    Task { @MainActor [weak self] in
                        let sections = await bgTask.value
                        if self?.inFlightCategories == bgTask {
                            self?.inFlightCategories = nil
                        }
                        if !sections.isEmpty {
                            self?.categoriesCache = sections
                            self?.categoriesFetchedAt = Date()
                            self?.auxDiskCache.save(sections, key: "categories_v2")
                        }
                    }
                }
                return cached
            }
            if let snapshot = await auxDiskCache.load([CategorySectionDto].self, key: "categories_v2", freshTTL: categoriesFreshTTL),
               !snapshot.value.isEmpty {
                categoriesCache = snapshot.value
                if snapshot.isFresh { categoriesFetchedAt = snapshot.savedAt }
                return snapshot.value
            }
            if let existing = inFlightCategories {
                return await existing.value
            }
        }

        let task = Task<[CategorySectionDto], Never> { await self.fetchCategoriesFromNetwork(ignoreCache: force) }
        inFlightCategories = task
        let sections = await task.value
        if inFlightCategories == task {
            inFlightCategories = nil
        }
        if !sections.isEmpty {
            categoriesCache = sections
            categoriesFetchedAt = Date()
            auxDiskCache.save(sections, key: "categories_v2")
            return sections
        }
        if let cached = categoriesCache, !cached.isEmpty { return cached }
        return Self.fallbackCategories()
    }

    private func fetchCategoriesFromNetwork(ignoreCache: Bool = false) async -> [CategorySectionDto] {
        do {
            let response = try await MoviesApi.shared.getCategories(ignoreCache: ignoreCache)
            if let sections = response.data, !sections.isEmpty {
                return sections
            }
        } catch {
            // Graceful fallback
        }
        return []
    }

    private static func fallbackCategories() -> [CategorySectionDto] {
        [
            CategorySectionDto(
                section: "Studios",
                items: StudioBrand.all.filter { !$0.isNetwork }.map {
                    CategoryItemDto(id: $0.id, name: $0.name, slug: $0.slug, type: "movie", backdrop: nil, tmdbId: $0.tmdbId)
                }
            ),
            CategorySectionDto(
                section: "Networks",
                items: StudioBrand.all.filter { $0.isNetwork }.map {
                    CategoryItemDto(id: $0.id, name: $0.name, slug: $0.slug, type: "tv", backdrop: nil, tmdbId: $0.tmdbId)
                }
            )
        ]
    }

    func getCachedCollection(id: String, page: Int = 1) -> (items: [MediaDto], totalPages: Int)? {
        let key = "collection_v2_\(id)_\(page)"
        if let cached = collectionCache[key] {
            return (cached.items, cached.totalPages)
        }
        if let snapshot = auxDiskCache.loadSync(CollectionCachePayload.self, key: key, freshTTL: collectionFreshTTL),
           !snapshot.value.items.isEmpty {
            collectionCache[key] = snapshot.value
            if snapshot.isFresh { collectionFetchedAt[key] = snapshot.savedAt }
            return (snapshot.value.items, snapshot.value.totalPages)
        }
        return nil
    }

    func getCollection(id: String, page: Int = 1, force: Bool = false) async throws -> (items: [MediaDto], totalPages: Int) {
        let key = "collection_v2_\(id)_\(page)"
        if !force {
            if let cached = collectionCache[key], !cached.items.isEmpty {
                let isFresh = collectionFetchedAt[key].map { Date().timeIntervalSince($0) < collectionFreshTTL } ?? false
                if !isFresh && inFlightCollections[key] == nil {
                    triggerBackgroundCollectionRefresh(id: id, page: page, key: key)
                }
                return (cached.items, cached.totalPages)
            }
            if let snapshot = await auxDiskCache.load(CollectionCachePayload.self, key: key, freshTTL: collectionFreshTTL),
               !snapshot.value.items.isEmpty {
                collectionCache[key] = snapshot.value
                if snapshot.isFresh {
                    collectionFetchedAt[key] = snapshot.savedAt
                } else if inFlightCollections[key] == nil {
                    triggerBackgroundCollectionRefresh(id: id, page: page, key: key)
                }
                return (snapshot.value.items, snapshot.value.totalPages)
            }
            if let existing = inFlightCollections[key] {
                let payload = try await existing.value
                return (payload.items, payload.totalPages)
            }
        }

        let task = Task<CollectionCachePayload, Error> {
            try await self.fetchCollectionFromNetwork(id: id, page: page, ignoreCache: force)
        }
        inFlightCollections[key] = task

        do {
            let payload = try await task.value
            if inFlightCollections[key] == task {
                inFlightCollections.removeValue(forKey: key)
            }
            if !payload.items.isEmpty {
                collectionCache[key] = payload
                collectionFetchedAt[key] = Date()
                auxDiskCache.save(payload, key: key)
            }
            return (payload.items, payload.totalPages)
        } catch {
            if inFlightCollections[key] == task {
                inFlightCollections.removeValue(forKey: key)
            }
            if let cached = collectionCache[key], !cached.items.isEmpty {
                return (cached.items, cached.totalPages)
            }
            if let stale = await auxDiskCache.load(CollectionCachePayload.self, key: key, freshTTL: collectionFreshTTL)?.value,
               !stale.items.isEmpty {
                collectionCache[key] = stale
                return (stale.items, stale.totalPages)
            }
            throw error
        }
    }

    private func triggerBackgroundCollectionRefresh(id: String, page: Int, key: String) {
        let task = Task<CollectionCachePayload, Error> {
            try await self.fetchCollectionFromNetwork(id: id, page: page, ignoreCache: false)
        }
        inFlightCollections[key] = task
        Task { @MainActor [weak self] in
            defer {
                if self?.inFlightCollections[key] == task {
                    self?.inFlightCollections.removeValue(forKey: key)
                }
            }
            if let payload = try? await task.value, !payload.items.isEmpty {
                self?.collectionCache[key] = payload
                self?.collectionFetchedAt[key] = Date()
                self?.auxDiskCache.save(payload, key: key)
            }
        }
    }

    private func fetchCollectionFromNetwork(id: String, page: Int, ignoreCache: Bool = false) async throws -> CollectionCachePayload {
        let response = try await MoviesApi.shared.getCollection(id: id, page: page, ignoreCache: ignoreCache)
        guard response.success != false, response.status != "error", let data = response.data,
              data.results != nil || data.items != nil else { throw CatalogSearchError.invalidResponse }
        let items = data.allItems
        let cleaned = items.filter { Self.isQualityStudioItem($0) }
        return CollectionCachePayload(items: cleaned.isEmpty ? items : cleaned, totalPages: data.effectiveTotalPages)
    }

    nonisolated private static func isQualityStudioItem(_ item: MediaDto) -> Bool {
        // 1. Poster check: must have a real poster and not be a placeholder
        let rawPoster = item.posterUrl ?? item.poster_path ?? ""
        if rawPoster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || rawPoster.contains("no-poster") {
            return false
        }
        guard let displayPoster = item.displayPosterUrl,
              !displayPoster.contains("no-poster"),
              !displayPoster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        // 2. Rating check: valid rating (at least 5.0) or recent release
        let effRating = item.effectiveRating
        if effRating > 0 {
            if effRating < 5.0 {
                return false
            }
        } else {
            let currentYear = Calendar.current.component(.year, from: Date())
            let itemYear = item.effectiveYear ?? 0
            if itemYear < currentYear - 1 {
                return false
            }
        }

        // 3. Year check: must have a valid release year (not in distant future or missing)
        let currentYear = Calendar.current.component(.year, from: Date())
        if let year = item.effectiveYear {
            if year < 1930 || year > currentYear + 1 {
                return false
            }
        } else {
            return false
        }

        // 4. Genres check: discard shorts, documentaries, news, specials, talk-shows, ceremonies, etc.
        let junkGenres = [
            "короткометражк", "short",
            "документальн", "documentary",
            "новост", "news",
            "ток-шоу", "talk-show",
            "церемони", "ceremony",
            "концерт", "concert",
            "музык", "music"
        ]
        if let genres = item.genres {
            for g in genres {
                let gName = (g.name ?? "").lowercased()
                let gId = (g.id ?? "").lowercased()
                if junkGenres.contains(where: { gName.contains($0) || gId.contains($0) }) {
                    return false
                }
            }
        }

        // 5. Title & Original Title check: exclude promotional, reaction, behind the scenes, bloopers, etc.
        let title = (item.displayTitle).lowercased()
        let origTitle = (item.originalTitle ?? "").lowercased()
        let combinedTitle = "\(title) \(origTitle)"

        let junkKeywords = [
            "короткометражк", "one-shot", "ван-шот", "короткий метр",
            "фильм о фильме", "making of", "behind the scenes", "за кадром",
            "клип", "music video",
            "реагируют", "reaction", "реакци",
            "coca-cola", "реклам", "commercial",
            "holiday special", "спешл", "специальный выпуск",
            "bloopers", "неудачные дубли", "смешные дубли",
            "тизер", "трейлер", "trailer", "teaser",
            "промо", "promo",
            "интервью", "interview",
            "бонусы", "bonus"
        ]

        if junkKeywords.contains(where: { combinedTitle.contains($0) }) {
            return false
        }

        return true
    }

    func getRelatedByStudio(type: String, id: String, page: Int = 1) async -> RelatedStudioResponse? {
        let key = CatalogKPIdentityPolicy.relatedCacheKey(type: type, id: id, page: page)
        if let cached = relatedByStudioCache[key] { return cached }
        if let snapshot = await auxDiskCache.load(RelatedStudioResponse.self, key: key, freshTTL: relatedFreshTTL) {
            relatedByStudioCache[key] = snapshot.value
            return snapshot.value
        }
        if let existing = inFlightRelatedByStudio[key] {
            return await existing.value
        }
        let task = Task<RelatedStudioResponse?, Never> {
            do {
                let response = try await MoviesApi.shared.getRelatedByStudio(type: type, id: id, page: page)
                return response.data
            } catch {
                return nil
            }
        }
        inFlightRelatedByStudio[key] = task
        let data = await task.value
        inFlightRelatedByStudio.removeValue(forKey: key)
        if let data {
            relatedByStudioCache[key] = data
            auxDiskCache.save(data, key: key)
        }
        return data
    }

    func getMovieCollection(id: String) async -> MovieCollectionDto? {
        let key = CatalogKPIdentityPolicy.collectionCacheKey(id: id)
        if let cached = movieCollectionCache[key] { return cached }
        if let snapshot = await auxDiskCache.load(MovieCollectionDto.self, key: key, freshTTL: movieCollectionFreshTTL) {
            movieCollectionCache[key] = snapshot.value
            return snapshot.value
        }
        if let existing = inFlightMovieCollections[key] {
            return await existing.value
        }
        let task = Task<MovieCollectionDto?, Never> {
            do {
                let response = try await MoviesApi.shared.getMovieCollection(id: id)
                return response.data
            } catch {
                return nil
            }
        }
        inFlightMovieCollections[key] = task
        let data = await task.value
        inFlightMovieCollections.removeValue(forKey: key)
        if let data {
            movieCollectionCache[key] = data
            auxDiskCache.save(data, key: key)
        }
        return data
    }


}

// MARK: - MediaDetailsDiskCache

/// Кэширует MediaDetailsDto на диске (Library/Caches) с TTL 24 часа.
actor MediaDetailsDiskCache {
    private let ttl: TimeInterval = 24 * 60 * 60
    private let maxEntries = 150

    private struct Entry: Codable {
        let savedAt: Date
        let details: MediaDetailsDto
    }

    private let cacheDir: URL?

    init() {
        if let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            // Clean up legacy caches if present
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v3", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v4", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v5", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v6", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v7", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v8", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v9", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.mediadetails.v10", isDirectory: true))
            
            let dir = base.appendingPathComponent("sloosh.mediadetails.v11", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.cacheDir = dir
        } else {
            self.cacheDir = nil
        }
    }

    private func fileURL(for id: String) -> URL? {
        let safe = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cacheDir?.appendingPathComponent("\(safe).json")
    }

    struct Snapshot {
        let details: MediaDetailsDto
        let savedAt: Date
        let isFresh: Bool
    }

    func load(id: String) -> MediaDetailsDto? {
        guard let snap = loadSnapshot(id: id), snap.isFresh else { return nil }
        return snap.details
    }

    func loadSnapshot(id: String) -> Snapshot? {
        guard let url = fileURL(for: id) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let isFresh = Date().timeIntervalSince(entry.savedAt) < ttl
        return Snapshot(details: entry.details, savedAt: entry.savedAt, isFresh: isFresh)
    }

    func save(_ details: MediaDetailsDto, id: String) {
        if let dir = cacheDir, !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let url = fileURL(for: id) else { return }
        let entry = Entry(savedAt: Date(), details: details)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: .atomic)
        pruneIfNeeded()
    }

    private func pruneIfNeeded() {
        guard let dir = cacheDir,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey]
              ),
              files.count > maxEntries else {
            return
        }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for excess in sorted.dropFirst(maxEntries) {
            try? FileManager.default.removeItem(at: excess)
        }
    }

    func clearAll() {
        guard let dir = cacheDir else { return }
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func cleanUpExpired() {
        guard let dir = cacheDir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date()
        for file in files {
            if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate {
                if now.timeIntervalSince(modDate) >= ttl {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }
}

// MARK: - MediaListDiskCache

/// Кэширует списки (popular, top) на диске с TTL 4 часа.
actor MediaListDiskCache {
    private let ttl: TimeInterval = 4 * 60 * 60
    private let maxEntries = 60

    private struct Entry: Codable {
        let savedAt: Date
        let items: [MediaDto]
    }

    private let cacheDir: URL?

    init() {
        if let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            // Clean up legacy caches if present
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.medialist", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.medialist.v3", isDirectory: true))
            try? FileManager.default.removeItem(at: base.appendingPathComponent("sloosh.medialist.v4", isDirectory: true))
            
            let dir = base.appendingPathComponent("sloosh.medialist.v5", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.cacheDir = dir
        } else {
            self.cacheDir = nil
        }
    }

    private func fileURL(for key: String) -> URL? {
        return cacheDir?.appendingPathComponent("\(key).json")
    }

    struct Snapshot {
        let items: [MediaDto]
        let savedAt: Date
        let isFresh: Bool
    }

    func load(key: String) -> [MediaDto]? {
        guard let snap = loadSnapshot(key: key), snap.isFresh else { return nil }
        return snap.items
    }

    func loadSnapshot(key: String) -> Snapshot? {
        guard let url = fileURL(for: key) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let isFresh = Date().timeIntervalSince(entry.savedAt) < ttl
        return Snapshot(items: entry.items, savedAt: entry.savedAt, isFresh: isFresh)
    }

    func save(_ items: [MediaDto], key: String) {
        if let dir = cacheDir, !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let url = fileURL(for: key) else { return }
        let entry = Entry(savedAt: Date(), items: items)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: .atomic)
        pruneIfNeeded()
    }

    private func pruneIfNeeded() {
        guard let dir = cacheDir,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey]
              ),
              files.count > maxEntries else {
            return
        }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for excess in sorted.dropFirst(maxEntries) {
            try? FileManager.default.removeItem(at: excess)
        }
    }

    func clearAll() {
        guard let dir = cacheDir else { return }
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func cleanUpExpired() {
        guard let dir = cacheDir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date()
        for file in files {
            if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate {
                if now.timeIntervalSince(modDate) >= ttl {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }
}

// MARK: - PersonDetailsDiskCache

/// Кэширует PersonDetailsDto на диске (Library/Caches) с TTL 24 часа.
actor PersonDetailsDiskCache {
    private let ttl: TimeInterval = 24 * 60 * 60
    private let maxEntries = 100

    private struct Entry: Codable {
        let savedAt: Date
        let details: PersonDetailsDto
    }

    private let cacheDir: URL?

    init() {
        if let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = base.appendingPathComponent("sloosh.persondetails.v1", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.cacheDir = dir
        } else {
            self.cacheDir = nil
        }
    }

    private func fileURL(for id: Int) -> URL? {
        return cacheDir?.appendingPathComponent("\(id).json")
    }

    struct Snapshot {
        let details: PersonDetailsDto
        let savedAt: Date
        let isFresh: Bool
    }

    func load(id: Int) -> PersonDetailsDto? {
        guard let snap = loadSnapshot(id: id), snap.isFresh else { return nil }
        return snap.details
    }

    func loadSnapshot(id: Int) -> Snapshot? {
        guard let url = fileURL(for: id) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let isFresh = Date().timeIntervalSince(entry.savedAt) < ttl
        return Snapshot(details: entry.details, savedAt: entry.savedAt, isFresh: isFresh)
    }

    func save(_ details: PersonDetailsDto, id: Int) {
        if let dir = cacheDir, !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let url = fileURL(for: id) else { return }
        let entry = Entry(savedAt: Date(), details: details)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: .atomic)
        pruneIfNeeded()
    }

    private func pruneIfNeeded() {
        guard let dir = cacheDir,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey]
              ),
              files.count > maxEntries else {
            return
        }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for excess in sorted.dropFirst(maxEntries) {
            try? FileManager.default.removeItem(at: excess)
        }
    }

    func clearAll() {
        guard let dir = cacheDir else { return }
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func cleanUpExpired() {
        guard let dir = cacheDir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date()
        for file in files {
            if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate {
                if now.timeIntervalSince(modDate) >= ttl {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }
}
