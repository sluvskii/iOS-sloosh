import Foundation
import SwiftData
import Combine

@MainActor
public final class FavoritesRepository: ObservableObject {
    public static let shared = FavoritesRepository()
    
    @Published public private(set) var favorites: [FavoriteDto] = []
    
    private var cancellables = Set<AnyCancellable>()
    private var displayedUserId: String?
    private var syncTasks: [String: Task<Void, Never>] = [:]

    private var journal: FavoriteSyncJournal {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FavoriteIntents-v1", isDirectory: true)
        return FavoriteSyncJournal(directory: directory)
    }
    
    private var context: ModelContext {
        return AppDatabase.shared.container.mainContext
    }

    public var currentUserId: String {
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous else {
            return "guest"
        }
        return user.id
    }

    private init() {
        // Реагируем только на реальную смену учётной записи (а не на тихое обновление idToken)
        AuthRepository.shared.$currentUser
            .map { $0?.isAnonymous == false ? $0?.id : nil }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleUserChanged()
            }
            .store(in: &cancellables)

        NetworkMonitor.shared.$reconnectGeneration
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.pushLocalFavoritesToCloud() }
            }
            .store(in: &cancellables)

        reloadFromDb()
        refreshMissingMetadataIfNeeded()
    }
    
    private var lastSyncedUserId: String?
    private var lastSyncTime: Date = .distantPast
    private var metadataBackfillAttempted: Set<String> = []

    public func handleUserChanged(force: Bool = false) {
        reloadFromDb()
        metadataBackfillAttempted.removeAll()
        
        let user = AuthRepository.shared.currentUser
        
        if AuthRepository.shared.isAuthenticated, let user = user {
            let now = Date()
            if !force && lastSyncedUserId == user.id && now.timeIntervalSince(lastSyncTime) < 30.0 {
                return
            }
            lastSyncedUserId = user.id
            lastSyncTime = now
            CloudSyncService.shared.syncAllData(force: force)
        } else {
            lastSyncedUserId = nil
        }
    }
    
    private func modelsForUser(_ userId: String) throws -> [FavoriteModel] {
        let predicate = #Predicate<FavoriteModel> { $0.userId == userId }
        return try context.fetch(FetchDescriptor<FavoriteModel>(
            predicate: predicate,
            sortBy: [SortDescriptor(\FavoriteModel.addedAt, order: .reverse)]
        ))
    }

    private func dto(_ model: FavoriteModel) -> FavoriteDto {
        let genres = model.genresRaw.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([GenreDto].self, from: $0) }
        return FavoriteDto(
            id: model.userMediaIdTypeKey, mediaId: model.mediaId, type: model.type,
            title: model.title, posterUrl: model.posterUrl, rating: model.rating,
            year: model.year, genres: genres, releaseDate: model.releaseDate
        )
    }

    public func reloadFromDb() {
        let userId = currentUserId
        if displayedUserId != userId {
            displayedUserId = userId
            favorites = []
        }
        guard let models = try? modelsForUser(userId) else { return }
        let local = models.map(dto)
        if AppDatabase.shared.isPersistent, userId != "guest",
           let state = try? journal.load(userId: userId) {
            // Recover an intent saved before a crash/failed SwiftData write.
            favorites = state.overlay(on: local)
        } else {
            favorites = local
        }
    }

    public func getFavorites() -> [FavoriteDto] { favorites }

    public func isFavorite(mediaId: String, mediaType: String) -> Bool {
        guard displayedUserId == currentUserId else { return false }
        return favorites.contains { $0.mediaId == mediaId && $0.type == mediaType }
    }

    private func shouldJournal(_ userId: String) -> Bool {
        AppDatabase.shared.isPersistent && userId != "guest" && currentUserId == userId
    }

    private func canSync(_ userId: String) -> Bool {
        shouldJournal(userId) && AuthRepository.shared.isAuthenticated
    }

    private func persistIntent(_ change: FavoriteSyncChange, userId: String) -> Bool {
        guard shouldJournal(userId) else { return true }
        do {
            var state = try journal.load(userId: userId)
            state.record(change)
            // Persist first, so an interrupted local delete cannot be resurrected on relaunch.
            try journal.save(state, userId: userId)
            CloudSyncService.shared.setFavoriteSyncStatus(userId: userId, pending: true)
            return true
        } catch {
            AppDiagnostics.shared.log("Favorites: unable to persist intent")
            ToastManager.shared.show(title: "Не удалось сохранить изменение в избранном", icon: "exclamationmark.circle")
            return false
        }
    }

    private func scheduleSync(userId: String) {
        guard canSync(userId) else { return }
        Task { await self.syncFavorites(userId: userId) }
    }

    public func addToFavorites(mediaId: String, mediaType: String, title: String?, posterUrl: String?, rating: Double?, year: String? = nil, genres: [GenreDto]? = nil, releaseDate: String? = nil) {
        let userId = currentUserId
        reloadFromDb()
        guard let key = FavoriteSyncKey(mediaId: mediaId, type: mediaType),
              !isFavorite(mediaId: mediaId, mediaType: mediaType) else { return }
        let favorite = FavoriteDto(
            id: "\(userId)_\(mediaId)_\(mediaType)", mediaId: mediaId, type: mediaType,
            title: title, posterUrl: posterUrl, rating: rating, year: year,
            genres: genres, releaseDate: releaseDate
        )
        guard persistIntent(FavoriteSyncChange(key: key, favorite: favorite), userId: userId) else { return }
        let model = FavoriteModel(
            userId: userId, mediaId: mediaId, type: mediaType, title: title,
            posterUrl: posterUrl, rating: rating, year: year,
            genresRaw: try? String(data: JSONEncoder().encode(genres), encoding: .utf8),
            releaseDate: releaseDate
        )
        context.insert(model)
        try? context.save()
        reloadFromDb()
        scheduleSync(userId: userId)
    }

    // Retains the old entry point for callers; only durable intentions may be sent.
    public func pushLocalFavoritesToCloud() async {
        await syncFavorites(userId: currentUserId)
    }

    public func removeFromFavorites(mediaId: String, mediaType: String) {
        let userId = currentUserId
        guard let key = FavoriteSyncKey(mediaId: mediaId, type: mediaType),
              persistIntent(FavoriteSyncChange(key: key, favorite: nil), userId: userId) else { return }
        let compositeKey = "\(userId)_\(mediaId)_\(mediaType)"
        let predicate = #Predicate<FavoriteModel> { $0.userMediaIdTypeKey == compositeKey }
        if let model = try? context.fetch(FetchDescriptor<FavoriteModel>(predicate: predicate)).first {
            context.delete(model)
            try? context.save()
        }
        reloadFromDb()
        scheduleSync(userId: userId)
    }

    // Only one drain/read per account at a time; a new write during an await is
    // retained by its distinct revision and applied in the next bounded pass.
    func syncFavorites(userId: String) async {
        guard canSync(userId) else { return }
        if let active = syncTasks[userId] {
            await active.value
            return
        }
        let task = Task<Void, Never> { @MainActor in
            defer { self.syncTasks[userId] = nil }
            await self.performFavoriteSync(userId: userId)
        }
        syncTasks[userId] = task
        await task.value
    }

    private func performFavoriteSync(userId: String) async {
        guard canSync(userId),
              let url = await CloudSyncService.shared.makeFavoritesURL(userId: userId),
              canSync(userId) else { return }

        do {
            for _ in 0..<4 {
                let result = try await FavoriteSyncTransaction.run(
                    url: url,
                    stillCurrent: { self.canSync(userId) },
                    prepare: { remote in
                        var state = try self.journal.load(userId: userId)
                        if !state.importedLegacyLocal {
                            let local = try self.modelsForUser(userId).map(self.dto)
                            state.protectLegacyLocal(local, remote: remote)
                            try self.journal.save(state, userId: userId)
                            if state.recoveredLocal?.isEmpty == false {
                                ToastManager.shared.show(
                                    title: "Старое локальное избранное сохранено",
                                    subtitle: "Чтобы отправить запись в облако, удалите и добавьте её снова.",
                                    icon: "icloud"
                                )
                            }
                        }
                        return state.pending
                    },
                    request: { request in
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse else { throw FavoriteSyncError.invalidResponse }
                        return (data, http)
                    }
                )
                guard canSync(userId), !Task.isCancelled else { return }
                var state = try journal.load(userId: userId)
                state.acknowledge(result.acknowledged)
                state.observeCanonical(result.favorites)
                // Apply canonical rows plus any newer, not-yet-acknowledged local intent.
                // Keep the journal intact if the local store fails to save.
                try applyFavoriteSnapshot(state.overlay(on: result.favorites), userId: userId)
                try journal.save(state, userId: userId)
                reloadFromDb()
                CloudSyncService.shared.setFavoriteSyncStatus(userId: userId, pending: !state.pending.isEmpty, completed: true)
                if state.pending.isEmpty { return }
            }
        } catch {
            guard canSync(userId) else { return }
            let pending = (try? journal.load(userId: userId).pending.isEmpty) != true
            CloudSyncService.shared.setFavoriteSyncStatus(userId: userId, pending: pending)
            AppDiagnostics.shared.log("Favorites: reconciliation deferred")
        }
    }

    private func applyFavoriteSnapshot(_ snapshot: [FavoriteDto], userId: String) throws {
        guard canSync(userId) else { throw CancellationError() }
        let existing = try modelsForUser(userId)
        var byKey: [FavoriteSyncKey: FavoriteModel] = [:]
        for model in existing {
            if let key = FavoriteSyncKey(mediaId: model.mediaId, type: model.type) { byKey[key] = model }
        }

        let present = Set(snapshot.compactMap(FavoriteSyncKey.init))
        for (key, model) in byKey where !present.contains(key) {
            context.delete(model)
        }
        for favorite in snapshot {
            guard let key = FavoriteSyncKey(favorite) else { throw FavoriteSyncError.invalidSnapshot }
            if let local = byKey[key] {
                if let title = favorite.title { local.title = title }
                if let poster = favorite.posterUrl { local.posterUrl = poster }
                if let rating = favorite.rating { local.rating = rating }
                if let year = favorite.year { local.year = year }
                if let genres = favorite.genres { local.genresRaw = try? String(data: JSONEncoder().encode(genres), encoding: .utf8) }
                if let releaseDate = favorite.releaseDate { local.releaseDate = releaseDate }
            } else {
                let model = FavoriteModel(
                    userId: userId, mediaId: key.mediaId, type: key.type, title: favorite.title,
                    posterUrl: favorite.posterUrl, rating: favorite.rating, year: favorite.year,
                    genresRaw: try? String(data: JSONEncoder().encode(favorite.genres), encoding: .utf8),
                    releaseDate: favorite.releaseDate
                )
                context.insert(model)
                byKey[key] = model
            }
        }
        try context.save()
    }

    private func needsMetadataBackfill(_ favorite: FavoriteDto) -> Bool {
        guard let mediaId = favorite.mediaId, !mediaId.isEmpty else { return false }
        let attemptKey = "\(currentUserId)_\(mediaId)_\(favorite.type ?? "")"
        guard !metadataBackfillAttempted.contains(attemptKey) else { return false }
        // Невышедшие тайтлы законно имеют rating == nil/0: не перезапрашиваем их вечно, если год и жанры уже известны
        return favorite.year == nil || favorite.genres == nil
    }

    public func refreshMissingMetadataIfNeeded() {
        let needsRefresh = favorites.contains { needsMetadataBackfill($0) }

        guard needsRefresh else { return }

        Task {
            await refreshMissingMetadata()
        }
    }

    private func refreshMissingMetadata() async {
        var didChange = false
        let backfillUserId = currentUserId

        for favorite in favorites {
            guard currentUserId == backfillUserId else { return }
            guard let mediaId = favorite.mediaId, !mediaId.isEmpty else { continue }
            guard needsMetadataBackfill(favorite) else { continue }
            let attemptKey = "\(currentUserId)_\(mediaId)_\(favorite.type ?? "")"

            do {
                let inferredType = (favorite.type?.lowercased() == "tv" || favorite.type?.lowercased() == "series") ? "tv" : (favorite.type?.lowercased() == "movie" ? "movie" : nil)
                guard let details = try await MoviesRepository.shared.getDetails(id: mediaId, type: inferredType) else {
                    continue
                }
                guard currentUserId == backfillUserId else { return }
                metadataBackfillAttempted.insert(attemptKey)

                let extractedYear = details.year?.description
                let newTitle = favorite.title ?? details.title ?? details.originalTitle
                let newPosterUrl = favorite.posterUrl ?? details.poster ?? details.backdrop
                let newRating = details.ratings?.kp ?? favorite.rating
                let newYear = extractedYear ?? favorite.year
                let newGenres = details.genres?.compactMap { GenreDto(id: $0.lowercased(), name: $0) } ?? favorite.genres

                let type = favorite.type ?? ""
                let key = "\(backfillUserId)_\(mediaId)_\(type)"
                
                await MainActor.run {
                    let predicate = #Predicate<FavoriteModel> { $0.userMediaIdTypeKey == key }
                    if let model = try? context.fetch(FetchDescriptor<FavoriteModel>(predicate: predicate)).first {
                        model.title = newTitle
                        model.posterUrl = newPosterUrl
                        model.rating = newRating
                        model.year = newYear
                        model.genresRaw = try? String(data: JSONEncoder().encode(newGenres), encoding: .utf8)
                        didChange = true
                    }
                }
            } catch {
                continue
            }
        }

        if didChange && currentUserId == backfillUserId {
            await MainActor.run {
                try? context.save()
                reloadFromDb()
            }
        }
    }
}
