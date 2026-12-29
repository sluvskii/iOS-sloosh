import Foundation
import SwiftUI
import Combine
import UIKit

// MARK: - Firebase Auth Repository via Identity Toolkit REST API

@MainActor
public final class AuthRepository: ObservableObject {
    public static let shared = AuthRepository()

    @Published public private(set) var currentUser: UserProfile?
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var isAdmin: Bool = false

    private let userDefaultsKey = "sloosh_user_profile"
    private var tokenLastRefreshedAt: Date = .distantPast
    private let tokenRefreshCooldown: TimeInterval = 3000 // 50 минут (Firebase ID token валиден 60 мин)
    private var lastTokenRefreshFailureAt: Date = .distantPast
    private let tokenRefreshFailureBackoff: TimeInterval = 15
    private var inFlightTokenRefresh: Task<String?, Never>?
    private var tokenRefreshGeneration = 0

    // API_KEY читается из GoogleService-Info.plist, который уже есть в проекте
    private var firebaseApiKey: String {
        if let path = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
           let dict = NSDictionary(contentsOfFile: path),
           let key = dict["API_KEY"] as? String, !key.isEmpty {
            return key
        }
        return ""
    }

    public var isAuthenticated: Bool {
        guard let user = currentUser else { return false }
        return !user.isAnonymous && !(user.idToken ?? "").isEmpty
    }

    public var isAnonymous: Bool {
        currentUser?.isAnonymous ?? true
    }

    // MARK: - Server-Verified Admin Privileges
    // Права администратора определяются ИСКЛЮЧИТЕЛЬНО серверным узлом /admins/{uid} в Firebase RTDB.
    // Никаких клиентских паролей, хардкода или локальных эвристик.
    public func checkAdminStatus() async {
        guard let user = currentUser, !user.isAnonymous, !user.id.isEmpty else {
            if self.isAdmin { self.isAdmin = false }
            return
        }

        guard let token = await ensureFreshToken(), !token.isEmpty else {
            if self.isAdmin { self.isAdmin = false }
            return
        }

        guard let url = URL(string: "https://sloosh-77434-default-rtdb.firebaseio.com/admins/\(user.id).json?auth=\(token)") else {
            if self.isAdmin { self.isAdmin = false }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            return
        }

        if (200...299).contains(http.statusCode) {
            let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let verified = (str == "true")
            if self.isAdmin != verified {
                self.isAdmin = verified
            }
        } else {
            if self.isAdmin { self.isAdmin = false }
        }
    }

    private init() {
        loadStoredUser()
        Task {
            await checkAdminStatus()
        }
    }

    public func clearError() {
        lastError = nil
    }

    private func loadStoredUser() {
        // Очищаем устаревшие локальные мастер-флаги обхода
        UserDefaults.standard.removeObject(forKey: "sloosh_is_admin_device_master")

        if let data = UserDefaults.standard.data(forKey: userDefaultsKey),
           let user = try? JSONDecoder().decode(UserProfile.self, from: data),
           !user.isAnonymous && !(user.idToken ?? "").isEmpty {
            self.currentUser = user
            UserDefaults.standard.removeObject(forKey: "sloosh_is_admin_\(user.id)")
        } else {
            self.currentUser = nil
        }
    }

    public func saveUser(_ user: UserProfile) {
        self.currentUser = user
        if user.isAnonymous {
            self.isAdmin = false
        }
        if user.idToken != nil {
            self.tokenLastRefreshedAt = Date()
            self.lastTokenRefreshFailureAt = .distantPast
        }
        if let data = try? JSONEncoder().encode(user) {
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
        }
        if !user.isAnonymous {
            Task {
                await checkAdminStatus()
            }
        }
    }

    private func persistRefreshedTokens(_ user: UserProfile) {
        self.currentUser = user
        self.tokenLastRefreshedAt = Date()
        self.lastTokenRefreshFailureAt = .distantPast
        if let data = try? JSONEncoder().encode(user) {
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
        }
    }

    // MARK: - Google Sign-In (ASWebAuthenticationSession + PKCE + Firebase signInWithIdp)

    public func signInWithGoogle() async -> Bool {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        // Получаем активное окно для привязки системного диалога авторизации
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let targetWindow = activeScene?.windows.first(where: { $0.isKeyWindow })
            ?? activeScene?.windows.first(where: { $0.windowLevel == .normal })
            ?? activeScene?.windows.first

        guard let rootVC = targetWindow?.rootViewController else {
            lastError = "Не удалось получить контекст приложения"
            return false
        }

        // Находим самый верхний presented ViewController
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        // Устанавливаем ASWebAuthenticationPresentationContextProviding с привязкой к активному окну
        let contextProvider = WebAuthContextProvider(window: targetWindow)

        do {
            let result = try await GoogleOAuthService.shared.signIn(
                presentingViewController: topVC,
                contextProvider: contextProvider
            )

            let displayName = result.displayName?.nilIfEmpty
                ?? result.email?.components(separatedBy: "@").first?.capitalized

            let user = UserProfile(
                id: result.localId,
                email: result.email,
                displayName: displayName,
                tag: nil,
                photoURL: result.photoURL,
                isAnonymous: false,
                provider: "google",
                idToken: result.idToken,
                refreshToken: result.refreshToken
            )
            saveUser(user)

            ToastManager.shared.show(
                title: "Вход через Google ✅",
                subtitle: "Добро пожаловать, \(user.displayTitle)!",
                icon: "checkmark.circle.fill"
            )

            CloudSyncService.shared.syncAllData()
            return true

        } catch let error as GoogleOAuthError {
            // Не показываем ошибку если пользователь сам отменил
            if case .userCancelled = error { return false }
            lastError = error.errorDescription
            ToastManager.shared.show(
                title: "Ошибка Google",
                subtitle: error.errorDescription ?? "Неизвестная ошибка",
                icon: "xmark.circle.fill"
            )
            return false
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Регистрация (Firebase accounts:signUp)

    public func signUp(email: String, password: String, displayName: String? = nil) async -> Bool {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard isValidEmail(cleanEmail) else {
            lastError = "Введите корректный Email (например, name@domain.com)"
            return false
        }

        guard password.count >= 6 else {
            lastError = "Пароль должен содержать не менее 6 символов"
            return false
        }

        guard !firebaseApiKey.isEmpty else {
            lastError = "Ошибка конфигурации: не найден GoogleService-Info.plist"
            return false
        }

        guard let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=\(firebaseApiKey)") else {
            lastError = "Ошибка конфигурации Firebase"
            return false
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "email": cleanEmail,
            "password": password,
            "returnSecureToken": true
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                lastError = parseFirebaseError(json)
                return false
            }

            guard let idToken = json["idToken"] as? String,
                  let refreshToken = json["refreshToken"] as? String,
                  let localId = json["localId"] as? String else {
                lastError = "Неожиданный ответ от Firebase"
                return false
            }

            let finalName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

            if let name = finalName {
                await updateDisplayName(idToken: idToken, name: name)
            }

            let newUser = UserProfile(
                id: localId,
                email: cleanEmail,
                displayName: finalName ?? cleanEmail.components(separatedBy: "@").first?.capitalized,
                tag: nil,
                photoURL: nil,
                isAnonymous: false,
                provider: "email",
                idToken: idToken,
                refreshToken: refreshToken
            )
            saveUser(newUser)

            ToastManager.shared.show(
                title: "Добро пожаловать! 🎉",
                subtitle: "Аккаунт создан для \(cleanEmail)",
                icon: "checkmark.circle.fill"
            )

            CloudSyncService.shared.syncAllData()
            return true

        } catch {
            if (error as NSError).code == NSURLErrorNotConnectedToInternet {
                lastError = "Нет соединения с интернетом"
            } else if (error as NSError).code == NSURLErrorTimedOut {
                lastError = "Превышено время ожидания. Повторите попытку."
            } else {
                lastError = "Ошибка сети: \(error.localizedDescription)"
            }
            return false
        }
    }

    // MARK: - Вход по паролю (Firebase accounts:signInWithPassword)

    public func signIn(email: String, password: String) async -> Bool {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard isValidEmail(cleanEmail) else {
            lastError = "Введите корректный Email"
            return false
        }

        guard !password.isEmpty else {
            lastError = "Введите пароль"
            return false
        }

        guard !firebaseApiKey.isEmpty else {
            lastError = "Ошибка конфигурации: не найден GoogleService-Info.plist"
            return false
        }

        guard let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=\(firebaseApiKey)") else {
            lastError = "Ошибка конфигурации Firebase"
            return false
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "email": cleanEmail,
            "password": password,
            "returnSecureToken": true
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                lastError = parseFirebaseError(json)
                return false
            }

            guard let idToken = json["idToken"] as? String,
                  let refreshToken = json["refreshToken"] as? String,
                  let localId = json["localId"] as? String else {
                lastError = "Неожиданный ответ от Firebase"
                return false
            }

            let displayName = (json["displayName"] as? String)?.nilIfEmpty
                ?? cleanEmail.components(separatedBy: "@").first?.capitalized

            let user = UserProfile(
                id: localId,
                email: cleanEmail,
                displayName: displayName,
                tag: nil,
                photoURL: nil,
                isAnonymous: false,
                provider: "email",
                idToken: idToken,
                refreshToken: refreshToken
            )
            saveUser(user)

            ToastManager.shared.show(
                title: "С возвращением! 👋",
                subtitle: "Авторизован как \(user.displayTitle)",
                icon: "checkmark.circle.fill"
            )

            CloudSyncService.shared.syncAllData()
            return true

        } catch {
            if (error as NSError).code == NSURLErrorNotConnectedToInternet {
                lastError = "Нет соединения с интернетом"
            } else if (error as NSError).code == NSURLErrorTimedOut {
                lastError = "Превышено время ожидания. Повторите попытку."
            } else {
                lastError = "Ошибка сети: \(error.localizedDescription)"
            }
            return false
        }
    }

    // MARK: - Сброс пароля (Firebase accounts:sendOobCode)

    public func resetPassword(email: String) async -> Bool {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard isValidEmail(cleanEmail) else {
            lastError = "Введите корректный Email"
            return false
        }

        guard !firebaseApiKey.isEmpty else {
            lastError = "Ошибка конфигурации Firebase"
            return false
        }

        guard let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key=\(firebaseApiKey)") else {
            lastError = "Ошибка конфигурации Firebase"
            return false
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "requestType": "PASSWORD_RESET",
            "email": cleanEmail
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                lastError = parseFirebaseError(json)
                return false
            }

            ToastManager.shared.show(
                title: "Письмо отправлено 📩",
                subtitle: "Ссылка для сброса пароля отправлена на \(cleanEmail)",
                icon: "envelope.fill"
            )
            return true

        } catch {
            if (error as NSError).code == NSURLErrorNotConnectedToInternet {
                lastError = "Нет соединения с интернетом"
            } else {
                lastError = "Ошибка сети: \(error.localizedDescription)"
            }
            return false
        }
    }

    // MARK: - Обновление профиля пользователя

    public func updateUserProfile(displayName: String?, tag: String?, photoURL: String?) async -> (success: Bool, message: String) {
        guard let user = currentUser, !user.isAnonymous else {
            return (false, "Требуется авторизация")
        }

        // All awaits below can yield to signOut, sign-in or a token refresh on MainActor.
        // Never allow an older edit to re-create a session or roll back its current tokens.
        let editGeneration = tokenRefreshGeneration
        let changedSession = (false, "Сеанс изменился. Откройте профиль ещё раз.")
        func liveUser() -> UserProfile? {
            guard tokenRefreshGeneration == editGeneration,
                  let live = currentUser, !live.isAnonymous, live.id == user.id else { return nil }
            return live
        }

        let newName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let oldTag = user.tag
        let rawTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let newTag = TagValidator.sanitize(rawTag)

        // 1. Validate Tag if changed
        if !newTag.isEmpty && newTag != oldTag {
            let validation = TagValidator.validate(newTag)
            guard validation.isValid else {
                return (false, validation.message)
            }

            let check = await MessengerRepository.shared.checkUserTagAvailability(tag: newTag)
            guard liveUser() != nil else { return changedSession }
            guard check.isAvailable else {
                return (false, check.message)
            }

            // Claim new tag BEFORE releasing the old one so failed claims never orphan the user's tag
            let claimed = await MessengerRepository.shared.claimUserTag(newTag, userId: user.id)
            guard liveUser() != nil else { return changedSession }
            guard claimed else {
                return (false, "Не удалось закрепить никнейм. Проверьте подключение и попробуйте снова.")
            }

            if let old = oldTag, !old.isEmpty && old != newTag {
                await MessengerRepository.shared.releaseUserTag(old)
            }
        } else if newTag.isEmpty && oldTag != nil && !oldTag!.isEmpty {
            // User cleared tag
            await MessengerRepository.shared.releaseUserTag(oldTag!)
        }

        // 2. Update Firebase Auth display name if token exists
        guard liveUser() != nil else { return changedSession }
        let idToken = await ensureFreshToken()
        guard liveUser() != nil else { return changedSession }
        if let idToken, let name = newName, name != user.displayName {
            await updateDisplayName(idToken: idToken, name: name)
        }

        // 3. Update local user profile state
        guard let latest = liveUser() else { return changedSession }
        let finalTag = newTag.isEmpty ? nil : newTag
        let finalPhoto = photoURL?.nilIfEmpty ?? latest.photoURL

        let updatedUser = UserProfile(
            id: latest.id,
            email: latest.email,
            displayName: newName ?? latest.displayName,
            tag: finalTag,
            photoURL: finalPhoto,
            isAnonymous: false,
            provider: latest.provider,
            idToken: latest.idToken,
            refreshToken: latest.refreshToken,
            createdAt: latest.createdAt
        )

        // This is a metadata edit, not a login or token refresh.
        self.currentUser = updatedUser
        if let data = try? JSONEncoder().encode(updatedUser) {
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
        }

        // 4. Synchronize sanitized profile to Firebase Realtime Database
        await MessengerRepository.shared.syncCurrentUserProfile()
        guard liveUser() != nil else { return changedSession }

        return (true, "Профиль успешно обновлен")
    }

    // MARK: - Выход из аккаунта

    public func signOut() {
        // Сначала отправляем статус офлайн, пока авторизация ещё активна
        UserPresenceService.shared.setOffline()
        WatchPartyRepository.shared.leaveSession()

        tokenRefreshGeneration += 1
        inFlightTokenRefresh?.cancel()
        inFlightTokenRefresh = nil
        tokenLastRefreshedAt = .distantPast
        lastTokenRefreshFailureAt = .distantPast

        self.currentUser = nil
        self.isAdmin = false
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        lastError = nil

        // Изолируем все пользовательские кэши и фоновые задачи
        CloudSyncService.shared.resetForAccountChange()
        TierListsRepository.shared.resetSessionForAccountChange()
        ClipsRepository.shared.resetSessionForAccountChange()
        MediaCommentsRepository.shared.resetSessionForAccountChange()
        AdminRepository.shared.resetForAccountChange()
        MessengerRepository.shared.resetSessionForAccountChange()

        ToastManager.shared.show(
            title: "Выход выполнен",
            subtitle: "Вы вышли из аккаунта",
            icon: "arrow.right.square"
        )
    }

    // MARK: - Вспомогательные методы

    private func updateDisplayName(idToken: String, name: String) async {
        guard !firebaseApiKey.isEmpty,
              let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:update?key=\(firebaseApiKey)") else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10

        let body: [String: Any] = [
            "idToken": idToken,
            "displayName": name,
            "returnSecureToken": false
        ]

        if let data = try? JSONSerialization.data(withJSONObject: body) {
            request.httpBody = data
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    public func ensureFreshToken(force: Bool = false) async -> String? {
        guard let user = currentUser, !user.isAnonymous, let refreshToken = user.refreshToken, !refreshToken.isEmpty else {
            return currentUser?.idToken
        }

        // Проверяем реальный JWT `exp` (с запасом 5 минут) и локальный cooldown:
        // на холодном старте свежий токен отдаётся за 0 мс без блокирующего запроса в Google.
        if !force,
           let token = user.idToken,
           !token.isEmpty,
           !AuthTokenExpiryPolicy.needsRefresh(
               idToken: token,
               lastRefreshedAt: tokenLastRefreshedAt,
               cooldown: tokenRefreshCooldown
           ) {
            return token
        }

        if !force,
           Date().timeIntervalSince(lastTokenRefreshFailureAt) < tokenRefreshFailureBackoff,
           let token = user.idToken,
           !token.isEmpty {
            return token
        }

        if let existing = inFlightTokenRefresh {
            return await existing.value
        }

        guard let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(firebaseApiKey)") else {
            return user.idToken
        }

        let targetUserId = user.id
        let generation = tokenRefreshGeneration
        let fallbackToken = user.idToken

        let task = Task<String?, Never> { [weak self] in
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 10

            var formCharacters = CharacterSet.alphanumerics
            formCharacters.insert(charactersIn: "-._~")
            guard let encodedRefreshToken = refreshToken.addingPercentEncoding(withAllowedCharacters: formCharacters) else {
                return fallbackToken
            }
            let bodyString = "grant_type=refresh_token&refresh_token=\(encodedRefreshToken)"
            request.httpBody = bodyString.data(using: .utf8)

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let self,
                      !Task.isCancelled,
                      self.tokenRefreshGeneration == generation,
                      let liveUser = self.currentUser,
                      liveUser.id == targetUserId else {
                    return nil
                }
                guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let newIdToken = json["id_token"] as? String else {
                    self.lastTokenRefreshFailureAt = Date()
                    return liveUser.idToken
                }

                let newRefreshToken = (json["refresh_token"] as? String) ?? liveUser.refreshToken ?? refreshToken

                // Сохраняем актуальные поля профиля (имя, тег, аватар), обновляя только токены
                let updatedUser = UserProfile(
                    id: liveUser.id,
                    email: liveUser.email,
                    displayName: liveUser.displayName,
                    tag: liveUser.tag,
                    photoURL: liveUser.photoURL,
                    isAnonymous: liveUser.isAnonymous,
                    provider: liveUser.provider,
                    idToken: newIdToken,
                    refreshToken: newRefreshToken,
                    createdAt: liveUser.createdAt
                )
                self.persistRefreshedTokens(updatedUser)
                return newIdToken
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.tokenRefreshGeneration == generation,
                      self.currentUser?.id == targetUserId else { return nil }
                self.lastTokenRefreshFailureAt = Date()
                return self.currentUser?.idToken
            }
        }

        inFlightTokenRefresh = task
        let token = await task.value
        if tokenRefreshGeneration == generation {
            inFlightTokenRefresh = nil
        }
        return token
    }

    private func parseFirebaseError(_ json: [String: Any]) -> String {
        guard let errorDict = json["error"] as? [String: Any],
              let message = errorDict["message"] as? String else {
            return "Неизвестная ошибка. Попробуйте ещё раз."
        }

        switch true {
        case message.contains("EMAIL_EXISTS"):
            return "Этот Email уже зарегистрирован. Войдите в аккаунт."
        case message.contains("INVALID_PASSWORD"), message.contains("INVALID_LOGIN_CREDENTIALS"), message.contains("INVALID_EMAIL"):
            return "Неверный Email или пароль"
        case message.contains("EMAIL_NOT_FOUND"):
            return "Пользователь с таким Email не найден"
        case message.contains("USER_DISABLED"):
            return "Учётная запись заблокирована"
        case message.contains("TOO_MANY_ATTEMPTS_TRY_LATER"):
            return "Слишком много попыток. Попробуйте позже."
        case message.contains("WEAK_PASSWORD"):
            return "Пароль слишком слабый (минимум 6 символов)"
        case message.contains("OPERATION_NOT_ALLOWED"):
            return "Вход по Email/паролю не включён в Firebase Console"
        case message.contains("USER_NOT_FOUND"):
            return "Пользователь не найден"
        default:
            return message
        }
    }

    private func isValidEmail(_ email: String) -> Bool {
        let pattern = "[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,64}"
        return NSPredicate(format: "SELF MATCHES %@", pattern).evaluate(with: email)
    }
}

// MARK: - String helper

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
