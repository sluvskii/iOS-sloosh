import Foundation
import SwiftData
import Combine

@MainActor
public final class FavoritesRepository: ObservableObject {
    public static let shared = FavoritesRepository()
    
    @Published public private(set) var favorites: [FavoriteDto] = []
    
    private var cancellables = Set<AnyCancellable>()
    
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
    
    public func reloadFromDb() {
        let activeUserId = currentUserId
        let predicate = #Predicate<FavoriteModel> { $0.userId == activeUserId }
        let descriptor = FetchDescriptor<FavoriteModel>(
            predicate: predicate,
            sortBy: [SortDescriptor(\FavoriteModel.addedAt, order: .reverse)]
        )
        
        let models = (try? context.fetch(descriptor)) ?? []
        
        self.favorites = models.map { model in
            var genres: [GenreDto]? = nil
            if let raw = model.genresRaw, let data = raw.data(using: .utf8) {
                genres = try? JSONDecoder().decode([GenreDto].self, from: data)
            }
            return FavoriteDto(
                id: model.userMediaIdTypeKey,
                mediaId: model.mediaId,
                type: model.type,
                title: model.title,
                posterUrl: model.posterUrl,
                rating: model.rating,
                year: model.year,
                genres: genres,
                releaseDate: model.releaseDate
            )
        }
    }
    
    public func getFavorites() -> [FavoriteDto] {
        return favorites
    }
    
    public func isFavorite(mediaId: String, mediaType: String) -> Bool {
        return favorites.contains { $0.mediaId == mediaId && $0.type == mediaType }
    }
    
    public func addToFavorites(mediaId: String, mediaType: String, title: String?, posterUrl: String?, rating: Double?, year: String? = nil, genres: [GenreDto]? = nil, releaseDate: String? = nil) {
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)_\(mediaType)"
        recentlyDeletedKeys.remove(compositeKey)
        if !isFavorite(mediaId: mediaId, mediaType: mediaType) {
            let genresRaw = try? String(data: JSONEncoder().encode(genres), encoding: .utf8)
            let model = FavoriteModel(
                userId: activeUserId,
                mediaId: mediaId,
                type: mediaType,
                title: title,
                posterUrl: posterUrl,
                rating: rating,
                year: year,
                genresRaw: genresRaw,
                releaseDate: releaseDate
            )
            context.insert(model)
            try? context.save()
            reloadFromDb()
            
            // Если вошёл в аккаунт — пушим изменения в облако Firebase
            if AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser {
                let currentFavs = self.favorites
                Task {
                    await CloudSyncService.shared.pushRemoteFavorites(currentFavs, userId: user.id, idToken: user.idToken)
                }
            }
        }
    }
    
    private var recentlyDeletedKeys = Set<String>()

    public func pushLocalFavoritesToCloud() async {
        guard AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser else { return }
        let currentFavs = self.favorites
        await CloudSyncService.shared.pushRemoteFavorites(currentFavs, userId: user.id, idToken: user.idToken)
    }

    public func removeFromFavorites(mediaId: String, mediaType: String) {
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)_\(mediaType)"
        recentlyDeletedKeys.insert(compositeKey)
        let predicate = #Predicate<FavoriteModel> { $0.userMediaIdTypeKey == compositeKey }
        if let model = try? context.fetch(FetchDescriptor<FavoriteModel>(predicate: predicate)).first {
            context.delete(model)
            try? context.save()
            reloadFromDb()
            
            // Если вошёл в аккаунт — пушим изменения в облако Firebase
            if AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser {
                let currentFavs = self.favorites
                Task {
                    await CloudSyncService.shared.pushRemoteFavorites(currentFavs, userId: user.id, idToken: user.idToken)
                }
            }
        }
    }

    public func syncRemoteFavoritesToLocal(_ remoteFavorites: [FavoriteDto], userId: String) async {
        guard !userId.isEmpty else { return }
        let predicate = #Predicate<FavoriteModel> { $0.userId == userId }
        let existing = (try? context.fetch(FetchDescriptor<FavoriteModel>(predicate: predicate))) ?? []
        var existingByTypedKey: [String: FavoriteModel] = [:]
        for model in existing {
            existingByTypedKey["\(model.type)_\(model.mediaId)"] = model
        }

        let remoteTypedKeys = Set(remoteFavorites.compactMap { dto -> String? in
            guard let mid = dto.mediaId, !mid.isEmpty, let type = dto.type, !type.isEmpty else { return nil }
            return "\(type)_\(mid)"
        })
        var hasLocalOnlyOrDeletedItems = false
        let lastSync = CloudSyncService.shared.lastSyncDate ?? .distantPast

        // 1. Проверяем локальные элементы, которых нет в облаке
        for model in existing {
            let compositeKey = "\(userId)_\(model.mediaId)_\(model.type)"
            let typedKey = "\(model.type)_\(model.mediaId)"
            if recentlyDeletedKeys.contains(compositeKey) {
                // Пользователь явно удалил этот элемент локально
                context.delete(model)
                hasLocalOnlyOrDeletedItems = true
            } else if !remoteTypedKeys.contains(typedKey) {
                // Если элемент добавлен локально после последней синхронизации (или за последние 24ч) — сохраняем (офлайн-добавление)
                if model.addedAt >= lastSync || Date().timeIntervalSince(model.addedAt) < 86400 {
                    hasLocalOnlyOrDeletedItems = true
                } else {
                    // Старый элемент, удалённый на другом девайсе
                    context.delete(model)
                }
            }
        }

        // 2. Вставляем или обновляем элементы из облака
        for dto in remoteFavorites {
            let mediaId = dto.mediaId ?? ""
            let type = dto.type ?? ""
            guard !mediaId.isEmpty, !type.isEmpty else { continue }

            let compositeKey = "\(userId)_\(mediaId)_\(type)"
            let typedKey = "\(type)_\(mediaId)"
            // Если фильм был явно удалён на этом девайсе во время сессии, не воскрешаем его из облака
            if recentlyDeletedKeys.contains(compositeKey) {
                hasLocalOnlyOrDeletedItems = true
                continue
            }

            if let local = existingByTypedKey[typedKey] {
                if let t = dto.title { local.title = t }
                if let p = dto.posterUrl { local.posterUrl = p }
                if let r = dto.rating { local.rating = r }
                if let y = dto.year { local.year = y }
                if let rd = dto.releaseDate { local.releaseDate = rd }
            } else {
                let genresRaw = try? String(data: JSONEncoder().encode(dto.genres), encoding: .utf8)
                let model = FavoriteModel(
                    userId: userId,
                    mediaId: mediaId,
                    type: type,
                    title: dto.title,
                    posterUrl: dto.posterUrl,
                    rating: dto.rating,
                    year: dto.year,
                    genresRaw: genresRaw,
                    releaseDate: dto.releaseDate
                )
                context.insert(model)
            }
        }

        try? context.save()
        reloadFromDb()

        // 3. Smart Merge: если были локальные офлайн-добавления или свежие удаления, пушим объединённый результат в облако
        if hasLocalOnlyOrDeletedItems, let user = AuthRepository.shared.currentUser, user.id == userId {
            let currentFavs = self.favorites
            Task {
                await CloudSyncService.shared.pushRemoteFavorites(currentFavs, userId: userId, idToken: user.idToken)
            }
        }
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

        for favorite in favorites {
            guard let mediaId = favorite.mediaId, !mediaId.isEmpty else { continue }
            guard needsMetadataBackfill(favorite) else { continue }
            let attemptKey = "\(currentUserId)_\(mediaId)_\(favorite.type ?? "")"

            do {
                let inferredType = (favorite.type?.lowercased() == "tv" || favorite.type?.lowercased() == "series") ? "tv" : (favorite.type?.lowercased() == "movie" ? "movie" : nil)
                guard let details = try await MoviesRepository.shared.getDetails(id: mediaId, type: inferredType) else {
                    continue
                }
                metadataBackfillAttempted.insert(attemptKey)

                let extractedYear = details.year?.description
                let newTitle = favorite.title ?? details.title ?? details.originalTitle
                let newPosterUrl = favorite.posterUrl ?? details.poster ?? details.backdrop
                let newRating = details.ratings?.kp ?? favorite.rating
                let newYear = extractedYear ?? favorite.year
                let newGenres = details.genres?.compactMap { GenreDto(id: $0.lowercased(), name: $0) } ?? favorite.genres

                let type = favorite.type ?? ""
                let activeUserId = currentUserId
                let key = "\(activeUserId)_\(mediaId)_\(type)"
                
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

        if didChange {
            await MainActor.run {
                try? context.save()
                reloadFromDb()
            }
        }
    }
}
