import Foundation
import SwiftUI
import Combine

@MainActor
public final class MessengerRepository: ObservableObject {
    public static let shared = MessengerRepository()

    @Published public private(set) var conversations: [ChatConversation] = []
    @Published public private(set) var subscribedChannels: [ChannelModel] = []
    @Published public private(set) var publicChannels: [ChannelModel] = []
    @Published public var searchResults: [SlooshUser] = []
    @Published public private(set) var isLoading: Bool = false

    private let databaseBaseURL = "https://sloosh-77434-default-rtdb.firebaseio.com"
    private let knownUsersKey = "sloosh_messenger_known_users"

    private let legacyDeletedMessageIdsKey = "sloosh_messenger_deleted_message_ids"
    private let legacyOutboxKey = "sloosh_messenger_outbox_queue"
    private var accountScope: String { AuthRepository.shared.currentUser?.id ?? "guest" }
    private var deletedMessageIdsKey: String { "sloosh_messenger_deleted_message_ids_v2_\(accountScope)" }
    private var outboxKey: String { "sloosh_messenger_outbox_queue_v2_\(accountScope)" }

    private var cancellables = Set<AnyCancellable>()
    private var lastKnownUserId: String? = nil
    private var deletedMessageIds: Set<String> = []
    private var drainingChats = Set<String>()
    private var outboxQueue: [String: [ChatMessage]] = [:]
    private var hasUnreadIncomingByChat: [String: Bool] = [:]
    private var messagesMemoryCache: [String: [ChatMessage]] = [:]
    private var markedReadMessageIdsByChat: [String: Set<String>] = [:]
    private let diskPersistenceQueue = DispatchQueue(label: "sloosh.messenger.disk", qos: .utility)
    public let messageDeliveryPublisher = PassthroughSubject<(chatId: String, messageId: String, status: MessageDeliveryStatus), Never>()
    public let realtimeChatEventPublisher = PassthroughSubject<SlooshRealtimeChatEvent, Never>()
    public let realtimeChannelEventPublisher = PassthroughSubject<SlooshRealtimeChannelEvent, Never>()
    private var knownUserFetchedAt: [String: Date] = [:]
    private let userProfileFreshTTL: TimeInterval = 5 * 60
    private var lastProfileSyncAt: Date = .distantPast
    private var lastProfileSyncUserId: String?
    private var inFlightConversations: Task<Void, Never>?
    private var listGeneration = 0
    @Published private(set) var listState: MessengerListState = .idle
    public private(set) var activeChatId: String? = nil
    public private(set) var activeChannelId: String? = nil
    private var hasSeededChatNotificationBaseline: Bool = false
    private var hasSeededChannelNotificationBaseline: Bool = false
    private var knownNotifiedChatTimestamps: [String: Int64] = [:]
    private var knownNotifiedChannelTimestamps: [String: Int64] = [:]
    private var pollingTickCount: Int = 0

    public func setActiveChat(_ chatId: String) {
        activeChatId = chatId
    }

    public func clearActiveChat(_ chatId: String) {
        if activeChatId == chatId {
            activeChatId = nil
        }
    }

    public func setActiveChannel(_ channelId: String) {
        activeChannelId = channelId
    }

    public func clearActiveChannel(_ channelId: String) {
        if activeChannelId == channelId {
            activeChannelId = nil
        }
    }
    private var lastMonotonicTimestampMs: Int64 = {
        let stored = UserDefaults.standard.object(forKey: "sloosh_last_monotonic_ts") as? NSNumber
        return stored?.int64Value ?? 0
    }()
    private var serverClockOffsetMs: Int64 = 0

    public var totalUnreadCount: Int {
        conversations.reduce(0) { $0 + $1.unreadCount }
    }

    public func isMessageDeletedLocally(_ messageId: String) -> Bool {
        deletedMessageIds.contains(messageId)
    }

    public func markMessageAsDeletedLocally(_ messageId: String) {
        deletedMessageIds.insert(messageId)
        saveDeletedMessageIds()
    }

    private func loadDeletedMessageIds() {
        if let array = UserDefaults.standard.stringArray(forKey: deletedMessageIdsKey) {
            deletedMessageIds = Set(array)
        } else if let legacy = UserDefaults.standard.stringArray(forKey: legacyDeletedMessageIdsKey), accountScope != "guest" {
            deletedMessageIds = Set(legacy)
            saveDeletedMessageIds()
            UserDefaults.standard.removeObject(forKey: legacyDeletedMessageIdsKey)
        } else {
            deletedMessageIds = []
        }
    }

    private func saveDeletedMessageIds() {
        let array = Array(deletedMessageIds.suffix(1000))
        UserDefaults.standard.set(array, forKey: deletedMessageIdsKey)
    }

    public func isMessageInOutbox(chatId: String, messageId: String) -> Bool {
        outboxQueue[chatId]?.contains(where: { $0.id == messageId }) == true
    }

    private func loadOutboxFromDisk() {
        if let data = UserDefaults.standard.data(forKey: outboxKey),
           let decoded = try? JSONDecoder().decode([String: [ChatMessage]].self, from: data) {
            self.outboxQueue = decoded
        } else if let legacyData = UserDefaults.standard.data(forKey: legacyOutboxKey),
                  accountScope != "guest",
                  let decoded = try? JSONDecoder().decode([String: [ChatMessage]].self, from: legacyData) {
            self.outboxQueue = decoded
            saveOutboxToDisk()
            UserDefaults.standard.removeObject(forKey: legacyOutboxKey)
        } else {
            self.outboxQueue = [:]
        }
    }

    private func saveOutboxToDisk() {
        let snapshot = outboxQueue
        let key = outboxKey
        diskPersistenceQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter
    }()

    public func syncServerTime(from response: URLResponse?) {
        guard let httpResp = response as? HTTPURLResponse,
              let dateStr = (httpResp.allHeaderFields["Date"] ?? httpResp.allHeaderFields["date"]) as? String,
              let serverDate = Self.httpDateFormatter.date(from: dateStr) else {
            return
        }
        let serverMs = Int64(serverDate.timeIntervalSince1970 * 1000)
        let localMs = Int64(Date().timeIntervalSince1970 * 1000)
        let offset = serverMs - localMs
        if self.serverClockOffsetMs == 0 {
            self.serverClockOffsetMs = offset
        } else {
            self.serverClockOffsetMs = (self.serverClockOffsetMs * 3 + offset) / 4
        }
    }

    public func updateMonotonicBaseline(with observedTimestampMs: Int64) {
        if observedTimestampMs > lastMonotonicTimestampMs {
            lastMonotonicTimestampMs = observedTimestampMs
            UserDefaults.standard.set(observedTimestampMs, forKey: "sloosh_last_monotonic_ts")
        }
    }

    public func generateMonotonicTimestamp(after minimumTimestamp: Int64 = 0) -> Int64 {
        let calibratedNow = Int64(Date().timeIntervalSince1970 * 1000) + serverClockOffsetMs
        let safeTimestamp = max(calibratedNow, minimumTimestamp + 1, lastMonotonicTimestampMs + 1)
        lastMonotonicTimestampMs = safeTimestamp
        UserDefaults.standard.set(safeTimestamp, forKey: "sloosh_last_monotonic_ts")
        return safeTimestamp
    }

    public func clearSearchResults() {
        self.searchResults = []
    }

    private init() {
        let currentId = AuthRepository.shared.currentUser?.id ?? "guest"
        self.lastKnownUserId = currentId
        self.conversations = loadConversationsFromDisk(userId: currentId)
        self.subscribedChannels = loadSubscribedChannelsFromDisk(userId: currentId)
        self.publicChannels = loadPublicChannelsFromDisk()
        loadDeletedMessageIds()
        loadOutboxFromDisk()

        // Listen for network reconnection to drain outbox queue
        NetworkMonitor.shared.$isConnected
            .receive(on: RunLoop.main)
            .sink { [weak self] isConnected in
                if isConnected {
                    Task { [weak self] in
                        await self?.drainOutboxQueue()
                    }
                }
            }
            .store(in: &cancellables)

        // Subscribe to user account changes in AuthRepository
        AuthRepository.shared.$currentUser
            .receive(on: RunLoop.main)
            .sink { [weak self] newUser in
                self?.handleUserChanged(newUser: newUser)
            }
            .store(in: &cancellables)

        // Real-time WebSocket Messenger events (instant delivery, fallback polling remains intact)
        let rtClient = SlooshRealtimeClient.shared
        rtClient.chatEventPublisher
            .sink { [weak self] event in
                self?.handleRealtimeChatEvent(event)
            }
            .store(in: &cancellables)

        rtClient.channelEventPublisher
            .sink { [weak self] event in
                self?.handleRealtimeChannelEvent(event)
            }
            .store(in: &cancellables)

        rtClient.connectedPublisher
            .sink { [weak self] _ in
                guard let self else { return }
                let peerIds = self.conversations.map(\.peerUser.id)
                let chIds = self.subscribedChannels.map(\.id)
                if !peerIds.isEmpty { SlooshRealtimeClient.shared.subscribePresence(uids: peerIds) }
                if !chIds.isEmpty { SlooshRealtimeClient.shared.subscribeChannels(ids: chIds) }
                Task { [weak self] in
                    await self?.fetchConversations()
                    _ = await self?.fetchSubscribedChannels()
                }
            }
            .store(in: &cancellables)
    }

    private func handleRealtimeChatEvent(_ event: SlooshRealtimeChatEvent) {
        guard let currentUserId = AuthRepository.shared.currentUser?.id, !currentUserId.isEmpty else { return }
        let chatId = event.chatId
        guard SlooshRealtimeURLPolicy.isValidDirectChatId(chatId, uidA: event.senderUid, uidB: event.peerUid),
              event.senderUid == currentUserId || event.peerUid == currentUserId else {
            return
        }
        var list = loadMessagesFromDisk(chatId: chatId)

        switch event.action {
        case "message", "edit":
            if let dict = event.messageDict,
               let data = try? JSONSerialization.data(withJSONObject: dict),
               var decoded = try? JSONDecoder().decode(ChatMessage.self, from: data),
               decoded.senderId == event.senderUid,
               !isMessageDeletedLocally(decoded.id) {
                if decoded.deliveryStatus == nil {
                    decoded.deliveryStatus = .sent
                }
                updateMonotonicBaseline(with: decoded.timestampMs)
                let existingIndex = list.firstIndex(where: { $0.id == decoded.id })
                let wasAlreadyPresent = existingIndex != nil
                if let idx = existingIndex {
                    if event.action == "edit" {
                        list[idx].text = decoded.text
                        list[idx].isEdited = true
                    } else {
                        if list[idx].isRead == true { decoded.isRead = true }
                        list[idx] = decoded
                    }
                } else {
                    list.append(decoded)
                    list.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
                }
                saveMessagesToDisk(list, chatId: chatId)

                let isFromOther = decoded.senderId != currentUserId
                if isFromOther && event.action == "message" {
                    UserPresenceService.shared.endPeerTyping(chatId: chatId, peerUserId: decoded.senderId)
                }
                let previewText = event.conversationPreview ?? {
                    if let media = decoded.media { return "🎬 \(media.title)" }
                    if let party = decoded.watchParty { return "🍿 Смотреть вместе: \(party.title)" }
                    return decoded.text ?? ""
                }()

                var convs = self.conversations
                if let idx = convs.firstIndex(where: { $0.chatId == chatId }) {
                    let old = convs[idx]
                    let isNewerOrCurrent = decoded.timestampMs >= old.updatedAtMs
                    let nextUnread = (isFromOther && chatId != activeChatId && event.action == "message" && !wasAlreadyPresent)
                        ? max(1, old.unreadCount + 1)
                        : old.unreadCount
                    if !hasSeededChatNotificationBaseline {
                        for conv in convs {
                            if conv.chatId == chatId {
                                knownNotifiedChatTimestamps[conv.chatId] = max(knownNotifiedChatTimestamps[conv.chatId] ?? 0, min(old.updatedAtMs, max(0, decoded.timestampMs - 1)))
                            } else {
                                knownNotifiedChatTimestamps[conv.chatId] = max(knownNotifiedChatTimestamps[conv.chatId] ?? 0, conv.updatedAtMs)
                            }
                        }
                        hasSeededChatNotificationBaseline = true
                    }
                    convs[idx] = ChatConversation(
                        chatId: old.chatId,
                        peerUser: old.peerUser,
                        lastMessageText: isNewerOrCurrent ? previewText : old.lastMessageText,
                        unreadCount: nextUnread,
                        updatedAtMs: max(old.updatedAtMs, decoded.timestampMs)
                    )
                    convs.sort { $0.updatedAtMs > $1.updatedAtMs }
                    self.conversations = convs
                    saveConversationsToDisk(convs)
                    if isFromOther && event.action == "message" && !wasAlreadyPresent && decoded.type != .watchParty {
                        evaluateIncomingChatNotifications(conversations: convs, skipChatIds: [])
                    }
                } else if event.action == "message" {
                    Task { [weak self] in
                        await self?.fetchConversations()
                    }
                }
            }

        case "delete":
            if let messageId = event.messageId {
                markMessageAsDeletedLocally(messageId)
                list.removeAll { $0.id == messageId }
                saveMessagesToDisk(list, chatId: chatId)
                if let preview = event.conversationPreview {
                    var convs = self.conversations
                    if let idx = convs.firstIndex(where: { $0.chatId == chatId }) {
                        let old = convs[idx]
                        convs[idx] = ChatConversation(
                            chatId: old.chatId,
                            peerUser: old.peerUser,
                            lastMessageText: preview,
                            unreadCount: old.unreadCount,
                            updatedAtMs: list.last?.timestampMs ?? old.updatedAtMs
                        )
                        self.conversations = convs
                        saveConversationsToDisk(convs)
                    }
                }
            }

        case "reaction":
            if let messageId = event.messageId,
               let idx = list.firstIndex(where: { $0.id == messageId }) {
                var reactions = list[idx].reactions ?? [:]
                if let emoji = event.emoji, !emoji.isEmpty {
                    reactions[event.senderUid] = emoji
                } else {
                    reactions.removeValue(forKey: event.senderUid)
                }
                list[idx].reactions = reactions.isEmpty ? nil : reactions
                saveMessagesToDisk(list, chatId: chatId)
            }

        case "read":
            if event.senderUid != currentUserId {
                var changed = false
                let cutoff = event.readUpToMs ?? Int64.max
                for idx in list.indices {
                    if list[idx].senderId == currentUserId && list[idx].timestampMs <= cutoff && list[idx].isRead != true {
                        list[idx].isRead = true
                        changed = true
                    }
                }
                if changed {
                    saveMessagesToDisk(list, chatId: chatId)
                }
            }

        default:
            break
        }

        realtimeChatEventPublisher.send(event)
    }

    private func handleRealtimeChannelEvent(_ event: SlooshRealtimeChannelEvent) {
        let channelId = event.channelId
        var posts = loadChannelPostsFromDisk(channelId: channelId)

        switch event.action {
        case "post", "edit":
            if let dict = event.postDict,
               let data = try? JSONSerialization.data(withJSONObject: dict),
               let post = try? JSONDecoder().decode(ChannelPost.self, from: data) {
                if let idx = posts.firstIndex(where: { $0.id == post.id }) {
                    posts[idx] = post
                } else {
                    posts.append(post)
                    posts.sort { $0.timestampMs < $1.timestampMs }
                }
                saveChannelPostsToDisk(posts, channelId: channelId)
            }
        case "delete":
            posts.removeAll { $0.id == event.postId }
            saveChannelPostsToDisk(posts, channelId: channelId)
        case "reaction":
            if let idx = posts.firstIndex(where: { $0.id == event.postId }) {
                var reactions = posts[idx].reactions ?? [:]
                if let emoji = event.emoji, !emoji.isEmpty {
                    reactions[event.actorUid] = emoji
                } else {
                    reactions.removeValue(forKey: event.actorUid)
                }
                posts[idx].reactions = reactions.isEmpty ? nil : reactions
                saveChannelPostsToDisk(posts, channelId: channelId)
            }
        case "pin":
            for i in posts.indices {
                posts[i].isPinned = (posts[i].id == event.postId) ? true : false
            }
            saveChannelPostsToDisk(posts, channelId: channelId)
        default:
            break
        }

        realtimeChannelEventPublisher.send(event)
        if activeChannelId != channelId {
            Task { [weak self] in
                _ = await self?.fetchSubscribedChannels()
            }
        }
    }

    public func handleUserChanged(newUser: UserProfile?) {
        let newId = newUser?.id ?? "guest"
        guard newId != lastKnownUserId else { return }
        lastKnownUserId = newId

        listGeneration &+= 1
        listState = .idle
        inFlightConversations?.cancel()
        inFlightConversations = nil
        hasUnreadIncomingByChat.removeAll()
        messagesMemoryCache.removeAll()
        markedReadMessageIdsByChat.removeAll()
        lastProfileSyncAt = .distantPast
        lastProfileSyncUserId = nil
        activeChatId = nil
        activeChannelId = nil
        hasSeededChatNotificationBaseline = false
        hasSeededChannelNotificationBaseline = false
        knownNotifiedChatTimestamps.removeAll()
        knownNotifiedChannelTimestamps.removeAll()
        pollingTickCount = 0

        // Clear in-memory user-specific state & reload scoped data
        loadDeletedMessageIds()
        loadOutboxFromDisk()
        self.conversations = loadConversationsFromDisk(userId: newId)
        self.subscribedChannels = loadSubscribedChannelsFromDisk(userId: newId)
        self.searchResults = []

        if let user = newUser, !user.isAnonymous {
            Task {
                Task { await self.drainOutboxQueue() }
                await self.syncCurrentUserProfile(force: true)
                await self.fetchConversations()
            }
        } else {
            stopConversationsPolling()
        }
    }

    public func resetSessionForAccountChange() {
        stopConversationsPolling()
        listGeneration &+= 1
        listState = .idle
        inFlightConversations?.cancel()
        inFlightConversations = nil
        hasUnreadIncomingByChat.removeAll()
        messagesMemoryCache.removeAll()
        markedReadMessageIdsByChat.removeAll()
        knownUserFetchedAt.removeAll()
        lastProfileSyncAt = .distantPast
        lastProfileSyncUserId = nil
        activeChatId = nil
        activeChannelId = nil
        hasSeededChatNotificationBaseline = false
        hasSeededChannelNotificationBaseline = false
        knownNotifiedChatTimestamps.removeAll()
        knownNotifiedChannelTimestamps.removeAll()
        pollingTickCount = 0
        conversations = []
        subscribedChannels = []
        searchResults = []
        deletedMessageIds = []
        outboxQueue = [:]
        lastKnownUserId = "guest"
    }

    // MARK: - Disk Persistence (User-Scoped Instant Cold Start)

    public func saveConversationsToDisk(_ list: [ChatConversation], userId: String? = nil) {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        let key = "sloosh_messenger_conversations_v2_\(uid)"
        diskPersistenceQueue.async {
            if let data = try? JSONEncoder().encode(list) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    public func loadConversationsFromDisk(userId: String? = nil) -> [ChatConversation] {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        if let data = UserDefaults.standard.data(forKey: "sloosh_messenger_conversations_v2_\(uid)"),
           let list = try? JSONDecoder().decode([ChatConversation].self, from: data) {
            return list.sorted { $0.updatedAtMs > $1.updatedAtMs }
        }
        // Fallback migration from v1
        if let data1 = UserDefaults.standard.data(forKey: "sloosh_messenger_conversations_v1"),
           let list1 = try? JSONDecoder().decode([ChatConversation].self, from: data1), !list1.isEmpty {
            saveConversationsToDisk(list1, userId: uid)
            return list1.sorted { $0.updatedAtMs > $1.updatedAtMs }
        }
        return []
    }

    public func saveSubscribedChannelsToDisk(_ list: [ChannelModel], userId: String? = nil) {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "sloosh_messenger_subscribed_channels_v2_\(uid)")
        }
    }

    public func loadSubscribedChannelsFromDisk(userId: String? = nil) -> [ChannelModel] {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        if let data = UserDefaults.standard.data(forKey: "sloosh_messenger_subscribed_channels_v2_\(uid)"),
           let list = try? JSONDecoder().decode([ChannelModel].self, from: data) {
            return list.sorted { ($0.lastPostTimestampMs ?? $0.updatedAtMs) > ($1.lastPostTimestampMs ?? $1.updatedAtMs) }
        }
        // Fallback migration from v1
        if let data1 = UserDefaults.standard.data(forKey: "sloosh_messenger_subscribed_channels_v1"),
           let list1 = try? JSONDecoder().decode([ChannelModel].self, from: data1), !list1.isEmpty {
            let userChannels = list1.filter { $0.ownerId == uid || uid == "guest" }
            if !userChannels.isEmpty {
                saveSubscribedChannelsToDisk(userChannels, userId: uid)
                return userChannels.sorted { ($0.lastPostTimestampMs ?? $0.updatedAtMs) > ($1.lastPostTimestampMs ?? $1.updatedAtMs) }
            }
        }
        return []
    }

    public func savePublicChannelsToDisk(_ list: [ChannelModel]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "sloosh_messenger_public_channels_v2")
        }
    }

    public func loadPublicChannelsFromDisk() -> [ChannelModel] {
        guard let data = UserDefaults.standard.data(forKey: "sloosh_messenger_public_channels_v2"),
              let list = try? JSONDecoder().decode([ChannelModel].self, from: data) else {
            return []
        }
        return list.sorted { $0.subscriberCount > $1.subscriberCount }
    }

    public func saveChannelPostsToDisk(_ posts: [ChannelPost], channelId: String) {
        let key = "sloosh_channel_posts_v2_\(channelId)"
        if let data = try? JSONEncoder().encode(posts) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public func loadChannelPostsFromDisk(channelId: String) -> [ChannelPost] {
        let key = "sloosh_channel_posts_v2_\(channelId)"
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ChannelPost].self, from: data) else {
            return []
        }
        return list.sorted { $0.timestampMs < $1.timestampMs }
    }

    public func saveMessagesToDisk(_ messages: [ChatMessage], chatId: String, userId: String? = nil) {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        let key = "sloosh_messenger_messages_v2_\(uid)_\(chatId)"
        let sorted = messages
            .filter { !deletedMessageIds.contains($0.id) }
            .sorted { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        messagesMemoryCache[key] = sorted
        hasUnreadIncomingByChat[chatId] = sorted.contains(where: { $0.senderId != uid && $0.isRead != true })
        diskPersistenceQueue.async {
            if let data = try? JSONEncoder().encode(sorted) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    public func loadMessagesFromDisk(chatId: String, userId: String? = nil) -> [ChatMessage] {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        let key = "sloosh_messenger_messages_v2_\(uid)_\(chatId)"
        if let cached = messagesMemoryCache[key] {
            let filtered = cached.filter { !deletedMessageIds.contains($0.id) }
            hasUnreadIncomingByChat[chatId] = filtered.contains(where: { $0.senderId != uid && $0.isRead != true })
            return filtered
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ChatMessage].self, from: data) else {
            hasUnreadIncomingByChat[chatId] = false
            return []
        }
        let sorted = list
            .filter { !deletedMessageIds.contains($0.id) }
            .sorted { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        messagesMemoryCache[key] = sorted
        hasUnreadIncomingByChat[chatId] = sorted.contains(where: { $0.senderId != uid && $0.isRead != true })
        if let maxTs = sorted.map(\.timestampMs).max() {
            updateMonotonicBaseline(with: maxTs)
        }
        return sorted
    }

    // MARK: - Local Known Users Persistence

    public func saveLocalKnownUser(_ user: SlooshUser) {
        var current = getLocalKnownUsers()
        current[user.id] = user
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: knownUsersKey)
        }
    }

    public func getLocalKnownUsers() -> [String: SlooshUser] {
        guard let data = UserDefaults.standard.data(forKey: knownUsersKey),
              let dict = try? JSONDecoder().decode([String: SlooshUser].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func makeURL(path: String, token: String?) -> URL? {
        let safePath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        var urlString = "\(databaseBaseURL)/\(safePath).json"
        if let token, !token.isEmpty {
            urlString += "?auth=\(token)"
        }
        return URL(string: urlString)
    }

    public func makeURL(path: String) async -> URL? {
        let token = await AuthRepository.shared.ensureFreshToken()
        return makeURL(path: path, token: token)
    }

    // MARK: - Tag Management & Availability

    public func checkChannelTagAvailability(tag: String, excludingChannelId: String? = nil) async -> (isAvailable: Bool, message: String) {
        let clean = TagValidator.sanitize(tag)
        let validation = TagValidator.validate(clean)
        guard validation.isValid else {
            return (false, validation.message)
        }

        // Check local memory first
        if let existing = self.publicChannels.first(where: { $0.tag == clean }) ?? self.subscribedChannels.first(where: { $0.tag == clean }) {
            if let excl = excludingChannelId, existing.id == excl {
                return (true, "Текущий тег канала")
            }
            return (false, "Тег @\(clean) уже занят")
        }

        guard let url = await makeURL(path: "channelTags/\(clean)") else {
            return (true, "Тег доступен")
        }

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                return (true, "Тег свободен")
            }
            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return (true, "Тег свободен")
            } else {
                let occupantId = (try? JSONDecoder().decode(String.self, from: data)) ?? ""
                if let excl = excludingChannelId, occupantId == excl {
                    return (true, "Текущий тег канала")
                }
                return (false, "Тег @\(clean) уже занят")
            }
        } catch {
            return (true, "Тег свободен")
        }
    }

    public func checkUserTagAvailability(tag: String) async -> (isAvailable: Bool, message: String) {
        let clean = TagValidator.sanitize(tag)
        let currentUserId = AuthRepository.shared.currentUser?.id ?? ""
        let validation = TagValidator.validate(clean)
        guard validation.isValid else {
            return (false, validation.message)
        }

        guard let url = await makeURL(path: "userTags/\(clean)") else {
            return (true, "Тег доступен")
        }

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                return (true, "Тег свободен")
            }
            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return (true, "Тег свободен")
            }
            let occupantId = (try? JSONDecoder().decode(String.self, from: data)) ?? ""
            if occupantId == currentUserId {
                return (true, "Это ваш текущий тег")
            }
            return (false, "Тег @\(clean) уже занят")
        } catch {
            return (true, "Тег свободен")
        }
    }

    public func claimChannelTag(_ tag: String, channelId: String) async {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, let url = await makeURL(path: "channelTags/\(clean)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(channelId)
        _ = try? await URLSession.shared.data(for: req)
    }

    public func releaseChannelTag(_ tag: String) async {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, let url = await makeURL(path: "channelTags/\(clean)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: req)
    }

    @discardableResult
    public func claimUserTag(_ tag: String, userId: String) async -> Bool {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, let url = await makeURL(path: "userTags/\(clean)") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(userId)
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return false
        }
        return true
    }

    public func releaseUserTag(_ tag: String) async {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, let url = await makeURL(path: "userTags/\(clean)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: req)
    }

    // MARK: - Safe Channel Parsing & Tag Lookups

    public func decodeChannelModel(from data: Data, fallbackId: String? = nil) -> ChannelModel? {
        if var model = try? JSONDecoder().decode(ChannelModel.self, from: data) {
            if model.id.isEmpty, let fid = fallbackId { model.id = fid }
            return model
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return parseChannelDict(dict, fallbackId: fallbackId)
    }

    public func parseChannelDict(_ dict: [String: Any], fallbackId: String? = nil) -> ChannelModel? {
        let id = (dict["id"] as? String) ?? fallbackId ?? ""
        guard !id.isEmpty else { return nil }
        let name = (dict["name"] as? String) ?? ""
        let rawTag = (dict["tag"] as? String) ?? ""
        let tag: String
        if !rawTag.isEmpty {
            tag = TagValidator.sanitize(rawTag)
        } else {
            let nameTag = TagValidator.sanitize(name)
            if nameTag.count >= 3 {
                tag = nameTag
            } else {
                tag = "channel_\(id.prefix(6))"
            }
        }
        let description = (dict["description"] as? String) ?? ""
        let avatarEmoji = dict["avatarEmoji"] as? String
        let avatarUrl = dict["avatarUrl"] as? String
        let accentColorHex = dict["accentColorHex"] as? String
        let ownerId = (dict["ownerId"] as? String) ?? ""
        let ownerName = (dict["ownerName"] as? String) ?? ""
        let createdAtMs = (dict["createdAtMs"] as? NSNumber)?.int64Value ?? Int64(Date().timeIntervalSince1970 * 1000)
        let updatedAtMs = (dict["updatedAtMs"] as? NSNumber)?.int64Value ?? createdAtMs
        let subscriberCount = (dict["subscriberCount"] as? NSNumber)?.intValue ?? 1
        let pinnedPostId = dict["pinnedPostId"] as? String
        let isPublic = (dict["isPublic"] as? Bool) ?? true
        let lastPostText = dict["lastPostText"] as? String
        let lastPostTimestampMs = (dict["lastPostTimestampMs"] as? NSNumber)?.int64Value

        return ChannelModel(
            id: id,
            tag: tag,
            name: name,
            description: description,
            avatarEmoji: avatarEmoji,
            avatarUrl: avatarUrl,
            accentColorHex: accentColorHex,
            ownerId: ownerId,
            ownerName: ownerName,
            createdAtMs: createdAtMs,
            updatedAtMs: updatedAtMs,
            subscriberCount: subscriberCount,
            pinnedPostId: pinnedPostId,
            isPublic: isPublic,
            lastPostText: lastPostText,
            lastPostTimestampMs: lastPostTimestampMs
        )
    }

    public func lookupChannelByTag(_ tag: String) async -> ChannelModel? {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty else { return nil }

        // 1. Direct tag index lookup
        if let tagUrl = await makeURL(path: "channelTags/\(clean)"),
           let (data, resp) = try? await URLSession.shared.data(from: tagUrl),
           let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) {
            let rawString = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw = rawString, raw != "null" && !raw.isEmpty {
                let channelId = (try? JSONDecoder().decode(String.self, from: data)) ??
                    raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n\r\t"))
                if !channelId.isEmpty,
                   let chUrl = await makeURL(path: "channels/\(channelId)"),
                   let (chData, chResp) = try? await URLSession.shared.data(from: chUrl),
                   let httpChResp = chResp as? HTTPURLResponse, (200...299).contains(httpChResp.statusCode),
                   let model = decodeChannelModel(from: chData, fallbackId: channelId) {
                    return model
                }
            }
        }

        // 2. Direct channel id lookup if tag equals id
        if let chUrl = await makeURL(path: "channels/\(clean)"),
           let (chData, chResp) = try? await URLSession.shared.data(from: chUrl),
           let httpChResp = chResp as? HTTPURLResponse, (200...299).contains(httpChResp.statusCode),
           let model = decodeChannelModel(from: chData, fallbackId: clean) {
            return model
        }

        // 3. Search in local pools by tag OR by name
        if let found = self.publicChannels.first(where: {
            $0.tag.lowercased() == clean.lowercased() ||
            TagValidator.sanitize($0.name).lowercased() == clean.lowercased() ||
            $0.name.localizedCaseInsensitiveContains(clean)
        }) {
            return found
        }
        if let found = self.subscribedChannels.first(where: {
            $0.tag.lowercased() == clean.lowercased() ||
            TagValidator.sanitize($0.name).lowercased() == clean.lowercased() ||
            $0.name.localizedCaseInsensitiveContains(clean)
        }) {
            return found
        }

        return nil
    }

    public func lookupUserByTag(_ tag: String) async -> SlooshUser? {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty else { return nil }

        if let tagUrl = await makeURL(path: "userTags/\(clean)"),
           let (data, resp) = try? await URLSession.shared.data(from: tagUrl),
           let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) {
            let rawString = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw = rawString, raw != "null" && !raw.isEmpty {
                let userId = (try? JSONDecoder().decode(String.self, from: data)) ??
                    raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n\r\t"))
                if !userId.isEmpty {
                    if let user = getLocalKnownUsers()[userId] {
                        return user
                    }
                    if let pUrl = await makeURL(path: "user_profiles/\(userId)"),
                       let (pData, pResp) = try? await URLSession.shared.data(from: pUrl),
                       let httpPResp = pResp as? HTTPURLResponse, (200...299).contains(httpPResp.statusCode),
                       let user = try? JSONDecoder().decode(SlooshUser.self, from: pData) {
                        saveLocalKnownUser(user)
                        return user
                    }
                }
            }
        }

        return nil
    }

    public func fetchUser(userId: String, force: Bool = false) async -> SlooshUser? {
        guard !userId.isEmpty else { return nil }
        let cached = getLocalKnownUsers()[userId]
        if !force,
           let cached,
           let fetchedAt = knownUserFetchedAt[userId],
           Date().timeIntervalSince(fetchedAt) < userProfileFreshTTL {
            return cached
        }
        guard let pUrl = await makeURL(path: "user_profiles/\(userId)") else { return cached }
        guard let (pData, pResp) = try? await URLSession.shared.data(from: pUrl),
              let httpPResp = pResp as? HTTPURLResponse, (200...299).contains(httpPResp.statusCode),
              let user = try? JSONDecoder().decode(SlooshUser.self, from: pData) else {
            return cached
        }
        knownUserFetchedAt[userId] = Date()
        saveLocalKnownUser(user)
        return user
    }

    // MARK: - User Registration, Sanitized Sync & Channel Propagation


    public func syncCurrentUserProfile(force: Bool = false) async {
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous else { return }
        if !force && lastProfileSyncUserId == user.id && Date().timeIntervalSince(lastProfileSyncAt) < 30.0 {
            return
        }
        lastProfileSyncUserId = user.id
        lastProfileSyncAt = Date()

        // Auto-assign user tag from display title if tag is empty
        var effectiveTag = user.tag
        if effectiveTag == nil || effectiveTag?.isEmpty == true {
            let candidate = TagValidator.sanitize(user.displayTitle)
            if candidate.count >= 3 {
                effectiveTag = candidate
                let updatedUser = UserProfile(
                    id: user.id,
                    email: user.email,
                    displayName: user.displayName,
                    tag: candidate,
                    photoURL: user.photoURL,
                    isAnonymous: user.isAnonymous,
                    provider: user.provider,
                    idToken: user.idToken,
                    refreshToken: user.refreshToken,
                    createdAt: user.createdAt
                )
                AuthRepository.shared.saveUser(updatedUser)
            }
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let slooshUser = SlooshUser(
            id: user.id,
            displayName: user.displayTitle,
            tag: effectiveTag,
            avatarUrl: user.photoURL,
            isOnline: true,
            lastSeenMs: nowMs
        )

        // Save locally on device
        saveLocalKnownUser(slooshUser)

        if let tag = effectiveTag, !tag.isEmpty {
            await claimUserTag(tag, userId: user.id)
        }

        guard let body = try? JSONEncoder().encode(slooshUser) else { return }

        // 1. Save to public directory /user_profiles/{uid}.json (Sanitized, NO EMAIL!)
        if let url1 = await makeURL(path: "user_profiles/\(user.id)") {
            var req = URLRequest(url: url1)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            _ = try? await URLSession.shared.data(for: req)
        }

        // 2. Save under user branch /users/{uid}/profile.json
        if let url2 = await makeURL(path: "users/\(user.id)/profile") {
            var req = URLRequest(url: url2)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3. Save under public_users/{uid}.json
        if let url3 = await makeURL(path: "public_users/\(user.id)") {
            var req = URLRequest(url: url3)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            _ = try? await URLSession.shared.data(for: req)
        }

        // 4. Also push all owned channels to Firebase to ensure they exist on the server
        await syncOwnedChannelsToFirebase()
    }

    public func syncOwnedChannelsToFirebase() async {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }

        let myChannels = (self.subscribedChannels + self.publicChannels).filter { $0.ownerId == currentUser.id }
        var uniqueMap: [String: ChannelModel] = [:]
        for ch in myChannels {
            var mutable = ch
            // Auto-migrate synthetic tags to clean name tag if available
            if mutable.tag.hasPrefix("channel_") || mutable.tag.isEmpty {
                let nameTag = TagValidator.sanitize(mutable.name)
                if nameTag.count >= 3 {
                    mutable.tag = nameTag
                }
            }
            uniqueMap[mutable.id] = mutable
        }

        // Save updated channels locally
        let updatedSubs = self.subscribedChannels.map { uniqueMap[$0.id] ?? $0 }
        self.subscribedChannels = updatedSubs
        saveSubscribedChannelsToDisk(updatedSubs)

        let updatedPubs = self.publicChannels.map { uniqueMap[$0.id] ?? $0 }
        self.publicChannels = updatedPubs
        savePublicChannelsToDisk(updatedPubs)

        for (_, channel) in uniqueMap {
            let encodedData = try? JSONEncoder().encode(channel)

            // 1. Root /channels/{id}
            if let url = await makeURL(path: "channels/\(channel.id)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = encodedData
                _ = try? await URLSession.shared.data(for: req)
            }

            // 2. /public_channels/{id}
            if let url = await makeURL(path: "public_channels/\(channel.id)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = encodedData
                _ = try? await URLSession.shared.data(for: req)
            }

            // 3. /users/{uid}/channels/{id}
            if let url = await makeURL(path: "users/\(currentUser.id)/channels/\(channel.id)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = encodedData
                _ = try? await URLSession.shared.data(for: req)
            }

            // 4. Claim tag in /channelTags
            let clean = TagValidator.sanitize(channel.tag)
            if !clean.isEmpty {
                await claimChannelTag(clean, channelId: channel.id)
            }

            // 5. Also claim name tag if different and valid
            let cleanName = TagValidator.sanitize(channel.name)
            if !cleanName.isEmpty && cleanName != clean && cleanName.count >= 3 {
                await claimChannelTag(cleanName, channelId: channel.id)
            }

            // 6. Push all local channel posts to Firebase
            let posts = loadChannelPostsFromDisk(channelId: channel.id)
            for post in posts {
                let postData = try? JSONEncoder().encode(post)
                if let url = await makeURL(path: "channel_posts/\(channel.id)/\(post.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = postData
                    _ = try? await URLSession.shared.data(for: req)
                }
                if let url = await makeURL(path: "channels/\(channel.id)/posts/\(post.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = postData
                    _ = try? await URLSession.shared.data(for: req)
                }
                if let url = await makeURL(path: "public_channels/\(channel.id)/posts/\(post.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = postData
                    _ = try? await URLSession.shared.data(for: req)
                }
                if let url = await makeURL(path: "users/\(currentUser.id)/channel_posts/\(channel.id)/\(post.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = postData
                    _ = try? await URLSession.shared.data(for: req)
                }
                if let url = await makeURL(path: "users/\(currentUser.id)/channels/\(channel.id)/posts/\(post.id)") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = postData
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
        }
    }

    public func searchUsers(query: String, publishResults: Bool = true) async -> [SlooshUser] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if publishResults { self.searchResults = [] }
            return []
        }

        if publishResults { isLoading = true }
        defer { if publishResults { isLoading = false } }

        guard !Task.isCancelled else { return [] }
        await syncCurrentUserProfile()

        var allUsersMap: [String: SlooshUser] = [:]

        // 1. Direct tag lookup (ALWAYS check if cleanTag is valid)
        let cleanTag = TagValidator.sanitize(trimmed)
        if !cleanTag.isEmpty {
            if let directUser = await lookupUserByTag(cleanTag) {
                allUsersMap[directUser.id] = directUser
                saveLocalKnownUser(directUser)
            }
        }

        // 2. Local cached users
        let localUsers = getLocalKnownUsers()
        for (uId, user) in localUsers {
            allUsersMap[uId] = user
        }

        guard !Task.isCancelled else { return [] }

        // 3. Load profiles from /user_profiles.json
        if let profiles = await fetchUsersFromNode("user_profiles") {
            for p in profiles {
                allUsersMap[p.id] = p
                saveLocalKnownUser(p)
            }
        }

        guard !Task.isCancelled else { return [] }

        // 4. Load from /public_users.json
        if let pubUsers = await fetchUsersFromNode("public_users") {
            for u in pubUsers {
                if allUsersMap[u.id] == nil {
                    allUsersMap[u.id] = u
                    saveLocalKnownUser(u)
                }
            }
        }

        guard !Task.isCancelled else { return [] }

        // 5. Fallback /users.json
        if let users = await fetchUsersFromNode("users") {
            for u in users {
                if allUsersMap[u.id] == nil {
                    allUsersMap[u.id] = u
                    saveLocalKnownUser(u)
                }
            }
        }

        guard !Task.isCancelled else { return [] }

        // 6. Direct userTags query
        if let url = await makeURL(path: "userTags"),
           let (data, response) = try? await URLSession.shared.data(from: url),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null",
           let tagsDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (tKey, uVal) in tagsDict {
                let uId = (uVal as? String) ?? "\(uVal)"
                if !uId.isEmpty && uId != "null" && allUsersMap[uId] == nil {
                    if let user = await lookupUserByTag(tKey) {
                        allUsersMap[user.id] = user
                    }
                }
            }
        }

        let currentUserId = AuthRepository.shared.currentUser?.id ?? ""
        let queryLower = trimmed.lowercased()

        let matched = allUsersMap.values.filter { slooshUser in
            let nameMatch = slooshUser.displayName.localizedCaseInsensitiveContains(queryLower)
            let tagMatch = slooshUser.tag?.localizedCaseInsensitiveContains(queryLower) == true ||
                (!cleanTag.isEmpty && slooshUser.tag?.localizedCaseInsensitiveContains(cleanTag) == true)
            return nameMatch || tagMatch
        }

        let results = matched.map { user -> SlooshUser in
            if user.id == currentUserId && !user.displayName.contains("(Вы)") {
                return SlooshUser(
                    id: user.id,
                    displayName: "\(user.displayName) (Вы)",
                    tag: user.tag,
                    avatarUrl: user.avatarUrl,
                    isOnline: user.isOnline,
                    lastSeenMs: user.lastSeenMs
                )
            }
            return user
        }

        let finalArray = Array(results).sorted { u1, u2 in
            if u1.id == currentUserId { return true }
            if u2.id == currentUserId { return false }
            return u1.displayName < u2.displayName
        }

        guard !Task.isCancelled else { return [] }
        if publishResults { self.searchResults = finalArray }
        return finalArray
    }

    private func fetchUsersFromNode(_ nodeName: String) async -> [SlooshUser]? {
        guard let url = await makeURL(path: nodeName) else { return nil }

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                return nil
            }

            if data.isEmpty || String(data: data, encoding: .utf8) == "null" {
                return nil
            }

            guard let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }

            var results: [SlooshUser] = []
            for (key, val) in jsonObject {
                guard let dict = val as? [String: Any] else { continue }

                let sourceDict: [String: Any]
                if let profileDict = dict["profile"] as? [String: Any] {
                    sourceDict = profileDict
                } else {
                    sourceDict = dict
                }

                let id = (sourceDict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? key
                let displayName = (sourceDict["displayName"] as? String)
                    ?? (sourceDict["name"] as? String)
                    ?? ""
                let tag = sourceDict["tag"] as? String
                let avatarUrl = sourceDict["avatarUrl"] as? String
                let isOnline = (sourceDict["isOnline"] as? Bool) ?? (sourceDict["presence"] as? [String: Any])?["isOnline"] as? Bool ?? false
                let lastSeenMs = (sourceDict["lastSeenMs"] as? NSNumber)?.int64Value ?? ((sourceDict["presence"] as? [String: Any])?["lastSeenMs"] as? NSNumber)?.int64Value

                if !displayName.isEmpty || tag != nil {
                    let user = SlooshUser(
                        id: id,
                        displayName: displayName,
                        tag: tag,
                        avatarUrl: avatarUrl,
                        isOnline: isOnline,
                        lastSeenMs: lastSeenMs
                    )
                    results.append(user)
                }
            }
            return results
        } catch {
            return nil
        }
    }

    // MARK: - Conversations

    private var conversationsPollingTask: Task<Void, Never>?

    public func startConversationsPolling() {
        guard conversationsPollingTask == nil else { return }
        conversationsPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let policy = NetworkMonitor.shared.adaptivePolicy
                let baseInterval = SlooshRealtimeClient.shared.isConnected
                    ? max(25.0, policy.messengerPollIntervalSeconds * 6.0)
                    : max(2.5, policy.messengerPollIntervalSeconds)
                let sleepNs = UInt64(baseInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
                if Task.isCancelled { break }
                guard NetworkMonitor.shared.isConnected else { continue }
                guard let self else { break }
                await self.fetchConversations()
                self.pollingTickCount += 1
                if !self.hasSeededChannelNotificationBaseline || self.pollingTickCount % max(1, policy.channelPollEveryNTicks) == 0 {
                    _ = await self.fetchSubscribedChannels()
                }
            }
        }
    }

    public func stopConversationsPolling() {
        conversationsPollingTask?.cancel()
        conversationsPollingTask = nil
    }

    private func reconcileConversations(data: Data, baseline: [ChatConversation], targetUserId: String) throws -> [ChatConversation] {
        struct RawChatEntry: Codable {
            let chatId: String
            let peerUser: SlooshUser
            let lastMessageText: String
            let unreadCount: Int?
            let updatedAtMs: Int64
        }

        let chatsDict = try JSONDecoder().decode([String: RawChatEntry]?.self, from: data) ?? [:]
        let previousConvs = self.conversations
        let remote: [ChatConversation] = chatsDict.values.map { raw -> ChatConversation in
            let hasUnreadIncoming: Bool
            if let memo = self.hasUnreadIncomingByChat[raw.chatId] {
                hasUnreadIncoming = memo
            } else {
                let cachedMsgs = self.loadMessagesFromDisk(chatId: raw.chatId, userId: targetUserId)
                hasUnreadIncoming = cachedMsgs.contains(where: { $0.senderId != targetUserId && $0.isRead != true })
            }
            let serverUnread = raw.unreadCount ?? 0
            let finalUnread = serverUnread > 0 ? serverUnread : (hasUnreadIncoming ? 1 : 0)

            return ChatConversation(
                chatId: raw.chatId,
                peerUser: raw.peerUser,
                lastMessageText: raw.lastMessageText,
                unreadCount: finalUnread,
                updatedAtMs: raw.updatedAtMs
            )
        }

        var list: [ChatConversation] = MessengerTimelinePolicy.reconcile(
            baseline: baseline, current: previousConvs, remote: remote,
            pending: { self.outboxQueue[$0.chatId]?.isEmpty == false }
        )
        for index in list.indices {
            let item = list[index]
            guard let pending = outboxQueue[item.chatId]?.last,
                  pending.timestampMs > item.updatedAtMs,
                  let local = previousConvs.first(where: { $0.chatId == item.chatId }) else { continue }
            list[index] = local
        }
        list.sort { lhs, rhs in
            if lhs.updatedAtMs == rhs.updatedAtMs { return lhs.id < rhs.id }
            return lhs.updatedAtMs > rhs.updatedAtMs
        }
        return list
    }

    func retryConversations() async {
        if listState == .failed { listState = .loading }
        await fetchConversations()
    }

    public func fetchConversations() async {
        if let existing = inFlightConversations {
            await existing.value
            return
        }

        let generation = listGeneration
        let task = Task<Void, Never> { [weak self] in
            guard let self, self.listGeneration == generation, !Task.isCancelled else { return }
            guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
                if !self.conversations.isEmpty {
                    self.conversations = []
                }
                return
            }
            let targetUserId = currentUser.id

            if self.conversations.isEmpty {
                let disk = self.loadConversationsFromDisk(userId: targetUserId)
                if !disk.isEmpty {
                    self.conversations = disk
                }
            }

            let baseline = self.conversations
            if self.listState == .idle { self.listState = .loading }
            guard let url = await self.makeURL(path: "user_chats/\(targetUserId)"),
                  !Task.isCancelled, self.listGeneration == generation else {
                if self.listGeneration == generation { self.listState = .failed }
                return
            }
            do {
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled, AuthRepository.shared.currentUser?.id == targetUserId else { return }
                self.syncServerTime(from: response)
                guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                    AppDiagnostics.shared.log("[Messenger] list http=\((response as? HTTPURLResponse)?.statusCode ?? 0)")
                    self.listState = .failed
                    return
                }

                let previousConvs = self.conversations
                let list = try self.reconcileConversations(data: data, baseline: baseline, targetUserId: targetUserId)
                if self.listState != .ready {
                    AppDiagnostics.shared.log("[Messenger] list ready count=\(list.count)")
                    self.listState = .ready
                }
                if list != previousConvs {
                    self.conversations = list
                    self.saveConversationsToDisk(list, userId: targetUserId)
                }

                // Check for new incoming Watch Party invite
                var watchPartyHandledChatIds: Set<String> = []
                for item in list {
                    if item.unreadCount > 0 && (item.lastMessageText.contains("Смотреть вместе") || item.lastMessageText.contains("Приглашение")) {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1000) + self.serverClockOffsetMs
                        let notificationKey = "sloosh_watch_party_notified_\(targetUserId)"
                        var notified = UserDefaults.standard.dictionary(forKey: notificationKey) ?? [:]
                        let lastNotified = (notified[item.chatId] as? NSNumber)?.int64Value ?? 0
                        guard item.updatedAtMs > lastNotified,
                              WatchPartyInviteNotificationPolicy.isFresh(timestampMs: item.updatedAtMs, nowMs: nowMs),
                              let partyURL = await self.makeURL(path: "chats/\(item.chatId)/watch_party") else { continue }
                        var partyRequest = URLRequest(url: partyURL)
                        partyRequest.timeoutInterval = 4
                        partyRequest.cachePolicy = .reloadIgnoringLocalCacheData
                        guard let (partyData, partyResponse) = try? await URLSession.shared.data(for: partyRequest),
                              let http = partyResponse as? HTTPURLResponse, http.statusCode == 200,
                              let party = try? JSONDecoder().decode(WatchPartySession.self, from: partyData),
                              party.status == .active, party.hostUid == item.peerUser.id,
                              party.guestUid == nil,
                              WatchPartyInviteNotificationPolicy.isFresh(
                                timestampMs: party.createdAtMs,
                                nowMs: Int64(Date().timeIntervalSince1970 * 1000) + self.serverClockOffsetMs
                              ),
                              AuthRepository.shared.currentUser?.id == targetUserId else { continue }
                        // Another overlapping refresh may already have displayed this invitation.
                        notified = UserDefaults.standard.dictionary(forKey: notificationKey) ?? [:]
                        if item.updatedAtMs > ((notified[item.chatId] as? NSNumber)?.int64Value ?? 0) {
                            notified[item.chatId] = NSNumber(value: item.updatedAtMs)
                            UserDefaults.standard.set(notified, forKey: notificationKey)
                            watchPartyHandledChatIds.insert(item.chatId)
                            let senderName = item.peerUser.displayTitle
                            let targetChatId = item.chatId
                            ToastManager.shared.showMessengerNotification(
                                dedupeKey: "watch_party_\(party.id)",
                                senderName: senderName,
                                preview: "Приглашает к совместному просмотру",
                                badgeText: "Вместе",
                                avatar: ToastAvatar(
                                    source: item.peerUser.avatarUrl,
                                    fallbackText: senderName,
                                    isChannel: false,
                                    isOnline: item.peerUser.isCurrentlyOnline
                                ),
                                priority: .urgent,
                                duration: 8.0,
                                actionLabel: "Войти",
                                action: { [weak self] in
                                    guard AuthRepository.shared.currentUser?.id == targetUserId else { return }
                                    if let self, let idx = self.conversations.firstIndex(where: { $0.chatId == targetChatId }) {
                                        let old = self.conversations[idx]
                                        self.conversations[idx] = ChatConversation(
                                            chatId: old.chatId,
                                            peerUser: old.peerUser,
                                            lastMessageText: old.lastMessageText,
                                            unreadCount: 0,
                                            updatedAtMs: old.updatedAtMs
                                        )
                                    }
                                    WatchPartyRepository.shared.acceptInviteFromChat(partyId: party.id, chatId: targetChatId)
                                }
                            )
                        }
                    }
                }

                // Умные внутриприложенческие уведомления о новых входящих сообщениях (без спама на старте)
                self.evaluateIncomingChatNotifications(
                    conversations: list,
                    skipChatIds: watchPartyHandledChatIds
                )

                for item in list where item.peerUser.lastSeenMs != nil &&
                    UserPresenceService.shared.getCachedPresence(userId: item.peerUser.id) == nil {
                    UserPresenceService.shared.updateCache(
                        userId: item.peerUser.id,
                        isOnline: item.peerUser.isCurrentlyOnline,
                        lastSeenMs: item.peerUser.lastSeenMs
                    )
                }
                SlooshRealtimeClient.shared.subscribePresence(uids: list.map(\.peerUser.id))
            } catch {
                guard !Task.isCancelled, self.listGeneration == generation else { return }
                self.listState = .failed
                AppDiagnostics.shared.log("[Messenger] list failed code=\((error as NSError).code)")
            }
        }
        inFlightConversations = task
        await task.value
        if generation == listGeneration { inFlightConversations = nil }
    }

    // MARK: - Messages

    public func getOrCreateChatId(peerUserId: String) -> String {
        guard let currentUserId = AuthRepository.shared.currentUser?.id else { return UUID().uuidString }
        return [currentUserId, peerUserId].sorted().joined(separator: "_")
    }

    /// False means the snapshot was unavailable. Never replace history with an
    /// empty list on a transport or decoding error. A JSON null is a real empty chat.
    func refreshMessages(chatId: String) async -> Bool {
        let uid = accountScope
        guard !chatId.isEmpty, uid != "guest", NetworkMonitor.shared.isConnected else { return false }
        let baseline = loadMessagesFromDisk(chatId: chatId)
        guard let url = await makeURL(path: "chats/\(chatId)/messages"),
              !Task.isCancelled, accountScope == uid else { return false }

        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled, accountScope == uid else { return false }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                AppDiagnostics.shared.log("[Messenger] history http=\((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return false
            }
            syncServerTime(from: response)
            let decoded = try JSONDecoder().decode([String: ChatMessage]?.self, from: data) ?? [:]
            let current = loadMessagesFromDisk(chatId: chatId)
            let read = Set(current.lazy.filter { $0.isRead == true }.map(\.id))
            let remote = decoded.values.compactMap { row -> ChatMessage? in
                guard !isMessageDeletedLocally(row.id) else { return nil }
                var item = row
                item.deliveryStatus = .sent
                if read.contains(row.id) { item.isRead = true }
                return item
            }
            var merged: [ChatMessage] = MessengerTimelinePolicy.reconcile(
                baseline: baseline, current: current, remote: remote,
                pending: { $0.deliveryStatus == .sending || $0.deliveryStatus == .failed ||
                    self.isMessageInOutbox(chatId: chatId, messageId: $0.id) }
            )
            merged.sort { lhs, rhs in
                if lhs.timestampMs == rhs.timestampMs { return lhs.id < rhs.id }
                return lhs.timestampMs < rhs.timestampMs
            }

            if let latest = merged.last { updateMonotonicBaseline(with: latest.timestampMs) }
            if merged != current { saveMessagesToDisk(merged, chatId: chatId) }
            return true
        } catch {
            if !Task.isCancelled { AppDiagnostics.shared.log("[Messenger] history failed code=\((error as NSError).code)") }
            return false
        }
    }

    // MARK: - Read Receipts (isRead Sync)

    func markMessagesAsRead(chatId: String, peerUserId: String) {
        guard let currentUserId = AuthRepository.shared.currentUser?.id,
              NetworkMonitor.shared.isConnected, activeChatId == chatId else { return }
        let messages = loadMessagesFromDisk(chatId: chatId)

        var alreadyMarked = markedReadMessageIdsByChat[chatId] ?? []
        let unreadIncoming = messages.filter {
            $0.senderId == peerUserId && $0.isRead != true && !alreadyMarked.contains($0.id)
        }
        guard !unreadIncoming.isEmpty else { return }

        var patchPayload: [String: Bool] = [:]
        for msg in unreadIncoming {
            alreadyMarked.insert(msg.id)
            patchPayload["\(msg.id)/isRead"] = true
        }
        markedReadMessageIdsByChat[chatId] = alreadyMarked

        if let currentConvIdx = conversations.firstIndex(where: { $0.chatId == chatId }) {
            let old = conversations[currentConvIdx]
            if old.unreadCount != 0 {
                let updatedConv = ChatConversation(
                    chatId: old.chatId,
                    peerUser: old.peerUser,
                    lastMessageText: old.lastMessageText,
                    unreadCount: 0,
                    updatedAtMs: old.updatedAtMs
                )
                conversations[currentConvIdx] = updatedConv
                saveConversationsToDisk(conversations)
            }
        }

        // Single token fetch + parallel atomic PATCH for read receipts and unreadCount reset
        let patchData = !patchPayload.isEmpty ? (try? JSONSerialization.data(withJSONObject: patchPayload)) : nil
        Task {
            let token = await AuthRepository.shared.ensureFreshToken()
            guard accountScope == currentUserId else { return }
            let patchUrl = makeURL(path: "chats/\(chatId)/messages", token: token)
            let unreadUrl = makeURL(path: "user_chats/\(currentUserId)/\(chatId)/unreadCount", token: token)

            async let patchTask: Bool = {
                guard let patchData, let patchUrl else { return false }
                var req = URLRequest(url: patchUrl)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                guard let (_, response) = try? await URLSession.shared.data(for: req),
                      let http = response as? HTTPURLResponse else { return false }
                return (200...299).contains(http.statusCode)
            }()
            async let unreadTask: Void = {
                guard let unreadUrl else { return }
                var req = URLRequest(url: unreadUrl)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = "0".data(using: .utf8)
                _ = try? await URLSession.shared.data(for: req)
            }()
            let (saved, _) = await (patchTask, unreadTask)
            guard accountScope == currentUserId else { return }
            let ids = Set(unreadIncoming.map(\.id))
            markedReadMessageIdsByChat[chatId]?.subtract(ids)
            guard saved else { return }
            var latest = loadMessagesFromDisk(chatId: chatId)
            for i in latest.indices where ids.contains(latest[i].id) { latest[i].isRead = true }
            saveMessagesToDisk(latest, chatId: chatId)
        }

        let maxReadTs = unreadIncoming.map(\.timestampMs).max() ?? Int64(Date().timeIntervalSince1970 * 1000)
        SlooshRealtimeClient.shared.sendChatEvent(
            chatId: chatId,
            peerUid: peerUserId,
            action: "read",
            readUpToMs: maxReadTs
        )
    }

    public func sendMessage(
        toPeerUser peerUser: SlooshUser,
        message: ChatMessage
    ) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }

        let chatId = getOrCreateChatId(peerUserId: peerUser.id)

        guard message.senderId == currentUser.id, message.receiverId == peerUser.id else { return false }
        if message.type == .text && !MessengerTimelinePolicy.canSend(message.text ?? "") { return false }

        var sendingMessage = message
        if sendingMessage.deliveryStatus == nil {
            sendingMessage.deliveryStatus = .sending
        }

        // 1. Optimistic local update with strictly guaranteed monotonic timestamp
        var currentMessages = loadMessagesFromDisk(chatId: chatId)
        let maxDiskTs = currentMessages.map(\.timestampMs).max() ?? 0
        if sendingMessage.timestampMs <= maxDiskTs {
            let safeTs = generateMonotonicTimestamp(after: maxDiskTs)
            sendingMessage.timestampMs = safeTs
        } else {
            updateMonotonicBaseline(with: sendingMessage.timestampMs)
        }

        if let idx = currentMessages.firstIndex(where: { $0.id == sendingMessage.id }) {
            currentMessages[idx] = sendingMessage
        } else {
            currentMessages.append(sendingMessage)
        }
        currentMessages.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        saveMessagesToDisk(currentMessages, chatId: chatId)

        let previewText: String
        if let media = sendingMessage.media {
            previewText = "🎬 \(media.title)"
        } else if let party = sendingMessage.watchParty {
            previewText = "🍿 Смотреть вместе: \(party.title)"
        } else {
            previewText = sendingMessage.text ?? ""
        }

        let updatedConv = ChatConversation(
            chatId: chatId,
            peerUser: peerUser,
            lastMessageText: previewText,
            unreadCount: 0,
            updatedAtMs: sendingMessage.timestampMs
        )
        var convs = self.conversations
        if let idx = convs.firstIndex(where: { $0.chatId == chatId }) {
            convs[idx] = updatedConv
        } else {
            convs.insert(updatedConv, at: 0)
        }
        convs.sort { $0.updatedAtMs > $1.updatedAtMs }
        self.conversations = convs
        saveConversationsToDisk(convs)

        // 2. Add to outbox queue
        if outboxQueue[chatId] == nil {
            outboxQueue[chatId] = []
        }
        outboxQueue[chatId]?.removeAll(where: { $0.id == sendingMessage.id })
        outboxQueue[chatId]?.append(sendingMessage)
        saveOutboxToDisk()

        // 3. Attempt posting to Firebase
        Task { await drainChat(chatId, peerUser: peerUser) }
        return true
    }

    public func sendMessage(
        toPeerUser peerUser: SlooshUser,
        text: String? = nil,
        mediaPayload: MediaCardPayload? = nil,
        replyToId: String? = nil
    ) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }
        let messageType: MessageType = (mediaPayload != nil) ? .media : .text
        let chatId = getOrCreateChatId(peerUserId: peerUser.id)
        let lastDiskTs = loadMessagesFromDisk(chatId: chatId).map(\.timestampMs).max() ?? 0
        let monotonicTs = generateMonotonicTimestamp(after: lastDiskTs)
        let msgId = "msg_\(monotonicTs)_\(UUID().uuidString.prefix(8).lowercased())"

        let message = ChatMessage(
            id: msgId,
            senderId: currentUser.id,
            receiverId: peerUser.id,
            type: messageType,
            text: text,
            media: mediaPayload,
            timestampMs: monotonicTs,
            replyToId: replyToId,
            deliveryStatus: .sending
        )
        return await sendMessage(toPeerUser: peerUser, message: message)
    }

    public func sendWatchPartyInvite(
        toPeerUser peerUser: SlooshUser,
        party: WatchPartySession,
        mode: String? = nil
    ) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }
        let chatId = party.chatId ?? getOrCreateChatId(peerUserId: peerUser.id)
        let lastDiskTs = loadMessagesFromDisk(chatId: chatId).map(\.timestampMs).max() ?? 0
        let monotonicTs = generateMonotonicTimestamp(after: lastDiskTs)
        let msgId = "msg_\(monotonicTs)_\(UUID().uuidString.prefix(8).lowercased())"

        let payload = WatchPartyInvitePayload(
            partyId: party.id,
            chatId: chatId,
            mediaId: party.mediaId,
            mediaType: party.mediaType,
            title: party.title,
            posterUrl: party.posterUrl,
            season: party.season,
            episode: party.episode,
            translationName: party.translationName,
            status: party.status,
            mode: mode
        )

        let messageText = (mode == "swipe")
            ? "Подобрать фильм вдвоём"
            : "Приглашение к совместному просмотру"

        let message = ChatMessage(
            id: msgId,
            senderId: currentUser.id,
            receiverId: peerUser.id,
            type: .watchParty,
            text: messageText,
            media: nil,
            watchParty: payload,
            timestampMs: monotonicTs,
            deliveryStatus: .sending
        )
        return await sendMessage(toPeerUser: peerUser, message: message)
    }

    // Keep parallel writes within a message, but serialize a burst per chat.
    // Reconnection, foregrounding and tapping retry can all wake the same queue.
    private func drainChat(_ chatId: String, peerUser: SlooshUser?) async {
        let uid = accountScope
        let key = uid + "|" + chatId
        guard uid != "guest", drainingChats.insert(key).inserted else { return }
        defer { drainingChats.remove(key) }
        while accountScope == uid, NetworkMonitor.shared.isConnected, !Task.isCancelled,
              let next = outboxQueue[chatId]?.first(where: { $0.deliveryStatus != .failed && $0.senderId == uid }) {
            await attemptPostMessage(chatId: chatId, message: next, peerUser: peerUser)
            if outboxQueue[chatId]?.contains(where: { $0.id == next.id && $0.deliveryStatus != .failed }) == true {
                break
            }
        }
    }

    private func attemptPostMessage(
        chatId: String,
        message: ChatMessage,
        peerUser: SlooshUser?
    ) async {
        // If offline, leave in outbox as .sending
        guard NetworkMonitor.shared.isConnected else {
            return
        }

        // Retry up to 3 times with snappy backoff
        var success = false
        for attempt in 0..<3 {
            if attempt > 0 {
                let delayNs: UInt64 = attempt == 1 ? 450_000_000 : 1_200_000_000
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, accountScope == message.senderId,
                  isMessageInOutbox(chatId: chatId, messageId: message.id) else { return }
            success = await postMessageToFirebase(chatId: chatId, message: message, peerUser: peerUser)
            guard accountScope == message.senderId, isMessageInOutbox(chatId: chatId, messageId: message.id) else { return }
            if success {
                break
            }
            if !NetworkMonitor.shared.isConnected {
                return
            }
        }

        if success {
            // Remove from outbox
            outboxQueue[chatId]?.removeAll(where: { $0.id == message.id })
            saveOutboxToDisk()

            // Update status to .sent in cache + disk and notify open chat immediately
            var diskMsgs = loadMessagesFromDisk(chatId: chatId)
            if let idx = diskMsgs.firstIndex(where: { $0.id == message.id }) {
                diskMsgs[idx].deliveryStatus = .sent
                saveMessagesToDisk(diskMsgs, chatId: chatId)
            }
            messageDeliveryPublisher.send((chatId: chatId, messageId: message.id, status: .sent))
        } else {
            if NetworkMonitor.shared.isConnected {
                var diskMsgs = loadMessagesFromDisk(chatId: chatId)
                if let idx = diskMsgs.firstIndex(where: { $0.id == message.id }) {
                    diskMsgs[idx].deliveryStatus = .failed
                    saveMessagesToDisk(diskMsgs, chatId: chatId)
                }
                if let outIdx = outboxQueue[chatId]?.firstIndex(where: { $0.id == message.id }) {
                    outboxQueue[chatId]?[outIdx].deliveryStatus = .failed
                    saveOutboxToDisk()
                }
                messageDeliveryPublisher.send((chatId: chatId, messageId: message.id, status: .failed))
            }
        }
    }

    public func retrySendMessage(chatId: String, messageId: String, peerUser: SlooshUser) async {
        var diskMsgs = loadMessagesFromDisk(chatId: chatId)
        guard let idx = diskMsgs.firstIndex(where: { $0.id == messageId }) else { return }
        diskMsgs[idx].deliveryStatus = .sending
        let messageToRetry = diskMsgs[idx]
        saveMessagesToDisk(diskMsgs, chatId: chatId)

        if outboxQueue[chatId] == nil {
            outboxQueue[chatId] = []
        }
        outboxQueue[chatId]?.removeAll(where: { $0.id == messageId })
        outboxQueue[chatId]?.append(messageToRetry)
        saveOutboxToDisk()

        await drainChat(chatId, peerUser: peerUser)
    }

    public func drainOutboxQueue() async {
        guard NetworkMonitor.shared.isConnected else { return }
        let uid = accountScope
        for chatId in Array(outboxQueue.keys) {
            guard accountScope == uid, NetworkMonitor.shared.isConnected else { return }
            guard let peerId = outboxQueue[chatId]?.first?.receiverId else { continue }
            let peer = conversations.first(where: { $0.chatId == chatId })?.peerUser
                ?? getLocalKnownUsers()[peerId]
            await drainChat(chatId, peerUser: peer)
        }
    }

    public func postMessageToFirebase(
        chatId: String,
        message: ChatMessage,
        peerUser: SlooshUser? = nil
    ) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }
        let token = await AuthRepository.shared.ensureFreshToken()
        guard currentUser.id == accountScope, message.senderId == currentUser.id,
              let msgUrl = makeURL(path: "chats/\(chatId)/messages/\(message.id)", token: token) else { return false }

        do {
            let msgData = try JSONEncoder().encode(message)
            var msgRequest = URLRequest(url: msgUrl)
            msgRequest.httpMethod = "PUT"
            msgRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            msgRequest.httpBody = msgData

            // Build sender & receiver conversation metadata requests upfront so all 3 RTDB writes run in 1 parallel RTT.
            var senderRequest: URLRequest? = nil
            var receiverRequest: URLRequest? = nil

            let latest = conversations.first { $0.chatId == chatId }?.updatedAtMs ?? 0
            let newerQueued = outboxQueue[chatId]?.contains {
                $0.timestampMs > message.timestampMs && $0.deliveryStatus == .sending
            } == true
            if let peerUser, message.timestampMs >= latest || newerQueued {
                let previewText: String
                if let media = message.media {
                    previewText = "🎬 \(media.title)"
                } else if let party = message.watchParty {
                    previewText = "🍿 Смотреть вместе: \(party.title)"
                } else {
                    previewText = message.text ?? ""
                }

                var peerDict: [String: Any] = [
                    "id": peerUser.id,
                    "displayName": peerUser.displayName,
                    "avatarUrl": peerUser.avatarUrl ?? ""
                ]
                if let tag = peerUser.tag {
                    peerDict["tag"] = tag
                }

                let senderEntry: [String: Any] = [
                    "chatId": chatId,
                    "peerUser": peerDict,
                    "lastMessageText": previewText,
                    "unreadCount": 0,
                    "updatedAtMs": message.timestampMs
                ]

                if let senderUrl = makeURL(path: "user_chats/\(currentUser.id)/\(chatId)", token: token),
                   let senderBody = try? JSONSerialization.data(withJSONObject: senderEntry) {
                    var req = URLRequest(url: senderUrl)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = senderBody
                    senderRequest = req
                }

                var currentDict: [String: Any] = [
                    "id": currentUser.id,
                    "displayName": currentUser.displayTitle,
                    "avatarUrl": currentUser.photoURL ?? ""
                ]
                if let tag = currentUser.tag {
                    currentDict["tag"] = tag
                }

                let receiverEntry: [String: Any] = [
                    "chatId": chatId,
                    "peerUser": currentDict,
                    "lastMessageText": previewText,
                    "unreadCount": 1,
                    "updatedAtMs": message.timestampMs
                ]

                if let receiverUrl = makeURL(path: "user_chats/\(peerUser.id)/\(chatId)", token: token),
                   let receiverBody = try? JSONSerialization.data(withJSONObject: receiverEntry) {
                    var req = URLRequest(url: receiverUrl)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = receiverBody
                    receiverRequest = req
                }
            }

            async let msgResult: (Data, URLResponse) = URLSession.shared.data(for: msgRequest)
            let capturedSenderReq = senderRequest
            let capturedReceiverReq = receiverRequest
            async let senderMetaTask: Void = {
                guard let req = capturedSenderReq else { return }
                _ = try? await URLSession.shared.data(for: req)
            }()
            async let receiverMetaTask: Void = {
                guard let req = capturedReceiverReq else { return }
                _ = try? await URLSession.shared.data(for: req)
            }()

            let (_, response) = try await msgResult
            syncServerTime(from: response)
            _ = await (senderMetaTask, receiverMetaTask)

            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                return false
            }

            if accountScope == currentUser.id, let peer = peerUser {
                let preview: String = {
                    if let media = message.media { return "🎬 \(media.title)" }
                    if let party = message.watchParty { return "🍿 Смотреть вместе: \(party.title)" }
                    return message.text ?? ""
                }()
                var deliveredCopy = message
                deliveredCopy.deliveryStatus = .sent
                SlooshRealtimeClient.shared.sendChatEvent(
                    chatId: chatId,
                    peerUid: peer.id,
                    action: "message",
                    messageId: message.id,
                    message: deliveredCopy,
                    conversationPreview: preview
                )
            }
            return true
        } catch {
            AppDiagnostics.shared.log("MessengerRepository postMessageToFirebase error: \(error.localizedDescription)")
            return false
        }
    }

    public func editMessage(
        chatId: String,
        message: ChatMessage,
        peerUser: SlooshUser
    ) async -> Bool {
        let uid = accountScope
        guard message.senderId == uid, message.receiverId == peerUser.id,
              let text = message.text, MessengerTimelinePolicy.canSend(text),
              NetworkMonitor.shared.isConnected,
              let url = await makeURL(path: "chats/\(chatId)/messages/\(message.id)"),
              accountScope == uid else { return false }
        // Editing text must not overwrite reactions, read receipts or delivery state.
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "PATCH"
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "isEdited": true])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              accountScope == uid else { return false }

        var currentMessages = loadMessagesFromDisk(chatId: chatId)
        guard let index = currentMessages.firstIndex(where: { $0.id == message.id }) else { return false }
        currentMessages[index].text = text
        currentMessages[index].isEdited = true
        saveMessagesToDisk(currentMessages, chatId: chatId)
        let isLatest = currentMessages.last?.id == message.id
        if isLatest {
            let preview = text
            var convs = self.conversations
            if let idx = convs.firstIndex(where: { $0.chatId == chatId }) {
                let old = convs[idx]
                convs[idx] = ChatConversation(
                    chatId: old.chatId,
                    peerUser: old.peerUser,
                    lastMessageText: preview,
                    unreadCount: old.unreadCount,
                    updatedAtMs: old.updatedAtMs
                )
                self.conversations = convs
                saveConversationsToDisk(convs)
            }
        }
        SlooshRealtimeClient.shared.sendChatEvent(
            chatId: chatId, peerUid: peerUser.id, action: "edit", messageId: message.id,
            message: currentMessages[index], conversationPreview: isLatest ? text : nil
        )
        if isLatest {
            Task {
                let token = await AuthRepository.shared.ensureFreshToken()
                guard accountScope == uid, loadMessagesFromDisk(chatId: chatId).last == currentMessages[index] else { return }
                await withTaskGroup(of: Void.self) { group in
                    for user in [uid, peerUser.id] {
                        guard let url = makeURL(path: "user_chats/\(user)/\(chatId)/lastMessageText", token: token) else { continue }
                        group.addTask {
                            var preview = URLRequest(url: url)
                            preview.httpMethod = "PUT"
                            preview.httpBody = try? JSONEncoder().encode(text)
                            preview.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            _ = try? await URLSession.shared.data(for: preview)
                        }
                    }
                }
            }
        }
        return true
    }

    @discardableResult
    public func forwardMessage(
        _ source: ChatMessage,
        fromAuthorName: String?,
        toPeerUsers recipients: [SlooshUser]
    ) async -> Int {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return 0 }
        guard !recipients.isEmpty else { return 0 }

        let cleanForwardName = fromAuthorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveForwardName = (cleanForwardName?.isEmpty == false) ? cleanForwardName : nil

        // WatchParty sessions are bound to their original chat; forward them as a movie card or text preview cleanly.
        let forwardType: MessageType
        let forwardText: String?
        let forwardMedia: MediaCardPayload?
        if source.type == .watchParty, let party = source.watchParty {
            forwardType = .media
            forwardText = nil
            forwardMedia = MediaCardPayload(
                mediaId: party.mediaId,
                type: party.mediaType,
                title: party.title,
                posterUrl: party.posterUrl,
                season: party.season,
                episode: party.episode,
                translationName: party.translationName
            )
        } else {
            forwardType = source.type
            forwardText = source.text
            forwardMedia = source.media
        }

        var sentCount = 0
        for peer in recipients {
            let chatId = getOrCreateChatId(peerUserId: peer.id)
            let lastDiskTs = loadMessagesFromDisk(chatId: chatId).map(\.timestampMs).max() ?? 0
            let ts = generateMonotonicTimestamp(after: lastDiskTs)
            let msgId = "msg_\(ts)_\(UUID().uuidString.prefix(8).lowercased())"
            let forwarded = ChatMessage(
                id: msgId,
                senderId: currentUser.id,
                receiverId: peer.id,
                type: forwardType,
                text: forwardText,
                media: forwardMedia,
                watchParty: nil,
                timestampMs: ts,
                replyToId: nil,
                reactions: nil,
                isEdited: false,
                isRead: false,
                deliveryStatus: .sending,
                forwardedFromName: source.forwardedFromName ?? effectiveForwardName
            )
            if await sendMessage(toPeerUser: peer, message: forwarded) {
                sentCount += 1
            }
        }
        return sentCount
    }

    @discardableResult
    public func forwardChannelPost(
        _ post: ChannelPost,
        fromChannelName: String,
        toPeerUsers recipients: [SlooshUser]
    ) async -> Int {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return 0 }
        guard !recipients.isEmpty else { return 0 }

        let forwardType: MessageType = (post.media != nil) ? .media : .text
        let cleanChannelName = fromChannelName.trimmingCharacters(in: .whitespacesAndNewlines)

        var sentCount = 0
        for peer in recipients {
            let chatId = getOrCreateChatId(peerUserId: peer.id)
            let lastDiskTs = loadMessagesFromDisk(chatId: chatId).map(\.timestampMs).max() ?? 0
            let ts = generateMonotonicTimestamp(after: lastDiskTs)
            let msgId = "msg_\(ts)_\(UUID().uuidString.prefix(8).lowercased())"
            let forwarded = ChatMessage(
                id: msgId,
                senderId: currentUser.id,
                receiverId: peer.id,
                type: forwardType,
                text: post.text,
                media: post.media,
                watchParty: nil,
                timestampMs: ts,
                replyToId: nil,
                reactions: nil,
                isEdited: false,
                isRead: false,
                deliveryStatus: .sending,
                forwardedFromName: cleanChannelName.isEmpty ? nil : cleanChannelName
            )
            if await sendMessage(toPeerUser: peer, message: forwarded) {
                sentCount += 1
            }
        }
        return sentCount
    }

    public func toggleChatMessageReaction(chatId: String, messageId: String, emoji: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }
        var currentMessages = loadMessagesFromDisk(chatId: chatId)
        var isRemoving = false
        if let idx = currentMessages.firstIndex(where: { $0.id == messageId }) {
            var reactions = currentMessages[idx].reactions ?? [:]
            isRemoving = (reactions[currentUser.id] == emoji)
            if isRemoving {
                reactions.removeValue(forKey: currentUser.id)
            } else {
                reactions[currentUser.id] = emoji
            }
            currentMessages[idx].reactions = reactions.isEmpty ? nil : reactions
            saveMessagesToDisk(currentMessages, chatId: chatId)
        }

        if let reactionUrl = await makeURL(path: "chats/\(chatId)/messages/\(messageId)/reactions/\(currentUser.id)") {
            var req = URLRequest(url: reactionUrl)
            if isRemoving {
                req.httpMethod = "DELETE"
            } else {
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONEncoder().encode(emoji)
            }
            _ = try? await URLSession.shared.data(for: req)
        }

        if let peerUid = inferPeerUidForReaction(chatId: chatId, selfUid: currentUser.id) {
            SlooshRealtimeClient.shared.sendChatEvent(
                chatId: chatId,
                peerUid: peerUid,
                action: "reaction",
                messageId: messageId,
                emoji: isRemoving ? "" : emoji
            )
        }

        return true
    }

    private func inferPeerUidForReaction(chatId: String, selfUid: String) -> String? {
        if chatId.hasPrefix("\(selfUid)_") {
            let r = String(chatId.dropFirst(selfUid.count + 1))
            return r.isEmpty ? nil : r
        }
        if chatId.hasSuffix("_\(selfUid)") {
            let r = String(chatId.dropLast(selfUid.count + 1))
            return r.isEmpty ? nil : r
        }
        return nil
    }

    // MARK: - Message Deletion

    @MainActor
    public func removeConversationLocally(chatId: String) {
        self.conversations.removeAll(where: { $0.chatId == chatId })
        saveConversationsToDisk(self.conversations)
    }

    @MainActor
    public func deleteChat(chatId: String, peerUserId: String, deleteForEveryone: Bool = true) async -> Bool {
        guard let currentUserId = AuthRepository.shared.currentUser?.id, !currentUserId.isEmpty else { return false }

        // 1. Помечаем все сообщения чата как удалённые локально
        let cached = loadMessagesFromDisk(chatId: chatId)
        for msg in cached {
            markMessageAsDeletedLocally(msg.id)
        }

        // 2. Удаляем из памяти и локального диска
        self.conversations.removeAll(where: { $0.chatId == chatId })
        saveConversationsToDisk(self.conversations)

        // 3. Очищаем локальные сообщения и очередь отправки
        saveMessagesToDisk([], chatId: chatId)
        markedReadMessageIdsByChat.removeValue(forKey: chatId)
        outboxQueue.removeValue(forKey: chatId)
        saveOutboxToDisk()

        // 4-5. Удаляем чат параллельно с одним токеном
        let token = await AuthRepository.shared.ensureFreshToken()
        var paths = ["user_chats/\(currentUserId)/\(chatId)"]
        if deleteForEveryone {
            paths.append("user_chats/\(peerUserId)/\(chatId)")
            paths.append("chats/\(chatId)")
        }
        await withTaskGroup(of: Void.self) { group in
            for path in paths {
                if let url = makeURL(path: path, token: token) {
                    group.addTask {
                        var req = URLRequest(url: url)
                        req.httpMethod = "DELETE"
                        _ = try? await URLSession.shared.data(for: req)
                    }
                }
            }
        }

        return true
    }

    public func deleteMessage(
        chatId: String,
        messageId: String,
        peerUser: SlooshUser
    ) async {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }

        markMessageAsDeletedLocally(messageId)

        var currentMessages = loadMessagesFromDisk(chatId: chatId)
        currentMessages.removeAll(where: { $0.id == messageId })
        saveMessagesToDisk(currentMessages, chatId: chatId)
        outboxQueue[chatId]?.removeAll(where: { $0.id == messageId })
        saveOutboxToDisk()

        // Если в чате не осталось сообщений — удаляем сам диалог полностью!
        if currentMessages.isEmpty {
            _ = await deleteChat(chatId: chatId, peerUserId: peerUser.id, deleteForEveryone: true)
            return
        }

        let lastMsg = currentMessages.last
        let previewText: String
        if let media = lastMsg?.media {
            previewText = "🎬 \(media.title)"
        } else if let party = lastMsg?.watchParty {
            previewText = "🍿 Смотреть вместе: \(party.title)"
        } else {
            previewText = lastMsg?.text ?? ""
        }
        let lastTimestamp = lastMsg?.timestampMs ?? Int64(Date().timeIntervalSince1970 * 1000)

        let updatedConv = ChatConversation(
            chatId: chatId,
            peerUser: peerUser,
            lastMessageText: previewText,
            unreadCount: 0,
            updatedAtMs: lastTimestamp
        )
        var convs = self.conversations
        if let idx = convs.firstIndex(where: { $0.chatId == chatId }) {
            convs[idx] = updatedConv
        }
        self.conversations = convs
        saveConversationsToDisk(convs)

        let token = await AuthRepository.shared.ensureFreshToken()
        let encodedPreview = try? JSONEncoder().encode(previewText)
        let msgUrl = makeURL(path: "chats/\(chatId)/messages/\(messageId)", token: token)
        let senderUrl = makeURL(path: "user_chats/\(currentUser.id)/\(chatId)/lastMessageText", token: token)
        let receiverUrl = makeURL(path: "user_chats/\(peerUser.id)/\(chatId)/lastMessageText", token: token)

        await withTaskGroup(of: Void.self) { group in
            if let msgUrl {
                group.addTask {
                    var req = URLRequest(url: msgUrl)
                    req.httpMethod = "DELETE"
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
            if let senderUrl, let encodedPreview {
                group.addTask {
                    var req = URLRequest(url: senderUrl)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = encodedPreview
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
            if let receiverUrl, let encodedPreview {
                group.addTask {
                    var req = URLRequest(url: receiverUrl)
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = encodedPreview
                    _ = try? await URLSession.shared.data(for: req)
                }
            }
        }

        SlooshRealtimeClient.shared.sendChatEvent(
            chatId: chatId,
            peerUid: peerUser.id,
            action: "delete",
            messageId: messageId,
            conversationPreview: previewText
        )
    }

    // MARK: - Channel Creation & Management

    public func createChannel(
        name: String,
        description: String = "",
        tag: String,
        avatarUrl: String? = nil,
        accentColorHex: String? = "#FF9F0A"
    ) async -> ChannelModel? {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return nil
        }

        let cleanTag = TagValidator.sanitize(tag)
        let validation = TagValidator.validate(cleanTag)
        guard validation.isValid else { return nil }

        // Check availability
        let check = await checkChannelTagAvailability(tag: cleanTag)
        guard check.isAvailable else { return nil }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let channelId = "ch_\(now)_\(UUID().uuidString.prefix(6).lowercased())"
        let creatorName = currentUser.displayTitle

        let channel = ChannelModel(
            id: channelId,
            tag: cleanTag,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            avatarEmoji: nil,
            avatarUrl: avatarUrl,
            accentColorHex: accentColorHex,
            ownerId: currentUser.id,
            ownerName: creatorName,
            createdAtMs: now,
            updatedAtMs: now,
            subscriberCount: 1,
            pinnedPostId: nil,
            isPublic: true,
            lastPostText: nil,
            lastPostTimestampMs: nil
        )

        // 1. Optimistically insert into subscribedChannels & publicChannels & disk cache
        var currentSubscribed = self.subscribedChannels
        currentSubscribed.insert(channel, at: 0)
        self.subscribedChannels = currentSubscribed
        saveSubscribedChannelsToDisk(currentSubscribed)

        var currentPublic = self.publicChannels
        if !currentPublic.contains(where: { $0.id == channel.id }) {
            currentPublic.insert(channel, at: 0)
            self.publicChannels = currentPublic
            savePublicChannelsToDisk(currentPublic)
        }

        // 2. Claim tag index
        await claimChannelTag(cleanTag, channelId: channelId)

        // 3. Firebase REST Calls
        let encodedData = try? JSONEncoder().encode(channel)

        // 3a. PUT /channels/{channelId}.json
        if let channelUrl = await makeURL(path: "channels/\(channelId)") {
            var req = URLRequest(url: channelUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = encodedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3b. PUT /public_channels/{channelId}.json
        if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
            var req = URLRequest(url: pubUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = encodedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3c. PUT /users/{userId}/channels/{channelId}.json (Guaranteed write permission)
        if let userChanUrl = await makeURL(path: "users/\(currentUser.id)/channels/\(channelId)") {
            var req = URLRequest(url: userChanUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = encodedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3d. PUT /user_channel_subscriptions/{userId}/{channelId}.json
        let subscription = ChannelSubscription(
            channelId: channelId,
            channel: channel,
            subscribedAtMs: now,
            isMuted: false
        )
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)") {
            var req = URLRequest(url: subUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(subscription)
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3e. PUT /channel_subscribers/{channelId}/{userId}.json
        if let subscriberUrl = await makeURL(path: "channel_subscribers/\(channelId)/\(currentUser.id)") {
            var req = URLRequest(url: subscriberUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let subPayload: [String: Any] = ["subscribedAtMs": now]
            req.httpBody = try? JSONSerialization.data(withJSONObject: subPayload)
            _ = try? await URLSession.shared.data(for: req)
        }

        return channel
    }

    public func updateChannelMetadata(channel: ChannelModel, oldTag: String? = nil) async -> Bool {
        var updated = channel
        updated.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

        if let old = oldTag, !old.isEmpty && old != updated.tag {
            await releaseChannelTag(old)
            await claimChannelTag(updated.tag, channelId: updated.id)
        }

        // 1. Optimistic update
        var subs = self.subscribedChannels
        if let sIdx = subs.firstIndex(where: { $0.id == channel.id }) {
            subs[sIdx] = updated
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs)
        }

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channel.id }) {
            pubs[pIdx] = updated
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        let updatedData = try? JSONEncoder().encode(updated)

        // 2. PUT /channels/{channelId}.json
        if let channelUrl = await makeURL(path: "channels/\(channel.id)") {
            var req = URLRequest(url: channelUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = updatedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3. PUT /public_channels/{channelId}.json
        if let pubUrl = await makeURL(path: "public_channels/\(channel.id)") {
            var req = URLRequest(url: pubUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = updatedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 4. PUT /users/{ownerId}/channels/{channelId}.json
        if let userChanUrl = await makeURL(path: "users/\(channel.ownerId)/channels/\(channel.id)") {
            var req = URLRequest(url: userChanUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = updatedData
            _ = try? await URLSession.shared.data(for: req)
        }

        // 5. PUT /user_channel_subscriptions/{ownerId}/{channelId}/channel.json
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(channel.ownerId)/\(channel.id)/channel") {
            var req = URLRequest(url: subUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = updatedData
            _ = try? await URLSession.shared.data(for: req)
        }

        return true
    }

    public func deleteChannel(channelId: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return false
        }

        let existingTag = subscribedChannels.first(where: { $0.id == channelId })?.tag
            ?? publicChannels.first(where: { $0.id == channelId })?.tag

        // 1. Remove from local collections and disk caches
        self.subscribedChannels.removeAll(where: { $0.id == channelId })
        saveSubscribedChannelsToDisk(self.subscribedChannels)

        self.publicChannels.removeAll(where: { $0.id == channelId })
        savePublicChannelsToDisk(self.publicChannels)

        saveChannelPostsToDisk([], channelId: channelId)

        // 2. REST deletions
        Task {
            if let tag = existingTag, !tag.isEmpty {
                await releaseChannelTag(tag)
            }

            // DELETE /channels/{channelId}.json
            if let channelUrl = await makeURL(path: "channels/\(channelId)") {
                var req = URLRequest(url: channelUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }

            // DELETE /public_channels/{channelId}.json
            if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
                var req = URLRequest(url: pubUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }

            // DELETE /users/{userId}/channels/{channelId}.json
            if let userChanUrl = await makeURL(path: "users/\(currentUser.id)/channels/\(channelId)") {
                var req = URLRequest(url: userChanUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }

            // DELETE /channel_posts/{channelId}.json
            if let postsUrl = await makeURL(path: "channel_posts/\(channelId)") {
                var req = URLRequest(url: postsUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }

            // DELETE /channel_subscribers/{channelId}.json
            if let subsUrl = await makeURL(path: "channel_subscribers/\(channelId)") {
                var req = URLRequest(url: subsUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }

            // DELETE /user_channel_subscriptions/{userId}/{channelId}.json
            if let userSubUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)") {
                var req = URLRequest(url: userSubUrl)
                req.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: req)
            }
        }

        return true
    }

    // MARK: - Channel Subscriptions & Discovery

    public func isSubscribed(channelId: String) -> Bool {
        return subscribedChannels.contains(where: { $0.id == channelId })
    }

    public func fetchSubscribedChannels() async -> [ChannelModel] {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return self.subscribedChannels
        }

        if self.subscribedChannels.isEmpty {
            self.subscribedChannels = loadSubscribedChannelsFromDisk(userId: currentUser.id)
        }

        var combinedMap: [String: ChannelModel] = [:]
        // Pre-fill with cached channels owned by this user
        for ch in self.subscribedChannels where ch.ownerId == currentUser.id {
            combinedMap[ch.id] = ch
        }

        // 1. Fetch user subscriptions from /user_channel_subscriptions/{userId}.json
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)"),
           let (data, response) = try? await URLSession.shared.data(from: subUrl),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null",
           let subDict = try? JSONDecoder().decode([String: ChannelSubscription].self, from: data) {
            for (chId, sub) in subDict {
                if let ch = sub.channel {
                    combinedMap[ch.id] = ch
                } else if !chId.isEmpty {
                    if let direct = await lookupChannelByTag(chId) {
                        combinedMap[direct.id] = direct
                    }
                }
            }
        }

        // 2. Fetch owned channels from /users/{userId}/channels.json
        if let ownedUrl = await makeURL(path: "users/\(currentUser.id)/channels"),
           let (ownedData, ownedResp) = try? await URLSession.shared.data(from: ownedUrl),
           let httpOwnedResp = ownedResp as? HTTPURLResponse, (200...299).contains(httpOwnedResp.statusCode),
           !ownedData.isEmpty && String(data: ownedData, encoding: .utf8) != "null" {
            if let ownedDict = try? JSONDecoder().decode([String: ChannelModel].self, from: ownedData) {
                for (_, ch) in ownedDict {
                    combinedMap[ch.id] = ch
                }
            } else if let rawDict = (try? JSONSerialization.jsonObject(with: ownedData)) as? [String: Any] {
                for (chId, val) in rawDict {
                    if let chDict = val as? [String: Any],
                       let ch = parseChannelDict(chDict, fallbackId: chId) {
                        combinedMap[ch.id] = ch
                    }
                }
            }
        }

        // 3. Fetch from /channels.json and find any channels owned by this user
        if let allChannelsUrl = await makeURL(path: "channels"),
           let (channelsData, resp2) = try? await URLSession.shared.data(from: allChannelsUrl),
           let httpResp2 = resp2 as? HTTPURLResponse, (200...299).contains(httpResp2.statusCode),
           !channelsData.isEmpty && String(data: channelsData, encoding: .utf8) != "null",
           let rawDict = (try? JSONSerialization.jsonObject(with: channelsData)) as? [String: Any] {
            for (chId, val) in rawDict {
                if let chDict = val as? [String: Any],
                   let ch = parseChannelDict(chDict, fallbackId: chId) {
                    if ch.ownerId == currentUser.id || combinedMap[ch.id] != nil {
                        combinedMap[ch.id] = ch
                    }
                }
            }
        }

        let sorted = Array(combinedMap.values).sorted { ($0.lastPostTimestampMs ?? $0.updatedAtMs) > ($1.lastPostTimestampMs ?? $1.updatedAtMs) }
        self.subscribedChannels = sorted
        saveSubscribedChannelsToDisk(sorted, userId: currentUser.id)
        self.evaluateIncomingChannelNotifications(channels: sorted, currentUserId: currentUser.id)
        return sorted
    }

    // MARK: - Внутриприложенческие уведомления мессенджера (личные чаты и каналы)

    private func evaluateIncomingChatNotifications(
        conversations: [ChatConversation],
        skipChatIds: Set<String>
    ) {
        if !hasSeededChatNotificationBaseline {
            for item in conversations {
                knownNotifiedChatTimestamps[item.chatId] = max(knownNotifiedChatTimestamps[item.chatId] ?? 0, item.updatedAtMs)
            }
            hasSeededChatNotificationBaseline = true
            return
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000) + serverClockOffsetMs
        let maxAgeMs: Int64 = 15 * 60 * 1000

        for item in conversations {
            let prevTs = knownNotifiedChatTimestamps[item.chatId] ?? 0
            knownNotifiedChatTimestamps[item.chatId] = max(prevTs, item.updatedAtMs)

            guard item.unreadCount > 0,
                  item.updatedAtMs > prevTs,
                  !skipChatIds.contains(item.chatId),
                  item.chatId != activeChatId,
                  nowMs - item.updatedAtMs < maxAgeMs else {
                continue
            }

            let peer = item.peerUser
            let preview = Self.formatNotificationPreview(item.lastMessageText, fallback: "Новое сообщение")
            ToastManager.shared.showMessengerNotification(
                dedupeKey: "dm_\(item.chatId)_\(item.updatedAtMs)",
                senderName: peer.displayTitle,
                preview: preview,
                badgeText: "сейчас",
                avatar: ToastAvatar(
                    source: peer.avatarUrl,
                    fallbackText: peer.displayTitle,
                    isChannel: false,
                    isOnline: UserPresenceService.shared.getCachedPresence(userId: peer.id)?.isOnline ?? peer.isCurrentlyOnline
                ),
                priority: .high,
                duration: 5.0,
                action: {
                    DeepLinkManager.shared.openChat(peer)
                }
            )
        }
    }

    private func evaluateIncomingChannelNotifications(channels: [ChannelModel], currentUserId: String) {
        if !hasSeededChannelNotificationBaseline {
            for ch in channels {
                let ts = ch.lastPostTimestampMs ?? ch.updatedAtMs
                knownNotifiedChannelTimestamps[ch.id] = max(knownNotifiedChannelTimestamps[ch.id] ?? 0, ts)
            }
            hasSeededChannelNotificationBaseline = true
            return
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000) + serverClockOffsetMs
        let maxAgeMs: Int64 = 15 * 60 * 1000

        for ch in channels {
            let latestTs = ch.lastPostTimestampMs ?? 0
            let prevTs = knownNotifiedChannelTimestamps[ch.id] ?? 0
            knownNotifiedChannelTimestamps[ch.id] = max(prevTs, latestTs)

            guard latestTs > prevTs,
                  latestTs > 0,
                  ch.ownerId != currentUserId,
                  !isChannelMuted(channelId: ch.id),
                  ch.id != activeChannelId,
                  nowMs - latestTs < maxAgeMs else {
                continue
            }

            let preview = Self.formatNotificationPreview(ch.lastPostText ?? "", fallback: "Новая публикация в канале")
            ToastManager.shared.showMessengerNotification(
                dedupeKey: "ch_\(ch.id)_\(latestTs)",
                senderName: ch.name,
                preview: preview,
                badgeText: "Канал",
                avatar: ToastAvatar(
                    source: ch.avatarUrl,
                    fallbackText: ch.avatarEmoji ?? ch.name,
                    isChannel: true,
                    isOnline: false
                ),
                priority: .high,
                duration: 5.2,
                action: {
                    DeepLinkManager.shared.openChannel(ch)
                }
            )
        }
    }

    private static func formatNotificationPreview(_ raw: String, fallback: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public func fetchPublicChannels(query: String? = nil) async -> [ChannelModel] {
        if self.publicChannels.isEmpty {
            self.publicChannels = loadPublicChannelsFromDisk()
        }

        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var directMatch: ChannelModel? = nil

        let cleanTag = TagValidator.sanitize(trimmed)
        if !cleanTag.isEmpty {
            directMatch = await lookupChannelByTag(cleanTag)
        }

        var combinedPool: [String: ChannelModel] = [:]
        for ch in self.publicChannels {
            combinedPool[ch.id] = ch
        }
        for ch in self.subscribedChannels {
            combinedPool[ch.id] = ch
        }
        if let direct = directMatch {
            combinedPool[direct.id] = direct
        }

        // 1. Fetch from /channels.json
        if let url = await makeURL(path: "channels"),
           let (data, response) = try? await URLSession.shared.data(from: url),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null" {
            if let rawDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for (chId, val) in rawDict {
                    if let channelDict = val as? [String: Any],
                       let model = parseChannelDict(channelDict, fallbackId: chId) {
                        combinedPool[model.id] = model
                    }
                }
            } else if let rawArray = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                for channelDict in rawArray {
                    if let model = parseChannelDict(channelDict) {
                        combinedPool[model.id] = model
                    }
                }
            }
        }

        // 2. Fetch from /public_channels.json
        if let url = await makeURL(path: "public_channels"),
           let (data, response) = try? await URLSession.shared.data(from: url),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null" {
            if let rawDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for (chId, val) in rawDict {
                    if let channelDict = val as? [String: Any],
                       let model = parseChannelDict(channelDict, fallbackId: chId) {
                        combinedPool[model.id] = model
                    }
                }
            }
        }

        // 3. Scan all users in /users.json to discover channels created by any user
        if let url = await makeURL(path: "users"),
           let (data, response) = try? await URLSession.shared.data(from: url),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null",
           let usersDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (_, userVal) in usersDict {
                guard let userObj = userVal as? [String: Any] else { continue }
                if let userChannels = userObj["channels"] as? [String: Any] {
                    for (chId, chanVal) in userChannels {
                        if let chanDict = chanVal as? [String: Any],
                           let model = parseChannelDict(chanDict, fallbackId: chId) {
                            combinedPool[model.id] = model
                        }
                    }
                }
            }
        }

        // 4. Fetch from /channelTags.json to resolve all indexed channels
        if let url = await makeURL(path: "channelTags"),
           let (data, response) = try? await URLSession.shared.data(from: url),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           !data.isEmpty && String(data: data, encoding: .utf8) != "null",
           let tagsDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (tagKey, val) in tagsDict {
                let chanId = (val as? String) ?? "\(val)"
                if !chanId.isEmpty && chanId != "null" && combinedPool[chanId] == nil {
                    if let direct = await lookupChannelByTag(tagKey) {
                        combinedPool[direct.id] = direct
                    }
                }
            }
        }

        let allPublic = Array(combinedPool.values).sorted { $0.subscriberCount > $1.subscriberCount }
        self.publicChannels = allPublic
        savePublicChannelsToDisk(allPublic)

        return filterChannels(allPublic, query: query, directMatch: directMatch)
    }

    private func filterChannels(_ list: [ChannelModel], query: String?, directMatch: ChannelModel?) -> [ChannelModel] {
        var results = list
        if let direct = directMatch, !results.contains(where: { $0.id == direct.id }) {
            results.insert(direct, at: 0)
        }

        guard let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return results
        }

        let queryLower = query.lowercased()
        let cleanTag = TagValidator.sanitize(query)

        return results.filter { ch in
            ch.name.localizedCaseInsensitiveContains(queryLower) ||
            ch.tag.localizedCaseInsensitiveContains(queryLower) ||
            (!cleanTag.isEmpty && ch.tag.localizedCaseInsensitiveContains(cleanTag)) ||
            (!cleanTag.isEmpty && TagValidator.sanitize(ch.name).localizedCaseInsensitiveContains(cleanTag))
        }
    }

    public func subscribeToChannel(channel: ChannelModel) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return false
        }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var updatedChannel = channel
        if !isSubscribed(channelId: channel.id) {
            updatedChannel.subscriberCount += 1
        }

        // 1. Optimistic local update
        var subs = self.subscribedChannels
        if !subs.contains(where: { $0.id == channel.id }) {
            subs.insert(updatedChannel, at: 0)
        }
        self.subscribedChannels = subs
        saveSubscribedChannelsToDisk(subs)

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channel.id }) {
            pubs[pIdx] = updatedChannel
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        // 2. PUT to user_channel_subscriptions/{userId}/{channelId}.json
        let subscription = ChannelSubscription(
            channelId: channel.id,
            channel: updatedChannel,
            subscribedAtMs: now,
            isMuted: false
        )
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channel.id)") {
            var req = URLRequest(url: subUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(subscription)
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3. PUT to channel_subscribers/{channelId}/{userId}.json
        if let subscriberUrl = await makeURL(path: "channel_subscribers/\(channel.id)/\(currentUser.id)") {
            var req = URLRequest(url: subscriberUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let subPayload: [String: Any] = ["subscribedAtMs": now]
            req.httpBody = try? JSONSerialization.data(withJSONObject: subPayload)
            _ = try? await URLSession.shared.data(for: req)
        }

        // 4. Update subscriberCount on /channels/{channelId}/subscriberCount.json
        if let countUrl = await makeURL(path: "channels/\(channel.id)/subscriberCount") {
            var req = URLRequest(url: countUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = "\(updatedChannel.subscriberCount)".data(using: .utf8)
            _ = try? await URLSession.shared.data(for: req)
        }

        return true
    }

    public func unsubscribeFromChannel(channelId: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return false
        }

        // 1. Optimistic local update
        var subs = self.subscribedChannels
        var updatedCount = 1
        if let idx = subs.firstIndex(where: { $0.id == channelId }) {
            updatedCount = max(0, subs[idx].subscriberCount - 1)
            subs.remove(at: idx)
        }
        self.subscribedChannels = subs
        saveSubscribedChannelsToDisk(subs)

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channelId }) {
            pubs[pIdx].subscriberCount = updatedCount
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        // 2. DELETE /user_channel_subscriptions/{userId}/{channelId}.json
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)") {
            var req = URLRequest(url: subUrl)
            req.httpMethod = "DELETE"
            _ = try? await URLSession.shared.data(for: req)
        }

        // 3. DELETE /channel_subscribers/{channelId}/{userId}.json
        if let subscriberUrl = await makeURL(path: "channel_subscribers/\(channelId)/\(currentUser.id)") {
            var req = URLRequest(url: subscriberUrl)
            req.httpMethod = "DELETE"
            _ = try? await URLSession.shared.data(for: req)
        }

        // 4. Update subscriberCount on /channels/{channelId}/subscriberCount.json
        if let countUrl = await makeURL(path: "channels/\(channelId)/subscriberCount") {
            var req = URLRequest(url: countUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = "\(updatedCount)".data(using: .utf8)
            _ = try? await URLSession.shared.data(for: req)
        }

        return true
    }

    // MARK: - Safe Channel Post Parsing & Multi-Path Storage

    public func decodeChannelPost(from data: Data, fallbackId: String? = nil) -> ChannelPost? {
        if let model = try? JSONDecoder().decode(ChannelPost.self, from: data) {
            return model
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return parseChannelPostDict(dict, fallbackId: fallbackId)
    }

    public func parseChannelPostDict(_ dict: [String: Any], fallbackId: String? = nil) -> ChannelPost? {
        let id = (dict["id"] as? String) ?? fallbackId ?? ""
        guard !id.isEmpty else { return nil }
        let channelId = (dict["channelId"] as? String) ?? ""
        let authorId = (dict["authorId"] as? String) ?? ""
        let text = dict["text"] as? String

        var mediaPayload: MediaCardPayload? = nil
        if let mediaDict = dict["media"] as? [String: Any],
           let mediaData = try? JSONSerialization.data(withJSONObject: mediaDict) {
            mediaPayload = try? JSONDecoder().decode(MediaCardPayload.self, from: mediaData)
        }

        var reactions: [String: String]? = nil
        if let reactDict = dict["reactions"] as? [String: Any] {
            var map: [String: String] = [:]
            for (k, v) in reactDict {
                if let emojiStr = v as? String {
                    map[k] = emojiStr
                }
            }
            if !map.isEmpty { reactions = map }
        }

        let timestampMs = (dict["timestampMs"] as? NSNumber)?.int64Value ?? Int64(Date().timeIntervalSince1970 * 1000)
        let isPinned = (dict["isPinned"] as? Bool) ?? false
        let isEdited = dict["isEdited"] as? Bool
        let viewsCount = (dict["viewsCount"] as? NSNumber)?.intValue

        return ChannelPost(
            id: id,
            channelId: channelId,
            authorId: authorId,
            text: text,
            media: mediaPayload,
            reactions: reactions,
            timestampMs: timestampMs,
            isPinned: isPinned,
            isEdited: isEdited,
            viewsCount: viewsCount
        )
    }

    public func fetchChannelPosts(channelId: String) async -> [ChannelPost] {
        guard !channelId.isEmpty else { return [] }
        let cached = loadChannelPostsFromDisk(channelId: channelId)
        var combinedMap: [String: ChannelPost] = [:]
        for p in cached {
            combinedMap[p.id] = p
        }

        // 1. Fetch from /channel_posts/{channelId}.json
        if let url1 = await makeURL(path: "channel_posts/\(channelId)"),
           let (data1, resp1) = try? await URLSession.shared.data(from: url1),
           let http1 = resp1 as? HTTPURLResponse, (200...299).contains(http1.statusCode),
           !data1.isEmpty && String(data: data1, encoding: .utf8) != "null" {
            if let rawDict = (try? JSONSerialization.jsonObject(with: data1)) as? [String: Any] {
                for (pId, val) in rawDict {
                    if let postDict = val as? [String: Any],
                       let post = parseChannelPostDict(postDict, fallbackId: pId) {
                        combinedMap[post.id] = post
                    }
                }
            } else if let rawArray = (try? JSONSerialization.jsonObject(with: data1)) as? [[String: Any]] {
                for postDict in rawArray {
                    if let post = parseChannelPostDict(postDict) {
                        combinedMap[post.id] = post
                    }
                }
            }
        }

        // 2. Fetch from /channels/{channelId}/posts.json
        if let url2 = await makeURL(path: "channels/\(channelId)/posts"),
           let (data2, resp2) = try? await URLSession.shared.data(from: url2),
           let http2 = resp2 as? HTTPURLResponse, (200...299).contains(http2.statusCode),
           !data2.isEmpty && String(data: data2, encoding: .utf8) != "null" {
            if let rawDict = (try? JSONSerialization.jsonObject(with: data2)) as? [String: Any] {
                for (pId, val) in rawDict {
                    if let postDict = val as? [String: Any],
                       let post = parseChannelPostDict(postDict, fallbackId: pId) {
                        combinedMap[post.id] = post
                    }
                }
            } else if let rawArray = (try? JSONSerialization.jsonObject(with: data2)) as? [[String: Any]] {
                for postDict in rawArray {
                    if let post = parseChannelPostDict(postDict) {
                        combinedMap[post.id] = post
                    }
                }
            }
        }

        // 3. Fetch from /public_channels/{channelId}/posts.json
        if let url3 = await makeURL(path: "public_channels/\(channelId)/posts"),
           let (data3, resp3) = try? await URLSession.shared.data(from: url3),
           let http3 = resp3 as? HTTPURLResponse, (200...299).contains(http3.statusCode),
           !data3.isEmpty && String(data: data3, encoding: .utf8) != "null" {
            if let rawDict = (try? JSONSerialization.jsonObject(with: data3)) as? [String: Any] {
                for (pId, val) in rawDict {
                    if let postDict = val as? [String: Any],
                       let post = parseChannelPostDict(postDict, fallbackId: pId) {
                        combinedMap[post.id] = post
                    }
                }
            }
        }

        // 4. Fetch from channel owner user node if available
        let ownerId = self.publicChannels.first(where: { $0.id == channelId })?.ownerId ??
            self.subscribedChannels.first(where: { $0.id == channelId })?.ownerId
        if let owner = ownerId, !owner.isEmpty {
            if let url4 = await makeURL(path: "users/\(owner)/channel_posts/\(channelId)"),
               let (data4, resp4) = try? await URLSession.shared.data(from: url4),
               let http4 = resp4 as? HTTPURLResponse, (200...299).contains(http4.statusCode),
               !data4.isEmpty && String(data: data4, encoding: .utf8) != "null",
               let rawDict = (try? JSONSerialization.jsonObject(with: data4)) as? [String: Any] {
                for (pId, val) in rawDict {
                    if let postDict = val as? [String: Any],
                       let post = parseChannelPostDict(postDict, fallbackId: pId) {
                        combinedMap[post.id] = post
                    }
                }
            }
        }

        let current = loadChannelPostsFromDisk(channelId: channelId)
        guard !Task.isCancelled else { return current }
        var sorted: [ChannelPost] = MessengerTimelinePolicy.reconcile(
            baseline: cached, current: current, remote: Array(combinedMap.values), pending: { _ in false }
        )
        sorted.sort { lhs, rhs in
            if lhs.timestampMs == rhs.timestampMs { return lhs.id < rhs.id }
            return lhs.timestampMs < rhs.timestampMs
        }
        saveChannelPostsToDisk(sorted, channelId: channelId)
        return sorted
    }

    public func publishChannelPost(_ post: ChannelPost) async -> ChannelPost? {
        let channelId = post.channelId
        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        if post.isPinned {
            for i in 0..<currentPosts.count {
                if currentPosts[i].isPinned {
                    currentPosts[i].isPinned = false
                }
            }
        }
        if let idx = currentPosts.firstIndex(where: { $0.id == post.id }) {
            currentPosts[idx] = post
        } else {
            currentPosts.append(post)
        }
        saveChannelPostsToDisk(currentPosts, channelId: channelId)

        let previewText: String
        if let media = post.media {
            previewText = "🎬 \(media.title)"
        } else {
            previewText = post.text ?? ""
        }

        var subs = self.subscribedChannels
        if let idx = subs.firstIndex(where: { $0.id == channelId }) {
            subs[idx].lastPostText = previewText
            subs[idx].lastPostTimestampMs = post.timestampMs
            subs[idx].updatedAtMs = post.timestampMs
            if post.isPinned {
                subs[idx].pinnedPostId = post.id
            }
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs)
        }

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channelId }) {
            pubs[pIdx].lastPostText = previewText
            pubs[pIdx].lastPostTimestampMs = post.timestampMs
            pubs[pIdx].updatedAtMs = post.timestampMs
            if post.isPinned {
                pubs[pIdx].pinnedPostId = post.id
            }
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        let postData = try? JSONEncoder().encode(post)
        let postId = post.id
        let currentUserId = post.authorId

        Task {
            let token = await AuthRepository.shared.ensureFreshToken()
            let primaryPath = "channel_posts/\(channelId)/\(postId)"
            let paths = [
                primaryPath,
                "channels/\(channelId)/posts/\(postId)",
                "public_channels/\(channelId)/posts/\(postId)",
                "users/\(currentUserId)/channel_posts/\(channelId)/\(postId)"
            ]
            var primarySaved = false
            await withTaskGroup(of: (String, Bool).self) { group in
                for path in paths {
                    if let url = makeURL(path: path, token: token) {
                        group.addTask {
                            var req = URLRequest(url: url)
                            req.httpMethod = "PUT"
                            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            req.httpBody = postData
                            if let (_, resp) = try? await URLSession.shared.data(for: req),
                               let http = resp as? HTTPURLResponse,
                               (200...299).contains(http.statusCode) {
                                return (path, true)
                            }
                            return (path, false)
                        }
                    }
                }
                for await (path, ok) in group {
                    if path == primaryPath && ok {
                        primarySaved = true
                    }
                }
            }
            if primarySaved {
                await MainActor.run {
                    SlooshRealtimeClient.shared.sendChannelEvent(
                        channelId: channelId,
                        postId: postId,
                        action: "post",
                        post: post
                    )
                }
            }
        }

        return post
    }

    public func publishChannelPost(
        channelId: String,
        text: String? = nil,
        mediaPayload: MediaCardPayload? = nil,
        isPinned: Bool = false
    ) async -> ChannelPost? {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return nil
        }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let postId = "post_\(now)_\(UUID().uuidString.prefix(6).lowercased())"
        let post = ChannelPost(
            id: postId,
            channelId: channelId,
            authorId: currentUser.id,
            text: text,
            media: mediaPayload,
            reactions: nil,
            timestampMs: now,
            isPinned: isPinned,
            isEdited: false,
            viewsCount: 1
        )

        return await publishChannelPost(post)
    }

    public func editChannelPost(
        channelId: String,
        postId: String,
        newText: String?,
        mediaPayload: MediaCardPayload?
    ) async -> Bool {
        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        guard let idx = currentPosts.firstIndex(where: { $0.id == postId }) else { return false }

        currentPosts[idx].text = newText
        currentPosts[idx].media = mediaPayload
        currentPosts[idx].isEdited = true
        saveChannelPostsToDisk(currentPosts, channelId: channelId)

        let updatedPost = currentPosts[idx]

        Task {
            var primarySaved = false
            if let postUrl = await makeURL(path: "channel_posts/\(channelId)/\(postId)") {
                var req = URLRequest(url: postUrl)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONEncoder().encode(updatedPost)
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    primarySaved = true
                }
            }
            if primarySaved {
                await MainActor.run {
                    SlooshRealtimeClient.shared.sendChannelEvent(
                        channelId: channelId,
                        postId: postId,
                        action: "edit",
                        post: updatedPost
                    )
                }
            }
        }

        return true
    }

    public func deleteChannelPost(channelId: String, postId: String) async -> Bool {
        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        let wasPinned: Bool
        if let idx = currentPosts.firstIndex(where: { $0.id == postId }) {
            wasPinned = currentPosts[idx].isPinned
            currentPosts.remove(at: idx)
            saveChannelPostsToDisk(currentPosts, channelId: channelId)
        } else {
            wasPinned = subscribedChannels.first(where: { $0.id == channelId })?.pinnedPostId == postId
                || publicChannels.first(where: { $0.id == channelId })?.pinnedPostId == postId
        }

        let lastPost = currentPosts.last
        let previewText: String? = lastPost?.media != nil ? "🎬 \(lastPost!.media!.title)" : lastPost?.text
        let previewTime = lastPost?.timestampMs

        var subs = self.subscribedChannels
        if let sIdx = subs.firstIndex(where: { $0.id == channelId }) {
            subs[sIdx].lastPostText = previewText
            subs[sIdx].lastPostTimestampMs = previewTime
            if wasPinned {
                subs[sIdx].pinnedPostId = nil
            }
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs)
        }

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channelId }) {
            pubs[pIdx].lastPostText = previewText
            pubs[pIdx].lastPostTimestampMs = previewTime
            if wasPinned {
                pubs[pIdx].pinnedPostId = nil
            }
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        Task {
            var primaryDeleted = false
            if let postUrl = await makeURL(path: "channel_posts/\(channelId)/\(postId)") {
                var req = URLRequest(url: postUrl)
                req.httpMethod = "DELETE"
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    primaryDeleted = true
                }
            }

            if wasPinned {
                if let pinUrl = await makeURL(path: "channels/\(channelId)/pinnedPostId") {
                    var req = URLRequest(url: pinUrl)
                    req.httpMethod = "DELETE"
                    _ = try? await URLSession.shared.data(for: req)
                }
            }

            if let textUrl = await makeURL(path: "channels/\(channelId)/lastPostText") {
                var req = URLRequest(url: textUrl)
                if let pt = previewText {
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONEncoder().encode(pt)
                } else {
                    req.httpMethod = "DELETE"
                }
                _ = try? await URLSession.shared.data(for: req)
            }

            if let timeUrl = await makeURL(path: "channels/\(channelId)/lastPostTimestampMs") {
                var req = URLRequest(url: timeUrl)
                if let tm = previewTime {
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = "\(tm)".data(using: .utf8)
                } else {
                    req.httpMethod = "DELETE"
                }
                _ = try? await URLSession.shared.data(for: req)
            }
            if primaryDeleted {
                await MainActor.run {
                    SlooshRealtimeClient.shared.sendChannelEvent(
                        channelId: channelId,
                        postId: postId,
                        action: "delete"
                    )
                }
            }
        }

        return true
    }

    public func togglePinChannelPost(channelId: String, postId: String, isPinned: Bool) async -> Bool {
        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        for i in 0..<currentPosts.count {
            if currentPosts[i].id == postId {
                currentPosts[i].isPinned = isPinned
            } else if isPinned && currentPosts[i].isPinned {
                currentPosts[i].isPinned = false
            }
        }
        saveChannelPostsToDisk(currentPosts, channelId: channelId)

        let pinnedId = isPinned ? postId : nil

        var subs = self.subscribedChannels
        if let sIdx = subs.firstIndex(where: { $0.id == channelId }) {
            subs[sIdx].pinnedPostId = pinnedId
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs)
        }

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channelId }) {
            pubs[pIdx].pinnedPostId = pinnedId
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        Task {
            var pinPrimarySaved = false
            if let postPinUrl = await makeURL(path: "channel_posts/\(channelId)/\(postId)/isPinned") {
                var req = URLRequest(url: postPinUrl)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = (isPinned ? "true" : "false").data(using: .utf8)
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    pinPrimarySaved = true
                }
            }

            if let channelPinUrl = await makeURL(path: "channels/\(channelId)/pinnedPostId") {
                var req = URLRequest(url: channelPinUrl)
                if let pid = pinnedId {
                    req.httpMethod = "PUT"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONEncoder().encode(pid)
                } else {
                    req.httpMethod = "DELETE"
                }
                _ = try? await URLSession.shared.data(for: req)
            }
            if pinPrimarySaved {
                await MainActor.run {
                    SlooshRealtimeClient.shared.sendChannelEvent(
                        channelId: channelId,
                        postId: postId,
                        action: "pin"
                    )
                }
            }
        }

        return true
    }

    // MARK: - Channel Post Views & Reactions

    private var viewedPostsInSession: Set<String> = []

    public func recordChannelPostView(channelId: String, postId: String) {
        guard !channelId.isEmpty && !postId.isEmpty else { return }
        let sessionKey = "\(channelId)_\(postId)"
        guard !viewedPostsInSession.contains(sessionKey) else { return }
        viewedPostsInSession.insert(sessionKey)

        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        if let idx = currentPosts.firstIndex(where: { $0.id == postId }) {
            let current = currentPosts[idx].viewsCount ?? 1
            let newCount = current + 1
            currentPosts[idx].viewsCount = newCount
            saveChannelPostsToDisk(currentPosts, channelId: channelId)

            Task {
                let paths = [
                    "channel_posts/\(channelId)/\(postId)/viewsCount",
                    "channels/\(channelId)/posts/\(postId)/viewsCount",
                    "public_channels/\(channelId)/posts/\(postId)/viewsCount"
                ]
                for p in paths {
                    if let url = await makeURL(path: p) {
                        var req = URLRequest(url: url)
                        req.httpMethod = "PUT"
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        req.httpBody = "\(newCount)".data(using: .utf8)
                        _ = try? await URLSession.shared.data(for: req)
                    }
                }
            }
        }
    }

    public func toggleChannelPostReaction(channelId: String, postId: String, emoji: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else {
            return false
        }

        var currentPosts = loadChannelPostsFromDisk(channelId: channelId)
        var targetIndex = currentPosts.firstIndex(where: { $0.id == postId })
        if targetIndex == nil {
            currentPosts = await fetchChannelPosts(channelId: channelId)
            targetIndex = currentPosts.firstIndex(where: { $0.id == postId })
        }

        var isRemoving = false
        if let idx = targetIndex {
            var reactions = currentPosts[idx].reactions ?? [:]
            isRemoving = (reactions[currentUser.id] == emoji)

            if isRemoving {
                reactions.removeValue(forKey: currentUser.id)
            } else {
                reactions[currentUser.id] = emoji
            }

            currentPosts[idx].reactions = reactions.isEmpty ? nil : reactions
            saveChannelPostsToDisk(currentPosts, channelId: channelId)
        }

        let token = await AuthRepository.shared.ensureFreshToken()
        let encodedEmoji = isRemoving ? nil : (try? JSONEncoder().encode(emoji))
        let primaryPath = "channel_posts/\(channelId)/\(postId)/reactions/\(currentUser.id)"
        let paths = [
            primaryPath,
            "channels/\(channelId)/posts/\(postId)/reactions/\(currentUser.id)",
            "public_channels/\(channelId)/posts/\(postId)/reactions/\(currentUser.id)"
        ]

        var primarySaved = false
        await withTaskGroup(of: (String, Bool).self) { group in
            for p in paths {
                if let reactionUrl = makeURL(path: p, token: token) {
                    let removeFlag = isRemoving
                    group.addTask {
                        var req = URLRequest(url: reactionUrl)
                        if removeFlag {
                            req.httpMethod = "DELETE"
                        } else {
                            req.httpMethod = "PUT"
                            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            req.httpBody = encodedEmoji
                        }
                        if let (_, resp) = try? await URLSession.shared.data(for: req),
                           let http = resp as? HTTPURLResponse,
                           (200...299).contains(http.statusCode) {
                            return (p, true)
                        }
                        return (p, false)
                    }
                }
            }
            for await (path, ok) in group {
                if path == primaryPath && ok {
                    primarySaved = true
                }
            }
        }

        if primarySaved {
            SlooshRealtimeClient.shared.sendChannelEvent(
                channelId: channelId,
                postId: postId,
                action: "reaction",
                emoji: isRemoving ? "" : emoji
            )
        }

        return true
    }

    // MARK: - Channel Notifications (Mute / Unmute)

    public func isChannelMuted(channelId: String) -> Bool {
        UserDefaults.standard.bool(forKey: "sloosh_channel_muted_\(channelId)")
    }

    public func setChannelMuted(channelId: String, isMuted: Bool) async {
        UserDefaults.standard.set(isMuted, forKey: "sloosh_channel_muted_\(channelId)")

        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)/isMuted") {
            var req = URLRequest(url: subUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = (isMuted ? "true" : "false").data(using: .utf8)
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}
