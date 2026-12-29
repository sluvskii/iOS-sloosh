import Foundation
import SwiftUI
import Combine

@MainActor
public final class CloudSyncService: ObservableObject {
    public static let shared = CloudSyncService()

    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var hasPendingFavoritesPush: Bool = false
    @Published public private(set) var hasPendingProgressPush: Bool = false
    public private(set) var lastSyncDate: Date?

    private var lastSyncAttempt: Date = .distantPast
    private let minSyncInterval: TimeInterval = 30.0
    private var activeSyncTask: Task<Void, Never>?

    private let databaseBaseURL = "https://sloosh-77434-default-rtdb.firebaseio.com/users"

    private init() {}

    /// Сбрасывает состояние синхронизации при смене или выходе из аккаунта.
    public func resetForAccountChange() {
        activeSyncTask?.cancel()
        activeSyncTask = nil
        isSyncing = false
        hasPendingFavoritesPush = false
        hasPendingProgressPush = false
        lastSyncDate = nil
        lastSyncAttempt = .distantPast
    }

    /// Умный декодер списка: поддерживает как нативный JSON-массив [T], так и словарь [String: T] (формат Firebase RTDB при разреженных ключах)
    private func decodeFlexibleList<T: Decodable>(_ type: T.Type, from data: Data) -> [T]? {
        if let list = try? JSONDecoder().decode([T].self, from: data) {
            return list
        }
        if let dict = try? JSONDecoder().decode([String: T].self, from: data) {
            return Array(dict.values)
        }
        return nil
    }

    /// Запускает полную синхронизацию данных при входе в аккаунт или обновлении
    public func syncAllData(force: Bool = false) {
        Task {
            await syncAllDataAsync(force: force)
        }
    }

    public func syncAllDataAsync(force: Bool = false) async {
        guard AppDatabase.shared.isPersistent else { return }
        guard AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser else { return }
        if let active = activeSyncTask {
            await active.value
            if !force { return }
        }
        let now = Date()
        if !force && now.timeIntervalSince(lastSyncAttempt) < minSyncInterval {
            return
        }
        lastSyncAttempt = now

        let syncUserId = user.id
        let syncToken = user.idToken
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            // 0. Если были неотправленные данные (офлайн/сбой сети), повторяем их выгрузку
            if self.hasPendingFavoritesPush {
                await FavoritesRepository.shared.pushLocalFavoritesToCloud()
            }
            if self.hasPendingProgressPush {
                await PlaybackProgressStore.shared.pushLocalProgressToCloud()
            }
            guard !Task.isCancelled, AuthRepository.shared.currentUser?.id == syncUserId else { return }

            // 1–3. Параллельно забираем избранное, прогресс и метаданные из облака
            async let remoteFavoritesTask = self.fetchRemoteFavorites(userId: syncUserId, idToken: syncToken)
            async let remoteProgressTask = self.fetchRemoteProgress(userId: syncUserId, idToken: syncToken)
            async let remoteMetadataTask = self.fetchRemoteMetadata(userId: syncUserId, idToken: syncToken)
            let (remoteFavorites, remoteProgress, remoteMetadata) = await (remoteFavoritesTask, remoteProgressTask, remoteMetadataTask)

            guard !Task.isCancelled, AuthRepository.shared.currentUser?.id == syncUserId else { return }
            if let remoteFavorites {
                await FavoritesRepository.shared.syncRemoteFavoritesToLocal(remoteFavorites, userId: syncUserId)
            }
            if let remoteProgress {
                await PlaybackProgressStore.shared.syncRemoteProgressToLocal(remoteProgress, userId: syncUserId)
            }
            if let remoteMetadata {
                await PlaybackProgressStore.shared.syncRemoteMetadataToLocal(remoteMetadata, userId: syncUserId)
            }

            // 4. Синхронизируем профиль пользователя для мессенджера
            await MessengerRepository.shared.syncCurrentUserProfile()
        }
        activeSyncTask = task
        await task.value
        activeSyncTask = nil
    }

    public func makeURL(path: String, idToken: String? = nil) async -> URL? {
        // A recovery-only RAM store must never overwrite durable account data.
        guard AppDatabase.shared.isPersistent else { return nil }
        let safePath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        var urlString = "\(databaseBaseURL)/\(safePath).json"
        
        let token = await AuthRepository.shared.ensureFreshToken() ?? idToken
        if let token = token, !token.isEmpty {
            urlString += "?auth=\(token)"
        }
        return URL(string: urlString)
    }

    /// Загружает избранное аккаунта с сервера Firebase (поддерживает как массив, так и словарь)
    public func fetchRemoteFavorites(userId: String, idToken: String? = nil) async -> [FavoriteDto]? {
        guard !userId.isEmpty, userId != "guest" else { return nil }
        guard let url = await makeURL(path: "\(userId)/favorites", idToken: idToken) else { return nil }

        isSyncing = true
        defer { isSyncing = false }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 10.0

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return []
            }

            let favorites = decodeFlexibleList(FavoriteDto.self, from: data)
            lastSyncDate = Date()
            AppDiagnostics.shared.log("CloudSyncService: fetched \(favorites?.count ?? 0) remote favorites for user \(userId)")
            return favorites
        } catch {
            AppDiagnostics.shared.log("CloudSyncService fetch error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Сохраняет избранное аккаунта на сервер Firebase
    public func pushRemoteFavorites(_ favorites: [FavoriteDto], userId: String, idToken: String? = nil) async {
        guard !userId.isEmpty, userId != "guest" else { return }
        guard let url = await makeURL(path: "\(userId)/favorites", idToken: idToken) else { return }

        isSyncing = true
        defer { isSyncing = false }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(favorites)
            request.timeoutInterval = 10.0

            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) {
                lastSyncDate = Date()
                hasPendingFavoritesPush = false
                AppDiagnostics.shared.log("CloudSyncService: pushed \(favorites.count) favorites to cloud for user \(userId)")
            } else {
                hasPendingFavoritesPush = true
            }
        } catch {
            hasPendingFavoritesPush = true
            AppDiagnostics.shared.log("CloudSyncService push error: \(error.localizedDescription)")
        }
    }

    /// Загружает прогресс просмотров ("Продолжить смотреть") с сервера Firebase
    public func fetchRemoteProgress(userId: String, idToken: String? = nil) async -> [PlaybackProgressRecord]? {
        guard !userId.isEmpty, userId != "guest" else { return nil }
        guard let url = await makeURL(path: "\(userId)/progress", idToken: idToken) else { return nil }

        isSyncing = true
        defer { isSyncing = false }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 10.0

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return []
            }

            let records = decodeFlexibleList(PlaybackProgressRecord.self, from: data)
            lastSyncDate = Date()
            AppDiagnostics.shared.log("CloudSyncService: fetched \(records?.count ?? 0) remote progress records for user \(userId)")
            return records
        } catch {
            AppDiagnostics.shared.log("CloudSyncService fetch progress error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Сохраняет прогресс просмотров ("Продолжить смотреть") на сервер Firebase
    public func pushRemoteProgress(_ records: [PlaybackProgressRecord], userId: String, idToken: String? = nil) async {
        guard !userId.isEmpty, userId != "guest" else { return }
        guard let url = await makeURL(path: "\(userId)/progress", idToken: idToken) else { return }

        isSyncing = true
        defer { isSyncing = false }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(records)
            request.timeoutInterval = 10.0

            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) {
                lastSyncDate = Date()
                hasPendingProgressPush = false
                AppDiagnostics.shared.log("CloudSyncService: pushed \(records.count) progress records to cloud for user \(userId)")
            } else {
                hasPendingProgressPush = true
            }
        } catch {
            hasPendingProgressPush = true
            AppDiagnostics.shared.log("CloudSyncService push progress error: \(error.localizedDescription)")
        }
    }

    /// Загружает метаданные видео (название, постер, лого) с сервера Firebase
    public func fetchRemoteMetadata(userId: String, idToken: String? = nil) async -> [PlaybackMediaMetadata]? {
        guard !userId.isEmpty, userId != "guest" else { return nil }
        guard let url = await makeURL(path: "\(userId)/metadata", idToken: idToken) else { return nil }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 10.0

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return []
            }

            return decodeFlexibleList(PlaybackMediaMetadata.self, from: data)
        } catch {
            return nil
        }
    }

    /// Сохраняет метаданные видео на сервер Firebase
    public func pushRemoteMetadata(_ metadata: [PlaybackMediaMetadata], userId: String, idToken: String? = nil) async {
        guard !userId.isEmpty, userId != "guest" else { return }
        guard let url = await makeURL(path: "\(userId)/metadata", idToken: idToken) else { return }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(metadata)
            request.timeoutInterval = 10.0

            _ = try await URLSession.shared.data(for: request)
        } catch {
            AppDiagnostics.shared.log("CloudSyncService push metadata error: \(error.localizedDescription)")
        }
    }

    public var statusText: String {
        if isSyncing {
            return "Синхронизация..."
        }
        if let lastSync = lastSyncDate {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            formatter.locale = Locale(identifier: "ru_RU")
            return "Синхронизировано (\(formatter.localizedString(for: lastSync, relativeTo: Date())))"
        }
        if AuthRepository.shared.isAuthenticated {
            return "Облако подключено ☁️"
        }
        return "Локальный режим"
    }
}
