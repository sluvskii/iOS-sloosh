import Foundation
import SwiftUI

/// Соц-слой тир-листов. Паттерны взяты у MediaCommentsRepository (REST-обёртка RTDB,
/// in-flight дедуп, disk-prime, оптимистичные лайки) и ClipsRepository
/// (guard-счётчики против «воскрешения» удалённых узлов, дедуп просмотров, ранжинг).
@MainActor
final class TierListsRepository: ObservableObject {
    static let shared = TierListsRepository()

    /// Недавно опубликованные публичные списки (последние 100 по createdAtMs).
    @Published private(set) var publicLists: [TierList] = []
    /// Редакторские шаблоны из tier_templates.
    @Published private(set) var templates: [TierTemplate] = []
    /// Кэшированные списки авторов по authorId (мгновенный SWR для «Моих тир-листов» и профилей).
    @Published private(set) var authorListsById: [String: [TierList]] = [:]

    private let session: URLSession
    private let defaults: UserDefaults
    private let diskCache: SlooshDiskCache
    private let databaseBaseURL = "https://sloosh-77434-default-rtdb.firebaseio.com"
    private var accountId: String? { AuthRepository.shared.currentUser?.id }
    private var likedDefaultsKey: String { "sloosh_liked_tier_lists_v2_\(accountId ?? "guest")" }
    private var viewedDefaultsKey: String { "sloosh_viewed_tier_lists_v2_\(accountId ?? "guest")" }
    private let feedCacheKey = "sloosh_tier_lists_cache_v1"
    private let publicFeedFreshTTL: TimeInterval = 60
    private let authorListsFreshTTL: TimeInterval = 90
    private let templatesFreshTTL: TimeInterval = 120
    private let singleListFreshTTL: TimeInterval = 45
    @Published private(set) var lastError: String?

    private var inFlightLists: Task<[TierList], Never>?
    private var inFlightListsForced = false
    private var publicFeedGeneration = 0
    private var inFlightTemplates: Task<[TierTemplate], Never>?
    private var inFlightAuthorLists: [String: Task<[TierList], Never>] = [:]
    private var authorListGenerations: [String: Int] = [:]
    private var inFlightSingleList: [String: Task<TierList?, Never>] = [:]
    private var lastFetchDate: Date?
    private var templatesFetchedAt: Date?
    private var authorListsFetchedAt: [String: Date] = [:]
    private var singleListCache: [String: TierList] = [:]
    private var singleListFetchedAt: [String: Date] = [:]
    private var templatesGeneration = 0
    private var isWritingTemplate = false
    @Published private(set) var templatesError: String?
    private var likedIds: Set<String> {
        get { Set(defaults.stringArray(forKey: likedDefaultsKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: likedDefaultsKey) }
    }
    private var viewedIds: Set<String> {
        get { Set(defaults.stringArray(forKey: viewedDefaultsKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: viewedDefaultsKey) }
    }
    private var socialWrites: Set<String> = []

    init(session: URLSession = .shared, defaults: UserDefaults = .standard, diskCache: SlooshDiskCache? = nil) {
        self.session = session
        self.defaults = defaults
        if let diskCache {
            self.diskCache = diskCache
        } else if defaults === UserDefaults.standard {
            self.diskCache = SlooshDiskCache(namespace: "sloosh.tierlists", maxEntries: 60)
        } else {
            self.diskCache = SlooshDiskCache(
                namespace: "sloosh.tierlists.isolated.\(UUID().uuidString)",
                maxEntries: 30,
                baseDirectory: FileManager.default.temporaryDirectory
            )
        }

        if let snapshot = self.diskCache.migrateFromUserDefaultsIfNeeded(
            [TierList].self,
            key: "public_feed",
            defaultsKey: feedCacheKey,
            freshTTL: publicFeedFreshTTL,
            defaults: defaults
        ) {
            publicLists = snapshot.value
            if snapshot.isFresh {
                lastFetchDate = snapshot.savedAt
            }
        }

        if let tplSnapshot = self.diskCache.loadSync([TierTemplate].self, key: "templates", freshTTL: templatesFreshTTL) {
            templates = Self.sortedTemplates(tplSnapshot.value)
            if tplSnapshot.isFresh {
                templatesFetchedAt = tplSnapshot.savedAt
            }
        }

        if let uid = AuthRepository.shared.currentUser?.id, !uid.isEmpty {
            _ = cachedLists(forAuthorId: uid)
        }
    }

    // MARK: - Кэш и SWR-хелперы

    /// Синхронно возвращает закэшированные списки автора (память → диск → совпадения в публичной ленте).
    func cachedLists(forAuthorId authorId: String) -> [TierList] {
        guard !authorId.isEmpty else { return [] }
        if let inMemory = authorListsById[authorId] {
            return inMemory
        }
        if let snapshot = diskCache.loadSync([TierList].self, key: authorCacheKey(authorId), freshTTL: authorListsFreshTTL) {
            authorListsById[authorId] = snapshot.value
            if snapshot.isFresh {
                authorListsFetchedAt[authorId] = snapshot.savedAt
            }
            for item in snapshot.value {
                singleListCache[item.id] = item
            }
            return snapshot.value
        }
        return publicLists
            .filter { $0.authorId == authorId }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    /// Синхронный поиск тир-листа в локальном кэше (память → публичная лента → кэши авторов → диск).
    func cachedList(id: String) -> TierList? {
        guard !id.isEmpty else { return nil }
        if let item = singleListCache[id] { return item }
        if let item = publicLists.first(where: { $0.id == id }) { return item }
        for lists in authorListsById.values {
            if let item = lists.first(where: { $0.id == id }) { return item }
        }
        if let snapshot = diskCache.loadSync(TierList.self, key: singleListCacheKey(id), freshTTL: singleListFreshTTL) {
            singleListCache[id] = snapshot.value
            if snapshot.isFresh {
                singleListFetchedAt[id] = snapshot.savedAt
            }
            return snapshot.value
        }
        return nil
    }

    func clearMemoryCache() {
        publicFeedGeneration += 1
        templatesGeneration += 1
        inFlightLists?.cancel()
        inFlightLists = nil
        inFlightListsForced = false
        inFlightTemplates?.cancel()
        inFlightTemplates = nil
        inFlightAuthorLists.values.forEach { $0.cancel() }
        inFlightAuthorLists.removeAll()
        authorListGenerations.removeAll()
        inFlightSingleList.values.forEach { $0.cancel() }
        inFlightSingleList.removeAll()
        publicLists = []
        templates = []
        authorListsById = [:]
        singleListCache = [:]
        lastFetchDate = nil
        templatesFetchedAt = nil
        authorListsFetchedAt = [:]
        singleListFetchedAt = [:]
        lastError = nil
        templatesError = nil
        diskCache.clearAll()
        defaults.removeObject(forKey: feedCacheKey)
    }

    func resetSessionForAccountChange() {
        inFlightAuthorLists.values.forEach { $0.cancel() }
        inFlightAuthorLists.removeAll()
        authorListGenerations.removeAll()
        inFlightSingleList.values.forEach { $0.cancel() }
        inFlightSingleList.removeAll()
        authorListsById = [:]
        authorListsFetchedAt = [:]
        singleListCache = [:]
        singleListFetchedAt = [:]
        socialWrites.removeAll()
        lastError = nil
        templatesError = nil
        lastFetchDate = nil
        templatesFetchedAt = nil
    }

    private func authorCacheKey(_ authorId: String) -> String { "author_\(authorId)" }
    private func singleListCacheKey(_ id: String) -> String { "list_\(id)" }

    private func upsertCachedList(_ list: TierList, insertIntoPublicFeed: Bool) {
        singleListCache[list.id] = list
        singleListFetchedAt[list.id] = Date()
        diskCache.save(list, key: singleListCacheKey(list.id))

        if let index = publicLists.firstIndex(where: { $0.id == list.id }) {
            publicLists[index] = list
            persistFeed()
        } else if insertIntoPublicFeed {
            publicLists.insert(list, at: 0)
            persistFeed()
        }

        if !list.authorId.isEmpty {
            var current = authorListsById[list.authorId]
                ?? diskCache.loadSync([TierList].self, key: authorCacheKey(list.authorId), freshTTL: authorListsFreshTTL)?.value
                ?? []
            current.removeAll { $0.id == list.id }
            current.insert(list, at: 0)
            current.sort { $0.updatedAtMs > $1.updatedAtMs }
            authorListsById[list.authorId] = current
            diskCache.save(current, key: authorCacheKey(list.authorId))
        }
    }

    private func removeCachedList(id: String) {
        singleListCache.removeValue(forKey: id)
        singleListFetchedAt.removeValue(forKey: id)
        diskCache.remove(key: singleListCacheKey(id))

        if publicLists.contains(where: { $0.id == id }) {
            publicLists.removeAll { $0.id == id }
            persistFeed()
        }

        let affectedAuthors = authorListsById.keys.filter { authorId in
            authorListsById[authorId]?.contains(where: { $0.id == id }) == true
        }
        for authorId in affectedAuthors {
            var updated = authorListsById[authorId] ?? []
            updated.removeAll { $0.id == id }
            authorListsById[authorId] = updated
            diskCache.save(updated, key: authorCacheKey(authorId))
        }
    }

    // MARK: - Транспорт

    private func makeURL(path: String, query: [URLQueryItem] = []) async -> URL? {
        let safePath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard var components = URLComponents(string: "\(databaseBaseURL)/\(safePath).json") else { return nil }
        var items = query
        if let token = await AuthRepository.shared.ensureFreshToken(), !token.isEmpty {
            items.append(URLQueryItem(name: "auth", value: token))
        }
        if !items.isEmpty { components.queryItems = items }
        return components.url
    }

    private func dataRequest(path: String, method: String, body: Data?, query: [URLQueryItem] = []) async throws {
        guard let url = await makeURL(path: path, query: query) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body = body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.timeoutInterval = 12
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "sloosh.tiers", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Не удалось сохранить изменения. Проверьте подключение и права доступа."])
        }
        _ = data
    }

    /// Conditional full-node write preserves live social fields and refuses to
    /// resurrect a deleted list or silently replace concurrent author edits.
    private func updateExisting(id: String, changes: (TierList) throws -> [String: Any]) async throws -> TierList {
        guard let url = await makeURL(path: "tier_lists/\(id)") else { throw URLError(.badURL) }
        var read = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        read.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
        let (data, response) = try await session.data(for: read)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let etag = http.value(forHTTPHeaderField: "ETag"),
              var document = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
              let current = TierList.decode(id: id, document: document) else { throw URLError(.resourceUnavailable) }
        for (key, value) in try changes(current) { document[key] = value }
        var write = URLRequest(url: url, timeoutInterval: 12)
        write.httpMethod = "PUT"
        write.setValue(etag, forHTTPHeaderField: "if-match")
        write.setValue("application/json", forHTTPHeaderField: "Content-Type")
        write.httpBody = try JSONSerialization.data(withJSONObject: document)
        let (_, result) = try await session.data(for: write)
        guard let status = (result as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw NSError(domain: "sloosh.tiers", code: 2, userInfo: [NSLocalizedDescriptionKey: "Список изменился или недоступен. Ваши правки сохранены в черновике; обновите список перед повторной публикацией."])
        }
        guard let saved = TierList.decode(id: id, document: document) else { throw URLError(.cannotParseResponse) }
        return saved
    }

    // MARK: - Публичные списки

    /// Последние 100 публичных списков (orderBy createdAtMs). Дедуп параллельных вызовов,
    /// SWR-TTL и дисковый снапшот в `Library/Caches` для мгновенного холодного старта.
    func fetchPublicLists(force: Bool = false) async -> [TierList] {
        lastError = nil
        if let inFlight = inFlightLists {
            if !force || inFlightListsForced {
                return await inFlight.value
            }
            inFlight.cancel()
            inFlightLists = nil
            inFlightListsForced = false
        }
        if !force, let last = lastFetchDate, Date().timeIntervalSince(last) < publicFeedFreshTTL, !publicLists.isEmpty {
            return publicLists
        }

        publicFeedGeneration += 1
        let generation = publicFeedGeneration
        let task = Task<[TierList], Never> { [weak self] in
            guard let self else { return [] }
            guard let url = await self.makeURL(
                path: "tier_lists",
                query: [
                    URLQueryItem(name: "orderBy", value: "\"createdAtMs\""),
                    URLQueryItem(name: "limitToLast", value: "100")
                ]
            ) else { return self.publicLists }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            do {
                let (data, response) = try await session.data(for: request)
                guard !Task.isCancelled, generation == self.publicFeedGeneration else { return self.publicLists }
                if let http = response as? HTTPURLResponse, http.statusCode == 400,
                   String(data: data, encoding: .utf8)?.localizedCaseInsensitiveContains("index not defined") == true {
                    // Older production rules may lack createdAtMs indexing. Keep
                    // the gallery usable through the already indexed $key path.
                    let all = try await self.fetchListPages(authorId: nil)
                    guard !Task.isCancelled, generation == self.publicFeedGeneration else { return self.publicLists }
                    self.publicLists = Array(all.sorted { $0.createdAtMs == $1.createdAtMs ? $0.id < $1.id : $0.createdAtMs > $1.createdAtMs }.prefix(100))
                    self.lastFetchDate = Date()
                    self.persistFeed()
                    return self.publicLists
                }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    self.lastError = "Не удалось обновить тир-листы. Потяните вниз, чтобы повторить."
                    return self.publicLists
                }
                let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                guard value is NSNull || value is [String: Any] else { throw URLError(.cannotParseResponse) }
                let raw = value as? [String: Any] ?? [:]
                let decoded = raw.compactMap { key, value -> TierList? in
                    guard let document = value as? [String: Any] else { return nil }
                    return TierList.decode(id: key, document: document)
                }.sorted { $0.createdAtMs > $1.createdAtMs }
                guard !Task.isCancelled, generation == self.publicFeedGeneration else { return self.publicLists }
                self.publicLists = decoded
                self.lastFetchDate = Date()
                for item in decoded {
                    self.singleListCache[item.id] = item
                }
                self.persistFeed()
                return decoded
            } catch {
                if !Task.isCancelled, generation == self.publicFeedGeneration {
                    self.lastError = "Нет подключения. Показаны сохранённые тир-листы."
                }
                return self.publicLists
            }
        }
        inFlightLists = task
        inFlightListsForced = force
        let result = await task.value
        if generation == publicFeedGeneration {
            inFlightLists = nil
            inFlightListsForced = false
        }
        return result
    }

    /// Один список по id (deep link / просмотрщик) с SWR-кэшем и дедупликацией.
    func fetchList(id: String, force: Bool = false) async -> TierList? {
        guard !id.isEmpty else { return nil }
        if !force,
           let cached = cachedList(id: id),
           let fetchedAt = singleListFetchedAt[id] ?? lastFetchDate,
           Date().timeIntervalSince(fetchedAt) < singleListFreshTTL {
            return cached
        }
        if !force, let inFlight = inFlightSingleList[id] {
            return await inFlight.value
        }

        let task = Task<TierList?, Never> { [weak self] in
            guard let self else { return nil }
            guard let url = await self.makeURL(path: "tier_lists/\(id)") else { return self.cachedList(id: id) }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            do {
                let (data, response) = try await self.session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return self.cachedList(id: id)
                }
                let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                if value is NSNull {
                    self.removeCachedList(id: id)
                    return nil
                }
                guard let raw = value as? [String: Any], !raw.isEmpty,
                      let list = TierList.decode(id: id, document: raw) else {
                    return self.cachedList(id: id)
                }
                self.upsertCachedList(list, insertIntoPublicFeed: false)
                return list
            } catch {
                return self.cachedList(id: id)
            }
        }
        inFlightSingleList[id] = task
        let result = await task.value
        inFlightSingleList.removeValue(forKey: id)
        return result
    }

    /// Списки конкретного автора с памятью + диском SWR, TTL 90 сек и дедупликацией.
    func fetchLists(forAuthorId authorId: String, force: Bool = false) async -> [TierList] {
        guard !authorId.isEmpty else { return [] }
        let primed = cachedLists(forAuthorId: authorId)
        if !force,
           let fetchedAt = authorListsFetchedAt[authorId],
           Date().timeIntervalSince(fetchedAt) < authorListsFreshTTL,
           let cached = authorListsById[authorId] {
            return cached
        }
        if !force, let inFlight = inFlightAuthorLists[authorId] {
            return await inFlight.value
        }
        if force, let existing = inFlightAuthorLists[authorId] {
            existing.cancel()
            inFlightAuthorLists.removeValue(forKey: authorId)
        }

        let generation = (authorListGenerations[authorId] ?? 0) + 1
        authorListGenerations[authorId] = generation

        let task = Task<[TierList], Never> { [weak self] in
            guard let self else { return primed }
            do {
                let fetched = try await self.fetchListPages(authorId: authorId)
                guard !Task.isCancelled, self.authorListGenerations[authorId] == generation else {
                    return self.cachedLists(forAuthorId: authorId)
                }
                self.authorListsById[authorId] = fetched
                self.authorListsFetchedAt[authorId] = Date()
                for item in fetched {
                    self.singleListCache[item.id] = item
                }
                self.diskCache.save(fetched, key: self.authorCacheKey(authorId))
                return fetched
            } catch {
                if !Task.isCancelled, self.authorListGenerations[authorId] == generation {
                    self.lastError = "Не удалось обновить списки. Показаны сохранённые."
                }
                return self.cachedLists(forAuthorId: authorId)
            }
        }
        inFlightAuthorLists[authorId] = task
        let result = await task.value
        if authorListGenerations[authorId] == generation {
            inFlightAuthorLists.removeValue(forKey: authorId)
        }
        return result
    }

    private func fetchListPages(authorId: String?) async throws -> [TierList] {
        // $key is indexed by RTDB itself. Scan bounded pages, not just the last
        // 100 global publications; no new production index/rules are required.
        var cursor: String?
        var result: [TierList] = []
        while !Task.isCancelled {
            var query = [URLQueryItem(name: "orderBy", value: "\"$key\""), URLQueryItem(name: "limitToFirst", value: "201")]
            if let cursor {
                query.append(URLQueryItem(name: "startAt", value: String(data: try JSONEncoder().encode(cursor), encoding: .utf8)!))
            }
            guard let url = await makeURL(path: "tier_lists", query: query) else { throw URLError(.badURL) }
            let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 12))
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            guard value is NSNull || value is [String: Any] else { throw URLError(.cannotParseResponse) }
            let raw = value as? [String: Any] ?? [:]
            let keys = raw.keys.sorted()
            for key in keys where cursor == nil || key > cursor! {
                if let doc = raw[key] as? [String: Any], let list = TierList.decode(id: key, document: doc), (authorId == nil || list.authorId == authorId) { result.append(list) }
            }
            guard raw.count == 201, let last = keys.last, last != cursor else { break }
            cursor = last
        }
        try Task.checkCancellation()
        return result.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    /// Ранжинг для вкладки «Популярные»: вовлечённость + свежесть (формула клипов).
    func rankLists(_ lists: [TierList]) -> [TierList] {
        TierListRanking.rank(lists, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
    }

    // MARK: - Публикация

    private func authorPayload() -> (id: String, name: String, tag: String?, avatar: String?)? {
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous else { return nil }
        let trimmedName = (user.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if trimmedName.isEmpty {
            name = user.email?.split(separator: "@").first.map(String.init) ?? "Пользователь"
        } else {
            name = trimmedName
        }
        return (user.id, name, user.tag, user.photoURL)
    }

    /// Публикация нового списка или обновление своего опубликованного.
    /// Возвращает опубликованный список (с реальным id вместо draft_) либо nil.
    func publish(_ draft: TierList) async throws -> TierList? {
        guard let author = authorPayload() else { return nil }
        if let message = TierBoardPolicy.validationMessage(title: draft.title, subtitle: draft.subtitle, rows: draft.rows, items: draft.allItems) {
            throw NSError(domain: "sloosh.tiers", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        var list = draft
        let wasDraft = list.id.hasPrefix("draft_")
        let listId = wasDraft ? UUID().uuidString : list.id
        list.id = listId
        list.isDraft = nil
        list.authorId = author.id
        list.authorName = author.name
        list.authorTag = author.tag
        list.authorAvatar = author.avatar
        if wasDraft || list.createdAtMs == 0 { list.createdAtMs = Int64(Date().timeIntervalSince1970 * 1000) }
        list.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

        if wasDraft {
            let body = try JSONSerialization.data(withJSONObject: list.publishDocument)
            try await dataRequest(path: "tier_lists/\(listId)", method: "PUT", body: body)
        } else {
            let edited = list
            list = try await updateExisting(id: listId) { current in
                guard current.updatedAtMs == draft.updatedAtMs else {
                    throw NSError(domain: "sloosh.tiers", code: 3, userInfo: [NSLocalizedDescriptionKey: "Автор уже изменил этот список. Сохраните черновик и откройте свежую версию."])
                }
                var fields = edited.publishDocument
                fields.removeValue(forKey: "likesCount"); fields.removeValue(forKey: "viewsCount")
                if edited.subtitle == nil { fields["subtitle"] = NSNull() }
                return fields
            }
        }
        guard accountId == author.id else { throw CancellationError() }

        // Публикация черновика: локальный черновик больше не нужен
        deleteDraft(id: draft.id)

        upsertCachedList(list, insertIntoPublicFeed: true)
        return list
    }

    private func persistFeed() {
        diskCache.save(publicLists, key: "public_feed")
    }

    /// Удаление своего списка + каскадная чистка лайков/просмотров (паттерн deleteClip).
    func deleteList(id: String) async throws {
        try await dataRequest(path: "tier_lists/\(id)", method: "DELETE", body: nil)
        try? await dataRequest(path: "tier_lists_likes/\(id)", method: "DELETE", body: nil)
        try? await dataRequest(path: "tier_lists_views/\(id)", method: "DELETE", body: nil)
        removeCachedList(id: id)
    }

    // MARK: - Лайки (оптимистичные, счётчик с guard-ом)

    func isLiked(_ listId: String) -> Bool { likedIds.contains(listId) }

    /// Синхронизация счётчика лайков в кэшах ленты, автора и карточки.
    func applyLikeCount(listId: String, count: Int) {
        if let index = publicLists.firstIndex(where: { $0.id == listId }) {
            publicLists[index].likesCount = count
            persistFeed()
        }
        if var single = singleListCache[listId] {
            single.likesCount = count
            singleListCache[listId] = single
            diskCache.save(single, key: singleListCacheKey(listId))
        }
        for (authorId, lists) in authorListsById {
            if let index = lists.firstIndex(where: { $0.id == listId }) {
                var updated = lists
                updated[index].likesCount = count
                authorListsById[authorId] = updated
                diskCache.save(updated, key: authorCacheKey(authorId))
            }
        }
    }

    /// ETag compare-and-set retries contention without losing concurrent likes.
    /// The existing child write rule also refuses writes to deleted lists.
    private func adjustCounter(listId: String, field: String, delta: Int) async throws -> Int {
        guard let url = await makeURL(path: "tier_lists/\(listId)/\(field)") else { throw URLError(.badURL) }
        for _ in 0..<5 {
            var read = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            read.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
            let (data, response) = try await session.data(for: read)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let etag = http.value(forHTTPHeaderField: "ETag") else { throw URLError(.badServerResponse) }
            let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let next = max(0, (value as? NSNumber)?.intValue ?? 0) + delta
            var write = URLRequest(url: url, timeoutInterval: 12)
            write.httpMethod = "PUT"
            write.setValue(etag, forHTTPHeaderField: "if-match")
            write.setValue("application/json", forHTTPHeaderField: "Content-Type")
            write.httpBody = try JSONEncoder().encode(max(0, next))
            let (_, result) = try await session.data(for: write)
            guard let status = (result as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
            if status == 412 { continue }
            guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
            return max(0, next)
        }
        throw URLError(.resourceUnavailable)
    }

    func toggleLike(_ list: TierList) async throws -> (isLiked: Bool, likesCount: Int) {
        guard let userId = accountId else { throw URLError(.userAuthenticationRequired) }
        let key = "like|\(userId)|\(list.id)"
        guard socialWrites.insert(key).inserted else { throw URLError(.resourceUnavailable) }
        defer { socialWrites.remove(key) }
        let liked = !likedIds.contains(list.id)
        let path = "tier_lists_likes/\(list.id)/\(userId)"
        try await dataRequest(path: path, method: liked ? "PUT" : "DELETE", body: liked ? try JSONEncoder().encode(true) : nil)
        let count: Int
        do { count = try await adjustCounter(listId: list.id, field: "likesCount", delta: liked ? 1 : -1) }
        catch {
            // Best effort compensation of the marker; never show a false success.
            try? await dataRequest(path: path, method: liked ? "DELETE" : "PUT", body: liked ? nil : try JSONEncoder().encode(true))
            throw error
        }
        guard accountId == userId else { throw CancellationError() }
        if liked { likedIds.insert(list.id) } else { likedIds.remove(list.id) }
        applyLikeCount(listId: list.id, count: count)
        persistFeed()
        return (liked, count)
    }

    func recordView(_ listId: String) {
        guard let userId = accountId, !viewedIds.contains(listId) else { return }
        let key = "view|\(userId)|\(listId)"
        guard socialWrites.insert(key).inserted else { return }
        Task {
            defer { socialWrites.remove(key) }
            do {
                let body = try JSONEncoder().encode(Int64(Date().timeIntervalSince1970 * 1000))
                try await dataRequest(path: "tier_lists_views/\(listId)/\(userId)", method: "PUT", body: body)
                let count = try await adjustCounter(listId: listId, field: "viewsCount", delta: 1)
                guard accountId == userId else { return }
                viewedIds.insert(listId)
                if let i = publicLists.firstIndex(where: { $0.id == listId }) {
                    publicLists[i].viewsCount = count
                    persistFeed()
                }
                if var single = singleListCache[listId] {
                    single.viewsCount = count
                    singleListCache[listId] = single
                    diskCache.save(single, key: singleListCacheKey(listId))
                }
                for (authorId, lists) in authorListsById {
                    if let index = lists.firstIndex(where: { $0.id == listId }) {
                        var updated = lists
                        updated[index].viewsCount = count
                        authorListsById[authorId] = updated
                        diskCache.save(updated, key: authorCacheKey(authorId))
                    }
                }
            } catch { /* Keep retry eligible after a failed request. */ }
        }
    }

    // MARK: - Шаблоны

    func fetchTemplates(force: Bool = false) async -> [TierTemplate] {
        guard !isWritingTemplate else { return templates }
        if !force, let fetched = templatesFetchedAt, Date().timeIntervalSince(fetched) < templatesFreshTTL { return templates }
        if !force, let inFlight = inFlightTemplates { return await inFlight.value }
        let started = templatesGeneration
        templatesError = nil
        let task = Task<[TierTemplate], Never> { [weak self] in
            guard let self else { return [] }
            do {
                guard let url = await self.makeURL(path: "tier_templates") else { throw URLError(.badURL) }
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                let (data, response) = try await self.session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                guard value is NSNull || value is [String: Any] else { throw URLError(.cannotParseResponse) }
                let raw = value as? [String: Any] ?? [:]
                let decoded = raw.compactMap { key, value -> TierTemplate? in
                    guard let document = value as? [String: Any] else { return nil }
                    return TierTemplate.decode(id: key, document: document)
                }
                guard !Task.isCancelled, started == self.templatesGeneration else { return self.templates }
                self.templates = Self.sortedTemplates(decoded)
                self.templatesFetchedAt = Date()
                self.diskCache.save(self.templates, key: "templates")
            } catch {
                if !Task.isCancelled, started == self.templatesGeneration {
                    self.templatesError = "Не удалось обновить шаблоны. Повторите попытку."
                }
            }
            return self.templates
        }
        inFlightTemplates = task
        let result = await task.value
        if started == templatesGeneration { inFlightTemplates = nil }
        return result
    }

    private static func sortedTemplates(_ values: [TierTemplate]) -> [TierTemplate] {
        values.sorted {
            if ($0.priority ?? 0) != ($1.priority ?? 0) { return ($0.priority ?? 0) > ($1.priority ?? 0) }
            return $0.id < $1.id
        }
    }

    /// Admin-only durable mutations. expected is the original opened version:
    /// neither another admin's edit nor a deleted template is silently replaced.
    func saveTemplate(_ template: TierTemplate, expected: TierTemplate?) async throws {
        if let message = template.validationMessage {
            throw NSError(domain: "sloosh.templates", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        try await writeTemplate(id: template.id, value: template, expected: expected)
    }

    func deleteTemplate(_ template: TierTemplate) async throws {
        try await writeTemplate(id: template.id, value: nil, expected: template)
    }

    private func writeTemplate(id: String, value: TierTemplate?, expected: TierTemplate?) async throws {
        guard AuthRepository.shared.isAdmin, let userId = accountId else { throw URLError(.userAuthenticationRequired) }
        guard !id.isEmpty, id.rangeOfCharacter(from: CharacterSet(charactersIn: ".#$[]/")) == nil,
              expected == nil || expected?.id == id else { throw URLError(.badURL) }
        guard !isWritingTemplate else { throw URLError(.resourceUnavailable) }
        isWritingTemplate = true
        templatesGeneration += 1
        inFlightTemplates?.cancel()
        inFlightTemplates = nil
        defer { isWritingTemplate = false }
        guard let url = await makeURL(path: "tier_templates/\(id)") else { throw URLError(.badURL) }
        var read = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        read.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
        let (data, response) = try await session.data(for: read)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let etag = http.value(forHTTPHeaderField: "ETag") else { throw URLError(.badServerResponse) }
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let current = (raw as? [String: Any]).flatMap { TierTemplate.decode(id: id, document: $0) }
        guard (expected == nil && raw is NSNull) || (expected != nil && current == expected) else {
            throw NSError(domain: "sloosh.templates", code: 2, userInfo: [NSLocalizedDescriptionKey: "Шаблон уже изменён или удалён. Закройте редактор и обновите список; ваши правки пока остаются на экране."])
        }
        guard AuthRepository.shared.isAdmin, accountId == userId else { throw URLError(.userAuthenticationRequired) }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = value == nil ? "DELETE" : "PUT"
        request.setValue(etag, forHTTPHeaderField: "if-match")
        if let value {
            request.httpBody = try JSONSerialization.data(withJSONObject: value.publishDocument)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (_, result) = try await session.data(for: request)
        guard let status = (result as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(status) else {
            let message = status == 412 ? "Шаблон изменён другим администратором. Обновите список перед сохранением." : "Изменения не сохранены. Проверьте подключение и права администратора."
            throw NSError(domain: "sloosh.templates", code: status, userInfo: [NSLocalizedDescriptionKey: message])
        }
        templates.removeAll { $0.id == id }
        if let value { templates.append(value) }
        templates = Self.sortedTemplates(templates)
        templatesFetchedAt = nil
        templatesError = nil
        diskCache.save(templates, key: "templates")
    }

    /// Из шаблона — готовый черновик: все items в пуле «Не распределено».
    func makeDraft(from template: TierTemplate) -> TierList {
        TierList(
            id: "draft_\(UUID().uuidString)",
            title: template.title,
            subtitle: template.subtitle,
            authorId: AuthRepository.shared.currentUser?.id ?? "",
            authorName: AuthRepository.shared.currentUser?.displayName ?? "",
            authorTag: nil,
            authorAvatar: nil,
            createdAtMs: 0,
            updatedAtMs: 0,
            rows: TierRow.defaultRows(),
            unranked: template.items,
            templateId: template.id,
            likesCount: nil,
            viewsCount: nil,
            isDraft: true
        )
    }

    func makeDraft(title: String = "Мой тир-лист") -> TierList {
        TierList(
            id: "draft_\(UUID().uuidString)",
            title: title,
            subtitle: nil,
            authorId: AuthRepository.shared.currentUser?.id ?? "",
            authorName: AuthRepository.shared.currentUser?.displayName ?? "",
            authorTag: nil,
            authorAvatar: nil,
            createdAtMs: 0,
            updatedAtMs: 0,
            rows: TierRow.defaultRows(),
            unranked: [],
            templateId: nil,
            likesCount: nil,
            viewsCount: nil,
            isDraft: true
        )
    }

    // MARK: - Быстрое добавление фильма из карточки («В тир-лист» в Details)

    /// Добавляет фильм в пул «Не распределено»: для черновика — локально,
    /// для опубликованного — правка узла RTDB (авторская правка).
    func addItem(_ item: TierListItem, to target: TierList) async throws {
        if target.isDraftList || target.id.hasPrefix("draft_") {
            var latest = loadDrafts().first { $0.id == target.id } ?? target
            guard !latest.allItems.contains(where: { $0.mediaId == item.mediaId }) else { return }
            latest.unranked.append(item)
            saveDraft(latest)
            return
        }
        let updated = try await updateExisting(id: target.id) { current in
            var latest = current
            if !latest.allItems.contains(where: { $0.mediaId == item.mediaId }) { latest.unranked.append(item) }
            latest.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            return latest.publishDocument.filter { ["rows", "unranked", "updatedAtMs"].contains($0.key) }
        }
        upsertCachedList(updated, insertIntoPublicFeed: false)
    }

    // MARK: - Черновики (локальные, per-user)

    func loadDrafts() -> [TierList] { TierDraftStore(defaults: defaults, userId: accountId).load() }
    func saveDraft(_ draft: TierList) { TierDraftStore(defaults: defaults, userId: accountId).save(draft) }
    func deleteDraft(id: String) { TierDraftStore(defaults: defaults, userId: accountId).delete(id: id) }
}
