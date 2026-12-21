import Foundation
import SwiftUI
import Combine

// MARK: - Presence Formatter

public enum PresenceFormatter {
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ru_RU")
        df.dateFormat = "HH:mm"
        return df
    }()

    private static let shortDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ru_RU")
        df.dateFormat = "d MMM в HH:mm"
        return df
    }()

    public static func isOnline(isOnlineFlag: Bool?, lastSeenMs: Int64?) -> Bool {
        guard let flag = isOnlineFlag, flag else { return false }
        guard let lastSeen = lastSeenMs, lastSeen > 0 else { return false }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let diffMs = now - lastSeen
        // Активен в течение последних 2.5 минут (150 секунд)
        return diffMs >= 0 && diffMs < 150_000
    }

    public static func formatLastSeen(isOnlineFlag: Bool?, lastSeenMs: Int64?) -> String {
        if isOnline(isOnlineFlag: isOnlineFlag, lastSeenMs: lastSeenMs) {
            return "в сети"
        }

        guard let lastSeen = lastSeenMs, lastSeen > 0 else {
            return "был(а) недавно"
        }

        let now = Date()
        let lastSeenDate = Date(timeIntervalSince1970: Double(lastSeen) / 1000.0)
        let calendar = Calendar.current

        let diffSec = Int(now.timeIntervalSince(lastSeenDate))

        if diffSec < 90 {
            return "был(а) только что"
        }

        if calendar.isDateInToday(lastSeenDate) {
            return "был(а) в \(timeFormatter.string(from: lastSeenDate))"
        }

        if calendar.isDateInYesterday(lastSeenDate) {
            return "был(а) вчера в \(timeFormatter.string(from: lastSeenDate))"
        }

        let daysDiff = calendar.dateComponents([.day], from: lastSeenDate, to: now).day ?? 0
        if daysDiff < 7 {
            return "был(а) \(shortDateFormatter.string(from: lastSeenDate))"
        }

        return "был(а) давно"
    }
}

// MARK: - User Presence Service

@MainActor
public final class UserPresenceService: ObservableObject {
    public static let shared = UserPresenceService()

    private var heartbeatTimer: Timer?
    private var lastOnlineHeartbeatAt: Date = .distantPast
    private var lastOnlineHeartbeatUserId: String?
    private var typingChatId: String?
    private var typingDebounceTask: Task<Void, Never>?
    private var lastTypingSentAt: Date = .distantPast
    private var lastWsTypingSentAt: Date = .distantPast
    private var presenceLastFetchedAt: [String: Date] = [:]
    private var wsCancellables = Set<AnyCancellable>()
    private var wsAuthoritativeUids = Set<String>()
    private var wsTypingExpiryTasks: [String: Task<Void, Never>] = [:]
    @Published private(set) var wsTypingState: [String: (isTyping: Bool, expiresAt: Date)] = [:]
    @Published private(set) var presenceCache: [String: (isOnline: Bool, lastSeenMs: Int64?)] = [:]

    private init() {
        let client = SlooshRealtimeClient.shared
        client.presenceUpdatePublisher
            .sink { [weak self] update in
                guard let self else { return }
                self.wsAuthoritativeUids.insert(update.uid)
                let lastSeen: Int64? = update.lastSeenMs > 0 ? update.lastSeenMs : self.presenceCache[update.uid]?.lastSeenMs
                self.updateCache(userId: update.uid, isOnline: update.isOnline, lastSeenMs: lastSeen)
            }
            .store(in: &wsCancellables)

        client.typingPublisher
            .sink { [weak self] evt in
                guard let self else { return }
                let key = "\(evt.chatId)|\(evt.senderUid)"
                self.wsTypingExpiryTasks[key]?.cancel()
                self.wsTypingExpiryTasks.removeValue(forKey: key)
                if evt.isTyping {
                    self.wsTypingState[key] = (true, Date().addingTimeInterval(5.5))
                    self.wsTypingExpiryTasks[key] = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 5_500_000_000)
                        guard !Task.isCancelled else { return }
                        self?.wsTypingState.removeValue(forKey: key)
                        self?.wsTypingExpiryTasks.removeValue(forKey: key)
                    }
                } else {
                    self.wsTypingState.removeValue(forKey: key)
                }
            }
            .store(in: &wsCancellables)

        client.$isConnected
            .dropFirst()
            .sink { [weak self] connected in
                guard let self else { return }
                if !connected {
                    self.wsAuthoritativeUids.removeAll()
                    self.clearTypingCache()
                }
                if self.heartbeatTimer != nil {
                    self.scheduleHeartbeatTimer(connected: connected)
                }
            }
            .store(in: &wsCancellables)

        AuthRepository.shared.$currentUser
            .sink { [weak self] user in
                guard let self else { return }
                if user == nil || user?.isAnonymous == true {
                    self.wsAuthoritativeUids.removeAll()
                    self.clearTypingCache()
                    self.presenceLastFetchedAt.removeAll()
                    self.presenceCache.removeAll()
                }
            }
            .store(in: &wsCancellables)
    }

    private func clearTypingCache() {
        for (_, task) in wsTypingExpiryTasks {
            task.cancel()
        }
        wsTypingExpiryTasks.removeAll()
        wsTypingState.removeAll()
    }

    public func subscribe(uids: [String]) {
        SlooshRealtimeClient.shared.subscribePresence(uids: uids)
    }

    func endPeerTyping(chatId: String, peerUserId: String) {
        let key = "\(chatId)|\(peerUserId)"
        wsTypingExpiryTasks.removeValue(forKey: key)?.cancel()
        if wsTypingState[key] != nil { wsTypingState.removeValue(forKey: key) }
    }

    public func liveTypingState(chatId: String, peerUserId: String) -> Bool? {
        guard SlooshRealtimeClient.shared.isConnected else { return nil }
        let key = "\(chatId)|\(peerUserId)"
        guard let entry = wsTypingState[key] else { return false }
        return entry.expiresAt > Date() ? entry.isTyping : false
    }

    private func makeURL(path: String) async -> URL? {
        await MessengerRepository.shared.makeURL(path: path)
    }

    public func getCachedPresence(userId: String) -> (isOnline: Bool, lastSeenMs: Int64?)? {
        if let cached = presenceCache[userId] {
            if SlooshRealtimeClient.shared.isConnected && wsAuthoritativeUids.contains(userId) {
                return (cached.isOnline, cached.lastSeenMs)
            }
            let trulyOnline = PresenceFormatter.isOnline(isOnlineFlag: cached.isOnline, lastSeenMs: cached.lastSeenMs)
            return (trulyOnline, cached.lastSeenMs)
        }
        return nil
    }

    public func updateCache(userId: String, isOnline: Bool, lastSeenMs: Int64?) {
        if let old = presenceCache[userId], old.isOnline == isOnline && old.lastSeenMs == lastSeenMs { return }
        presenceCache[userId] = (isOnline, lastSeenMs)
    }

    // MARK: - Heartbeat & Online Lifecycle

    public func startHeartbeat() {
        let currentUserId = AuthRepository.shared.currentUser?.id
        if heartbeatTimer != nil,
           currentUserId == lastOnlineHeartbeatUserId,
           Date().timeIntervalSince(lastOnlineHeartbeatAt) < 20.0 {
            return
        }
        stopHeartbeat()
        setOnline()
        scheduleHeartbeatTimer(connected: SlooshRealtimeClient.shared.isConnected)
    }

    private func scheduleHeartbeatTimer(connected: Bool) {
        stopHeartbeat()
        // Если WebSocket активен, RTDB пинг нужен лишь изредка (60с) для резервных клиентов
        let interval = connected ? 60.0 : 30.0
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendHeartbeat(isOnline: true)
            }
        }
    }

    public func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    public func setOnline() {
        sendHeartbeat(isOnline: true)
    }

    public func setOffline() {
        stopHeartbeat()
        clearTypingCache()
        sendHeartbeat(isOnline: false)
    }

    private func sendHeartbeat(isOnline: Bool = true) {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }
        if isOnline {
            lastOnlineHeartbeatAt = Date()
            lastOnlineHeartbeatUserId = currentUser.id
        } else {
            lastOnlineHeartbeatAt = .distantPast
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        updateCache(userId: currentUser.id, isOnline: isOnline, lastSeenMs: nowMs)

        Task {
            let presenceDict: [String: Any] = [
                "isOnline": isOnline,
                "lastSeenMs": nowMs
            ]

            let userProfilePatch: [String: Any] = [
                "isOnline": isOnline,
                "lastSeenMs": nowMs,
                "presence": presenceDict
            ]

            if let patchData = try? JSONSerialization.data(withJSONObject: userProfilePatch),
               let url = await makeURL(path: "user_profiles/\(currentUser.id)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                _ = try? await URLSession.shared.data(for: req)
            }

            // 2. Update /users/{uid}/presence
            if let url4 = await makeURL(path: "users/\(currentUser.id)/presence"),
               let jsonData = try? JSONSerialization.data(withJSONObject: presenceDict) {
                var req = URLRequest(url: url4)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = jsonData
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    // MARK: - Live User Presence Query

    public func fetchUserPresence(userId: String) async -> (isOnline: Bool, lastSeenMs: Int64?) {
        if SlooshRealtimeClient.shared.isConnected,
           wsAuthoritativeUids.contains(userId),
           let cached = presenceCache[userId] {
            return (cached.isOnline, cached.lastSeenMs)
        }

        let now = Date()
        if let lastFetch = presenceLastFetchedAt[userId], now.timeIntervalSince(lastFetch) < 15.0,
           let cached = presenceCache[userId] {
            let trulyOnline = PresenceFormatter.isOnline(isOnlineFlag: cached.isOnline, lastSeenMs: cached.lastSeenMs)
            return (trulyOnline, cached.lastSeenMs)
        }

        presenceLastFetchedAt[userId] = now

        // 1. Check user_profiles/{userId}
        if let url = await makeURL(path: "user_profiles/\(userId)"),
           let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)),
           let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
           !data.isEmpty, String(data: data, encoding: .utf8) != "null",
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            
            let isOnline = (dict["isOnline"] as? Bool) ?? (dict["presence"] as? [String: Any])?["isOnline"] as? Bool ?? false
            let lastSeen = parseTimestamp(dict["lastSeenMs"]) ?? parseTimestamp((dict["presence"] as? [String: Any])?["lastSeenMs"])

            if SlooshRealtimeClient.shared.isConnected,
               wsAuthoritativeUids.contains(userId),
               let wsCached = presenceCache[userId] {
                return (wsCached.isOnline, wsCached.lastSeenMs)
            }

            let trulyOnline = PresenceFormatter.isOnline(isOnlineFlag: isOnline, lastSeenMs: lastSeen)
            updateCache(userId: userId, isOnline: trulyOnline, lastSeenMs: lastSeen)
            return (trulyOnline, lastSeen)
        }

        // 2. Fallback check users/{userId}/presence
        if let url2 = await makeURL(path: "users/\(userId)/presence"),
           let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url2, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)),
           let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
           !data.isEmpty, String(data: data, encoding: .utf8) != "null",
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {

            let isOnline = dict["isOnline"] as? Bool ?? false
            let lastSeen = parseTimestamp(dict["lastSeenMs"])

            if SlooshRealtimeClient.shared.isConnected,
               wsAuthoritativeUids.contains(userId),
               let wsCached = presenceCache[userId] {
                return (wsCached.isOnline, wsCached.lastSeenMs)
            }

            let trulyOnline = PresenceFormatter.isOnline(isOnlineFlag: isOnline, lastSeenMs: lastSeen)
            updateCache(userId: userId, isOnline: trulyOnline, lastSeenMs: lastSeen)
            return (trulyOnline, lastSeen)
        }

        if let cached = presenceCache[userId] {
            let trulyOnline = PresenceFormatter.isOnline(isOnlineFlag: cached.isOnline, lastSeenMs: cached.lastSeenMs)
            return (trulyOnline, cached.lastSeenMs)
        }

        return (false, nil)
    }

    private func parseTimestamp(_ val: Any?) -> Int64? {
        guard let val = val else { return nil }
        if let num = val as? NSNumber { return num.int64Value }
        if let intVal = val as? Int64 { return intVal }
        if let intVal = val as? Int { return Int64(intVal) }
        if let dbl = val as? Double { return Int64(dbl) }
        if let str = val as? String, let parsed = Int64(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return nil
    }

    // MARK: - Typing Indicator

    public func sendTyping(chatId: String, peerUserId: String? = nil) {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }
        guard NetworkMonitor.shared.isConnected else { return }
        if let previous = typingChatId, previous != chatId { clearTyping(chatId: previous) }
        typingChatId = chatId
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let resolvedPeer = peerUserId ?? inferPeerUid(chatId: chatId, selfUid: currentUser.id)

        if SlooshRealtimeClient.shared.isConnected, let peer = resolvedPeer {
            if now.timeIntervalSince(lastWsTypingSentAt) > 1.2 {
                lastWsTypingSentAt = now
                SlooshRealtimeClient.shared.sendTyping(chatId: chatId, peerUid: peer, isTyping: true)
            }
        } else if now.timeIntervalSince(lastTypingSentAt) > 3.0 {
            lastTypingSentAt = now
            Task {
                if let url = await makeURL(path: "chats/\(chatId)/typing/\(currentUser.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = "\(nowMs)".data(using: .utf8)
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
        }

        typingDebounceTask?.cancel()
        // Автоматически очистить статус печатания через 3.5 секунды бездействия
        typingDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self.clearTyping(chatId: chatId, peerUserId: resolvedPeer)
        }
    }

    public func clearTyping(chatId: String, peerUserId: String? = nil) {
        guard typingChatId == chatId else { return }
        typingChatId = nil
        typingDebounceTask?.cancel()
        typingDebounceTask = nil
        lastWsTypingSentAt = .distantPast
        lastTypingSentAt = .distantPast
        guard NetworkMonitor.shared.isConnected,
              let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }

        let resolvedPeer = peerUserId ?? inferPeerUid(chatId: chatId, selfUid: currentUser.id)
        if SlooshRealtimeClient.shared.isConnected, let peer = resolvedPeer {
            SlooshRealtimeClient.shared.sendTyping(chatId: chatId, peerUid: peer, isTyping: false)
            return
        }

        Task {
            if let url = await makeURL(path: "chats/\(chatId)/typing/\(currentUser.id)") {
                var req = URLRequest(url: url)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    public func isPeerTyping(chatId: String, peerUserId: String) async -> Bool {
        if let live = liveTypingState(chatId: chatId, peerUserId: peerUserId) {
            return live
        }
        guard let url = await makeURL(path: "chats/\(chatId)/typing/\(peerUserId)") else { return false }
        guard let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !data.isEmpty,
              let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              str != "null",
              let timestamp = Int64(str) else {
            return false
        }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return (now - timestamp) >= 0 && (now - timestamp) < 4_500
    }

    private func inferPeerUid(chatId: String, selfUid: String) -> String? {
        if chatId.hasPrefix("\(selfUid)_") {
            let rest = String(chatId.dropFirst(selfUid.count + 1))
            return rest.isEmpty ? nil : rest
        }
        if chatId.hasSuffix("_\(selfUid)") {
            let rest = String(chatId.dropLast(selfUid.count + 1))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }
}
