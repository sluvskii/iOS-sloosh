import Foundation
import SwiftUI
import Combine

@MainActor
public final class MessengerRepository: ObservableObject {
    public static let shared = MessengerRepository()

    @Published public private(set) var conversations: [ChatConversation] = []
    @Published public private(set) var subscribedChannels: [ChannelModel] = []
    @Published public private(set) var publicChannels: [ChannelModel] = []
    @Published public private(set) var channelMutedIds: Set<String> = []
    @Published public private(set) var channelLastReadMs: [String: Int64] = [:]
    @Published public var searchResults: [SlooshUser] = []
    @Published public private(set) var isLoading: Bool = false

    private let databaseBaseURL = "https://sloosh-77434-default-rtdb.firebaseio.com"
    private let knownUsersKey = "sloosh_messenger_known_users"

    private let legacyDeletedMessageIdsKey = "sloosh_messenger_deleted_message_ids"
    private let legacyOutboxKey = "sloosh_messenger_outbox_queue"
    private var accountScope: String { AuthRepository.shared.currentUser?.id ?? "guest" }
    private var deletedMessageIdsKey: String { "sloosh_messenger_deleted_message_ids_v2_\(accountScope)" }
    private var outboxKey: String { "sloosh_messenger_outbox_queue_v2_\(accountScope)" }
    private var pendingSubscriptionChannelIds: Set<String> = []

    private var cancellables = Set<AnyCancellable>()
    private var lastKnownUserId: String? = nil
    private var deletedMessageIds: Set<String> = []
    private var relayDeletedMessageIds: [String: Set<String>] = [:]
    private var relayDeletionChecks = Set<String>()
    private var posting = Set<String>()
    private var deletingChats = Set<String>()
    private var drainingChats = Set<String>()
    private var outboxQueue: [String: [ChatMessage]] = [:]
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

    public var unreadDirectCount: Int {
        conversations.reduce(0) { $0 + $1.unreadCount }
    }

    public var unreadChannelCount: Int {
        let uid = accountScope
        guard uid != "guest" else { return 0 }
        return subscribedChannels.reduce(0) { total, channel in
            let unread = ChannelPolicy.isUnread(
                lastPostTimestampMs: channel.lastPostTimestampMs,
                lastReadMs: channelLastReadMs[channel.id] ?? 0,
                ownerId: channel.ownerId,
                currentUserId: uid
            )
            let count = ChannelPolicy.shouldCountTowardBadge(
                isUnread: unread,
                isMuted: isChannelMuted(channelId: channel.id)
            ) ? 1 : 0
            return total + count
        }
    }

    public var totalUnreadCount: Int {
        unreadDirectCount + unreadChannelCount
    }

    public func hasUnreadPosts(channel: ChannelModel) -> Bool {
        ChannelPolicy.isUnread(
            lastPostTimestampMs: channel.lastPostTimestampMs,
            lastReadMs: channelLastReadMs[channel.id] ?? 0,
            ownerId: channel.ownerId,
            currentUserId: accountScope
        )
    }

    public func categoryUnreadCounts() -> [MessengerCategory: Int] {
        let direct = unreadDirectCount
        let channels = unreadChannelCount
        return [
            .all: direct + channels,
            .direct: direct,
            .channels: channels
        ]
    }

    public func isMessageDeletedLocally(_ messageId: String, chatId: String? = nil, userId: String? = nil) -> Bool {
        let uid = userId ?? accountScope
        let global = uid == accountScope ? deletedMessageIds
            : Set(UserDefaults.standard.stringArray(forKey: "sloosh_messenger_deleted_message_ids_v2_\(uid)") ?? [])
        if global.contains(messageId) { return true }
        guard let chatId else { return false }
        let key = MessageReliability.key(owner: uid, kind: "confirmed_relay_deletes_v1", destination: chatId)
        if let values = relayDeletedMessageIds[key] { return values.contains(messageId) }
        let values = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        relayDeletedMessageIds[key] = values
        return values.contains(messageId)
    }

    // Only confirmed, chat-scoped relay removals are stored here. A peer can
    // choose a message ID in their own chat; it must never hide an unrelated chat.
    private func markRelayDeletion(_ messageId: String, chatId: String, userId: String) {
        let key = MessageReliability.key(owner: userId, kind: "confirmed_relay_deletes_v1", destination: chatId)
        var values = relayDeletedMessageIds[key] ?? Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        values.insert(messageId)
        relayDeletedMessageIds[key] = values
        UserDefaults.standard.set(Array(values), forKey: key)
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
        let array = Array(deletedMessageIds)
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
            self.outboxQueue = decoded.mapValues { rows in rows.filter { $0.senderId == accountScope } }
            saveOutboxToDisk()
        } else {
            self.outboxQueue = [:]
        }
        for (chat, rows) in outboxQueue {
            guard !rows.isEmpty else { continue }
            var seen = Set<String>()
            let mine = rows.filter {
                $0.senderId == accountScope && !isMessageDeletedLocally($0.id) && seen.insert($0.id).inserted
            }
            outboxQueue[chat] = mine
            let restored = MessageReliability.restore(loadMessagesFromDisk(chatId: chat), pending: mine)
            saveMessagesToDisk(restored, chatId: chat)
        }
    }

    @discardableResult
    private func saveOutboxToDisk() -> Bool {
        guard let data = try? JSONEncoder().encode(outboxQueue.filter { !$0.value.isEmpty }) else { return false }
        UserDefaults.standard.set(data, forKey: outboxKey)
        return true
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
        loadChannelPreferencesFromDisk(userId: currentId)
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
               decoded.senderId == event.senderUid, decoded.receiverId == event.peerUid,
               !isMessageDeletedLocally(decoded.id, chatId: chatId, userId: currentUserId) {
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
                    let nextUnread = (isFromOther && event.action == "message" && !wasAlreadyPresent && decoded.timestampMs > old.updatedAtMs)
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
                    if isFromOther && event.action == "message" && !wasAlreadyPresent {
                        if decoded.type == .watchParty {
                            // Run the existing freshness, host and deduplication checks on demand.
                            Task { [weak self] in
                                guard let self, self.accountScope == currentUserId else { return }
                                if let inFlight = self.inFlightConversations { await inFlight.value }
                                guard self.accountScope == currentUserId else { return }
                                await self.fetchConversations()
                            }
                        } else {
                            evaluateIncomingChatNotifications(conversations: convs, skipChatIds: [])
                        }
                    }
                } else if event.action == "message" {
                    Task { [weak self] in
                        await self?.fetchConversations()
                    }
                }
            }

        case "delete":
            // The WebSocket event is a hint, not authorization or proof of a
            // durable removal. Do not notify the UI until the exact row is checked.
            let generation = listGeneration
            Task { [weak self] in
                await self?.confirmRealtimeDeletion(event, account: currentUserId, generation: generation)
            }
            return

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
            // A timestamp does not prove which rows in a partial page were seen.
            guard event.senderUid != currentUserId else { return }
            Task {
                if await messagePage(chatId: chatId, query: .latest) != nil, accountScope == currentUserId {
                    realtimeChatEventPublisher.send(event)
                }
            }
            return

        default:
            break
        }

        realtimeChatEventPublisher.send(event)
    }

    private func confirmRealtimeDeletion(_ event: SlooshRealtimeChatEvent, account: String, generation: Int) async {
        let chatId = event.chatId
        let peer = event.senderUid == account ? event.peerUid : event.senderUid
        func stillCurrent() -> Bool {
            !Task.isCancelled && accountScope == account && listGeneration == generation
        }
        guard stillCurrent(), account != "guest", event.action == "delete",
              event.senderUid == account || event.peerUid == account,
              let id = event.messageId, id.utf8.count <= 128,
              let path = MessageMutation.rowPath(user: account, peer: peer, chat: chatId, id: id),
              let baseline = loadMessagesFromDisk(chatId: chatId).first(where: { $0.id == id }),
              [baseline.senderId, baseline.receiverId].sorted() == [account, peer].sorted(),
              baseline.deliveryStatus != .sending, baseline.deliveryStatus != .failed,
              !isMessageInOutbox(chatId: chatId, messageId: id) else { return }
        let checkKey = MessageReliability.key(owner: account, kind: "relay-delete-\(generation)", destination: "\(chatId):\(id)")
        guard relayDeletionChecks.count < 32, relayDeletionChecks.insert(checkKey).inserted else { return }
        defer { relayDeletionChecks.remove(checkKey) }

        // Older senders can relay before their write is visible. One short retry,
        // never a global listing or a durable deletion based on a failed lookup.
        for attempt in 0..<2 {
            guard stillCurrent(), let url = await makeURL(path: path), stillCurrent() else { return }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            if let (bytes, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "null" {
                guard stillCurrent(), !isMessageInOutbox(chatId: chatId, messageId: id) else { return }
                let list = loadMessagesFromDisk(chatId: chatId)
                // Never remove a row changed/replaced while a check was in flight.
                guard list.first(where: { $0.id == id }) == baseline else { return }
                markRelayDeletion(id, chatId: chatId, userId: account)
                let remaining = list.filter { $0.id != id }
                saveMessagesToDisk(remaining, chatId: chatId)
                if let index = conversations.firstIndex(where: { $0.chatId == chatId }),
                   conversations[index].updatedAtMs == baseline.timestampMs {
                    let old = conversations[index]
                    let last = remaining.last
                    let preview: String
                    if let media = last?.media { preview = "🎬 \(media.title)" }
                    else if let party = last?.watchParty { preview = "🍿 Смотреть вместе: \(party.title)" }
                    else { preview = last?.text ?? "" }
                    conversations[index] = ChatConversation(
                        chatId: old.chatId, peerUser: old.peerUser,
                        lastMessageText: preview, unreadCount: old.unreadCount,
                        updatedAtMs: last?.timestampMs ?? old.updatedAtMs
                    )
                    saveConversationsToDisk(conversations)
                }
                realtimeChatEventPublisher.send(event)
                return
            }
            guard stillCurrent() else { return }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 150_000_000) }
        }
        // Regular canonical timeline reconciliation remains the fallback.
    }

    private func handleRealtimeChannelEvent(_ event: SlooshRealtimeChannelEvent) {
        let channelId = event.channelId
        let uid = accountScope
        let postId = event.postId
        guard MessageMutation.validKey(channelId), MessageMutation.validKey(postId) else { return }
        // Relay events are invalidations. Only the canonical row can confirm a delete or edit.
        Task {
            let baseline = loadChannelPostsFromDisk(channelId: channelId).first { $0.id == postId }
            guard let snapshot = await channelSnapshot(channelId, postId), uid == accountScope else { return }
            var posts = loadChannelPostsFromDisk(channelId: channelId)
            guard posts.first(where: { $0.id == postId }) == baseline else { return }
            posts.removeAll { $0.id == postId }
            if let row = snapshot.row { posts.append(row) }
            saveChannelPostsToDisk(posts, channelId: channelId)
            realtimeChannelEventPublisher.send(event)
            if activeChannelId != channelId { _ = await fetchSubscribedChannels() }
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
        messagesMemoryCache.removeAll()
        relayDeletedMessageIds.removeAll()
        markedReadMessageIdsByChat.removeAll()
        deferredRead.removeAll()
        lastProfileSyncAt = .distantPast
        lastProfileSyncUserId = nil
        activeChatId = nil
        activeChannelId = nil
        viewedPostsInSession.removeAll()
        pendingSubscriptionChannelIds.removeAll()
        hasSeededChatNotificationBaseline = false
        hasSeededChannelNotificationBaseline = false
        knownNotifiedChatTimestamps.removeAll()
        knownNotifiedChannelTimestamps.removeAll()
        pollingTickCount = 0

        // Clear in-memory user-specific state & reload scoped data
        loadDeletedMessageIds()
        loadOutboxFromDisk()
        loadChannelPreferencesFromDisk(userId: newId)
        self.conversations = loadConversationsFromDisk(userId: newId)
        self.subscribedChannels = loadSubscribedChannelsFromDisk(userId: newId)
        self.searchResults = []

        if let user = newUser, !user.isAnonymous {
            Task {
                Task { await self.drainOutboxQueue() }
                await self.syncCurrentUserProfile(force: true)
                await self.fetchConversations()
                _ = await self.fetchSubscribedChannels()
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
        messagesMemoryCache.removeAll()
        relayDeletedMessageIds.removeAll()
        markedReadMessageIdsByChat.removeAll()
        deferredRead.removeAll()
        knownUserFetchedAt.removeAll()
        lastProfileSyncAt = .distantPast
        lastProfileSyncUserId = nil
        activeChatId = nil
        activeChannelId = nil
        viewedPostsInSession.removeAll()
        pendingSubscriptionChannelIds.removeAll()
        channelMutedIds.removeAll()
        channelLastReadMs.removeAll()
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
        let key = MessageReliability.key(owner: accountScope, kind: "channel_posts_v3", destination: channelId)
        if let data = try? JSONEncoder().encode(posts) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public func loadChannelPostsFromDisk(channelId: String) -> [ChannelPost] {
        let key = MessageReliability.key(owner: accountScope, kind: "channel_posts_v3", destination: channelId)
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
            .filter { !isMessageDeletedLocally($0.id, chatId: chatId, userId: uid) }
            .sorted { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        messagesMemoryCache[key] = sorted
        diskPersistenceQueue.async {
            if let data = try? JSONEncoder().encode(sorted) {
                UserDefaults.standard.set(data, forKey: key)
                let recent = Array(sorted.suffix(HistoryQuery.size))
                if let preview = try? JSONEncoder().encode(recent) {
                    UserDefaults.standard.set(preview, forKey: "recent_" + key)
                }
            }
        }
    }

    // Display-only snapshot. Never use a suffix as the basis for a disk write.
    func recentMessages(chatId: String) -> [ChatMessage] {
        let key = "sloosh_messenger_messages_v2_\(accountScope)_\(chatId)"
        if let memory = messagesMemoryCache[key] {
            return memory.suffix(HistoryQuery.size).filter { !isMessageDeletedLocally($0.id, chatId: chatId) }
        }
        if let data = UserDefaults.standard.data(forKey: "recent_" + key),
           let rows = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            return rows.filter { !isMessageDeletedLocally($0.id, chatId: chatId) }
        }
        return Array(loadMessagesFromDisk(chatId: chatId).suffix(HistoryQuery.size))
    }

    public func loadMessagesFromDisk(chatId: String, userId: String? = nil) -> [ChatMessage] {
        let uid = userId ?? AuthRepository.shared.currentUser?.id ?? "guest"
        let key = "sloosh_messenger_messages_v2_\(uid)_\(chatId)"
        if let cached = messagesMemoryCache[key] {
            let filtered = cached.filter { !isMessageDeletedLocally($0.id, chatId: chatId, userId: uid) }
            return filtered
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ChatMessage].self, from: data) else {
            return []
        }
        let sorted = list
            .filter { !isMessageDeletedLocally($0.id, chatId: chatId, userId: uid) }
            .sorted { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        messagesMemoryCache[key] = sorted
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
            return (false, "Не удалось проверить тег")
        }

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                return (false, "Не удалось проверить тег")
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
            return (false, "Нет сети · не удалось проверить тег")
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

    @discardableResult
    public func claimChannelTag(_ tag: String, channelId: String) async -> Bool {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, MessageMutation.validKey(channelId),
              let url = await makeURL(path: "channelTags/\(clean)") else { return false }
        return await confirmedWrite(url, method: "PUT", body: channelId)
    }

    @discardableResult
    public func releaseChannelTag(_ tag: String) async -> Bool {
        let clean = TagValidator.sanitize(tag)
        guard !clean.isEmpty, let url = await makeURL(path: "channelTags/\(clean)") else { return false }
        return await confirmedWrite(url, method: "DELETE")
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

        // Never auto-upload cached channels back over canonical server state (prevents resurrecting deleted channels).
    }

    public func syncOwnedChannelsToFirebase() async {
        // Kept as a no-op for API compatibility: cached pages must never overwrite canonical server channels.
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

        // 4. Direct userTags query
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
                let baseInterval = max(2.5, policy.messengerPollIntervalSeconds)
                let sleepNs = UInt64(baseInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
                if Task.isCancelled { break }
                guard NetworkMonitor.shared.isConnected, !SlooshRealtimeClient.shared.isConnected else { continue }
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

        let rawIndex = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        guard rawIndex is NSNull || rawIndex is [String: Any] else { throw URLError(.cannotParseResponse) }
        let entries = rawIndex as? [String: Any] ?? [:]
        let chatsDict = entries.compactMapValues { value -> RawChatEntry? in
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else { return nil }
            return try? JSONDecoder().decode(RawChatEntry.self, from: data)
        }
        guard !chatsDict.isEmpty || entries.isEmpty else { throw URLError(.cannotParseResponse) }
        let previousConvs = self.conversations
        let remote: [ChatConversation] = chatsDict.values.map { raw -> ChatConversation in
            let finalUnread = max(0, raw.unreadCount ?? 0)
            return ChatConversation(
                chatId: raw.chatId,
                peerUser: raw.peerUser,
                lastMessageText: raw.lastMessageText,
                unreadCount: finalUnread,
                updatedAtMs: raw.updatedAtMs
            )
        }

        let incomplete = previousConvs.filter { entries[$0.chatId] != nil && chatsDict[$0.chatId] == nil }
        var list: [ChatConversation] = MessengerTimelinePolicy.reconcile(
            baseline: baseline, current: previousConvs, remote: remote + incomplete,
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
                self.listState = .failed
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
                                action: {
                                    guard AuthRepository.shared.currentUser?.id == targetUserId else { return }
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

    private func timelinePage<Row: Decodable & Identifiable>(path: String, query: HistoryQuery,
                                                                  type: Row.Type) async -> [Row]? where Row.ID == String {
        let owner = accountScope
        guard owner != "guest", NetworkMonitor.shared.isConnected, let items = query.items,
              let base = await makeURL(path: path), !Task.isCancelled, accountScope == owner,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = (components.queryItems ?? []) + items
        guard let url = components.url else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled, accountScope == owner, (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            syncServerTime(from: response)
            let rows = try JSONDecoder().decode([String: Row]?.self, from: data) ?? [:]
            guard rows.allSatisfy({ $0.key == $0.value.id && MessageMutation.validKey($0.key) }) else { return nil }
            return rows.values.sorted { $0.id < $1.id }
        } catch { return nil }
    }

    // Only advance after the overlap with the last completed sync. A cancelled
    // catch-up can safely replay the same pages next time.
    private func catchUp(destination: String, channel: Bool,
                         fetch: (HistoryQuery) async -> [String]?) async -> Bool {
        let uid = accountScope
        let key = MessageReliability.key(owner: uid, kind: channel ? "post_cursor" : "chat_cursor", destination: destination)
        let old = UserDefaults.standard.string(forKey: key)
        guard var page = await fetch(.latest), accountScope == uid else { return false }
        let newest = page.max()
        if let old {
            while page.count >= HistoryQuery.size, let first = page.min(), first > old {
                guard !Task.isCancelled, accountScope == uid,
                      let earlier = await fetch(.before(first)) else { return false }
                page = earlier.filter { $0 < first }
            }
        }
        guard !Task.isCancelled, accountScope == uid else { return false }
        if UserDefaults.standard.string(forKey: key) == old {
            UserDefaults.standard.set(newest, forKey: key)
        }
        return true
    }

    func refreshMessages(chatId: String, onLatest: ([String]) -> Void = { _ in }) async -> Bool {
        await catchUp(destination: chatId, channel: false) { query in
            let ids = await self.messagePage(chatId: chatId, query: query)?.map(\.id)
            if query == .latest, let ids, !Task.isCancelled { onLatest(ids) }
            return ids
        }
    }

    func messagePage(chatId: String, query: HistoryQuery, cache: Bool = true) async -> [ChatMessage]? {
        let uid = accountScope
        guard MessageMutation.validKey(chatId) else { return nil }
        let baseline = cache ? loadMessagesFromDisk(chatId: chatId) : []
        guard let rows = await timelinePage(path: "chats/\(chatId)/messages", query: query, type: ChatMessage.self),
              accountScope == uid, !Task.isCancelled,
              rows.allSatisfy({ ($0.senderId == uid || $0.receiverId == uid) &&
                [$0.senderId, $0.receiverId].sorted().joined(separator: "_") == chatId }) else { return nil }
        var removed: [String: ChatMessage] = [:]
        for old in query.candidates(cache: baseline, page: rows) {
            guard !Task.isCancelled, uid == accountScope else { return nil }
            guard old.deliveryStatus != .sending, old.deliveryStatus != .failed,
                  !isMessageInOutbox(chatId: chatId, messageId: old.id),
                  MessageMutation.validKey(old.id),
                  let url = await makeURL(path: "chats/\(chatId)/messages/\(old.id)"),
                  uid == accountScope else { continue }
            let check = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            if let (bytes, response) = try? await URLSession.shared.data(for: check),
               (response as? HTTPURLResponse)?.statusCode == 200,
               String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "null" {
                removed[old.id] = old
            }
        }
        guard !Task.isCancelled, uid == accountScope else { return nil }
        let current = cache ? loadMessagesFromDisk(chatId: chatId) : []
        let read = Set(current.lazy.filter { $0.isRead == true }.map(\.id))
        let page = rows.compactMap { row -> ChatMessage? in
            guard !isMessageDeletedLocally(row.id, chatId: chatId, userId: uid) else { return nil }
            var item = row
            item.deliveryStatus = .sent
            if read.contains(row.id) { item.isRead = true }
            return item
        }
        if cache {
            // Recover a lost acknowledgement (including a failed row after restart).
            let confirmed = Set(page.lazy.filter { $0.senderId == uid }.map(\.id))
            let resolved = (outboxQueue[chatId] ?? []).filter { confirmed.contains($0.id) }
            if !resolved.isEmpty {
                outboxQueue[chatId]?.removeAll { confirmed.contains($0.id) }
                saveOutboxToDisk()
                for row in resolved {
                    messageDeliveryPublisher.send((chatId: chatId, messageId: row.id, status: .sent))
                }
            }
            let merged = HistoryQuery.merge(baseline: baseline, current: current, page: page)
                .filter { removed[$0.id] != $0 }
            let visible = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, row in row })
            if merged.count != current.count || page.contains(where: { visible[$0.id] != $0 }) {
                saveMessagesToDisk(merged, chatId: chatId)
            }
            if let time = page.map(\.timestampMs).max() { updateMonotonicBaseline(with: time) }
        }
        return page
    }

    // MARK: - Read Receipts (isRead Sync)

    private var deferredRead: [String: Set<String>] = [:]

    func markMessagesAsRead(chatId: String, peerUserId: String, displayed: Set<String>) {
        guard let currentUserId = AuthRepository.shared.currentUser?.id,
              NetworkMonitor.shared.isConnected, activeChatId == chatId else { return }
        let messages = loadMessagesFromDisk(chatId: chatId)

        let inFlight = markedReadMessageIdsByChat[chatId] ?? []
        guard inFlight.isEmpty else {
            deferredRead[chatId, default: []].formUnion(displayed.subtracting(inFlight))
            return
        }
        let rows = messages.filter {
            displayed.contains($0.id) && $0.senderId == peerUserId && $0.receiverId == currentUserId && $0.isRead != true &&
                MessageMutation.validKey($0.id)
        }
        guard let cutoff = rows.map(\.timestampMs).max() else { return }
        let ids = Set(rows.map(\.id))
        markedReadMessageIdsByChat[chatId] = ids
        let generation = listGeneration
        Task {
            defer {
                if generation == listGeneration {
                    markedReadMessageIdsByChat[chatId]?.subtract(ids)
                    if let queued = deferredRead.removeValue(forKey: chatId), !queued.isEmpty {
                        markMessagesAsRead(chatId: chatId, peerUserId: peerUserId, displayed: queued)
                    }
                }
            }
            guard let token = await AuthRepository.shared.ensureFreshToken(), accountScope == currentUserId,
                  let url = makeURL(path: "chats/\(chatId)/messages", token: token) else { return }
            let flags = Dictionary(uniqueKeysWithValues: ids.map { ("\($0)/isRead", true) })
            guard await confirmedWrite(url, method: "PATCH", body: flags),
                  generation == listGeneration, accountScope == currentUserId else { return }
            var latest = loadMessagesFromDisk(chatId: chatId)
            for i in latest.indices where ids.contains(latest[i].id) { latest[i].isRead = true }
            saveMessagesToDisk(latest, chatId: chatId)
            SlooshRealtimeClient.shared.sendChatEvent(chatId: chatId, peerUid: peerUserId,
                                                       action: "read", readUpToMs: cutoff)

            // CAS the whole *own* index entry. A new message changes its ETag,
            // even with legacy clients that always write unreadCount = 1.
            guard let index = makeURL(path: "user_chats/\(currentUserId)/\(chatId)", token: token) else { return }
            var get = URLRequest(url: index, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            get.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
            guard let (data, response) = try? await URLSession.shared.data(for: get),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let etag = http.value(forHTTPHeaderField: "ETag"),
                  var record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let stamp = record["updatedAtMs"] as? NSNumber, let count = record["unreadCount"] as? Int,
                  accountScope == currentUserId, generation == listGeneration else { return }
            let remaining = MessageReliability.remainingUnread(count: count, latest: stamp.int64Value,
                                                              acknowledged: cutoff, rows: ids.count)
            guard remaining < count else { return }
            record["unreadCount"] = remaining
            guard await confirmedWrite(index, method: "PUT", body: record, etag: etag),
                  generation == listGeneration, accountScope == currentUserId,
                  let i = conversations.firstIndex(where: { $0.chatId == chatId }),
                  conversations[i].updatedAtMs == stamp.int64Value else { return }
            let old = conversations[i]
            conversations[i] = ChatConversation(chatId: chatId, peerUser: old.peerUser,
                lastMessageText: old.lastMessageText, unreadCount: remaining, updatedAtMs: old.updatedAtMs)
            saveConversationsToDisk(conversations)
        }
    }

    private func confirmedWrite(_ url: URL, method: String, body: Any? = nil, etag: String? = nil) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = method
        if let etag { request.setValue(etag, forHTTPHeaderField: "if-match") }
        if let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body, options: .fragmentsAllowed) else { return false }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
        }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return MessageMutation.confirmed(http.statusCode)
    }

    public func sendMessage(
        toPeerUser peerUser: SlooshUser,
        message: ChatMessage
    ) -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return false }

        let chatId = getOrCreateChatId(peerUserId: peerUser.id)

        guard message.senderId == currentUser.id, message.receiverId == peerUser.id else { return false }
        if message.type == .text && !MessengerTimelinePolicy.canSend(message.text ?? "") { return false }
        guard (message.text?.utf16.count ?? 0) <= MessengerTimelinePolicy.maxTextLength else { return false }

        guard !deletingChats.contains(chatId), MessageMutation.validKey(message.id) else { return false }
        if isMessageInOutbox(chatId: chatId, messageId: message.id) { return false }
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

        if currentMessages.contains(where: { $0.id == sendingMessage.id }) { return false }
        outboxQueue[chatId, default: []].append(sendingMessage)
        guard saveOutboxToDisk() else {
            outboxQueue[chatId]?.removeLast()
            return false
        }
        currentMessages.append(sendingMessage)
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
            unreadCount: conversations.first { $0.chatId == chatId }?.unreadCount ?? 0,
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
        return sendMessage(toPeerUser: peerUser, message: message)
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
        return sendMessage(toPeerUser: peerUser, message: message)
    }

    // Serialize a burst per chat and publish one atomic multi-location update per ID.
    // Reconnection, foregrounding and tapping retry can all wake the same queue.
    private func drainChat(_ chatId: String, peerUser: SlooshUser?) async {
        let uid = accountScope
        let key = uid + "|" + chatId
        guard uid != "guest", drainingChats.insert(key).inserted else { return }
        defer { drainingChats.remove(key) }
        while accountScope == uid, NetworkMonitor.shared.isConnected, !Task.isCancelled,
              let next = outboxQueue[chatId]?.first(where: { $0.deliveryStatus != .failed && $0.senderId == uid }) {
            posting.insert(next.id)
            await attemptPostMessage(chatId: chatId, message: next, peerUser: peerUser)
            posting.remove(next.id)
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
        guard !posting.contains(messageId), let idx = diskMsgs.firstIndex(where: { $0.id == messageId }),
              diskMsgs[idx].senderId == accountScope, diskMsgs[idx].deliveryStatus == .failed else { return }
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
                ?? SlooshUser(id: peerId, displayName: "")
            await drainChat(chatId, peerUser: peer)
        }
    }

    private func postMessageToFirebase(chatId: String, message: ChatMessage, peerUser: SlooshUser?) async -> Bool {
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous,
              let path = MessageMutation.rowPath(user: user.id, peer: message.receiverId, chat: chatId, id: message.id),
              let token = await AuthRepository.shared.ensureFreshToken(), accountScope == user.id,
              message.senderId == user.id, let rowURL = makeURL(path: path, token: token),
              let root = makeURL(path: "", token: token) else { return false }

        // A timeout may have lost the ack. Never replay a PUT over read flags or
        // reactions, or repeat the unread increment on a confirmed server row.
        let check = URLRequest(url: rowURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard let (existing, response) = try? await URLSession.shared.data(for: check),
              (response as? HTTPURLResponse)?.statusCode == 200, accountScope == user.id else { return false }
        if let prior = try? JSONDecoder().decode(ChatMessage.self, from: existing) {
            return prior.id == message.id && prior.senderId == user.id && prior.receiverId == message.receiverId
        }
        guard String(decoding: existing, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "null",
              let peer = peerUser, peer.id == message.receiverId else { return false }
        var sent = message
        sent.deliveryStatus = .sent
        guard let data = try? JSONEncoder().encode(sent),
              let row = try? JSONSerialization.jsonObject(with: data) else { return false }
        let preview = sent.media.map { "🎬 \($0.title)" } ?? sent.watchParty.map { "🍿 Смотреть вместе: \($0.title)" } ?? sent.text ?? ""
        let own = "user_chats/\(user.id)/\(chatId)"
        let other = "user_chats/\(peer.id)/\(chatId)"
        var changes: [String: Any] = [path: row, "\(other)/unreadCount": [".sv": ["increment": 1]]]
        let newest = conversations.first { $0.chatId == chatId }?.updatedAtMs ?? 0
        if sent.timestampMs >= newest || outboxQueue[chatId]?.contains(where: { $0.timestampMs == newest }) == true {
            for prefix in [own, other] {
                changes["\(prefix)/chatId"] = chatId
                changes["\(prefix)/lastMessageText"] = preview
                changes["\(prefix)/updatedAtMs"] = sent.timestampMs
            }
            var recipient = ["id": peer.id, "displayName": peer.displayName, "avatarUrl": peer.avatarUrl ?? ""]
            recipient["tag"] = peer.tag
            changes["\(own)/peerUser"] = recipient
            var sender = ["id": user.id, "displayName": user.displayTitle, "avatarUrl": user.photoURL ?? ""]
            sender["tag"] = user.tag
            changes["\(other)/peerUser"] = sender
        }
        guard await confirmedWrite(root, method: "PATCH", body: changes), accountScope == user.id else { return false }
        SlooshRealtimeClient.shared.sendChatEvent(chatId: chatId, peerUid: peer.id,
            action: "message", messageId: sent.id, message: sent, conversationPreview: preview)
        return true
    }

    public func editMessage(
        chatId: String,
        message: ChatMessage,
        peerUser: SlooshUser
    ) async -> Bool {
        let uid = accountScope
        guard message.senderId == uid, message.receiverId == peerUser.id,
              MessageMutation.rowPath(user: uid, peer: peerUser.id, chat: chatId, id: message.id) != nil,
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
    ) -> [String: String] {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return [:] }
        guard !recipients.isEmpty else { return [:] }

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

        var queued: [String: String] = [:]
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
            if sendMessage(toPeerUser: peer, message: forwarded) {
                queued[peer.id] = forwarded.id
            }
        }
        return queued
    }

    @discardableResult
    public func forwardChannelPost(
        _ post: ChannelPost,
        fromChannelName: String,
        toPeerUsers recipients: [SlooshUser]
    ) -> [String: String] {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return [:] }
        guard !recipients.isEmpty else { return [:] }

        let forwardType: MessageType = (post.media != nil) ? .media : .text
        let cleanChannelName = fromChannelName.trimmingCharacters(in: .whitespacesAndNewlines)

        var queued: [String: String] = [:]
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
            if sendMessage(toPeerUser: peer, message: forwarded) {
                queued[peer.id] = forwarded.id
            }
        }
        return queued
    }

    private var reactionWrites: [String: Task<Void, Never>] = [:]
    private var reactionVersions: [String: UUID] = [:]

    // Serialize absolute intentions, not toggles of a possibly stale cache.
    func setReaction(conversation: String, id: String, channel: Bool, desired: String?,
                     completed: @escaping (Bool) -> Void) {
        let uid = accountScope
        guard uid != "guest", [conversation, id, uid].allSatisfy(MessageMutation.validKey) else {
            completed(false)
            return
        }
        let base = channel ? "channel_posts/\(conversation)" : "chats/\(conversation)/messages"
        let path = "\(base)/\(id)/reactions/\(uid)"
        let previous = reactionWrites[path]
        let version = UUID()
        reactionVersions[path] = version
        reactionWrites[path] = Task {
            await previous?.value
            guard reactionVersions[path] == version else { return }
            defer {
                if reactionVersions[path] == version {
                    reactionWrites[path] = nil
                    reactionVersions[path] = nil
                }
            }
            guard accountScope == uid, let url = await makeURL(path: path), accountScope == uid else {
                if accountScope == uid && reactionVersions[path] == version { completed(false) }
                return
            }
            let saved = await confirmedWrite(url, method: desired == nil ? "DELETE" : "PUT", body: desired)
            guard accountScope == uid else { return }
            if saved && channel {
                var posts = loadChannelPostsFromDisk(channelId: conversation)
                if let i = posts.firstIndex(where: { $0.id == id }) {
                    var reactions = posts[i].reactions ?? [:]
                    reactions[uid] = desired
                    posts[i].reactions = reactions
                    saveChannelPostsToDisk(posts, channelId: conversation)
                }
                SlooshRealtimeClient.shared.sendChannelEvent(channelId: conversation, postId: id,
                    action: "reaction", emoji: desired ?? "")
            } else if saved, let peer = inferPeerUidForReaction(chatId: conversation, selfUid: uid) {
                var rows = loadMessagesFromDisk(chatId: conversation)
                if let i = rows.firstIndex(where: { $0.id == id }) {
                    var reactions = rows[i].reactions ?? [:]
                    reactions[uid] = desired
                    rows[i].reactions = reactions
                    saveMessagesToDisk(rows, chatId: conversation)
                }
                SlooshRealtimeClient.shared.sendChatEvent(chatId: conversation, peerUid: peer,
                    action: "reaction", messageId: id, emoji: desired ?? "")
            }
            if reactionVersions[path] == version { completed(saved) }
        }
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

    func cancelQueuedMessage(chatId: String, id: String) -> Bool {
        guard !posting.contains(id), let row = outboxQueue[chatId]?.first(where: { $0.id == id }),
              row.senderId == accountScope else { return false }
        let previous = outboxQueue[chatId]
        outboxQueue[chatId]?.removeAll { $0.id == id }
        guard saveOutboxToDisk() else { outboxQueue[chatId] = previous; return false }
        // Do not tombstone a possibly acknowledged send. A fresh server row wins.
        saveMessagesToDisk(loadMessagesFromDisk(chatId: chatId).filter { $0.id != id }, chatId: chatId)
        if conversations.first(where: { $0.chatId == chatId })?.updatedAtMs == row.timestampMs {
            removeConversationLocally(chatId: chatId)
            Task { await fetchConversations() }
        }
        return true
    }

    func hideConversation(chatId: String, peerUserId: String) async -> Bool {
        let uid = accountScope
        guard uid != "guest", uid != peerUserId, MessageMutation.validKey(peerUserId), MessageMutation.validKey(uid),
              chatId == getOrCreateChatId(peerUserId: peerUserId), outboxQueue[chatId]?.isEmpty != false,
              let url = await makeURL(path: "user_chats/\(uid)/\(chatId)"), accountScope == uid,
              await confirmedWrite(url, method: "DELETE"), accountScope == uid else { return false }
        removeConversationLocally(chatId: chatId)
        return true
    }

    func deleteConfirmedConversation(chatId: String, peerUserId: String) async -> Bool {
        let uid = accountScope
        guard uid != "guest", uid != peerUserId, MessageMutation.validKey(peerUserId), MessageMutation.validKey(uid),
              chatId == getOrCreateChatId(peerUserId: peerUserId), outboxQueue[chatId]?.isEmpty != false,
              deletingChats.insert(chatId).inserted else { return false }
        defer { deletingChats.remove(chatId) }
        let paths = ["user_chats/\(uid)/\(chatId)", "user_chats/\(peerUserId)/\(chatId)", "chats/\(chatId)"]
        let changes = Dictionary(uniqueKeysWithValues: paths.map { ($0, NSNull()) })
        let before = loadMessagesFromDisk(chatId: chatId)
        guard let url = await makeURL(path: ""), accountScope == uid,
              await confirmedWrite(url, method: "PATCH", body: changes), accountScope == uid else { return false }
        deletedMessageIds.formUnion(before.map(\.id))
        saveDeletedMessageIds()
        let remaining = loadMessagesFromDisk(chatId: chatId)
        saveMessagesToDisk(remaining, chatId: chatId)
        if remaining.isEmpty { removeConversationLocally(chatId: chatId) }
        markedReadMessageIdsByChat.removeValue(forKey: chatId)
        return true
    }

    public func deleteMessage(chatId: String, messageId: String, peerUser: SlooshUser) async -> Bool {
        let uid = accountScope
        guard uid != "guest", !isMessageInOutbox(chatId: chatId, messageId: messageId),
              let path = MessageMutation.rowPath(user: uid, peer: peerUser.id, chat: chatId, id: messageId),
              let url = await makeURL(path: path), accountScope == uid else { return false }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "DELETE"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, MessageMutation.confirmed(http.statusCode),
              accountScope == uid else { return false }

        markMessageAsDeletedLocally(messageId)
        let remaining = loadMessagesFromDisk(chatId: chatId).filter { $0.id != messageId }
        saveMessagesToDisk(remaining, chatId: chatId)
        SlooshRealtimeClient.shared.sendChatEvent(chatId: chatId, peerUid: peerUser.id,
                                                  action: "delete", messageId: messageId)
        return true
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
        guard NetworkMonitor.shared.isConnected else { return nil }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChannelPolicy.validateName(trimmedName).isValid,
              ChannelPolicy.validateDescription(trimmedDescription).isValid else { return nil }

        let cleanTag = TagValidator.sanitize(tag)
        guard TagValidator.validate(cleanTag).isValid else { return nil }

        let availability = await checkChannelTagAvailability(tag: cleanTag)
        guard availability.isAvailable else { return nil }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let channelId = "ch_\(now)_\(UUID().uuidString.prefix(6).lowercased())"
        let channel = ChannelModel(
            id: channelId,
            tag: cleanTag,
            name: trimmedName,
            description: trimmedDescription,
            avatarEmoji: nil,
            avatarUrl: avatarUrl,
            accentColorHex: accentColorHex,
            ownerId: currentUser.id,
            ownerName: currentUser.displayTitle,
            createdAtMs: now,
            updatedAtMs: now,
            subscriberCount: 1,
            pinnedPostId: nil,
            isPublic: true,
            lastPostText: nil,
            lastPostTimestampMs: nil
        )

        guard let encodedData = try? JSONEncoder().encode(channel),
              let channelDict = try? JSONSerialization.jsonObject(with: encodedData),
              let channelUrl = await makeURL(path: "channels/\(channelId)"),
              accountScope == currentUser.id else { return nil }

        // 1. Create canonical /channels/{channelId} first (anchor for ownerId RTDB rules).
        guard await confirmedWrite(channelUrl, method: "PUT", body: channelDict),
              accountScope == currentUser.id else { return nil }

        // 2. Claim unique @tag. If another user won the race, roll back cleanly.
        guard await claimChannelTag(cleanTag, channelId: channelId),
              accountScope == currentUser.id else {
            _ = await confirmedWrite(channelUrl, method: "DELETE")
            return nil
        }

        // 3. Mirror to legacy public_channels and register lightweight subscription (no duplicated base64 channel copy).
        if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
            _ = await confirmedWrite(pubUrl, method: "PUT", body: channelDict)
        }
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)") {
            let subPayload: [String: Any] = [
                "channelId": channelId,
                "subscribedAtMs": now,
                "isMuted": false
            ]
            _ = await confirmedWrite(subUrl, method: "PUT", body: subPayload)
        }
        if let subscriberUrl = await makeURL(path: "channel_subscribers/\(channelId)/\(currentUser.id)") {
            _ = await confirmedWrite(subscriberUrl, method: "PUT", body: ["subscribedAtMs": now])
        }

        guard accountScope == currentUser.id else { return nil }

        // 4. Update local state only after canonical creation succeeded.
        var currentSubscribed = self.subscribedChannels.filter { $0.id != channel.id }
        currentSubscribed.insert(channel, at: 0)
        self.subscribedChannels = currentSubscribed
        saveSubscribedChannelsToDisk(currentSubscribed, userId: currentUser.id)

        var currentPublic = self.publicChannels.filter { $0.id != channel.id }
        currentPublic.insert(channel, at: 0)
        self.publicChannels = currentPublic
        savePublicChannelsToDisk(currentPublic)

        SlooshRealtimeClient.shared.subscribeChannels(ids: [channel.id])
        return channel
    }

    public func updateChannelMetadata(channel: ChannelModel, oldTag: String? = nil) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous,
              currentUser.id == channel.ownerId,
              MessageMutation.validKey(channel.id),
              NetworkMonitor.shared.isConnected else { return false }

        let trimmedName = channel.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = channel.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTag = TagValidator.sanitize(channel.tag)
        guard ChannelPolicy.validateName(trimmedName).isValid,
              ChannelPolicy.validateDescription(trimmedDescription).isValid,
              TagValidator.validate(cleanTag).isValid else { return false }

        let normalizedOldTag = oldTag.map(TagValidator.sanitize)
        let tagChanged = (normalizedOldTag?.isEmpty == false && normalizedOldTag != cleanTag)

        // 1. If changing tag, claim the NEW tag BEFORE touching metadata or releasing the old tag.
        if tagChanged {
            guard await claimChannelTag(cleanTag, channelId: channel.id),
                  accountScope == currentUser.id else { return false }
        }

        let updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        var updated = channel
        updated.name = trimmedName
        updated.description = trimmedDescription
        updated.tag = cleanTag
        updated.updatedAtMs = updatedAtMs

        // PATCH only metadata fields so concurrent subscriberCount / lastPost / pinnedPostId are preserved.
        var patch: [String: Any] = [
            "name": trimmedName,
            "description": trimmedDescription,
            "tag": cleanTag,
            "updatedAtMs": updatedAtMs,
            "isPublic": updated.isPublic
        ]
        if let avatar = updated.avatarUrl {
            patch["avatarUrl"] = avatar
        } else {
            patch["avatarUrl"] = NSNull()
        }

        guard let channelUrl = await makeURL(path: "channels/\(channel.id)"),
              await confirmedWrite(channelUrl, method: "PATCH", body: patch),
              accountScope == currentUser.id else {
            if tagChanged {
                _ = await releaseChannelTag(cleanTag)
            }
            return false
        }

        // Best-effort sync to legacy public_channels and release old tag after canonical PATCH succeeds.
        if let pubUrl = await makeURL(path: "public_channels/\(channel.id)") {
            _ = await confirmedWrite(pubUrl, method: "PATCH", body: patch)
        }
        if tagChanged, let old = normalizedOldTag {
            _ = await releaseChannelTag(old)
        }

        var subs = self.subscribedChannels
        if let sIdx = subs.firstIndex(where: { $0.id == channel.id }) {
            updated.subscriberCount = subs[sIdx].subscriberCount
            updated.pinnedPostId = subs[sIdx].pinnedPostId
            updated.lastPostText = subs[sIdx].lastPostText
            updated.lastPostTimestampMs = subs[sIdx].lastPostTimestampMs
            subs[sIdx] = updated
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs, userId: currentUser.id)
        }

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channel.id }) {
            pubs[pIdx] = updated
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        return true
    }

    public func deleteChannel(channelId: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous,
              MessageMutation.validKey(channelId),
              NetworkMonitor.shared.isConnected else {
            return false
        }

        let existingTag = subscribedChannels.first(where: { $0.id == channelId })?.tag
            ?? publicChannels.first(where: { $0.id == channelId })?.tag

        // Remove dependent nodes BEFORE /channels/{channelId} so ownerId RTDB rules succeed.
        if let tag = existingTag, !tag.isEmpty {
            _ = await releaseChannelTag(tag)
        }
        if let postsUrl = await makeURL(path: "channel_posts/\(channelId)") {
            _ = await confirmedWrite(postsUrl, method: "DELETE")
        }
        if let subsUrl = await makeURL(path: "channel_subscribers/\(channelId)") {
            _ = await confirmedWrite(subsUrl, method: "DELETE")
        }
        if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
            _ = await confirmedWrite(pubUrl, method: "DELETE")
        }
        if let userChanUrl = await makeURL(path: "users/\(currentUser.id)/channels/\(channelId)") {
            _ = await confirmedWrite(userChanUrl, method: "DELETE")
        }
        if let userSubUrl = await makeURL(path: "user_channel_subscriptions/\(currentUser.id)/\(channelId)") {
            _ = await confirmedWrite(userSubUrl, method: "DELETE")
        }

        // Delete canonical /channels/{channelId} LAST and confirm before clearing local state.
        guard let channelUrl = await makeURL(path: "channels/\(channelId)"),
              await confirmedWrite(channelUrl, method: "DELETE"),
              accountScope == currentUser.id else {
            return false
        }

        self.subscribedChannels.removeAll(where: { $0.id == channelId })
        saveSubscribedChannelsToDisk(self.subscribedChannels, userId: currentUser.id)

        self.publicChannels.removeAll(where: { $0.id == channelId })
        savePublicChannelsToDisk(self.publicChannels)

        saveChannelPostsToDisk([], channelId: channelId)
        clearChannelLocalPreferences(channelId: channelId, userId: currentUser.id)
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
        let targetUid = currentUser.id

        if self.subscribedChannels.isEmpty {
            self.subscribedChannels = loadSubscribedChannelsFromDisk(userId: targetUid)
        }

        // A 2xx alone is not a valid Firebase snapshot. A JSON null, however, really is empty.
        func firebaseMap(_ data: Data) -> [String: Any]? {
            guard let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
            if json is NSNull { return [:] }
            return json as? [String: Any]
        }

        // 1. Read user's subscription IDs and per-channel mute flags.
        var subscribedIds = Set<String>()
        var remoteMutedIds = Set<String>()
        var didFetchSubscriptions = false
        if let subUrl = await makeURL(path: "user_channel_subscriptions/\(targetUid)"),
           let (data, response) = try? await URLSession.shared.data(from: subUrl),
           let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
           accountScope == targetUid, let rawDict = firebaseMap(data) {
            didFetchSubscriptions = true
            for (chId, val) in rawDict where MessageMutation.validKey(chId) {
                subscribedIds.insert(chId)
                if let obj = val as? [String: Any], (obj["isMuted"] as? Bool) == true {
                    remoteMutedIds.insert(chId)
                }
            }
        }

        // 2. Read canonical /channels once to hydrate both subscribedChannels and publicChannels.
        var canonicalById: [String: ChannelModel] = [:]
        var didFetchChannels = false
        if let allChannelsUrl = await makeURL(path: "channels"),
           let (channelsData, resp2) = try? await URLSession.shared.data(from: allChannelsUrl),
           let httpResp2 = resp2 as? HTTPURLResponse, (200...299).contains(httpResp2.statusCode),
           accountScope == targetUid, let rawDict = firebaseMap(channelsData) {
            didFetchChannels = true
            for (chId, val) in rawDict {
                guard MessageMutation.validKey(chId), var chDict = val as? [String: Any] else {
                    didFetchChannels = false
                    break
                }
                // /channels/{id} is authoritative; older records may contain a stale embedded ID.
                chDict["id"] = chId
                guard let ch = parseChannelDict(chDict, fallbackId: chId) else {
                    didFetchChannels = false
                    break
                }
                canonicalById[chId] = ch
            }
        }

        guard accountScope == targetUid else { return [] }

        if didFetchChannels {
            let publicList = canonicalById.values
                .filter(\.isPublic)
                .sorted { $0.subscriberCount > $1.subscriberCount }
            self.publicChannels = publicList
            savePublicChannelsToDisk(publicList)
        }

        guard didFetchSubscriptions else {
            return self.subscribedChannels
        }

        var nextMuted = Set<String>()
        for chId in subscribedIds {
            let muted = remoteMutedIds.contains(chId)
            if muted { nextMuted.insert(chId) }
            UserDefaults.standard.set(muted, forKey: ChannelPolicy.muteDefaultsKey(accountId: targetUid, channelId: chId))
        }
        self.channelMutedIds = nextMuted

        var combinedMap: [String: ChannelModel] = [:]
        if didFetchChannels {
            // Snapshot hydration may hide deleted channels in this view, never unsubscribe the user.
            for (chId, ch) in canonicalById {
                if ch.ownerId == targetUid || subscribedIds.contains(chId) {
                    combinedMap[chId] = ch
                }
            }
        } else {
            for ch in self.subscribedChannels where ch.ownerId == targetUid || subscribedIds.contains(ch.id) {
                combinedMap[ch.id] = ch
            }
        }

        let sorted = combinedMap.values.sorted {
            let lhs = $0.lastPostTimestampMs ?? $0.updatedAtMs
            let rhs = $1.lastPostTimestampMs ?? $1.updatedAtMs
            if lhs != rhs { return lhs > rhs }
            return $0.id < $1.id
        }
        self.subscribedChannels = sorted
        saveSubscribedChannelsToDisk(sorted, userId: targetUid)
        if !sorted.isEmpty && SlooshRealtimeClient.shared.isConnected {
            SlooshRealtimeClient.shared.subscribeChannels(ids: sorted.map(\.id))
        }
        self.evaluateIncomingChannelNotifications(channels: sorted, currentUserId: targetUid)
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

        // 3. Fetch from /channelTags.json to resolve all indexed channels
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
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous,
              MessageMutation.validKey(channel.id),
              NetworkMonitor.shared.isConnected else {
            return false
        }
        guard pendingSubscriptionChannelIds.insert(channel.id).inserted else { return false }
        defer { pendingSubscriptionChannelIds.remove(channel.id) }

        let targetUid = currentUser.id
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let wasSubscribed = isSubscribed(channelId: channel.id)
        var updatedChannel = channel
        if !wasSubscribed {
            updatedChannel.subscriberCount += 1
        }

        // Write lightweight subscription metadata first (no duplicated base64 channel copy).
        let subPayload: [String: Any] = [
            "channelId": channel.id,
            "subscribedAtMs": now,
            "isMuted": isChannelMuted(channelId: channel.id)
        ]
        guard let subUrl = await makeURL(path: "user_channel_subscriptions/\(targetUid)/\(channel.id)"),
              await confirmedWrite(subUrl, method: "PUT", body: subPayload),
              accountScope == targetUid else {
            return false
        }

        guard let subscriberUrl = await makeURL(path: "channel_subscribers/\(channel.id)/\(targetUid)"),
              await confirmedWrite(subscriberUrl, method: "PUT", body: ["subscribedAtMs": now]),
              accountScope == targetUid else {
            _ = await confirmedWrite(subUrl, method: "DELETE")
            return false
        }

        if !wasSubscribed, let countUrl = await makeURL(path: "channels/\(channel.id)/subscriberCount") {
            _ = await confirmedWrite(countUrl, method: "PUT", body: [".sv": ["increment": 1]])
        }

        var subs = self.subscribedChannels.filter { $0.id != channel.id }
        subs.insert(updatedChannel, at: 0)
        subs.sort { ($0.lastPostTimestampMs ?? $0.updatedAtMs) > ($1.lastPostTimestampMs ?? $1.updatedAtMs) }
        self.subscribedChannels = subs
        saveSubscribedChannelsToDisk(subs, userId: targetUid)

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channel.id }) {
            pubs[pIdx] = updatedChannel
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        // Avoid lighting up an unread dot for old posts right when subscribing.
        if let latest = updatedChannel.lastPostTimestampMs, latest > 0 {
            markChannelAsRead(channelId: channel.id, upToMs: latest)
        }
        SlooshRealtimeClient.shared.subscribeChannels(ids: [channel.id])
        return true
    }

    public func unsubscribeFromChannel(channelId: String) async -> Bool {
        guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous,
              MessageMutation.validKey(channelId),
              NetworkMonitor.shared.isConnected else {
            return false
        }
        guard pendingSubscriptionChannelIds.insert(channelId).inserted else { return false }
        defer { pendingSubscriptionChannelIds.remove(channelId) }

        let targetUid = currentUser.id
        let wasSubscribed = subscribedChannels.contains(where: { $0.id == channelId })

        guard let subUrl = await makeURL(path: "user_channel_subscriptions/\(targetUid)/\(channelId)"),
              await confirmedWrite(subUrl, method: "DELETE"),
              accountScope == targetUid else {
            return false
        }

        if let subscriberUrl = await makeURL(path: "channel_subscribers/\(channelId)/\(targetUid)") {
            _ = await confirmedWrite(subscriberUrl, method: "DELETE")
        }

        if wasSubscribed, let countUrl = await makeURL(path: "channels/\(channelId)/subscriberCount") {
            _ = await confirmedWrite(countUrl, method: "PUT", body: [".sv": ["increment": -1]])
        }

        var subs = self.subscribedChannels
        var updatedCount = 0
        if let idx = subs.firstIndex(where: { $0.id == channelId }) {
            updatedCount = max(0, subs[idx].subscriberCount - 1)
            subs.remove(at: idx)
        }
        self.subscribedChannels = subs
        saveSubscribedChannelsToDisk(subs, userId: targetUid)

        var pubs = self.publicChannels
        if let pIdx = pubs.firstIndex(where: { $0.id == channelId }) {
            pubs[pIdx].subscriberCount = updatedCount
            self.publicChannels = pubs
            savePublicChannelsToDisk(pubs)
        }

        clearChannelLocalPreferences(channelId: channelId, userId: targetUid)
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

    private func channelSnapshot(_ channel: String, _ id: String) async -> (url: URL, etag: String, row: ChannelPost?, raw: [String: Any])? {
        guard MessageMutation.validKey(channel), MessageMutation.validKey(id),
              let url = await makeURL(path: "channel_posts/\(channel)/\(id)") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let etag = http.value(forHTTPHeaderField: "ETag"),
              let object = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return nil }
        if object is NSNull { return (url, etag, nil, [:]) }
        guard let raw = object as? [String: Any], let row = parseChannelPostDict(raw, fallbackId: id),
              row.id == id, row.channelId == channel else { return nil }
        return (url, etag, row, raw)
    }

    func refreshChannelPosts(channelId: String, onLatest: ([String]) -> Void = { _ in }) async -> Bool {
        await catchUp(destination: channelId, channel: true) { query in
            let ids = await self.channelPage(channelId: channelId, query: query)?.map(\.id)
            if query == .latest, let ids, !Task.isCancelled { onLatest(ids) }
            return ids
        }
    }

    func channelPage(channelId: String, query: HistoryQuery, cache: Bool = true) async -> [ChannelPost]? {
        let uid = accountScope
        let baseline = cache ? loadChannelPostsFromDisk(channelId: channelId) : []
        guard MessageMutation.validKey(channelId),
              let page = await timelinePage(path: "channel_posts/\(channelId)", query: query, type: ChannelPost.self),
              accountScope == uid, !Task.isCancelled, page.allSatisfy({ $0.channelId == channelId }) else { return nil }
        guard cache else { return page }
        // A missing row on a page is only a reason to check its exact canonical
        // path. Failed checks and changes during the check preserve local data.
        var removed: [String: ChannelPost] = [:]
        for old in query.candidates(cache: baseline, page: page) {
            guard !Task.isCancelled, accountScope == uid else { return nil }
            if let exact = await channelSnapshot(channelId, old.id), exact.row == nil { removed[old.id] = old }
        }
        guard !Task.isCancelled, accountScope == uid else { return nil }
        let current = loadChannelPostsFromDisk(channelId: channelId)
        let merged = HistoryQuery.merge(baseline: baseline, current: current, page: page)
            .filter { removed[$0.id] != $0 }
        saveChannelPostsToDisk(merged, channelId: channelId)
        return page
    }

    public func publishChannelPost(_ proposal: ChannelPost) async -> ChannelPost? {
        let channelId = proposal.channelId
        guard proposal.authorId == accountScope, let snapshot = await channelSnapshot(channelId, proposal.id),
              accountScope == proposal.authorId else { return nil }
        let post: ChannelPost
        if let prior = snapshot.row {
            guard prior.authorId == proposal.authorId, prior.timestampMs == proposal.timestampMs,
                  prior.text == proposal.text, prior.media == proposal.media else { return nil }
            post = prior
        } else {
            guard let data = try? JSONEncoder().encode(proposal),
                  let body = try? JSONSerialization.jsonObject(with: data),
                  await confirmedWrite(snapshot.url, method: "PUT", body: body, etag: snapshot.etag),
                  accountScope == proposal.authorId else { return nil }
            post = proposal
        }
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

        let previewText = ChannelPolicy.formatPostPreview(text: post.text, mediaTitle: post.media?.title)

        // Persist lastPost metadata on canonical /channels/{id} so subscribers receive notifications and fresh feed order.
        var summaryPatch: [String: Any] = [
            "lastPostText": previewText,
            "lastPostTimestampMs": post.timestampMs,
            "updatedAtMs": post.timestampMs
        ]
        if post.isPinned {
            summaryPatch["pinnedPostId"] = post.id
        }
        if let channelUrl = await makeURL(path: "channels/\(channelId)") {
            _ = await confirmedWrite(channelUrl, method: "PATCH", body: summaryPatch)
        }
        if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
            _ = await confirmedWrite(pubUrl, method: "PATCH", body: summaryPatch)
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
            saveSubscribedChannelsToDisk(subs, userId: proposal.authorId)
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

        SlooshRealtimeClient.shared.sendChannelEvent(channelId: channelId, postId: post.id, action: "post", post: post)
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
        let uid = accountScope
        guard let snapshot = await channelSnapshot(channelId, postId), var updated = snapshot.row,
              uid == accountScope else { return false }
        updated.text = newText
        updated.media = mediaPayload
        updated.isEdited = true
        var raw = snapshot.raw
        raw["text"] = newText
        raw["isEdited"] = true
        if let mediaPayload {
            guard let data = try? JSONEncoder().encode(mediaPayload),
                  let body = try? JSONSerialization.jsonObject(with: data) else { return false }
            raw["media"] = body
        } else { raw.removeValue(forKey: "media") }
        guard await confirmedWrite(snapshot.url, method: "PUT", body: raw, etag: snapshot.etag),
              uid == accountScope else { return false }
        var posts = loadChannelPostsFromDisk(channelId: channelId)
        if let index = posts.firstIndex(where: { $0.id == postId }) { posts[index] = updated }
        saveChannelPostsToDisk(posts, channelId: channelId)
        if posts.sorted(by: { $0.timestampMs < $1.timestampMs }).last?.id == postId {
            let previewText = ChannelPolicy.formatPostPreview(text: updated.text, mediaTitle: updated.media?.title)
            let patch: [String: Any] = ["lastPostText": previewText]
            if let chUrl = await makeURL(path: "channels/\(channelId)") {
                _ = await confirmedWrite(chUrl, method: "PATCH", body: patch)
            }
            if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
                _ = await confirmedWrite(pubUrl, method: "PATCH", body: patch)
            }
            var subs = self.subscribedChannels
            if let idx = subs.firstIndex(where: { $0.id == channelId }) {
                subs[idx].lastPostText = previewText
                self.subscribedChannels = subs
                saveSubscribedChannelsToDisk(subs, userId: uid)
            }
        }
        SlooshRealtimeClient.shared.sendChannelEvent(channelId: channelId, postId: postId, action: "edit", post: updated)
        return true
    }

    public func deleteChannelPost(channelId: String, postId: String) async -> Bool {
        let uid = accountScope
        guard MessageMutation.validKey(channelId), MessageMutation.validKey(postId),
              let url = await makeURL(path: "channel_posts/\(channelId)/\(postId)"), accountScope == uid,
              await confirmedWrite(url, method: "DELETE"), accountScope == uid else { return false }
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

        let lastPost = currentPosts.sorted(by: { $0.timestampMs < $1.timestampMs }).last
        let previewText: String? = lastPost.map { ChannelPolicy.formatPostPreview(text: $0.text, mediaTitle: $0.media?.title) }
        let previewTime = lastPost?.timestampMs

        var summaryPatch: [String: Any] = [:]
        if let previewText {
            summaryPatch["lastPostText"] = previewText
        } else {
            summaryPatch["lastPostText"] = NSNull()
        }
        if let previewTime {
            summaryPatch["lastPostTimestampMs"] = previewTime
        } else {
            summaryPatch["lastPostTimestampMs"] = NSNull()
        }
        if wasPinned {
            summaryPatch["pinnedPostId"] = NSNull()
        }
        if let channelUrl = await makeURL(path: "channels/\(channelId)") {
            _ = await confirmedWrite(channelUrl, method: "PATCH", body: summaryPatch)
        }
        if let pubUrl = await makeURL(path: "public_channels/\(channelId)") {
            _ = await confirmedWrite(pubUrl, method: "PATCH", body: summaryPatch)
        }

        var subs = self.subscribedChannels
        if let sIdx = subs.firstIndex(where: { $0.id == channelId }) {
            subs[sIdx].lastPostText = previewText
            subs[sIdx].lastPostTimestampMs = previewTime
            if wasPinned {
                subs[sIdx].pinnedPostId = nil
            }
            self.subscribedChannels = subs
            saveSubscribedChannelsToDisk(subs, userId: uid)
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

        SlooshRealtimeClient.shared.sendChannelEvent(channelId: channelId, postId: postId, action: "delete")
        return true
    }

    public func togglePinChannelPost(channelId: String, postId: String, isPinned: Bool) async -> Bool {
        let uid = accountScope
        guard MessageMutation.validKey(channelId), MessageMutation.validKey(postId),
              let root = await makeURL(path: ""), uid == accountScope else { return false }
        let base = "channel_posts/\(channelId)"
        var changes: [String: Any] = ["\(base)/\(postId)/isPinned": isPinned]
        changes["channels/\(channelId)/pinnedPostId"] = isPinned ? (postId as Any) : NSNull()
        if isPinned {
            for old in loadChannelPostsFromDisk(channelId: channelId) where old.isPinned && old.id != postId && MessageMutation.validKey(old.id) {
                changes["\(base)/\(old.id)/isPinned"] = false
            }
        }
        guard await confirmedWrite(root, method: "PATCH", body: changes), uid == accountScope else { return false }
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

        SlooshRealtimeClient.shared.sendChannelEvent(channelId: channelId, postId: postId, action: "pin")
        return true
    }

    // MARK: - Channel Post Views & Reactions

    private var viewedPostsInSession: Set<String> = []

    public func recordChannelPostView(channelId: String, postId: String) {
        guard !channelId.isEmpty && !postId.isEmpty else { return }
        let sessionKey = "\(channelId)_\(postId)"
        guard !viewedPostsInSession.contains(sessionKey) else { return }
        viewedPostsInSession.insert(sessionKey)

        let uid = accountScope
        Task {
            guard MessageMutation.validKey(channelId), MessageMutation.validKey(postId),
                  let url = await makeURL(path: "channel_posts/\(channelId)/\(postId)/viewsCount"),
                  accountScope == uid, await confirmedWrite(url, method: "PUT", body: [".sv": ["increment": 1]]) else {
                viewedPostsInSession.remove(sessionKey)
                return
            }
        }
    }

    // MARK: - Channel Notifications, Mute & Read State (Account-Scoped)

    private func loadChannelPreferencesFromDisk(userId: String) {
        guard userId != "guest" else {
            channelMutedIds = []
            channelLastReadMs = [:]
            return
        }
        let readKey = ChannelPolicy.lastReadDefaultsKey(accountId: userId)
        if let dict = UserDefaults.standard.dictionary(forKey: readKey) {
            var parsed: [String: Int64] = [:]
            for (k, v) in dict {
                if let n = v as? NSNumber { parsed[k] = n.int64Value }
            }
            channelLastReadMs = parsed
        } else {
            channelLastReadMs = [:]
        }

        var muted = Set<String>()
        for ch in loadSubscribedChannelsFromDisk(userId: userId) {
            let scopedKey = ChannelPolicy.muteDefaultsKey(accountId: userId, channelId: ch.id)
            if UserDefaults.standard.object(forKey: scopedKey) != nil {
                if UserDefaults.standard.bool(forKey: scopedKey) { muted.insert(ch.id) }
            } else if UserDefaults.standard.bool(forKey: "sloosh_channel_muted_\(ch.id)") {
                muted.insert(ch.id)
                UserDefaults.standard.set(true, forKey: scopedKey)
            }
        }
        channelMutedIds = muted
    }

    private func clearChannelLocalPreferences(channelId: String, userId: String) {
        channelMutedIds.remove(channelId)
        channelLastReadMs.removeValue(forKey: channelId)
        UserDefaults.standard.removeObject(forKey: ChannelPolicy.muteDefaultsKey(accountId: userId, channelId: channelId))
        let stored = channelLastReadMs.mapValues { NSNumber(value: $0) }
        UserDefaults.standard.set(stored, forKey: ChannelPolicy.lastReadDefaultsKey(accountId: userId))
    }

    public func markChannelAsRead(channelId: String, upToMs: Int64) {
        let uid = accountScope
        guard uid != "guest", upToMs > 0 else { return }
        let prev = channelLastReadMs[channelId] ?? 0
        guard upToMs > prev else { return }
        channelLastReadMs[channelId] = upToMs
        let stored = channelLastReadMs.mapValues { NSNumber(value: $0) }
        UserDefaults.standard.set(stored, forKey: ChannelPolicy.lastReadDefaultsKey(accountId: uid))
    }

    public func isChannelMuted(channelId: String) -> Bool {
        if channelMutedIds.contains(channelId) { return true }
        let uid = accountScope
        guard uid != "guest" else { return false }
        let scopedKey = ChannelPolicy.muteDefaultsKey(accountId: uid, channelId: channelId)
        if UserDefaults.standard.object(forKey: scopedKey) != nil {
            return UserDefaults.standard.bool(forKey: scopedKey)
        }
        return false
    }

    @discardableResult
    public func setChannelMuted(channelId: String, isMuted: Bool) async -> Bool {
        let uid = accountScope
        guard uid != "guest", MessageMutation.validKey(channelId) else { return false }
        let scopedKey = ChannelPolicy.muteDefaultsKey(accountId: uid, channelId: channelId)
        UserDefaults.standard.set(isMuted, forKey: scopedKey)
        if isMuted {
            channelMutedIds.insert(channelId)
        } else {
            channelMutedIds.remove(channelId)
        }

        guard let subUrl = await makeURL(path: "user_channel_subscriptions/\(uid)/\(channelId)/isMuted") else {
            return false
        }
        return await confirmedWrite(subUrl, method: "PUT", body: isMuted)
    }
}
